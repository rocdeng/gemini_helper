# Gemini Helper

Gemini 的本机命令协助工具。

**你直接和 Gemini 对话，Gemini 自己负责分析、编码、画图和任务决策；只有沙箱能力不够时，Gemini 通过本地 MCP 请求 Gemini Helper 执行本机命令。**

这里没有 Claude、Codex、外部 Agent 或模型 API，也没有任务规划器。文件读写由 Gemini 自身能力处理，不经过 Helper。

## 已验证的真实闭环

1. 在 Gemini App 的「本地 MCP」中配置桥接命令。
2. Gemini 根据自然语言任务自主发起 `run_command` 调用。
3. 本机服务执行 `/bin/pwd`，将真实 stdout 返回 Gemini。
4. Gemini 未显式被要求使用 MCP 时，也能根据“检查项目并运行测试”的任务自主调用工具。

## 当前工具

| 工具 | 说明 |
| :--- | :--- |
| `run_command` | 在授权范围内执行命令，返回退出码、stdout、stderr；不使用 shell；支持超时和输出截断 |

所有本机命令默认需要人工审批。审核窗口自动弹出，展示完整命令及实际执行目录，提供：

- **允许一次**：只执行当前命令。
- **始终允许**：允许该实际目录下同一绝对路径的可执行程序，包括 `git`、`gh` 等；换目录、换程序或换同名程序的路径需要重新审批。
- **拒绝**：不启动命令，结果返回 Gemini 并写入日志。

`rm`、`rmdir`、`shred`、`sudo`、`su`、`dd`、`diskutil`、`mkfs`、`shutdown`、`reboot` 始终只能逐次批准。永久授权是便利措施，不是完整沙箱；获准的程序仍可写文件、联网和启动子进程。路径绑定也不是文件内容身份验证：获准的项目内脚本之后被修改，仍会沿用该路径授权。

多个待审批命令串行处理，避免审批结果串单。可在一条调用记录的详情中撤销该目录下对应程序的永久授权。旧的 `gh workflow` 专用授权不会自动放行整个 `gh` 程序。

## 目录模型

启动服务时指定一个或多个允许访问的根目录。Gemini 每次调用传入实际 `cwd`，不需要因换项目而重启服务：

```bash
python3 tools/local_command_mcp.py \
  --root "$HOME/Projects" \
  --root "$HOME/Documents/Coding" \
  --http 18766
```

每次实际路径仍会检查是否位于这些根目录内。“始终允许”按实际 `cwd` 与解析后的可执行文件绝对路径保存，不能跨目录或同名程序复用。

## Gemini 本地 MCP 配置

在 Gemini App 打开：

```text
自定义 → 关联应用（连接器）→ 自定义 → 本地 MCP
```

| 字段 | 值 |
| :--- | :--- |
| 名称 | `gemini-helper` |
| 命令 | `/usr/bin/python3 /Users/dengpeng/Documents/Coding/gemini_helper/tools/local_command_bridge.py` |

首次连接后，可以直接对 Gemini 说：

```text
请检查当前项目的测试是否通过，并告诉我实际执行的命令和结果。
```

不需要显式叫它“使用 MCP”。修改工具名称或参数 schema 后，应删除并重新注册连接器，避免旧缓存。本次移除了文件工具并修改了 `run_command` 的说明，需重新注册连接器并重启服务。

## 菜单栏 App

```bash
bash app/build.sh
open '/Applications/Gemini Helper.app'
```

构建脚本以 Release 配置编译，在临时目录完成固定本机自签名和验证后，自动安装到 `/Applications/Gemini Helper.app`。首次构建会在登录钥匙串创建 `Gemini Helper Local Code Signing`，后续复用同一身份；私钥不进入仓库，不使用 ad-hoc。安装不自动启动 App、不中断服务。若已安装版本正在运行，脚本会请求其退出；失败后重新打开旧版。

仅保留：

- 服务状态及启动、停止、重启。
- 命令调用摘要。
- 选中记录的完整参数、目录、审批、退出码、耗时、stdout、stderr 和错误。
- 自动弹出的命令审核窗口，以及从记录详情撤销对应永久授权。
- 右键菜单中的“登录时自动启动”和“自动启动服务”两个独立选项，均默认关闭。登录启动只打开菜单栏 App，不自动弹主窗口；服务自动启动可在手动或登录启动 App 时生效。登录项使用 macOS 13+ 的 `SMAppService`。

App 不提供手动执行命令、目录编辑、独立权限管理或原始日志页面。启动时沿用已保存的授权目录；重启运行中的服务时沿用其完整根目录列表。

**当前使用固定本机自签名证书，不是 Apple Developer 分发签名。App 内的服务脚本路径仍指向开发目录，尚未脱离源码目录运行。登录项与服务自动启动选项已提供；使用 `/Applications` 中的固定路径注册登录项。**

## 状态与日志

```text
~/.local/share/gemini-helper/
```

包含服务配置、待审批请求、权限规则和 `request-log.jsonl`。服务使用本机回环地址和随机 Bearer Key。日志含实际命令、目录和输出，可能包含敏感内容。

## 测试

```bash
python3 -m unittest tools/test_local_command_mcp.py
/usr/bin/python3 -m unittest tools/test_local_command_mcp.py
xcrun swiftc -typecheck app/main.swift
bash app/build.sh
```

详见 `HANDOFF.md`。
