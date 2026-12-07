import Foundation
import MercuryPluginKit
import Testing
@testable import MercuryCore

@Suite struct PluginKitTests {
    @Test func pluginCommandsSurviveEncoding() throws {
        let command = PluginCommand(action: "layout", arguments: ["tiles", "accordion"])
        let decoded = try JSONDecoder().decode(PluginCommand.self, from: JSONEncoder().encode(command))
        #expect(decoded == command)
        #expect(PluginCommand(action: "next").arguments.isEmpty)
    }
}

/// A scripted plugin that counts how often the core asks it.
final class FakePlugin: MercuryPlugin, @unchecked Sendable {
    let id: String
    let displayName: String
    let triggerWords: Set<String>
    let verbs: [String]
    private let claim: @Sendable (Utterance) -> PluginCommand?
    private(set) var parseCalls = 0

    init(_ id: String, triggers: Set<String>, verbs: [String] = [], claim: @escaping @Sendable (Utterance) -> PluginCommand?) {
        self.id = id
        displayName = id
        triggerWords = triggers
        self.verbs = verbs
        self.claim = claim
    }

    func parse(_ utterance: Utterance) -> PluginCommand? {
        parseCalls += 1
        return claim(utterance)
    }

    func perform(_ command: PluginCommand, host: any PluginHost) async -> PluginResult { .done(command.action) }
}

@Suite struct PluginParsingTests {
    private let frob = PluginCommand(action: "frob")

    @Test func claimsItsPhrase() {
        let plugin = FakePlugin("fake", triggers: ["frobnicate"]) { $0.words == ["frobnicate", "widgets"] ? PluginCommand(action: "frob") : nil }
        #expect(CommandParser.parse("Frobnicate the widgets.", plugins: [plugin]) == .plugin(id: "fake", frob))
    }

    @Test func notAskedWithoutATriggerWord() {
        let plugin = FakePlugin("fake", triggers: ["frobnicate"]) { _ in PluginCommand(action: "frob") }
        #expect(CommandParser.parse("scroll the sidebar", plugins: [plugin]) == .other("scroll the sidebar"))
        #expect(plugin.parseCalls == 0)
    }

    @Test func rawWordsKeepArticlesButDropLeadingFillers() {
        let plugin = FakePlugin("fake", triggers: ["frobnicate"]) { u in
            u.rawWords == ["frobnicate", "a"] && u.words == ["frobnicate"] ? PluginCommand(action: "frob") : nil
        }
        #expect(CommandParser.parse("Um, frobnicate a.", plugins: [plugin]) == .plugin(id: "fake", frob))
    }

    @Test func priorityDecidesConflicts() {
        let first = FakePlugin("first", triggers: ["frobnicate"]) { _ in PluginCommand(action: "frob") }
        let second = FakePlugin("second", triggers: ["frobnicate"]) { _ in PluginCommand(action: "other") }
        var conflict: (String, [String])?
        let command = CommandParser.parse("frobnicate", plugins: [first, second]) { conflict = ($0, $1) }
        #expect(command == .plugin(id: "first", frob))
        #expect(conflict?.0 == "frobnicate")
        #expect(conflict?.1 == ["first", "second"])
    }

    @Test func typedTextBypassesPlugins() {
        let plugin = FakePlugin("greedy", triggers: ["enter"]) { _ in PluginCommand(action: "claim") }
        #expect(CommandParser.parse("type hello and press enter", plugins: [plugin]) == .type("hello", pressEnter: true))
        #expect(plugin.parseCalls == 0)
    }

    @Test func exactQuitNames() {
        for (phrase, app, expected) in [("Quit zoom.us", "zoom.us", true), ("Quit The Unarchiver", "The Unarchiver", true),
                                        ("Quit Chrome", "Google Chrome", false), ("Close Chat", "ChatGPT", false)] {
            guard case .quitApp(let target) = CommandParser.parse(phrase, plugins: []) else {
                Issue.record("Expected quit command for \(phrase)")
                continue
            }
            #expect(CommandParser.matchesQuitTarget(target, appName: app) == expected)
        }
    }

    @Test func coreExactPhrasesWin() {
        let greedy = FakePlugin("greedy", triggers: ["stop"]) { _ in PluginCommand(action: "frob") }
        #expect(CommandParser.parse("Stop.", plugins: [greedy]) == .cancel)
        #expect(greedy.parseCalls == 0)
    }

    @Test func pluginsComeBeforeTheSwitchCatchAll() {
        let plugin = FakePlugin("fake", triggers: ["frobnicate"]) { _ in PluginCommand(action: "frob") }
        #expect(CommandParser.parse("switch to frobnicate mode", plugins: []) == .switchToApp("frobnicate mode"))
        #expect(CommandParser.parse("switch to frobnicate mode", plugins: [plugin]) == .plugin(id: "fake", frob))
    }

    @Test func pluginVerbsFixMishearings() {
        // Soundex: "zip" and "zap" are both Z100.
        let plugin = FakePlugin("fake", triggers: ["zap"], verbs: ["zap"]) { $0.words == ["zap", "left"] ? PluginCommand(action: "frob") : nil }
        #expect(CommandParser.parse("Zip left.", plugins: [plugin]) == .plugin(id: "fake", frob))
        #expect(CommandParser.parse("Zip left.", plugins: []) == .other("Zip left."))
    }

    @Test func anExactClaimBeatsACorrectedOne() {
        // "join" would claim the corrected "join left", but "joan" claims the words as spoken.
        let join = FakePlugin("join", triggers: ["join"], verbs: ["join"]) { $0.words.first == "join" ? PluginCommand(action: "join") : nil }
        let joan = FakePlugin("joan", triggers: ["joan"]) { _ in PluginCommand(action: "frob") }
        #expect(CommandParser.parse("Joan laughed.", plugins: [join, joan]) == .plugin(id: "joan", frob))
    }

    @Test func withoutPluginsNothingIsAPluginCommand() {
        #expect(CommandParser.parse("frobnicate the widgets", plugins: []) == .other("frobnicate the widgets"))
    }
}

/// Never finishes in time, and ignores cancellation like a stuck subprocess would.
struct HangingPlugin: MercuryPlugin {
    let id = "hang"
    let displayName = "Hanger"
    let triggerWords: Set<String> = []
    func parse(_ utterance: Utterance) -> PluginCommand? { nil }
    func perform(_ command: PluginCommand, host: any PluginHost) async -> PluginResult {
        let until = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < until { try? await Task.sleep(for: .milliseconds(20)) }
        return .done("late")
    }
}

struct QuietHost: PluginHost {
    func log(_ message: String) {}
    func logError(_ message: String) {}
}

@Suite struct PluginRunnerTests {
    @Test func returnsThePluginsResult() async {
        let plugin = FakePlugin("fake", triggers: []) { _ in nil }
        #expect(await PluginRunner.perform(plugin, PluginCommand(action: "frob"), host: QuietHost(), timeout: .seconds(5)) == .done("frob"))
    }

    @Test func aHungPluginTimesOut() async {
        let start = ContinuousClock.now
        let result = await PluginRunner.perform(HangingPlugin(), PluginCommand(action: "x"), host: QuietHost(), timeout: .milliseconds(100))
        #expect(result == .failed("Hanger didn't respond"))
        #expect(ContinuousClock.now - start < .seconds(1))
    }

    @Test func withTimeoutReturnsTheValue() async {
        #expect(await PluginRunner.withTimeout(.seconds(5)) { 42 } == 42)
    }

    @Test func withTimeoutGivesUpOnHungWork() async {
        let start = ContinuousClock.now
        let result: Int? = await PluginRunner.withTimeout(.milliseconds(100)) {
            // Ignores cancellation, like a stuck subprocess.
            let until = ContinuousClock.now + .seconds(2)
            while ContinuousClock.now < until { try? await Task.sleep(for: .milliseconds(20)) }
            return 42
        }
        #expect(result == nil)
        #expect(ContinuousClock.now - start < .seconds(1))
    }
}
