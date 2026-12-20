import Foundation

public enum KeyboardPolicy {
    public enum Decision: Equatable, Sendable {
        case allow, confirm(String), block
    }

    public static func decide(app: String, role: String, secure: Bool, defaultButton: String?,
                              command: Command) -> Decision {
        guard !secure, !["com.apple.securityagent", "com.apple.keychainaccess", "com.apple.passwords"].contains(app.lowercased()) else { return .block }
        switch command {
        case .pressKey(.enter), .type(_, true):
            if let button = defaultButton {
                if button.isEmpty { return .confirm("Activate the default dialog button") }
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
        case .pressKey(.delete) where app == "com.apple.finder": return .confirm("Delete the selection")
        case .closeTab where !["com.apple.Safari", "com.google.Chrome", "org.mozilla.firefox"].contains(app):
            return .confirm("Close the current tab or window")
        default: return .allow
        }
    }
}
