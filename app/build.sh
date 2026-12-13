#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
APP="$ROOT/Gemini Helper.app"
mkdir -p "$APP/Contents/MacOS"
xcrun swiftc -O "$ROOT/main.swift" -o "$APP/Contents/MacOS/GeminiHelper"
cat > "$APP/Contents/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>GeminiHelper</string>
  <key>CFBundleIdentifier</key><string>com.geminihelper.local</string>
  <key>CFBundleExecutable</key><string>GeminiHelper</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.1.0</string>
  <key>LSUIElement</key><true/>
  <key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
EOF
printf '已构建 %s\n' "$APP"
