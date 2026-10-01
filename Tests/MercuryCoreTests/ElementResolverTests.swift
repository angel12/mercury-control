import CoreGraphics
import Testing
@testable import MercuryCore

@Suite struct NumberNormalizerTests {
    private func n(_ text: String) -> String {
        NumberNormalizer.normalize(CommandParser.normalizedWords(text)).joined(separator: " ")
    }

    @Test func years() {
        #expect(n("what Manuel Neuer did in twenty fourteen") == "what manuel neuer did in 2014")
        #expect(n("nineteen ninety nine") == "1999")
        #expect(n("twenty twenty") == "2020")
    }

    @Test func amounts() {
        #expect(n("raises two hundred and twenty million") == "raises 220 million")
        #expect(n("three thousand five hundred") == "3500")
        #expect(n("twenty one pilots") == "21 pilots")
    }

    @Test func leavesOtherWordsAlone() {
        #expect(n("go to profile and follow") == "go to profile and follow")
        #expect(n("five") == "5")
    }
}

@Suite struct ElementResolverTests {
    private var nextID = 0
    private mutating func el(_ label: String, _ role: String = "AXLink", x: Double = 0, y: Double = 0, w: Double = 200, h: Double = 30) -> ScreenElement {
        nextID += 1
        return ScreenElement(id: nextID, role: role, label: label, frame: CGRect(x: x, y: y, width: w, height: h))
    }

    private func top(_ utterance: String, _ elements: [ScreenElement]) -> ScreenElement? {
        ElementResolver.resolve(utterance, in: elements).first?.element
    }

    // The demo's YouTube home page.
    @Test mutating func youtubeVideoTitleWithSpokenYear() {
        let target = el("What Manuel Neuer did in 2014 should be illegal", y: 600)
        let page = [
            el("Home", y: 150), el("Shorts", y: 180), target,
            el("WHY things are \"still\" not clicking under KLOPP!", y: 600),
            el("Axe and Chuck Take Prince Down | Billions | SHOWTIME", y: 360),
        ]
        #expect(top("Click what Manuel New did in twenty fourteen.", page) == target)
    }

    // The demo's X Explore page.
    @Test mutating func headlineWithSpokenAmount() {
        let target = el("General Intuition Raises $220 Million for Robotics AI Models", y: 460)
        let page = [
            el("Explore", y: 400), target,
            el("Angela Rayner Pledges to Cap and Scrap Ground Rents for Leaseholders", y: 490),
        ]
        #expect(top("Go to general intuition raises two hundred and twenty million.", page) == target)
    }

    @Test mutating func mistranscribedName() {
        let target = el("Paula Wehmeyer", y: 900)
        let page = [el("Pim de Witte", y: 700), target, el("Vincent Michel", y: 380)]
        #expect(top("Click on Paula Vmeyer.", page) == target)
    }

    @Test mutating func exactLabelBeatsLongTextContainingIt() {
        let target = el("Profile", y: 560)
        let page = [el("Explore", y: 400), target, el("Update your profile photo to get more followers", "AXStaticText", y: 300)]
        #expect(top("Go to Profile.", page) == target)
        #expect(top("Check out Explore.", page)?.label == "Explore")
    }

    // "Who to follow": several identical Follow buttons; pick the one on Vision IA's row.
    @Test mutating func actionButtonAnchoredToNearbyName() {
        let rows: [(String, Double)] = [("Stephen K. Murithi", 430), ("VISION IA", 470), ("Marton Sarkadi Nagy", 510)]
        var page: [ScreenElement] = []
        var expected: ScreenElement?
        for (name, y) in rows {
            page.append(el(name, x: 1400, y: y, w: 160))
            let follow = el("Follow", "AXButton", x: 1700, y: y, w: 70)
            page.append(follow)
            if name == "VISION IA" { expected = follow }
        }
        let result = ElementResolver.resolve("Follow Vision IA.", in: page).first
        #expect(result?.element == expected)
        #expect(result?.anchor?.label == "VISION IA")
    }

    @Test mutating func linkBeatsTheCellAndImageAroundIt() {
        let link = el("Lume: local macOS and Linux VMs on Apple Silicon", "AXLink", y: 715)
        let page = [
            el("Lume: local macOS and Linux VMs on Apple Silicon", "AXCell", y: 708),
            el("Lume: local macOS and Linux VMs on Apple Silicon", "AXImage", y: 715), link,
        ]
        #expect(top("Click on Lume", page) == link)
    }

    @Test mutating func shortWordDoesNotMatchASimilarWordInLongText() {
        // "explore" vs "export" is a 3-letter edit; not a match.
        let page = [el("Cua Bench: create tasks, evaluate agents, and export trajectories")]
        #expect(top("Check out Explore", page) == nil)
    }

    @Test mutating func spokenModelNumber() {
        let target = el("M5 Ultra vs 2 DGX Sparks… The Wait Before the First Word 20 minutes", y: 400)
        let page = [target, el("More actions", "AXButton", x: 600, y: 400, w: 30)]
        #expect(top("Click M five Ultra.", page) == target)
    }

    @Test mutating func verbWithNoTargetMatchesNothing() {
        let page = [el("Turn on notifications"), el("Go to top"), el("On this day")]
        #expect(ElementResolver.resolve("Click on.", in: page).isEmpty)
        #expect(ElementResolver.resolve("Go to", in: page).isEmpty)
    }

    @Test mutating func appNameInsideATargetIsKept() {
        // "mercury" used to be dropped as a wake-word filler, turning "mercury chat" into "chat".
        let target = el("mercurychat", "AXButton")
        let page = [el("Branch in new chat", "AXButton"), target]
        #expect(top("mercury chat", page) == target)
    }

    @Test mutating func nothingPlausibleReturnsEmpty() {
        let page = [el("Home"), el("Explore"), el("Notifications")]
        #expect(ElementResolver.resolve("order a pizza", in: page).isEmpty)
    }

    @Test func verbStripping() {
        #expect(ElementResolver.stripLeadingVerb(["click", "on", "paula"]) == ["paula"])
        #expect(ElementResolver.stripLeadingVerb(["check", "out", "explore"]) == ["explore"])
        #expect(ElementResolver.stripLeadingVerb(["go", "to", "the", "profile"]) == ["profile"])
        #expect(ElementResolver.stripLeadingVerb(["follow", "vision", "ia"]) == ["follow", "vision", "ia"])
        #expect(ElementResolver.stripLeadingVerb(["click"]) == [])
        #expect(ElementResolver.stripLeadingVerb(["click", "the", "sudo", "su", "post"]) == ["sudo", "su"])
        #expect(ElementResolver.stripLeadingVerb(["open", "the", "link"]) == ["link"])
    }
}
