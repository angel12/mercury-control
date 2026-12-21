import Foundation

public enum KeyboardPolicy {
    public enum Decision: Equatable, Sendable {
        case allow, confirm(String), block
    }

    private static let ambiguousLabels: Set<String> = ["yes", "ok", "confirm", "proceed", "continue"]

    public static func protectedApp(_ app: String) -> Bool {
        let id = app.lowercased()
        let restricted = ["com.apple.loginwindow", "com.apple.screensaver.engine", "com.apple.passwords", "com.apple.keychainaccess", "com.apple.securityagent",
                          "com.apple.localauthentication", "com.1password", "com.agilebits", "com.bitwarden",
                          "com.lastpass", "com.dashlane", "org.keepassxc", "me.proton.pass"]
        return restricted.contains { id == $0 || id.hasPrefix($0 + ".") }
    }

    /// An AX menu item can expose a shortcut even when its title is localized.
    public static func activation(app: String, role: String, secure: Bool, defaultButton: String?,
                                  target: ScreenElement, isDefault: Bool, shortcut: Command?,
                                  confirmRiskyClicks: Bool) -> Decision {
        guard !secure, !protectedApp(app) else { return .block }
        let label = target.label.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = CommandParser.normalizedWords(label).joined(separator: " ")
        if isDefault {
            return decide(app: app, role: role, secure: secure, defaultButton: defaultButton ?? label,
                          command: .pressKey(.enter))
        }
        if target.role == "AXMenuItem" {
            let equivalent: Command?
            switch name {
            case "close tab": equivalent = .closeTab
            case "close window": equivalent = .closeWindow
            case "return", "enter": equivalent = .pressKey(.enter)
            default: equivalent = shortcut
            }
            if let equivalent {
                // A menu item invokes its own action, not the window's default button.
                let effect = decide(app: app, role: role, secure: secure, defaultButton: nil, command: equivalent)
                if case .confirm(let consequence) = effect {
                    return .confirm("“\(label.prefix(40))” — \(consequence)")
                }
            }
        }
        if ["AXButton", "AXMenuItem"].contains(target.role) {
            if name.isEmpty { return .confirm("Activate the highlighted control (effect unknown)") }
            if ambiguousLabels.contains(name) {
                return .confirm("Activate “\(label.prefix(40))” (effect unknown)")
            }
            if ["send", "send message", "send now"].contains(name) { return .confirm("Send the current message") }
            if name == "delete", app == "com.apple.finder" { return .confirm("Delete the selection") }
        }
        if confirmRiskyClicks, let risk = RiskPolicy.risk(label: label, role: target.role) {
            if name == risk { return .confirm("Activate “\(label.prefix(40))”") }
            return .confirm("Activate “\(label.prefix(40))” (may \(risk))")
        }
        return .allow
    }

    public static func decide(app: String, role: String, secure: Bool, defaultButton: String?,
                              command: Command, focusedAction: String? = nil) -> Decision {
        guard !secure, !protectedApp(app) else { return .block }
        switch command {
        case .pressKey(.enter), .type(_, true):
            if let button = defaultButton {
                if button.isEmpty { return .confirm("Activate the default dialog button (effect unknown)") }
                if ambiguousLabels.contains(button.lowercased()) {
                    return .confirm("Activate “\(button)” (effect unknown)")
                }
                return .confirm("Activate “\(button.prefix(60))”")
            }
            if role == "AXTextArea", ["com.apple.TextEdit", "com.apple.Notes"].contains(app) { return .allow }
            if ["com.apple.Terminal", "com.googlecode.iterm2"].contains(app) { return .confirm("Run the current command") }
            if ["com.apple.MobileSMS", "com.tinyspeck.slackmacgap", "com.openai.chat"].contains(app) {
                return .confirm("Send the current message")
            }
            return .confirm("Press Return (may submit or send)")
        case .type(let text, false) where text.contains(where: { $0.isNewline }):
            // Some editors interpret a typed newline as submit. Never upgrade
            // a dictation request to an instruction to send a message.
            return decide(app: app, role: role, secure: secure, defaultButton: defaultButton,
                          command: .pressKey(.enter)) == .allow ? .allow : .block
        case .pressKey(.space) where role == "AXButton" || role == "AXMenuItem":
            guard let focusedAction, !focusedAction.isEmpty else { return .confirm("Activate the focused control (effect unknown)") }
            return .confirm("Activate “\(focusedAction.prefix(60))”")
        case .pressKey(.delete) where app == "com.apple.finder": return .confirm("Delete the selection")
        case .closeWindow: return .confirm("Close the current window")
        case .closeTab where !["com.apple.Safari", "com.google.Chrome", "org.mozilla.firefox"].contains(app):
            return .confirm("Close the current tab or window")
        default: return .allow
        }
    }
}
