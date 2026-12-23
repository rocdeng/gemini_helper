import AppKit
import ApplicationServices
import Foundation
import IOKit.pwr_mgt

/// 在锁屏界面触发一次解锁授权流程。
/// 授权插件会收到 system.login.screensaver 评估并向 Helper 的 socket 查询；
/// 活跃解锁尝试期间返回 ALLOW，系统即完成解锁。
enum LockScreenUnlockTrigger {
    private static func axAttr(_ el: AXUIElement, _ name: String) -> AnyObject? {
        var val: AnyObject?
        let err = AXUIElementCopyAttributeValue(el, name as CFString, &val)
        return err == .success ? val : nil
    }

    private static func axString(_ el: AXUIElement, _ name: String) -> String {
        axAttr(el, name) as? String ?? ""
    }

    private static func axChildren(_ el: AXUIElement) -> [AXUIElement] {
        axAttr(el, kAXChildrenAttribute) as? [AXUIElement] ?? []
    }

    private static func axWindows(_ axApp: AXUIElement) -> [AXUIElement] {
        axAttr(axApp, kAXWindowsAttribute) as? [AXUIElement] ?? []
    }

    private static func axActions(_ el: AXUIElement) -> [String] {
        var names: CFArray?
        let err = AXUIElementCopyActionNames(el, &names)
        return (err == .success && names != nil) ? (names as! [String]) : []
    }

    private static func axFindAll(
        _ el: AXUIElement,
        maxDepth: Int,
        depth: Int = 0,
        pred: (AXUIElement) -> Bool,
        out: inout [AXUIElement]
    ) {
        if pred(el) { out.append(el) }
        if depth >= maxDepth { return }
        for c in axChildren(el) {
            axFindAll(c, maxDepth: maxDepth, depth: depth + 1, pred: pred, out: &out)
        }
    }

    /// 声明本地用户活动：唤醒显示器并释放 loginwindow 的「等待用户活动」信号量。
    private static func declareUserActivity() -> String {
        var id: IOPMAssertionID = 0
        let res = IOPMAssertionDeclareUserActivity(
            "Gemini Helper lock-screen unlock" as CFString,
            kIOPMUserActiveLocal,
            &id
        )
        return "userActivity=\(res)"
    }

    private static func loginWindowPID() -> pid_t? {
        let apps = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.loginwindow")
        if let app = apps.first {
            return app.processIdentifier
        }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        proc.arguments = ["-x", "loginwindow"]
        let pipe = Pipe()
        proc.standardOutput = pipe
        do {
            try proc.run()
            proc.waitUntilExit()
        } catch {
            return nil
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        guard let text = String(data: data, encoding: .utf8) else { return nil }
        for line in text.split(separator: "\n") {
            if let pid = pid_t(line.trimmingCharacters(in: .whitespaces)) {
                return pid
            }
        }
        return nil
    }

    private static func isPasswordField(_ el: AXUIElement) -> Bool {
        let role = axString(el, kAXRoleAttribute)
        let sub = axString(el, kAXSubroleAttribute)
        let id = axString(el, "AXIdentifier")
        return role == "AXTextField" || role == "AXSecureTextField"
            || sub == "AXSecureTextField" || id == "UserPasswordTextField"
    }

    private static func focusedUIElement(_ sys: AXUIElement) -> AXUIElement? {
        guard let obj = axAttr(sys, kAXFocusedUIElementAttribute),
              CFGetTypeID(obj) == AXUIElementGetTypeID() else { return nil }
        return (obj as! AXUIElement)
    }

    private static func collectPasswordFields(sys: AXUIElement, axApp: AXUIElement) -> [AXUIElement] {
        var fields: [AXUIElement] = []
        func add(_ el: AXUIElement) {
            if !fields.contains(where: { CFEqual($0, el) }) {
                fields.append(el)
            }
        }
        if let focused = focusedUIElement(sys), isPasswordField(focused) {
            add(focused)
        }
        var found: [AXUIElement] = []
        axFindAll(axApp, maxDepth: 16, pred: { isPasswordField($0) }, out: &found)
        for w in axWindows(axApp) {
            axFindAll(w, maxDepth: 16, pred: { isPasswordField($0) }, out: &found)
        }
        for f in found { add(f) }
        return fields
    }

    private static func nodeSummary(_ node: AXUIElement) -> String {
        let role = axString(node, kAXRoleAttribute)
        let sub = axString(node, kAXSubroleAttribute)
        let id = axString(node, "AXIdentifier")
        let title = axString(node, kAXTitleAttribute).prefix(30)
        let desc = axString(node, kAXDescriptionAttribute).prefix(40)
        let val = axString(node, kAXValueAttribute).prefix(30)
        var parts = [role]
        if !sub.isEmpty { parts.append("sub=\(sub)") }
        if !id.isEmpty { parts.append("id=\(id)") }
        if !title.isEmpty { parts.append("t=\(title)") }
        if !desc.isEmpty { parts.append("d=\(desc)") }
        if !val.isEmpty { parts.append("v=\(val)") }
        return parts.joined(separator: ":")
    }

    private static func postKey(_ virtualKey: CGKeyCode) {
        guard let src = CGEventSource(stateID: .hidSystemState) else { return }
        let down = CGEvent(keyboardEventSource: src, virtualKey: virtualKey, keyDown: true)
        let up = CGEvent(keyboardEventSource: src, virtualKey: virtualKey, keyDown: false)
        down?.post(tap: .cghidEventTap)
        usleep(40_000)
        up?.post(tap: .cghidEventTap)
        usleep(60_000)
    }

    private static func postClickAtScreenCenter() {
        guard let src = CGEventSource(stateID: .hidSystemState) else { return }
        let screen = CGDisplayBounds(CGMainDisplayID())
        clickMouse(at: CGPoint(x: screen.midX, y: screen.midY), source: src)
    }

    private static func clickMouse(at point: CGPoint, source: CGEventSource? = nil) {
        let src = source ?? CGEventSource(stateID: .hidSystemState)
        guard let src else { return }
        let move = CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left)
        let down = CGEvent(mouseEventSource: src, mouseType: .leftMouseDown, mouseCursorPosition: point, mouseButton: .left)
        let up = CGEvent(mouseEventSource: src, mouseType: .leftMouseUp, mouseCursorPosition: point, mouseButton: .left)
        move?.post(tap: .cghidEventTap)
        usleep(30_000)
        down?.post(tap: .cghidEventTap)
        usleep(40_000)
        up?.post(tap: .cghidEventTap)
        usleep(80_000)
    }

    private static func axFrame(_ el: AXUIElement) -> CGRect? {
        guard let pObj = axAttr(el, kAXPositionAttribute), let sObj = axAttr(el, kAXSizeAttribute) else { return nil }
        var pt = CGPoint.zero
        var sz = CGSize.zero
        guard AXValueGetValue(pObj as! AXValue, .cgPoint, &pt), AXValueGetValue(sObj as! AXValue, .cgSize, &sz) else { return nil }
        return CGRect(origin: pt, size: sz)
    }

    /// 锁屏初始状态（"Press any key or click to unlock"）下唤起密码输入框。
    private static func revealPasswordField(sys: AXUIElement) -> String {
        postKey(49) // Space
        usleep(550_000)
        if let f = focusedUIElement(sys), isPasswordField(f) { return "space" }
        postKey(36) // Return
        usleep(550_000)
        if let f = focusedUIElement(sys), isPasswordField(f) { return "return" }
        postClickAtScreenCenter()
        usleep(550_000)
        if let f = focusedUIElement(sys), isPasswordField(f) { return "click" }
        return "failed"
    }

    private static func submitField(_ field: AXUIElement) -> String {
        var detail = ""
        let focusErr = AXUIElementSetAttributeValue(field, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        let setErr = AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, "x" as CFString)
        detail += "focus=\(focusErr.rawValue) set=\(setErr.rawValue)"
        let actions = axActions(field)
        detail += " actions=\(actions)"
        if actions.contains("AXConfirm") {
            let err = AXUIElementPerformAction(field, "AXConfirm" as CFString)
            detail += " confirm=\(err.rawValue)"
        }
        return detail
    }

    private static func postKeyToPid(pid: pid_t, key: CGKeyCode) -> String {
        guard let src = CGEventSource(stateID: .hidSystemState) else { return "noSource" }
        let down = CGEvent(keyboardEventSource: src, virtualKey: key, keyDown: true)
        let up = CGEvent(keyboardEventSource: src, virtualKey: key, keyDown: false)
        down?.postToPid(pid)
        usleep(35_000)
        up?.postToPid(pid)
        return "pid"
    }

    private static func postDummyPasswordAndReturn(axApp: AXUIElement, pid: pid_t) -> String {
        // 用非空 dummy 密码触发一次完整认证（授权插件放行时无需真实密码）
        postKey(7)  // x
        usleep(60_000)
        postKey(36) // Return
        usleep(500_000)
        if !LockedUseManager.isScreenLocked() {
            return "viaHID"
        }
        _ = postKeyToPid(pid: pid, key: 7)
        _ = postKeyToPid(pid: pid, key: 36)
        usleep(400_000)
        return "viaPid"
    }

    static func trigger() -> String {
        guard let pid = loginWindowPID() else { return "未找到 loginwindow 进程" }
        let axApp = AXUIElementCreateApplication(pid)
        let sys = AXUIElementCreateSystemWide()
        let windows = axWindows(axApp)
        var summary = "pid=\(pid) windows=\(windows.count) \(declareUserActivity())"

        let focusedBefore = focusedUIElement(sys).map(nodeSummary) ?? "nil"
        var fields = collectPasswordFields(sys: sys, axApp: axApp)
        summary += " focusedBefore=\(focusedBefore) fields=\(fields.count)"
        if fields.isEmpty {
            let reveal = revealPasswordField(sys: sys)
            summary += " reveal=\(reveal)"
            fields = collectPasswordFields(sys: sys, axApp: axApp)
            summary += " fieldsAfterReveal=\(fields.count)"
        }

        if let field = fields.first {
            let frame = axFrame(field)
            if let frame {
                summary += " fieldFrame=\(Int(frame.origin.x)),\(Int(frame.origin.y)),\(Int(frame.width))x\(Int(frame.height))"
                clickMouse(at: CGPoint(x: frame.midX, y: frame.midY))
                usleep(250_000)
            } else {
                summary += " fieldFrame=nil"
            }
            _ = declareUserActivity()
            usleep(150_000)
            let detail = submitField(field)
            summary += " submitField=\(detail) \(declareUserActivity())"
            usleep(400_000)
            if LockedUseManager.isScreenLocked() {
                summary += " fallback=\(postDummyPasswordAndReturn(axApp: axApp, pid: pid))"
            }
            return summary
        }

        // 兜底：直接模拟按键唤起并提交
        _ = declareUserActivity()
        postKey(49)
        usleep(400_000)
        summary += " fallbackKeys=postedSpace"
        let detail = postDummyPasswordAndReturn(axApp: axApp, pid: pid)
        summary += ",\(detail)"
        return summary
    }
}
