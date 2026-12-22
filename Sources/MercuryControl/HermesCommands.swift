import Foundation
import MercuryCore

enum HermesCommand: Equatable {
    case list, attention, open(String), status(String), read(String)
    case send(String, String), start(String), cancel, stop, invalid

    static func parse(_ body: String) -> Self? {
        let words = CommandParser.normalizedWords(body)
        let phrase = words.joined(separator: " ")
        switch phrase {
        case "list hermes sessions", "hermes sessions": return .list
        case "which hermes tasks need me", "hermes attention": return .attention
        case "hermes start a task", "hermes start a task to", "hermes start a task saying",
             "hermes start to", "hermes start saying", "start a hermes task to", "start a hermes task saying":
            return .invalid
        case "hermes cancel", "cancel hermes request": return .cancel
        default: break
        }
        if let m = body.wholeMatch(of: /(?i)(?:hermes[,:]?\s+(?:send|tell)|tell hermes[,:]?)\s+(.+?)\s+(?:saying|to)[,:]?\s+(.+)/) {
            return .send(CommandParser.normalizedWords(String(m.1)).joined(separator: " "), String(m.2))
        }
        if let m = body.wholeMatch(of: /(?i)(?:hermes[,:]?\s+start(?: a task)?|start a hermes task)[,:]?\s+(?:to |saying )?(.+)/) {
            return .start(String(m.1))
        }
        if words.starts(with: ["read", "the", "latest", "reply", "from"]), words.suffix(2) == ["in", "hermes"] {
            return .read(words.dropFirst(5).dropLast(2).joined(separator: " "))
        }
        if words.starts(with: ["tell", "hermes"]) || words.starts(with: ["start", "a", "hermes", "task"]) {
            return .invalid
        }
        if words.first == "stop", words.suffix(3) == ["run", "in", "hermes"] { return .stop }
        guard words.first == "hermes", words.count >= 2 else { return nil }
        let name = words.dropFirst(2).joined(separator: " ")
        switch words[1] {
        case "open": return .open(name)
        case "status": return .status(name)
        case "read": return .read(name)
        case "stop": return .stop
        case "send", "tell", "start", "confirm": return .invalid
        default: return nil
        }
    }

    @MainActor func perform(on desktop: HermesDesktop, spokenAt: ContinuousClock.Instant) -> AppModel.Feedback {
        func feedback(_ message: String, success: Bool = false) -> AppModel.Feedback {
            .init(heard: "", result: message, succeeded: success)
        }
        func review(_ chat: HermesDesktop.Chat?, _ text: String) -> AppModel.Feedback {
            guard desktop.writes, desktop.sendRequest(chat == nil ? .start : .send, chat, text) else {
                return feedback("Enable reviewed sends in Hermes and finish any pending request.")
            }
            return feedback("Check Hermes Desktop for a review. Nothing sent yet.", success: true)
        }
        if self == .stop { return feedback("Use Stop in Hermes Desktop. Mercury cannot target an individual run.") }
        if self == .invalid { return feedback("Use Hermes send [name] saying [message]. Confirm only in Desktop.") }
        guard desktop.paired else { return feedback("Pair Hermes Desktop in Settings → MCP.") }
        if self == .cancel {
            desktop.cancel()
            return feedback("Cancelled pending Mercury work. Check Hermes for active runs.", success: true)
        }
        guard let changed = desktop.changed, spokenAt >= changed else {
            return feedback("Shared chats changed. Ask again.")
        }
        if case .start(let text) = self { return review(nil, text) }
        guard !desktop.chats.isEmpty else { return feedback("Share a chat in Hermes Desktop first.") }
        switch self {
        case .list:
            return feedback(desktop.chats.map(\.name).joined(separator: ", "), success: true)
        case .attention:
            let issues = desktop.chats.filter { $0.progress == .failed || $0.progress == .interrupted }
            let names = issues.map(\.name).joined(separator: ", ")
            return feedback((issues.isEmpty ? "No observed failures." : "Failed or interrupted · " + names) +
                            " Check pending questions in Desktop.", success: true)
        case .open(let name), .status(let name), .read(let name), .send(let name, _):
            let matches = desktop.chats.filter { CommandParser.normalizedWords($0.name).joined(separator: " ") == name }
            guard matches.count == 1, let chat = matches.first else {
                return feedback("No unique shared Hermes chat matches.")
            }
            if case .status = self {
                return feedback("Last observed turn · " + (chat.progress ?? .unknown).rawValue, success: true)
            }
            if case .send(_, let text) = self { return review(chat, text) }
            if case .read = self {
                guard chat.progress == .completed, desktop.sendRequest(.read, chat, nil) else {
                    return feedback("No completed live reply available. Check Desktop.")
                }
                return feedback("Requested the last observed reply.", success: true)
            }
            guard desktop.open(chat) else { return feedback("Finish the pending Hermes request first.") }
            return feedback("Requested chat focus. Select the chat in Desktop if it is off screen.", success: true)
        default: return feedback("Check Hermes Desktop.")
        }
    }
}
