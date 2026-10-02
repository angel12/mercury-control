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
        // Spacing differences: "vision ia" vs "VisionIA".
        if q.count >= 4, q.replacingOccurrences(of: " ", with: "") == l.replacingOccurrences(of: " ", with: "") { return 0.97 }
        // Typed-out start of a name ("term" → "Terminal"). Too loose for one or two letters.
        if q.count >= 3, l.hasPrefix(q) { return 0.88 }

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

    /// Sound-alike match for names the recogniser spells differently, e.g. "cloud" for
    /// "Claude". 0.8 when every query word sounds like the label's words in order, else 0.
    public static func phoneticScore(_ query: String, _ label: String) -> Double {
        let q = CommandParser.normalizedWords(query).map(soundex)
        let l = CommandParser.normalizedWords(label).map(soundex)
        guard !q.isEmpty, q.count <= l.count, !q.contains("") else { return 0 }
        for start in 0...(l.count - q.count) where Array(l[start..<(start + q.count)]) == q {
            return start == 0 && q.count == l.count ? 0.8 : 0.75
        }
        return 0
    }

    /// American Soundex: first letter plus three digits for the consonant sounds that follow.
    public static func soundex(_ word: String) -> String {
        let letters = Array(word.uppercased().filter(\.isLetter))
        guard let first = letters.first else { return "" }
        func code(_ c: Character) -> Character? {
            switch c {
            case "B", "F", "P", "V": "1"
            case "C", "G", "J", "K", "Q", "S", "X", "Z": "2"
            case "D", "T": "3"
            case "L": "4"
            case "M", "N": "5"
            case "R": "6"
            default: nil // vowels, H, W, Y
            }
        }
        var result = [first]
        var last = code(first)
        for c in letters.dropFirst() {
            let digit = code(c)
            if let digit, digit != last { result.append(digit) }
            if c != "H" && c != "W" { last = digit }
            if result.count == 4 { break }
        }
        while result.count < 4 { result.append("0") }
        return String(result)
    }

    /// The best-scoring label at or above `threshold`, if any.
    public static func bestMatch<T>(
        for query: String,
        in items: [T],
        label: (T) -> String,
        threshold: Double = 0.6,
        scoring: (String, String) -> Double = score
    ) -> (item: T, score: Double)? {
        var best: (item: T, score: Double)?
        for item in items {
            let s = scoring(query, label(item))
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
