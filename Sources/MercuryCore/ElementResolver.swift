import CoreGraphics
import MercuryPluginKit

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

/// What people call icons vs what apps label them.
public enum IconVocabulary {
    static let synonyms: [String: [String]] = [
        "download": ["update", "install", "get"], "downloads": ["downloads", "updates"],
        "gear": ["settings", "preferences"], "cog": ["settings", "preferences"],
        "bell": ["notifications", "notification"], "question": ["help"],
        "plus": ["new", "add", "create", "compose"], "pencil": ["edit", "compose"],
        "trash": ["delete", "remove"], "bin": ["delete", "remove"], "garbage": ["delete", "remove"],
        "magnifying": ["search"], "magnifier": ["search"], "house": ["home"],
        "people": ["members", "member list"], "person": ["profile", "account"],
        "dots": ["more", "options", "actions"], "ellipsis": ["more", "options"],
        "hamburger": ["menu"], "heart": ["like", "favorite"], "star": ["favorite", "bookmark"],
        "x": ["close", "dismiss"], "cross": ["close", "dismiss"], "speaker": ["volume", "mute"],
        "microphone": ["mute", "microphone"], "mic": ["mute", "microphone"], "camera": ["video", "camera"],
        "tray": ["inbox"], "envelope": ["mail", "inbox", "messages"], "paperclip": ["attach", "attachment"],
        "share": ["share", "export"], "refresh": ["reload", "refresh"],
    ]

    /// Each spoken icon word replaced by each label word it stands for ("question mark" → "help").
    static func alternatives(for words: [String]) -> [[String]] {
        var results: [[String]] = []
        for (i, word) in words.enumerated() {
            guard let options = synonyms[word] else { continue }
            var rest = words
            // "question mark", "three dots", "magnifying glass": drop the word that completes the icon.
            if i + 1 < rest.count, ["mark", "glass", "sign", "icon", "symbol", "arrow"].contains(rest[i + 1]) { rest.remove(at: i + 1) }
            if i > 0, ["three", "3"].contains(rest[i - 1]) { rest.remove(at: i - 1) }
            let index = rest.firstIndex(of: word) ?? i
            for option in options {
                var alternative = rest
                alternative.replaceSubrange(index...index, with: option.split(separator: " ").map(String.init))
                results.append(alternative.filter { !["arrow", "icon", "symbol", "sign"].contains($0) })
            }
        }
        return results.filter { !$0.isEmpty }
    }
}

/// "On the bottom left", "at the top", "in the right corner": a part of the window.
public struct Region: Equatable, Sendable {
    public enum Band: Equatable, Sendable { case low, middle, high }
    /// nil means "anywhere" on that axis.
    public let horizontal: Band?
    public let vertical: Band?

    /// Whether the element's centre falls in this part of the window (halves for top/bottom/left/
    /// right; the middle third for "middle"/"center").
    public func contains(_ frame: CGRect, in window: CGRect) -> Bool {
        guard window.width > 0, window.height > 0 else { return true }
        let u = (frame.midX - window.minX) / window.width, v = (frame.midY - window.minY) / window.height
        func fits(_ band: Band?, _ t: Double) -> Bool {
            switch band {
            case nil: true
            case .low: t <= 0.5
            case .high: t >= 0.5
            case .middle: t >= 1 / 3 && t <= 2 / 3
            }
        }
        return fits(horizontal, u) && fits(vertical, v)
    }

    /// 0 at the named corner or edge, up to ~1 across the window ("bottom left" → (0, 1)).
    public func distanceFromAnchor(_ frame: CGRect, in window: CGRect) -> Double {
        guard window.width > 0, window.height > 0 else { return 0 }
        let u = (frame.midX - window.minX) / window.width, v = (frame.midY - window.minY) / window.height
        func anchor(_ band: Band?) -> Double? {
            switch band {
            case nil: nil
            case .low: 0
            case .high: 1
            case .middle: 0.5
            }
        }
        let du = anchor(horizontal).map { abs(u - $0) } ?? 0
        let dv = anchor(vertical).map { abs(v - $0) } ?? 0
        return min(hypot(du, dv), 1)
    }

    /// Removes a trailing spatial phrase ("on the bottom left", "at the top", "in the right corner").
    static func strip(from words: [String]) -> ([String], Region?) {
        let spatial: [String: (h: Band?, v: Band?)] = [
            "left": (.low, nil), "right": (.high, nil), "top": (nil, .low), "upper": (nil, .low),
            "bottom": (nil, .high), "lower": (nil, .high), "middle": (.middle, .middle), "center": (.middle, .middle),
            "centre": (.middle, .middle),
        ]
        let glue: Set<String> = ["on", "at", "in", "the", "of", "corner", "side", "edge", "hand", "screen", "window", "near", "toward", "towards"]
        var end = words.count
        var h: Band?, v: Band?
        var sawSpatial = false
        while end > 0 {
            let word = words[end - 1]
            if let band = spatial[word] {
                sawSpatial = true
                if word == "middle" || word.hasPrefix("cent") {
                    if h == nil && v == nil { h = .middle; v = .middle }
                } else {
                    if let bh = band.h { h = bh }
                    if let bv = band.v { v = bv }
                }
            } else if !glue.contains(word) {
                break
            }
            end -= 1
        }
        // Only a phrase that actually named a direction, and left something to look for.
        guard sawSpatial, end > 0, end < words.count else { return (words, nil) }
        var kept = Array(words[..<end])
        while let last = kept.last, glue.contains(last), kept.count > 1 { kept.removeLast() }
        return (kept, Region(horizontal: h, vertical: v))
    }
}

/// Maps an utterance like "click on Paula Wehmeyer" or "follow Vision IA" to on-screen elements.
public enum ElementResolver {
    /// Below this, nothing on screen is a plausible match.
    public static let minimumScore = 0.7

    /// `window` (global coordinates) lets spatial phrases like "on the bottom left" count.
    public static func resolve(_ utterance: String, in elements: [ScreenElement], window: CGRect? = nil) -> [Resolution] {
        let raw = words(utterance)
        let literal = stripLeadingVerb(raw)
        let (spoken, strippedRegion) = Region.strip(from: raw)
        let full = spoken.filter { !descriptors.contains($0) }
        let stripped = stripLeadingVerb(full)
        let useLiteral = stripped.isEmpty || (literal != stripped && elements.contains { words($0.label) == literal })
        let target = useLiteral ? literal : stripped
        let region = useLiteral ? nil : strippedRegion
        guard !target.isEmpty else { return [] }
        let regionWeight: (ScreenElement) -> Double = { element in
            guard let region, let window else { return 1 }
            // Inside the named part of the window, nearer its corner/edge ranks higher, so among
            // equal matches "the D on the bottom left" is the leftmost, lowest one.
            guard region.contains(element.frame, in: window) else { return 0.8 }
            return 1 - 0.05 * region.distanceFromAnchor(element.frame, in: window)
        }
        let fullText = full.joined(separator: " ")
        let targetText = target.joined(separator: " ")
        // "the download button" for a button labelled "Update Ready!": the words people use for an
        // icon, tried in place of the spoken word at a small discount.
        let iconQueries = IconVocabulary.alternatives(for: target).map { $0.joined(separator: " ") }

        let labelled = elements.map { (element: $0, words: words($0.label)) }.filter { !$0.words.isEmpty && (!stripped.isEmpty || $0.words == literal) }
        var best: [Int: Resolution] = [:]
        func offer(_ r: Resolution) {
            if r.score > (best[r.element.id]?.score ?? 0) { best[r.element.id] = r }
        }

        // 1. The target names the element directly: "Profile", "what Manuel Neuer did in 2014".
        // A lone letter ("the purple D") names an avatar or icon by its initial: only small
        // elements whose label starts with it qualify.
        let initial = target.count == 1 && target[0].count == 1 ? target[0] : nil
        for (element, labelWords) in labelled {
            let label = labelWords.joined(separator: " ")
            if let initial {
                let small = max(element.frame.width, element.frame.height) <= 64
                if small, label.hasPrefix(initial) {
                    offer(Resolution(element: element, score: 0.8 * element.roleWeight * regionWeight(element), anchor: nil))
                }
                if iconQueries.isEmpty { continue }
            }
            var score = initial == nil ? FuzzyMatcher.score(targetText, label) : 0
            for query in iconQueries { score = max(score, FuzzyMatcher.score(query, label) * 0.9) }
            if target.count != full.count {
                // "Follow Vision IA" might also be a single button labelled "Follow @VisionIA".
                score = max(score, FuzzyMatcher.score(fullText, label) * 0.97)
            }
            score *= lengthFactor(query: target.count, label: labelWords.count)
            score *= element.roleWeight * regionWeight(element)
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
                        let score = min(actionScore, anchorScore) * proximity * regionWeight(action)
                        offer(Resolution(element: action, score: score, anchor: anchor))
                    }
                }
            }
        }

        return best.values
            .filter { $0.score >= minimumScore }
            .sorted { a, b in
                if a.score != b.score { return a.score > b.score }
                // Ties: prefer what's higher on screen, then further left (reading order).
                if a.element.frame.minY != b.element.frame.minY { return a.element.frame.minY < b.element.frame.minY }
                if a.element.frame.minX != b.element.frame.minX { return a.element.frame.minX < b.element.frame.minX }
                return a.element.id < b.element.id
            }
    }

    // MARK: - Helpers

    public static func words(_ text: String) -> [String] {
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
        ["move", "focus", "to"], ["focus", "on"], ["focus", "to"],
        ["click", "on"], ["tap", "on"], ["go", "to"], ["navigate", "to"], ["check", "out"], ["show", "me"],
        ["open", "up"], ["click"], ["tap"], ["press"], ["hit"], ["select"], ["open"], ["show"], ["view"],
        ["play"], ["watch"], ["choose"], ["pick"], ["visit"],
    ]
    /// Not "mercury": it's the app's name, but also part of names like "mercury chat".
    private static let fillers: Set<String> = ["please", "uh", "um", "okay", "ok", "hey", "now", "and", "so", "just", "the", "a", "an"]

    private static let functionWords: Set<String> = ["on", "to", "the", "a", "an", "it", "that", "this", "out", "up"]

    private static let genericNouns: Set<String> = [
        "link", "page", "post", "tweet", "video", "button", "article", "story", "result", "thread", "site", "website",
        "profile", "avatar", "icon", "item", "option", "entry", "account", "card", "tile", "badge", "image",
        "picture", "photo", "thumbnail", "row", "field", "box", "checkbox", "toggle", "label",
    ]

    /// Visual adjectives: true of the element, but never part of its accessibility label.
    static let descriptors: Set<String> = [
        "purple", "red", "blue", "green", "yellow", "orange", "pink", "gray", "grey", "black", "white", "brown",
        "little", "small", "big", "large", "tiny", "round", "circle", "square",
    ]

    /// Whether the utterance starts with a verb like "click", "open", "go to" (after fillers).
    public static func startsWithVerb(_ words: [String]) -> Bool {
        let words = Array(words.drop(while: { fillers.contains($0) }))
        return leadingVerbs.contains { words.starts(with: $0) }
    }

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
