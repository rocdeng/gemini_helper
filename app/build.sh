#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
INSTALL="/Applications/Gemini Helper.app"
APP_VERSION="0.4.0"
MIN_MACOS="26.0"
TARGET_ARCH="$(uname -m)"
BUILD_NUMBER_FILE="$ROOT/build_number"
CURRENT_BUILD=0
if [[ -f "$BUILD_NUMBER_FILE" ]]; then
  RAW_BUILD="$(tr -d '[:space:]' < "$BUILD_NUMBER_FILE")"
  if [[ "$RAW_BUILD" =~ ^[0-9]+$ ]]; then
    CURRENT_BUILD="$RAW_BUILD"
  fi
fi
BUILD_NUMBER=$((CURRENT_BUILD + 1))
IDENTITY="Gemini Helper Local Code Signing"
KEYCHAIN="$HOME/Library/Keychains/login.keychain-db"
WORK="$(mktemp -d /Applications/.gemini-helper-build.XXXXXX)"
APP="$WORK/build/Gemini Helper.app"
BACKUP="$WORK/previous/Gemini Helper.app"
RESTORE=false

cleanup() {
  status=$?
  if [[ "$status" -ne 0 && -e "$BACKUP" ]]; then
    if [[ -e "$INSTALL" ]]; then
      mkdir -p "$WORK/failed"
      mv "$INSTALL" "$WORK/failed/Gemini Helper.app"
    fi
    mv "$BACKUP" "$INSTALL"
    printf '安装失败，已恢复原有 App。\n' >&2
  fi
  if [[ "$status" -ne 0 && "$RESTORE" == true ]]; then
    open "$INSTALL" >/dev/null 2>&1 || true
  fi
  rm -rf "$WORK"
  exit "$status"
}
trap cleanup EXIT

bash "$ROOT/setup_local_signing.sh"
CERT="$WORK/identity.crt"
security find-certificate -c "$IDENTITY" -p "$KEYCHAIN" > "$CERT"
FINGERPRINT="$(openssl x509 -in "$CERT" -noout -fingerprint -sha1 | cut -d= -f2 | tr -d ':')"

mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
if [[ ! -f "$ROOT/Resources/AppIcon.icns" ]]; then
  xcrun swift "$ROOT/generate_icon.swift" "$ROOT/Resources"
fi
cp "$ROOT/Resources/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
mkdir -p "$APP/Contents/Resources/skills/gemini-app"
cp "$ROOT/Resources/skills/gemini-app/SKILL.md" "$APP/Contents/Resources/skills/gemini-app/SKILL.md"
mkdir -p "$APP/Contents/Resources/LockedUse"
cp "$ROOT/LockedUse/install.sh" "$APP/Contents/Resources/LockedUse/install.sh"
cp "$ROOT/LockedUse/uninstall.sh" "$APP/Contents/Resources/LockedUse/uninstall.sh"
chmod 755 "$APP/Contents/Resources/LockedUse/install.sh" "$APP/Contents/Resources/LockedUse/uninstall.sh"

# 1. Compile pure-Swift unified main app (zero Python runtime dependency)
APP_SOURCES=(
  "$ROOT/main.swift"
  "$ROOT/Shared/PrivateStorage.swift"
  "$ROOT/Server/LocalHTTPServer.swift"
  "$ROOT/Command/CommandRunner.swift"
  "$ROOT/Command/FileCommandChannel.swift"
  "$ROOT/Command/FileChannelView.swift"
  "$ROOT/Dock/GeminiAXDriver.swift"
  "$ROOT/Dock/DockOrchestrator.swift"
  "$ROOT/Dock/DockMCPService.swift"
  "$ROOT/Dock/AgentIntegration.swift"
  "$ROOT/Dock/DockView.swift"
  "$ROOT/LockedUse/LockedUseManager.swift"
  "$ROOT/LockedUse/LockScreenUnlockTrigger.swift"
)

xcrun swiftc -O -whole-module-optimization \
  -target "${TARGET_ARCH}-apple-macos${MIN_MACOS}" \
  -framework ApplicationServices \
  -framework Cocoa \
  -framework SwiftUI \
  -framework ServiceManagement \
  -framework Security \
  -framework IOKit \
  -framework LocalAuthentication \
  "${APP_SOURCES[@]}" \
  -o "$APP/Contents/MacOS/GeminiHelper"
strip -x "$APP/Contents/MacOS/GeminiHelper"

# 2. Compile pure-Swift native stdio-to-HTTP bridge binary
xcrun swiftc -O -whole-module-optimization \
  -target "${TARGET_ARCH}-apple-macos${MIN_MACOS}" \
  -framework Foundation \
  "$ROOT/Bridge/main.swift" \
  -o "$APP/Contents/MacOS/GeminiHelperBridge"
strip -x "$APP/Contents/MacOS/GeminiHelperBridge"

# 2b. Compile authorization plugin bundle for locked-use auto unlock
PLUGIN_BUNDLE="$APP/Contents/Resources/GeminiHelperAuthorizationPlugin.bundle"
mkdir -p "$PLUGIN_BUNDLE/Contents/MacOS"
cp "$ROOT/LockedUse/PluginInfo.plist" "$PLUGIN_BUNDLE/Contents/Info.plist"
FINGERPRINT_LC="$(printf '%s' "$FINGERPRINT" | tr 'A-F' 'a-f')"
REQ_HEADER="$WORK/plugin_requirement.h"
printf '#define HELPER_REQUIREMENT "identifier \\"com.geminihelper.local\\" and certificate root = H\\"%s\\""\n#define HELPER_ROOT_SHA1 "%s"\n' "$FINGERPRINT_LC" "$FINGERPRINT_LC" > "$REQ_HEADER"
xcrun clang -bundle -fPIC -O2 -target "${TARGET_ARCH}-apple-macos${MIN_MACOS}" -include "$REQ_HEADER" \
  -framework Security -framework CoreFoundation \
  "$ROOT/LockedUse/GeminiHelperAuthorizationPlugin.c" \
  -o "$PLUGIN_BUNDLE/Contents/MacOS/GeminiHelperAuthorizationPlugin"

cat > "$APP/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>GeminiHelper</string>
  <key>CFBundleIdentifier</key><string>com.geminihelper.local</string>
  <key>CFBundleExecutable</key><string>GeminiHelper</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>${APP_VERSION}</string>
  <key>CFBundleVersion</key><string>${BUILD_NUMBER}</string>
  <key>LSUIElement</key><true/>
  <key>LSMinimumSystemVersion</key><string>${MIN_MACOS}</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSAccessibilityUsageDescription</key><string>Gemini Helper 需要辅助功能权限来操作 Gemini.app 与锁屏界面，以完成后台派活、自动确认和锁屏自动解锁。</string>
  <key>NSScreenCaptureUsageDescription</key><string>Gemini Helper 需要屏幕录制权限来在锁屏时读取界面状态并完成自动解锁派活。</string>
</dict>
</plist>
EOF

# Sign nested executable/bundles first, then the outer .app bundle
codesign --force --sign "$FINGERPRINT" --timestamp=none "$PLUGIN_BUNDLE"
codesign --force --sign "$FINGERPRINT" --timestamp=none "$APP/Contents/MacOS/GeminiHelperBridge"
codesign --force --sign "$FINGERPRINT" --timestamp=none "$APP"
codesign --verify --deep --strict "$APP"

running_app_pids() {
  ps -axo pid=,command= | awk -v target="$INSTALL/Contents/MacOS/GeminiHelper" '
    {
      pid = $1
      $1 = ""
      sub(/^[[:space:]]+/, "")
      if ($0 == target) print pid
    }
  '
}

PIDS="$(running_app_pids)"
if [[ -n "$PIDS" ]]; then
  osascript -e 'tell application "Gemini Helper" to quit' >/dev/null 2>&1 || true
  osascript -e 'tell application "GeminiHelper" to quit' >/dev/null 2>&1 || true
  RESTORE=true
  for _ in {1..30}; do
    [[ -z "$(running_app_pids)" ]] && break
    sleep 0.1
  done
  PIDS="$(running_app_pids)"
  if [[ -n "$PIDS" ]]; then
    kill -TERM $PIDS 2>/dev/null || true
    for _ in {1..30}; do
      [[ -z "$(running_app_pids)" ]] && break
      sleep 0.1
    done
  fi
  if [[ -n "$(running_app_pids)" ]]; then
    printf '请先退出 /Applications 中的 Gemini Helper，再重新构建。\n' >&2
    exit 1
  fi
fi

if [[ -e "$INSTALL" ]]; then
  mkdir -p "$WORK/previous"
  mv "$INSTALL" "$BACKUP"
fi
ditto "$APP" "$INSTALL"
codesign --verify --deep --strict "$INSTALL"

# Gemini 本地 MCP 使用固定包装脚本作为命令，重装 App 后路径不变
WRAPPER_DIR="$HOME/.local/share/gemini-helper"
WRAPPER="$WRAPPER_DIR/gemini-helper-bridge"
mkdir -p "$WRAPPER_DIR"
TMP_WRAPPER="$WRAPPER.tmp.$$"
cat > "$TMP_WRAPPER" <<'WRAPPER_EOF'
#!/bin/sh
exec "/Applications/Gemini Helper.app/Contents/MacOS/GeminiHelperBridge" "$@"
WRAPPER_EOF
chmod 755 "$TMP_WRAPPER"
if ! cmp -s "$TMP_WRAPPER" "$WRAPPER"; then
  mv "$TMP_WRAPPER" "$WRAPPER"
else
  rm -f "$TMP_WRAPPER"
fi
chmod 755 "$WRAPPER"

printf '%s\n' "$BUILD_NUMBER" > "$BUILD_NUMBER_FILE"
printf '已安装：%s (v%s (%s))\n' "$INSTALL" "$APP_VERSION" "$BUILD_NUMBER"
printf 'Gemini 本地 MCP 命令：%s\n' "$WRAPPER"
trap - EXIT
rm -rf "$WORK"
