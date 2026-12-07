/// Turns spoken numbers into digits so they can match on-screen text: Parakeet writes
/// "twenty fourteen" and "two hundred and twenty million" where the page says "2014" and "$220 Million".
public enum NumberNormalizer {
    public static func normalize(_ words: [String]) -> [String] {
        var output: [String] = []
        var run: [String] = []

        func flush() {
            output.append(contentsOf: convert(run))
            run = []
        }

        for (i, word) in words.enumerated() {
            if isNumberWord(word) {
                run.append(word)
            } else if word == "and", !run.isEmpty, i + 1 < words.count, isNumberWord(words[i + 1]) {
                run.append(word) // Preserve the original phrase if conversion overflows.
            } else {
                flush()
                output.append(word)
            }
        }
        flush()
        return output
    }

    private static let small: [String: Int] = [
        "zero": 0, "one": 1, "two": 2, "three": 3, "four": 4, "five": 5, "six": 6, "seven": 7, "eight": 8,
        "nine": 9, "ten": 10, "eleven": 11, "twelve": 12, "thirteen": 13, "fourteen": 14, "fifteen": 15,
        "sixteen": 16, "seventeen": 17, "eighteen": 18, "nineteen": 19,
    ]
    private static let tens: [String: Int] = [
        "twenty": 20, "thirty": 30, "forty": 40, "fifty": 50, "sixty": 60, "seventy": 70, "eighty": 80, "ninety": 90,
    ]
    private static let scales: [String: Int] = ["hundred": 100, "thousand": 1000]

    private static func isNumberWord(_ word: String) -> Bool {
        small[word] != nil || tens[word] != nil || scales[word] != nil
    }

    private static func convert(_ run: [String]) -> [String] {
        guard !run.isEmpty else { return [] }

        if run.contains(where: { scales[$0] != nil }) {
            var total = 0, current = 0
            for word in run {
                if let v = small[word] ?? tens[word] {
                    let sum = current.addingReportingOverflow(v)
                    guard !sum.overflow else { return run }
                    current = sum.partialValue
                } else if word == "hundred" {
                    let product = max(current, 1).multipliedReportingOverflow(by: 100)
                    guard !product.overflow else { return run }
                    current = product.partialValue
                } else if word == "thousand" {
                    let product = max(current, 1).multipliedReportingOverflow(by: 1000)
                    guard !product.overflow else { return run }
                    let sum = total.addingReportingOverflow(product.partialValue)
                    guard !sum.overflow else { return run }
                    total = sum.partialValue
                    current = 0
                }
            }
            let sum = total.addingReportingOverflow(current)
            return sum.overflow ? run : [String(sum.partialValue)]
        }

        // No scale words: split into groups like "twenty one" | "fourteen" | "five".
        let run = run.filter { $0 != "and" }
        var groups: [Int] = []
        var i = 0
        while i < run.count {
            if let t = tens[run[i]] {
                if i + 1 < run.count, let u = small[run[i + 1]], (1...9).contains(u) {
                    groups.append(t + u)
                    i += 2
                    continue
                }
                groups.append(t)
            } else if let s = small[run[i]] {
                groups.append(s)
            }
            i += 1
        }
        // Years are spoken in pairs: "twenty fourteen", "nineteen ninety nine".
        if groups.count == 2, (10...99).contains(groups[0]), (10...99).contains(groups[1]) {
            return [String(groups[0] * 100 + groups[1])]
        }
        return groups.map(String.init)
    }
}
