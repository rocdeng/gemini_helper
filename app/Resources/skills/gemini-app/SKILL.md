---
name: gemini-app
description: 把独立的、边界清晰的本机任务派给 Gemini 桌面版后台执行，并取回结果。
---

# 用本机 Gemini App 当子代理

适合：代码审查、日志分析、单文件修改、测试补齐、仓内调研。

不适合：大型重构、跨多模块架构设计、需要持续人工判断的主线开发。

## 派活

- 目录必须是 Gemini 已关联文件夹或其子目录。
- 没有空闲会话时会自动创建一个，不需要先手动预建。
- **任务书必须原样使用用户的要求，不要改写、扩写、重新组织语言，也不要套用“目标 / 范围 / 边界”模板。** 用户说什么，就传什么。
- 只有用户明确要求把文件交给 Gemini 时，文件才会放在项目的 `gh_share` 目录；不要自行复制或移动用户文件，也不要因此改写任务书。
- `gh_share` 中同名文件已存在时，在扩展名前加 `-2`、`-3`（如 `a.log` → `a-2.log`），不要覆盖已有文件。
- 处理已有审查结果时，直接说“按审查结果修复”。

## 工具

- `dispatch(dir, brief, wait, timeout_min)`
  - 短任务用默认 `wait=true` 直接拿结果。
  - 长任务用 `wait=false` 立即拿 `task_id`。
- `wait_for_task(task_id, timeout_sec)`
  - 异步派发后必须调用，直到返回最终结果。
  - 返回 `still_running=true` 时继续调用，不要结束任务。
- `followup(task_id, brief, wait)`
  - `task_id` 用上一次 dispatch 或 followup 返回的值。
  - **长任务必须设 `wait=false`**，立即返回 `task_id`，再用 `wait_for_task` 等待结果。
  - 不要直接同步等待 `followup`，否则客户端可能超时，任务已完成却收不到结果。
- `status(task_id)` 只查当前快照，不用于等待结果。

## 结果

任务完成时返回 `result`，同时给出 `result_path`。

失败时根据 `code` 和 `message` 判断原因：

- 缺少辅助功能权限：请用户到「系统设置 → 隐私与安全性 → 辅助功能」授权 Gemini Helper。
- 目录未关联：请用户先在 Gemini「设置 → 任务 → 关联的文件夹」添加父目录。
- 所有会话都在忙：稍后重试，或再预建一个会话。
