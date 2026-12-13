# Release 安装与固定本地签名实施计划

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** `bash app/build.sh` 自动 Release 构建、固定本机自签名、验证并安装到 `/Applications/Gemini Helper.app`。

**Architecture:** 独立 `setup_local_signing.sh` 复用登录钥匙串身份；`build.sh` 在临时位置生成 bundle，以证书 SHA-256 指纹签名，验证后原子替换安装。失败恢复旧版，不自动启动。

**Tech Stack:** Bash、swiftc、OpenSSL、macOS security / codesign / ditto。

## Global Constraints

- 不使用 ad-hoc 签名，不导出或提交私钥。
- 身份固定为 `Gemini Helper Local Code Signing`。
- 不删除用户数据，仅清理脚本自己创建的临时材料和备份。
- 不改变服务运行状态或自启动选项。

### Task 1: 固定签名身份

**Files:**
- Create: `app/setup_local_signing.sh`

**Interfaces:**
- 输出：identity 存在时打印 `固定签名身份：NAME`；不存在时创建并验证后输出同一行。

- [ ] **Step 1: 实现证书复用与首次创建**

使用 `security find-identity -v -p codesigning "$HOME/Library/Keychains/login.keychain-db"` 精确检查名称。临时目录由 `mktemp -d` 创建，trap 清理。OpenSSL 创建 RSA 2048、十年自签名证书，`extendedKeyUsage=codeSigning`、仅数字签名、`CA:false`，导出临时随机密码的 PKCS#12 后导入登录钥匙串。设置代码签名信任，并确认有效身份存在。

- [ ] **Step 2: 实际执行并验证**

Run: `bash app/setup_local_signing.sh && bash app/setup_local_signing.sh`
Expected: 首次创建，第二次复用；`security find-identity` 包含该名称。

### Task 2: Release 构建、签名与安装

**Files:**
- Modify: `app/build.sh`
- Modify: `README.md`
- Modify: `HANDOFF.md`

**Interfaces:**
- 输入：`bash app/build.sh`，无参数。
- 输出：`已安装：/Applications/Gemini Helper.app`。

- [ ] **Step 1: 临时 bundle 与 Release 编译**

创建 `/Applications/.gemini-helper-build.XXXXXX`，编译到 `$work/build/Gemini Helper.app`，使用 `xcrun swiftc -O -whole-module-optimization`，再 `strip -x`。写入既有 bundle ID、版本和 LSUIElement 配置，不扩大 Info.plist。

- [ ] **Step 2: 固定身份签名**

从证书 PEM 计算 `openssl x509 -fingerprint -sha1` 指纹；`codesign --force --sign "$fingerprint" --timestamp=none "$APP"`，再 `codesign --verify --deep --strict "$APP"`。失败不安装。

- [ ] **Step 3: 替换与恢复**

如果已安装 App 正在运行，先请求退出并等待。旧 App 移到 `$work/previous/Gemini Helper.app`，用 `ditto` 安装临时 bundle，验证失败时移除失败 bundle 并恢复旧版。成功后清理临时备份。只报告安装路径，不启动。

- [ ] **Step 4: 验证和文档**

Run: `bash app/build.sh && bash app/build.sh`
Expected: 两次均成功；两次 `codesign -dvvv` 的证书 SHA-256 相同且非 ad-hoc。更新 README 和 HANDOFF：构建自动安装到 /Applications、固定本地签名、脚本仍依赖源码路径、没有 Apple Developer 分发签名。
