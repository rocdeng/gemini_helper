# Release 安装与固定本地签名设计

## 构建和安装

- `bash app/build.sh` 始终以 Release 配置编译 Swift 源码，生成完整 App bundle。
- 在 `/Applications` 的可写临时目录构建；编译、签名和验证全部成功后，才安装为 `/Applications/Gemini Helper.app`。
- 安装不自动启动 App、不停止服务、不改变登录项或服务自动启动选项。
- 已有 App 在替换前移到临时备份；安装失败恢复旧版。源码目录的旧 bundle 保留。
- 脚本不删除用户数据；仅清理由自己创建的临时构建、备份和签名材料。

## 固定本地签名

- 使用登录钥匙串中的 `Gemini Helper Local Code Signing` 自签名 RSA 证书，十年有效期。
- 首次构建若身份不存在，自动创建证书和私钥并导入登录钥匙串；仅授予 `codesign`、`security` 使用。
- 构建通过证书 SHA-1 指纹选择身份（`codesign` 接受的身份格式），避免同名身份歧义；后续构建复用同一身份。
- 不导出或提交私钥，不使用 ad-hoc 签名，不宣称 Apple Developer 分发签名。
- 安装后执行 `codesign --verify --deep --strict` 验证。

## 验证

- 实际执行构建脚本并检查 `/Applications/Gemini Helper.app` 的签名、版本和 bundle 标识。
- 连续两次构建核对签名证书 SHA-256 指纹不变。
- 更新 README 和 HANDOFF 的构建、安装、固定签名与开发脚本路径限制。
