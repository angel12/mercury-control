import Testing
@testable import MercuryCore

@Suite struct FuzzyMatcherTests {
    @Test func exactIgnoresCaseAndPunctuation() {
        #expect(FuzzyMatcher.score("safari", "Safari") == 1)
        #expect(FuzzyMatcher.score("vision ia", "Vision IA.") == 1)
    }

    @Test func wordContainment() {
        #expect(FuzzyMatcher.score("chrome", "Google Chrome") > 0.9)
        #expect(FuzzyMatcher.score("studio", "Visual Studio Code") > 0.9)
    }

    @Test func toleratesTranscriptionSlips() {
        // Parakeet heard "Vmeyer" in the demo; the label was "Wehmeyer".
        #expect(FuzzyMatcher.score("paula vmeyer", "Paula Wehmeyer") > 0.7)
        #expect(FuzzyMatcher.score("vmeyer", "paula wehmeyer") > 0.6)
    }

    @Test func unrelatedScoresLow() {
        #expect(FuzzyMatcher.score("terminal", "Photos") < 0.4)
        #expect(FuzzyMatcher.score("", "Photos") == 0)
    }

    @Test func bestMatchPicksTheClosestAboveThreshold() {
        let apps = ["Safari", "Terminal", "Messages", "Google Chrome"]
        #expect(FuzzyMatcher.bestMatch(for: "chrome", in: apps, label: { $0 })?.item == "Google Chrome")
        #expect(FuzzyMatcher.bestMatch(for: "termnal", in: apps, label: { $0 })?.item == "Terminal")
        #expect(FuzzyMatcher.bestMatch(for: "spotify", in: apps, label: { $0 }) == nil)
    }

    @Test func levenshtein() {
        #expect(FuzzyMatcher.levenshtein(Array("kitten"), Array("sitting")) == 3)
        #expect(FuzzyMatcher.levenshtein(Array(""), Array("abc")) == 3)
    }
}

@Suite struct FuzzyMatcherSessionTests {
    @Test func singleLetterIsNotAPrefixMatch() {
        // "Click M five Ultra" pressed "More actions" because "m" prefixed "more".
        #expect(FuzzyMatcher.score("m", "More actions") < 0.5)
        #expect(FuzzyMatcher.score("term", "Terminal") >= 0.88)
    }

    @Test func spacingInsensitive() {
        #expect(FuzzyMatcher.score("vision ia", "VisionIA") > 0.95)
    }

    @Test func soundAlikes() {
        #expect(FuzzyMatcher.soundex("Robert") == "R163")
        #expect(FuzzyMatcher.soundex("Claude") == FuzzyMatcher.soundex("cloud"))
        #expect(FuzzyMatcher.phoneticScore("cloud", "Claude") == 0.8)
        #expect(FuzzyMatcher.phoneticScore("safari", "Terminal") == 0)
    }
}
