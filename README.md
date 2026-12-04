# Mac Perf Widget

A lightweight, modular, native macOS desktop & menu bar performance monitor built in Swift/SwiftUI with zero external dependencies (~18 MB RAM, ~0–0.5% idle CPU).

## Features

### Always-On Core
- **Home (Overview):** Real-time negotiated USB-C charge wattage, voltage/amperage, net battery power (`+W` / `-W`), `CPU_Speed_Limit` thermal/power throttling indicator, CPU usage + sparkline, RAM (used / compressed / wired), Swap, Disk free space, live network throughput (`↓ / ↑ MB/s`), and dynamic tiles for enabled modules & plugins.
- **Fix (Advisor):** Continuously scans live metrics across core telemetry, built-in modules, and external plugins — surfacing prioritized, one-click fixes (CPU throttling, underpowered USB-C cable/hub, runaway `bluetoothd`, any app blocking sleep via IOKit assertions, high swap, long uptime, etc.).
- **Power:** Detailed IOKit power reader — negotiated charger wattage vs. rated brick capacity, net battery power sparkline, pack voltage/amperage, battery temperature, health `%` & `mAh`, cycle count, and `CPU_Speed_Limit`.
- **Procs:** Top CPU & RAM processes with plain-English descriptions (extensible via `config.json`), category badges (`SYS`, `DOCKER`, `TAB`, `EXT`, `APP`, `DEV`), expandable detail drawers, **Reveal in Finder**, and safe process controls.

### Auto-Detected Built-In Optional Modules
Modules auto-hide if the tool isn't installed on your Mac (or can be forced `enabled` / `disabled` in `config.json`):
- **Docker:** Auto-discovers Docker Compose stacks & standalone containers with live status/health badges, CPU/RAM stats, one-click Start/Stop/Restart, Stop All, Quit/Start Docker Desktop, and cache pruning.
- **Chrome:**
  - **Processes view:** Exact live RAM, CPU %, age, and heaviness bar split by subtype (`TAB`, `EXT`, `GPU`, `NET`, `UTIL`, `MAIN`), with one-click renderer termination.
  - **Tabs view:** Searchable list of open Chrome tabs with heaviness indicators, duplicate detection, **Jump to Tab**, **Close Tab**, **Close Duplicates**, and quick access to `chrome://discards`.

### Extensible Config & Zero-Code Script Plugins
Customize thresholds or add entirely new tabs, Home summary tiles, and `Fix` recommendations without touching Swift or recompiling!

## Requirements

- macOS 14.0+ (Sonoma or newer)
- Xcode Command Line Tools (`swiftc`)

## Build & Run

```bash
./build.sh
open ChargeWattageWidget.app
```

To install in `/Applications`:

```bash
cp -R ChargeWattageWidget.app /Applications/
```

---

## Configuration (`~/.config/mac-perf-widget/config.json`)

Created automatically on first launch. Open it anytime from the menu bar (**Open Config & Plugins Folder…**) and apply changes live with **Reload Config & Plugins**.

```json
{
  "refreshIntervalSeconds": 2.5,
  "modules": {
    "docker": "auto",
    "chrome": "auto"
  },
  "thresholds": {
    "cpuThrottlePercent": 95,
    "swapWarningGB": 4.0,
    "swapCriticalGB": 10.0,
    "chromeRamWarningGB": 4.5,
    "chromeRendererWarningMB": 1000.0,
    "dockerContainerWarningCount": 8,
    "bluetoothdCpuPercent": 8.0,
    "uptimeWarningDays": 14,
    "sleepBlockerUptimeDays": 3,
    "diskWarningPercent": 85.0
  },
  "customProcessDescriptions": {
    "my-worker": {
      "friendlyName": "My Background Worker",
      "summary": "Local queue processor",
      "detail": "Processes background jobs for my app.",
      "category": "DEV"
    }
  },
  "extraHeavyChromeDomains": {
    "my-heavy-app.internal": "Internal App"
  }
}
```

Module toggle values: `"auto"` (default — shown only if installed), `"enabled"`, or `"disabled"`.

---

## Writing Script Plugins (`~/.config/mac-perf-widget/plugins/`)

Drop a `.json` manifest (plus any executable script in bash, Python, Node, Go, etc.) into `~/.config/mac-perf-widget/plugins/` (or a subdirectory inside it), then click **Reload Config & Plugins**.

### Try the Included Starter Plugins
Ready-to-use examples live in `examples/plugins/`:
- **`dev-ports`** — Lists listening local TCP dev servers (`lsof`) with one-click Stop (2-step confirm)
- **`brew-services`** — Monitors & controls `brew services` and flags errored services in `Fix`
- **`ollama`** — Shows loaded local Ollama models in RAM with one-click Unload

Install any starter plugin in one command:

```bash
cp -R examples/plugins/dev-ports ~/.config/mac-perf-widget/plugins/
```
*(Note: Intel Macs with Homebrew in `/usr/local/bin/brew` should update `detectPath` in `brew-services.json` if needed.)*

### Plugin Manifest Schema (`<name>.json`)
```json
{
  "id": "dev-ports",
  "title": "Ports",
  "icon": "network",
  "detectPath": "/usr/sbin/lsof",
  "command": ["python3", "./dev-ports.py"],
  "intervalSeconds": 15,
  "onlyWhenTabActive": false,
  "showSummaryCard": true,
  "enabled": true
}
```

### Plugin Output JSON Schema (stdout)
```json
{
  "badge": "3",
  "badgeColor": "cyan",
  "summary": "Ports: 3 open",
  "subtitle": "Listening local TCP servers",
  "items": [
    {
      "id": "1234-3000",
      "title": ":3000  node",
      "subtitle": "PID 1234 · *:3000",
      "detail": "Optional expanded detail text when clicked",
      "status": "ok",
      "tag": ":3000",
      "actions": [
        {
          "label": "Stop",
          "icon": "stop.fill",
          "tint": "red",
          "command": ["/bin/kill", "-TERM", "1234"],
          "confirm": true
        }
      ]
    }
  ],
  "recommendations": [
    {
      "severity": "warning",
      "icon": "network",
      "title": "Optional Fix-tab recommendation",
      "detail": "Shown automatically in the Fix tab.",
      "actions": [
        { "label": "Fix It", "icon": "wrench.fill", "tint": "orange", "command": ["./fix.sh"] }
      ]
    }
  ]
}
```

* `status`: `"ok"` | `"warn"` | `"error"` | `"idle"`
* `severity`: `"critical"` | `"warning"` | `"tip"`
* `tint` / `badgeColor`: `"red"`, `"orange"`, `"yellow"`, `"green"`, `"blue"`, `"cyan"`, `"purple"`, `"teal"`, `"gray"`
* `icon`: any macOS SF Symbol name
* Plugins automatically inherit sleep-pause, hidden-window throttling, and an 8s poll / 15s action timeout.

---

## Architecture

- `WidgetConfig.swift` — `~/.config/mac-perf-widget/config.json` persistence, thresholds, and module auto-detection
- `PluginManager.swift` — External script plugin discovery, timeout-guarded execution, and Fix recommendation adapter
- `PowerMonitor.swift` — Off-main-thread IOKit (`AppleSmartBattery`, `IOPSCopyPowerSourcesInfo`, `IOPMCopyCPUPowerStatus`) reader
- `SystemMonitor.swift` — Off-main-thread Mach/BSD telemetry, generic IOKit sleep-blocker detection (`IOPMCopyAssertionsByProcess`), and extensible process descriptions
- `DockerManager.swift` — Optional async Docker stack & container manager
- `ChromeManager.swift` — Optional AppleScript Chrome tab controller & process subtype breakdown
- `AdvisorEngine.swift` — Unified recommendation engine aggregating core checks, optional modules, and external plugins
- `WidgetView.swift` & `main.swift` — SwiftUI frosted-glass dashboard, dynamic tab bar, `FirstMouseHostingView`, coalesced scheduler, and menu bar controls
