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
}

/// The focused editor and its conversation when Mercury typed a draft.
struct DraftFocus: Sendable {
    let pid: pid_t
    let window: AXHandle
    let input: AXHandle
    let title: String
    let value: String?

    static func capture(pid: pid_t) async -> DraftFocus? {
        await Task.detached {
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return nil }
            let app = AXUIElementCreateApplication(pid)
            guard let window: AXUIElement = Accessibility.attribute(app, kAXFocusedWindowAttribute),
                  let input: AXUIElement = Accessibility.attribute(app, kAXFocusedUIElementAttribute),
                  let role: String = Accessibility.attribute(input, kAXRoleAttribute),
                  ["AXTextArea", "AXTextField", "AXComboBox"].contains(role),
                  let title: String = Accessibility.attribute(window, kAXTitleAttribute)
            else { return nil }
            return DraftFocus(pid: pid, window: AXHandle(element: window), input: AXHandle(element: input),
                              title: title, value: Accessibility.attribute(input, kAXValueAttribute))
        }.value
    }

    func sameInput(as other: Self) -> Bool {
        pid == other.pid && title == other.title && CFEqual(window.element, other.window.element) && CFEqual(input.element, other.input.element)
    }

    func matchesCurrent() async -> Bool {
        guard let current = await Self.capture(pid: pid), let value, !value.isEmpty else { return false }
        return matches(current)
    }

    func matches(_ current: Self) -> Bool {
        sameInput(as: current) && value != nil && value == current.value
    }
}
