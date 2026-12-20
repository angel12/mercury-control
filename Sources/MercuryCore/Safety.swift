import Foundation

/// Which on-screen controls are worth a spoken "yes" before clicking: ones that delete, send,
/// publish, pay or sign out — hard to take back if the transcript or the match was wrong.
public enum RiskPolicy {
    /// Roles of controls that do something when pressed. Long labels (a post's text, a headline)
    /// are content, not a control, even when they contain a risky word.
    static let actionRoles: Set<String> = [
        "AXButton", "AXMenuItem", "AXMenuButton", "AXLink", "AXPopUpButton", "AXCheckBox", "AXRadioButton",
    ]
    static let maxWords = 6

    /// Single words that make a control risky, wherever they appear in its label.
    static let riskyWords: Set<String> = [
        "delete", "remove", "erase", "discard", "trash", "destroy", "wipe", "uninstall",
        "send", "post", "publish", "submit", "tweet", "repost", "retweet",
        "buy", "purchase", "pay", "checkout", "transfer",
        "unsubscribe", "block", "leave", "replace", "archive", "revert", "merge", "restart",
    ]
    /// Phrases that are risky only together ("place order", but not a "Sort order" menu).
    static let riskyPhrases: [[String]] = [
        ["check", "out"], ["place", "order"], ["order", "now"], ["sign", "out"], ["log", "out"],
        ["don't", "save"], ["shut", "down"], ["clear", "history"], ["empty", "trash"], ["reset", "all"], ["factory", "reset"], ["end", "call"],
    ]

    public static func matchesCancelControl(word: String, label: String, role: String) -> Bool {
        ["stop", "cancel"].contains(word) && ["AXButton", "AXMenuItem", "AXLink"].contains(role)
            && label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == word
    }

    /// The risky word or phrase in the control's label, or nil if it's safe to just click.
    public static func risk(label: String, role: String) -> String? {
        let words = CommandParser.normalizedWords(label)
        if ["AXRow", "AXCell", "AXOutline", "AXOutlineItem"].contains(role), words == ["trash"] || words == ["archive"] { return nil }
        guard !words.isEmpty, (words.count <= maxWords || (actionRoles.contains(role) && role != "AXLink")) else { return nil }
        return actionRisk(words: words)
    }

    /// Session navigation can activate even a long row or link. Do not apply the
    /// ordinary content-length exemption when deciding whether to open it.
    public static func actionRisk(words: [String]) -> String? {
        if let word = words.first(where: riskyWords.contains) { return word }
        for phrase in riskyPhrases {
            for start in 0...max(0, words.count - phrase.count) where Array(words.dropFirst(start).prefix(phrase.count)) == phrase {
                return phrase.joined(separator: " ")
            }
        }
        return nil
    }
}

/// The answer to "Click Delete?".
public enum ConfirmationReply: Equatable, Sendable {
    case yes
    case no
}

extension CommandParser {
    private static let yesPhrases: Set<String> = [
        "yes", "yeah", "yep", "yup", "yes please", "yes do it", "do it", "go ahead", "confirm", "confirmed",
        "ok", "okay", "sure", "affirmative", "click it", "press it", "yes click it", "yes confirm", "go for it",
    ]
    private static let noPhrases: Set<String> = [
        "no", "nope", "nah", "no thanks", "don't", "do not", "cancel", "cancel that", "stop", "never mind",
        "nevermind", "forget it", "abort", "no don't", "don't do it", "leave it",
    ]

    /// Reads a reply to a confirmation prompt; nil if it's neither yes nor no.
    public static func confirmationReply(_ transcript: String) -> ConfirmationReply? {
        var words = normalizedWords(transcript)
        while let first = words.first, ["uh", "um", "oh", "hmm", "mercury"].contains(first) { words.removeFirst() }
        let phrase = words.joined(separator: " ")
        if yesPhrases.contains(phrase) { return .yes }
        if noPhrases.contains(phrase) { return .no }
        return nil
    }
}

/// Optional wake word for always-on listening: only utterances that start with "Mercury"
/// (or "hey/ok Mercury") are treated as commands, so the TV and other people are ignored.
public enum WakeWord {
    public static let resumeReplies: Set<String> = ["resume", "resume please", "ok resume"]
    public static let draftSendReplies: Set<String> = ["send it", "yes send it", "send the message"]

    public static func permitsDraftReply(_ text: String, until: Date?, now: Date) -> Bool {
        guard let until, now < until else { return false }
        let phrase = CommandParser.normalizedWords(text).joined(separator: " ")
        return draftSendReplies.contains(phrase) || ["cancel", "stop", "never mind"].contains(phrase)
    }

    public enum Result: Equatable, Sendable {
        /// Not addressed to Mercury.
        case absent
        /// Just the wake word: arm, and take the next utterance as the command.
        case alone
        /// The wake word followed by a command (returned without the wake word).
        case command(String)
    }

    /// Parakeet's spellings of "Mercury" seen or likely: kept to sound-alikes of the whole word.
    static func isWakeWord(_ word: String) -> Bool {
        word == "mercury" || ["merkury", "mercuri", "mercurie", "murcury", "mercurys", "mercury's"].contains(word)
            || (word.count >= 6 && FuzzyMatcher.soundex(word) == FuzzyMatcher.soundex("mercury") && FuzzyMatcher.score(word, "mercury") >= 0.75)
    }

    public static func match(_ transcript: String) -> Result {
        let words = CommandParser.normalizedWords(transcript)
        var index = 0
        if index < words.count, ["hey", "ok", "okay", "hi", "yo"].contains(words[index]) { index += 1 }
        guard index < words.count, isWakeWord(words[index]) else { return .absent }
        index += 1
        guard index < words.count else { return .alone }
        // Keep the original text (punctuation, capitals) after the wake word for dictation and matching.
        let rest = dropLeadingWords(index, from: transcript)
        return rest.isEmpty ? .alone : .command(rest)
    }

    /// The transcript minus its first `count` words, preserving the remaining text as spoken.
    static func dropLeadingWords(_ count: Int, from transcript: String) -> String {
        var remaining = Substring(transcript)
        for _ in 0..<count {
            remaining = remaining.drop { !($0.isLetter || $0.isNumber || $0 == "'") }
            remaining = remaining.drop { $0.isLetter || $0.isNumber || $0 == "'" }
        }
        return remaining.drop { !($0.isLetter || $0.isNumber) }.trimmingCharacters(in: .whitespaces)
    }
}

/// Decides whether an utterance answers the outstanding risky-click prompt.
public enum ConfirmationGate {
    public enum Decision { case accept, decline, wait, dismiss, ignoreReply, continueCommand }

    public static func decide(_ text: String, deadline: ContinuousClock.Instant?, now: ContinuousClock.Instant = .now,
                              isUnrecognized: @autoclosure () -> Bool) -> Decision {
        let reply = CommandParser.confirmationReply(text)
        guard let deadline, now < deadline else { return reply == nil ? .continueCommand : .ignoreReply }
        switch reply {
        case .yes: return .accept
        case .no: return .decline
        case nil:
            // Explicit clicks also parse as .other. They replace a pending approval.
            let words = CommandParser.normalizedWords(text)
            return words.count <= 2 && !ElementResolver.startsWithVerb(words) && isUnrecognized() ? .wait : .dismiss
        }
    }
}
