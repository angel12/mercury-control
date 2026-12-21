import AppKit
import MercuryCore

/// In-memory identity for one approval. Never persist field contents or send them to a model.
struct KeyboardFocus: Sendable {
    let window: AXHandle
    let input: AXHandle
    let pid: pid_t
    let app: String
    let role: String
    let secure: Bool
    let button: String?
    let title: String?
    let document: String?
    let value: String?
    let inputDescription: String?
    let defaultControl: AXHandle?
    let selection: NSRange?
    var focusedAction: String? = nil

    private static func selection(of input: AXUIElement) -> NSRange? {
        var raw: CFTypeRef?
        var range = CFRange()
        guard AXUIElementCopyAttributeValue(input, kAXSelectedTextRangeAttribute as CFString, &raw) == .success,
              let raw, CFGetTypeID(raw) == AXValueGetTypeID(),
              AXValueGetValue(raw as! AXValue, .cfRange, &range),
              range.location >= 0, range.length >= 0 else { return nil }
        return NSRange(location: range.location, length: range.length)
    }

    static func verifiedEdit(before: String?, selection: NSRange?, inserted: String, after: String?) -> Bool {
        guard let before, let after, !inserted.isEmpty, before != after else { return false }
        guard let selection else { return before + inserted == after }
        let count = before.utf16.count
        guard selection.location >= 0, selection.location <= count,
              selection.length >= 0, selection.length <= count - selection.location,
              let range = Range(selection, in: before) else { return false }
        return before.replacingCharacters(in: range, with: inserted) == after
    }

    static func read(mcpPID: pid_t? = nil) async -> Self? {
        await Task.detached(priority: .userInitiated) { capture(mcpPID: mcpPID) }.value
    }

    static func isSecure(_ role: String?, _ subrole: String?) -> Bool {
        [role, subrole].compactMap { $0 }.contains {
            $0.localizedCaseInsensitiveContains("secure") || $0.localizedCaseInsensitiveContains("password")
        }
    }

    /// Escape and Tab need only protection metadata. Never wait on another app on the main actor.
    static func navigationTarget() async throws -> NSRunningApplication {
        try await Task.detached(priority: .userInitiated) {
            let system = AXUIElementCreateSystemWide()
            let lost = ActionExecutor.Failure.focusLost
            func owner(_ element: AXUIElement) throws -> NSRunningApplication {
                var pid: pid_t = 0
                guard AXUIElementGetPid(element, &pid) == .success,
                      let process = NSRunningApplication(processIdentifier: pid),
                      let bundle = process.bundleIdentifier, !KeyboardPolicy.protectedApp(bundle),
                      AXUIElementSetMessagingTimeout(element, 0.2) == .success else { throw lost }
                return process
            }
            // Only explicit absence allows navigation without a field. An AX timeout is not absence.
            func optionalAttribute(_ element: AXUIElement, _ name: String) throws -> CFTypeRef? {
                var value: CFTypeRef?
                switch AXUIElementCopyAttributeValue(element, name as CFString, &value) {
                case .noValue, .attributeUnsupported: return nil
                case .success: guard let value else { throw lost }; return value
                default: throw lost
                }
            }
            guard let app: AXUIElement = Accessibility.attribute(system, kAXFocusedApplicationAttribute) else { throw lost }
            let process = try owner(app)
            func focusedField() throws -> AXUIElement? {
                guard let raw = try optionalAttribute(system, kAXFocusedUIElementAttribute)
                        ?? optionalAttribute(app, kAXFocusedUIElementAttribute) else { return nil }
                guard CFGetTypeID(raw) == AXUIElementGetTypeID() else { throw lost }
                return (raw as! AXUIElement)
            }
            let field = try focusedField()
            let target = try field.map(owner) ?? process
            if let field {
                let subrole = try optionalAttribute(field, kAXSubroleAttribute)
                guard let role: String = Accessibility.attribute(field, kAXRoleAttribute),
                      subrole == nil || subrole is String, !isSecure(role, subrole as? String) else { throw lost }
            }
            guard let current: AXUIElement = Accessibility.attribute(system, kAXFocusedApplicationAttribute),
                  CFEqual(app, current), try focusedField() == field else { throw lost }
            return target
        }.value
    }

    static func capture(mcpPID: pid_t? = nil) -> Self? {
        let system = AXUIElementCreateSystemWide()
        var pid: pid_t = 0
        guard let app: AXUIElement = Accessibility.attribute(system, kAXFocusedApplicationAttribute),
              AXUIElementGetPid(app, &pid) == .success,
              mcpPID == nil || pid == mcpPID,
              mcpPID == nil || AXUIElementSetMessagingTimeout(app, 0.2) == .success,
              let window: AXUIElement = Accessibility.attribute(app, kAXFocusedWindowAttribute),
              let input: AXUIElement = Accessibility.attribute(app, kAXFocusedUIElementAttribute) else { return nil }
        guard let bundle = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier,
              !KeyboardPolicy.protectedApp(bundle) else { return nil }
        if mcpPID != nil {
            // Embedded controls can still belong to another process.
            var owner: pid_t = 0
            guard VisualWindow.permitsApp(bundle, pid: pid),
                  AXUIElementGetPid(window, &owner) == .success, owner == pid,
                  AXUIElementGetPid(input, &owner) == .success, owner == pid,
                  AXUIElementSetMessagingTimeout(window, 0.2) == .success,
                  AXUIElementSetMessagingTimeout(input, 0.2) == .success,
                  let parent: AXUIElement = Accessibility.attribute(input, kAXWindowAttribute),
                  CFEqual(parent, window) else { return nil }
        }
        guard let role: String = Accessibility.attribute(input, kAXRoleAttribute) else { return nil }
        var rawSubrole: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(input, kAXSubroleAttribute as CFString, &rawSubrole)
        let subrole = rawSubrole as? String
        guard (status == .success && subrole != nil) || status == .attributeUnsupported || status == .noValue else { return nil }
        let secure = isSecure(role, subrole)
        if mcpPID != nil && secure { return nil }
        // A failed AX read must not turn a dialog into an ordinary editor newline.
        var rawButton: CFTypeRef?
        let buttonStatus = AXUIElementCopyAttributeValue(window, kAXDefaultButtonAttribute as CFString, &rawButton)
        guard buttonStatus == .noValue || buttonStatus == .attributeUnsupported ||
                (buttonStatus == .success && rawButton.map(CFGetTypeID) == AXUIElementGetTypeID()) else { return nil }
        let button = rawButton.map { $0 as! AXUIElement }
        let result = Self(window: AXHandle(element: window), input: AXHandle(element: input), pid: pid,
                    app: bundle, role: role, secure: secure,
                    button: button.map { Accessibility.attribute($0, kAXTitleAttribute) ?? "" },
                    title: Accessibility.attribute(window, kAXTitleAttribute),
                    document: Accessibility.attribute(window, kAXDocumentAttribute),
                    value: secure ? nil : Accessibility.attribute(input, kAXValueAttribute),
                    inputDescription: Accessibility.attribute(input, kAXDescriptionAttribute),
                    defaultControl: button.map { AXHandle(element: $0) },
                    selection: secure ? nil : selection(of: input),
                    focusedAction: ["AXButton", "AXMenuItem"].contains(role) ? Accessibility.attribute(input, kAXTitleAttribute) : nil)
        guard result.stillFocused() else { return nil }
        return result
    }

    func stillFocused() -> Bool {
        let system = AXUIElementCreateSystemWide()
        guard let application: AXUIElement = Accessibility.attribute(system, kAXFocusedApplicationAttribute),
              CFEqual(application, AXUIElementCreateApplication(pid)),
              let current: AXUIElement = Accessibility.attribute(application, kAXFocusedWindowAttribute),
              let field: AXUIElement = Accessibility.attribute(application, kAXFocusedUIElementAttribute)
        else { return false }
        return CFEqual(window.element, current) && CFEqual(input.element, field)
    }

    func matchesDraft(_ draft: DraftFocus) -> Bool {
        !secure && pid == draft.pid && title == draft.title && document == draft.document &&
        inputDescription == draft.inputDescription && CFEqual(window.element, draft.window.element) &&
        CFEqual(input.element, draft.input.element)
    }

    func sameDestination(_ other: Self) -> Bool {
        pid == other.pid && app == other.app && !secure && !other.secure && role == other.role &&
        CFEqual(window.element, other.window.element) && CFEqual(input.element, other.input.element) &&
        inputDescription == other.inputDescription && defaultControl?.element == other.defaultControl?.element &&
        button == other.button && focusedAction == other.focusedAction && title == other.title && document == other.document
    }

    func matches(_ other: Self, for command: Command? = nil) -> Bool {
        guard sameDestination(other) else { return false }
        if command == .closeTab { return true }
        return value == other.value && selection == other.selection
    }

    func decision(_ command: Command) -> KeyboardPolicy.Decision {
        KeyboardPolicy.decide(app: app, role: role, secure: secure, defaultButton: button, command: command, focusedAction: focusedAction)
    }
}
