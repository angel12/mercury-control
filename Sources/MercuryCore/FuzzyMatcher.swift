/// Scores how well a spoken phrase matches a label (an app name now; on-screen elements in
/// Phase 3). Tolerant of transcription slips like "Vmeyer" for "Wehmeyer".
public enum FuzzyMatcher {
    /// 0 (no match) … 1 (exact, ignoring case and punctuation).
    public static func score(_ query: String, _ label: String) -> Double {
        let q = CommandParser.normalizedWords(query).joined(separator: " ")
        let l = CommandParser.normalizedWords(label).joined(separator: " ")
        guard !q.isEmpty, !l.isEmpty else { return 0 }
        if q == l { return 1 }

        // Whole-word containment: "terminal" in "terminal preview", "chrome" in "google chrome".
        let lWords = l.split(separator: " ").map(String.init)
        let qWords = q.split(separator: " ").map(String.init)
        if Set(qWords).isSubset(of: lWords) { return 0.92 }
        if l.hasPrefix(q) { return 0.88 }

        // Character-level similarity of the whole string, and of the best-aligned word window.
        var best = similarity(q, l)
        if lWords.count > qWords.count {
            for start in 0...(lWords.count - qWords.count) {
                let window = lWords[start..<(start + qWords.count)].joined(separator: " ")
                best = max(best, similarity(q, window) * 0.98)
            }
        }
        return best
    }

    /// The best-scoring label at or above `threshold`, if any.
    public static func bestMatch<T>(
        for query: String,
        in items: [T],
        label: (T) -> String,
        threshold: Double = 0.6
    ) -> (item: T, score: Double)? {
        var best: (item: T, score: Double)?
        for item in items {
            let s = score(query, label(item))
            if s >= threshold, s > (best?.score ?? 0) { best = (item, s) }
        }
        return best
    }

    /// 1 − normalised Levenshtein distance.
    static func similarity(_ a: String, _ b: String) -> Double {
        let a = Array(a), b = Array(b)
        let longest = max(a.count, b.count)
        guard longest > 0 else { return 1 }
        return 1 - Double(levenshtein(a, b)) / Double(longest)
    }

    static func levenshtein(_ a: [Character], _ b: [Character]) -> Int {
        if a.isEmpty { return b.count }
        if b.isEmpty { return a.count }
        var previous = Array(0...b.count)
        var current = Array(repeating: 0, count: b.count + 1)
        for i in 1...a.count {
            current[0] = i
            for j in 1...b.count {
                let cost = a[i - 1] == b[j - 1] ? 0 : 1
                current[j] = min(previous[j] + 1, current[j - 1] + 1, previous[j - 1] + cost)
            }
            swap(&previous, &current)
        }
        return previous[b.count]
    }
}
