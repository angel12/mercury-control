import AppKit
import ApplicationServices

/// Thin helpers over the AX API for the frontmost app.
enum Accessibility {
    /// The frontmost app's focused window frame in global top-left-origin coordinates
    /// (the same space `CGEvent` locations use).
    static func focusedWindowFrame() -> CGRect? {
        guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
        let appElement = AXUIElementCreateApplication(app.processIdentifier)
        guard let window: AXUIElement = attribute(appElement, kAXFocusedWindowAttribute) else { return nil }
        guard let positionValue: AXValue = attribute(window, kAXPositionAttribute),
              let sizeValue: AXValue = attribute(window, kAXSizeAttribute)
        else { return nil }
        var position = CGPoint.zero
        var size = CGSize.zero
        AXValueGetValue(positionValue, .cgPoint, &position)
        AXValueGetValue(sizeValue, .cgSize, &size)
        return CGRect(origin: position, size: size)
    }

    static func raiseWindow(_ window: AXUIElement, pid: pid_t) throws {
        let raise = AXUIElementPerformAction(window, kAXRaiseAction as CFString)
        let main = AXUIElementSetAttributeValue(window, kAXMainAttribute as CFString, kCFBooleanTrue)
        let focus = AXUIElementSetAttributeValue(window, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        let current: AXUIElement? = attribute(AXUIElementCreateApplication(pid), kAXFocusedWindowAttribute)
        if let current, CFEqual(current, window) { return }
        guard [raise, main, focus].contains(.success) else { throw ActionExecutor.Failure.windowAction(raise) }
        Log("windows").info("Requested focus; the app has not reported the new focused window yet")
    }

    static func attribute<T>(_ element: AXUIElement, _ name: String) -> T? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value as? T
    }
}

/// AX element references are plain CF objects that the AX API lets any thread use; this box
/// lets them cross concurrency domains.
struct AXHandle: @unchecked Sendable {
    let element: AXUIElement
    var snapshotFrame: CGRect? = nil
    var window: AXUIElement? = nil
}

/// The focused editor and its conversation when Mercury typed a draft.
struct DraftFocus: Sendable {
    let pid: pid_t
    let window: AXHandle
    let input: AXHandle
    let title: String
    var verifiedComposer = false

    /// A terminal or editor can expose the same AX role as a chat composer.
    static func isComposer(bundleID: String?, role: String, placeholder: String?) -> Bool {
        guard role == "AXTextArea", let placeholder else { return false }
        let hint = placeholder.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch bundleID {
        case "com.openai.chat": return ["message chatgpt", "ask anything"].contains(hint)
        case "com.anthropic.claudefordesktop": return ["message claude", "reply to claude...", "reply to claude…"].contains(hint)
        default: return false
        }
    }

    func matchesSelection(_ selected: AXHandle) -> Bool {
        guard let selectedWindow = selected.window else { return false }
        return CFEqual(selectedWindow, window.element) && CFEqual(selected.element, input.element)
    }

    static func capture(pid: pid_t) async -> DraftFocus? {
        await Task.detached {
            guard let front = NSWorkspace.shared.frontmostApplication, front.processIdentifier == pid else { return nil }
            let app = AXUIElementCreateApplication(pid)
            guard let window: AXUIElement = Accessibility.attribute(app, kAXFocusedWindowAttribute),
                  let input: AXUIElement = Accessibility.attribute(app, kAXFocusedUIElementAttribute),
                  let role: String = Accessibility.attribute(input, kAXRoleAttribute),
                  ["AXTextArea", "AXTextField", "AXComboBox"].contains(role),
                  let title: String = Accessibility.attribute(window, kAXTitleAttribute)
            else { return nil }
            return DraftFocus(pid: pid, window: AXHandle(element: window), input: AXHandle(element: input),
                              title: title, verifiedComposer: isComposer(bundleID: front.bundleIdentifier, role: role,
                                  placeholder: Accessibility.attribute(input, kAXPlaceholderValueAttribute)))
        }.value
    }

    func sameInput(as other: Self) -> Bool {
        pid == other.pid && title == other.title && CFEqual(window.element, other.window.element) && CFEqual(input.element, other.input.element)
    }

    func matchesCurrent() async -> Bool {
        guard let current = await Self.capture(pid: pid) else { return false }
        return sameInput(as: current)
    }
}
