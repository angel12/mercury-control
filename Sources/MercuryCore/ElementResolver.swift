import CoreGraphics

/// Something clickable (or at least labelled) on screen, as read from the accessibility tree.
public struct ScreenElement: Equatable, Sendable {
    public let id: Int
    public let role: String
    public let label: String
    /// Global top-left-origin coordinates, as `CGEvent` uses.
    public let frame: CGRect

    public init(id: Int, role: String, label: String, frame: CGRect) {
        self.id = id
        self.role = role
        self.label = label
        self.frame = frame
    }

    public var isActionable: Bool { Self.actionableRoles.contains(role) }

    /// How much to trust this role as the thing to click when labels tie: a link beats the
    /// table cell or image wrapped around it, which beats bare text.
    var roleWeight: Double {
        if Self.containerRoles.contains(role) { return 0.97 }
        return isActionable ? 1 : 0.92
    }

    static let containerRoles: Set<String> = ["AXCell", "AXRow", "AXImage"]

    static let actionableRoles: Set<String> = [
        "AXButton", "AXLink", "AXMenuItem", "AXMenuButton", "AXTab", "AXRadioButton", "AXCheckBox",
        "AXPopUpButton", "AXDisclosureTriangle", "AXCell", "AXRow", "AXTextField", "AXSearchField",
        "AXComboBox", "AXImage",
    ]
}

/// A candidate target for an utterance, best first.
public struct Resolution: Equatable, Sendable {
    public let element: ScreenElement
    public let score: Double
    /// For "Follow Vision IA": the element the action was anchored to.
    public let anchor: ScreenElement?
}

/// Maps an utterance like "click on Paula Wehmeyer" or "follow Vision IA" to on-screen elements.
public enum ElementResolver {
    /// Below this, nothing on screen is a plausible match.
    public static let minimumScore = 0.7

    public static func resolve(_ utterance: String, in elements: [ScreenElement]) -> [Resolution] {
        let full = words(utterance)
        let target = stripLeadingVerb(full)
        guard !target.isEmpty else { return [] }
        let fullText = full.joined(separator: " ")
        let targetText = target.joined(separator: " ")

        let labelled = elements.map { (element: $0, words: words($0.label)) }.filter { !$0.words.isEmpty }
        var best: [Int: Resolution] = [:]
        func offer(_ r: Resolution) {
            if r.score > (best[r.element.id]?.score ?? 0) { best[r.element.id] = r }
        }

        // 1. The target names the element directly: "Profile", "what Manuel Neuer did in 2014".
        for (element, labelWords) in labelled {
            let label = labelWords.joined(separator: " ")
            var score = FuzzyMatcher.score(targetText, label)
            if target.count != full.count {
                // "Follow Vision IA" might also be a single button labelled "Follow @VisionIA".
                score = max(score, FuzzyMatcher.score(fullText, label) * 0.97)
            }
            score *= lengthFactor(query: target.count, label: labelWords.count)
            score *= element.roleWeight
            offer(Resolution(element: element, score: score, anchor: nil))
        }

        // 2. "<action> <thing>": an action button ("Follow") nearest to the thing ("Vision IA").
        if target.count >= 2 {
            for split in 1..<min(target.count, 3) {
                let actionText = target[..<split].joined(separator: " ")
                let anchorText = target[split...].joined(separator: " ")
                let actions = labelled.filter { $0.element.isActionable && $0.words.count <= 3 }
                    .map { ($0.element, FuzzyMatcher.score(actionText, $0.words.joined(separator: " "))) }
                    .filter { $0.1 >= 0.85 }
                guard !actions.isEmpty else { continue }
                let anchors = labelled
                    .map { ($0.element, FuzzyMatcher.score(anchorText, $0.words.joined(separator: " "))
                        * lengthFactor(query: target.count - split, label: $0.words.count)) }
                    .filter { $0.1 >= 0.75 }
                for (action, actionScore) in actions {
                    for (anchor, anchorScore) in anchors where anchor.id != action.id {
                        guard let proximity = proximity(of: action.frame, to: anchor.frame) else { continue }
                        let score = min(actionScore, anchorScore) * proximity
                        offer(Resolution(element: action, score: score, anchor: anchor))
                    }
                }
            }
        }

        return best.values
            .filter { $0.score >= minimumScore }
            .sorted { a, b in
                if abs(a.score - b.score) > 0.0001 { return a.score > b.score }
                // Ties: prefer what's higher on screen, then further left (reading order).
                if a.element.frame.minY != b.element.frame.minY { return a.element.frame.minY < b.element.frame.minY }
                return a.element.frame.minX < b.element.frame.minX
            }
    }

    // MARK: - Helpers

    static func words(_ text: String) -> [String] {
        let words = NumberNormalizer.normalize(CommandParser.normalizedWords(text))
        // "m five" → "m 5" → "m5", to match model names like "M5 Ultra".
        var merged: [String] = []
        for word in words {
            if let last = merged.last, last.count == 1, last.first!.isLetter, word.allSatisfy(\.isNumber) {
                merged[merged.count - 1] = last + word
            } else {
                merged.append(word)
            }
        }
        return merged
    }

    private static let leadingVerbs: [[String]] = [
        ["click", "on"], ["tap", "on"], ["go", "to"], ["navigate", "to"], ["check", "out"], ["show", "me"],
        ["open", "up"], ["click"], ["tap"], ["press"], ["hit"], ["select"], ["open"], ["show"], ["view"],
        ["play"], ["watch"], ["choose"], ["pick"], ["visit"],
    ]
    /// Not "mercury": it's the app's name, but also part of names like "mercury chat".
    private static let fillers: Set<String> = ["please", "uh", "um", "okay", "ok", "hey", "now", "and", "so", "just", "the", "a", "an"]

    private static let functionWords: Set<String> = ["on", "to", "the", "a", "an", "it", "that", "this", "out", "up"]

    private static let genericNouns: Set<String> = [
        "link", "page", "post", "tweet", "video", "button", "article", "story", "result", "thread", "site", "website",
    ]

    static func stripLeadingVerb(_ words: [String]) -> [String] {
        var words = Array(words.drop(while: { fillers.contains($0) }))
        // Just "go to" / "click on": the verb and nothing to apply it to.
        if leadingVerbs.contains(words) { return [] }
        for verb in leadingVerbs where words.starts(with: verb) && words.count > verb.count {
            words.removeFirst(verb.count)
            break
        }
        while let first = words.first, ["the", "a", "an", "on"].contains(first), words.count > 1 { words.removeFirst() }
        while let last = words.last, ["please", "now"].contains(last), words.count > 1 { words.removeLast() }
        // "the Sudo su post", "the Hugging Face link": the noun names the kind of thing, not its label.
        if words.count > 1, let last = words.last, genericNouns.contains(last) { words.removeLast() }
        // "Click on." with nothing after it: there's no target to look for.
        if words.allSatisfy(functionWords.contains) { return [] }
        return words
    }

    /// Long labels that merely contain the query are weaker evidence than a close fit.
    private static func lengthFactor(query: Int, label: Int) -> Double {
        let extra = max(0, label - query)
        return 1 - 0.12 * min(1, Double(extra) / 10)
    }

    /// 1 when side by side on the same row, falling off with distance; nil if unrelated.
    private static func proximity(of action: CGRect, to anchor: CGRect) -> Double? {
        let dy = abs(action.midY - anchor.midY)
        let dx = max(0, max(anchor.minX - action.maxX, action.minX - anchor.maxX))
        guard dy < 140, dx < 900 else { return nil }
        return 1 - 0.25 * min(1, dy / 140) - 0.1 * min(1, dx / 900)
    }
}
