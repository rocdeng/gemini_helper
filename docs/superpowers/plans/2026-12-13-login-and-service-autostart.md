# 登录启动与服务自动启动实施计划

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** 在右键菜单中增加两个默认关闭的独立选项：登录时启动 App、App 启动时自动启动服务。

**Architecture:** `SMAppService.mainApp` 管理登录项；`UserDefaults` 管理服务自动启动偏好。AppDelegate 根据启动事件决定是否展示窗口，控制器沿用现有 `start()` 启动服务。

**Tech Stack:** Swift、AppKit、ServiceManagement、SwiftUI、macOS 13+。

## Global Constraints

- 两个选项默认关闭，不改变现有目录、授权、日志和服务管理逻辑。
- 手动启动继续显示主窗口；登录启动只显示菜单栏。
- 登录项错误必须可见并恢复为系统实际状态。
- 不重启电脑，不中断当前服务。

### Task 1: 登录项与自动启动偏好

**Files:**
- Modify: `app/main.swift`
- Modify: `README.md`
- Modify: `HANDOFF.md`

**Interfaces:**
- `DockController.autoStartService: Bool`：读写 `UserDefaults` 的 `autoStartService`。
- `AppDelegate.toggleLoginItem()`：注册/注销 `SMAppService.mainApp`，根据 `status` 更新菜单。
- `AppDelegate.toggleServiceAutostart()`：切换服务自动启动偏好。

- [ ] **Step 1: 添加两个菜单项**

在“打开”与“退出”之间添加“登录时自动启动”和“自动启动服务”，通过 `NSMenuItem.state` 显示勾选，默认由系统登录项和未设置的布尔偏好决定为关闭。

- [ ] **Step 2: 实现登录项**

```swift
import ServiceManagement

@objc private func toggleLoginItem() {
    do {
        if SMAppService.mainApp.status == .enabled {
            try SMAppService.mainApp.unregister()
        } else {
            try SMAppService.mainApp.register()
        }
    } catch {
        presentError("登录启动设置失败：\(error.localizedDescription)")
    }
    updateMenuState()
}
```

`updateMenuState()` 以 `SMAppService.mainApp.status == .enabled` 为准，失败不使用乐观的反向布尔状态。

- [ ] **Step 3: 实现独立自动启动服务**

```swift
var autoStartService: Bool {
    get { UserDefaults.standard.bool(forKey: "autoStartService") }
    set { UserDefaults.standard.set(newValue, forKey: "autoStartService") }
}
```

App 完成初始化后，若偏好开启，调用 `controller.start()`；已有服务或正在启动时现有 guard 直接返回。使用 `NSApplication.shared.windows.contains(where: { $0 is NSLoginWindow })` 不可用；以 `ProcessInfo.processInfo.environment["GEMINI_HELPER_LOGIN_LAUNCH"]` 不可由系统自动提供，因此只使用 `NSApplication.didFinishLaunching` 的当前事件无法可靠判定登录启动，采用 `applicationShouldHandleReopen` 保持手动 Dock/Finder 重开窗口，并用系统提供的 `AppleEvent` launch reason 检查登录启动。若系统未提供可靠 reason，则仅保证不重复启动，不声称登录窗口行为已验证。

- [ ] **Step 4: 验证与文档**

Run: `xcrun swiftc -typecheck app/main.swift && bash app/build.sh`
Expected: 类型检查和构建通过。实际注册、注销登录项，状态变更后恢复关闭；开启自动启动服务重启 App，核对服务 PID 不变化。文档说明默认关闭、两个开关区别、macOS 13+ 和未重启系统验证的限制。
