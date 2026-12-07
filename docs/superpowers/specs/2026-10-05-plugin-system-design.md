# Plugin system — AeroSpace as the first plugin

Date: 2026-10-05 · Status: approved design, awaiting implementation plan

## Goal

Split AeroSpace-specific control out of Mercury Control into a plugin, so the core carries no
window-manager-specific code and integrations can be added or left out independently.

**This phase (A): compile-time plugins.** Plugins are SwiftPM targets linked into the app and listed
in one file. **Later (B, at public release): runtime-loaded bundles** from a Plugins folder. Every
interface in this spec is shaped so B replaces only *how plugins are found*, not the contract.

## Success criteria

- `grep -ri aerospace Sources/MercuryCore Sources/MercuryControl` matches only `BuiltInPlugins.swift`.
- `swift test` passes, including every pre-existing AeroSpace parser assertion (moved, not rewritten).
- `scripts/build-app.sh` builds the app.
- Manual check with AeroSpace running: "workspace 3", "next workspace", "move this window to
  workspace C and follow it", "join left", "unjoin right", "accordion", "float", "another Safari",
  "talk to <agent>" on another workspace — all behave as before.

## Non-goals (deferred to B)

Runtime loading and folder scan, bundle signing / Library Validation, a Settings list to reorder
plugin priority, per-plugin enable/disable switches, declarative phrase patterns or out-of-process
plugins.

## 1. Module layout

```
Sources/
  MercuryPluginKit/      NEW — the plugin SDK. No dependencies.
  MercuryCore/           depends on MercuryPluginKit; no AeroSpace code
  Plugins/AeroSpace/     NEW target "AeroSpacePlugin"; depends on MercuryPluginKit ONLY
  MercuryControl/        the app; BuiltInPlugins.swift lists linked plugins
Tests/
  MercuryCoreTests/      core parser + plugin-rule tests (fake plugins)
  AeroSpacePluginTests/  NEW — AeroSpace parser/perform/provider tests
```

- **MercuryPluginKit** contains only what a plugin author touches: `MercuryPlugin`, `PluginHost`,
  `WindowProvider`, the value types `Utterance`, `PluginCommand`, `PluginResult`, `PluginWindow`,
  and `NumberNormalizer` (moved from MercuryCore; spoken workspace names need it, and MercuryCore
  keeps using it via the dependency). For B it becomes the single shared dynamic framework.
- **Isolation rule:** a plugin target may depend only on MercuryPluginKit — never MercuryCore or
  the app. SwiftPM target dependencies enforce it.
- **Registration (A):** `MercuryControl/BuiltInPlugins.swift` defines
  `enum BuiltInPlugins { static let all: [any MercuryPlugin] = [AeroSpacePlugin()] }`.
  A build without AeroSpace deletes that entry and the target dependency. B replaces this list
  with a folder scan.

**Moves out of MercuryCore:** the 9 AeroSpace `Command` cases (`joinWith`, `layout`, `moveWindow`,
`moveToMonitor`, `workspace`, `nextWorkspace`, `previousWorkspace`, `lastWorkspace`,
`moveToWorkspace`), replaced by one `case plugin(id: String, PluginCommand)`; `parseWorkspace`,
`parseJoin`, `parseMoveWindow`, `parseLayout`; `WorkspaceName` (`Workspace.swift`); the
"back and forth" exact phrases; the AeroSpace verbs (`join`, `move`, `float`, `tile`) in the
mishearing fixer.

**Moves out of MercuryControl:** `performWorkspace`, `WindowDirectory.aerospace`,
`runAerospace`, `aerospaceWindows`, and the AeroSpace branches of `focusedWorkspace`,
`focusedWindowID` and `focus(_:)`.

## 2. Plugin protocol

```swift
public protocol MercuryPlugin: Sendable {
    /// Stable identifier, e.g. "aerospace". Used for priority, logs and (in B) settings.
    var id: String { get }
    var displayName: String { get }
    /// The core asks this plugin to parse only when the phrase contains one of these words.
    var triggerWords: Set<String> { get }
    /// Verbs added to the core's mishearing fixer (soundex on the first word).
    var verbs: [String] { get }
    /// Synchronous, pure, no I/O. nil = not this plugin's phrase.
    func parse(_ utterance: Utterance) -> PluginCommand?
    /// Does the work; may be slow.
    func perform(_ command: PluginCommand, host: any PluginHost) async -> PluginResult
    /// Optional cross-workspace window access (section 3).
    var windowProvider: (any WindowProvider)? { get }
}

public struct Utterance: Sendable {
    public let transcript: String
    public let rawWords: [String]   // lowercased, no punctuation, leading fillers dropped; keeps articles ("a")
    public let words: [String]      // CommandParser.coreWords: fillers and articles removed
}

public struct PluginCommand: Equatable, Sendable, Codable {
    public let action: String       // "workspace", "join", "layout", …
    public let arguments: [String]  // ["3"], ["left"], ["tiles", "accordion"]
}

public enum PluginResult: Equatable, Sendable {
    case done(String)     // succeeded; text shown as the feedback result
    case refused(String)  // nothing attempted (e.g. "No workspace Q"); ends without error status
    case failed(String)   // attempted and failed; error status
}

public protocol PluginHost: Sendable {
    func log(_ message: String)
    func logError(_ message: String)
}
```

Decisions:

- **`PluginCommand` is plain strings** at the boundary so it survives a dylib (B) or JSON (a future
  out-of-process mode). Inside the plugin, AeroSpace converts it to/from its own typed enum
  immediately.
- **Confidence is decided by the core**, not reported by plugins (see section 4).
- **The host owns the action lifecycle**: `.actionStarted`, latency recording, the feedback card,
  `.actionFinished` / `.failed`. Mapping from `PluginResult`:
  - `.done(text)` → `send(.actionStarted)`, `recordLatency()`, success feedback, `.actionFinished`
  - `.refused(text)` → failure feedback, `.actionFinished` (matches today's "No workspace X" path)
  - `.failed(text)` → failure feedback, `.failed(text)`
  `.actionStarted` is sent before `perform` is awaited, as today.
- **Timeout:** `MercuryCore.PluginRunner` (testable) races `perform` against 5 s; on timeout it reports `.failed("<displayName>
  didn't respond")` and logs it.
- **No `isAvailable`:** with no `aerospace` binary the plugin still parses its phrases and returns
  `.refused("Workspaces need AeroSpace")`, preserving today's behaviour (better than falling through
  to an on-screen click).
- `PluginHost` stays minimal; it is easy to grow, hard to shrink after B ships.

## 3. Window provider

```swift
public struct PluginWindow: Equatable, Sendable {
    public let id: String       // opaque to the core (AeroSpace: window-id)
    public let app: String
    public let pid: Int32
    public let title: String
    public let space: String?   // workspace / space name
}

public protocol WindowProvider: Sendable {
    /// Every window incl. other workspaces. nil = unusable right now → Accessibility fallback.
    func windows() async -> [PluginWindow]?
    /// Focus it, switching workspace if needed. false → Accessibility fallback.
    func focus(windowID: String) async -> Bool
    func focusedWindowID() async -> String?
    func focusedSpace() async -> String?
}
```

- **At most one active provider:** `WindowDirectory.provider` is the `windowProvider` of the first
  plugin in priority order that has one (fixed at launch). Per call, `all()` uses the provider's
  list when it is non-nil and non-empty, else Accessibility — as today.
- `WindowDirectory.Window`: `aerospaceID: Int?` / `workspace: String?` become
  `providerID: String?` / `space: String?`. `focus(_:)` tries `provider.focus(windowID:)` first,
  then the AX path.
- `WindowCycle.Candidate.id` changes `Int` → `String` (the only MercuryCore change in this area).
- AppModel's three `WindowDirectory.aerospace != nil` checks become `WindowDirectory.provider != nil`:
  "another X" cycling (else ⌘`), focusing an agent session's window on another workspace, and the
  window fallback of "switch to X". Behaviour unchanged.
- Accessibility listing, raising, un-minimising and all agent/session matching stay in the core.

## 4. Parse order and conflicts

`CommandParser.parse(_ transcript: String, plugins: [any MercuryPlugin]) -> Command` — **no default
for `plugins`**. Plugins are passed in priority order.

Within one parse pass (`parseExactly`):

1. Core exact phrases (`exactPhrases`) — plugins can't override "stop", "scroll down", etc.
2. One-breath dictation (`dictationRequest`).
3. **Plugins** — build one `Utterance`; ask each plugin whose `triggerWords` intersect
   `rawWords ∪ words`. Collect every non-nil claim. First claim (priority order) wins; if more than
   one plugin claimed, log `Plugin conflict on “<phrase>”: <winner> (used), <others>`.
   (Reported through an `onConflict: (phrase, pluginIDs) -> Void` parameter, defaulting to a
   no-op — MercuryCore has no logger; the app logs it.)
4. The remaining core parsers in their current order (other window, quit, deictic, agent, typing,
   key, URL, tab, scroll, switch, …), then `.other`.

Exact vs corrected: `parse` keeps its two passes. Pass 2 (mishearing-corrected) runs only when pass
1 returns `.other`, so an exact claim always beats a corrected one. The fixer's verb list is the
core verbs plus every plugin's `verbs`.

Priority in A is the order of `BuiltInPlugins.all`. Plugin `id`s are the persistence key so B's
Settings reorder list adds no behaviour change.

Risk: `parseJoin`, `parseMoveWindow`, `parseLayout` move from after `parseOtherWindow`/`parseQuit`
to before them. No overlap was found on reading; the moved tests passing unchanged is the guard.

Dictation mode is unaffected: while dictating, only stop/send/new-line/scratch words are commands.

## 5. AeroSpace plugin internals

- `AeroSpacePlugin` (id `"aerospace"`, display name `"AeroSpace"`), trigger words covering its
  parsers: `workspace`, `desktop`, `join`, `move`, `unjoin`, `separate`, `detach`, `layout`,
  `tiles`, `tile`, `tiling`, `accordion`, `float`, `floating`, `unfloat`, `horizontal`, `vertical`,
  `rotate`, `flip`, `toggle`, `monitor`, `display`, `screen`, `forth` (for "back and forth" — not
  `back`, which would wake the plugin on every "go back"), plus any others the moved parsers
  require — the plan derives the exact set from the code and tests.
- Internal `AeroCommand` enum mirrors the removed core cases, with `PluginCommand` conversion both ways.
- `CLIRunner` protocol (`run(_ arguments: [String]) async -> String?`); the real one wraps the
  current `runAerospace` (binary at `/opt/homebrew/bin/aerospace` or `/usr/local/bin/aerospace`).
  Tests inject a fake.
- `perform` is today's `performWorkspace` logic, returning `PluginResult` instead of touching UI.
- `AeroSpaceWindowProvider` implements `WindowProvider` over the same runner; `list-windows`
  output parsing is a pure function.

## 6. Testing

Swift Testing (`import Testing`), matching the existing suites.

- **AeroSpacePluginTests** (depends on AeroSpacePlugin, MercuryCore, MercuryPluginKit):
  - All existing AeroSpace parser assertions moved from `CommandParserTests`, run through
    `CommandParser.parse(_, plugins: [AeroSpacePlugin()])`; expected values become
    `.plugin(id: "aerospace", …)` via a small helper.
  - `perform` with a fake `CLIRunner`: argument mapping, unknown workspace refused, single monitor
    refused, join/move failure messages, binary missing.
  - `list-windows` parsing: tabs in titles, malformed lines skipped.
- **MercuryCoreTests** additions with fake plugins: no trigger word → not asked (call counter);
  priority resolves conflicts; exact beats corrected; core exact phrases beat plugins; a plugin beats
  the "switch to <app>" catch-all; with `plugins: []`, "join left" is `.other`.
- All other existing tests run unchanged.

## 7. Migration order

Each step builds, passes tests and is its own commit.

1. MercuryPluginKit: protocols, value types, `Utterance`; move `NumberNormalizer`.
2. Core plumbing: `.plugin` case, `plugins:` parameter, step 3, plugin verbs in the fixer;
   fake-plugin tests.
3. AeroSpacePlugin parsing: move parsers, `WorkspaceName`, "back and forth"; move tests; delete
   the 9 core cases.
4. AeroSpacePlugin perform: move `performWorkspace` + CLI runner; AppModel dispatches `.plugin`
   with timeout and `PluginResult` mapping; add `BuiltInPlugins.swift`.
5. Window provider: generic `WindowDirectory`, `WindowCycle` string ids.
6. Docs: PLAN.md update; short "writing a plugin" README in `Sources/MercuryPluginKit/`.

AeroSpace resolves the installed CLI path for each command. Mercury spawns the child suspended, checks the running process against the pinned AeroSpace signing requirement and resumes it only after validation. A rejected child is killed and reaped.
