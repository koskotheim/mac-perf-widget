import Foundation
import SwiftUI
import Combine

// MARK: - Plugin Manifest & Output Schema

struct PluginManifest: Codable, Identifiable, Equatable {
    let id: String
    let title: String
    let icon: String
    let command: [String]
    let detectPath: String?
    let intervalSeconds: Double?
    let onlyWhenTabActive: Bool?
    let showSummaryCard: Bool?
    let enabled: Bool?

    var effectiveInterval: TimeInterval { max(5.0, intervalSeconds ?? 20.0) }
    var isEnabled: Bool { enabled ?? true }
    var wantsSummaryCard: Bool { showSummaryCard ?? true }
    var pollOnlyWhenActive: Bool { onlyWhenTabActive ?? false }
}

struct PluginActionSpec: Codable, Identifiable, Equatable {
    let id: String?
    let label: String
    let icon: String?
    let tint: String?
    let command: [String]
    let confirm: Bool?

    var stableID: String { id ?? "\(label):\(command.joined(separator: " "))" }
    var needsConfirm: Bool { confirm ?? false }
}

struct PluginListItem: Codable, Identifiable, Equatable {
    let id: String
    let title: String
    let subtitle: String?
    let detail: String?
    let status: String? // ok, warn, error, idle
    let tag: String?
    let actions: [PluginActionSpec]?
}

struct PluginRecommendationSpec: Codable, Identifiable, Equatable {
    let id: String?
    let severity: String? // critical, warning, tip
    let icon: String?
    let title: String
    let detail: String
    let actions: [PluginActionSpec]?

    var stableID: String { id ?? title }
}

struct PluginPayload: Codable, Equatable {
    let badge: String?
    let badgeColor: String?
    let summary: String?
    let subtitle: String?
    let items: [PluginListItem]?
    let recommendations: [PluginRecommendationSpec]?
}

struct LoadedPlugin: Identifiable, Equatable {
    let manifest: PluginManifest
    let directoryURL: URL
    var payload: PluginPayload?
    var lastError: String?
    var lastUpdated: Date?

    var id: String { manifest.id }
}

// MARK: - Plugin Manager

final class PluginManager: ObservableObject {
    @Published private(set) var plugins: [LoadedPlugin] = []
    @Published private(set) var busyActionKey: String?
    @Published private(set) var lastMessage: String?

    private let bgQueue = DispatchQueue(label: "local.kskotheim.plugins", qos: .utility)
    private var lastPolledAt: [String: Date] = [:]
    private var inFlightIDs: Set<String> = []

    init() {
        reloadPlugins()
    }

    func reloadPlugins() {
        ConfigStore.ensureDirectoriesAndDefaultConfig()
        let dir = ConfigStore.pluginsDirURL
        let fm = FileManager.default

        var discovered: [LoadedPlugin] = []

        // Discover both ~/.config/mac-perf-widget/plugins/*.json and plugins/<name>/*.json
        if let entries = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) {
            for entry in entries.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                let isDir = (try? entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                if isDir {
                    if let subEntries = try? fm.contentsOfDirectory(at: entry, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
                        for sub in subEntries where sub.pathExtension == "json" {
                            if let loaded = Self.loadManifest(from: sub) {
                                discovered.append(loaded)
                            }
                        }
                    }
                } else if entry.pathExtension == "json" {
                    if let loaded = Self.loadManifest(from: entry) {
                        discovered.append(loaded)
                    }
                }
            }
        }

        // Deduplicate by plugin id
        var seen = Set<String>()
        let unique = discovered.filter { seen.insert($0.id).inserted }

        DispatchQueue.main.async {
            self.plugins = unique
            self.lastPolledAt = [:]
            for plugin in unique where !plugin.manifest.pollOnlyWhenActive {
                self.pollPlugin(id: plugin.id, force: true)
            }
        }
    }

    private static func loadManifest(from fileURL: URL) -> LoadedPlugin? {
        guard let data = try? Data(contentsOf: fileURL),
              let manifest = try? JSONDecoder().decode(PluginManifest.self, from: data),
              manifest.isEnabled,
              !manifest.command.isEmpty else {
            return nil
        }
        if let detect = manifest.detectPath, !detect.isEmpty {
            let expanded = (detect as NSString).expandingTildeInPath
            if !FileManager.default.fileExists(atPath: expanded) {
                return nil
            }
        }
        return LoadedPlugin(manifest: manifest, directoryURL: fileURL.deletingLastPathComponent())
    }

    func pollDuePlugins(activePluginID: String?) {
        let now = Date()
        for plugin in plugins {
            let isActive = (plugin.id == activePluginID)
            if plugin.manifest.pollOnlyWhenActive && !isActive { continue }
            let interval = isActive ? min(plugin.manifest.effectiveInterval, 10.0) : plugin.manifest.effectiveInterval
            if let last = lastPolledAt[plugin.id], now.timeIntervalSince(last) < interval {
                continue
            }
            pollPlugin(id: plugin.id, force: false)
        }
    }

    func pollPlugin(id: String, force: Bool = true) {
        guard let plugin = plugins.first(where: { $0.id == id }) else { return }
        if !force && inFlightIDs.contains(id) { return }
        inFlightIDs.insert(id)
        lastPolledAt[id] = Date()

        bgQueue.async { [weak self] in
            guard let self else { return }
            defer {
                DispatchQueue.main.async { self.inFlightIDs.remove(id) }
            }

            let (code, stdout, stderr) = self.execute(
                command: plugin.manifest.command,
                cwd: plugin.directoryURL,
                timeout: 8.0
            )

            DispatchQueue.main.async {
                guard let idx = self.plugins.firstIndex(where: { $0.id == id }) else { return }
                if code == 0, let data = stdout.data(using: .utf8),
                   let decoded = try? JSONDecoder().decode(PluginPayload.self, from: data) {
                    if self.plugins[idx].payload != decoded {
                        self.plugins[idx].payload = decoded
                    }
                    self.plugins[idx].lastError = nil
                    self.plugins[idx].lastUpdated = Date()
                } else {
                    let msg = !stderr.isEmpty ? stderr : (stdout.isEmpty ? "Plugin exited with code \(code)" : "Invalid JSON from plugin")
                    self.plugins[idx].lastError = msg.trimmingCharacters(in: .whitespacesAndNewlines)
                }
            }
        }
    }

    func runAction(pluginID: String, action: PluginActionSpec, completion: ((String) -> Void)? = nil) {
        guard let plugin = plugins.first(where: { $0.id == pluginID }), !action.command.isEmpty else { return }
        let key = "\(pluginID):\(action.stableID)"
        DispatchQueue.main.async {
            self.busyActionKey = key
            self.setMessage("Running \(action.label)…")
        }

        bgQueue.async { [weak self] in
            guard let self else { return }
            let (code, stdout, stderr) = self.execute(
                command: action.command,
                cwd: plugin.directoryURL,
                timeout: 15.0
            )
            let outLine = stdout.split(separator: "\n").last.map(String.init) ?? ""
            let errLine = stderr.split(separator: "\n").last.map(String.init) ?? ""
            let msg: String
            if code == 0 {
                msg = outLine.isEmpty ? "\(action.label) done" : outLine
            } else {
                msg = errLine.isEmpty ? "\(action.label) failed (exit \(code))" : errLine
            }

            DispatchQueue.main.async {
                if self.busyActionKey == key { self.busyActionKey = nil }
                self.setMessage(msg)
                completion?(msg)
                self.pollPlugin(id: pluginID, force: true)
            }
        }
    }

    func recommendations() -> [RecommendationItem] {
        var result: [RecommendationItem] = []
        for plugin in plugins {
            guard let recs = plugin.payload?.recommendations else { continue }
            for spec in recs {
                let sev: RecommendationSeverity = {
                    switch spec.severity?.lowercased() {
                    case "critical": return .critical
                    case "warning": return .warning
                    default: return .tip
                    }
                }()
                let mappedActions: [RecommendationAction] = (spec.actions ?? []).map { act in
                    RecommendationAction(
                        id: "plugin:\(plugin.id):\(act.stableID)",
                        label: act.label,
                        icon: act.icon ?? "play.fill",
                        tint: Self.parseColor(act.tint) ?? .cyan,
                        kind: .runPluginAction(pluginID: plugin.id, action: act)
                    )
                }
                result.append(RecommendationItem(
                    id: "plugin:\(plugin.id):\(spec.stableID)",
                    severity: sev,
                    icon: spec.icon ?? plugin.manifest.icon,
                    title: spec.title,
                    detail: spec.detail,
                    actions: mappedActions.isEmpty
                        ? [RecommendationAction(
                            id: "plugin:\(plugin.id):open",
                            label: "Open \(plugin.manifest.title)",
                            icon: plugin.manifest.icon,
                            tint: .cyan,
                            kind: .navigateTab(.plugin(plugin.id))
                        )]
                        : mappedActions
                ))
            }
        }
        return result
    }

    static func parseColor(_ name: String?) -> Color? {
        switch name?.lowercased() {
        case "red": return .red
        case "orange": return .orange
        case "yellow": return .yellow
        case "green": return .green
        case "blue": return .blue
        case "cyan": return .cyan
        case "purple": return .purple
        case "teal": return .teal
        case "gray", "grey": return .gray
        default: return nil
        }
    }

    private func setMessage(_ msg: String) {
        lastMessage = msg
        DispatchQueue.main.asyncAfter(deadline: .now() + 4.0) { [weak self] in
            if self?.lastMessage == msg { self?.lastMessage = nil }
        }
    }

    private func execute(command: [String], cwd: URL, timeout: TimeInterval) -> (Int32, String, String) {
        guard let first = command.first else { return (-1, "", "Empty command") }
        let resolvedExec: String
        let args: [String]

        if first.hasPrefix("./") || first.hasPrefix("../") {
            resolvedExec = cwd.appendingPathComponent(first).standardizedFileURL.path
            args = Array(command.dropFirst())
        } else if first.hasPrefix("/") {
            resolvedExec = first
            args = Array(command.dropFirst())
        } else {
            // Resolve via /usr/bin/env with standard macOS Homebrew + system PATH
            resolvedExec = "/usr/bin/env"
            args = command
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: resolvedExec)
        proc.arguments = args
        proc.currentDirectoryURL = cwd

        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:/Applications/Docker.app/Contents/Resources/bin"
        proc.environment = env

        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        do {
            try proc.run()
        } catch {
            return (-1, "", error.localizedDescription)
        }

        // Enforce timeout so a hung user plugin never stalls the monitor
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        timer.schedule(deadline: .now() + timeout)
        timer.setEventHandler {
            if proc.isRunning { proc.terminate() }
        }
        timer.resume()

        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        timer.cancel()

        return (
            proc.terminationStatus,
            String(data: outData, encoding: .utf8) ?? "",
            String(data: errData, encoding: .utf8) ?? ""
        )
    }
}
