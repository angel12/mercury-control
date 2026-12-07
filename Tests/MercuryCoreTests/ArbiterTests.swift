import CoreGraphics
import Testing
@testable import MercuryCore

@Suite struct ArbiterTests {
    private func element(_ id: Int, _ label: String, role: String = "AXLink", y: Double = 0, x: Double = 0, w: Double = 200) -> ScreenElement {
        ScreenElement(id: id, role: role, label: label, frame: CGRect(x: x, y: y, width: w, height: 30))
    }

    private func resolution(_ e: ScreenElement, _ score: Double) -> Resolution {
        Resolution(element: e, score: score, anchor: nil)
    }

    @Test func mergedPairKeepsTheClickableElement() {
        let text = resolution(element(1, "Mia", role: "AXStaticText", y: 675, x: 615, w: 27), 0.92)
        let link = resolution(element(2, "Mia Verified account", y: 674, x: 615, w: 47), 0.90)
        let merged = Arbiter.mergeOverlapping([text, link])
        #expect(merged.count == 1)
        #expect(merged.first?.element == link.element)
        #expect(merged.first?.score == 0.92)
    }

    @Test func clearWinnerIsConfident() {
        let profile = resolution(element(1, "Profile", y: 500), 1.0)
        let text = resolution(element(2, "Update your profile", role: "AXStaticText", y: 300), 0.81)
        #expect(Arbiter.judge([profile, text]) == .confident(profile))
    }

    @Test func linkAndItsOwnTextAreOneTarget() {
        let link = resolution(element(1, "Contributing", y: 161, x: 415, w: 126), 1.0)
        let text = resolution(element(2, "Contributing", role: "AXStaticText", y: 168, x: 449, w: 82), 0.92)
        #expect(Arbiter.mergeOverlapping([link, text]) == [link])
        #expect(Arbiter.judge([link, text]) == .confident(link))
    }

    @Test func closeScoresWithDifferentLabelsAreAmbiguous() {
        let a = resolution(element(1, "M5 Ultra vs 2 DGX Sparks", y: 400), 0.81)
        let b = resolution(element(2, "M5 Max review", y: 700), 0.78)
        #expect(Arbiter.judge([a, b]) == .ambiguous([a, b]))
    }

    @Test func lowLoneScoreIsStillActedOn() {
        // One plausible candidate: no rival to choose between.
        let only = resolution(element(1, "Lume: local macOS and Linux VMs"), 0.83)
        #expect(Arbiter.judge([only]) == .confident(only))
    }

    @Test func shortVerblessLooseMatchesAreNotClicked() {
        #expect(Arbiter.isLooseGuess("1", topScore: 0.78))
        #expect(Arbiter.isLooseGuess("Tyling", topScore: 0.74))
        #expect(Arbiter.isLooseGuess("Vertical files.", topScore: 0.85))
        // Close matches, explicit verbs, and long descriptions still act.
        #expect(!Arbiter.isLooseGuess("Profile", topScore: 1.0))
        #expect(!Arbiter.isLooseGuess("Click on Paula Vmeyer", topScore: 0.8))
        #expect(!Arbiter.isLooseGuess("go to General Intuition raises $220 million", topScore: 0.8))
        #expect(!Arbiter.isLooseGuess("what Manuel Neuer did in 2014", topScore: 0.8))
    }

    @Test func identicalLabelsSkipTheModel() {
        let follows = (0..<3).map { resolution(element($0, "Follow", role: "AXButton", y: Double(430 + 40 * $0)), 0.85) }
        #expect(Arbiter.judge(follows) == .confident(follows[0]))
    }

    @Test func requestOffersAbstainAndNearbyText() {
        let follow = element(1, "Follow", role: "AXButton", y: 470, x: 1700, w: 70)
        let name = element(2, "VISION IA", role: "AXStaticText", y: 470, x: 1400, w: 160)
        let far = element(3, "Terms of Service", role: "AXStaticText", y: 1400)
        let request = Arbiter.request(
            goal: "Follow Vision IA", app: "Safari",
            contenders: [resolution(follow, 0.8)], screen: [follow, name, far]
        )
        #expect(request.options.first?.label == "Follow (next to \"VISION IA\")")
        #expect(request.options.last?.id == Arbiter.abstainID)
        #expect(request.axTree.contains("VISION IA"))
        #expect(!request.axTree.contains("Terms of Service"))
    }

    @Test func choiceNeedsAClearPick() {
        #expect(Arbiter.choice(from: ["1": 0.8, "2": 0.15, "none": 0.05]) == .element(id: 1, probability: 0.8))
        // A weak lean defers to the matcher (measured: "Click on Mia" → right link at only 0.55).
        #expect(Arbiter.choice(from: ["1": 0.55, "2": 0.27, "none": 0.18]) == .unsure)
        // Only an outright "none of these" stops the command.
        #expect(Arbiter.choice(from: ["1": 0.1, "none": 0.9]) == .abstain)
        #expect(Arbiter.choice(from: ["1": 0.3, "none": 0.4, "2": 0.3]) == .unsure)
        #expect(Arbiter.choice(from: [:]) == .unsure)
    }
}

@Test func abstainsOnTiedNone() {
    #expect(Arbiter.choice(from: ["none": 0.5, "12": 0.5]) == .abstain)
}
