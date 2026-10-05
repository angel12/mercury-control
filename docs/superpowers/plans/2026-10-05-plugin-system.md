# Plugin System Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Move all AeroSpace-specific code out of MercuryCore and the app into a compile-time `AeroSpacePlugin` target behind a small `MercuryPluginKit` SDK.

**Architecture:** A dependency-free `MercuryPluginKit` target defines `MercuryPlugin` (parse + perform + optional `WindowProvider`) and plain value types. `CommandParser` asks plugins after core exact phrases and dictation, before core catch-alls, and returns `Command.plugin(id:, PluginCommand)`. The app runs plugin commands through a timeout-guarded `PluginRunner` and lists plugins in `BuiltInPlugins.swift`.

**Tech Stack:** Swift 6 (tools 6.0), SwiftPM, macOS 15, Swift Testing (`import Testing`).

**Spec:** `docs/superpowers/specs/2026-10-05-plugin-system-design.md`

## Global Constraints

- A plugin target depends on `MercuryPluginKit` **only** — never `MercuryCore` or `MercuryControl`.
- `MercuryPluginKit` has no dependencies.
- `CommandParser.parse(_:plugins:onConflict:)` has **no default** for `plugins`.
- `plugin.parse` is synchronous and pure; all I/O is in `perform` / `WindowProvider`.
- Plugin `perform` timeout: 5 seconds → `.failed("<displayName> didn't respond")`.
- Done means: `grep -ri aerospace Sources/MercuryCore Sources/MercuryControl` matches only `Sources/MercuryControl/BuiltInPlugins.swift`; `swift test` passes; `scripts/build-app.sh` builds.
- Baseline before starting: `swift test` → 120 tests in 29 suites pass.
- Match the surrounding style: `///` doc comments on types and non-obvious members, short `//` comments explaining *why*, no banner comments beyond the existing `// MARK: -` use.
- Commit message trailer: `Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>`

## File map

| File | Responsibility |
|---|---|
| `Sources/MercuryPluginKit/MercuryPlugin.swift` (new) | `MercuryPlugin`, `PluginHost`, `Utterance`, `PluginCommand`, `PluginResult` |
| `Sources/MercuryPluginKit/WindowProvider.swift` (new) | `WindowProvider`, `PluginWindow` |
| `Sources/MercuryPluginKit/NumberNormalizer.swift` (moved from MercuryCore) | spoken numbers → digits |
| `Sources/MercuryPluginKit/README.md` (new) | "writing a plugin" note |
| `Sources/MercuryCore/Command.swift` | `.plugin` case, plugin parse step; AeroSpace parsers removed |
| `Sources/MercuryCore/PluginRunner.swift` (new) | timeout-guarded `perform` |
| `Sources/MercuryCore/WindowCycle.swift` | `String` ids, numeric-aware ordering |
| `Sources/MercuryCore/Workspace.swift` | deleted (moves to plugin) |
| `Sources/Plugins/AeroSpace/AeroSpacePlugin.swift` (new) | the `MercuryPlugin` conformance |
| `Sources/Plugins/AeroSpace/AeroCommand.swift` (new) | typed commands ↔ `PluginCommand` |
| `Sources/Plugins/AeroSpace/AeroSpaceParser.swift` (new) | the four moved parsers + "back and forth" |
| `Sources/Plugins/AeroSpace/WorkspaceName.swift` (moved) | spoken workspace names |
| `Sources/Plugins/AeroSpace/AeroSpaceCLI.swift` (new) | `AeroSpaceCLI` protocol + `Process` runner |
| `Sources/Plugins/AeroSpace/AeroSpaceActions.swift` (new) | `perform` logic (was `performWorkspace`) |
| `Sources/Plugins/AeroSpace/AeroSpaceWindowProvider.swift` (new) | `WindowProvider` over the CLI |
| `Sources/MercuryControl/BuiltInPlugins.swift` (new) | the compiled-in plugin list |
| `Sources/MercuryControl/AppPluginHost.swift` (new) | `PluginHost` backed by `Log` |
| `Sources/MercuryControl/AppModel.swift` | `.plugin` dispatch; provider-generic window code |
| `Sources/MercuryControl/WindowDirectory.swift` | provider-generic; AeroSpace code removed |
| `Tests/MercuryCoreTests/PluginParsingTests.swift` (new) | plugin rules with fake plugins; `PluginRunner` |
| `Tests/AeroSpacePluginTests/*.swift` (new) | moved parser tests, perform, window listing |
| `Package.swift` | new targets |

---

### Task 1: MercuryPluginKit SDK

**Files:**
- Create: `Sources/MercuryPluginKit/MercuryPlugin.swift`, `Sources/MercuryPluginKit/WindowProvider.swift`
- Move: `Sources/MercuryCore/NumberNormalizer.swift` → `Sources/MercuryPluginKit/NumberNormalizer.swift`
- Modify: `Package.swift`, `Sources/MercuryCore/ElementResolver.swift:1`, `Sources/MercuryCore/Workspace.swift:1`, `Tests/MercuryCoreTests/ElementResolverTests.swift:1-3`
- Test: `Tests/MercuryCoreTests/PluginParsingTests.swift`

**Interfaces:**
- Produces (all `public`, in module `MercuryPluginKit`):
  - `protocol MercuryPlugin: Sendable { var id: String; var displayName: String; var triggerWords: Set<String>; var verbs: [String]; func parse(_: Utterance) -> PluginCommand?; func perform(_: PluginCommand, host: any PluginHost) async -> PluginResult; var windowProvider: (any WindowProvider)? }` with extension defaults `verbs = []`, `windowProvider = nil`
  - `protocol PluginHost: Sendable { func log(_: String); func logError(_: String) }`
  - `struct Utterance: Sendable { transcript: String; rawWords: [String]; words: [String]; init(transcript:rawWords:words:) }`
  - `struct PluginCommand: Equatable, Sendable, Codable { action: String; arguments: [String]; init(action:arguments: = []) }`
  - `enum PluginResult: Equatable, Sendable { case done(String), refused(String), failed(String) }`
  - `protocol WindowProvider: Sendable { func windows() async -> [PluginWindow]?; func focus(windowID: String) async -> Bool; func focusedWindowID() async -> String?; func focusedSpace() async -> String? }`
  - `struct PluginWindow: Equatable, Sendable { id: String; app: String; pid: Int32; title: String; space: String?; init(...) }`
  - `enum NumberNormalizer` (unchanged API, now in this module)

- [ ] **Step 1: Write the failing test**

Create `Tests/MercuryCoreTests/PluginParsingTests.swift`:

```swift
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
```

- [ ] **Step 2: Run test to verify it fails**

Run: `swift test --filter PluginKitTests`
Expected: build error — `no such module 'MercuryPluginKit'`.

- [ ] **Step 3: Add the target and dependencies in `Package.swift`**

Replace the `targets:` array with:

```swift
    targets: [
        // The plugin SDK: the only module a plugin may import. No dependencies, so it can later
        // ship as the one shared framework that runtime-loaded plugin bundles link against.
        .target(name: "MercuryPluginKit"),
        // Pure, testable logic: status state machine, command parsing and matching.
        .target(name: "MercuryCore", dependencies: ["MercuryPluginKit"]),
        // The menu-bar app: overlay, permissions, hotkey, audio, accessibility.
        .executableTarget(
            name: "MercuryControl",
            dependencies: [
                "MercuryCore",
                "MercuryPluginKit",
                .product(name: "FluidAudio", package: "FluidAudio"),
            ]
        ),
        .testTarget(
            name: "MercuryCoreTests",
            dependencies: ["MercuryCore", "MercuryPluginKit"]
        ),
    ]
```

- [ ] **Step 4: Write `Sources/MercuryPluginKit/MercuryPlugin.swift`**

```swift
/// Adds voice commands (and optionally cross-workspace window access) to Mercury Control.
/// A plugin may import only MercuryPluginKit — never MercuryCore or the app.
public protocol MercuryPlugin: Sendable {
    /// Stable identifier, e.g. "aerospace": priority order, logs and settings key.
    var id: String { get }
    var displayName: String { get }
    /// The core asks this plugin to parse only when the phrase contains one of these words.
    var triggerWords: Set<String> { get }
    /// First-word verbs for the core's mishearing fixer ("Joan laughed" → "join left").
    var verbs: [String] { get }
    /// Synchronous and pure — no I/O. nil when the phrase isn't this plugin's.
    func parse(_ utterance: Utterance) -> PluginCommand?
    /// Does the work; may be slow. The host shows the result and owns status and latency.
    func perform(_ command: PluginCommand, host: any PluginHost) async -> PluginResult
    /// Windows on every workspace, for "switch to the X window", "another Safari" and agents.
    var windowProvider: (any WindowProvider)? { get }
}

extension MercuryPlugin {
    public var verbs: [String] { [] }
    public var windowProvider: (any WindowProvider)? { nil }
}

/// What the app offers a plugin while it performs. Kept small: easy to grow, hard to shrink.
public protocol PluginHost: Sendable {
    func log(_ message: String)
    func logError(_ message: String)
}

/// One spoken phrase, prepared once by the core for every plugin.
public struct Utterance: Sendable {
    public let transcript: String
    /// Lowercased, punctuation removed, leading fillers ("um", "please", "mercury") dropped.
    /// Articles and trailing words are kept: "workspace a" needs its "a", "double you" its "you".
    public let rawWords: [String]
    /// The core's view: fillers, "can you" and articles removed ("close this tab" → close, tab).
    public let words: [String]

    public init(transcript: String, rawWords: [String], words: [String]) {
        self.transcript = transcript
        self.rawWords = rawWords
        self.words = words
    }
}

/// A plugin's parsed command. Plain strings, so it can be logged, compared and later cross a
/// dynamic-library or process boundary; plugins convert it to their own typed enum.
public struct PluginCommand: Equatable, Sendable, Codable {
    public let action: String
    public let arguments: [String]

    public init(action: String, arguments: [String] = []) {
        self.action = action
        self.arguments = arguments
    }
}

public enum PluginResult: Equatable, Sendable {
    /// Done; the text is shown as the result.
    case done(String)
    /// Nothing was attempted ("No workspace Q"): shown, but not an error.
    case refused(String)
    /// Attempted and failed.
    case failed(String)
}
```

- [ ] **Step 5: Write `Sources/MercuryPluginKit/WindowProvider.swift`**

```swift
/// A window as a plugin sees it: plain values only (no Accessibility handles), so it can cross
/// a plugin boundary. The core still raises and un-minimises through Accessibility.
public struct PluginWindow: Equatable, Sendable {
    /// Opaque to the core; the provider's own handle (AeroSpace: its window-id).
    public let id: String
    public let app: String
    public let pid: Int32
    public let title: String
    /// Workspace or space name, if the provider has them.
    public let space: String?

    public init(id: String, app: String, pid: Int32, title: String, space: String?) {
        self.id = id
        self.app = app
        self.pid = pid
        self.title = title
        self.space = space
    }
}

/// Reach beyond the current workspace, which Accessibility alone can't see.
public protocol WindowProvider: Sendable {
    /// Every window, including other workspaces. nil = unusable right now (Accessibility fallback).
    func windows() async -> [PluginWindow]?
    /// Focuses the window, switching workspace if needed. false = couldn't (Accessibility fallback).
    func focus(windowID: String) async -> Bool
    func focusedWindowID() async -> String?
    func focusedSpace() async -> String?
}
```

- [ ] **Step 6: Move `NumberNormalizer` and fix imports**

```bash
git mv Sources/MercuryCore/NumberNormalizer.swift Sources/MercuryPluginKit/NumberNormalizer.swift
```

Add `import MercuryPluginKit` as a new line after the existing first import in:
- `Sources/MercuryCore/ElementResolver.swift` (after `import CoreGraphics`)
- `Sources/MercuryCore/Workspace.swift` (it has no imports: add `import MercuryPluginKit` + blank line at top)
- `Tests/MercuryCoreTests/ElementResolverTests.swift` (after `import CoreGraphics`)

- [ ] **Step 7: Run all tests**

Run: `swift test 2>&1 | tail -3`
Expected: `Test run with 121 tests in 30 suites passed`.

- [ ] **Step 8: Commit**

```bash
git add Package.swift Sources/MercuryPluginKit Sources/MercuryCore Tests/MercuryCoreTests
git commit -m "MercuryPluginKit: the plugin SDK; NumberNormalizer moves into it

Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>"
```

---

### Task 2: Plugins in the command parser

**Files:**
- Modify: `Sources/MercuryCore/Command.swift` (enum, `parse`, `correctedMishearing`, `parseExactly`, new `parsePlugins`)
- Modify: `Sources/MercuryControl/AppModel.swift:278` and `:921` (pass `plugins: []` for now)
- Modify: every `CommandParser.parse(` call in `Tests/MercuryCoreTests/*.swift`
- Test: `Tests/MercuryCoreTests/PluginParsingTests.swift`

**Interfaces:**
- Consumes: Task 1 types.
- Produces:
  - `Command.plugin(id: String, PluginCommand)`
  - `CommandParser.parse(_ transcript: String, plugins: [any MercuryPlugin], onConflict: (_ phrase: String, _ pluginIDs: [String]) -> Void = { _, _ in }) -> Command`
  - `CommandParser.correctedMishearing(_ transcript: String, extraVerbs: [String] = []) -> String?` (internal)

- [ ] **Step 1: Write the failing tests** — append to `Tests/MercuryCoreTests/PluginParsingTests.swift`:

```swift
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
```

- [ ] **Step 2: Run to verify failure**

Run: `swift test --filter PluginParsingTests`
Expected: build error — `extra argument 'plugins' in call` / `type 'Command' has no member 'plugin'`.

- [ ] **Step 3: Implement in `Sources/MercuryCore/Command.swift`**

3a. Top of file: change `import Foundation` to
```swift
import Foundation
import MercuryPluginKit
```

3b. In `enum Command`, directly above `/// Anything else — handled by on-screen element matching`, add:
```swift
    /// A plugin's command, performed by the plugin with that id.
    case plugin(id: String, PluginCommand)
```

3c. Replace `parse(_:)` and the start of `correctedMishearing` (through its `let verbs = …` line) with:
```swift
    /// Parses a transcript into a command. Only fixed phrasings are recognised here; everything
    /// else becomes `.other` so the element matcher can try it. `plugins` are in priority order;
    /// `onConflict` hears when more than one claimed the phrase (the first wins).
    public static func parse(_ transcript: String, plugins: [any MercuryPlugin],
                             onConflict: (_ phrase: String, _ pluginIDs: [String]) -> Void = { _, _ in }) -> Command {
        let command = parseExactly(transcript, plugins: plugins, onConflict: onConflict)
        guard case .other = command,
              let corrected = correctedMishearing(transcript, extraVerbs: plugins.flatMap { $0.verbs })
        else { return command }
        let retry = parseExactly(corrected, plugins: plugins, onConflict: onConflict)
        if case .other = retry { return command }
        return retry
    }

    /// Short commands Parakeet has misheard in real use ("Joan laughed" for "join left",
    /// "Presenter" for "press enter"): whole-phrase fixes, then a sound-alike first word.
    /// Only used when the original isn't a command and the fix is one.
    static func correctedMishearing(_ transcript: String, extraVerbs: [String] = []) -> String? {
        let words = normalizedWords(transcript)
        guard (1...4).contains(words.count) else { return nil }
        let phrase = words.joined(separator: " ")
        let wholePhrases = ["presenter": "press enter", "press center": "press enter", "press inter": "press enter",
                            "scrolled down": "scroll down", "scrolled up": "scroll up"]
        if let fixed = wholePhrases[phrase] { return fixed }
        let coreVerbs = ["join", "move", "scroll", "switch", "close", "quit", "click", "press", "focus", "float", "tile"]
        let verbs = coreVerbs + extraVerbs.filter { !coreVerbs.contains($0) }
```
(The rest of `correctedMishearing` — `directionSlips`, the guard, the return — is unchanged.)

3d. Change `parseExactly`'s signature and insert the plugin step right after the dictation line:
```swift
    static func parseExactly(_ transcript: String, plugins: [any MercuryPlugin],
                             onConflict: (_ phrase: String, _ pluginIDs: [String]) -> Void) -> Command {
        let words = coreWords(transcript)
        guard !words.isEmpty else { return .other(transcript) }
        let phrase = words.joined(separator: " ")

        if let command = exactPhrases[phrase] { return command }
        if let (body, stop) = dictationRequest(transcript) { return .dictate(body, thenStop: stop) }
        if let command = parsePlugins(transcript, words: words, plugins: plugins, onConflict: onConflict) { return command }
        if let command = parseWorkspace(normalizedWords(transcript)) { return command }
```
(Everything after `parseWorkspace` stays as is.)

3e. Add, right after the `// MARK: - Phrase tables` `exactPhrases` block ends (before `parseScroll`):
```swift
    // MARK: - Plugins

    /// After core exact phrases and dictation, before the catch-alls: every plugin whose trigger
    /// words appear is asked; the first claim in priority order wins.
    private static func parsePlugins(_ transcript: String, words: [String], plugins: [any MercuryPlugin],
                                     onConflict: (_ phrase: String, _ pluginIDs: [String]) -> Void) -> Command? {
        guard !plugins.isEmpty else { return nil }
        let raw = Array(normalizedWords(transcript).drop { leadingFillers.contains($0) })
        let spoken = Set(raw).union(words)
        let utterance = Utterance(transcript: transcript, rawWords: raw, words: words)
        var claims: [(id: String, command: PluginCommand)] = []
        for plugin in plugins where !plugin.triggerWords.isDisjoint(with: spoken) {
            if let command = plugin.parse(utterance) { claims.append((plugin.id, command)) }
        }
        guard let first = claims.first else { return nil }
        if claims.count > 1 { onConflict(words.joined(separator: " "), claims.map(\.id)) }
        return .plugin(id: first.id, first.command)
    }
```

- [ ] **Step 4: Update existing callers**

```bash
sed -i '' -E 's/CommandParser\.parse\(([^()]*)\)/CommandParser.parse(\1, plugins: [])/g' \
  Tests/MercuryCoreTests/CommandParserTests.swift Tests/MercuryCoreTests/SafetyTests.swift \
  Tests/MercuryCoreTests/GazeTests.swift Sources/MercuryControl/AppModel.swift
grep -n "CommandParser.parse(" Tests/MercuryCoreTests/*.swift Sources/MercuryControl/AppModel.swift | grep -v "plugins:"
```
Expected: the grep prints nothing. (`PluginParsingTests.swift` is not in the sed list — it already passes `plugins:`.)

- [ ] **Step 5: Run all tests**

Run: `swift test 2>&1 | tail -3`
Expected: `Test run with 130 tests in 31 suites passed`. (The `@Test` functions in `PluginParsingTests` are 9; if the count differs, check that it went up by 9 and nothing failed.)

- [ ] **Step 6: Commit**

```bash
git add Sources/MercuryCore/Command.swift Sources/MercuryControl/AppModel.swift Tests/MercuryCoreTests
git commit -m "Command parser asks plugins after exact phrases, before the catch-alls

Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>"
```

---

### Task 3: AeroSpacePlugin — parsing and performing

Builds the plugin alongside the existing core code; nothing is wired into the app yet. With the plugin passed in, its step runs before the core's old `parseWorkspace`, so its tests see `.plugin(...)`.

**Files:**
- Create: `Sources/Plugins/AeroSpace/AeroSpacePlugin.swift`, `AeroCommand.swift`, `AeroSpaceParser.swift`, `AeroSpaceCLI.swift`, `AeroSpaceActions.swift`
- Copy: `Sources/MercuryCore/Workspace.swift` → `Sources/Plugins/AeroSpace/WorkspaceName.swift` (the core original is deleted in Task 4)
- Modify: `Package.swift`
- Test: `Tests/AeroSpacePluginTests/AeroSpaceParsingTests.swift`, `Tests/AeroSpacePluginTests/AeroSpaceActionTests.swift`

**Interfaces:**
- Consumes: Task 1 types; `CommandParser.parse(_:plugins:)` from Task 2 (tests only).
- Produces:
  - `public struct AeroSpacePlugin: MercuryPlugin` with `public init()` and internal `init(cli: (any AeroSpaceCLI)?)`; `id == "aerospace"`, `displayName == "AeroSpace"`
  - internal `enum AeroCommand: Equatable, Sendable` with `var pluginCommand: PluginCommand` and `init?(_ command: PluginCommand)`
  - internal `protocol AeroSpaceCLI: Sendable { func run(_ arguments: [String]) async -> String? }`, `struct ProcessAeroSpaceCLI: AeroSpaceCLI` with `static func find() -> ProcessAeroSpaceCLI?`
  - internal `enum AeroSpaceParser { static func parse(_: Utterance) -> AeroCommand? }`
  - internal `struct AeroSpaceActions { let cli: (any AeroSpaceCLI)?; func perform(_: AeroCommand, host: any PluginHost) async -> PluginResult }`

- [ ] **Step 1: Add targets to `Package.swift`**

Insert after the `MercuryCore` target:
```swift
        // AeroSpace window-manager control, as a plugin: depends on the SDK only.
        .target(name: "AeroSpacePlugin", dependencies: ["MercuryPluginKit"], path: "Sources/Plugins/AeroSpace"),
```
Append to the targets array:
```swift
        .testTarget(
            name: "AeroSpacePluginTests",
            dependencies: ["AeroSpacePlugin", "MercuryCore", "MercuryPluginKit"]
        ),
```

- [ ] **Step 2: Write the failing parser tests** — `Tests/AeroSpacePluginTests/AeroSpaceParsingTests.swift`.
These are the existing AeroSpace assertions from `CommandParserTests.swift` and `SafetyTests.swift`, unchanged in input and meaning:

```swift
import MercuryCore
import MercuryPluginKit
import Testing
@testable import AeroSpacePlugin

private let plugins: [any MercuryPlugin] = [AeroSpacePlugin(cli: nil)]
private func parse(_ text: String) -> Command { CommandParser.parse(text, plugins: plugins) }
private func aero(_ command: AeroCommand) -> Command { .plugin(id: "aerospace", command.pluginCommand) }

@Suite struct WorkspaceCommandTests {
    @Test(arguments: [
        ("Switch to workspace one.", AeroCommand.workspace("1")),
        ("go to workspace 3", .workspace("3")),
        ("to workspace too.", .workspace("2")),
        ("Switch to workspace for.", .workspace("4")),
        ("Workspace ten.", .workspace("10")),
        ("switch to workspace A", .workspace("A")),
        ("Switch to workspace C.", .workspace("C")),
        ("go to workspace see", .workspace("C")),
        ("switch to workspace bee", .workspace("B")),
        ("workspace charlie", .workspace("C")),
        ("Switch to workspace R.", .workspace("R")),
        ("switch to workspace double you", .workspace("W")),
        ("Next workspace.", .nextWorkspace),
        ("previous workspace", .previousWorkspace),
        ("Go back to the last workspace.", .lastWorkspace),
        ("back and forth", .lastWorkspace),
        ("Move this window to workspace two.", .moveToWorkspace("2", follow: false)),
        ("send this window to workspace C and follow it", .moveToWorkspace("C", follow: true)),
        ("Move window to the next screen in aerospace.", .moveToMonitor(next: true)),
        ("move this window to the previous monitor", .moveToMonitor(next: false)),
        ("Move this window to the next workspace.", .moveToWorkspace("next", follow: false)),
        ("move window to previous workspace and follow it", .moveToWorkspace("prev", follow: true)),
    ])
    func workspaces(_ input: String, _ expected: AeroCommand) {
        #expect(parse(input) == aero(expected))
    }

    @Test func notWorkspaceCommands() {
        #expect(parse("Switch to Safari.") == .switchToApp("safari"))
        #expect(parse("open the workspace settings") == .other("open the workspace settings"))
        #expect(WorkspaceName.parse(["banana"]) == nil)
        #expect(parse("next tab") == .nextTab)
        #expect(parse("next page") == .goForward)
    }
}

@Suite struct JoinWithTests {
    @Test(arguments: [
        ("Join with left.", AeroCommand.joinWith("left")),
        ("join with the window on the right", .joinWith("right")),
        ("Join the window above.", .joinWith("up")),
        ("join down", .joinWith("down")),
        ("join with the one below", .joinWith("down")),
        ("Joan laughed.", .joinWith("left")),
    ])
    func joins(_ input: String, _ expected: AeroCommand) {
        #expect(parse(input) == aero(expected))
    }

    @Test func notJoins() {
        #expect(parse("join the meeting") == .other("join the meeting"))
    }
}

@Suite struct MoveWindowTests {
    @Test(arguments: [
        ("Move window left.", AeroCommand.moveWindow("left")),
        ("move this window right", .moveWindow("right")),
        ("Move left.", .moveWindow("left")),
        ("move window out to the right", .moveWindow("right")),
        ("Unjoin right.", .moveWindow("right")),
        ("separate the window up", .moveWindow("up")),
    ])
    func moves(_ input: String, _ expected: AeroCommand) {
        #expect(parse(input) == aero(expected))
    }

    @Test func otherMovesUnchanged() {
        #expect(parse("Move window to the next screen.") == aero(.moveToMonitor(next: true)))
        #expect(parse("Move this window to workspace two.") == aero(.moveToWorkspace("2", follow: false)))
        #expect(parse("scroll left") == .scroll(.left, .normal))
    }
}

@Suite struct LayoutCommandTests {
    @Test(arguments: [
        ("Tiles.", AeroCommand.layout(["tiles"])),
        ("switch to tiles", .layout(["tiles"])),
        ("Accordion layout.", .layout(["accordion"])),
        ("use accordion", .layout(["accordion"])),
        ("Toggle accordion.", .layout(["accordion", "tiles"])),
        ("toggle layout", .layout(["tiles", "accordion"])),
        ("Floating.", .layout(["floating"])),
        ("make this window float", .layout(["floating"])),
        ("Make it float.", .layout(["floating"])),
        ("Tiling.", .layout(["tiling"])),
        ("Tyling", .layout(["tiling"])),
        ("Tile.", .layout(["tiling"])),
        ("tile this window", .layout(["tiling"])),
        ("Stop floating.", .layout(["tiling"])),
        ("toggle floating", .layout(["floating", "tiling"])),
        ("Horizontal layout.", .layout(["horizontal"])),
        ("vertical", .layout(["vertical"])),
        ("Toggle orientation.", .layout(["horizontal", "vertical"])),
        ("rotate layout", .layout(["horizontal", "vertical"])),
        ("flip layout", .layout(["horizontal", "vertical"])),
        ("Horizontal tiling.", .layout(["h_tiles"])),
        ("vertical tiles", .layout(["v_tiles"])),
        ("Vertical files.", .layout(["v_tiles"])),
        ("Vertical accordion layout.", .layout(["v_accordion"])),
        ("switch to horizontal accordion", .layout(["h_accordion"])),
    ])
    func layouts(_ input: String, _ expected: AeroCommand) {
        #expect(parse(input) == aero(expected))
    }

    @Test func notLayouts() {
        #expect(parse("scroll horizontal") != aero(.layout(["horizontal"])))
        #expect(parse("open the accordion menu") == .other("open the accordion menu"))
        #expect(parse("Move window left.") == aero(.moveWindow("left")))
    }
}

@Suite struct AeroCommandEncodingTests {
    @Test(arguments: [
        AeroCommand.workspace("C"), .nextWorkspace, .previousWorkspace, .lastWorkspace,
        .moveToWorkspace("2", follow: false), .moveToWorkspace("next", follow: true),
        .moveToMonitor(next: true), .moveToMonitor(next: false),
        .joinWith("up"), .moveWindow("left"), .layout(["tiles", "accordion"]),
    ])
    func roundTrips(_ command: AeroCommand) {
        #expect(AeroCommand(command.pluginCommand) == command)
    }

    @Test func unknownActionsAreRejected() {
        #expect(AeroCommand(PluginCommand(action: "teleport")) == nil)
        #expect(AeroCommand(PluginCommand(action: "workspace")) == nil)
    }
}
```

- [ ] **Step 3: Run to verify failure**

Run: `swift test --filter AeroSpacePluginTests`
Expected: build error — no such module `AeroSpacePlugin` (or no source files in target).

- [ ] **Step 4: Write `Sources/Plugins/AeroSpace/AeroCommand.swift`**

```swift
import MercuryPluginKit

/// AeroSpace's commands, typed. Crosses the plugin boundary as a `PluginCommand`.
enum AeroCommand: Equatable, Sendable {
    /// Focus a workspace by name ("3", "C").
    case workspace(String)
    case nextWorkspace
    case previousWorkspace
    /// The workspace you were on before this one.
    case lastWorkspace
    /// Move the focused window to a workspace ("next"/"prev" are AeroSpace's own), optionally following it.
    case moveToWorkspace(String, follow: Bool)
    /// Move the focused window to the next/previous monitor.
    case moveToMonitor(next: Bool)
    /// Put the focused window and its neighbour in that direction under one container.
    case joinWith(String)
    /// Move the focused window in a direction — out of its container at the edge, which is how
    /// a joined window is separated again.
    case moveWindow(String)
    /// `layout` targets; several toggle (the first that differs from the current applies).
    case layout([String])

    var pluginCommand: PluginCommand {
        switch self {
        case .workspace(let name): PluginCommand(action: "workspace", arguments: [name])
        case .nextWorkspace: PluginCommand(action: "next-workspace")
        case .previousWorkspace: PluginCommand(action: "previous-workspace")
        case .lastWorkspace: PluginCommand(action: "last-workspace")
        case .moveToWorkspace(let name, let follow): PluginCommand(action: "move-to-workspace", arguments: follow ? [name, "follow"] : [name])
        case .moveToMonitor(let next): PluginCommand(action: "move-to-monitor", arguments: [next ? "next" : "prev"])
        case .joinWith(let direction): PluginCommand(action: "join", arguments: [direction])
        case .moveWindow(let direction): PluginCommand(action: "move", arguments: [direction])
        case .layout(let targets): PluginCommand(action: "layout", arguments: targets)
        }
    }

    init?(_ command: PluginCommand) {
        let args = command.arguments
        switch (command.action, args.count) {
        case ("workspace", 1): self = .workspace(args[0])
        case ("next-workspace", 0): self = .nextWorkspace
        case ("previous-workspace", 0): self = .previousWorkspace
        case ("last-workspace", 0): self = .lastWorkspace
        case ("move-to-workspace", 1): self = .moveToWorkspace(args[0], follow: false)
        case ("move-to-workspace", 2) where args[1] == "follow": self = .moveToWorkspace(args[0], follow: true)
        case ("move-to-monitor", 1): self = .moveToMonitor(next: args[0] == "next")
        case ("join", 1): self = .joinWith(args[0])
        case ("move", 1): self = .moveWindow(args[0])
        case ("layout", 1...): self = .layout(args)
        default: return nil
        }
    }
}
```

- [ ] **Step 5: Copy `WorkspaceName`**

```bash
cp Sources/MercuryCore/Workspace.swift Sources/Plugins/AeroSpace/WorkspaceName.swift
```
In the copy, change `public enum WorkspaceName` → `enum WorkspaceName` and `public static func parse` → `static func parse` (internal to the plugin). Keep `import MercuryPluginKit` (needed for `NumberNormalizer`).

- [ ] **Step 6: Write `Sources/Plugins/AeroSpace/AeroSpaceParser.swift`**

The four parsers are moved verbatim from `Command.swift` except: they return `AeroCommand`; the leading-filler drop is gone (the `Utterance.rawWords` already has it); the trailing-filler lists are spelled out locally.

```swift
import MercuryPluginKit

/// AeroSpace phrasings. Each parser returns nil for anything that isn't clearly its own, so
/// the phrase falls through to the core's catch-alls.
enum AeroSpaceParser {
    static func parse(_ utterance: Utterance) -> AeroCommand? {
        let phrase = utterance.words.joined(separator: " ")
        if phrase == "back and forth" || phrase == "go back and forth" { return .lastWorkspace }
        return parseWorkspace(utterance.rawWords)
            ?? parseJoin(utterance.words)
            ?? parseMoveWindow(utterance.words)
            ?? parseLayout(utterance.rawWords)
    }

    /// The core's trailing fillers, for parsers that work on raw words.
    private static let trailingFillers: Set<String> = ["please", "now", "thanks", "thank", "you"]

    // MARK: - Workspaces

    /// Runs on raw words: "workspace a" needs its "a", which the article filter would drop.
    private static func parseWorkspace(_ raw: [String]) -> AeroCommand? {
        var words = raw
        // Not the general trailing fillers: "you" ends "double you" (W).
        while let last = words.last, ["please", "now", "thanks"].contains(last) { words.removeLast() }
        for tail in [["in", "aerospace"], ["using", "aerospace"], ["with", "aerospace"], ["on", "aerospace"]]
            where words.count > tail.count && Array(words.suffix(tail.count)) == tail { words.removeLast(tail.count) }
        // "move (this) window to the next screen/monitor/display"
        if let verb = words.first, ["move", "send", "put", "throw"].contains(verb),
           let last = words.last, ["screen", "monitor", "display"].contains(last), words.count >= 3 {
            let direction = words[words.count - 2]
            if ["next", "other", "second"].contains(direction) { return .moveToMonitor(next: true) }
            if ["previous", "prior", "first", "last"].contains(direction) { return .moveToMonitor(next: false) }
        }
        guard let index = words.firstIndex(where: { $0 == "workspace" || $0 == "desktop" }) else { return nil }
        let before = Array(words[..<index]).filter { !["the", "to", "my"].contains($0) }
        var after = Array(words[(index + 1)...])

        // "move this window to workspace 3 (and follow it)" / "send this to workspace C"
        if let verb = before.first, ["move", "send", "put", "throw"].contains(verb) {
            var follow = false
            for tail in [["and", "follow", "it"], ["and", "follow"], ["and", "go", "there"], ["and", "follow", "me"]]
                where after.count >= tail.count && Array(after.suffix(tail.count)) == tail {
                follow = true
                after.removeLast(tail.count)
                break
            }
            // "… to the next/previous workspace": AeroSpace's own next/prev.
            if after.isEmpty, let direction = before.last, ["next", "previous", "prior"].contains(direction) {
                return .moveToWorkspace(direction == "next" ? "next" : "prev", follow: follow)
            }
            guard let name = WorkspaceName.parse(after) else { return nil }
            return .moveToWorkspace(name, follow: follow)
        }

        if after.isEmpty {
            switch before {
            case ["next"], ["go", "next"], ["switch", "next"]: return .nextWorkspace
            case ["previous"], ["go", "previous"], ["switch", "previous"], ["prior"]: return .previousWorkspace
            case ["last"], ["go", "back"], ["back"], ["go", "last"], ["switch", "last"], ["go", "back", "last"]: return .lastWorkspace
            default: return nil
            }
        }

        // "switch to workspace 3", "go to workspace C", "workspace two", "show workspace B"
        let leads: Set<[String]> = [[], ["switch"], ["go"], ["show"], ["open"], ["jump"], ["focus"], ["change"]]
        guard leads.contains(before), let name = WorkspaceName.parse(after) else { return nil }
        return .workspace(name)
    }

    // MARK: - Join and move

    /// "join with left", "join with the window on the right", "join the window above", "join down".
    private static func parseJoin(_ words: [String]) -> AeroCommand? {
        guard words.first == "join", words.count >= 2 else { return nil }
        let directions: [String: String] = [
            "left": "left", "right": "right", "up": "up", "down": "down", "above": "up", "below": "down",
            "top": "up", "bottom": "down",
        ]
        let rest = words.dropFirst().filter { !["with", "on", "to", "window", "one", "next"].contains($0) }
        guard rest.count == 1, let direction = directions[rest[0]] else { return nil }
        return .joinWith(direction)
    }

    /// "move window left", "move this window right", "move left", "unjoin right", "separate up".
    /// Only a bare direction: "move window to the next screen" and "scroll left" are elsewhere.
    private static func parseMoveWindow(_ words: [String]) -> AeroCommand? {
        guard let verb = words.first, ["move", "unjoin", "separate", "detach"].contains(verb), words.count >= 2 else { return nil }
        let directions: [String: String] = [
            "left": "left", "right": "right", "up": "up", "down": "down", "above": "up", "below": "down",
        ]
        let rest = words.dropFirst().filter { !["window", "it", "out", "to", "the", "over"].contains($0) }
        guard rest.count == 1, let direction = directions[rest[0]] else { return nil }
        return .moveWindow(direction)
    }

    // MARK: - Layouts

    /// "tiles", "switch to accordion layout", "make this window float", "toggle floating",
    /// "vertical layout", "rotate layout". Every word must belong to a layout phrase, so
    /// "scroll horizontal" or "open the accordion" don't qualify.
    private static func parseLayout(_ raw: [String]) -> AeroCommand? {
        var words = raw
        while let last = words.last, trailingFillers.contains(last) { words.removeLast() }
        let toggle = words.contains("toggle") || words.contains("flip") || words.contains("rotate")
        let glue: Set<String> = [
            "layout", "mode", "the", "a", "this", "that", "window", "it", "make", "set", "use", "switch", "change",
            "go", "to", "toggle", "flip", "rotate", "put", "in", "into", "back", "stop", "unfloat", "between",
        ]
        let opposite: [String: String] = [
            "tiles": "accordion", "accordion": "tiles", "floating": "tiling", "tiling": "floating",
            "horizontal": "vertical", "vertical": "horizontal",
        ]
        var targets: [String] = []
        for word in words {
            switch word {
            case "tiles": targets.append("tiles")
            // "Vertical files": only with an orientation, so "files" alone stays an on-screen target.
            case "files" where words.contains(where: { ["horizontal", "vertical", "horizontally", "vertically"].contains($0) }):
                targets.append("tiles")
            case "accordion": targets.append("accordion")
            case "float", "floating", "floaty": targets.append("floating")
            case "tiling", "tile", "tiled", "tyling", "tilling", "tyle": targets.append("tiling")
            case "horizontal", "horizontally": targets.append("horizontal")
            case "vertical", "vertically": targets.append("vertical")
            case "orientation": targets.append("horizontal")
            default: if !glue.contains(word) { return nil }
            }
        }
        // "stop floating" / "unfloat" mean tiling.
        if words.contains("unfloat") || (words.contains("stop") && targets == ["floating"]) { targets = ["tiling"] }
        if targets.isEmpty {
            // "rotate/flip layout": orientation. "toggle/switch layout": tiles ↔ accordion.
            if words.contains("rotate") || words.contains("flip") { return .layout(["horizontal", "vertical"]) }
            guard toggle || (words.contains("layout") && words.contains("switch")) else { return nil }
            return .layout(["tiles", "accordion"])
        }
        // "Horizontal tiling", "vertical accordion": AeroSpace's combined h_/v_ layouts.
        if targets.count == 2, let axis = targets.first(where: { $0 == "horizontal" || $0 == "vertical" }),
           let kind = targets.first(where: { ["tiles", "tiling", "accordion"].contains($0) }) {
            return .layout(["\(axis == "horizontal" ? "h" : "v")_\(kind == "accordion" ? "accordion" : "tiles")"])
        }
        guard targets.count == 1, let target = targets.first else { return nil }
        // A layout word alone or with layout glue, but not one-word glue like "it" or "go".
        guard words.count == 1 || words.contains(where: { ["layout", "mode", "make", "set", "use", "switch", "change", "toggle", "flip", "rotate", "put", "stop", "unfloat"].contains($0) }) || words.contains("window")
        else { return nil }
        return .layout(toggle ? [target, opposite[target] ?? target] : [target])
    }
}
```

- [ ] **Step 7: Write `Sources/Plugins/AeroSpace/AeroSpaceCLI.swift`**

```swift
import Foundation

/// Runs `aerospace <arguments>`; the output on success, nil on failure. A protocol so tests
/// can script AeroSpace's answers.
protocol AeroSpaceCLI: Sendable {
    func run(_ arguments: [String]) async -> String?
}

/// The real CLI, if installed.
struct ProcessAeroSpaceCLI: AeroSpaceCLI {
    let executable: URL

    static func find() -> ProcessAeroSpaceCLI? {
        ["/opt/homebrew/bin/aerospace", "/usr/local/bin/aerospace"]
            .map(URL.init(fileURLWithPath:))
            .first { FileManager.default.isExecutableFile(atPath: $0.path) }
            .map(ProcessAeroSpaceCLI.init(executable:))
    }

    func run(_ arguments: [String]) async -> String? {
        let executable = executable
        return await withCheckedContinuation { done in
            DispatchQueue.global(qos: .userInteractive).async {
                let process = Process()
                process.executableURL = executable
                process.arguments = arguments
                let pipe = Pipe()
                process.standardOutput = pipe
                process.standardError = Pipe()
                do {
                    try process.run()
                    let data = pipe.fileHandleForReading.readDataToEndOfFile()
                    process.waitUntilExit()
                    done.resume(returning: process.terminationStatus == 0 ? String(decoding: data, as: UTF8.self) : nil)
                } catch {
                    done.resume(returning: nil)
                }
            }
        }
    }
}
```

- [ ] **Step 8: Write the failing action tests** — `Tests/AeroSpacePluginTests/AeroSpaceActionTests.swift`:

```swift
import MercuryPluginKit
import Testing
@testable import AeroSpacePlugin

/// Scripted AeroSpace: answers by the first argument, and records every call.
actor FakeCLI: AeroSpaceCLI {
    private let answers: [String: String?]
    private(set) var calls: [[String]] = []

    /// A subcommand missing from `answers` succeeds with empty output.
    init(_ answers: [String: String?] = [:]) { self.answers = answers }

    func run(_ arguments: [String]) async -> String? {
        calls.append(arguments)
        guard let first = arguments.first, let answer = answers[first] else { return "" }
        return answer
    }
}

struct SilentHost: PluginHost {
    func log(_ message: String) {}
    func logError(_ message: String) {}
}

@Suite struct AeroSpaceActionTests {
    private func perform(_ command: AeroCommand, _ cli: FakeCLI?) async -> PluginResult {
        await AeroSpaceActions(cli: cli).perform(command, host: SilentHost())
    }

    @Test func switchesToAnExistingWorkspace() async {
        let cli = FakeCLI(["list-workspaces": "1\n2\n3\n"])
        #expect(await perform(.workspace("3"), cli) == .done("Workspace 3"))
        #expect(await cli.calls.last == ["workspace", "--", "3"])
    }

    @Test func refusesAnUnknownWorkspace() async {
        let cli = FakeCLI(["list-workspaces": "1\n2\n3\n"])
        #expect(await perform(.workspace("Q"), cli) == .refused("No workspace Q"))
        #expect(await cli.calls == [["list-workspaces", "--all"]])
    }

    @Test func movesAndFollows() async {
        let cli = FakeCLI(["list-workspaces": "1\nC\n"])
        #expect(await perform(.moveToWorkspace("C", follow: true), cli) == .done("Moved window to workspace C and followed"))
        #expect(await cli.calls.last == ["move-node-to-workspace", "--focus-follows-window", "--", "C"])
    }

    @Test func movesToTheNextWorkspace() async {
        let cli = FakeCLI()
        #expect(await perform(.moveToWorkspace("next", follow: false), cli) == .done("Moved window to the next workspace"))
        #expect(await cli.calls == [["move-node-to-workspace", "--wrap-around", "next"]])
    }

    @Test func refusesAMonitorMoveWithOneDisplay() async {
        let cli = FakeCLI(["list-monitors": "1  Built-in\n"])
        #expect(await perform(.moveToMonitor(next: true), cli) == .refused("Only one display is connected"))
    }

    @Test func explainsAFailedJoin() async {
        let cli = FakeCLI(["join-with": nil])
        #expect(await perform(.joinWith("left"), cli) == .failed("No window to join with that way"))
    }

    @Test func togglesLayouts() async {
        let cli = FakeCLI()
        #expect(await perform(.layout(["tiles", "accordion"]), cli) == .done("Toggled Tiles / Accordion"))
        #expect(await cli.calls == [["layout", "tiles", "accordion"]])
    }

    @Test func needsAeroSpaceInstalled() async {
        #expect(await perform(.nextWorkspace, nil) == .refused("Workspaces need AeroSpace"))
    }

    @Test func pluginRejectsCommandsItDidNotMake() async {
        let plugin = AeroSpacePlugin(cli: FakeCLI())
        #expect(await plugin.perform(PluginCommand(action: "teleport"), host: SilentHost()) == .failed("AeroSpace didn't understand “teleport”"))
    }
}
```

- [ ] **Step 9: Write `Sources/Plugins/AeroSpace/AeroSpaceActions.swift`** (was `AppModel.performWorkspace`)

```swift
import MercuryPluginKit

/// Turns a command into AeroSpace CLI calls and says what happened.
struct AeroSpaceActions {
    let cli: (any AeroSpaceCLI)?

    func perform(_ command: AeroCommand, host: any PluginHost) async -> PluginResult {
        guard let cli else { return .refused("Workspaces need AeroSpace") }
        let arguments: [String]
        let description: String
        switch command {
        case .moveToWorkspace(let direction, let follow) where direction == "next" || direction == "prev":
            arguments = ["move-node-to-workspace", "--wrap-around"] + (follow ? ["--focus-follows-window"] : []) + [direction]
            description = "Moved window to the \(direction == "next" ? "next" : "previous") workspace"
        case .moveToMonitor(let next):
            let monitors = await cli.run(["list-monitors"])?.split(separator: "\n").count ?? 0
            guard monitors > 1 else { return .refused("Only one display is connected") }
            arguments = ["move-node-to-monitor", "--wrap-around", next ? "next" : "prev"]
            description = "Moved window to the \(next ? "next" : "previous") display"
        case .workspace(let name), .moveToWorkspace(let name, _):
            // Workspaces are AeroSpace config; a misheard name shouldn't create a stray one.
            let existing = await cli.run(["list-workspaces", "--all"])?
                .split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces).uppercased() } ?? []
            guard existing.isEmpty || existing.contains(name.uppercased()) else {
                host.log("No workspace “\(name)” (have \(existing.joined(separator: " ")))")
                return .refused("No workspace \(name)")
            }
            if case .moveToWorkspace(_, let follow) = command {
                arguments = ["move-node-to-workspace"] + (follow ? ["--focus-follows-window"] : []) + ["--", name]
                description = follow ? "Moved window to workspace \(name) and followed" : "Moved window to workspace \(name)"
            } else {
                arguments = ["workspace", "--", name]
                description = "Workspace \(name)"
            }
        case .layout(let targets):
            arguments = ["layout"] + targets
            let names = ["tiles": "Tiles", "accordion": "Accordion", "floating": "Floating", "tiling": "Tiling",
                         "horizontal": "Horizontal", "vertical": "Vertical", "h_tiles": "Horizontal tiles",
                         "v_tiles": "Vertical tiles", "h_accordion": "Horizontal accordion", "v_accordion": "Vertical accordion"]
            description = targets.count > 1
                ? "Toggled \(targets.map { names[$0] ?? $0 }.joined(separator: " / "))"
                : "\(names[targets[0]] ?? targets[0]) layout"
        case .moveWindow(let direction):
            arguments = ["move", direction]
            description = "Moved window \(direction)"
        case .joinWith(let direction):
            arguments = ["join-with", direction]
            description = "Joined with the window \(["left": "on the left", "right": "on the right", "up": "above", "down": "below"][direction] ?? direction)"
        case .nextWorkspace:
            arguments = ["workspace", "--wrap-around", "next"]
            description = "Next workspace"
        case .previousWorkspace:
            arguments = ["workspace", "--wrap-around", "prev"]
            description = "Previous workspace"
        case .lastWorkspace:
            arguments = ["workspace-back-and-forth"]
            description = "Back to the last workspace"
        }
        if await cli.run(arguments) != nil {
            host.log("AeroSpace: \(arguments.joined(separator: " "))")
            return .done(description)
        }
        host.logError("AeroSpace command failed: \(arguments.joined(separator: " "))")
        return .failed(switch command {
        case .joinWith: "No window to join with that way"
        case .moveWindow: "Can't move the window that way"
        default: "AeroSpace didn't do that"
        })
    }
}
```

- [ ] **Step 10: Write `Sources/Plugins/AeroSpace/AeroSpacePlugin.swift`**

```swift
import MercuryPluginKit

/// Voice control for the AeroSpace tiling window manager: workspaces, join/move, layouts,
/// monitors. Without the `aerospace` CLI its phrases are still recognised and refused, rather
/// than falling through to an on-screen click.
public struct AeroSpacePlugin: MercuryPlugin {
    public let id = "aerospace"
    public let displayName = "AeroSpace"
    /// Every word one of `AeroSpaceParser`'s phrasings needs. "forth", not "back": "back" would
    /// wake the plugin on every "go back".
    public let triggerWords: Set<String> = [
        "workspace", "desktop", "screen", "monitor", "display", "forth",
        "join", "move", "unjoin", "separate", "detach",
        "layout", "toggle", "rotate", "flip", "orientation", "accordion", "tiles",
        "float", "floating", "floaty", "unfloat", "tiling", "tile", "tiled", "tyling", "tilling", "tyle",
        "horizontal", "horizontally", "vertical", "vertically",
    ]
    public let verbs = ["join", "move", "float", "tile"]

    private let cli: (any AeroSpaceCLI)?

    public init() { self.init(cli: ProcessAeroSpaceCLI.find()) }

    init(cli: (any AeroSpaceCLI)?) { self.cli = cli }

    public func parse(_ utterance: Utterance) -> PluginCommand? {
        AeroSpaceParser.parse(utterance)?.pluginCommand
    }

    public func perform(_ command: PluginCommand, host: any PluginHost) async -> PluginResult {
        guard let command = AeroCommand(command) else { return .failed("AeroSpace didn't understand “\(command.action)”") }
        return await AeroSpaceActions(cli: cli).perform(command, host: host)
    }
}
```

- [ ] **Step 11: Hand "back and forth" to the plugin**

Core exact phrases run before plugins, so the core's own "back and forth" would shadow the
plugin's. In `Sources/MercuryCore/Command.swift` `exactPhrases`, delete
`add(.lastWorkspace, "back and forth", "go back and forth")`, and in
`Tests/MercuryCoreTests/CommandParserTests.swift` `WorkspaceCommandTests.workspaces` delete the row
`("back and forth", .lastWorkspace),`.

- [ ] **Step 12: Run the plugin tests**

Run: `swift test --filter AeroSpacePluginTests 2>&1 | tail -5`
Expected: all pass. If a parser row returns `.other` or a core command instead of `.plugin`, a trigger word is missing from `triggerWords` — add the word the phrase needs, don't change the parser.

- [ ] **Step 13: Run everything**

Run: `swift test 2>&1 | tail -3`
Expected: all pass (the core's remaining AeroSpace rows still hit the old core parsers).

- [ ] **Step 14: Commit**

```bash
git add Package.swift Sources/Plugins Sources/MercuryCore/Command.swift Tests
git commit -m "AeroSpacePlugin: AeroSpace parsing and actions as a plugin

Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>"
```

---

### Task 4: Wire the plugin in; remove AeroSpace commands from the core

**Files:**
- Create: `Sources/MercuryCore/PluginRunner.swift`, `Sources/MercuryControl/BuiltInPlugins.swift`, `Sources/MercuryControl/AppPluginHost.swift`
- Delete: `Sources/MercuryCore/Workspace.swift`
- Modify: `Sources/MercuryCore/Command.swift`, `Sources/MercuryControl/AppModel.swift`, `Package.swift`
- Modify: `Tests/MercuryCoreTests/CommandParserTests.swift`, `Tests/MercuryCoreTests/SafetyTests.swift`
- Test: `Tests/MercuryCoreTests/PluginParsingTests.swift`

**Interfaces:**
- Consumes: Tasks 1–3.
- Produces:
  - `public enum PluginRunner { public static func perform(_ plugin: any MercuryPlugin, _ command: PluginCommand, host: any PluginHost, timeout: Duration) async -> PluginResult }`
  - `enum BuiltInPlugins { static let all: [any MercuryPlugin] }` (MercuryControl)
  - `struct AppPluginHost: PluginHost { init(pluginID: String) }` (MercuryControl)

- [ ] **Step 1: Write the failing `PluginRunner` tests** — append to `Tests/MercuryCoreTests/PluginParsingTests.swift`:

```swift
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
}
```

- [ ] **Step 2: Run to verify failure**

Run: `swift test --filter PluginRunnerTests`
Expected: build error — `cannot find 'PluginRunner' in scope`.

- [ ] **Step 3: Write `Sources/MercuryCore/PluginRunner.swift`**

```swift
import Foundation
import MercuryPluginKit

/// Runs a plugin's command with a time limit, so a plugin that hangs can't stall voice control.
public enum PluginRunner {
    public static func perform(_ plugin: any MercuryPlugin, _ command: PluginCommand, host: any PluginHost,
                               timeout: Duration) async -> PluginResult {
        // Unstructured tasks: a task group would wait for a perform that ignores cancellation.
        let result: PluginResult? = await withCheckedContinuation { done in
            let once = Once()
            let work = Task {
                let result = await plugin.perform(command, host: host)
                if once.claim() { done.resume(returning: result) }
            }
            Task {
                try? await Task.sleep(for: timeout)
                if once.claim() {
                    work.cancel()
                    done.resume(returning: nil)
                }
            }
        }
        if let result { return result }
        host.logError("\(plugin.displayName) didn't respond to \(command.action) within \(timeout)")
        return .failed("\(plugin.displayName) didn't respond")
    }
}

/// True for the first caller only.
private final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var claimed = false

    func claim() -> Bool {
        lock.withLock {
            defer { claimed = true }
            return !claimed
        }
    }
}
```

- [ ] **Step 4: Run the runner tests**

Run: `swift test --filter PluginRunnerTests`
Expected: 2 tests pass.

- [ ] **Step 5: Remove AeroSpace from `Sources/MercuryCore/Command.swift`**

- Delete the 9 enum cases and their doc comments: `joinWith`, `layout`, `moveWindow`, `moveToMonitor`, `workspace`, `nextWorkspace`, `previousWorkspace`, `lastWorkspace`, `moveToWorkspace` (lines 38–54 at the start of this plan).
- In `correctedMishearing`, change `coreVerbs` to `["move", "scroll", "switch", "close", "quit", "click", "press", "focus"]` (join/float/tile now come from the plugin; "move" stays because `parseScroll` accepts it).
- In `parseExactly`, delete the lines calling `parseWorkspace`, `parseJoin`, `parseMoveWindow`, `parseLayout`.
- Delete the sections `// MARK: - AeroSpace workspaces`, `// MARK: - AeroSpace join-with` (both `parseJoin` and `parseMoveWindow`) and `// MARK: - AeroSpace layouts`, i.e. the functions `parseWorkspace`, `parseJoin`, `parseMoveWindow`, `parseLayout`.

```bash
git rm Sources/MercuryCore/Workspace.swift
```

- [ ] **Step 6: Remove the moved core tests**

In `Tests/MercuryCoreTests/CommandParserTests.swift` delete:
- the whole `WorkspaceCommandTests`, `JoinWithTests`, `MoveWindowTests`, `LayoutCommandTests` suites;
- in `OtherWindowTests.nextThingsThatAreNotWindows`, the `next workspace` line;
- in `SessionFourCommandTests.commands`, the six rows using `.moveToMonitor`, `.moveToWorkspace`, `.nextWorkspace`;
- in `MishearingTests.corrected`, the `("Joan laughed.", Command.joinWith("left"))` row — then change the remaining row to `("Presenter.", Command.pressKey(.enter))` so the array literal still has a type.

In `Tests/MercuryCoreTests/SafetyTests.swift` delete the line `#expect(CommandParser.parse("Stop floating", plugins: []) == .layout(["tiling"]))` (covered by `LayoutCommandTests` in the plugin tests).

- [ ] **Step 7: Add the app-side files**

`Sources/MercuryControl/BuiltInPlugins.swift`:
```swift
import AeroSpacePlugin
import MercuryPluginKit

/// The plugins compiled into this build, highest priority first. Leave one out by deleting it
/// here and its target dependency in Package.swift.
enum BuiltInPlugins {
    static let all: [any MercuryPlugin] = [AeroSpacePlugin()]
}
```

`Sources/MercuryControl/AppPluginHost.swift`:
```swift
import MercuryPluginKit

/// What a plugin gets from the app: its own log category.
struct AppPluginHost: PluginHost {
    private let logger: Log

    init(pluginID: String) { logger = Log("plugin.\(pluginID)") }

    func log(_ message: String) { logger.info(message) }
    func logError(_ message: String) { logger.error(message) }
}
```

In `Package.swift`, add `"AeroSpacePlugin"` to `MercuryControl`'s dependencies (after `"MercuryPluginKit"`).

- [ ] **Step 8: Dispatch `.plugin` in `Sources/MercuryControl/AppModel.swift`**

8a. Add `import MercuryPluginKit` after `import MercuryCore`.

8b. Both parse calls (`perform(_:)` near line 278 and the confirmation check near line 921) change from `plugins: []` to the built-in list. In `perform(_:)`:
```swift
        let command = CommandParser.parse(text, plugins: BuiltInPlugins.all) { [log] phrase, ids in
            log.info("Plugin conflict on “\(phrase)”: \(ids[0]) (used), \(ids.dropFirst().joined(separator: ", "))")
        }
```
In the confirmation check: `if case .other = CommandParser.parse(text, plugins: BuiltInPlugins.all), …`.

8c. In the `switch command` of `perform(_:)`, replace
```swift
        case .workspace, .nextWorkspace, .previousWorkspace, .lastWorkspace, .moveToWorkspace:
            await performWorkspace(command, heard: text)
```
with
```swift
        case .plugin(let id, let pluginCommand):
            await performPlugin(id: id, pluginCommand, heard: text)
```
and delete
```swift
        case .moveToMonitor, .joinWith, .moveWindow, .layout:
            await performWorkspace(command, heard: text)
```

8d. Replace the whole `// MARK: - AeroSpace workspaces` section (`performWorkspace`) with:
```swift
    // MARK: - Plugins

    private func performPlugin(id: String, _ command: PluginCommand, heard text: String) async {
        guard let plugin = BuiltInPlugins.all.first(where: { $0.id == id }) else {
            log.error("No plugin “\(id)”")
            send(.failed("No plugin \(id)"))
            return
        }
        send(.actionStarted)
        let result = await PluginRunner.perform(plugin, command, host: AppPluginHost(pluginID: id), timeout: .seconds(5))
        switch result {
        case .done(let message):
            recordLatency()
            show(Feedback(heard: text, result: message, succeeded: true))
            send(.actionFinished)
        case .refused(let message):
            show(Feedback(heard: text, result: message, succeeded: false))
            send(.actionFinished)
        case .failed(let message):
            show(Feedback(heard: text, result: message, succeeded: false))
            send(.failed(message))
        }
    }
```

- [ ] **Step 9: Build and test**

Run: `swift build 2>&1 | grep -E "error|warning: unre" ; swift test 2>&1 | tail -3`
Expected: no errors; all tests pass.

- [ ] **Step 10: Check no AeroSpace command code is left in the core**

Run: `grep -rni "aerospace\|joinWith\|moveToMonitor\|WorkspaceName" Sources/MercuryCore Tests/MercuryCoreTests`
Expected: no output. (`Sources/MercuryControl` still mentions AeroSpace in `WindowDirectory.swift` and in two `AppModel` window comments/checks — Task 5 removes those.)

- [ ] **Step 11: Commit**

```bash
git add -A Package.swift Sources Tests
git commit -m "AeroSpace commands run through the plugin; removed from the core

Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>"
```

---

### Task 5: Window provider

**Files:**
- Create: `Sources/Plugins/AeroSpace/AeroSpaceWindowProvider.swift`
- Modify: `Sources/Plugins/AeroSpace/AeroSpacePlugin.swift`, `Sources/MercuryCore/WindowCycle.swift`, `Sources/MercuryControl/WindowDirectory.swift`, `Sources/MercuryControl/AppModel.swift` (`focusOtherWindow`, `openAgent`)
- Test: `Tests/AeroSpacePluginTests/AeroSpaceWindowTests.swift`, `Tests/MercuryCoreTests/CommandParserTests.swift` (`OtherWindowTests`)

**Interfaces:**
- Consumes: `WindowProvider`, `PluginWindow` (Task 1); `AeroSpaceCLI`, `FakeCLI` (Task 3).
- Produces:
  - `struct AeroSpaceWindowProvider: WindowProvider` with `static func parseWindows(_ output: String) -> [PluginWindow]`
  - `AeroSpacePlugin.windowProvider` returns it when the CLI exists
  - `WindowCycle.Candidate(id: String, workspace: String?)`, `WindowCycle.next(after: String?, among:, focusedWorkspace:) -> String?`
  - `WindowDirectory.provider: (any WindowProvider)?`, `WindowDirectory.focusedSpace()`, `WindowDirectory.focusedWindowID() -> String?`, `Window.providerID: String?`, `Window.space: String?`

- [ ] **Step 1: Write the failing tests**

`Tests/AeroSpacePluginTests/AeroSpaceWindowTests.swift`:
```swift
import MercuryPluginKit
import Testing
@testable import AeroSpacePlugin

@Suite struct AeroSpaceWindowTests {
    @Test func parsesListWindows() {
        let output = "604\tSafari\t812\t2\tApple — Start Page\n13465\tSafari\t812\t2\tTabs\tin\ttitle\nbad line\n779\tTerminal\t90\t1\t\n"
        #expect(AeroSpaceWindowProvider.parseWindows(output) == [
            PluginWindow(id: "604", app: "Safari", pid: 812, title: "Apple — Start Page", space: "2"),
            PluginWindow(id: "13465", app: "Safari", pid: 812, title: "Tabs\tin\ttitle", space: "2"),
            PluginWindow(id: "779", app: "Terminal", pid: 90, title: "", space: "1"),
        ])
    }

    @Test func focusesAndReportsFocus() async {
        let cli = FakeCLI(["list-windows": "604\n", "list-workspaces": "2\n"])
        let provider = AeroSpaceWindowProvider(cli: cli)
        #expect(await provider.focus(windowID: "604"))
        #expect(await cli.calls.last == ["focus", "--window-id", "604"])
        #expect(await provider.focusedWindowID() == "604")
        #expect(await provider.focusedSpace() == "2")
    }

    @Test func providerOnlyWithTheCLI() {
        #expect(AeroSpacePlugin(cli: nil).windowProvider == nil)
        #expect(AeroSpacePlugin(cli: FakeCLI()).windowProvider != nil)
    }
}
```

In `Tests/MercuryCoreTests/CommandParserTests.swift`, `OtherWindowTests`: change the candidates and expectations to strings — ids `"779"`, `"13465"`, `"604"`, and every `after:`/`==` value quoted (`after: "2820"`, `== "604"`, `after: nil` stays). Add:
```swift
    @Test func ordersIdsAsNumbers() {
        // As strings "13465" < "604"; as window ids 604 comes first.
        #expect(WindowCycle.next(after: nil, among: safari, focusedWorkspace: "2") == "604")
    }
```

- [ ] **Step 2: Run to verify failure**

Run: `swift test 2>&1 | grep -E "error:" | head`
Expected: errors — `cannot find 'AeroSpaceWindowProvider'`, `cannot convert value of type 'String' to expected argument type 'Int'`.

- [ ] **Step 3: `Sources/MercuryCore/WindowCycle.swift`** — replace the file body:

```swift
import Foundation

/// Picks "the other window": next among the candidates on the current workspace (cycling, so
/// repeating the command walks through them), and only then a window on another workspace.
public enum WindowCycle {
    public struct Candidate: Equatable, Sendable {
        /// The window provider's id.
        public let id: String
        public let workspace: String?

        public init(id: String, workspace: String?) {
            self.id = id
            self.workspace = workspace
        }
    }

    public static func next(after focusedID: String?, among candidates: [Candidate], focusedWorkspace: String?) -> String? {
        let here = ordered(candidates.filter { focusedWorkspace == nil || $0.workspace == focusedWorkspace }.map(\.id))
        if let focusedID, let index = here.firstIndex(of: focusedID) {
            // Cycle on this workspace: the one after the focused window, wrapping round.
            if here.count > 1 { return here[(index + 1) % here.count] }
        } else if let first = here.first {
            // Focus is elsewhere (another app): the first matching window on this workspace.
            return first
        }
        // Nothing else here: another workspace's window, if any.
        return ordered(candidates.map(\.id)).first { $0 != focusedID }
    }

    /// Numeric ids in number order ("604" before "13465"), so cycling is stable.
    private static func ordered(_ ids: [String]) -> [String] {
        ids.sorted { $0.compare($1, options: .numeric) == .orderedAscending }
    }
}
```

- [ ] **Step 4: `Sources/Plugins/AeroSpace/AeroSpaceWindowProvider.swift`**

```swift
import MercuryPluginKit

/// AeroSpace sees windows on every workspace (it parks the others off-screen) and switches
/// workspace when focusing, which plain app activation doesn't.
struct AeroSpaceWindowProvider: WindowProvider {
    let cli: any AeroSpaceCLI

    func windows() async -> [PluginWindow]? {
        guard let output = await cli.run(["list-windows", "--all", "--format", "%{window-id}\t%{app-name}\t%{app-pid}\t%{workspace}\t%{window-title}"])
        else { return nil }
        return Self.parseWindows(output)
    }

    func focus(windowID: String) async -> Bool {
        await cli.run(["focus", "--window-id", windowID]) != nil
    }

    func focusedWindowID() async -> String? {
        trimmed(await cli.run(["list-windows", "--focused", "--format", "%{window-id}"]))
    }

    func focusedSpace() async -> String? {
        trimmed(await cli.run(["list-workspaces", "--focused"]))
    }

    /// One window per line: id, app, pid, workspace, title (the title may itself contain tabs).
    static func parseWindows(_ output: String) -> [PluginWindow] {
        output.split(separator: "\n").compactMap { line in
            let parts = line.split(separator: "\t", maxSplits: 4, omittingEmptySubsequences: false).map(String.init)
            guard parts.count == 5, Int(parts[0]) != nil, let pid = Int32(parts[2]) else { return nil }
            return PluginWindow(id: parts[0], app: parts[1], pid: pid, title: parts[4], space: parts[3])
        }
    }

    private func trimmed(_ output: String?) -> String? {
        guard let value = output?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
        return value
    }
}
```
Add `import Foundation` at the top too (for `trimmingCharacters`).

In `AeroSpacePlugin.swift`, add below `perform`:
```swift
    public var windowProvider: (any WindowProvider)? {
        cli.map { AeroSpaceWindowProvider(cli: $0) }
    }
```

- [ ] **Step 5: Make `Sources/MercuryControl/WindowDirectory.swift` provider-generic**

- Add `import MercuryPluginKit`.
- In `Window`, replace
  ```swift
        /// Set when the window came from AeroSpace, which can focus it on any workspace.
        var aerospaceID: Int?
        var workspace: String?
  ```
  with
  ```swift
        /// Set when the window came from a plugin's window provider, which can focus it on any workspace.
        var providerID: String?
        var space: String?
  ```
- Replace the `static let aerospace …` declaration, `all()`, `focusedWorkspace()`, `focusedWindowID()`, `aerospaceWindows()` and `runAerospace(_:)` with:
  ```swift
    /// The first built-in plugin's window provider: it sees windows on every workspace, which
    /// Accessibility alone can't.
    static let provider: (any WindowProvider)? = BuiltInPlugins.all.lazy.compactMap { $0.windowProvider }.first

    static func all() async -> [Window] {
        if let provider, let windows = await provider.windows(), !windows.isEmpty { return await providerWindows(windows) }
        return await axWindows()
    }

    static func focusedSpace() async -> String? {
        await provider?.focusedSpace()
    }

    static func focusedWindowID() async -> String? {
        await provider?.focusedWindowID()
    }

    private static func providerWindows(_ windows: [PluginWindow]) async -> [Window] {
        let urls = await MainActor.run {
            Dictionary(NSWorkspace.shared.runningApplications.map { ($0.processIdentifier, $0.bundleURL) }, uniquingKeysWith: { a, _ in a })
        }
        return windows.map { w in
            Window(app: w.app, pid: w.pid, bundleURL: urls[w.pid] ?? nil, title: w.title, frame: .zero,
                   minimized: false, element: nil, providerID: w.id, space: w.space)
        }
    }
  ```
- In `windows(pid:app:bundleURL:)`, change `aerospaceID: nil, workspace: nil` → `providerID: nil, space: nil`.
- In `focus(_:)`, replace the first `if` with:
  ```swift
        if let id = window.providerID, let provider, await provider.focus(windowID: id) {
            return
        }
  ```

- [ ] **Step 6: Update `AppModel.swift`**

In `focusOtherWindow`:
- doc comment: `/// then other workspaces. Without a window provider, macOS's own ⌘\` does the app's next window.`
- `guard WindowDirectory.aerospace != nil else {` → `guard WindowDirectory.provider != nil else {`
- `let workspace = await WindowDirectory.focusedWorkspace()` → `let workspace = await WindowDirectory.focusedSpace()`
- `let candidates = matching.compactMap { w in w.providerID.map { WindowCycle.Candidate(id: $0, workspace: w.space) } }`
- `let window = matching.first(where: { $0.providerID == nextID })`
- `let place = window.space == workspace ? "" : " on workspace \(window.space ?? "?")"`

In `openAgent`, the `.session` branch:
```swift
                // With a window provider the app may sit on another workspace: focus its window there.
                if WindowDirectory.provider != nil, let window = await WindowDirectory.all().first(where: { $0.pid == pid }) {
```

- [ ] **Step 7: Build, test, grep**

Run: `swift build 2>&1 | grep error: ; swift test 2>&1 | tail -3 ; grep -rni aerospace Sources/MercuryCore Sources/MercuryControl`
Expected: no build errors; all tests pass; grep prints only lines from `Sources/MercuryControl/BuiltInPlugins.swift`.

- [ ] **Step 8: Commit**

```bash
git add -A Sources Tests
git commit -m "Window provider: AeroSpace's cross-workspace windows come from the plugin

Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>"
```

---

### Task 6: Docs and final verification

**Files:**
- Create: `Sources/MercuryPluginKit/README.md`
- Modify: `PLAN.md`

- [ ] **Step 1: Write `Sources/MercuryPluginKit/README.md`**

```markdown
# Writing a Mercury Control plugin

A plugin adds voice commands, and optionally windows on every workspace, to Mercury Control.
Today plugins are compiled in; later they will load from a Plugins folder with this same API.

1. Add a target under `Sources/Plugins/<Name>/` that depends on **`MercuryPluginKit` only**.
2. Conform a type to `MercuryPlugin`:
   - `id` — stable, lowercase ("aerospace"). `displayName` — shown in messages.
   - `triggerWords` — you're only asked to parse phrases containing one of these.
   - `verbs` — first words the mishearing fixer may sound-match to ("Joan" → "join").
   - `parse(_:)` — synchronous, no I/O. Return a `PluginCommand` (plain strings) or nil.
     `Utterance.rawWords` keeps articles; `words` is the core's article-free view.
   - `perform(_:host:)` — do the work; return `.done`, `.refused` (nothing tried) or `.failed`.
     You get 5 seconds. The app shows the result and handles status and latency.
   - `windowProvider` — optional; see `WindowProvider`.
3. Add it to `Sources/MercuryControl/BuiltInPlugins.swift` (earlier = higher priority) and to
   `MercuryControl`'s dependencies in `Package.swift`.

Order: core fixed phrases ("stop", "scroll down") → dictation → plugins → core catch-alls
("switch to <app>", clicking on-screen labels). A claim on the words as spoken beats a claim on a
mishearing-corrected retry; between plugins, priority decides and the conflict is logged.

See `Sources/Plugins/AeroSpace/` for a complete example.
```

- [ ] **Step 2: Update `PLAN.md`**

- In the `## Architecture` table, add a row after `| Actions | … |`:
  ```
  | Plugins | `MercuryPluginKit` SDK; compiled-in plugins listed in `BuiltInPlugins.swift` (AeroSpace today), later runtime-loaded bundles. Plugins parse their own phrases (after core fixed phrases, before catch-alls) and may provide windows across workspaces. See `Sources/MercuryPluginKit/README.md` |
  ```
- In phase 6, change `AeroSpace (when installed):` to `AeroSpace (the AeroSpacePlugin, when the CLI is installed):`.

- [ ] **Step 3: Full verification**

```bash
swift test 2>&1 | tail -3
grep -rni aerospace Sources/MercuryCore Sources/MercuryControl
scripts/build-app.sh
```
Expected: all tests pass; grep shows only `BuiltInPlugins.swift`; the app bundle builds.

- [ ] **Step 4: Commit**

```bash
git add PLAN.md Sources/MercuryPluginKit/README.md
git commit -m "Docs: plugin system and how to write a plugin

Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>"
```

- [ ] **Step 5: Manual check (the user, with AeroSpace running)**

Launch the built app and say each, confirming the result card and the window manager agree:
"workspace 3", "next workspace", "back and forth", "move this window to workspace C and follow it",
"join left", "unjoin right", "accordion", "float", "stop floating", "move window to the next screen"
(with two displays), "another Safari" (two Safari windows on different workspaces), "talk to <agent>"
whose window is on another workspace, "go back" (must still be browser back). Check
`~/Library/Logs/MercuryControl.log` shows `[plugin.aerospace] AeroSpace: …` lines.
