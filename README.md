# Mac Perf Widget

A lightweight, native macOS desktop & menu bar performance monitor built in Swift/SwiftUI with zero external dependencies (~18 MB RAM, ~0–0.5% idle CPU).

## Features

- **Home (Overview):** Real-time negotiated USB-C charge wattage, voltage/amperage, net battery power (`+W` / `-W`), `CPU_Speed_Limit` thermal/power throttling indicator, CPU usage + sparkline, RAM (used / compressed / wired), Swap, Disk free space, live network throughput (`↓ / ↑ MB/s`), and quick Docker/Chrome status.
- **Fix (Advisor):** Continuously scans live metrics and surfaces prioritized, one-click actions for active bottlenecks (CPU throttling, underpowered USB-C cable/hub, runaway `bluetoothd`, heavy Chrome renderers, duplicate Chrome tabs, unhealthy Docker containers, high swap, long uptime / Amphetamine, and Docker build cache pruning).
- **Power:** Detailed IOKit power reader — negotiated charger wattage vs. rated brick capacity, net battery power sparkline, pack voltage/amperage, battery temperature, health `%` & `mAh`, cycle count, and `CPU_Speed_Limit`.
- **Docker:** Auto-discovers Docker Compose stacks and standalone containers with live status/health badges, CPU/RAM stats, and one-click Start / Stop / Restart per stack or container, Stop All, and Quit/Start Docker Desktop.
- **Chrome:**
  - **Processes view:** Exact live RAM, CPU %, age, and heaviness bar broken down by Chrome subtype (`TAB`, `EXT`, `GPU`, `NET`, `UTIL`, `MAIN`), with one-click renderer termination to reclaim RAM.
  - **Tabs view:** Searchable list of all open Chrome tabs with heaviness indicators, duplicate detection, **Jump to Tab**, **Close Tab**, **Close Duplicates**, and quick access to `chrome://discards`.
- **Procs:** Top CPU & RAM processes with plain-English descriptions, category badges (`SYS`, `DOCKER`, `TAB`, `EXT`, `APP`, `DEV`), expandable detail drawers, **Reveal in Finder**, and safe process controls.
- **Desktop & Menu Bar UX:** Frosted-glass vibrancy card with **Float / Desk** level toggle, **Compact / Expanded** mode, saved window position, single-click responsiveness (`acceptsFirstMouse`), off-main-thread sampling, and a compact live menu bar readout.

## Requirements

- macOS 14.0+ (Sonoma or newer)
- Xcode Command Line Tools (`swiftc`)
- Optional: Docker CLI (for the `Docker` tab) and Google Chrome Automation permission (requested on first use of the `Chrome` tab)

## Build & Run

```bash
./build.sh
open ChargeWattageWidget.app
```

To install permanently in `/Applications`:

```bash
cp -R ChargeWattageWidget.app /Applications/
```

## Architecture

- `PowerMonitor.swift` — Direct IOKit (`AppleSmartBattery`, `IOPSCopyPowerSourcesInfo`, `IOPMCopyCPUPowerStatus`) reader on a background queue
- `SystemMonitor.swift` — Mach/BSD CPU, load average, RAM, swap, cached disk, network (`getifaddrs`), and shared process/diagnostics scanner
- `DockerManager.swift` — Async Docker CLI integration for stack & container discovery, stats, and lifecycle actions
- `ChromeManager.swift` — AppleScript-powered Chrome tab controller + subtype process breakdown
- `AdvisorEngine.swift` — Real-time bottleneck detection rules & actionable recommendations
- `WidgetView.swift` — SwiftUI frosted-glass dashboard, compact mode, and tactile controls
- `main.swift` — Borderless `NSPanel`, `FirstMouseHostingView`, unified coalesced timer, sleep/wake handling, and menu bar status item
- `build.sh` — Compiles and ad-hoc signs `ChargeWattageWidget.app`
