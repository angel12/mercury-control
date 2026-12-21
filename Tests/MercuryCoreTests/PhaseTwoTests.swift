import MercuryCore
import Testing

@Suite struct PhaseTwoTests {
    @Test func capacity() {
        func advice(_ gb: UInt64, available: UInt64 = 60, disk: UInt64 = 100, arm: Bool = true) -> ModelCapacity.Recommendation {
            ModelCapacity.recommend(appleSilicon: arm, physical: gb << 30, available: available << 30, disk: disk << 30)
        }
        for memory: UInt64 in [8, 16, 32] { #expect(advice(memory) == .lowMemory) }
        #expect(advice(64) == .fits)
        #expect(advice(128) == .fits)
        #expect(advice(64, available: 28) == .busy)
        #expect(advice(64, disk: 20) == .lowDisk)
        #expect(advice(64, arm: false) == .unsupported)
    }

    @Test func capacityCreditsPartialAndInstalledWeights() {
        let required = ModelCapacity.qwenBytes
        for saved in [required / 2, required] {
            let free = required - saved + (4 << 30)
            #expect(ModelCapacity.recommend(appleSilicon: true, physical: 64 << 30, available: 50 << 30,
                                            disk: free, textBytesOnDisk: saved) == .fits)
            #expect(ModelCapacity.recommend(appleSilicon: true, physical: 64 << 30, available: 50 << 30,
                                            disk: free - 1, textBytesOnDisk: saved) == .lowDisk)
        }
    }

    @Test func keyboardEffects() {
        func decision(_ app: String, _ command: Command = .pressKey(.enter), secure: Bool = false,
                      button: String? = nil) -> KeyboardPolicy.Decision {
            KeyboardPolicy.decide(app: app, role: "AXTextArea", secure: secure, defaultButton: button, command: command)
        }
        #expect(decision("com.apple.TextEdit") == .allow)
        #expect(decision("com.apple.TextEdit", button: "Delete") == .confirm("Activate “Delete”"))
        #expect(decision("com.apple.MobileSMS") == .confirm("Send the current message"))
        #expect(decision("com.apple.MobileSMS", .type("hi", pressEnter: true)) == decision("com.apple.MobileSMS"))
        #expect(decision("com.apple.Terminal") == .confirm("Run the current command"))
        #expect(decision("other", secure: true) == .block)
        #expect(decision("com.apple.SecurityAgent") == .block)
        #expect(decision("unknown") != .allow)
        #expect(decision("com.apple.Safari", .closeTab) == .allow)
        #expect(decision("other", .closeTab) != .allow)
    }
}

extension PhaseTwoTests {
    @Test func typedNewlinesCannotBypassReturnPolicy() {
        for app in ["com.apple.Terminal", "com.apple.MobileSMS", "unknown", "com.apple.securityagent"] {
            #expect(KeyboardPolicy.decide(app: app, role: "AXTextArea", secure: false, defaultButton: nil,
                                          command: .type("text\n", pressEnter: false)) == .block)
        }
        #expect(KeyboardPolicy.decide(app: "com.apple.TextEdit", role: "AXTextArea", secure: false, defaultButton: nil,
                                      command: .type("\n", pressEnter: false)) == .allow)
        #expect(KeyboardPolicy.decide(app: "com.apple.TextEdit", role: "AXTextArea", secure: false, defaultButton: "",
                                      command: .pressKey(.enter)) != .allow)
    }
}

extension PhaseTwoTests {
    @Test func capacityThresholds() {
        let required = ModelCapacity.qwenBytes + 4_000_000_000
        let storage = ModelCapacity.qwenBytes + (4 << 30)
        let physical = ((required + 2) / 3) * 4
        func decision(_ ram: UInt64, _ free: UInt64, _ disk: UInt64) -> ModelCapacity.Recommendation {
            ModelCapacity.recommend(appleSilicon: true, physical: ram, available: free, disk: disk)
        }
        #expect(decision(48 << 30, required, storage) == .lowMemory)
        #expect(decision(physical - 1, required, storage) == .lowMemory)
        #expect(decision(physical, required, storage) == .fits)
        #expect(decision(physical, required - 1, storage) == .busy)
        #expect(decision(physical, required, storage - 1) == .lowDisk)
    }

    @Test func comparisonCountsAndPercentiles() {
        var score = ComparisonScore()
        score.record(.target(1), expected: .abstain, ms: 10)
        #expect(score.wrong == 1 && score.missed == 0)
        #expect(score.summary.contains("Median 10.0 ms, p95 10.0 ms"))
        score.record(.abstain, expected: .target(1), ms: 4)
        #expect(score.summary.contains("Median 7.0 ms, p95 10.0 ms"))
        #expect(score.missed == 1)
    }
}

extension PhaseTwoTests {
    @Test(arguments: [
        ("com.apple.TextEdit", nil, KeyboardPolicy.Decision.allow),
        ("com.apple.MobileSMS", nil, .confirm("Send the current message")),
        ("com.apple.Terminal", nil, .confirm("Run the current command")),
        ("com.apple.TextEdit", "Delete", .confirm("Activate “Delete”")),
        ("com.apple.SecurityAgent", "Allow", .block),
        ("com.apple.Passwords", nil, .block),
        ("com.apple.LocalAuthentication.UIAgent", "Allow", .block)
    ] as [(String, String?, KeyboardPolicy.Decision)])
    func equivalentActions(app: String, button: String?, expected: KeyboardPolicy.Decision) {
        for command in [Command.pressKey(.enter), .type("hello", pressEnter: true)] {
            #expect(KeyboardPolicy.decide(app: app, role: "AXTextArea", secure: false,
                                          defaultButton: button, command: command) == expected)
        }
        let target = ScreenElement(id: 1, role: button == nil ? "AXMenuItem" : "AXButton",
                                   label: button ?? "Return", frame: .zero)
        var activation = expected
        if button == nil, case .confirm(let effect) = expected {
            activation = .confirm("“Return” — \(effect)")
        }
        #expect(KeyboardPolicy.activation(app: app, role: "AXTextArea", secure: false, defaultButton: button,
                                          target: target, isDefault: button != nil, shortcut: nil,
                                          confirmRiskyClicks: false) == activation)
    }
}
