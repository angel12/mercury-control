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
    var document: String?
    var inputDescription: String?
    var placeholder: String?
    var providerID: String?
    var draftMatches = false

    /// Provider focus may update before AX focus. A title can bridge the two
    /// APIs only if it identifies exactly one AX window in the process.
    func matchesProviderWindow(_ target: WindowDirectory.Window, titles: [String]) -> Bool {
        guard let id = target.providerID, providerID == id, pid == target.pid,
              !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              title == target.title else { return false }
        return titles.filter { $0 == title }.count == 1
    }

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

    /// Synchronous so the delivery worker can post Return immediately after verification.
    static func read(pid: pid_t, provider: WindowDirectory.Window?, expectedDraft: String?) -> DraftFocus? {
        guard let front = NSWorkspace.shared.frontmostApplication, front.processIdentifier == pid else { return nil }
        let app = AXUIElementCreateApplication(pid)
        guard let window: AXUIElement = Accessibility.attribute(app, kAXFocusedWindowAttribute),
              let input: AXUIElement = Accessibility.attribute(app, kAXFocusedUIElementAttribute),
              let role: String = Accessibility.attribute(input, kAXRoleAttribute),
              ["AXTextArea", "AXTextField", "AXComboBox"].contains(role),
              let title: String = Accessibility.attribute(window, kAXTitleAttribute)
        else { return nil }
        let placeholder: String? = Accessibility.attribute(input, kAXPlaceholderValueAttribute)
        var focus = DraftFocus(pid: pid, window: AXHandle(element: window), input: AXHandle(element: input),
                               title: title, verifiedComposer: isComposer(bundleID: front.bundleIdentifier,
                                                                        role: role, placeholder: placeholder),
                               document: Accessibility.attribute(window, kAXDocumentAttribute),
                               inputDescription: Accessibility.attribute(input, kAXDescriptionAttribute),
                               placeholder: placeholder, providerID: provider?.providerID)
        if let provider {
            guard let windows: [AXUIElement] = Accessibility.attribute(app, kAXWindowsAttribute),
                  windows.contains(where: { CFEqual($0, window) }) else { return nil }
            let titles: [String] = windows.compactMap { Accessibility.attribute($0, kAXTitleAttribute) }
            guard titles.count == windows.count, focus.matchesProviderWindow(provider, titles: titles) else { return nil }
        }
        // Never retain or log the contents of a different conversation.
        if let expectedDraft {
            let value: String? = Accessibility.attribute(input, kAXValueAttribute)
            focus.draftMatches = Self.matchesDraft(value, expected: expectedDraft)
        }
        // AX reads can take several round trips. Recheck focus after reading the draft.
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
              let liveWindow: AXUIElement = Accessibility.attribute(app, kAXFocusedWindowAttribute),
              let liveInput: AXUIElement = Accessibility.attribute(app, kAXFocusedUIElementAttribute),
              CFEqual(window, liveWindow), CFEqual(input, liveInput) else { return nil }
        return focus
    }

    static func matchesDraft(_ value: String?, expected: String) -> Bool {
        !expected.isEmpty && value == expected
    }

    func sameInput(as other: Self) -> Bool {
        pid == other.pid && title == other.title && CFEqual(window.element, other.window.element) && CFEqual(input.element, other.input.element)
    }

    /// A generic placeholder cannot distinguish conversations. Require
    /// a document or a meaningful editor description as an additional signal.
    var hasConversationContext: Bool {
        if let document, !document.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return true }
        guard let hint = inputDescription?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              hint != placeholder?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else { return false }
        // A description alone needs an explicit recipient or channel, such as
        // “Message #frontend”. Generic field names are shared across chats.
        let prefixes = ["message ", "reply to ", "send a message to "]
        guard let prefix = prefixes.first(where: { hint.hasPrefix($0) }) else { return false }
        let recipient = hint.dropFirst(prefix.count).trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        return !["", "chatgpt", "claude", "input", "field", "composer", "box", "text", "area", "editor"].contains(recipient)
    }

    /// Editors may be reused across channels without a window title change.
    func canSend(_ current: Self) -> Bool {
        hasConversationContext && sameInput(as: current) && providerID == current.providerID && document == current.document
            && inputDescription == current.inputDescription && placeholder == current.placeholder
            && verifiedComposer == current.verifiedComposer && current.draftMatches
    }
}
