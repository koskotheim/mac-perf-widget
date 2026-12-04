import Foundation
import AppKit

enum ModuleToggle: String, Codable {
    case auto
    case enabled
    case disabled
}

struct CustomProcessEntry: Codable, Equatable {
    let friendlyName: String
    let summary: String
    let detail: String?
    let category: String? // SYS, DOCKER, TAB, EXT, APP, DEV
}

struct ThresholdConfig: Codable, Equatable {
    var cpuThrottlePercent: Int = 95
    var swapWarningGB: Double = 4.0
    var swapCriticalGB: Double = 10.0
    var chromeRamWarningGB: Double = 4.5
    var chromeRendererWarningMB: Double = 1000.0
    var dockerContainerWarningCount: Int = 8
    var bluetoothdCpuPercent: Double = 8.0
    var uptimeWarningDays: Int = 14
    var sleepBlockerUptimeDays: Int = 3
    var diskWarningPercent: Double = 85.0
}

struct BuiltinModulesConfig: Codable, Equatable {
    var docker: ModuleToggle = .auto
    var chrome: ModuleToggle = .auto
}

struct WidgetConfig: Codable, Equatable {
    var refreshIntervalSeconds: Double = 2.5
    var modules: BuiltinModulesConfig = BuiltinModulesConfig()
    var thresholds: ThresholdConfig = ThresholdConfig()
    var customProcessDescriptions: [String: CustomProcessEntry] = [:]
    var extraHeavyChromeDomains: [String: String] = [:]

    static let `default` = WidgetConfig()
}

final class ConfigStore: ObservableObject {
    @Published private(set) var config: WidgetConfig

    static let configDirURL: URL = {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config", isDirectory: true)
            .appendingPathComponent("mac-perf-widget", isDirectory: true)
    }()

    static let configFileURL: URL = configDirURL.appendingPathComponent("config.json")
    static let pluginsDirURL: URL = configDirURL.appendingPathComponent("plugins", isDirectory: true)

    init() {
        Self.ensureDirectoriesAndDefaultConfig()
        self.config = Self.loadConfig()
    }

    func reload() {
        Self.ensureDirectoriesAndDefaultConfig()
        let loaded = Self.loadConfig()
        if loaded != config {
            config = loaded
        }
    }

    func openConfigFolder() {
        Self.ensureDirectoriesAndDefaultConfig()
        NSWorkspace.shared.open(Self.configDirURL)
    }

    func openConfigFile() {
        Self.ensureDirectoriesAndDefaultConfig()
        NSWorkspace.shared.open(Self.configFileURL)
    }

    static func ensureDirectoriesAndDefaultConfig() {
        let fm = FileManager.default
        try? fm.createDirectory(at: configDirURL, withIntermediateDirectories: true)
        try? fm.createDirectory(at: pluginsDirURL, withIntermediateDirectories: true)
        if !fm.fileExists(atPath: configFileURL.path) {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            if let data = try? encoder.encode(WidgetConfig.default) {
                try? data.write(to: configFileURL, options: .atomic)
            }
        }
    }

    static func loadConfig() -> WidgetConfig {
        guard let data = try? Data(contentsOf: configFileURL) else {
            return .default
        }
        let decoder = JSONDecoder()
        if let decoded = try? decoder.decode(WidgetConfig.self, from: data) {
            return decoded
        }
        return .default
    }

    /// Resolves whether a built-in optional module should be active based on config + auto-detection.
    func isModuleActive(_ toggle: ModuleToggle, autoDetected: Bool) -> Bool {
        switch toggle {
        case .enabled: return true
        case .disabled: return false
        case .auto: return autoDetected
        }
    }

    static func isDockerInstalled() -> Bool {
        let paths = [
            "/usr/local/bin/docker",
            "/opt/homebrew/bin/docker",
            "/Applications/Docker.app",
            "/Applications/OrbStack.app"
        ]
        return paths.contains { FileManager.default.fileExists(atPath: $0) }
    }

    static func isChromeInstalled() -> Bool {
        if FileManager.default.fileExists(atPath: "/Applications/Google Chrome.app") {
            return true
        }
        return !NSWorkspace.shared.runningApplications.filter { $0.bundleIdentifier == "com.google.Chrome" }.isEmpty
    }
}
