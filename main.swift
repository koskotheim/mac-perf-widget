import AppKit
import SwiftUI
import Combine

final class WidgetPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

final class FirstMouseHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private let configStore = ConfigStore()
    private let powerMonitor = PowerMonitor()
    private let systemMonitor = SystemMonitor()
    private let dockerManager = DockerManager()
    private let chromeManager = ChromeManager()
    private let pluginManager = PluginManager()
    private let uiState: WidgetUIState

    private let dockerInstalled: Bool
    private let chromeInstalled: Bool

    private var panel: WidgetPanel!
    private var statusItem: NSStatusItem!
    private var cancellables = Set<AnyCancellable>()

    private var mainTimer: Timer?
    private var tickCount: Int = 0
    private var activeTab: TabDestination = .overview
    private var isScreenAsleep: Bool = false
    private var lastStatusTitle: String = ""

    private let posXKey = "widgetPosX"
    private let posYKey = "widgetPosY"
    private let floatKey = "widgetFloatOnTop"
    private let compactKey = "widgetIsCompact"

    private let widgetWidth: CGFloat = 384
    private let compactHeight: CGFloat = 154
    private let expandedHeight: CGFloat = 478

    private var dockerActive: Bool {
        configStore.isModuleActive(configStore.config.modules.docker, autoDetected: dockerInstalled)
    }

    override init() {
        let savedFloat = UserDefaults.standard.object(forKey: "widgetFloatOnTop") != nil
            ? UserDefaults.standard.bool(forKey: "widgetFloatOnTop")
            : true
        let savedCompact = UserDefaults.standard.object(forKey: "widgetIsCompact") != nil
            ? UserDefaults.standard.bool(forKey: "widgetIsCompact")
            : false
        self.uiState = WidgetUIState(floatOnTop: savedFloat, isCompact: savedCompact)
        self.dockerInstalled = ConfigStore.isDockerInstalled()
        self.chromeInstalled = ConfigStore.isChromeInstalled()
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)

        applyConfigToMonitors()

        systemMonitor.onChromeProcessesSampled = { [weak self] procs in
            self?.chromeManager.updateProcesses(procs)
        }
        chromeManager.onRequestProcessRefresh = { [weak self] in
            self?.systemMonitor.refreshProcesses()
        }
        powerMonitor.onIntervalChanged = { [weak self] _ in
            self?.restartScheduler()
        }

        setupWidgetPanel()
        setupStatusBarItem()
        observeReadings()
        observeSleepWake()
        restartScheduler()
    }

    deinit {
        mainTimer?.invalidate()
    }

    private func applyConfigToMonitors() {
        let cfg = configStore.config
        powerMonitor.refreshInterval = max(1.0, cfg.refreshIntervalSeconds)
        systemMonitor.customProcessDescriptions = cfg.customProcessDescriptions
        chromeManager.extraHeavyDomains = cfg.extraHeavyChromeDomains
    }

    private func reloadConfigAndPlugins() {
        configStore.reload()
        applyConfigToMonitors()
        pluginManager.reloadPlugins()
        systemMonitor.refreshProcesses()
        if dockerActive {
            dockerManager.refresh(includeStats: false)
        }
        restartScheduler()
        uiState.showToast("Reloaded config & \(pluginManager.plugins.count) plugin(s)")
    }

    private func setFloatOnTop(_ newValue: Bool, showToast: Bool = true) {
        guard uiState.floatOnTop != newValue else { return }
        uiState.floatOnTop = newValue
        if showToast {
            uiState.showToast(newValue ? "Floating above windows" : "Pinned to Desktop level")
        }
        UserDefaults.standard.set(newValue, forKey: floatKey)
        applyWindowLevel()
        rebuildStatusMenu()
    }

    private func setCompact(_ newValue: Bool) {
        guard uiState.isCompact != newValue else { return }
        uiState.isCompact = newValue
        UserDefaults.standard.set(newValue, forKey: compactKey)
        resizePanelPreservingTop()
        rebuildStatusMenu()
    }

    private func restartScheduler() {
        mainTimer?.invalidate()
        guard !isScreenAsleep else { return }

        let visible = panel?.isVisible ?? true
        let baseInterval = max(1.0, powerMonitor.refreshInterval)
        let interval = visible ? baseInterval : max(5.0, baseInterval * 2.0)

        let t = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            self?.onScheduledTick()
        }
        t.tolerance = min(0.5, interval * 0.25)
        RunLoop.main.add(t, forMode: .common)
        mainTimer = t
    }

    private func onScheduledTick() {
        tickCount &+= 1
        let visible = panel?.isVisible ?? true

        powerMonitor.refresh()
        systemMonitor.refreshMetrics()

        guard visible else { return }

        let needsFastProcs = !uiState.isCompact && (activeTab == .procs || activeTab == .chrome || activeTab == .advisor)
        let procEveryTicks = needsFastProcs ? 3 : (uiState.isCompact ? 12 : 8)
        if tickCount % procEveryTicks == 0 {
            systemMonitor.refreshProcesses()
        }

        if dockerActive {
            let onDockerTab = !uiState.isCompact && activeTab == .docker
            let dockerEveryTicks = onDockerTab ? 6 : 16
            if tickCount % dockerEveryTicks == 0 {
                dockerManager.refresh(includeStats: false)
            }
        }

        // Poll due external script plugins
        if !uiState.isCompact {
            let activePluginID: String?
            if case .plugin(let id) = activeTab {
                activePluginID = id
            } else {
                activePluginID = nil
            }
            pluginManager.pollDuePlugins(activePluginID: activePluginID)
        }
    }

    private func observeSleepWake() {
        let nc = NSWorkspace.shared.notificationCenter
        nc.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { [weak self] _ in
            self?.isScreenAsleep = true
            self?.mainTimer?.invalidate()
        }
        nc.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.isScreenAsleep = false
            self?.powerMonitor.refresh()
            self?.systemMonitor.refreshMetrics()
            self?.restartScheduler()
        }
    }

    private func setupWidgetPanel() {
        let size = NSSize(width: widgetWidth, height: uiState.isCompact ? compactHeight : expandedHeight)
        let origin = initialOrigin(for: size)

        let p = WidgetPanel(
            contentRect: NSRect(origin: origin, size: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.isMovableByWindowBackground = true
        p.becomesKeyOnlyIfNeeded = true
        p.hidesOnDeactivate = false
        p.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        p.delegate = self

        let rootView = WidgetView(
            power: powerMonitor,
            system: systemMonitor,
            docker: dockerManager,
            chrome: chromeManager,
            configStore: configStore,
            pluginManager: pluginManager,
            uiState: uiState,
            dockerInstalled: dockerInstalled,
            chromeInstalled: chromeInstalled,
            onToggleFloat: { [weak self] in
                guard let self else { return }
                self.setFloatOnTop(!self.uiState.floatOnTop)
            },
            onToggleCompact: { [weak self] in
                guard let self else { return }
                self.setCompact(!self.uiState.isCompact)
            },
            onReloadConfig: { [weak self] in
                self?.reloadConfigAndPlugins()
            },
            onActiveTabChanged: { [weak self] tab, compact in
                self?.activeTab = tab
                if !compact && (tab == .procs || tab == .chrome || tab == .advisor) {
                    self?.systemMonitor.refreshProcesses()
                }
            },
            onQuit: { NSApp.terminate(nil) }
        )
        let hosting = FirstMouseHostingView(rootView: rootView)
        hosting.frame = NSRect(origin: .zero, size: size)
        hosting.autoresizingMask = [.width, .height]
        p.contentView = hosting

        self.panel = p
        applyWindowLevel()
        p.orderFrontRegardless()
    }

    private func resizePanelPreservingTop() {
        guard let panel else { return }
        let newHeight = uiState.isCompact ? compactHeight : expandedHeight
        var frame = panel.frame
        let topY = frame.maxY
        frame.size = NSSize(width: widgetWidth, height: newHeight)
        frame.origin.y = topY - newHeight
        panel.setFrame(frame, display: true, animate: false)
    }

    private func initialOrigin(for size: NSSize) -> NSPoint {
        let defaults = UserDefaults.standard
        if defaults.object(forKey: posXKey) != nil,
           defaults.object(forKey: posYKey) != nil {
            var x = defaults.double(forKey: posXKey)
            var y = defaults.double(forKey: posYKey)
            if let screen = NSScreen.main?.visibleFrame {
                x = min(max(x, screen.minX), screen.maxX - size.width)
                y = min(max(y, screen.minY), screen.maxY - size.height)
            }
            return NSPoint(x: x, y: y)
        }
        if let screen = NSScreen.main?.visibleFrame {
            return NSPoint(
                x: screen.maxX - size.width - 24,
                y: screen.maxY - size.height - 24
            )
        }
        return NSPoint(x: 100, y: 100)
    }

    private func applyWindowLevel() {
        guard let panel else { return }
        if uiState.floatOnTop {
            panel.level = .floating
            panel.orderFrontRegardless()
        } else {
            let desktopWidgetLevel = Int(CGWindowLevelForKey(.desktopIconWindow)) + 1
            panel.level = NSWindow.Level(rawValue: desktopWidgetLevel)
            panel.orderBack(nil)
        }
    }

    func windowDidMove(_ notification: Notification) {
        guard let origin = panel?.frame.origin else { return }
        UserDefaults.standard.set(origin.x, forKey: posXKey)
        UserDefaults.standard.set(origin.y, forKey: posYKey)
    }

    private func setupStatusBarItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        rebuildStatusMenu()
    }

    private func observeReadings() {
        Publishers.CombineLatest(powerMonitor.$reading, systemMonitor.$metrics)
            .receive(on: RunLoop.main)
            .sink { [weak self] power, sys in
                self?.updateStatusTitle(power: power, sys: sys)
            }
            .store(in: &cancellables)
    }

    private func updateStatusTitle(power r: PowerReading, sys m: SystemMetrics) {
        let cpuPart = String(format: "%.0f%%", m.cpuTotalPercent)
        let warn = r.cpuSpeedLimit < configStore.config.thresholds.cpuThrottlePercent ? " ⚠️\(r.cpuSpeedLimit)%" : ""
        let nextTitle = r.externalConnected
            ? "⚡\(r.negotiatedWatts)W · \(cpuPart)\(warn)"
            : "🔋\(r.batteryPercent)% · \(cpuPart)\(warn)"
        if nextTitle != lastStatusTitle {
            lastStatusTitle = nextTitle
            statusItem.button?.title = nextTitle
        }
    }

    private func rebuildStatusMenu() {
        guard let statusItem else { return }
        let menu = NSMenu()

        let toggleVis = NSMenuItem(
            title: (panel?.isVisible ?? true) ? "Hide Desktop Widget" : "Show Desktop Widget",
            action: #selector(toggleWidgetVisibility),
            keyEquivalent: ""
        )
        toggleVis.target = self
        menu.addItem(toggleVis)

        let toggleCompact = NSMenuItem(
            title: uiState.isCompact ? "Expand Full Dashboard" : "Compact Mode",
            action: #selector(toggleCompactMode),
            keyEquivalent: ""
        )
        toggleCompact.target = self
        menu.addItem(toggleCompact)

        let toggleFloat = NSMenuItem(
            title: uiState.floatOnTop ? "Pin to Desktop Level" : "Float Above Windows",
            action: #selector(toggleFloatOnTop),
            keyEquivalent: ""
        )
        toggleFloat.target = self
        menu.addItem(toggleFloat)

        let resetPos = NSMenuItem(
            title: "Reset Position (Top-Right)",
            action: #selector(resetPosition),
            keyEquivalent: ""
        )
        resetPos.target = self
        menu.addItem(resetPos)

        menu.addItem(.separator())

        let openConfig = NSMenuItem(
            title: "Open Config & Plugins Folder…",
            action: #selector(openConfigFolder),
            keyEquivalent: ","
        )
        openConfig.target = self
        menu.addItem(openConfig)

        let reloadCfg = NSMenuItem(
            title: "Reload Config & Plugins",
            action: #selector(handleReloadConfig),
            keyEquivalent: "r"
        )
        reloadCfg.target = self
        menu.addItem(reloadCfg)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(
            title: "Quit System & Power Monitor",
            action: #selector(quitApp),
            keyEquivalent: "q"
        )
        quitItem.target = self
        menu.addItem(quitItem)

        statusItem.menu = menu
    }

    @objc private func toggleWidgetVisibility() {
        if panel.isVisible {
            panel.orderOut(nil)
        } else {
            panel.orderFrontRegardless()
            powerMonitor.refresh()
            systemMonitor.refreshMetrics()
        }
        restartScheduler()
        rebuildStatusMenu()
    }

    @objc private func toggleCompactMode() {
        setCompact(!uiState.isCompact)
    }

    @objc private func toggleFloatOnTop() {
        setFloatOnTop(!uiState.floatOnTop)
    }

    @objc private func openConfigFolder() {
        configStore.openConfigFolder()
    }

    @objc private func handleReloadConfig() {
        reloadConfigAndPlugins()
    }

    @objc private func resetPosition() {
        UserDefaults.standard.removeObject(forKey: posXKey)
        UserDefaults.standard.removeObject(forKey: posYKey)
        if let screen = NSScreen.main?.visibleFrame {
            let size = panel.frame.size
            panel.setFrameOrigin(NSPoint(
                x: screen.maxX - size.width - 24,
                y: screen.maxY - size.height - 24
            ))
        }
        panel.orderFrontRegardless()
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
