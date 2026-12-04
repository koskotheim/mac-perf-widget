#!/usr/bin/env bash
set -euo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"
APP="$DIR/ChargeWattageWidget.app"
BIN="$APP/Contents/MacOS/ChargeWattageWidget"

mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$DIR/Info.plist" "$APP/Contents/Info.plist"

swiftc -O \
  -framework AppKit \
  -framework SwiftUI \
  -framework Combine \
  -framework IOKit \
  "$DIR/WidgetConfig.swift" \
  "$DIR/PowerMonitor.swift" \
  "$DIR/SystemMonitor.swift" \
  "$DIR/DockerManager.swift" \
  "$DIR/ChromeManager.swift" \
  "$DIR/PluginManager.swift" \
  "$DIR/AdvisorEngine.swift" \
  "$DIR/WidgetView.swift" \
  "$DIR/main.swift" \
  -o "$BIN"

codesign --force --deep --sign - "$APP" 2>/dev/null || true
echo "Built: $APP"
