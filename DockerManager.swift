import Foundation
import AppKit
import Combine

struct DockerContainer: Identifiable, Equatable {
    let id: String
    let name: String
    let image: String
    let state: String       // running, exited, paused, restarting, etc.
    let status: String      // "Up 2 weeks (healthy)"
    let project: String     // Compose project or "Standalone"
    var cpuPercent: Double?
    var memUsage: String?

    var isRunning: Bool { state.lowercased() == "running" }
    var isUnhealthy: Bool { status.lowercased().contains("unhealthy") }
}

struct DockerStack: Identifiable {
    let project: String
    let containers: [DockerContainer]

    var id: String { project }
    var runningCount: Int { containers.filter(\.isRunning).count }
    var totalCount: Int { containers.count }
    var unhealthyCount: Int { containers.filter(\.isUnhealthy).count }
    var totalCPU: Double { containers.compactMap(\.cpuPercent).reduce(0, +) }
}

final class DockerManager: ObservableObject {
    @Published private(set) var isDaemonRunning: Bool = false
    @Published private(set) var containers: [DockerContainer] = []
    @Published private(set) var busyTargets: Set<String> = []
    @Published private(set) var isRefreshing: Bool = false
    @Published private(set) var lastMessage: String?
    @Published var isDockerTabActive: Bool = false {
        didSet {
            if isDockerTabActive {
                refresh(includeStats: true)
            }
        }
    }

    var runningCount: Int { containers.filter(\.isRunning).count }
    var unhealthyCount: Int { containers.filter(\.isUnhealthy).count }

    var stacks: [DockerStack] {
        let grouped = Dictionary(grouping: containers, by: { $0.project })
        return grouped.map { DockerStack(project: $0.key, containers: $0.value) }
            .sorted { a, b in
                if a.runningCount != b.runningCount { return a.runningCount > b.runningCount }
                return a.project < b.project
            }
    }

    private let dockerPath: String?
    private let bgQueue = DispatchQueue(label: "local.kskotheim.dockermgr", qos: .utility)

    init() {
        self.dockerPath = Self.findDockerBinary()
        refresh(includeStats: false)
    }

    private static func findDockerBinary() -> String? {
        let candidates = [
            "/usr/local/bin/docker",
            "/opt/homebrew/bin/docker",
            "/Applications/Docker.app/Contents/Resources/bin/docker"
        ]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    func refresh(includeStats: Bool = true) {
        guard let dockerPath else {
            DispatchQueue.main.async {
                self.isDaemonRunning = false
                self.containers = []
            }
            return
        }
        DispatchQueue.main.async { self.isRefreshing = true }

        bgQueue.async { [weak self] in
            guard let self else { return }
            let fmt = #"{{.ID}}|{{.Names}}|{{.Image}}|{{.State}}|{{.Status}}|{{.Label "com.docker.compose.project"}}"#
            let (exitCode, out) = self.runCommand(dockerPath, args: ["ps", "-a", "--format", fmt])

            guard exitCode == 0 else {
                DispatchQueue.main.async {
                    self.isDaemonRunning = false
                    self.containers = []
                    self.isRefreshing = false
                }
                return
            }

            var parsed: [DockerContainer] = []
            for line in out.split(separator: "\n") {
                let cols = line.split(separator: "|", maxSplits: 5, omittingEmptySubsequences: false).map(String.init)
                guard cols.count >= 5 else { continue }
                let projectRaw = cols.count > 5 ? cols[5].trimmingCharacters(in: .whitespacesAndNewlines) : ""
                let project = projectRaw.isEmpty ? "Standalone" : projectRaw
                parsed.append(DockerContainer(
                    id: cols[0],
                    name: cols[1],
                    image: cols[2],
                    state: cols[3],
                    status: cols[4],
                    project: project
                ))
            }

            // Preserve any previously known stats until new stats arrive
            let prevStats = Dictionary(uniqueKeysWithValues: self.containers.map { ($0.id, ($0.cpuPercent, $0.memUsage)) })
            for idx in parsed.indices {
                if let prev = prevStats[parsed[idx].id], parsed[idx].isRunning {
                    parsed[idx].cpuPercent = prev.0
                    parsed[idx].memUsage = prev.1
                }
            }

            // Sort: running first, then unhealthy first, then by name
            parsed.sort { a, b in
                if a.isRunning != b.isRunning { return a.isRunning }
                if a.isUnhealthy != b.isUnhealthy { return a.isUnhealthy }
                return a.name < b.name
            }

            DispatchQueue.main.async {
                if !self.isDaemonRunning { self.isDaemonRunning = true }
                if self.containers != parsed { self.containers = parsed }
                self.isRefreshing = false
            }

            if includeStats && parsed.contains(where: \.isRunning) {
                self.fetchStats(dockerPath: dockerPath)
            }
        }
    }

    private func fetchStats(dockerPath: String) {
        let (code, out) = runCommand(dockerPath, args: ["stats", "--no-stream", "--format", "{{.ID}}|{{.CPUPerc}}|{{.MemUsage}}"])
        guard code == 0 else { return }

        var statsMap: [String: (Double, String)] = [:]
        for line in out.split(separator: "\n") {
            let cols = line.split(separator: "|", maxSplits: 2).map(String.init)
            guard cols.count == 3 else { continue }
            let id = cols[0]
            let cpuStr = cols[1].replacingOccurrences(of: "%", with: "").trimmingCharacters(in: .whitespaces)
            let cpuVal = Double(cpuStr) ?? 0
            let memShort = cols[2].components(separatedBy: "/").first?.trimmingCharacters(in: .whitespaces) ?? cols[2]
            statsMap[id] = (cpuVal, memShort)
        }

        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            for idx in self.containers.indices {
                let cid = self.containers[idx].id
                if let stat = statsMap[cid] {
                    self.containers[idx].cpuPercent = stat.0
                    self.containers[idx].memUsage = stat.1
                }
            }
        }
    }

    // MARK: - Container & Stack Controls

    func performContainerAction(_ action: String, container: DockerContainer) {
        guard let dockerPath else { return }
        markBusy(container.id, busy: true)
        bgQueue.async { [weak self] in
            guard let self else { return }
            let (code, _) = self.runCommand(dockerPath, args: [action, container.id])
            DispatchQueue.main.async {
                self.markBusy(container.id, busy: false)
                self.setStatusMessage(code == 0 ? "\(action.capitalized)ped \(container.name)" : "Failed to \(action) \(container.name)")
                self.refresh(includeStats: self.isDockerTabActive)
            }
        }
    }

    func performStackAction(_ action: String, stack: DockerStack) {
        guard let dockerPath else { return }
        let targetIDs: [String]
        if action == "stop" {
            targetIDs = stack.containers.filter(\.isRunning).map(\.id)
        } else if action == "start" {
            targetIDs = stack.containers.filter { !$0.isRunning }.map(\.id)
        } else {
            targetIDs = stack.containers.map(\.id)
        }
        guard !targetIDs.isEmpty else { return }

        let key = "stack:\(stack.project)"
        markBusy(key, busy: true)
        bgQueue.async { [weak self] in
            guard let self else { return }
            let (code, _) = self.runCommand(dockerPath, args: [action] + targetIDs)
            DispatchQueue.main.async {
                self.markBusy(key, busy: false)
                self.setStatusMessage(code == 0 ? "Stack \(action): \(stack.project)" : "Failed stack \(action)")
                self.refresh(includeStats: self.isDockerTabActive)
            }
        }
    }

    func stopAllRunning() {
        guard let dockerPath else { return }
        let runningIDs = containers.filter(\.isRunning).map(\.id)
        guard !runningIDs.isEmpty else { return }
        markBusy("all", busy: true)
        bgQueue.async { [weak self] in
            guard let self else { return }
            let (code, _) = self.runCommand(dockerPath, args: ["stop"] + runningIDs)
            DispatchQueue.main.async {
                self.markBusy("all", busy: false)
                self.setStatusMessage(code == 0 ? "Stopped \(runningIDs.count) containers" : "Failed stopping containers")
                self.refresh(includeStats: self.isDockerTabActive)
            }
        }
    }

    func stopUnhealthyContainers(completion: ((String) -> Void)? = nil) {
        guard let dockerPath else { return }
        let ids = containers.filter { $0.isRunning && $0.isUnhealthy }.map(\.id)
        guard !ids.isEmpty else {
            completion?("No unhealthy containers running")
            return
        }
        markBusy("unhealthy", busy: true)
        bgQueue.async { [weak self] in
            guard let self else { return }
            let (code, _) = self.runCommand(dockerPath, args: ["stop"] + ids)
            let msg = code == 0 ? "Stopped \(ids.count) unhealthy container(s)" : "Failed stopping unhealthy containers"
            DispatchQueue.main.async {
                self.markBusy("unhealthy", busy: false)
                self.setStatusMessage(msg)
                completion?(msg)
                self.refresh(includeStats: self.isDockerTabActive)
            }
        }
    }

    func pruneUnusedCache(completion: ((String) -> Void)? = nil) {
        guard let dockerPath else { return }
        markBusy("prune", busy: true)
        bgQueue.async { [weak self] in
            guard let self else { return }
            _ = self.runCommand(dockerPath, args: ["image", "prune", "-f"])
            let (code, out) = self.runCommand(dockerPath, args: ["builder", "prune", "-f"])
            let reclaimed = out.split(separator: "\n").last.map(String.init) ?? "Pruned unused Docker cache"
            let msg = code == 0 ? reclaimed : "Docker prune failed"
            DispatchQueue.main.async {
                self.markBusy("prune", busy: false)
                self.setStatusMessage(msg)
                completion?(msg)
            }
        }
    }

    func quitDockerDesktop() {
        let apps = NSRunningApplication.runningApplications(withBundleIdentifier: "com.docker.docker")
        for app in apps {
            app.terminate()
        }
        setStatusMessage("Quitting Docker Desktop…")
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
            self?.refresh(includeStats: false)
        }
    }

    func openDockerDesktop() {
        let url = URL(fileURLWithPath: "/Applications/Docker.app")
        NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration()) { [weak self] _, _ in
            DispatchQueue.main.async {
                self?.setStatusMessage("Launching Docker Desktop…")
            }
        }
    }

    private func markBusy(_ key: String, busy: Bool) {
        DispatchQueue.main.async {
            if busy { self.busyTargets.insert(key) }
            else { self.busyTargets.remove(key) }
        }
    }

    private func setStatusMessage(_ msg: String) {
        lastMessage = msg
        DispatchQueue.main.asyncAfter(deadline: .now() + 4.0) { [weak self] in
            if self?.lastMessage == msg { self?.lastMessage = nil }
        }
    }

    private func runCommand(_ executable: String, args: [String]) -> (Int32, String) {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executable)
        proc.arguments = args
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "/usr/local/bin:/opt/homebrew/bin:/usr/bin:/bin:/Applications/Docker.app/Contents/Resources/bin"
        proc.environment = env

        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice

        do {
            try proc.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            return (proc.terminationStatus, String(data: data, encoding: .utf8) ?? "")
        } catch {
            return (-1, "")
        }
    }
}
