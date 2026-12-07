import CoreGraphics
import MercuryPluginKit
import Testing
@testable import MercuryCore

@Suite struct NumberNormalizerTests {
    @Test func preservesOverflowingRun() {
        let words = Array(repeating: "hundred", count: 10) + ["and", "one"]
        #expect(NumberNormalizer.normalize(words) == words)
    }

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

    @Test mutating func modifierOnlyQueriesRejectSimilarLabels() {
        for (query, wrong) in [("click black", "Back"), ("click top", "Stop"), ("click small", "Mall")] {
            #expect(ElementResolver.resolve(query, in: [el(wrong)]).isEmpty)
        }
    }

    @Test mutating func tiedElementsSortByID() {
        let first = el("Open"), second = el("Open")
        #expect(ElementResolver.resolve("click Open", in: [second, first]).map(\.element.id) == [first.id, second.id])
    }

    @Test mutating func preservesLiteralControlLabels() {
        for label in ["Top", "Center", "Small", "Large", "Black", "Back to top"] {
            let target = el(label)
            #expect(top("click " + label, [el("Back"), target]) == target)
        }
        #expect(top("click x", [el("Close")])?.label == "Close")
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

/// Hermes' sidebar: a row of profile avatars at the bottom left, exposed as checkboxes.
@Suite struct HermesAvatarTests {
    private let window = CGRect(x: 0, y: 40, width: 1600, height: 1000)

    private func avatar(_ id: Int, _ label: String, x: Double) -> ScreenElement {
        ScreenElement(id: id, role: "AXCheckBox", label: label, frame: CGRect(x: x, y: 1000, width: 22, height: 22))
    }

    private var page: [ScreenElement] {
        [
            avatar(1, "dalinar, 2 unread sessions", x: 60),
            avatar(2, "hoid", x: 85),
            avatar(3, "jasnah", x: 110),
            avatar(4, "shallan", x: 160),
            avatar(5, "dustbringer", x: 185),
            ScreenElement(id: 6, role: "AXButton", label: "Check Docker Compose updates", frame: CGRect(x: 40, y: 700, width: 260, height: 40)),
            ScreenElement(id: 7, role: "AXButton", label: "Deploy", frame: CGRect(x: 1500, y: 60, width: 30, height: 30)),
        ]
    }

    @Test func profileNameWithGenericNoun() {
        #expect(ElementResolver.resolve("Select the Dalinar profile.", in: page, window: window).first?.element.id == 1)
    }

    @Test func letterColourAndCorner() {
        let results = ElementResolver.resolve("Click on the purple D on the bottom left.", in: page, window: window)
        // Both D avatars qualify; the large "Docker" row and the top-right "Deploy" don't win.
        #expect(Set(results.prefix(2).map(\.element.id)) == [1, 5])
        #expect(results.first?.element.id == 1) // leftmost first among equals
        #expect(!results.prefix(2).contains { $0.element.id == 7 })
    }

    @Test func realHermesRowPicksTheLeftmostD() {
        // Positions from the live Hermes window: "default" sits 3 pt higher but further right.
        let window = CGRect(x: 0, y: 40, width: 1728, height: 1185)
        let row = [
            ScreenElement(id: 1, role: "AXCheckBox", label: "All profiles on this gateway", frame: CGRect(x: 15, y: 1203, width: 30, height: 30)),
            ScreenElement(id: 2, role: "AXCheckBox", label: "adolin, 4 unread sessions", frame: CGRect(x: 48, y: 1206, width: 21, height: 25)),
            ScreenElement(id: 3, role: "AXCheckBox", label: "dalinar, 2 unread sessions", frame: CGRect(x: 74, y: 1206, width: 25, height: 25)),
            ScreenElement(id: 4, role: "AXCheckBox", label: "dusk, 2 unread sessions", frame: CGRect(x: 224, y: 1206, width: 25, height: 25)),
            ScreenElement(id: 5, role: "AXCheckBox", label: "default · Hermes-XPS", frame: CGRect(x: 285, y: 1203, width: 30, height: 30)),
        ]
        #expect(ElementResolver.resolve("Click on the purple D on the bottom left.", in: row, window: window).first?.element.id == 3)
    }

    @Test func regionParsing() {
        let (kept, region) = Region.strip(from: ["purple", "d", "on", "the", "bottom", "left"])
        #expect(kept == ["purple", "d"])
        #expect(region == Region(horizontal: .low, vertical: .high))
        #expect(Region.strip(from: ["click", "the", "left", "arrow"]).1 == nil) // "left" isn't trailing
        #expect(Region.strip(from: ["top"]).1 == nil) // nothing left to look for
        let r = Region(horizontal: .low, vertical: .high)
        #expect(r.contains(CGRect(x: 60, y: 1000, width: 22, height: 22), in: window))
        #expect(!r.contains(CGRect(x: 1500, y: 60, width: 30, height: 30), in: window))
    }

    @Test func colourWordsAreIgnored() {
        let red = ScreenElement(id: 9, role: "AXButton", label: "Record", frame: CGRect(x: 100, y: 100, width: 80, height: 30))
        #expect(ElementResolver.resolve("click the red record button", in: [red]).first?.element == red)
    }
}
