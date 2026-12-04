import SwiftUI

enum TabDestination: Hashable {
    case overview
    case advisor
    case power
    case docker
    case chrome
    case procs
    case plugin(String)
}

enum RecommendationSeverity: Int, Comparable {
    case critical = 3
    case warning = 2
    case tip = 1

    static func < (lhs: RecommendationSeverity, rhs: RecommendationSeverity) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    var color: Color {
        switch self {
        case .critical: return .red
        case .warning: return .orange
        case .tip: return .cyan
        }
    }

    var badge: String {
        switch self {
        case .critical: return "HIGH IMPACT"
        case .warning: return "WARNING"
        case .tip: return "OPTIMIZE"
        }
    }
}

enum RecommendationActionKind {
    case killPID(Int32)
    case restartBluetooth
    case quitApp(pid: Int32, name: String)
    case openChromeDiscards
    case openChromeMemorySaver
    case closeChromeDupes
    case stopUnhealthyDocker
    case stopAllDocker
    case quitDockerDesktop
    case pruneDockerCache
    case promptRestart
    case navigateTab(TabDestination)
    case runPluginAction(pluginID: String, action: PluginActionSpec)
}

struct RecommendationAction: Identifiable {
    let id: String
    let label: String
    let icon: String
    let tint: Color
    let kind: RecommendationActionKind
}

struct RecommendationItem: Identifiable {
    let id: String
    let severity: RecommendationSeverity
    let icon: String
    let title: String
    let detail: String
    let actions: [RecommendationAction]
}

enum AdvisorEngine {
    static func evaluate(
        power r: PowerReading,
        system m: SystemMetrics,
        docker: DockerManager,
        chrome: ChromeManager,
        plugins: PluginManager,
        config: WidgetConfig,
        dockerActive: Bool,
        chromeActive: Bool
    ) -> [RecommendationItem] {
        var items: [RecommendationItem] = []
        let d = m.diagnostics
        let t = config.thresholds

        // 1. CPU Speed Throttling
        if r.cpuSpeedLimit < t.cpuThrottlePercent {
            var actions: [RecommendationAction] = [
                RecommendationAction(id: "throttle-power", label: "Power Tab", icon: "bolt.fill", tint: .orange, kind: .navigateTab(.power))
            ]
            if dockerActive && docker.runningCount > 0 {
                actions.append(RecommendationAction(id: "throttle-docker", label: "Stop Docker", icon: "stop.fill", tint: .red, kind: .stopAllDocker))
            }
            items.append(RecommendationItem(
                id: "cpu-throttle",
                severity: .critical,
                icon: "flame.fill",
                title: "CPU Throttled to \(r.cpuSpeedLimit)%",
                detail: "macOS is capping CPU clock speed due to power or thermal limits. Use a higher-wattage cable/brick and reduce heavy background load.",
                actions: actions
            ))
        }

        // 2. Draining on AC / Underpowered Cable
        if r.externalConnected && r.batteryNetWatts < -1.0 {
            items.append(RecommendationItem(
                id: "ac-draining",
                severity: .critical,
                icon: "bolt.trianglebadge.exclamationmark.fill",
                title: String(format: "Battery Draining on AC (-%.1fW)", abs(r.batteryNetWatts)),
                detail: "System power draw exceeds your \(r.negotiatedWatts)W input. Plug a 100W (5A) USB-C cable directly into your Mac or stop heavy workloads.",
                actions: [
                    RecommendationAction(id: "drain-power", label: "Inspect Power", icon: "bolt.fill", tint: .orange, kind: .navigateTab(.power)),
                    RecommendationAction(id: "drain-procs", label: "Top CPU", icon: "gauge.high", tint: .blue, kind: .navigateTab(.procs))
                ]
            ))
        } else if r.isUnderpoweredCable, let rated = r.adapterRatedWatts {
            items.append(RecommendationItem(
                id: "cable-cap",
                severity: .warning,
                icon: "cable.connector",
                title: "Charger Capped at \(r.negotiatedWatts)W (of \(rated)W)",
                detail: "Your \(rated)W brick is limited to \(r.negotiatedWatts)W — usually caused by a 60W (3A) cable or hub passthrough. Swap to a 100W (5A) cable.",
                actions: [
                    RecommendationAction(id: "cable-power", label: "Power Details", icon: "bolt.fill", tint: .orange, kind: .navigateTab(.power))
                ]
            ))
        }

        // 3. Runaway bluetoothd daemon
        if d.bluetoothdCPU >= t.bluetoothdCpuPercent {
            items.append(RecommendationItem(
                id: "bluetoothd-high",
                severity: d.bluetoothdCPU >= 20 ? .critical : .warning,
                icon: "antenna.radiowaves.left.and.right",
                title: String(format: "bluetoothd Using %.0f%% CPU", d.bluetoothdCPU),
                detail: "macOS's Bluetooth daemon can get stuck in a CPU loop after long uptime. Restarting it cleanly resets it (asks for Touch ID/password).",
                actions: [
                    RecommendationAction(id: "bt-restart", label: "Restart Bluetooth", icon: "arrow.clockwise", tint: .blue, kind: .restartBluetooth)
                ]
            ))
        }

        // 4–6. Chrome Module Checks (only when Chrome module is active)
        if chromeActive {
            if let heavy = d.heaviestChromeRenderer, (heavy.rssMB >= t.chromeRendererWarningMB || heavy.cpuPercent >= 45) {
                let ramStr = heavy.rssMB >= 1024
                    ? String(format: "%.1f GB", heavy.rssMB / 1024.0)
                    : String(format: "%.0f MB", heavy.rssMB)
                items.append(RecommendationItem(
                    id: "chrome-heavy-renderer",
                    severity: (heavy.rssMB >= 1800 || heavy.cpuPercent >= 70) ? .critical : .warning,
                    icon: "exclamationmark.bubble.fill",
                    title: "Heavy Chrome Tab (\(ramStr) · \(Int(heavy.cpuPercent))% CPU)",
                    detail: "Renderer PID \(heavy.pid) is consuming heavy resources. Killing it frees RAM immediately & marks that tab 'Aw, Snap!' without losing its URL.",
                    actions: [
                        RecommendationAction(id: "kill-tab-\(heavy.pid)", label: "Kill Heavy Tab", icon: "xmark.circle.fill", tint: .red, kind: .killPID(heavy.pid)),
                        RecommendationAction(id: "heavy-discards", label: "Sleep Tabs", icon: "moon.zzz.fill", tint: .blue, kind: .openChromeDiscards)
                    ]
                ))
            }

            if chrome.duplicateCount > 0 {
                items.append(RecommendationItem(
                    id: "chrome-dupes",
                    severity: .warning,
                    icon: "doc.on.doc.fill",
                    title: "\(chrome.duplicateCount) Duplicate Chrome Tab(s)",
                    detail: "Multiple Chrome tabs are open to identical URLs. Close duplicates while keeping one copy of each.",
                    actions: [
                        RecommendationAction(id: "close-dupes", label: "Close \(chrome.duplicateCount) Dupes", icon: "trash.fill", tint: .orange, kind: .closeChromeDupes),
                        RecommendationAction(id: "view-tabs", label: "Browse Tabs", icon: "globe", tint: .blue, kind: .navigateTab(.chrome))
                    ]
                ))
            }

            if d.chromeMemGB >= t.chromeRamWarningGB {
                items.append(RecommendationItem(
                    id: "chrome-ram",
                    severity: d.chromeMemGB >= 8.0 ? .warning : .tip,
                    icon: "globe",
                    title: String(format: "Chrome Using %.1f GB (%d procs)", d.chromeMemGB, d.chromeProcCount),
                    detail: "Sleep inactive tabs via chrome://discards or turn on Chrome Memory Saver so background tabs release RAM automatically.",
                    actions: [
                        RecommendationAction(id: "chrome-discards", label: "Sleep Inactive Tabs", icon: "moon.zzz.fill", tint: .blue, kind: .openChromeDiscards),
                        RecommendationAction(id: "chrome-memsaver", label: "Memory Saver", icon: "slider.horizontal.3", tint: .cyan, kind: .openChromeMemorySaver)
                    ]
                ))
            }
        }

        // 7–8. Docker Module Checks (only when Docker module is active)
        if dockerActive && docker.isDaemonRunning {
            if docker.unhealthyCount > 0 {
                let names = docker.containers.filter { $0.isRunning && $0.isUnhealthy }.prefix(2).map(\.name).joined(separator: ", ")
                items.append(RecommendationItem(
                    id: "docker-unhealthy",
                    severity: .warning,
                    icon: "exclamationmark.octagon.fill",
                    title: "\(docker.unhealthyCount) Unhealthy Docker Container(s)",
                    detail: "\(names) — unhealthy containers often waste CPU retrying health checks.",
                    actions: [
                        RecommendationAction(id: "stop-unhealthy", label: "Stop Unhealthy", icon: "stop.fill", tint: .orange, kind: .stopUnhealthyDocker),
                        RecommendationAction(id: "open-docker-uh", label: "Inspect", icon: "shippingbox.fill", tint: .blue, kind: .navigateTab(.docker))
                    ]
                ))
            }

            if docker.runningCount >= t.dockerContainerWarningCount || d.dockerVMMemGB >= 4.0 || d.dockerVMCPU >= 40.0 {
                items.append(RecommendationItem(
                    id: "docker-heavy",
                    severity: (docker.runningCount >= 16 || d.dockerVMMemGB >= 6.0) ? .warning : .tip,
                    icon: "shippingbox.fill",
                    title: String(format: "Docker: %d Containers (%.1f GB · %.0f%% CPU)", docker.runningCount, d.dockerVMMemGB, d.dockerVMCPU),
                    detail: "Docker's Linux VM holds large RAM & CPU across \(docker.stacks.count) stacks. Stop unused stacks or quit Docker Desktop when idle.",
                    actions: [
                        RecommendationAction(id: "docker-stacks", label: "Manage Stacks", icon: "square.stack.3d.up.fill", tint: .cyan, kind: .navigateTab(.docker)),
                        RecommendationAction(id: "docker-stop-all", label: "Stop All", icon: "stop.fill", tint: .orange, kind: .stopAllDocker),
                        RecommendationAction(id: "docker-quit", label: "Quit Docker", icon: "power", tint: .red, kind: .quitDockerDesktop)
                    ]
                ))
            }
        }

        // 9. High Swap / Memory Pressure
        if m.swapUsedGB >= t.swapWarningGB {
            items.append(RecommendationItem(
                id: "high-swap",
                severity: m.swapUsedGB >= t.swapCriticalGB ? .critical : .warning,
                icon: "memorychip.fill",
                title: String(format: "High Swap Usage (%.1f GB)", m.swapUsedGB),
                detail: "Heavy memory paging to SSD causes UI stutters. Close heavy apps or restart your Mac to clear swap cleanly.",
                actions: [
                    RecommendationAction(id: "swap-procs", label: "Top RAM Procs", icon: "list.bullet", tint: .blue, kind: .navigateTab(.procs)),
                    RecommendationAction(id: "swap-restart", label: "Restart Mac…", icon: "restart", tint: .orange, kind: .promptRestart)
                ]
            ))
        }

        // 10. Generic Sleep-Blocker + Long Uptime
        let uptimeDays = Int(m.uptimeSeconds / 86400)
        if let blocker = d.sleepBlocker, uptimeDays >= t.sleepBlockerUptimeDays {
            items.append(RecommendationItem(
                id: "sleep-blocker-uptime",
                severity: uptimeDays >= t.uptimeWarningDays ? .warning : .tip,
                icon: "cup.and.saucer.fill",
                title: "\(blocker.name) Blocking Sleep (\(uptimeDays)d Up)",
                detail: "Preventing sleep for days builds up swap, WindowServer bloat, and stuck daemons. Quit \(blocker.name) or schedule a fresh reboot.",
                actions: [
                    RecommendationAction(id: "quit-blocker-\(blocker.pid)", label: "Quit \(blocker.name)", icon: "xmark.circle.fill", tint: .orange, kind: .quitApp(pid: blocker.pid, name: blocker.name)),
                    RecommendationAction(id: "uptime-restart", label: "Restart Mac…", icon: "restart", tint: .blue, kind: .promptRestart)
                ]
            ))
        } else if uptimeDays >= t.uptimeWarningDays {
            items.append(RecommendationItem(
                id: "long-uptime",
                severity: .tip,
                icon: "clock.arrow.circlepath",
                title: "Mac Up for \(uptimeDays) Days",
                detail: "A fresh restart clears swap fragmentation, WindowServer memory, and lingering background helpers.",
                actions: [
                    RecommendationAction(id: "reboot-only", label: "Restart Mac…", icon: "restart", tint: .blue, kind: .promptRestart)
                ]
            ))
        }

        // 11. Disk Space Cleanup (Docker cache if Docker active)
        if dockerActive && docker.isDaemonRunning && (m.diskUsedPercent >= t.diskWarningPercent || m.diskFreeGB < 100) {
            items.append(RecommendationItem(
                id: "disk-docker-prune",
                severity: m.diskUsedPercent >= 92 ? .warning : .tip,
                icon: "internaldrive.fill",
                title: String(format: "Disk %.0f%% Full (%.0f GB Free)", m.diskUsedPercent, m.diskFreeGB),
                detail: "Pruning dangling Docker images & build cache safely reclaims disk space without touching running containers or volumes.",
                actions: [
                    RecommendationAction(id: "prune-docker", label: "Prune Docker Cache", icon: "trash.fill", tint: .cyan, kind: .pruneDockerCache)
                ]
            ))
        }

        // 12. External Script Plugin Recommendations
        items.append(contentsOf: plugins.recommendations())

        return items.sorted { a, b in
            if a.severity != b.severity { return a.severity > b.severity }
            return a.id < b.id
        }
    }
}
