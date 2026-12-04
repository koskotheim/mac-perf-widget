import Foundation
import Darwin
import AppKit
import IOKit.pwr_mgt
import Combine

struct SleepBlockerInfo: Equatable {
    let pid: Int32
    let name: String
}

enum ProcessCategory: String, Equatable {
    case system = "SYS"
    case docker = "DOCKER"
    case chromeTab = "TAB"
    case chromeExt = "EXT"
    case app = "APP"
    case dev = "DEV"
}

struct ProcessInfoItem: Identifiable, Equatable {
    let pid: Int32
    let uid: uid_t
    let cpuPercent: Double
    let rssMB: Double
    let name: String
    let friendlyName: String
    let summary: String
    let detail: String
    let category: ProcessCategory
    let elapsed: String
    let executablePath: String
    let isChromeRenderer: Bool
    let canTerminate: Bool

    var id: Int32 { pid }
    var isRootOrSystem: Bool { uid == 0 || uid < 500 }
}

enum ProcessSortMode: String, CaseIterable {
    case cpu = "CPU"
    case memory = "RAM"
}

struct ProcessDiagnostics: Equatable {
    let chromeMemGB: Double
    let chromeCPUPercent: Double
    let chromeProcCount: Int
    let heaviestChromeRenderer: ProcessInfoItem?
    let bluetoothdCPU: Double
    let windowServerCPU: Double
    let windowServerMemGB: Double
    let dockerVMCPU: Double
    let dockerVMMemGB: Double
    let sleepBlocker: SleepBlockerInfo?

    static let empty = ProcessDiagnostics(
        chromeMemGB: 0,
        chromeCPUPercent: 0,
        chromeProcCount: 0,
        heaviestChromeRenderer: nil,
        bluetoothdCPU: 0,
        windowServerCPU: 0,
        windowServerMemGB: 0,
        dockerVMCPU: 0,
        dockerVMMemGB: 0,
        sleepBlocker: nil
    )
}

struct SystemMetrics: Equatable {
    let cpuTotalPercent: Double
    let cpuUserPercent: Double
    let cpuSystemPercent: Double
    let loadAvg1m: Double
    let loadAvg5m: Double
    let coreCount: Int

    let memTotalGB: Double
    let memUsedGB: Double
    let memCompressedGB: Double
    let memWiredGB: Double
    let memUsedPercent: Double

    let swapUsedGB: Double
    let swapTotalGB: Double

    let diskFreeGB: Double
    let diskTotalGB: Double
    let diskUsedPercent: Double

    let netDownMBs: Double
    let netUpMBs: Double

    let diagnostics: ProcessDiagnostics

    let uptimeSeconds: TimeInterval

    var chromeMemGB: Double { diagnostics.chromeMemGB }
    var chromeCPUPercent: Double { diagnostics.chromeCPUPercent }
    var chromeProcCount: Int { diagnostics.chromeProcCount }

    var uptimeFormatted: String {
        let total = Int(uptimeSeconds)
        let days = total / 86400
        let hours = (total % 86400) / 3600
        let mins = (total % 3600) / 60
        if days > 0 { return "\(days)d \(hours)h" }
        if hours > 0 { return "\(hours)h \(mins)m" }
        return "\(mins)m"
    }

    static let empty = SystemMetrics(
        cpuTotalPercent: 0,
        cpuUserPercent: 0,
        cpuSystemPercent: 0,
        loadAvg1m: 0,
        loadAvg5m: 0,
        coreCount: ProcessInfo.processInfo.processorCount,
        memTotalGB: Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824.0,
        memUsedGB: 0,
        memCompressedGB: 0,
        memWiredGB: 0,
        memUsedPercent: 0,
        swapUsedGB: 0,
        swapTotalGB: 0,
        diskFreeGB: 0,
        diskTotalGB: 0,
        diskUsedPercent: 0,
        netDownMBs: 0,
        netUpMBs: 0,
        diagnostics: .empty,
        uptimeSeconds: 0
    )
}

final class SystemMonitor: ObservableObject {
    @Published private(set) var metrics: SystemMetrics = .empty
    @Published private(set) var cpuHistory: [Double] = []
    @Published private(set) var topProcesses: [ProcessInfoItem] = []
    @Published var processSort: ProcessSortMode = .cpu {
        didSet { refreshProcesses() }
    }

    /// Callback to deliver Chrome process snapshots from our single shared ps scan
    var onChromeProcessesSampled: (([ChromeProcessItem]) -> Void)?
    /// User-supplied custom process descriptions from config.json
    var customProcessDescriptions: [String: CustomProcessEntry] = [:]

    private var prevCPUTicks: (user: UInt64, system: UInt64, idle: UInt64, nice: UInt64)?
    private var prevNetBytes: (inBytes: UInt64, outBytes: UInt64, time: Date)?
    private var latestDiagnostics: ProcessDiagnostics = .empty
    private var cachedDisk: (freeGB: Double, totalGB: Double, usedPercent: Double, sampledAt: Date)?
    private var isScanningProcesses = false
    private var isSamplingMetrics = false
    private let maxHistory = 30
    private let metricsQueue = DispatchQueue(label: "local.kskotheim.sysmon.metrics", qos: .utility)
    private let bgQueue = DispatchQueue(label: "local.kskotheim.sysmon", qos: .utility)

    private static let protectedNames: Set<String> = [
        "ChargeWattageWidget", "launchd", "WindowServer", "loginwindow",
        "Finder", "Dock", "SystemUIServer", "ControlCenter", "kernel_task"
    ]

    init() {
        refreshMetrics()
        refreshProcesses()
    }

    /// Runs Mach/BSD/disk sampling off the main thread so UI interaction stays 60fps.
    func refreshMetrics() {
        metricsQueue.async { [weak self] in
            guard let self, !self.isSamplingMetrics else { return }
            self.isSamplingMetrics = true
            defer { self.isSamplingMetrics = false }

            let cpu = self.sampleCPU()
            let (load1, load5) = self.sampleLoadAvg()
            let mem = self.sampleMemory()
            let swap = self.sampleSwap()
            let disk = self.sampleDiskCached()
            let net = self.sampleNetwork()
            let uptime = ProcessInfo.processInfo.systemUptime
            let cores = ProcessInfo.processInfo.processorCount

            DispatchQueue.main.async {
                let next = SystemMetrics(
                    cpuTotalPercent: cpu.total,
                    cpuUserPercent: cpu.user,
                    cpuSystemPercent: cpu.system,
                    loadAvg1m: load1,
                    loadAvg5m: load5,
                    coreCount: cores,
                    memTotalGB: mem.totalGB,
                    memUsedGB: mem.usedGB,
                    memCompressedGB: mem.compressedGB,
                    memWiredGB: mem.wiredGB,
                    memUsedPercent: mem.usedPercent,
                    swapUsedGB: swap.usedGB,
                    swapTotalGB: swap.totalGB,
                    diskFreeGB: disk.freeGB,
                    diskTotalGB: disk.totalGB,
                    diskUsedPercent: disk.usedPercent,
                    netDownMBs: net.downMBs,
                    netUpMBs: net.upMBs,
                    diagnostics: self.latestDiagnostics,
                    uptimeSeconds: uptime
                )

                self.metrics = next
                self.cpuHistory.append(cpu.total)
                if self.cpuHistory.count > self.maxHistory {
                    self.cpuHistory.removeFirst(self.cpuHistory.count - self.maxHistory)
                }
            }
        }
    }

    func refreshProcesses() {
        guard !isScanningProcesses else { return }
        isScanningProcesses = true

        let sortMode = processSort
        let myUID = getuid()
        let myPID = getpid()
        let customDescriptions = customProcessDescriptions

        bgQueue.async { [weak self] in
            guard let self else { return }
            defer {
                DispatchQueue.main.async { self.isScanningProcesses = false }
            }

            let sleepBlocker = Self.detectSleepBlocker(myUID: myUID)

            let flag = sortMode == .cpu ? "-Arcwwwxo" : "-Amcwwwxo"
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/bin/ps")
            proc.arguments = [flag, "pid,uid,pcpu,rss,etime,args"]
            let pipe = Pipe()
            proc.standardOutput = pipe
            proc.standardError = FileHandle.nullDevice

            do {
                try proc.run()
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                proc.waitUntilExit()
                guard let output = String(data: data, encoding: .utf8) else { return }

                var items: [ProcessInfoItem] = []
                var chromeProcs: [ChromeProcessItem] = []
                var chromeRSSKB: Double = 0
                var chromeCPU: Double = 0
                var chromeCount = 0
                var heaviestChrome: ProcessInfoItem?
                var bluetoothdCPU: Double = 0
                var windowServerCPU: Double = 0
                var windowServerRSSKB: Double = 0
                var dockerVMCPU: Double = 0
                var dockerVMRSSKB: Double = 0

                for line in output.split(separator: "\n").dropFirst() {
                    let trimmed = line.trimmingCharacters(in: .whitespaces)
                    let parts = trimmed.split(maxSplits: 5, omittingEmptySubsequences: true, whereSeparator: { $0.isWhitespace })
                    guard parts.count == 6,
                          let pid = Int32(parts[0]),
                          let uid = uid_t(parts[1]),
                          let cpu = Double(parts[2]),
                          let rssKB = Double(parts[3]) else { continue }
                    let etimeRaw = String(parts[4])
                    let elapsed = ChromeManager.formatElapsed(etimeRaw)
                    let args = String(parts[5])
                    let execPath = Self.extractExecutablePath(from: args)
                    let displayName = (execPath as NSString).lastPathComponent
                    let rssMB = rssKB / 1024.0
                    let isChrome = args.contains("Google Chrome")
                    let isRenderer = isChrome && args.contains("--type=renderer") && !args.contains("--extension-process")
                    let canKill = (uid == myUID) && (pid != myPID) && !Self.protectedNames.contains(displayName)

                    if isChrome {
                        chromeRSSKB += rssKB
                        chromeCPU += cpu
                        chromeCount += 1

                        if !args.contains("chrome_crashpad_handler") {
                            let kind: ChromeProcessKind
                            if args.contains("--extension-process") {
                                kind = .ext
                            } else if args.contains("--type=renderer") {
                                kind = .tab
                            } else if args.contains("--type=gpu-process") {
                                kind = .gpu
                            } else if args.contains("--utility-sub-type=network") {
                                kind = .network
                            } else if args.contains("--type=utility") {
                                kind = .utility
                            } else {
                                kind = .browser
                            }
                            chromeProcs.append(ChromeProcessItem(
                                pid: pid,
                                kind: kind,
                                cpuPercent: cpu,
                                rssMB: rssMB,
                                elapsed: elapsed
                            ))
                        }
                    }

                    if isRenderer && canKill {
                        let meta = Self.describeProcess(name: displayName, path: execPath, args: args, uid: uid, custom: customDescriptions)
                        let candidate = ProcessInfoItem(
                            pid: pid, uid: uid, cpuPercent: cpu, rssMB: rssMB,
                            name: displayName, friendlyName: meta.friendlyName,
                            summary: meta.summary, detail: meta.detail,
                            category: meta.category, elapsed: elapsed,
                            executablePath: execPath, isChromeRenderer: true, canTerminate: true
                        )
                        if let current = heaviestChrome {
                            let curScore = current.rssMB + current.cpuPercent * 25.0
                            let candScore = candidate.rssMB + candidate.cpuPercent * 25.0
                            if candScore > curScore { heaviestChrome = candidate }
                        } else {
                            heaviestChrome = candidate
                        }
                    }

                    if displayName == "bluetoothd" {
                        bluetoothdCPU += cpu
                    } else if displayName == "WindowServer" {
                        windowServerCPU += cpu
                        windowServerRSSKB += rssKB
                    } else if displayName == "com.apple.Virtualization.VirtualMachine" || args.contains("com.docker.backend") {
                        dockerVMCPU += cpu
                        dockerVMRSSKB += rssKB
                    }

                    if items.count < 22 {
                        let meta = Self.describeProcess(name: displayName, path: execPath, args: args, uid: uid, custom: customDescriptions)
                        items.append(ProcessInfoItem(
                            pid: pid,
                            uid: uid,
                            cpuPercent: cpu,
                            rssMB: rssMB,
                            name: displayName,
                            friendlyName: meta.friendlyName,
                            summary: meta.summary,
                            detail: meta.detail,
                            category: meta.category,
                            elapsed: elapsed,
                            executablePath: execPath,
                            isChromeRenderer: isRenderer,
                            canTerminate: canKill
                        ))
                    }
                }

                let diag = ProcessDiagnostics(
                    chromeMemGB: chromeRSSKB / 1_048_576.0,
                    chromeCPUPercent: chromeCPU,
                    chromeProcCount: chromeCount,
                    heaviestChromeRenderer: heaviestChrome,
                    bluetoothdCPU: bluetoothdCPU,
                    windowServerCPU: windowServerCPU,
                    windowServerMemGB: windowServerRSSKB / 1_048_576.0,
                    dockerVMCPU: dockerVMCPU,
                    dockerVMMemGB: dockerVMRSSKB / 1_048_576.0,
                    sleepBlocker: sleepBlocker
                )

                DispatchQueue.main.async {
                    if self.topProcesses != items {
                        self.topProcesses = items
                    }
                    self.latestDiagnostics = diag
                    self.onChromeProcessesSampled?(chromeProcs)
                }
            } catch {
                // Ignore transient errors
            }
        }
    }

    /// Generic macOS keep-awake / sleep-blocker detection via IOKit IOPMCopyAssertionsByProcess.
    /// Catches Amphetamine, caffeinate, KeepingYouAwake, Lungo, etc. without hardcoding a single app.
    private static func detectSleepBlocker(myUID: uid_t) -> SleepBlockerInfo? {
        var ref: Unmanaged<CFDictionary>?
        guard IOPMCopyAssertionsByProcess(&ref) == kIOReturnSuccess,
              let dict = ref?.takeRetainedValue() as? [NSNumber: [[String: Any]]] else {
            return nil
        }

        let ignoreNames: Set<String> = [
            "powerd", "WindowServer", "coreaudiod", "bluetoothd", "mds", "mds_stores",
            "backupd", "UserEventAgent", "Google Chrome", "Safari", "Firefox", "Arc", "Electron"
        ]
        let knownKeepAwake: Set<String> = [
            "Amphetamine", "caffeinate", "KeepingYouAwake", "Lungo", "Caffeinated", "Owly", "Caffeine"
        ]

        var fallback: SleepBlockerInfo?

        for (pidNum, assertions) in dict {
            let pid = pidNum.int32Value
            guard pid > 1 else { continue }
            for a in assertions {
                let type = (a["AssertType"] as? String) ?? ""
                let isSleepBlock = type == "PreventUserIdleSystemSleep" || type == "PreventUserIdleDisplaySleep"
                guard isSleepBlock else { continue }

                let procName = (a["Process Name"] as? String)
                    ?? NSRunningApplication(processIdentifier: pid)?.localizedName
                    ?? ""
                guard !procName.isEmpty, !ignoreNames.contains(procName) else { continue }

                if knownKeepAwake.contains(procName) {
                    return SleepBlockerInfo(pid: pid, name: procName)
                }
                // Check if assertion has been held for > 2 hours
                if let startTime = a["AssertionTrueSince"] as? Date,
                   Date().timeIntervalSince(startTime) > 7200 {
                    fallback = SleepBlockerInfo(pid: pid, name: procName)
                }
            }
        }
        return fallback
    }

    // MARK: - Human-Readable Process Descriptions

    private static func describeProcess(
        name: String,
        path: String,
        args: String,
        uid: uid_t,
        custom: [String: CustomProcessEntry]
    ) -> (friendlyName: String, summary: String, detail: String, category: ProcessCategory) {
        // 0. User-configured custom process description from config.json
        if let entry = custom[name] {
            let cat = ProcessCategory(rawValue: entry.category?.uppercased() ?? "") ?? .app
            return (
                entry.friendlyName,
                entry.summary,
                entry.detail ?? entry.summary,
                cat
            )
        }
        // 1. Chrome process subtypes
        if args.contains("Google Chrome") {
            if args.contains("--extension-process") {
                return ("Chrome Extension", "Browser extension process", "Runs an installed Chrome extension. Safe to kill — Chrome will automatically restart it cleanly.", .chromeExt)
            }
            if args.contains("--type=renderer") {
                return ("Chrome Tab Renderer", "Web page(s) in Chrome", "Renders one or more browser tabs. Safe to kill — frees RAM immediately and marks that tab 'Aw, Snap!' without losing its URL.", .chromeTab)
            }
            if args.contains("--type=gpu-process") {
                return ("Chrome GPU Process", "Browser graphics & video", "Handles hardware-accelerated page rendering, Canvas/WebGL, and video decoding for Chrome.", .app)
            }
            if args.contains("--utility-sub-type=network") {
                return ("Chrome Network", "Browser HTTP/TLS traffic", "Handles network requests, cookies, and TLS connections for all Chrome tabs.", .app)
            }
            if name == "Google Chrome" {
                return ("Google Chrome", "Main browser process", "Coordinates all Chrome windows, tabs, UI, and bookmarks. Quitting closes all Chrome windows.", .app)
            }
            return ("Chrome Helper", "Browser helper service", "Background utility process supporting Chrome (storage, audio, or media).", .app)
        }

        // 2. Known macOS system & developer daemons
        switch name {
        case "WindowServer":
            return ("WindowServer", "macOS display & graphics engine", "Draws every window, blur, cursor, and external monitor frame. High usage happens after weeks of uptime or dual displays. Rebooting resets it.", .system)
        case "kernel_task":
            return ("kernel_task", "macOS core OS kernel", "Manages CPU, memory, hardware, and thermal protection. Spikes intentionally when the Mac is overheating to cool down the CPU.", .system)
        case "com.apple.Virtualization.VirtualMachine":
            return ("Docker / Linux VM", "Virtualized Linux kernel & containers", "Apple Virtualization framework running your Docker Desktop containers. Stop unused stacks in the Docker tab to free RAM & CPU.", .docker)
        case "com.docker.backend":
            return ("Docker Backend", "Docker Desktop controller", "Coordinates Docker container networking, file sharing, and image management.", .docker)
        case "bluetoothd":
            return ("Bluetooth Daemon", "macOS wireless Bluetooth service", "Manages Bluetooth headphones, mice, and controllers. Can loop at high CPU after long uptime — use 'Restart Bluetooth' in the Fix tab.", .system)
        case "mds", "mds_stores", "mdworker_shared", "mdworker":
            return ("Spotlight Indexing", "macOS file search indexer", "Indexes files on disk so Spotlight & Finder search stay fast. Usually settles down after indexing finishes.", .system)
        case "coreduetd":
            return ("macOS Activity Service", "Handoff & power scheduling", "Tracks app activity for Continuity/Handoff, Screen Time, and intelligent background scheduling.", .system)
        case "launchd":
            return ("launchd", "macOS service supervisor", "Root process (PID 1) that launches and keeps all system & background services running.", .system)
        case "logd":
            return ("System Logger", "macOS unified logging daemon", "Collects diagnostic logs from macOS and running apps.", .system)
        case "TouchBarServer":
            return ("Touch Bar Service", "MacBook Pro Touch Bar driver", "Renders controls and handles touch input on the Touch Bar.", .system)
        case "com.apple.AppleUserHIDDrivers":
            return ("Input Device Driver", "Keyboard, trackpad & USB HID", "macOS DriverKit driver handling keyboard, mouse, and trackpad input.", .system)
        case "coreaudiod":
            return ("macOS Audio Engine", "System sound & microphone", "Mixes and routes audio between apps, speakers, headphones, and microphones.", .system)
        case "AppleSpell":
            return ("Spell Checker", "macOS text & spell checking", "Provides system-wide autocorrect and spell checking across apps.", .system)
        case "VTDecoderXPCService":
            return ("Video Decoder", "Hardware video acceleration", "Decodes H.264/HEVC/VP9 video streams for browsers and media players.", .system)
        case "MTLCompilerService":
            return ("Metal GPU Compiler", "Graphics shader compiler", "Compiles GPU shaders on demand for apps and games.", .system)
        case "Finder":
            return ("Finder", "macOS desktop & file manager", "Manages Desktop icons, file browsing windows, and mounted drives.", .system)
        case "Dock":
            return ("Dock", "macOS Dock & Mission Control", "Runs the Dock, Spaces switching, and Mission Control animations.", .system)
        case "ControlCenter":
            return ("Control Center", "macOS menu bar controls", "Manages Wi-Fi, Bluetooth, Sound, and Display controls in the menu bar.", .system)
        case "Spotlight":
            return ("Spotlight", "macOS quick search UI", "Handles Cmd+Space search bar UI and suggestions.", .system)
        case "language_server":
            return ("Language Server", "IDE code analysis & AI engine", "Background language/AI server powering code intelligence, diagnostics, and tooling.", .dev)
        case "node":
            return ("Node.js", "JavaScript / TypeScript runtime", "Runs a local dev server, build watcher, CLI tool, or MCP server.", .dev)
        case "python", "python3", "Python":
            return ("Python", "Python runtime process", "Runs a Python script, dev server, or background automation tool.", .dev)
        case "uv":
            return ("uv (Python)", "Python package & tool runner", "Fast Python runner executing a local CLI or MCP server.", .dev)
        case "cloud-sql-proxy":
            return ("Cloud SQL Proxy", "Google Cloud DB tunnel", "Maintains an encrypted local tunnel to a Google Cloud SQL database.", .dev)
        case "claude":
            return ("Claude CLI", "Terminal AI coding agent", "Anthropic Claude Code CLI session running in a terminal.", .dev)
        case "SteerMouse Manager":
            return ("SteerMouse", "Custom mouse driver", "Applies custom mouse sensitivity, scroll, and button mappings.", .app)
        case "Amphetamine":
            return ("Amphetamine", "Keep-awake utility", "Prevents macOS and your display from going to sleep.", .app)
        default:
            break
        }

        // 3. Extract enclosing .app bundle name (e.g. /Applications/Slack.app/... -> "Slack")
        if let appBundle = extractAppBundleName(from: path) {
            if name.localizedCaseInsensitiveContains("Renderer") {
                return ("\(appBundle) (UI)", "App webview / renderer process", "Electron/WebView interface renderer for \(appBundle). Safe to quit if stuck.", .app)
            }
            if name.localizedCaseInsensitiveContains("Helper") {
                return ("\(appBundle) Helper", "App background helper", "Helper process (GPU, network, or worker) for \(appBundle).", .app)
            }
            return (appBundle, "Desktop application", "User application running from \(appBundle).app.", .app)
        }

        // 4. Fallback by path / UID
        if path.hasPrefix("/System/") || path.hasPrefix("/usr/libexec/") || path.hasPrefix("/usr/sbin/") || uid == 0 || uid < 500 {
            return (name, "macOS system service", "Built-in macOS background daemon or framework service.", .system)
        }

        return (name, "User background process", "Background CLI tool or helper running under your user account.", .dev)
    }

    private static func extractAppBundleName(from path: String) -> String? {
        guard let range = path.range(of: ".app/") ?? path.range(of: ".app", options: .backwards) else {
            return nil
        }
        let prefix = String(path[..<range.lowerBound])
        let last = (prefix as NSString).lastPathComponent
        return last.isEmpty ? nil : last
    }

    private static func extractExecutablePath(from args: String) -> String {
        if let flagRange = args.range(of: " -") {
            return String(args[..<flagRange.lowerBound])
        }
        if args.hasPrefix("/Applications/") || args.hasPrefix("/System/") || args.hasPrefix("/Library/") {
            if let macosRange = args.range(of: "/Contents/MacOS/") {
                let after = args[macosRange.upperBound...]
                if let sp = after.range(of: "  ") {
                    return String(args[..<sp.lowerBound])
                }
                return args
            }
        }
        return args.split(separator: " ", maxSplits: 1).first.map(String.init) ?? args
    }

    func revealInFinder(_ item: ProcessInfoItem) {
        // Prefer revealing the enclosing .app bundle if it's inside one
        var targetPath = item.executablePath
        if let range = targetPath.range(of: ".app/") {
            targetPath = String(targetPath[..<range.lowerBound]) + ".app"
        }
        let url = URL(fileURLWithPath: targetPath)
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    func terminateProcess(_ item: ProcessInfoItem) {
        guard item.canTerminate else { return }
        kill(item.pid, SIGTERM)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            self?.refreshProcesses()
            self?.refreshMetrics()
        }
    }

    func terminatePID(_ pid: Int32) {
        guard pid != getpid() else { return }
        kill(pid, SIGTERM)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            self?.refreshProcesses()
            self?.refreshMetrics()
        }
    }

    func quitAppByPID(_ pid: Int32, name: String, completion: @escaping (String) -> Void) {
        guard pid > 1 && pid != getpid() else { return }
        if let app = NSRunningApplication(processIdentifier: pid) {
            app.terminate()
        } else {
            kill(pid, SIGTERM)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
            self?.refreshProcesses()
            completion("Quit \(name) — sleep assertions cleared")
        }
    }

    func restartBluetoothDaemon(completion: @escaping (String) -> Void) {
        bgQueue.async {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            proc.arguments = ["-e", #"do shell script "/usr/bin/killall -9 bluetoothd" with administrator privileges"#]
            proc.standardOutput = FileHandle.nullDevice
            proc.standardError = FileHandle.nullDevice
            do {
                try proc.run()
                proc.waitUntilExit()
                let ok = proc.terminationStatus == 0
                DispatchQueue.main.async { [weak self] in
                    self?.refreshProcesses()
                    completion(ok ? "Restarted bluetoothd daemon" : "Bluetooth restart cancelled")
                }
            } catch {
                DispatchQueue.main.async {
                    completion("Failed to restart bluetoothd")
                }
            }
        }
    }

    func promptSystemRestart(completion: @escaping (String) -> Void) {
        bgQueue.async {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            proc.arguments = ["-e", #"tell application "loginwindow" to «event aevtrrst»"#]
            proc.standardOutput = FileHandle.nullDevice
            proc.standardError = FileHandle.nullDevice
            try? proc.run()
            proc.waitUntilExit()
            DispatchQueue.main.async {
                completion("Opened macOS Restart dialog")
            }
        }
    }

    // MARK: - Native Mach / BSD Samplers

    private func sampleCPU() -> (total: Double, user: Double, system: Double) {
        var cpuInfo = host_cpu_load_info()
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info_data_t>.stride / MemoryLayout<integer_t>.stride)
        let result = withUnsafeMutablePointer(to: &cpuInfo) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, intPtr, &count)
            }
        }
        guard result == KERN_SUCCESS else { return (0, 0, 0) }

        let user = UInt64(cpuInfo.cpu_ticks.0)
        let system = UInt64(cpuInfo.cpu_ticks.1)
        let idle = UInt64(cpuInfo.cpu_ticks.2)
        let nice = UInt64(cpuInfo.cpu_ticks.3)

        defer { prevCPUTicks = (user, system, idle, nice) }

        guard let prev = prevCPUTicks else { return (0, 0, 0) }
        let dUser = user >= prev.user ? user - prev.user : 0
        let dSys = system >= prev.system ? system - prev.system : 0
        let dIdle = idle >= prev.idle ? idle - prev.idle : 0
        let dNice = nice >= prev.nice ? nice - prev.nice : 0
        let dTotal = dUser + dSys + dIdle + dNice
        guard dTotal > 0 else { return (0, 0, 0) }

        let userPct = Double(dUser + dNice) / Double(dTotal) * 100.0
        let sysPct = Double(dSys) / Double(dTotal) * 100.0
        return (min(100, userPct + sysPct), userPct, sysPct)
    }

    private func sampleLoadAvg() -> (Double, Double) {
        var loads = [Double](repeating: 0, count: 3)
        getloadavg(&loads, 3)
        return (loads[0], loads[1])
    }

    private func sampleMemory() -> (totalGB: Double, usedGB: Double, compressedGB: Double, wiredGB: Double, usedPercent: Double) {
        let totalBytes = Double(ProcessInfo.processInfo.physicalMemory)
        let totalGB = totalBytes / 1_073_741_824.0

        var pageSize: vm_size_t = 0
        host_page_size(mach_host_self(), &pageSize)
        let ps = Double(pageSize)

        var vmStats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.stride / MemoryLayout<integer_t>.stride)
        let result = withUnsafeMutablePointer(to: &vmStats) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                host_statistics64(mach_host_self(), HOST_VM_INFO64, intPtr, &count)
            }
        }
        guard result == KERN_SUCCESS else {
            return (totalGB, 0, 0, 0, 0)
        }

        let appPages = vmStats.internal_page_count > vmStats.purgeable_count
            ? (vmStats.internal_page_count - vmStats.purgeable_count)
            : vmStats.active_count
        let appBytes = Double(appPages) * ps
        let wiredBytes = Double(vmStats.wire_count) * ps
        let compBytes = Double(vmStats.compressor_page_count) * ps
        let usedBytes = min(totalBytes, appBytes + wiredBytes + compBytes)

        let usedGB = usedBytes / 1_073_741_824.0
        let compGB = compBytes / 1_073_741_824.0
        let wiredGB = wiredBytes / 1_073_741_824.0
        let pct = totalBytes > 0 ? (usedBytes / totalBytes * 100.0) : 0
        return (totalGB, usedGB, compGB, wiredGB, pct)
    }

    private func sampleSwap() -> (usedGB: Double, totalGB: Double) {
        var swap = xsw_usage()
        var size = MemoryLayout<xsw_usage>.stride
        guard sysctlbyname("vm.swapusage", &swap, &size, nil, 0) == 0 else {
            return (0, 0)
        }
        return (
            Double(swap.xsu_used) / 1_073_741_824.0,
            Double(swap.xsu_total) / 1_073_741_824.0
        )
    }

    private func sampleDiskCached() -> (freeGB: Double, totalGB: Double, usedPercent: Double) {
        let now = Date()
        if let cached = cachedDisk, now.timeIntervalSince(cached.sampledAt) < 30.0 {
            return (cached.freeGB, cached.totalGB, cached.usedPercent)
        }
        let url = URL(fileURLWithPath: "/")
        guard let values = try? url.resourceValues(forKeys: [
            .volumeTotalCapacityKey,
            .volumeAvailableCapacityForImportantUsageKey,
            .volumeAvailableCapacityKey
        ]) else {
            return (0, 0, 0)
        }
        let total = Double(values.volumeTotalCapacity ?? 0)
        let avail = Double(values.volumeAvailableCapacityForImportantUsage ?? Int64(values.volumeAvailableCapacity ?? 0))
        guard total > 0 else { return (0, 0, 0) }
        let freeGB = avail / 1_000_000_000.0
        let totalGB = total / 1_000_000_000.0
        let usedPct = max(0, min(100, (total - avail) / total * 100.0))
        cachedDisk = (freeGB, totalGB, usedPct, now)
        return (freeGB, totalGB, usedPct)
    }

    private func sampleNetwork() -> (downMBs: Double, upMBs: Double) {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let firstAddr = ifaddr else { return (0, 0) }
        defer { freeifaddrs(ifaddr) }

        var totalIn: UInt64 = 0
        var totalOut: UInt64 = 0

        var ptr: UnsafeMutablePointer<ifaddrs>? = firstAddr
        while let current = ptr {
            let flags = Int32(current.pointee.ifa_flags)
            let isUp = (flags & IFF_UP) != 0
            let isLoopback = (flags & IFF_LOOPBACK) != 0
            if isUp && !isLoopback,
               let addr = current.pointee.ifa_addr,
               addr.pointee.sa_family == UInt8(AF_LINK),
               let data = current.pointee.ifa_data {
                let ifData = data.assumingMemoryBound(to: if_data.self).pointee
                totalIn &+= UInt64(ifData.ifi_ibytes)
                totalOut &+= UInt64(ifData.ifi_obytes)
            }
            ptr = current.pointee.ifa_next
        }

        let now = Date()
        defer { prevNetBytes = (totalIn, totalOut, now) }

        guard let prev = prevNetBytes else { return (0, 0) }
        let dt = now.timeIntervalSince(prev.time)
        guard dt > 0.1 else { return (0, 0) }

        let dIn = totalIn >= prev.inBytes ? totalIn - prev.inBytes : 0
        let dOut = totalOut >= prev.outBytes ? totalOut - prev.outBytes : 0
        return (
            Double(dIn) / dt / 1_048_576.0,
            Double(dOut) / dt / 1_048_576.0
        )
    }
}
