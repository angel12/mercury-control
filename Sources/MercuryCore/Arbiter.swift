import CoreGraphics

/// Decides whether the fuzzy matcher's answer is good enough to act on, or whether a slower
/// decision model (Cua S1) should break the tie — and turns its probabilities back into a choice.
public enum Arbiter {
    public enum Verdict: Equatable, Sendable {
        case none
        /// Act on it without asking.
        case confident(Resolution)
        /// Ask the decision model to choose among these (best first).
        case ambiguous([Resolution])
    }

    /// A top score at or above this, with a clear gap, needs no second opinion.
    public static let confidentScore = 0.9
    public static let minimumGap = 0.06
    /// More than this and the prompt (and latency) grows without helping.
    public static let maxOptions = 8

    /// A short phrase with no verb ("Tyling", "1", "Vertical files") that only loosely matches
    /// something is usually a misheard command, not a request to click; act only on a close match.
    public static let verblessMinimumScore = 0.9

    public static func isLooseGuess(_ utterance: String, topScore: Double) -> Bool {
        let words = CommandParser.normalizedWords(utterance)
        return words.count <= 3 && !ElementResolver.startsWithVerb(words) && topScore < verblessMinimumScore
    }

    public static func judge(_ candidates: [Resolution], gaze: GazePoint? = nil) -> Verdict {
        let merged = mergeOverlapping(candidates)
        guard let top = merged.first else { return .none }
        let rivals = merged.dropFirst().filter { top.score - $0.score < minimumGap }
        if top.score >= confidentScore && rivals.isEmpty { return .confident(top) }

        let contenders = Array(merged.prefix(maxOptions))
        // Where the user is looking settles it when exactly one contender is near the gaze —
        // including rows of identical "Follow" buttons that no text model can tell apart.
        if let gaze, let looked = lookedAt(contenders, gaze: gaze) { return .confident(looked) }
        // Identical labels (a row of "Follow" buttons): nothing in the words can separate them,
        // so a text model can't either. That's a job for gaze; keep the reading-order pick.
        let labels = Set(contenders.map { $0.element.label.lowercased() })
        if contenders.count == 1 || labels.count == 1 { return .confident(top) }
        return .ambiguous(contenders)
    }

    /// The contender the gaze singles out: the nearest within 2× the gaze error, and clearly
    /// nearer (by half a radius) than the next one. Nil when gaze can't separate them.
    public static func lookedAt(_ contenders: [Resolution], gaze: GazePoint) -> Resolution? {
        let ranked = contenders
            .map { ($0, distance(from: gaze.point, to: $0.element.frame)) }
            .sorted { $0.1 < $1.1 }
        guard let nearest = ranked.first, nearest.1 <= gaze.radius * 2 else { return nil }
        if ranked.count > 1, ranked[1].1 - nearest.1 < gaze.radius * 0.5 { return nil }
        return nearest.0
    }

    /// Distance from a point to a rectangle (0 inside it).
    public static func distance(from point: CGPoint, to rect: CGRect) -> Double {
        let dx = max(rect.minX - point.x, 0, point.x - rect.maxX)
        let dy = max(rect.minY - point.y, 0, point.y - rect.maxY)
        return hypot(dx, dy)
    }

    /// "Click this": the clickable element nearest the gaze, within 2× its error radius.
    public static func elementAtGaze(_ elements: [ScreenElement], gaze: GazePoint) -> ScreenElement? {
        elements.filter(\.isActionable)
            .map { ($0, distance(from: gaze.point, to: $0.frame)) }
            .filter { $0.1 <= gaze.radius * 2 }
            // Prefer the element containing the point, then the nearest; among equals the smallest
            // (a button inside a row beats the row).
            .min { a, b in
                if a.1 != b.1 { return a.1 < b.1 }
                return a.0.frame.width * a.0.frame.height < b.0.frame.width * b.0.frame.height
            }?.0
    }

    /// A link and the text inside it are one target: keep the better-scoring of any pair whose
    /// frames mostly overlap.
    /// The clickable one wins the element; the pair keeps the better score.
    public static func mergeOverlapping(_ candidates: [Resolution]) -> [Resolution] {
        var kept: [Resolution] = []
        for candidate in candidates {
            let frame = candidate.element.frame
            let duplicate = kept.firstIndex { existing in
                let other = existing.element.frame
                let overlap = frame.intersection(other)
                guard !overlap.isNull else { return false }
                let smaller = min(frame.width * frame.height, other.width * other.height)
                return smaller > 0 && overlap.width * overlap.height / smaller > 0.7
            }
            guard let index = duplicate else {
                kept.append(candidate)
                continue
            }
            if candidate.element.isActionable && !kept[index].element.isActionable {
                kept[index] = Resolution(element: candidate.element, score: kept[index].score, anchor: candidate.anchor)
            }
        }
        return kept
    }

    // MARK: - Talking to the decision model

    public struct Option: Equatable, Sendable, Codable {
        public let id: String
        public let role: String
        public let label: String
        public let action: String
    }

    public struct Request: Equatable, Sendable, Codable {
        public let goal: String
        public let app: String
        public let axTree: String
        public let options: [Option]
    }

    public static let abstainID = "none"

    /// Options are the contenders (with their nearest text, which is often what tells two
    /// candidates apart) plus "None of these", so the model can decline instead of guessing.
    public static func request(
        goal: String, app: String, contenders: [Resolution], screen: [ScreenElement]
    ) -> Request {
        var options = contenders.map { candidate in
            let element = candidate.element
            var label = clip(element.label, 80)
            if let near = nearestText(to: element, in: screen) { label += " (next to \"\(clip(near.label, 40))\")" }
            return Option(id: String(element.id), role: element.role, label: label, action: "click")
        }
        options.append(Option(id: abstainID, role: "Decision", label: "None of these match the goal", action: "skip"))

        // Only the neighbourhood of the contenders, in reading order: enough context to tell them
        // apart without paying to prefill the whole page.
        let nearby = screen.filter { element in
            contenders.contains { abs($0.element.frame.midY - element.frame.midY) < 120 }
        }
        .sorted { ($0.frame.minY, $0.frame.minX) < ($1.frame.minY, $1.frame.minX) }
        .prefix(15)
        let lines = ["Accessibility tree (elements near the candidates, top to bottom):"]
            + nearby.map { "- \($0.role) \"\(clip($0.label, 60))\"" }
        return Request(goal: goal, app: app, axTree: lines.joined(separator: "\n"), options: options)
    }

    public enum Choice: Equatable, Sendable {
        case element(id: Int, probability: Double)
        /// The model's best answer is "none of these": don't act.
        case abstain
        /// No option stood out: defer to the matcher's pick.
        case unsure
    }

    /// S1's real picks scored 0.79–0.87; asked to "open my shopping cart" among Home/Explore/
    /// Notifications it still gave "Home" 0.54, so a weak lean isn't trusted on its own.
    public static let minimumProbability = 0.65

    public static func choice(from probabilities: [String: Double]) -> Choice {
        guard let (id, p) = probabilities.max(by: { $0.value == $1.value ? $0.key < $1.key : $0.value < $1.value }) else { return .unsure }
        if id == abstainID { return p >= 0.5 ? .abstain : .unsure }
        guard p >= minimumProbability, let elementID = Int(id) else { return .unsure }
        return .element(id: elementID, probability: p)
    }

    /// Prompt length is what S1's latency scales with; long post bodies and tab titles add
    /// tokens, not signal.
    private static func clip(_ text: String, _ limit: Int) -> String {
        text.count > limit ? String(text.prefix(limit - 1)) + "…" : text
    }

    private static func nearestText(to element: ScreenElement, in screen: [ScreenElement]) -> ScreenElement? {
        screen
            .filter { $0.id != element.id && $0.role == "AXStaticText" && $0.label != element.label
                && abs($0.frame.midY - element.frame.midY) < 40
                && !$0.frame.intersects(element.frame) }
            .min { abs($0.frame.midX - element.frame.midX) < abs($1.frame.midX - element.frame.midX) }
    }
}
