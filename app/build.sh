#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
INSTALL="/Applications/Gemini Helper.app"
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
      mv "$INSTALL" "$WORK/failed-install.app"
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
xcrun swiftc -O -whole-module-optimization "$ROOT/main.swift" -o "$APP/Contents/MacOS/GeminiHelper"
strip -x "$APP/Contents/MacOS/GeminiHelper"
cat > "$APP/Contents/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>GeminiHelper</string>
  <key>CFBundleIdentifier</key><string>com.geminihelper.local</string>
  <key>CFBundleExecutable</key><string>GeminiHelper</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.1.0</string>
  <key>LSUIElement</key><true/>
  <key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
EOF

codesign --force --sign "$FINGERPRINT" --timestamp=none "$APP"
codesign --verify --deep --strict "$APP"

if pgrep -f '^/Applications/Gemini Helper.app/Contents/MacOS/GeminiHelper$' >/dev/null; then
  osascript -e 'tell application "GeminiHelper" to quit' >/dev/null
  RESTORE=true
  for _ in {1..50}; do
    pgrep -f '^/Applications/Gemini Helper.app/Contents/MacOS/GeminiHelper$' >/dev/null || break
    sleep 0.1
  done
  if pgrep -f '^/Applications/Gemini Helper.app/Contents/MacOS/GeminiHelper$' >/dev/null; then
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
printf '已安装：%s\n' "$INSTALL"
trap - EXIT
rm -rf "$WORK"
