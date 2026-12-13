# Gemini Helper 交接文档

## 1. 产品目标

用户直接和 Gemini App 对话，由 Gemini 自己完成分析、编码、画图和任务决策。

Gemini 在沙箱内无法完成本机终端操作时，通过本地 MCP 请求 Gemini Helper 执行；执行结果回到同一个 Gemini 对话。文件读写由 Gemini 自身能力处理，不属于 Helper。

**不是外部 Agent 指挥 Gemini，不是把 Gemini 反代给其他 Agent，也不是让 Claude/Codex 接管任务。**

菜单栏 App 只负责服务管理、命令审批和日志，不做聊天、任务规划、手动执行或目录管理。

## 2. 当前仓库

- 本地目录：`/Users/dengpeng/Documents/Coding/gemini_helper`
- 远程仓库：`https://github.com/rocdeng/gemini_helper.git`
- 主分支：`main`
- 与原 `geminidock` 仓库完全独立。
- 原工程 `gemini_command_helper` 分支只是迁移前的临时开发位置，后续不要在那里继续开发。

## 3. 已真实验证的结论

### 3.1 Gemini 能自主调用本地 MCP

已在用户真实 Gemini App 中验证：

- 配置本地 MCP 后，Gemini 调用 `run_command`。
- 本机执行 `/bin/pwd`。
- 真实 stdout 返回 Gemini。
- Gemini 正确报告路径、退出码和空 stderr。
- 本机日志记录到真实的 `tools/call`，不是模型编造结果。

### 3.2 不需要显式点名 MCP

用户只要求 Gemini 检查项目并运行测试，Gemini 自主调用本机命令工具。

当时在原 GeminiDock 目录中完成：

| 命令 | 结果 |
| :--- | :--- |
| `python3 -m unittest -v test_gemini_app_run.py` | 78 个用例通过 |
| `python3 -m unittest -v tools/test_local_command_mcp.py` | 8 个用例通过 |

### 3.3 工具 schema 缓存

Gemini 对工具参数定义存在缓存。服务端修改工具名称或 schema 后，断开/新对话可能仍不够；用户实测**删除并重新注册连接器，再重启服务**后成功。

后续避免无必要地改工具名和参数结构；升级流程要保留此提示。

## 4. 文件职责

| 文件 | 职责 |
| :--- | :--- |
| `tools/local_command_mcp.py` | 零第三方依赖的 MCP 工具服务；命令、统一审批、权限与日志 |
| `tools/local_command_bridge.py` | Gemini stdio MCP → 本机 HTTP 服务的桥接 |
| `tools/test_local_command_mcp.py` | 工具单元测试 |
| `tools/LOCAL_COMMAND_HELPER.md` | 早期验证记录，需按 README 最新命令使用 |
| `app/main.swift` | SwiftUI 管理窗口与 AppKit 菜单栏入口 |
| `app/build.sh` | Release 构建、固定本机签名、验证并安装到 `/Applications/Gemini Helper.app` |
| `app/setup_local_signing.sh` | 首次创建并后续复用登录钥匙串中的 `Gemini Helper Local Code Signing` |
| `README.md` | 使用说明 |
| `HANDOFF.md` | 本交接文档 |

## 5. 当前实现状态

| 功能 | 状态 |
| :--- | :--- |
| 功能 | 状态 |
| :--- | :--- |
| MCP 握手、工具发现 | 已实现并验证；现在仅发现 `run_command` |
| 本机命令执行 | 已实现并验证 |
| 返回真实 stdout/stderr/exit code | 已实现并验证 |
| 文件读取与写入 | 已从 Helper 移除，使用 Gemini 自身能力 |
| 多授权根目录 | 支持 `--root`，需要真实 Gemini 再次验证 |
| Gemini 动态传入 cwd | 已实现，路径会检查授权范围 |
| 超时和进程组终止 | 已实现，单元测试通过 |
| 输出上限 | 已实现，stdout/stderr 各 64 KB |
| 全命令人工审批 | 已实现协议、FIFO 队列和独立自动弹窗；尚未真实 Gemini 验证 |
| 允许一次 / 始终允许 / 拒绝 | 已实现；永久授权严格匹配实际 cwd 和解析后的可执行文件绝对路径 |
| 高风险程序 | `rm`、`rmdir`、`shred`、`sudo`、`su`、`dd`、`diskutil`、`mkfs`、`shutdown`、`reboot` 只能逐次批准 |
| 撤销永久授权 | 已实现，从选中日志详情撤销该 cwd 的对应程序 |
| 旧 `gh workflow` 授权 | 保留旧文件项，但不会自动放行整个 `gh` 程序 |
| 菜单栏服务管理 | 已实现启动、停止、重启和状态显示 |
| 调用记录与详细日志 | 已实现摘要列表、完整 JSON 详情和复制 |
| 手动执行、目录编辑、权限管理页 | 已移除 |
| 复制、粘贴、全选快捷键 | 已通过标准编辑菜单接入 |
| 正式打包与签名 | Release 构建、固定本机自签名、验证及 `/Applications` 安装已实现；不是 Apple Developer 分发签名 |
| 登录后自动启动 | 已实现右键菜单选项，默认关闭；开启后登录时启动 App 且不自动打开主窗口 |
| 自动启动服务 | 已实现独立右键菜单选项，默认关闭；App 启动时若已有服务则不重复启动 |
| 完整长任务管理 | 未做；当前 MCP 请求同步等待命令完成 |

## 6. 重要技术债务与风险

### 6.1 当前 App 有开发目录硬编码

`app/main.swift` 中服务脚本路径目前是：

```text
/Users/dengpeng/Documents/Coding/gemini_helper/tools/local_command_mcp.py
```

换机器或移动工程后必须修改。正式版应把 Python 工具放入 App bundle，或安装到固定用户目录。

### 6.2 本机 Bearer Key 写入磁盘

`server.json` 包含服务端口和随机 Bearer Key，供桥接读取。它使用私有权限，但仍是开发方案，正式版应评估 Unix domain socket、Keychain 或其他本机认证方式。

### 6.3 审批等待和 Gemini 超时

审批当前最多等待 300 秒。桥接工具调用不再设置固定 HTTP 总超时，避免 FIFO 排队叠加执行时间导致提前断开；命令自身仍有执行超时。Gemini 自身工具超时及断连后的服务端取消仍需实测和完善。

`pending-command.json` 和 `command-decision.json` 仍是单请求文件，服务端以 FIFO 队列串行展示审批，避免并发覆盖。审批超时和服务停止会结束等待；App 退出不等于停止服务，服务停止前仍须正常处理或拒绝等待请求。

### 6.4 安全策略尚未完整

`run_command` 不使用 shell，但可执行程序本身可能有写入、联网或子进程能力。人工审批和永久授权不是完整安全边界。

永久授权按实际 cwd 与解析后的可执行文件绝对路径绑定，包括 `git` 和 `gh`；高风险程序仍必须逐次批准。用户明确选择“始终允许”即接受该路径程序在该目录中的后续调用不再弹窗。项目内脚本内容变更不会使路径授权失效，因此授权不是完整沙箱或程序内容身份验证。

日志可能包含命令参数和输出，已提供 App 内查看；日志轮转、清理和隐私设置仍未做。

### 6.5 旧工程没有跟着迁移

原 `geminidock` 的 `main` 已提交并推送到 `origin/main`，提交为 `d5cd050`，与安全加固有关。

新工程只迁移了新写的 `tools/`、`app/` 及相关 `.gitignore` 规则。旧任务派发器、AX helper、会话池、MCP 派发服务均不属于新工程。

## 7. 建议下一步顺序

1. 在新仓库运行独立测试和 Swift 类型检查；需要运行 App 时再构建。
2. 删除并重新注册 Gemini 本地 MCP 连接器，重启服务以加载仅 `run_command` 的工具列表。
3. 用 `/bin/pwd` 验证真实审批闭环，先选择“允许一次”。
4. 验证“始终允许此目录下的此程序”、另一目录仍需审批，以及从记录详情撤销授权。
5. 验证高风险程序不显示永久允许；不要为测试执行真实删除或系统命令。
6. 验证 Gemini 在两个不同项目目录下自主调用 `pwd`，不重启服务。
7. 后续处理审批客户端超时、日志轮转、服务打包、签名与自动启动。

## 8. 开发环境

- macOS Apple Silicon。
- Python 3.9+，无第三方依赖。
- Swift / AppKit / SwiftUI，使用本机 `xcrun swiftc` 构建。
- Gemini App 需支持本地 MCP。

## 9. 验证命令

```bash
cd /Users/dengpeng/Documents/Coding/gemini_helper
python3 -m unittest tools/test_local_command_mcp.py
/usr/bin/python3 -m unittest tools/test_local_command_mcp.py
xcrun swiftc -typecheck app/main.swift
# 需要生成 App bundle 时再运行：bash app/build.sh
```

多根目录服务：

```bash
python3 tools/local_command_mcp.py \
  --root "$HOME/Projects" \
  --root "$HOME/Documents/Coding" \
  --http 18766
```

**不要把当前代码当作完整安全边界或正式发行版。**
