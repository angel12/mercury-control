import MercuryPluginKit

/// Spoken AeroSpace workspace names: digits ("three", "10") and letters, however the recogniser
/// spells them ("C", "see", "sea", "charlie").
public enum WorkspaceName {
    /// The workspace named by `words` (the words after "workspace"), uppercased, or nil.
    public static func parse(_ words: [String]) -> String? {
        let words = words.filter { !["number", "the", "letter"].contains($0) }
        guard !words.isEmpty else { return nil }
        let joined = words.joined(separator: " ")
        if let letter = letterNames[joined] { return letter }
        // "double you" spoken as two words, "w"; NATO; plain letters.
        if words.count == 1 {
            let w = words[0]
            if w.count == 1, let c = w.first, c.isLetter { return w.uppercased() }
            if let letter = letterNames[w] { return letter }
            // Sound-alike numbers, safe here because they follow "workspace".
            if let number = ["to": "2", "too": "2", "tu": "2", "won": "1", "for": "4", "fore": "4", "ate": "8"][w] { return number }
        }
        let numbers = NumberNormalizer.normalize(words)
        if numbers.count == 1, let n = Int(numbers[0]), n >= 0 { return String(n) }
        return nil
    }

    static let letterNames: [String: String] = {
        var table: [String: String] = [:]
        let spoken: [(String, [String])] = [
            ("A", ["ay", "eh", "alpha", "alfa"]), ("B", ["bee", "be", "bravo"]), ("C", ["see", "sea", "cee", "charlie"]),
            ("D", ["dee", "delta"]), ("E", ["ee", "echo"]), ("F", ["ef", "eff", "foxtrot"]), ("G", ["gee", "golf"]),
            ("H", ["aitch", "hotel"]), ("I", ["eye", "india"]), ("J", ["jay", "juliet", "juliett"]), ("K", ["kay", "kilo"]),
            ("L", ["el", "ell", "lima"]), ("M", ["em", "mike"]), ("N", ["en", "november"]), ("O", ["oh", "owe", "oscar"]),
            ("P", ["pee", "pea", "papa"]), ("Q", ["cue", "queue", "quebec"]), ("R", ["are", "ar", "romeo"]),
            ("S", ["ess", "es", "sierra"]), ("T", ["tee", "tea", "tango"]), ("U", ["you", "yoo", "uniform"]),
            ("V", ["vee", "victor"]), ("W", ["double you", "double u", "whiskey", "whisky"]), ("X", ["ex", "x-ray", "xray"]),
            ("Y", ["why", "wye", "yankee"]), ("Z", ["zed", "zee", "zulu"]),
        ]
        for (letter, names) in spoken { for name in names { table[name] = letter } }
        return table
    }()
}
