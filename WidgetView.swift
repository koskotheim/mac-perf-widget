import SwiftUI
import AppKit

enum DockerViewMode: String, CaseIterable {
    case stacks = "Stacks"
    case containers = "Containers"
}

enum ChromeViewMode: String, CaseIterable {
    case processes = "Processes"
    case tabs = "Tabs"
}

struct TabItemDescriptor: Identifiable {
    let destination: TabDestination
    let title: String
    let icon: String
    let badgeText: String?
    let badgeColor: Color

    var id: TabDestination { destination }
}

struct SummaryTileDescriptor: Identifiable {
    let id: String
    let destination: TabDestination
    let icon: String
    let iconColor: Color
    let title: String
    let subtitle: String
    let subtitleColor: Color
}

struct VisualEffectBackground: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .hudWindow
        view.blendingMode = .behindWindow
        view.state = .active
        view.wantsLayer = true
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {}
}

struct SparklineView: View {
    let values: [Double]
    let accentColor: Color
    var showZeroLine: Bool = true
    var fixedMin: Double? = nil
    var fixedMax: Double? = nil

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let h = geo.size.height
            let minVal = fixedMin ?? min(values.min() ?? -10, -5)
            let maxVal = fixedMax ?? max(values.max() ?? 10, 5)
            let span = max(maxVal - minVal, 1.0)
            let zeroY = h * CGFloat(1.0 - (0.0 - minVal) / span)

            ZStack {
                if showZeroLine && minVal < 0 && maxVal > 0 {
                    Path { p in
                        p.move(to: CGPoint(x: 0, y: zeroY))
                        p.addLine(to: CGPoint(x: w, y: zeroY))
                    }
                    .stroke(Color.primary.opacity(0.16), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
                }

                if values.count > 1 {
                    let step = w / CGFloat(values.count - 1)
                    Path { p in
                        for (idx, val) in values.enumerated() {
                            let x = CGFloat(idx) * step
                            let clamped = min(maxVal, max(minVal, val))
                            let norm = (clamped - minVal) / span
                            let y = h * CGFloat(1.0 - norm)
                            if idx == 0 {
                                p.move(to: CGPoint(x: x, y: y))
                            } else {
                                p.addLine(to: CGPoint(x: x, y: y))
                            }
                        }
                    }
                    .stroke(accentColor, style: StrokeStyle(lineWidth: 1.75, lineCap: .round, lineJoin: .round))
                }
            }
        }
    }
}

struct MiniBar: View {
    let fraction: Double
    let color: Color

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.10))
                Capsule()
                    .fill(color)
                    .frame(width: max(3, geo.size.width * CGFloat(min(1, max(0, fraction)))))
            }
        }
        .frame(height: 5)
    }
}

struct TactileButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.92 : 1.0)
            .opacity(configuration.isPressed ? 0.72 : 1.0)
            .animation(.easeOut(duration: 0.08), value: configuration.isPressed)
    }
}

final class WidgetUIState: ObservableObject {
    @Published var floatOnTop: Bool
    @Published var isCompact: Bool
    @Published var toastMessage: String?

    private var toastWorkItem: DispatchWorkItem?

    init(floatOnTop: Bool, isCompact: Bool) {
        self.floatOnTop = floatOnTop
        self.isCompact = isCompact
    }

    func showToast(_ message: String, duration: TimeInterval = 2.0) {
        toastWorkItem?.cancel()
        toastMessage = message
        let item = DispatchWorkItem { [weak self] in
            if self?.toastMessage == message {
                self?.toastMessage = nil
            }
        }
        toastWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: item)
    }
}

struct WidgetView: View {
    @ObservedObject var power: PowerMonitor
    @ObservedObject var system: SystemMonitor
    @ObservedObject var docker: DockerManager
    @ObservedObject var chrome: ChromeManager
    @ObservedObject var configStore: ConfigStore
    @ObservedObject var pluginManager: PluginManager
    @ObservedObject var uiState: WidgetUIState
    var dockerInstalled: Bool
    var chromeInstalled: Bool
    var onToggleFloat: () -> Void
    var onToggleCompact: () -> Void
    var onReloadConfig: () -> Void
    var onActiveTabChanged: (TabDestination, Bool) -> Void
    var onQuit: () -> Void

    @State private var selectedTab: TabDestination = .overview
    @State private var dockerMode: DockerViewMode = .stacks
    @State private var chromeMode: ChromeViewMode = .processes
    @State private var confirmStopAll: Bool = false
    @State private var pendingPluginConfirmKey: String?
    @State private var chromeSearch: String = ""
    @State private var advisorBanner: String?
    @State private var busyActionID: String?
    @State private var expandedPID: Int32?
    @State private var expandedPluginItemID: String?

    private var r: PowerReading { power.reading }
    private var m: SystemMetrics { system.metrics }

    private var dockerActive: Bool {
        configStore.isModuleActive(configStore.config.modules.docker, autoDetected: dockerInstalled)
    }

    private var chromeActive: Bool {
        configStore.isModuleActive(configStore.config.modules.chrome, autoDetected: chromeInstalled)
    }

    private var recommendations: [RecommendationItem] {
        AdvisorEngine.evaluate(
            power: r,
            system: m,
            docker: docker,
            chrome: chrome,
            plugins: pluginManager,
            config: configStore.config,
            dockerActive: dockerActive,
            chromeActive: chromeActive
        )
    }

    private var criticalOrWarningCount: Int {
        recommendations.filter { $0.severity >= .warning }.count
    }

    private var visibleTabs: [TabItemDescriptor] {
        var list: [TabItemDescriptor] = [
            TabItemDescriptor(destination: .overview, title: "Home", icon: "gauge.with.dots.needle.33percent", badgeText: nil, badgeColor: .clear),
            TabItemDescriptor(
                destination: .advisor,
                title: "Fix",
                icon: "wand.and.stars",
                badgeText: recommendations.isEmpty ? nil : "\(recommendations.count)",
                badgeColor: criticalOrWarningCount > 0 ? .orange : .cyan
            ),
            TabItemDescriptor(destination: .power, title: "Power", icon: "bolt.fill", badgeText: nil, badgeColor: .clear)
        ]

        if dockerActive {
            list.append(TabItemDescriptor(
                destination: .docker,
                title: "Docker",
                icon: "shippingbox.fill",
                badgeText: (docker.isDaemonRunning && docker.runningCount > 0) ? "\(docker.runningCount)" : nil,
                badgeColor: docker.unhealthyCount > 0 ? .orange : Color.primary.opacity(0.28)
            ))
        }

        if chromeActive {
            list.append(TabItemDescriptor(destination: .chrome, title: "Chrome", icon: "globe", badgeText: nil, badgeColor: .clear))
        }

        list.append(TabItemDescriptor(destination: .procs, title: "Procs", icon: "cpu", badgeText: nil, badgeColor: .clear))

        for plugin in pluginManager.plugins {
            let badge = plugin.payload?.badge
            let color = PluginManager.parseColor(plugin.payload?.badgeColor) ?? .cyan
            list.append(TabItemDescriptor(
                destination: .plugin(plugin.id),
                title: plugin.manifest.title,
                icon: plugin.manifest.icon,
                badgeText: (badge?.isEmpty == false) ? badge : nil,
                badgeColor: color
            ))
        }
        return list
    }

    private var homeSummaryTiles: [SummaryTileDescriptor] {
        var tiles: [SummaryTileDescriptor] = []
        if dockerActive {
            tiles.append(SummaryTileDescriptor(
                id: "builtin-docker",
                destination: .docker,
                icon: "shippingbox.fill",
                iconColor: docker.isDaemonRunning ? .cyan : .secondary,
                title: docker.isDaemonRunning ? "Docker: \(docker.runningCount) up" : "Docker: Off",
                subtitle: docker.unhealthyCount > 0 ? "\(docker.unhealthyCount) unhealthy" : "\(docker.stacks.count) stacks",
                subtitleColor: docker.unhealthyCount > 0 ? .orange : .secondary
            ))
        }
        if chromeActive {
            tiles.append(SummaryTileDescriptor(
                id: "builtin-chrome",
                destination: .chrome,
                icon: "globe",
                iconColor: m.chromeMemGB > 5 ? .orange : .blue,
                title: m.chromeProcCount > 0 ? String(format: "Chrome: %.1fG", m.chromeMemGB) : "Chrome: Off",
                subtitle: m.chromeProcCount > 0 ? "\(m.chromeProcCount) procs · tabs" : "Manage tabs",
                subtitleColor: .secondary
            ))
        }
        for plugin in pluginManager.plugins where plugin.manifest.wantsSummaryCard {
            let p = plugin.payload
            let accent = PluginManager.parseColor(p?.badgeColor) ?? .teal
            tiles.append(SummaryTileDescriptor(
                id: "plugin-\(plugin.id)",
                destination: .plugin(plugin.id),
                icon: plugin.manifest.icon,
                iconColor: plugin.lastError != nil ? .orange : accent,
                title: p?.summary ?? plugin.manifest.title,
                subtitle: plugin.lastError != nil ? "Plugin error" : (p?.subtitle ?? "Click to view"),
                subtitleColor: plugin.lastError != nil ? .orange : .secondary
            ))
        }
        return tiles
    }

    private var powerAccent: Color {
        if !r.externalConnected { return .blue }
        if r.batteryNetWatts < -0.5 || r.cpuSpeedLimit < 80 { return .red }
        if r.isUnderpoweredCable || r.negotiatedWatts < 75 { return .orange }
        return .green
    }

    private var netPowerText: String {
        let sign = r.batteryNetWatts >= 0 ? "+" : ""
        return String(format: "%@%.1fW", sign, r.batteryNetWatts)
    }

    private var netPowerColor: Color {
        if r.batteryNetWatts > 0.5 { return .green }
        if r.batteryNetWatts < -0.5 { return .red }
        return .secondary
    }

    private var filteredChromeTabs: [ChromeTabItem] {
        let q = chromeSearch.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return chrome.tabs }
        return chrome.tabs.filter {
            $0.title.lowercased().contains(q) || $0.url.lowercased().contains(q)
        }
    }

    var body: some View {
        ZStack {
            VisualEffectBackground()

            VStack(alignment: .leading, spacing: 8) {
                headerRow

                if let toast = uiState.toastMessage {
                    HStack(spacing: 5) {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 9.5))
                            .foregroundColor(.cyan)
                        Text(toast)
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundColor(.primary)
                            .lineLimit(1)
                        Spacer()
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Color.cyan.opacity(0.18))
                    .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .transition(.opacity.combined(with: .move(edge: .top)))
                }

                if uiState.isCompact {
                    compactBody
                } else {
                    tabBar
                    Group {
                        switch selectedTab {
                        case .overview:
                            overviewTab
                        case .advisor:
                            advisorTab
                        case .power:
                            powerTab
                        case .docker:
                            if dockerActive { dockerTab } else { overviewTab }
                        case .chrome:
                            if chromeActive { chromeTab } else { overviewTab }
                        case .procs:
                            procsTab
                        case .plugin(let id):
                            if let plugin = pluginManager.plugins.first(where: { $0.id == id }) {
                                pluginTab(plugin)
                            } else {
                                overviewTab
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                }
            }
            .padding(13)
        }
        .frame(width: 384, height: uiState.isCompact ? 154 : 478)
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(Color.white.opacity(0.18), lineWidth: 1)
        )
        .onChange(of: selectedTab) { _, newTab in
            syncTabPolling(compact: uiState.isCompact, tab: newTab)
            if newTab != .docker { confirmStopAll = false }
            pendingPluginConfirmKey = nil
        }
        .onChange(of: uiState.isCompact) { _, compact in
            syncTabPolling(compact: compact, tab: selectedTab)
        }
        .contextMenu {
            Button(uiState.isCompact ? "Expand Dashboard" : "Compact Mode") { onToggleCompact() }
            Button(uiState.floatOnTop ? "Pin to Desktop Level" : "Float Above Windows") { onToggleFloat() }
            Divider()
            Button("Open Config & Plugins Folder…") { configStore.openConfigFolder() }
            Button("Reload Config & Plugins") { onReloadConfig() }
            Divider()
            Button("Refresh Every 1s") { power.refreshInterval = 1.0 }
            Button("Refresh Every 2.5s") { power.refreshInterval = 2.5 }
            Button("Refresh Every 5s") { power.refreshInterval = 5.0 }
            Divider()
            Button("Quit Monitor", action: onQuit)
        }
    }

    private func syncTabPolling(compact: Bool, tab: TabDestination) {
        docker.isDockerTabActive = (!compact && tab == .docker)
        chrome.isChromeTabActive = (!compact && tab == .chrome)
        if !compact, case .plugin(let id) = tab {
            pluginManager.pollPlugin(id: id, force: true)
        }
        onActiveTabChanged(tab, compact)
    }

    // MARK: - Header & Dynamic Tabs

    private var headerRow: some View {
        HStack(spacing: 6) {
            Image(systemName: r.externalConnected ? "bolt.fill" : "battery.50")
                .font(.system(size: 11, weight: .bold))
                .foregroundColor(powerAccent)

            Text(r.externalConnected ? "\(r.negotiatedWatts)W · \(r.statusLabel)" : "Battery · \(r.batteryPercent)%")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundColor(powerAccent)
                .lineLimit(1)

            if r.cpuSpeedLimit < configStore.config.thresholds.cpuThrottlePercent {
                Text("THROTTLED \(r.cpuSpeedLimit)%")
                    .font(.system(size: 8.5, weight: .bold))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(Color.red.opacity(0.22))
                    .foregroundColor(.red)
                    .clipShape(Capsule())
            }

            Spacer()

            Button(action: { onToggleCompact() }) {
                Image(systemName: uiState.isCompact ? "chevron.down" : "chevron.up")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundColor(.secondary)
                    .frame(width: 26, height: 26)
                    .background(Color.primary.opacity(0.10))
                    .clipShape(Circle())
                    .contentShape(Circle())
            }
            .buttonStyle(TactileButtonStyle())
            .help(uiState.isCompact ? "Expand full performance dashboard" : "Collapse to compact mode")

            Button(action: { onToggleFloat() }) {
                HStack(spacing: 3) {
                    Image(systemName: uiState.floatOnTop ? "pin.fill" : "pin.slash")
                        .font(.system(size: 9.5, weight: .bold))
                    Text(uiState.floatOnTop ? "Float" : "Desk")
                        .font(.system(size: 9, weight: .semibold))
                }
                .foregroundColor(uiState.floatOnTop ? .primary : .secondary)
                .padding(.horizontal, 8)
                .frame(height: 26)
                .background(uiState.floatOnTop ? Color.accentColor.opacity(0.26) : Color.primary.opacity(0.10))
                .clipShape(Capsule())
                .contentShape(Capsule())
            }
            .buttonStyle(TactileButtonStyle())
            .help(uiState.floatOnTop ? "Floating above windows (click to pin to Desktop)" : "Pinned to Desktop (click to float above windows)")
        }
    }

    @ViewBuilder
    private var tabBar: some View {
        let tabs = visibleTabs
        if tabs.count <= 6 {
            HStack(spacing: 3) {
                ForEach(tabs) { tab in
                    tabButton(tab, minWidth: nil)
                }
            }
            .padding(3)
            .background(Color.primary.opacity(0.06))
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        } else {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 3) {
                    ForEach(tabs) { tab in
                        tabButton(tab, minWidth: 54)
                    }
                }
                .padding(3)
            }
            .background(Color.primary.opacity(0.06))
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
    }

    private func tabButton(_ tab: TabItemDescriptor, minWidth: CGFloat?) -> some View {
        let active = selectedTab == tab.destination
        return Button(action: { selectedTab = tab.destination }) {
            VStack(spacing: 2) {
                ZStack(alignment: .topTrailing) {
                    Image(systemName: tab.icon)
                        .font(.system(size: 11, weight: active ? .semibold : .regular))
                        .frame(height: 13)

                    if let badge = tab.badgeText {
                        Text(badge)
                            .font(.system(size: 7.5, weight: .bold, design: .rounded))
                            .padding(.horizontal, 3.5)
                            .padding(.vertical, 0.5)
                            .background(tab.badgeColor)
                            .foregroundColor(tab.badgeColor == .orange || tab.badgeColor == .cyan || tab.badgeColor == .yellow || tab.badgeColor == .green ? .black : .primary)
                            .clipShape(Capsule())
                            .offset(x: 11, y: -4)
                    }
                }

                Text(tab.title)
                    .font(.system(size: 9.5, weight: active ? .semibold : .medium))
                    .lineLimit(1)
            }
            .frame(minWidth: minWidth, maxWidth: minWidth == nil ? .infinity : nil)
            .padding(.horizontal, minWidth == nil ? 0 : 4)
            .padding(.vertical, 5)
            .background(active ? Color.primary.opacity(0.16) : Color.clear)
            .foregroundColor(active ? .primary : .secondary)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(TactileButtonStyle())
    }

    // MARK: - Compact View

    private var compactBody: some View {
        VStack(spacing: 9) {
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                if r.externalConnected {
                    Text("\(r.negotiatedWatts)")
                        .font(.system(size: 32, weight: .bold, design: .rounded))
                        .monospacedDigit()
                    Text("W")
                        .font(.system(size: 16, weight: .semibold, design: .rounded))
                        .foregroundColor(.secondary)
                } else {
                    Text(String(format: "%.1f", abs(r.batteryNetWatts)))
                        .font(.system(size: 28, weight: .bold, design: .rounded))
                        .monospacedDigit()
                    Text("W")
                        .font(.system(size: 14, weight: .semibold, design: .rounded))
                        .foregroundColor(.secondary)
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 2) {
                    Text("Net \(netPowerText) · Batt \(r.batteryPercent)%")
                        .font(.system(size: 11, weight: .medium, design: .rounded))
                        .foregroundColor(netPowerColor)
                    if r.externalConnected, let rated = r.adapterRatedWatts, r.isUnderpoweredCable {
                        Text(String(format: "%.1fV·%.1fA (of %dW brick)", r.adapterVoltageV, r.adapterCurrentA, rated))
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundColor(.orange)
                    } else if r.externalConnected {
                        Text(String(format: "%.1fV · %.1fA", r.adapterVoltageV, r.adapterCurrentA))
                            .font(.system(size: 9.5, design: .monospaced))
                            .foregroundColor(.secondary)
                    }
                }
            }

            HStack(spacing: 6) {
                MetricPill(label: "CPU", value: String(format: "%.0f%%", m.cpuTotalPercent), color: m.cpuTotalPercent > 75 ? .orange : .primary)
                MetricPill(label: "RAM", value: String(format: "%.0f%%", m.memUsedPercent), color: m.memUsedPercent > 85 ? .orange : .primary)
                MetricPill(label: "SWAP", value: String(format: "%.1fG", m.swapUsedGB), color: m.swapUsedGB > configStore.config.thresholds.swapWarningGB ? .red : .primary)
                MetricPill(label: "FIXES", value: "\(recommendations.count)", color: criticalOrWarningCount > 0 ? .orange : .green)
            }
        }
    }

    // MARK: - Overview Tab

    private var overviewTab: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 8) {
                // Power Strip
                HStack(alignment: .center, spacing: 8) {
                    VStack(alignment: .leading, spacing: 1) {
                        HStack(alignment: .firstTextBaseline, spacing: 3) {
                            Text(r.externalConnected ? "\(r.negotiatedWatts)" : String(format: "%.1f", abs(r.batteryNetWatts)))
                                .font(.system(size: 30, weight: .bold, design: .rounded))
                                .monospacedDigit()
                            Text(r.externalConnected ? "W" : "W draw")
                                .font(.system(size: 14, weight: .semibold, design: .rounded))
                                .foregroundColor(.secondary)
                        }
                        if r.externalConnected {
                            HStack(spacing: 4) {
                                Text(String(format: "%.1fV · %.1fA", r.adapterVoltageV, r.adapterCurrentA))
                                    .font(.system(size: 9.5, design: .monospaced))
                                    .foregroundColor(.secondary)
                                if let rated = r.adapterRatedWatts, r.isUnderpoweredCable {
                                    Text("(\(rated)W brick)")
                                        .font(.system(size: 9.5, weight: .semibold))
                                        .foregroundColor(.orange)
                                }
                            }
                        }
                    }

                    Spacer()

                    VStack(alignment: .trailing, spacing: 3) {
                        HStack(spacing: 4) {
                            Text(netPowerText)
                                .font(.system(size: 11.5, weight: .bold, design: .rounded))
                                .foregroundColor(netPowerColor)
                            Text("· \(r.batteryPercent)%")
                                .font(.system(size: 11.5, weight: .bold, design: .rounded))
                                .foregroundColor(r.batteryPercent <= 10 ? .red : .primary)
                        }
                        HStack(spacing: 4) {
                            Text("CPU Cap:")
                                .font(.system(size: 9.5))
                                .foregroundColor(.secondary)
                            Text("\(r.cpuSpeedLimit)%")
                                .font(.system(size: 10, weight: .bold, design: .rounded))
                                .foregroundColor(r.cpuSpeedLimit < configStore.config.thresholds.cpuThrottlePercent ? .red : .green)
                            Text("· Up \(m.uptimeFormatted)")
                                .font(.system(size: 9.5))
                                .foregroundColor(.secondary)
                        }
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(Color.primary.opacity(0.06))
                .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))

                // 2x2 Core Performance Grid
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 7), GridItem(.flexible(), spacing: 7)], spacing: 7) {
                    perfCard(
                        title: "CPU",
                        value: String(format: "%.0f%%", m.cpuTotalPercent),
                        subtitle: String(format: "Load %.1f · %d cores", m.loadAvg1m, m.coreCount),
                        fraction: m.cpuTotalPercent / 100.0,
                        color: m.cpuTotalPercent > 75 ? .red : (m.cpuTotalPercent > 45 ? .orange : .blue)
                    )
                    perfCard(
                        title: "MEMORY",
                        value: String(format: "%.1f / %.0f GB", m.memUsedGB, m.memTotalGB),
                        subtitle: String(format: "%.1fG comp · %.1fG wired", m.memCompressedGB, m.memWiredGB),
                        fraction: m.memUsedPercent / 100.0,
                        color: m.memUsedPercent > 88 ? .red : (m.memUsedPercent > 75 ? .orange : .green)
                    )
                    perfCard(
                        title: "SWAP",
                        value: String(format: "%.1f GB", m.swapUsedGB),
                        subtitle: m.swapTotalGB > 0 ? String(format: "of %.0f GB allocated", m.swapTotalGB) : "No swap active",
                        fraction: m.swapTotalGB > 0 ? (m.swapUsedGB / m.swapTotalGB) : 0,
                        color: m.swapUsedGB > configStore.config.thresholds.swapCriticalGB ? .red : (m.swapUsedGB > configStore.config.thresholds.swapWarningGB ? .orange : .green)
                    )
                    perfCard(
                        title: "DISK",
                        value: String(format: "%.0f GB free", m.diskFreeGB),
                        subtitle: String(format: "%.0f%% used of %.0f GB", m.diskUsedPercent, m.diskTotalGB),
                        fraction: m.diskUsedPercent / 100.0,
                        color: m.diskUsedPercent > 92 ? .red : (m.diskUsedPercent > configStore.config.thresholds.diskWarningPercent ? .orange : .teal)
                    )
                }

                // CPU History + Live Network Strip
                VStack(alignment: .leading, spacing: 3) {
                    HStack {
                        Text("CPU HISTORY")
                            .font(.system(size: 8.5, weight: .semibold))
                            .foregroundColor(.secondary)
                        Spacer()
                        Text(String(format: "↓%.1f ↑%.1f MB/s", m.netDownMBs, m.netUpMBs))
                            .font(.system(size: 9, design: .monospaced))
                            .foregroundColor(.secondary)
                    }
                    SparklineView(values: system.cpuHistory, accentColor: .blue, showZeroLine: false, fixedMin: 0, fixedMax: 100)
                        .frame(height: 28)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(Color.primary.opacity(0.06))
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))

                // Dynamic Module & Plugin Summary Tiles
                if !homeSummaryTiles.isEmpty {
                    LazyVGrid(columns: [GridItem(.flexible(), spacing: 7), GridItem(.flexible(), spacing: 7)], spacing: 7) {
                        ForEach(homeSummaryTiles) { tile in
                            Button(action: { selectedTab = tile.destination }) {
                                HStack(spacing: 6) {
                                    Image(systemName: tile.icon)
                                        .font(.system(size: 12))
                                        .foregroundColor(tile.iconColor)
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(tile.title)
                                            .font(.system(size: 10.5, weight: .semibold))
                                            .foregroundColor(.primary)
                                            .lineLimit(1)
                                        Text(tile.subtitle)
                                            .font(.system(size: 9))
                                            .foregroundColor(tile.subtitleColor)
                                            .lineLimit(1)
                                    }
                                    Spacer(minLength: 2)
                                    Image(systemName: "chevron.right")
                                        .font(.system(size: 9, weight: .semibold))
                                        .foregroundColor(.secondary)
                                }
                                .padding(.horizontal, 9)
                                .padding(.vertical, 8)
                                .background(Color.primary.opacity(0.07))
                                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(TactileButtonStyle())
                        }
                    }
                }

                // Top Recommendation Banner
                if let top = recommendations.first {
                    Button(action: { selectedTab = .advisor }) {
                        HStack(spacing: 7) {
                            Image(systemName: "wand.and.stars")
                                .font(.system(size: 11, weight: .bold))
                                .foregroundColor(top.severity.color)
                            VStack(alignment: .leading, spacing: 1) {
                                Text("\(recommendations.count) Recommended Fix\(recommendations.count == 1 ? "" : "es") Available")
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .foregroundColor(top.severity.color)
                                Text("Top: \(top.title)")
                                    .font(.system(size: 9.5))
                                    .foregroundColor(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer()
                            Text("Fix →")
                                .font(.system(size: 10, weight: .bold))
                                .foregroundColor(top.severity.color)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .background(top.severity.color.opacity(0.14))
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(TactileButtonStyle())
                }
            }
        }
    }

    // MARK: - Advisor / Recommendations Tab

    private var advisorTab: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                VStack(alignment: .leading, spacing: 1) {
                    Text(recommendations.isEmpty ? "System Looks Healthy" : "\(recommendations.count) Actionable Recommendation\(recommendations.count == 1 ? "" : "s")")
                        .font(.system(size: 11, weight: .semibold))
                    Text("Live checks across Core, Modules & Plugins")
                        .font(.system(size: 9))
                        .foregroundColor(.secondary)
                }
                Spacer()
                Button(action: {
                    power.refresh()
                    system.refreshMetrics()
                    system.refreshProcesses()
                    if dockerActive { docker.refresh(includeStats: false) }
                    pluginManager.pollDuePlugins(activePluginID: nil)
                }) {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 10.5, weight: .semibold))
                        .frame(width: 24, height: 24)
                        .background(Color.primary.opacity(0.08))
                        .clipShape(Circle())
                        .contentShape(Circle())
                }
                .buttonStyle(TactileButtonStyle())
                .help("Re-scan system metrics")
            }

            if let msg = advisorBanner {
                HStack(spacing: 5) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 10))
                        .foregroundColor(.green)
                    Text(msg)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundColor(.green)
                        .lineLimit(2)
                    Spacer()
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(Color.green.opacity(0.14))
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            }

            if recommendations.isEmpty {
                VStack(spacing: 8) {
                    Spacer()
                    Image(systemName: "checkmark.seal.fill")
                        .font(.system(size: 32))
                        .foregroundColor(.green)
                    Text("No active bottlenecks detected")
                        .font(.system(size: 12.5, weight: .semibold))
                    Text("Power, CPU speed, swap, enabled modules, and plugins all look healthy right now.")
                        .font(.system(size: 10))
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 20)
                    Spacer()
                }
                .frame(maxWidth: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 7) {
                        ForEach(recommendations) { rec in
                            recommendationCard(rec)
                        }
                    }
                    .padding(.trailing, 2)
                }
            }
        }
    }

    private func recommendationCard(_ rec: RecommendationItem) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: rec.icon)
                    .font(.system(size: 11, weight: .bold))
                    .foregroundColor(rec.severity.color)
                Text(rec.title)
                    .font(.system(size: 11, weight: .semibold))
                    .lineLimit(1)
                Spacer()
                tinyTag(rec.severity.badge, color: rec.severity.color)
            }

            Text(rec.detail)
                .font(.system(size: 9.5))
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 6) {
                ForEach(rec.actions) { action in
                    let isBusy = busyActionID == action.id
                    Button(action: { executeAction(action) }) {
                        HStack(spacing: 4) {
                            if isBusy {
                                ProgressView()
                                    .controlSize(.small)
                                    .scaleEffect(0.6)
                            } else {
                                Image(systemName: action.icon)
                                    .font(.system(size: 9, weight: .bold))
                            }
                            Text(action.label)
                                .font(.system(size: 9.5, weight: .semibold))
                                .lineLimit(1)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(action.tint.opacity(0.20))
                        .foregroundColor(action.tint)
                        .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(TactileButtonStyle())
                    .disabled(busyActionID != nil)
                }
                Spacer(minLength: 0)
            }
        }
        .padding(9)
        .background(Color.primary.opacity(0.06))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(rec.severity.color.opacity(0.25), lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private func executeAction(_ action: RecommendationAction) {
        switch action.kind {
        case .navigateTab(let tab):
            selectedTab = tab
        case .killPID(let pid):
            system.terminatePID(pid)
            showAdvisorMessage("Sent quit signal to PID \(pid)")
        case .restartBluetooth:
            busyActionID = action.id
            system.restartBluetoothDaemon { msg in
                busyActionID = nil
                showAdvisorMessage(msg)
            }
        case .quitApp(let pid, let name):
            system.quitAppByPID(pid, name: name) { msg in
                showAdvisorMessage(msg)
            }
        case .openChromeDiscards:
            chrome.openChromeDiscards()
            showAdvisorMessage("Opened chrome://discards in Chrome")
        case .openChromeMemorySaver:
            chrome.openChromeMemorySaver()
            showAdvisorMessage("Opened Chrome Memory Saver settings")
        case .closeChromeDupes:
            chrome.closeDuplicateTabs()
            showAdvisorMessage("Closing duplicate Chrome tabs…")
        case .stopUnhealthyDocker:
            busyActionID = action.id
            docker.stopUnhealthyContainers { msg in
                busyActionID = nil
                showAdvisorMessage(msg)
            }
        case .stopAllDocker:
            docker.stopAllRunning()
            showAdvisorMessage("Stopping all running Docker containers…")
        case .quitDockerDesktop:
            docker.quitDockerDesktop()
            showAdvisorMessage("Quitting Docker Desktop…")
        case .pruneDockerCache:
            busyActionID = action.id
            docker.pruneUnusedCache { msg in
                busyActionID = nil
                showAdvisorMessage(msg)
            }
        case .promptRestart:
            system.promptSystemRestart { msg in
                showAdvisorMessage(msg)
            }
        case .runPluginAction(let pluginID, let spec):
            busyActionID = action.id
            pluginManager.runAction(pluginID: pluginID, action: spec) { msg in
                busyActionID = nil
                showAdvisorMessage(msg)
            }
        }
    }

    private func showAdvisorMessage(_ msg: String) {
        advisorBanner = msg
        DispatchQueue.main.asyncAfter(deadline: .now() + 4.5) {
            if advisorBanner == msg { advisorBanner = nil }
        }
    }

    private func perfCard(title: String, value: String, subtitle: String, fraction: Double, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.system(size: 8.5, weight: .semibold))
                .foregroundColor(.secondary)
            Text(value)
                .font(.system(size: 13, weight: .bold, design: .rounded))
                .foregroundColor(.primary)
                .monospacedDigit()
                .lineLimit(1)
            MiniBar(fraction: fraction, color: color)
            Text(subtitle)
                .font(.system(size: 9))
                .foregroundColor(.secondary)
                .lineLimit(1)
        }
        .padding(8)
        .background(Color.primary.opacity(0.06))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    // MARK: - Power Detail Tab

    private var powerTab: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    if r.externalConnected {
                        Text("\(r.negotiatedWatts)")
                            .font(.system(size: 44, weight: .bold, design: .rounded))
                            .monospacedDigit()
                        Text("W")
                            .font(.system(size: 20, weight: .semibold, design: .rounded))
                            .foregroundColor(.secondary)
                    } else {
                        Text(String(format: "%.1f", abs(r.batteryNetWatts)))
                            .font(.system(size: 40, weight: .bold, design: .rounded))
                            .monospacedDigit()
                        Text("W draw")
                            .font(.system(size: 15, weight: .semibold, design: .rounded))
                            .foregroundColor(.secondary)
                    }
                    Spacer()
                    VStack(alignment: .trailing, spacing: 2) {
                        if r.externalConnected {
                            Text(String(format: "%.1fV · %.1fA", r.adapterVoltageV, r.adapterCurrentA))
                                .font(.system(size: 12, weight: .medium, design: .monospaced))
                            Text(r.adapterName)
                                .font(.system(size: 10))
                                .foregroundColor(.secondary)
                                .lineLimit(1)
                            if let rated = r.adapterRatedWatts, r.isUnderpoweredCable {
                                Text("Capped below \(rated)W — check cable/hub")
                                    .font(.system(size: 9.5, weight: .semibold))
                                    .foregroundColor(.orange)
                            }
                        } else {
                            Text("Unplugged")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundColor(.blue)
                        }
                    }
                }

                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("NET BATTERY POWER (W)")
                            .font(.system(size: 8.5, weight: .semibold))
                            .foregroundColor(.secondary)
                        Spacer()
                        Text(netPowerText)
                            .font(.system(size: 11, weight: .bold, design: .monospaced))
                            .foregroundColor(netPowerColor)
                    }
                    SparklineView(values: power.history, accentColor: netPowerColor, showZeroLine: true)
                        .frame(height: 56)
                }
                .padding(10)
                .background(Color.primary.opacity(0.06))
                .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))

                LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)], spacing: 8) {
                    MetricPill(label: "BATTERY CHARGE", value: "\(r.batteryPercent)%", color: r.batteryPercent <= 10 ? .red : .primary)
                    MetricPill(label: "CPU SPEED CAP", value: "\(r.cpuSpeedLimit)%", color: r.cpuSpeedLimit < configStore.config.thresholds.cpuThrottlePercent ? .red : .green)
                    MetricPill(label: "PACK VOLTAGE / CUR", value: String(format: "%.2fV · %dmA", r.batteryVoltageV, r.batteryCurrentMA), color: .primary)
                    MetricPill(label: "BATTERY TEMP", value: String(format: "%.1f °C", r.batteryTempC), color: r.batteryTempC > 38 ? .orange : .primary)
                    MetricPill(label: "BATTERY HEALTH", value: "\(r.healthPercent)% (\(r.maxCapacityMAh) mAh)", color: r.healthPercent < 80 ? .orange : .green)
                    MetricPill(label: "CYCLE COUNT", value: "\(r.cycleCount) cycles", color: r.cycleCount > 1000 ? .orange : .primary)
                }
            }
        }
    }

    // MARK: - Docker Management Tab

    private var dockerTab: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Picker("", selection: $dockerMode) {
                    ForEach(DockerViewMode.allCases, id: \.self) { mode in
                        Text(mode.rawValue).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 155)

                Spacer()

                Button(action: { docker.refresh(includeStats: true) }) {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 11, weight: .semibold))
                        .frame(width: 24, height: 24)
                        .background(Color.primary.opacity(0.08))
                        .clipShape(Circle())
                        .contentShape(Circle())
                }
                .buttonStyle(TactileButtonStyle())
                .help("Refresh Docker status & stats")

                if docker.isDaemonRunning {
                    if docker.runningCount > 0 {
                        Button(action: {
                            if confirmStopAll {
                                confirmStopAll = false
                                docker.stopAllRunning()
                            } else {
                                confirmStopAll = true
                            }
                        }) {
                            Text(confirmStopAll ? "Confirm?" : "Stop All")
                                .font(.system(size: 10, weight: .semibold))
                                .padding(.horizontal, 7)
                                .padding(.vertical, 4)
                                .background(confirmStopAll ? Color.red.opacity(0.35) : Color.orange.opacity(0.22))
                                .foregroundColor(confirmStopAll ? .red : .orange)
                                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(TactileButtonStyle())
                        .disabled(docker.busyTargets.contains("all"))
                    }

                    Button(action: { docker.quitDockerDesktop() }) {
                        Image(systemName: "power")
                            .font(.system(size: 10.5, weight: .bold))
                            .foregroundColor(.red)
                            .frame(width: 24, height: 24)
                            .background(Color.red.opacity(0.15))
                            .clipShape(Circle())
                            .contentShape(Circle())
                    }
                    .buttonStyle(TactileButtonStyle())
                    .help("Quit Docker Desktop")
                } else {
                    Button("Start Docker") { docker.openDockerDesktop() }
                        .font(.system(size: 10.5, weight: .semibold))
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                }
            }

            if let msg = docker.lastMessage {
                Text(msg)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundColor(.cyan)
                    .lineLimit(1)
            }

            if !docker.isDaemonRunning {
                VStack(spacing: 8) {
                    Spacer()
                    Image(systemName: "shippingbox")
                        .font(.system(size: 26))
                        .foregroundColor(.secondary)
                    Text("Docker daemon is not running")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(.secondary)
                    Spacer()
                }
                .frame(maxWidth: .infinity)
            } else if docker.containers.isEmpty {
                VStack(spacing: 8) {
                    Spacer()
                    Text("No Docker containers found")
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                    Spacer()
                }
                .frame(maxWidth: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 6) {
                        if dockerMode == .stacks {
                            ForEach(docker.stacks) { stack in
                                stackRow(stack)
                            }
                        } else {
                            ForEach(docker.containers) { container in
                                containerRow(container)
                            }
                        }
                    }
                    .padding(.trailing, 2)
                }
            }
        }
    }

    private func stackRow(_ stack: DockerStack) -> some View {
        let busyKey = "stack:\(stack.project)"
        let isBusy = docker.busyTargets.contains(busyKey)

        return HStack(spacing: 8) {
            Circle()
                .fill(stack.runningCount > 0 ? (stack.unhealthyCount > 0 ? Color.orange : Color.green) : Color.gray.opacity(0.5))
                .frame(width: 7, height: 7)

            VStack(alignment: .leading, spacing: 2) {
                Text(stack.project)
                    .font(.system(size: 11, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)

                HStack(spacing: 6) {
                    Text("\(stack.runningCount)/\(stack.totalCount) running")
                        .font(.system(size: 9.5))
                        .foregroundColor(.secondary)
                    if stack.totalCPU > 0.1 {
                        Text(String(format: "%.1f%% CPU", stack.totalCPU))
                            .font(.system(size: 9.5, design: .monospaced))
                            .foregroundColor(stack.totalCPU > 30 ? .orange : .secondary)
                    }
                    if stack.unhealthyCount > 0 {
                        Text("\(stack.unhealthyCount) unhealthy")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundColor(.orange)
                    }
                }
            }

            Spacer()

            if isBusy {
                ProgressView()
                    .controlSize(.small)
                    .scaleEffect(0.7)
            } else {
                if stack.runningCount > 0 {
                    smallActionBtn(icon: "arrow.clockwise", color: .blue, help: "Restart stack") {
                        docker.performStackAction("restart", stack: stack)
                    }
                    smallActionBtn(icon: "stop.fill", color: .red, help: "Stop stack") {
                        docker.performStackAction("stop", stack: stack)
                    }
                } else {
                    smallActionBtn(icon: "play.fill", color: .green, help: "Start stack") {
                        docker.performStackAction("start", stack: stack)
                    }
                }
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 7)
        .background(Color.primary.opacity(0.06))
        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
    }

    private func containerRow(_ c: DockerContainer) -> some View {
        let isBusy = docker.busyTargets.contains(c.id)

        return HStack(spacing: 8) {
            Circle()
                .fill(c.isRunning ? (c.isUnhealthy ? Color.orange : Color.green) : Color.gray.opacity(0.5))
                .frame(width: 7, height: 7)

            VStack(alignment: .leading, spacing: 2) {
                Text(c.name)
                    .font(.system(size: 10.5, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                HStack(spacing: 5) {
                    Text(c.isRunning ? (c.isUnhealthy ? "unhealthy" : "running") : c.state)
                        .font(.system(size: 9, weight: .medium))
                        .foregroundColor(c.isUnhealthy ? .orange : .secondary)
                    if let cpu = c.cpuPercent, c.isRunning {
                        Text(String(format: "%.1f%%", cpu))
                            .font(.system(size: 9, design: .monospaced))
                            .foregroundColor(cpu > 20 ? .orange : .secondary)
                    }
                    if let mem = c.memUsage, c.isRunning {
                        Text(mem)
                            .font(.system(size: 9, design: .monospaced))
                            .foregroundColor(.secondary)
                    }
                }
            }

            Spacer()

            if isBusy {
                ProgressView()
                    .controlSize(.small)
                    .scaleEffect(0.7)
            } else if c.isRunning {
                smallActionBtn(icon: "arrow.clockwise", color: .blue, help: "Restart container") {
                    docker.performContainerAction("restart", container: c)
                }
                smallActionBtn(icon: "stop.fill", color: .red, help: "Stop container") {
                    docker.performContainerAction("stop", container: c)
                }
            } else {
                smallActionBtn(icon: "play.fill", color: .green, help: "Start container") {
                    docker.performContainerAction("start", container: c)
                }
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
        .background(Color.primary.opacity(0.06))
        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
    }

    // MARK: - Chrome Tab & Process Manager

    private var chromeTab: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                Picker("", selection: $chromeMode) {
                    ForEach(ChromeViewMode.allCases, id: \.self) { mode in
                        Text(mode.rawValue).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 155)

                Spacer()

                if chromeMode == .processes {
                    Picker("", selection: $chrome.processSort) {
                        ForEach(ChromeProcessSort.allCases, id: \.self) { sort in
                            Text(sort.rawValue).tag(sort)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 82)
                } else if chrome.duplicateCount > 0 {
                    Button(action: { chrome.closeDuplicateTabs() }) {
                        Text("Dupes (\(chrome.duplicateCount))")
                            .font(.system(size: 9.5, weight: .semibold))
                            .padding(.horizontal, 7)
                            .padding(.vertical, 4)
                            .background(Color.orange.opacity(0.22))
                            .foregroundColor(.orange)
                            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    }
                    .buttonStyle(TactileButtonStyle())
                    .help("Close duplicate tabs with identical URLs (keeps one copy)")
                }

                Button(action: { chrome.openChromeDiscards() }) {
                    Text("Discards")
                        .font(.system(size: 9.5, weight: .semibold))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 4)
                        .background(Color.blue.opacity(0.20))
                        .foregroundColor(.blue)
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                .buttonStyle(TactileButtonStyle())
                .help("Open chrome://discards to inspect & sleep heavy tabs without closing them")

                Button(action: { chrome.refreshAll() }) {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 10.5, weight: .semibold))
                        .frame(width: 24, height: 24)
                        .background(Color.primary.opacity(0.08))
                        .clipShape(Circle())
                        .contentShape(Circle())
                }
                .buttonStyle(TactileButtonStyle())
                .help("Refresh Chrome tabs & processes")
            }

            if !chrome.processes.isEmpty {
                HStack(spacing: 6) {
                    Text(String(format: "Total %.1fG", m.chromeMemGB))
                        .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                    Text("·").foregroundColor(.secondary)
                    Text(String(format: "Tabs %.1fG", chrome.tabsMemGB))
                        .font(.system(size: 9.5, design: .monospaced))
                        .foregroundColor(.blue)
                    Text(String(format: "Ext %.1fG", chrome.extMemGB))
                        .font(.system(size: 9.5, design: .monospaced))
                        .foregroundColor(chrome.extMemGB >= 1.0 ? .orange : .purple)
                    Text(String(format: "Core %.1fG", chrome.coreMemGB))
                        .font(.system(size: 9.5, design: .monospaced))
                        .foregroundColor(.secondary)
                    Spacer()
                    Text("\(chrome.tabs.count) tabs")
                        .font(.system(size: 9, weight: .medium))
                        .foregroundColor(.secondary)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(Color.primary.opacity(0.06))
                .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            }

            if let msg = chrome.lastMessage {
                Text(msg)
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundColor(.cyan)
                    .lineLimit(1)
            }

            if chromeMode == .processes {
                chromeProcessesView
            } else {
                chromeTabsView
            }
        }
    }

    private var chromeProcessesView: some View {
        VStack(alignment: .leading, spacing: 5) {
            if chrome.processes.isEmpty {
                VStack(spacing: 6) {
                    Spacer()
                    Image(systemName: "globe")
                        .font(.system(size: 24))
                        .foregroundColor(.secondary)
                    Text("No Chrome processes running")
                        .font(.system(size: 11.5))
                        .foregroundColor(.secondary)
                    Spacer()
                }
                .frame(maxWidth: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 5) {
                        ForEach(chrome.processes) { p in
                            chromeProcessRow(p)
                        }
                    }
                    .padding(.trailing, 2)
                }

                Text("Exact RAM & CPU per Chrome process. Kill a heavy TAB PID to free RAM & reveal it ('Aw, Snap!'), or press Shift+Esc in Chrome.")
                    .font(.system(size: 8.5))
                    .foregroundColor(.secondary)
                    .lineLimit(2)
            }
        }
    }

    private func chromeProcessRow(_ p: ChromeProcessItem) -> some View {
        let kindColor: Color = {
            switch p.kind {
            case .tab: return .blue
            case .ext: return .purple
            case .gpu: return .teal
            case .network: return .cyan
            case .utility: return .gray
            case .browser: return .orange
            }
        }()

        let heatColor: Color = {
            if p.rssMB >= 1000 || p.cpuPercent >= 40 { return .red }
            if p.rssMB >= 400 || p.cpuPercent >= 15 { return .orange }
            if p.rssMB >= 150 || p.cpuPercent >= 5 { return .yellow }
            return .green
        }()

        let ramText = p.rssMB >= 1024
            ? String(format: "%.2f GB", p.rssMB / 1024.0)
            : String(format: "%.0f MB", p.rssMB)

        return HStack(spacing: 7) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
                    tinyTag(p.kind.rawValue, color: kindColor)
                    Text("PID \(p.pid)")
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    Text("· \(p.elapsed)")
                        .font(.system(size: 9))
                        .foregroundColor(.secondary)
                    if p.rssMB >= 400 || p.cpuPercent >= 15 {
                        tinyTag(p.heavinessLabel, color: heatColor)
                    }
                }
                MiniBar(fraction: p.heaviness, color: heatColor)
            }

            Spacer(minLength: 4)

            VStack(alignment: .trailing, spacing: 1) {
                Text(ramText)
                    .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                    .foregroundColor(p.rssMB >= 400 ? heatColor : .primary)
                Text(String(format: "%.1f%% CPU", p.cpuPercent))
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundColor(p.cpuPercent >= 15 ? heatColor : .secondary)
            }
            .frame(width: 62, alignment: .trailing)

            if p.kind.canKillSafely {
                smallActionBtn(
                    icon: "xmark",
                    color: .red,
                    help: p.kind == .tab
                        ? "Kill tab renderer PID \(p.pid) (frees \(ramText) & shows 'Aw, Snap!' on that tab without losing URL)"
                        : "Restart Chrome \(p.kind.rawValue) PID \(p.pid)"
                ) {
                    chrome.killChromeProcess(p)
                }
            } else {
                Color.clear.frame(width: 24, height: 24)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(Color.primary.opacity(0.06))
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private var chromeTabsView: some View {
        VStack(alignment: .leading, spacing: 6) {
            if chrome.isChromeRunning && chrome.permissionError == nil {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 10))
                        .foregroundColor(.secondary)
                    TextField("Filter tabs by title or URL…", text: $chromeSearch)
                        .textFieldStyle(.plain)
                        .font(.system(size: 11))
                    if !chromeSearch.isEmpty {
                        Button(action: { chromeSearch = "" }) {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 10))
                                .foregroundColor(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(Color.primary.opacity(0.07))
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            }

            if let err = chrome.permissionError {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Automation Permission Needed")
                        .font(.system(size: 11.5, weight: .semibold))
                    Text(err)
                        .font(.system(size: 10))
                        .foregroundColor(.secondary)
                    HStack(spacing: 8) {
                        Button("Open Privacy Settings") { chrome.openAutomationSettings() }
                            .controlSize(.small)
                        Button("Retry") { chrome.refreshTabs() }
                            .controlSize(.small)
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.orange.opacity(0.12))
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            } else if !chrome.isChromeRunning {
                VStack(spacing: 6) {
                    Spacer()
                    Image(systemName: "globe")
                        .font(.system(size: 24))
                        .foregroundColor(.secondary)
                    Text("Google Chrome is not running")
                        .font(.system(size: 11.5))
                        .foregroundColor(.secondary)
                    Spacer()
                }
                .frame(maxWidth: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 5) {
                        ForEach(filteredChromeTabs) { tab in
                            let heatColor: Color = {
                                switch tab.heaviness {
                                case .high: return .orange
                                case .medium: return .yellow
                                case .low: return .green
                                }
                            }()

                            HStack(spacing: 6) {
                                RoundedRectangle(cornerRadius: 2)
                                    .fill(heatColor)
                                    .frame(width: 3, height: 24)

                                VStack(alignment: .leading, spacing: 2) {
                                    Text(tab.displayTitle)
                                        .font(.system(size: 10.5, weight: .semibold))
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                    HStack(spacing: 4) {
                                        Text(tab.host)
                                            .font(.system(size: 9))
                                            .foregroundColor(.secondary)
                                            .lineLimit(1)
                                        if tab.heaviness != .low {
                                            tinyTag(tab.heaviness.label, color: heatColor)
                                        }
                                        if tab.isDuplicate {
                                            tinyTag("DUPE", color: .red)
                                        }
                                        if let reason = tab.heavyReason {
                                            tinyTag(reason, color: .purple)
                                        }
                                        if tab.sameHostCount >= 3 {
                                            tinyTag("\(tab.sameHostCount)×", color: .cyan)
                                        }
                                        if tab.isLoading {
                                            tinyTag("LOAD", color: .blue)
                                        }
                                    }
                                }

                                Spacer()

                                smallActionBtn(icon: "arrow.up.right", color: .blue, help: "Jump to tab in Chrome") {
                                    chrome.focusTab(tab)
                                }
                                smallActionBtn(icon: "xmark", color: .red, help: "Close this tab") {
                                    chrome.closeTab(tab)
                                }
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .background(Color.primary.opacity(0.06))
                            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        }
                    }
                    .padding(.trailing, 2)
                }

                Text("Sorted by estimated heaviness. Switch to 'Processes' for exact MB & CPU %, or click Discards to sleep tabs.")
                    .font(.system(size: 8.5))
                    .foregroundColor(.secondary)
                    .lineLimit(2)
            }
        }
    }

    // MARK: - External Script Plugin Tab

    private func pluginTab(_ plugin: LoadedPlugin) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                Image(systemName: plugin.manifest.icon)
                    .font(.system(size: 12, weight: .bold))
                    .foregroundColor(.cyan)
                VStack(alignment: .leading, spacing: 1) {
                    Text(plugin.payload?.summary ?? plugin.manifest.title)
                        .font(.system(size: 11, weight: .semibold))
                        .lineLimit(1)
                    Text(plugin.payload?.subtitle ?? "Plugin: \(plugin.manifest.id)")
                        .font(.system(size: 9))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
                Spacer()

                Button(action: { configStore.openConfigFolder() }) {
                    Image(systemName: "folder")
                        .font(.system(size: 10, weight: .semibold))
                        .frame(width: 24, height: 24)
                        .background(Color.primary.opacity(0.08))
                        .clipShape(Circle())
                        .contentShape(Circle())
                }
                .buttonStyle(TactileButtonStyle())
                .help("Open config & plugins folder")

                Button(action: { pluginManager.pollPlugin(id: plugin.id, force: true) }) {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 10.5, weight: .semibold))
                        .frame(width: 24, height: 24)
                        .background(Color.primary.opacity(0.08))
                        .clipShape(Circle())
                        .contentShape(Circle())
                }
                .buttonStyle(TactileButtonStyle())
                .help("Refresh plugin")
            }

            if let msg = pluginManager.lastMessage {
                Text(msg)
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundColor(.cyan)
                    .lineLimit(1)
            }

            if let err = plugin.lastError {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Plugin Error")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundColor(.orange)
                    Text(err)
                        .font(.system(size: 9.5, design: .monospaced))
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(9)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.orange.opacity(0.14))
                .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
            }

            let items = plugin.payload?.items ?? []
            if items.isEmpty && plugin.lastError == nil {
                VStack(spacing: 6) {
                    Spacer()
                    Image(systemName: plugin.manifest.icon)
                        .font(.system(size: 24))
                        .foregroundColor(.secondary)
                    Text(plugin.lastUpdated == nil ? "Loading \(plugin.manifest.title)…" : "No active items")
                        .font(.system(size: 11.5))
                        .foregroundColor(.secondary)
                    Spacer()
                }
                .frame(maxWidth: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 5) {
                        ForEach(items) { item in
                            pluginItemRow(pluginID: plugin.id, item: item)
                        }
                    }
                    .padding(.trailing, 2)
                }
            }
        }
    }

    private func pluginItemRow(pluginID: String, item: PluginListItem) -> some View {
        let rowKey = "\(pluginID):\(item.id)"
        let isExpanded = expandedPluginItemID == rowKey
        let statusColor: Color = {
            switch item.status?.lowercased() {
            case "ok", "running", "healthy": return .green
            case "warn", "warning": return .orange
            case "error", "unhealthy": return .red
            default: return .gray.opacity(0.6)
            }
        }()

        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 7) {
                Circle()
                    .fill(statusColor)
                    .frame(width: 7, height: 7)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 4) {
                        Text(item.title)
                            .font(.system(size: 10.5, weight: .semibold))
                            .lineLimit(1)
                            .truncationMode(.middle)
                        if let tag = item.tag, !tag.isEmpty {
                            tinyTag(tag, color: statusColor)
                        }
                    }
                    if let sub = item.subtitle, !sub.isEmpty {
                        Text(sub)
                            .font(.system(size: 9))
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: 4)

                if let actions = item.actions {
                    ForEach(actions, id: \.stableID) { act in
                        let busyKey = "\(pluginID):\(act.stableID)"
                        let confirmKey = "\(rowKey):\(act.stableID)"
                        let isBusy = pluginManager.busyActionKey == busyKey
                        let isConfirming = pendingPluginConfirmKey == confirmKey
                        let tint = PluginManager.parseColor(act.tint) ?? .blue

                        if isBusy {
                            ProgressView()
                                .controlSize(.small)
                                .scaleEffect(0.7)
                        } else if isConfirming {
                            Button(action: {
                                pendingPluginConfirmKey = nil
                                pluginManager.runAction(pluginID: pluginID, action: act)
                            }) {
                                Text("Confirm?")
                                    .font(.system(size: 9, weight: .bold))
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 3)
                                    .background(Color.red.opacity(0.32))
                                    .foregroundColor(.red)
                                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                            }
                            .buttonStyle(TactileButtonStyle())
                        } else if let icon = act.icon, !icon.isEmpty {
                            smallActionBtn(icon: icon, color: tint, help: act.label) {
                                if act.needsConfirm {
                                    pendingPluginConfirmKey = confirmKey
                                } else {
                                    pluginManager.runAction(pluginID: pluginID, action: act)
                                }
                            }
                        } else {
                            Button(action: {
                                if act.needsConfirm {
                                    pendingPluginConfirmKey = confirmKey
                                } else {
                                    pluginManager.runAction(pluginID: pluginID, action: act)
                                }
                            }) {
                                Text(act.label)
                                    .font(.system(size: 9, weight: .semibold))
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 4)
                                    .background(tint.opacity(0.20))
                                    .foregroundColor(tint)
                                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                            }
                            .buttonStyle(TactileButtonStyle())
                        }
                    }
                }
            }
            .contentShape(Rectangle())
            .onTapGesture {
                if item.detail != nil {
                    withAnimation(.easeInOut(duration: 0.14)) {
                        expandedPluginItemID = isExpanded ? nil : rowKey
                    }
                }
            }

            if isExpanded, let detail = item.detail, !detail.isEmpty {
                Text(detail)
                    .font(.system(size: 9))
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, 14)
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
        .background(Color.primary.opacity(isExpanded ? 0.10 : 0.06))
        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
    }

    // MARK: - Top Processes Tab

    private var procsTab: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Picker("", selection: $system.processSort) {
                    ForEach(ProcessSortMode.allCases, id: \.self) { mode in
                        Text("Top \(mode.rawValue)").tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 155)

                Spacer()

                Text("Click row for info")
                    .font(.system(size: 9))
                    .foregroundColor(.secondary)

                Button(action: { system.refreshProcesses() }) {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 11, weight: .semibold))
                        .frame(width: 24, height: 24)
                        .background(Color.primary.opacity(0.08))
                        .clipShape(Circle())
                        .contentShape(Circle())
                }
                .buttonStyle(TactileButtonStyle())
            }

            ScrollView {
                LazyVStack(spacing: 5) {
                    ForEach(system.topProcesses) { proc in
                        processRow(proc)
                    }
                }
                .padding(.trailing, 2)
            }
        }
    }

    private func processCategoryColor(_ cat: ProcessCategory) -> Color {
        switch cat {
        case .system: return .gray
        case .docker: return .cyan
        case .chromeTab: return .blue
        case .chromeExt: return .purple
        case .app: return .green
        case .dev: return .orange
        }
    }

    private func processRow(_ proc: ProcessInfoItem) -> some View {
        let isExpanded = expandedPID == proc.pid
        let catColor = processCategoryColor(proc.category)
        let ramText = proc.rssMB >= 1024
            ? String(format: "%.1fG", proc.rssMB / 1024.0)
            : String(format: "%.0fM", proc.rssMB)

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 4) {
                        tinyTag(proc.category.rawValue, color: catColor)
                        Text(proc.friendlyName)
                            .font(.system(size: 10.5, weight: .semibold))
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    Text("\(proc.summary) · \(proc.elapsed)")
                        .font(.system(size: 8.5))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }

                Spacer(minLength: 4)

                Text(String(format: "%.1f%%", proc.cpuPercent))
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundColor(proc.cpuPercent > 50 ? .orange : .primary)
                    .frame(width: 44, alignment: .trailing)

                Text(ramText)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundColor(proc.rssMB > 1500 ? .orange : .secondary)
                    .frame(width: 40, alignment: .trailing)

                if proc.canTerminate {
                    smallActionBtn(
                        icon: "xmark",
                        color: .red,
                        help: proc.isChromeRenderer
                            ? "Kill renderer PID \(proc.pid) (frees RAM & shows 'Aw, Snap!' on that tab without losing URL)"
                            : "Quit \(proc.friendlyName) (PID \(proc.pid))"
                    ) {
                        system.terminateProcess(proc)
                    }
                } else {
                    Image(systemName: isExpanded ? "chevron.up" : "info.circle")
                        .font(.system(size: 10))
                        .foregroundColor(.secondary)
                        .frame(width: 24, height: 24)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture {
                withAnimation(.easeInOut(duration: 0.15)) {
                    expandedPID = isExpanded ? nil : proc.pid
                }
            }

            if isExpanded {
                VStack(alignment: .leading, spacing: 5) {
                    Divider().opacity(0.25)

                    Text(proc.detail)
                        .font(.system(size: 9.5))
                        .foregroundColor(.primary.opacity(0.88))
                        .fixedSize(horizontal: false, vertical: true)

                    HStack(spacing: 8) {
                        Text("Process: \(proc.name)")
                            .font(.system(size: 8.5, design: .monospaced))
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                        Spacer()
                        Text("PID \(proc.pid) · \(proc.isRootOrSystem ? "macOS/root" : "User")")
                            .font(.system(size: 8.5, design: .monospaced))
                            .foregroundColor(.secondary)
                    }

                    Text(proc.executablePath)
                        .font(.system(size: 8, design: .monospaced))
                        .foregroundColor(.secondary.opacity(0.85))
                        .lineLimit(2)
                        .truncationMode(.middle)

                    HStack(spacing: 6) {
                        Button(action: { system.revealInFinder(proc) }) {
                            Label("Reveal in Finder", systemImage: "folder")
                                .font(.system(size: 9, weight: .semibold))
                                .padding(.horizontal, 7)
                                .padding(.vertical, 4)
                                .background(Color.primary.opacity(0.10))
                                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                        }
                        .buttonStyle(TactileButtonStyle())

                        if proc.name == "bluetoothd" {
                            Button(action: {
                                system.restartBluetoothDaemon { _ in }
                            }) {
                                Label("Restart Bluetooth", systemImage: "arrow.clockwise")
                                    .font(.system(size: 9, weight: .semibold))
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 4)
                                    .background(Color.blue.opacity(0.22))
                                    .foregroundColor(.blue)
                                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                            }
                            .buttonStyle(TactileButtonStyle())
                        } else if proc.category == .docker && dockerActive {
                            Button(action: { selectedTab = .docker }) {
                                Label("Manage Docker", systemImage: "shippingbox.fill")
                                    .font(.system(size: 9, weight: .semibold))
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 4)
                                    .background(Color.cyan.opacity(0.22))
                                    .foregroundColor(.cyan)
                                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                            }
                            .buttonStyle(TactileButtonStyle())
                        } else if proc.canTerminate {
                            Button(action: { system.terminateProcess(proc) }) {
                                Label("Quit Process", systemImage: "xmark.circle")
                                    .font(.system(size: 9, weight: .semibold))
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 4)
                                    .background(Color.red.opacity(0.20))
                                    .foregroundColor(.red)
                                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                            }
                            .buttonStyle(TactileButtonStyle())
                        }
                        Spacer()
                    }
                }
                .padding(.top, 2)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(Color.primary.opacity(isExpanded ? 0.10 : 0.06))
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private func tinyTag(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.system(size: 7.5, weight: .bold))
            .padding(.horizontal, 4)
            .padding(.vertical, 1)
            .background(color.opacity(0.2))
            .foregroundColor(color)
            .clipShape(Capsule())
    }

    private func smallActionBtn(icon: String, color: Color, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 9.5, weight: .bold))
                .foregroundColor(color)
                .frame(width: 24, height: 24)
                .background(color.opacity(0.18))
                .clipShape(Circle())
                .contentShape(Circle())
        }
        .buttonStyle(TactileButtonStyle())
        .help(help)
    }
}

struct MetricPill: View {
    let label: String
    let value: String
    let color: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.system(size: 8, weight: .semibold))
                .foregroundColor(.secondary)
                .lineLimit(1)
            Text(value)
                .font(.system(size: 11.5, weight: .bold, design: .rounded))
                .foregroundColor(color)
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(Color.primary.opacity(0.07))
        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
    }
}
