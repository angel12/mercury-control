/// A spoken instruction, parsed from a transcript.
public enum Command: Equatable, Sendable {
    case scroll(ScrollDirection, ScrollAmount)
    case scrollToTop
    case scrollToBottom
    case goBack
    case goForward
    case closeTab
    case newTab
    case nextTab
    case previousTab
    case reload
    /// Bring an app to the front (launching it if needed). The name is as spoken, e.g. "terminal".
    case switchToApp(String)
    /// "Stop listening" and friends.
    case mute
    /// Anything else — handled by on-screen element matching in Phase 3. Carries the transcript.
    case other(String)
}

public enum ScrollDirection: Equatable, Sendable {
    case up, down, left, right
}

public enum ScrollAmount: Equatable, Sendable {
    case little, normal, lot, page
}

public enum CommandParser {
    /// Parses a transcript into a command. Only fixed phrasings are recognised here; everything
    /// else becomes `.other` so the element matcher can try it.
    public static func parse(_ transcript: String) -> Command {
        let words = coreWords(transcript)
        guard !words.isEmpty else { return .other(transcript) }
        let phrase = words.joined(separator: " ")

        if let command = exactPhrases[phrase] { return command }
        if let command = parseScroll(words) { return command }
        if let command = parseSwitch(words) { return command }
        return .other(transcript)
    }

    // MARK: - Normalisation

    /// Lowercased words with punctuation removed, leading/trailing filler stripped, and
    /// articles dropped so "close this tab" and "close the tab" both become "close tab".
    static func coreWords(_ text: String) -> [String] {
        var words = normalizedWords(text)
        while let first = words.first, leadingFillers.contains(first) { words.removeFirst() }
        // Two-word lead-ins like "can you" / "could you".
        while words.count >= 2, ["can", "could", "would", "will"].contains(words[0]), words[1] == "you" {
            words.removeFirst(2)
            while let first = words.first, leadingFillers.contains(first) { words.removeFirst() }
        }
        while let last = words.last, trailingFillers.contains(last) { words.removeLast() }
        return words.filter { !articles.contains($0) }
    }

    static func normalizedWords(_ text: String) -> [String] {
        let cleaned = text.lowercased().map { ch -> Character in
            ch.isLetter || ch.isNumber || ch == "'" ? ch : " "
        }
        return String(cleaned).split(separator: " ").map(String.init)
    }

    private static let leadingFillers: Set<String> = [
        "please", "uh", "um", "uhm", "er", "okay", "ok", "hey", "mercury", "now", "and", "so", "just", "then",
    ]
    private static let trailingFillers: Set<String> = ["please", "now", "thanks", "thank", "you"]
    private static let articles: Set<String> = ["the", "this", "that", "a", "an", "current", "my"]

    // MARK: - Phrase tables

    private static let exactPhrases: [String: Command] = {
        var table: [String: Command] = [:]
        func add(_ command: Command, _ phrases: String...) {
            for phrase in phrases { table[phrase] = command }
        }
        add(.goBack, "back", "go back", "go back page", "previous page", "back page")
        add(.goForward, "forward", "go forward", "next page")
        add(.closeTab, "close tab", "close tab page", "kill tab")
        add(.newTab, "new tab", "open new tab", "open tab")
        add(.nextTab, "next tab", "switch to next tab", "go to next tab", "tab right")
        add(.previousTab, "previous tab", "last tab", "prior tab", "switch to previous tab", "go to previous tab", "tab left")
        add(.reload, "reload", "refresh", "reload page", "refresh page")
        add(.scrollToTop, "scroll to top", "go to top", "back to top", "scroll up to top", "top of page", "go to top of page")
        add(.scrollToBottom, "scroll to bottom", "go to bottom", "scroll down to bottom", "bottom of page", "go to bottom of page")
        add(.mute, "mute", "stop listening", "go to sleep", "be quiet", "pause listening")
        return table
    }()

    private static func parseScroll(_ words: [String]) -> Command? {
        guard let verb = words.first, ["scroll", "page", "move"].contains(verb), words.count >= 2 else { return nil }
        let direction: ScrollDirection
        switch words[1] {
        case "down": direction = .down
        case "up": direction = .up
        case "left": direction = .left
        case "right": direction = .right
        default: return nil
        }
        let rest = Set(words.dropFirst(2))
        let amount: ScrollAmount
        if verb == "page" || rest.contains("page") {
            amount = .page
        } else if !rest.isDisjoint(with: ["little", "bit", "tad", "slightly"]) {
            amount = .little
        } else if !rest.isDisjoint(with: ["lot", "lots", "way", "much"]) {
            amount = .lot
        } else if rest.isSubset(of: ["more", "again", "some"]) {
            amount = .normal
        } else {
            return nil
        }
        return .scroll(direction, amount)
    }

    private static func parseSwitch(_ words: [String]) -> Command? {
        var target: ArraySlice<String>
        if words.count >= 3, ["switch", "swap", "change", "jump", "flip"].contains(words[0]), words[1] == "to" {
            target = words.dropFirst(2)
        } else if words.count >= 2, ["focus", "activate"].contains(words[0]) {
            target = words.dropFirst(1)
        } else if words.count >= 3, words[0] == "bring", words[1] == "up" {
            target = words.dropFirst(2)
        } else {
            return nil
        }
        while let last = target.last, ["app", "application", "window"].contains(last), target.count > 1 {
            target = target.dropLast()
        }
        return .switchToApp(target.joined(separator: " "))
    }
}
