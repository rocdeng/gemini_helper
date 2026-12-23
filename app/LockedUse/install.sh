#!/usr/bin/env bash
# 安装 Gemini Helper 锁屏自动解锁授权插件（需要管理员权限）
# 用法：sudo bash app/LockedUse/install.sh
set -euo pipefail

if [[ "$(id -u)" -ne 0 ]]; then
  echo "请使用管理员权限运行：sudo bash $0" >&2
  exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PLUGIN_SRC="$SCRIPT_DIR/../GeminiHelperAuthorizationPlugin.bundle"
if [[ ! -d "$PLUGIN_SRC" ]]; then
  PLUGIN_SRC="/Applications/Gemini Helper.app/Contents/Resources/GeminiHelperAuthorizationPlugin.bundle"
fi
PLUGIN_DST="/Library/Security/SecurityAgentPlugins/GeminiHelperAuthorizationPlugin.bundle"
RIGHT="com.geminihelper.lockeduse.AuthorizationPlugin.remote"
BACKUP_DIR="/Library/Application Support/GeminiHelper"
BACKUP_RULE="$BACKUP_DIR/screensaver-rule.backup.plist"

if [[ ! -d "$PLUGIN_SRC" ]]; then
  echo "未找到插件：$PLUGIN_SRC" >&2
  echo "请先构建并安装 Gemini Helper：bash app/build.sh" >&2
  exit 1
fi

# 启用 sudo Touch ID（与 Codex Provider Switch 相同的 pam_tid 配置），
# 这样后续授权会优先弹出 Touch ID，失败时可继续用密码。
configure_touch_id() {
  local pam_file=/etc/pam.d/sudo
  if /usr/bin/grep -Eq '^[[:space:]]*auth[[:space:]]+include[[:space:]]+sudo_local([[:space:]]|$)' "$pam_file" 2>/dev/null; then
    pam_file=/etc/pam.d/sudo_local
  fi
  if [[ -L "$pam_file" ]] || { [[ -e "$pam_file" ]] && [[ ! -f "$pam_file" ]]; }; then
    echo 'PAM 配置不是普通文件，跳过启用 Touch ID。' >&2
    return 0
  fi
  if [[ -f "$pam_file" ]] && /usr/bin/grep -Eq '^[[:space:]]*auth[[:space:]]+sufficient[[:space:]]+pam_tid[.]so([[:space:]]|$)' "$pam_file"; then
    return 0
  fi
  local content=''
  if [[ -f "$pam_file" ]]; then
    local backup="$pam_file.gemini-helper-touchid-backup"
    if [[ -L "$backup" ]]; then
      echo 'PAM 备份路径是符号链接，跳过启用 Touch ID。' >&2
      return 0
    fi
    if [[ ! -e "$backup" ]]; then
      /bin/cp -p "$pam_file" "$backup"
    fi
    content="$(/bin/cat "$pam_file")"
  fi
  umask 077
  printf '%s\n%s\n' 'auth       sufficient     pam_tid.so' "$content" > "$pam_file"
  /usr/sbin/chown root:wheel "$pam_file"
  /bin/chmod 444 "$pam_file"
  echo '已启用 sudo Touch ID（pam_tid）。'
}
configure_touch_id

mkdir -p "$BACKUP_DIR"
if [[ ! -f "$BACKUP_RULE" ]]; then
  security authorizationdb read system.login.screensaver > "$BACKUP_RULE"
  echo "已备份原解锁规则到：$BACKUP_RULE"
fi

# 清理旧版本曾加入系统钥匙串的本地签名证书信任（v8 起改为插件内自行验证 CMS 签名，不再需要系统信任根）
CERT_BACKUP="$BACKUP_DIR/signing-cert.pem"
if [[ -f "$CERT_BACKUP" ]]; then
  security remove-trusted-cert -d "$CERT_BACKUP" >/dev/null 2>&1 || true
  security delete-certificate -c "Gemini Helper Local Code Signing" /Library/Keychains/System.keychain >/dev/null 2>&1 || true
  /bin/rm -f "$CERT_BACKUP"
  echo "已清理旧的本地签名证书系统信任。"
fi

rm -rf "$PLUGIN_DST"
ditto "$PLUGIN_SRC" "$PLUGIN_DST"
chown -R root:wheel "$PLUGIN_DST"
chmod -R go-w,a+rX "$PLUGIN_DST"
echo "已安装插件：$PLUGIN_DST"

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

cat > "$TMP_DIR/right.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>class</key>
	<string>evaluate-mechanisms</string>
	<key>comment</key>
	<string>Gemini Helper 锁屏派活解锁分支：仅当 Helper 正在等待一次短时解锁时允许。</string>
	<key>identifier</key>
	<string>com.apple.security</string>
	<key>mechanisms</key>
	<array>
		<string>GeminiHelperAuthorizationPlugin:allow</string>
	</array>
	<key>requirement</key>
	<string>identifier "com.apple.security" and anchor apple</string>
	<key>shared</key>
	<true/>
	<key>tries</key>
	<integer>1</integer>
	<key>version</key>
	<integer>1</integer>
</dict>
</plist>
PLIST

security authorizationdb write "$RIGHT" < "$TMP_DIR/right.plist"
echo "已写入授权分支：$RIGHT"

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
if not isinstance(rule, list):
    rule = []
if right not in rule:
    rule.insert(0, right)
data["rule"] = rule
data["k-of-n"] = 1
with open(dst, "wb") as f:
    plistlib.dump(data, f)
PY
security authorizationdb write system.login.screensaver < "$TMP_DIR/screensaver-new.plist"
echo "已更新 system.login.screensaver 规则"

echo
echo "安装完成。"
echo "1. 在 Gemini Helper 菜单栏右键菜单勾选「锁屏时自动解锁派活」"
echo "2. 未启用该功能时，锁屏解锁仍走正常密码/触控 ID"
echo "卸载：sudo bash app/LockedUse/uninstall.sh"
