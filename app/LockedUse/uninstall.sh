#!/usr/bin/env bash
# 卸载 Gemini Helper 锁屏自动解锁授权插件（需要管理员权限）
# 用法：sudo bash app/LockedUse/uninstall.sh
set -euo pipefail

if [[ "$(id -u)" -ne 0 ]]; then
  echo "请使用管理员权限运行：sudo bash $0" >&2
  exit 1
fi

PLUGIN_DST="/Library/Security/SecurityAgentPlugins/GeminiHelperAuthorizationPlugin.bundle"
RIGHT="com.geminihelper.lockeduse.AuthorizationPlugin.remote"

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

security authorizationdb read system.login.screensaver > "$TMP_DIR/screensaver.plist"
/usr/bin/python3 - "$TMP_DIR/screensaver.plist" "$RIGHT" "$TMP_DIR/screensaver-new.plist" <<'PY'
import plistlib
import sys

src, right, dst = sys.argv[1], sys.argv[2], sys.argv[3]
with open(src, "rb") as f:
    data = plistlib.load(f)
rule = data.get("rule")
if isinstance(rule, str):
    rule = [rule]
if isinstance(rule, list):
    rule = [item for item in rule if item != right]
data["rule"] = rule
with open(dst, "wb") as f:
    plistlib.dump(data, f)
PY
security authorizationdb write system.login.screensaver < "$TMP_DIR/screensaver-new.plist"
security authorizationdb remove "$RIGHT" 2>/dev/null || true
rm -rf "$PLUGIN_DST"

BACKUP_DIR="/Library/Application Support/GeminiHelper"
CERT_BACKUP="$BACKUP_DIR/signing-cert.pem"
if [[ -f "$CERT_BACKUP" ]]; then
  security remove-trusted-cert -d "$CERT_BACKUP" >/dev/null 2>&1 || true
  security delete-certificate -c "Gemini Helper Local Code Signing" /Library/Keychains/System.keychain >/dev/null 2>&1 || true
  /bin/rm -f "$CERT_BACKUP"
  echo "已移除 Gemini Helper 本地签名证书的系统信任。"
fi

echo "已卸载锁屏派活授权插件与规则。"
