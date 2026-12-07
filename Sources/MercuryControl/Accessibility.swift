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
