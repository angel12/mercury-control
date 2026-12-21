import AppKit
import MercuryCore

/// Start the editor's native contact search. Never choose a suggestion or submit.
struct InviteeField: Sendable {
    enum Access: Sendable {
        case disabled, eitherEditor, verified(CalendarEditor, CalendarEditor.Recipient)

        func allows(_ bundle: String, pid: pid_t) -> Bool {
            switch self {
            case .disabled: return false
            case .eitherEditor: return CalendarEditor.allCases.contains { $0.bundleID == bundle }
            case .verified(let editor, let recipient):
                return editor.bundleID == bundle && recipient.pid == pid && recipient.stillRunning()
            }
        }
    }

    @MainActor struct Driver {
        var read: (Access) async -> InviteeField?
        var insert: (InviteeField, String, ContinuousClock.Instant) throws -> Void

        static let live = Driver(read: InviteeField.read) { field, name, deadline in
            try field.insert(name, deadline: deadline)
        }
    }

    let focus: KeyboardFocus
    let label: String

    static func accepts(app: String, role: String, label: String, value: String?) -> Bool {
        guard value == "", ["AXTextField", "AXComboBox"].contains(role) else { return false }
        let field = label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch app {
        case "com.apple.iCal":
            return ["invitees", "add invitees", "add invitee"].contains(field)
        case "com.microsoft.Outlook":
            // Outlook also has mail composers. Never treat a generic To field as an attendee list.
            return ["attendees", "add attendees", "required attendees", "add required attendees", "add required people"].contains(field)
        default: return false
        }
    }

    // Outlook's Add required people field omits AXEnabled. Still require
    // a writable selection at delivery. Never ignore an explicit false or IPC failure.
    private static func enabled(_ focus: KeyboardFocus) -> Bool {
        var value: CFTypeRef?
        switch AXUIElementCopyAttributeValue(focus.input.element, kAXEnabledAttribute as CFString, &value) {
        case .success: return value as? Bool == true
        case .attributeUnsupported: return focus.app == "com.microsoft.Outlook"
        default: return false
        }
    }

    static func read(_ access: Access) async -> Self? {
        await Task.detached(priority: .userInitiated) { capture(access) }.value
    }

    static func capture(_ access: Access) -> Self? {
        if case .disabled = access { return nil }
        guard let app = NSWorkspace.shared.frontmostApplication,
              let bundle = app.bundleIdentifier, access.allows(bundle, pid: app.processIdentifier),
              let focus = KeyboardFocus.capture(mcpPID: app.processIdentifier), !focus.secure else { return nil }
        guard let label = acceptedLabel(focus), enabled(focus) else { return nil }
        return Self(focus: focus, label: label)
    }

    private static func acceptedLabel(_ focus: KeyboardFocus) -> String? {
        let input = focus.input.element
        let title: String? = Accessibility.attribute(input, kAXTitleAttribute)
        let placeholder: String? = Accessibility.attribute(input, kAXPlaceholderValueAttribute)
        return [focus.inputDescription, title, placeholder].compactMap({ $0 }).first(where: {
            accepts(app: focus.app, role: focus.role, label: $0, value: focus.value)
        })
    }

    func matches(_ other: Self) -> Bool {
        label == other.label && focus.matches(other.focus)
    }

    @MainActor func insert(_ name: String, deadline: ContinuousClock.Instant) throws {
        let input = focus.input.element
        var writable = DarwinBoolean(false)
        guard AXUIElementIsAttributeSettable(input, kAXSelectedTextAttribute as CFString, &writable) == .success,
              writable.boolValue, Self.enabled(focus),
              let live = KeyboardFocus.capture(mcpPID: focus.pid), focus.matches(live),
              Self.acceptedLabel(live) == label, live.stillFocused(),
              Accessibility.attribute(input, kAXValueAttribute) as String? == "",
              DesktopSession.consoleAvailable(), ContinuousClock.now < deadline else {
            throw ActionExecutor.Failure.focusLost
        }
        try ActionExecutor.checkInput()
        // Address this field directly. A focus change cannot redirect keystrokes to another app.
        guard AXUIElementSetAttributeValue(input, kAXSelectedTextAttribute as CFString, name as CFString) == .success ||
                (focus.stillFocused() && Accessibility.attribute(input, kAXValueAttribute) as String? == name)
        else { throw ActionExecutor.Failure.focusLost }
    }
}
