# Gemini Helper 交接文档

## 1. 产品目标

用户直接和 Gemini App 对话，由 Gemini 自己完成分析、编码、画图和任务决策。

Gemini 在沙箱内无法完成本机终端或文件操作时，通过本地 MCP 请求 Gemini Helper 执行；执行结果回到同一个 Gemini 对话。

**不是外部 Agent 指挥 Gemini，不是把 Gemini 反代给其他 Agent，也不是让 Claude/Codex 接管任务。**

菜单栏 App 只负责服务管理、授权范围、审批和日志，不做聊天或任务规划。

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
| `tools/local_command_mcp.py` | 零第三方依赖的 MCP 工具服务；命令、文件、审批、权限与日志 |
| `tools/local_command_bridge.py` | Gemini stdio MCP → 本机 HTTP 服务的桥接 |
| `tools/test_local_command_mcp.py` | 工具单元测试 |
| `tools/LOCAL_COMMAND_HELPER.md` | 早期验证记录，需按 README 最新命令使用 |
| `app/main.swift` | SwiftUI 管理窗口与 AppKit 菜单栏入口 |
| `app/build.sh` | 本机构建 App bundle |
| `README.md` | 使用说明 |
| `HANDOFF.md` | 本交接文档 |

## 5. 当前实现状态

| 功能 | 状态 |
| :--- | :--- |
| MCP 握手、工具发现 | 已实现并验证 |
| 本机命令执行 | 已实现并验证 |
| 返回真实 stdout/stderr/exit code | 已实现并验证 |
| 文件读取与写入 | 已实现，单元测试通过 |
| 多授权根目录 | 已改为支持 `--root`，需要真实 Gemini 再次验证 |
| Gemini 动态传入 cwd | 已实现，路径会检查授权范围 |
| 超时和进程组终止 | 已实现，单元测试通过 |
| 输出上限 | 已实现，stdout/stderr 各 64 KB |
| 文件大小上限 | 已实现，读写各 1 MB |
| `gh workflow` 审批 | 已实现协议和 App 界面，尚未在真实 Gemini 中验证 |
| 允许一次 / 始终允许 / 拒绝 | 已实现 |
| 撤销当前项目的 `gh workflow` 永久授权 | 已实现 App 入口 |
| 高风险命令限制 | 当前仍使用黑名单，需改成明确策略 |
| 菜单栏图标与管理窗口 | 已实现并构建 |
| 复制、粘贴、全选快捷键 | 已通过标准编辑菜单接入 |
| 正式打包与签名 | 未做 |
| 登录后自动启动 | 未做 |
| 多项目授权管理 UI | 未做完整，当前 App 主要编辑一个默认根目录 |
| 完整长任务管理 | 未做；当前 MCP 请求同步等待命令完成 |
| 通用任意命令审批 | 未做；目前专门支持 `gh workflow` |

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

审批当前最多等待 300 秒。Gemini/桥接可能先发生 HTTP 或工具超时，需实测并调整。

`pending-command.json` 和 `command-decision.json` 是单请求文件；并发审批需要队列，不能用于多个同时等待的请求。

### 6.4 安全策略尚未完整

`run_command` 不使用 shell，但可执行程序本身可能有写入、联网或子进程能力。命令黑名单不能作为完整安全边界。

`gh workflow` 永久授权必须继续按实际 cwd 绑定。默认不要把它扩展到 `gh repo`、`gh secret`、`git push` 或其他项目。

日志可能包含命令参数和文件内容，后续应提供查看、清理和隐私设置。

### 6.5 旧工程没有跟着迁移

原 `geminidock` 的 `main` 已提交并推送到 `origin/main`，提交为 `d5cd050`，与安全加固有关。

新工程只迁移了新写的 `tools/`、`app/` 及相关 `.gitignore` 规则。旧任务派发器、AX helper、会话池、MCP 派发服务均不属于新工程。

## 7. 建议下一步顺序

1. 在新仓库运行独立测试并构建 App。
2. 用新路径启动多根目录服务，更新 Gemini 的本地 MCP 命令。
3. 验证 Gemini 在两个不同项目目录下自主调用 `pwd`，不重启服务。
4. 用 `gh workflow list` 验证真实审批闭环，先选择“允许一次”。
5. 再验证“始终允许当前项目”和“撤销授权”，不要先触发真实发版。
6. 把审批从单文件扩展为队列，处理超时和取消。
7. 最后再完善菜单栏 UI、目录列表、服务打包、签名与自动启动。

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
bash app/build.sh
```

多根目录服务：

```bash
python3 tools/local_command_mcp.py \
  --root "$HOME/Projects" \
  --root "$HOME/Documents/Coding" \
  --http 18766
```

**不要把当前代码当作完整安全边界或正式发行版。**
