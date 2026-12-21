import Foundation
import MercuryCore

enum T3Failure: String, Error {
    case unsupported = "This T3 server doesn’t expose the required tool."
    case rejected = "T3 declined the request. Check access and thread state."
    case changed = "The target changed or approval expired. Ask again."
    case missing = "No matching active project or thread."
    case upgrade = "Enable supervised operations in Mercury’s MCP settings first."
    case question = "This thread needs input. Use “T3 answer” for one pending question. Handle approvals or multiple questions in T3."
    case unavailable = "Connect T3 Code in Mercury’s MCP settings first."
    case uncertain = "Delivery is uncertain. Check T3 before repeating this request."
    case inactive = "There’s no active top-level run to stop."
    case model = "Choose a provider and model in Mercury’s T3 settings or set a project default."
    case invalid = "Try “T3 projects”, “T3 threads in …” or “T3 status …”."
}

enum T3Command: Equatable {
    case attention, projects, threads(String), status(String), read(String), open(String)
    case send(String, String), answer(String, String), launch(String, String), stop(String)
    case confirm, cancel, invalid

    static func parse(_ input: String) -> Self? {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let phrase = CommandParser.normalizedWords(text).joined(separator: " ")
        if phrase == "which agents need my attention" { return .attention }
        let prefix = /^(?:t\s*3|t three)\b[\s,:-]*/.ignoresCase()
        guard let start = text.prefixMatch(of: prefix) else { return nil }
        let rest = String(text[start.range.upperBound...])
        switch CommandParser.normalizedWords(rest).joined(separator: " ") {
        case "confirm": return .confirm
        case "cancel": return .cancel
        case "projects": return .projects
        case "attention", "which agents need my attention": return .attention
        default: break
        }
        if let m = rest.wholeMatch(of: /(?i)(send|answer|launch|council)\s+(.+?)\s+saying[,:]?\s+(.+)/) {
            let name = String(m.2), message = String(m.3)
            switch m.1.lowercased() {
            case "launch": return .launch(name, message)
            case "answer": return .answer(name, message)
            case "council": return .send(name, "Use your council workflow to address this request: " + message)
            default: return .send(name, message)
            }
        }
        guard let m = rest.wholeMatch(of: /(?i)(threads in|status|read|open|stop)\s+(.+)/) else { return .invalid }
        let name = String(m.2)
        switch m.1.lowercased() {
        case "threads in": return .threads(name)
        case "status": return .status(name)
        case "read": return .read(name)
        case "open": return .open(name)
        default: return .stop(name)
        }
    }

    var writes: Bool {
        switch self {
        case .send, .launch, .stop, .answer: true
        default: false
        }
    }
}
