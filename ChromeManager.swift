import Foundation
import Darwin
import AppKit
import Combine

enum ChromeProcessKind: String {
    case tab = "TAB"
    case ext = "EXT"
    case gpu = "GPU"
    case network = "NET"
    case utility = "UTIL"
    case browser = "MAIN"

    var canKillSafely: Bool {
        self == .tab || self == .ext || self == .utility
    }
}

struct ChromeProcessItem: Identifiable, Equatable {
    let pid: Int32
    let kind: ChromeProcessKind
    let cpuPercent: Double
    let rssMB: Double
    let elapsed: String

    var id: Int32 { pid }

    /// 0.0 ... 1.0 visual heaviness score based on RAM & CPU
    var heaviness: Double {
        let memScore = min(1.0, rssMB / 1024.0) // 1 GB = 1.0
        let cpuScore = min(1.0, cpuPercent / 50.0) // 50% CPU = 1.0
        return max(memScore, cpuScore)
    }

    var heavinessLabel: String {
        if rssMB >= 1000 || cpuPercent >= 40 { return "VERY HEAVY" }
        if rssMB >= 400 || cpuPercent >= 15 { return "HEAVY" }
        if rssMB >= 150 || cpuPercent >= 5 { return "MED" }
        return "LIGHT"
    }
}

enum ChromeProcessSort: String, CaseIterable {
    case ram = "RAM"
    case cpu = "CPU"
}

enum TabHeavinessLevel: Int, Comparable {
    case low = 1
    case medium = 2
    case high = 3

    static func < (lhs: TabHeavinessLevel, rhs: TabHeavinessLevel) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    var label: String {
        switch self {
        case .high: return "HIGH"
        case .medium: return "MED"
        case .low: return "LOW"
        }
    }
}

struct ChromeTabItem: Identifiable, Equatable {
    let windowID: String
    let tabID: String
    let tabIndex: Int
    let title: String
    let url: String
    let isActiveInWindow: Bool
    let isLoading: Bool
    let isDuplicate: Bool
    let heavyReason: String?
    let sameHostCount: Int
    let heaviness: TabHeavinessLevel

    var id: String { "\(windowID):\(tabID)" }

    var host: String {
        guard let parsed = URL(string: url), let h = parsed.host, !h.isEmpty else {
            return url.hasPrefix("chrome://") ? url : "local"
        }
        return h.replacingOccurrences(of: "^www\\.", with: "", options: .regularExpression)
    }

    var displayTitle: String {
        let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? host : t
    }
}

final class ChromeManager: ObservableObject {
    @Published private(set) var isChromeRunning: Bool = false
    @Published private(set) var tabs: [ChromeTabItem] = []
    @Published private(set) var processes: [ChromeProcessItem] = []
    @Published private(set) var windowCount: Int = 0
    @Published private(set) var duplicateCount: Int = 0
    @Published private(set) var isRefreshing: Bool = false
    @Published private(set) var permissionError: String?
    @Published private(set) var lastMessage: String?
    @Published var processSort: ChromeProcessSort = .ram {
        didSet { sortProcessesInPlace() }
    }
    @Published var isChromeTabActive: Bool = false {
        didSet {
            if isChromeTabActive {
                refreshAll()
            }
        }
    }

    var tabsMemGB: Double {
        processes.filter { $0.kind == .tab }.reduce(0) { $0 + $1.rssMB } / 1024.0
    }
    var extMemGB: Double {
        processes.filter { $0.kind == .ext }.reduce(0) { $0 + $1.rssMB } / 1024.0
    }
    var coreMemGB: Double {
        processes.filter { $0.kind != .tab && $0.kind != .ext }.reduce(0) { $0 + $1.rssMB } / 1024.0
    }

    private let bgQueue = DispatchQueue(label: "local.kskotheim.chromemgr", qos: .utility)
    /// Optional hook to trigger a shared ps refresh in SystemMonitor
    var onRequestProcessRefresh: (() -> Void)?
    /// User-supplied extra heavy domains from config.json (domain substring -> badge label)
    var extraHeavyDomains: [String: String] = [:]

    private static let highWeightDomains: [(pattern: String, label: String)] = [
        ("figma.com", "Figma"),
        ("meet.google.com", "Video Call"),
        ("zoom.us", "Video Call"),
        ("youtube.com", "Video"),
        ("twitch.tv", "Video"),
        ("localhost", "Local Dev"),
        ("127.0.0.1", "Local Dev"),
        ("miro.com", "Miro"),
        ("colab.research", "Colab"),
        ("datadoghq.com", "Datadog"),
        ("docs.google.com", "G-Docs"),
        ("sheets.google.com", "G-Sheets"),
        ("slides.google.com", "G-Slides")
    ]

    private static let medWeightDomains: [(pattern: String, label: String)] = [
        ("mail.google.com", "Gmail"),
        ("app.slack.com", "Slack"),
        ("notion.so", "Notion"),
        ("claude.ai", "AI App"),
        ("chatgpt.com", "AI App"),
        ("linear.app", "Linear"),
        ("github.com", "GitHub"),
        ("vercel.com", "Vercel"),
        ("console.cloud.google.com", "GCP"),
        ("aws.amazon.com", "AWS")
    ]

    init() {}

    func updateProcesses(_ incoming: [ChromeProcessItem]) {
        var sorted = incoming
        switch processSort {
        case .ram:
            sorted.sort { $0.rssMB > $1.rssMB }
        case .cpu:
            sorted.sort {
                if $0.cpuPercent != $1.cpuPercent { return $0.cpuPercent > $1.cpuPercent }
                return $0.rssMB > $1.rssMB
            }
        }
        if self.processes != sorted {
            self.processes = sorted
        }
    }

    func refreshAll() {
        onRequestProcessRefresh?()
        refreshTabs()
    }

    func refreshProcesses() {
        onRequestProcessRefresh?()
    }

    private func sortProcessesInPlace() {
        switch processSort {
        case .ram:
            processes.sort { $0.rssMB > $1.rssMB }
        case .cpu:
            processes.sort {
                if $0.cpuPercent != $1.cpuPercent { return $0.cpuPercent > $1.cpuPercent }
                return $0.rssMB > $1.rssMB
            }
        }
    }

    func killChromeProcess(_ item: ChromeProcessItem) {
        guard item.kind.canKillSafely else { return }
        kill(item.pid, SIGTERM)
        let label = item.kind == .tab
            ? "Killed tab PID \(item.pid) (look for 'Aw, Snap!' in Chrome)"
            : "Restarted Chrome \(item.kind.rawValue) PID \(item.pid)"
        setStatus(label)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { [weak self] in
            self?.refreshProcesses()
        }
    }

    func refreshTabs() {
        DispatchQueue.main.async { self.isRefreshing = true }

        bgQueue.async { [weak self] in
            guard let self else { return }
            let script = """
            if not (application "Google Chrome" is running) then
                return "__CHROME_NOT_RUNNING__"
            end if
            tell application "Google Chrome"
                set outLines to {}
                repeat with w in windows
                    set wid to (id of w as text)
                    set activeIdx to active tab index of w
                    set tIdx to 1
                    repeat with t in tabs of w
                        set tid to (id of t as text)
                        set tTitle to title of t
                        set tURL to URL of t
                        set tLoad to loading of t
                        set end of outLines to wid & "\t" & tid & "\t" & (tIdx as text) & "\t" & ((tIdx = activeIdx) as text) & "\t" & (tLoad as text) & "\t" & tURL & "\t" & tTitle
                        set tIdx to tIdx + 1
                    end repeat
                end repeat
                set AppleScript's text item delimiters to linefeed
                return outLines as text
            end tell
            """

            let (code, stdout, stderr) = self.runAppleScript(script)
            let trimmedOut = stdout.trimmingCharacters(in: .whitespacesAndNewlines)

            if trimmedOut == "__CHROME_NOT_RUNNING__" {
                DispatchQueue.main.async {
                    self.isChromeRunning = false
                    self.tabs = []
                    self.windowCount = 0
                    self.duplicateCount = 0
                    self.permissionError = nil
                    self.isRefreshing = false
                }
                return
            }

            if code != 0 {
                let errMsg: String
                if stderr.contains("-1743") || stderr.lowercased().contains("not authorized") {
                    errMsg = "Allow Automation access to Google Chrome in System Settings → Privacy & Security → Automation."
                } else {
                    errMsg = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                }
                DispatchQueue.main.async {
                    self.isChromeRunning = true
                    self.permissionError = errMsg.isEmpty ? "Unable to query Chrome tabs." : errMsg
                    self.isRefreshing = false
                }
                return
            }

            struct RawTab {
                let wid: String
                let tid: String
                let idx: Int
                let active: Bool
                let loading: Bool
                let url: String
                let title: String
                let host: String
            }

            var rawTabs: [RawTab] = []
            var urlCounts: [String: Int] = [:]
            var hostCounts: [String: Int] = [:]
            var winIDs = Set<String>()

            for line in stdout.split(separator: "\n", omittingEmptySubsequences: true) {
                let parts = line.split(separator: "\t", maxSplits: 6, omittingEmptySubsequences: false).map(String.init)
                guard parts.count >= 7,
                      let idx = Int(parts[2]) else { continue }
                let wid = parts[0]
                let tid = parts[1]
                let active = (parts[3].lowercased() == "true")
                let loading = (parts[4].lowercased() == "true")
                let url = parts[5]
                let title = parts[6]
                let host = Self.extractHost(url)
                winIDs.insert(wid)
                let normURL = Self.normalizeURL(url)
                if !normURL.isEmpty { urlCounts[normURL, default: 0] += 1 }
                if !host.isEmpty { hostCounts[host, default: 0] += 1 }
                rawTabs.append(RawTab(wid: wid, tid: tid, idx: idx, active: active, loading: loading, url: url, title: title, host: host))
            }

            var seenURLs = Set<String>()
            var items: [ChromeTabItem] = []
            var dupCount = 0

            for rt in rawTabs {
                let norm = Self.normalizeURL(rt.url)
                let isDup = !norm.isEmpty && (urlCounts[norm] ?? 0) > 1
                if isDup && seenURLs.contains(norm) {
                    dupCount += 1
                }
                if !norm.isEmpty { seenURLs.insert(norm) }
                let sameHost = hostCounts[rt.host] ?? 1
                let (level, reason) = Self.classifyHeaviness(
                    url: rt.url,
                    isDup: isDup,
                    isLoading: rt.loading,
                    sameHostCount: sameHost,
                    extraDomains: self.extraHeavyDomains
                )
                items.append(ChromeTabItem(
                    windowID: rt.wid,
                    tabID: rt.tid,
                    tabIndex: rt.idx,
                    title: rt.title,
                    url: rt.url,
                    isActiveInWindow: rt.active,
                    isLoading: rt.loading,
                    isDuplicate: isDup,
                    heavyReason: reason,
                    sameHostCount: sameHost,
                    heaviness: level
                ))
            }

            items.sort { a, b in
                if a.heaviness != b.heaviness { return a.heaviness > b.heaviness }
                if a.isDuplicate != b.isDuplicate { return a.isDuplicate }
                if a.sameHostCount != b.sameHostCount { return a.sameHostCount > b.sameHostCount }
                if a.windowID != b.windowID { return a.windowID < b.windowID }
                return a.tabIndex < b.tabIndex
            }

            DispatchQueue.main.async {
                self.isChromeRunning = true
                self.permissionError = nil
                self.tabs = items
                self.windowCount = winIDs.count
                self.duplicateCount = dupCount
                self.isRefreshing = false
            }
        }
    }

    func focusTab(_ tab: ChromeTabItem) {
        let wid = Self.escapeAS(tab.windowID)
        let tid = Self.escapeAS(tab.tabID)
        setStatus("Focusing \(tab.displayTitle)…")
        bgQueue.async { [weak self] in
            guard let self else { return }
            let script = """
            tell application "Google Chrome"
                repeat with w in windows
                    if (id of w as text) is "\(wid)" then
                        set idx to 1
                        repeat with t in tabs of w
                            if (id of t as text) is "\(tid)" then
                                set active tab index of w to idx
                                set index of w to 1
                                activate
                                return "FOCUSED"
                            end if
                            set idx to idx + 1
                        end repeat
                    end if
                end repeat
                return "NOT_FOUND"
            end tell
            """
            let (code, out, err) = self.runAppleScript(script)
            let result = out.trimmingCharacters(in: .whitespacesAndNewlines)
            DispatchQueue.main.async {
                if code == 0 && result == "FOCUSED" {
                    if let chromeApp = NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == "com.google.Chrome" }) {
                        chromeApp.activate()
                    }
                    self.setStatus("Focused: \(tab.displayTitle)")
                } else if !err.isEmpty {
                    self.setStatus("Focus failed: \(err.trimmingCharacters(in: .whitespacesAndNewlines))")
                } else {
                    self.setStatus("Tab no longer open — refreshing…")
                    self.refreshTabs()
                }
            }
        }
    }

    func closeTab(_ tab: ChromeTabItem) {
        let wid = Self.escapeAS(tab.windowID)
        let tid = Self.escapeAS(tab.tabID)
        // Optimistic instant removal so the UI reacts in 0ms
        tabs.removeAll { $0.id == tab.id }
        setStatus("Closing \(tab.displayTitle)…")
        bgQueue.async { [weak self] in
            guard let self else { return }
            let script = """
            tell application "Google Chrome"
                repeat with w in windows
                    if (id of w as text) is "\(wid)" then
                        repeat with t in tabs of w
                            if (id of t as text) is "\(tid)" then
                                close t
                                return "CLOSED"
                            end if
                        end repeat
                    end if
                end repeat
                return "NOT_FOUND"
            end tell
            """
            let (code, out, err) = self.runAppleScript(script)
            let result = out.trimmingCharacters(in: .whitespacesAndNewlines)
            DispatchQueue.main.async {
                if code == 0 && result == "CLOSED" {
                    self.tabs.removeAll { $0.id == tab.id }
                    self.setStatus("Closed: \(tab.displayTitle)")
                } else if !err.isEmpty {
                    self.setStatus("Close failed: \(err.trimmingCharacters(in: .whitespacesAndNewlines))")
                } else {
                    self.setStatus("Tab already closed")
                }
                self.refreshAll()
            }
        }
    }

    func closeDuplicateTabs() {
        bgQueue.async { [weak self] in
            guard let self else { return }
            let script = """
            tell application "Google Chrome"
                set seenURLs to {}
                set closedCount to 0
                repeat with w in windows
                    set tCount to count of tabs of w
                    repeat with i from tCount to 1 by -1
                        set tURL to URL of tab i of w
                        if tURL is not "" and tURL does not start with "chrome://newtab" then
                            if seenURLs contains tURL then
                                close tab i of w
                                set closedCount to closedCount + 1
                            else
                                set end of seenURLs to tURL
                            end if
                        end if
                    end repeat
                end repeat
                return closedCount as text
            end tell
            """
            let (code, out, _) = self.runAppleScript(script)
            let count = Int(out.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
            DispatchQueue.main.async {
                if code == 0 {
                    self.setStatus("Closed \(count) duplicate tab(s)")
                }
                self.refreshAll()
            }
        }
    }

    func openChromeDiscards() {
        openChromeInternalURL("chrome://discards")
    }

    func openChromeMemorySaver() {
        openChromeInternalURL("chrome://settings/performance")
    }

    private func openChromeInternalURL(_ url: String) {
        let escaped = Self.escapeAS(url)
        bgQueue.async { [weak self] in
            let script = """
            tell application "Google Chrome"
                activate
                if (count of windows) = 0 then
                    make new window
                end if
                make new tab at end of tabs of front window with properties {URL:"\(escaped)"}
            end tell
            """
            _ = self?.runAppleScript(script)
            DispatchQueue.main.async {
                if let chromeApp = NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == "com.google.Chrome" }) {
                    chromeApp.activate()
                }
            }
        }
    }

    func openAutomationSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation") {
            NSWorkspace.shared.open(url)
        }
    }

    private func setStatus(_ msg: String) {
        lastMessage = msg
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.5) { [weak self] in
            if self?.lastMessage == msg { self?.lastMessage = nil }
        }
    }

    private static func escapeAS(_ value: String) -> String {
        value.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }

    private static func normalizeURL(_ url: String) -> String {
        let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("chrome://newtab") || trimmed == "about:blank" { return "" }
        return trimmed
    }

    private static func extractHost(_ url: String) -> String {
        guard let parsed = URL(string: url), let h = parsed.host, !h.isEmpty else { return "" }
        return h.replacingOccurrences(of: "^www\\.", with: "", options: .regularExpression).lowercased()
    }

    private static func classifyHeaviness(
        url: String,
        isDup: Bool,
        isLoading: Bool,
        sameHostCount: Int,
        extraDomains: [String: String]
    ) -> (TabHeavinessLevel, String?) {
        let lower = url.lowercased()
        for (pattern, label) in extraDomains {
            if !pattern.isEmpty && lower.contains(pattern.lowercased()) {
                return (.high, label)
            }
        }
        for entry in highWeightDomains {
            if lower.contains(entry.pattern) {
                return (.high, entry.label)
            }
        }
        for entry in medWeightDomains {
            if lower.contains(entry.pattern) {
                return (sameHostCount >= 3 || isDup ? .high : .medium, entry.label)
            }
        }
        if isDup || isLoading || sameHostCount >= 4 {
            return (.medium, nil)
        }
        return (.low, nil)
    }

    static func formatElapsed(_ raw: String) -> String {
        // ps etime formats: MM:SS, HH:MM:SS, DD-HH:MM:SS
        if let dashIdx = raw.firstIndex(of: "-") {
            let days = raw[..<dashIdx]
            return "\(days)d"
        }
        let parts = raw.split(separator: ":")
        if parts.count == 3, let h = Int(parts[0]) {
            return "\(h)h"
        }
        if parts.count == 2, let m = Int(parts[0]) {
            return "\(m)m"
        }
        return raw
    }

    private func runAppleScript(_ source: String) -> (Int32, String, String) {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        proc.arguments = ["-e", source]
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        do {
            try proc.run()
            let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
            let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            return (
                proc.terminationStatus,
                String(data: outData, encoding: .utf8) ?? "",
                String(data: errData, encoding: .utf8) ?? ""
            )
        } catch {
            return (-1, "", error.localizedDescription)
        }
    }
}
