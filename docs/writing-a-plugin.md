# Writing a plugin: a walkthrough of the AeroSpace plugin

Plugins add voice commands for other apps. This guide follows a phrase through the AeroSpace
plugin, tours its files, and then lists the steps for adding your own. For the API reference,
see the [SDK README](../Packages/MercuryPluginKit/Sources/MercuryPluginKit/README.md). For how
plugins are reviewed and accepted, see [CONTRIBUTING.md](../CONTRIBUTING.md).

**How plugins ship:** you add your plugin to this repository in a pull request. Once it's
approved and merged, it's built into Mercury Control and signed along with the app, then loaded
at runtime when it's switched on. Mercury Control doesn't load plugins from anywhere else.

## What happens to a phrase

Say "switch to workspace 3":

1. **Speech:** Parakeet turns the audio into a transcript.
2. **The parse order:** Mercury tries the core's fixed phrases ("stop", "scroll down", "go back"),
   then dictation and recognized window, quit/close/exit, gaze, tell/talk, type/write, key, URL, tab
   and scroll/page/move commands. It then tries **plugins**, followed by the core's catch-alls ("switch to <app>", clicking an
   on-screen label). The core's fixed phrases always win, and the catch-alls only see what no
   plugin claimed.
3. **Trigger words:** a plugin is only asked if the phrase contains one of its `triggerWords`.
   "workspace" is one of AeroSpace's, so it's asked.
4. **`parse`:** the plugin receives an `Utterance` (the transcript plus two word lists) and returns
   a `PluginCommand`, or nil if the phrase isn't its own. AeroSpace returns
   `PluginCommand(action: "workspace", arguments: ["3"])`.
5. **Conflicts:** if two plugins claim a phrase, the one higher in Settings → Plugins wins, and
   the conflict is logged. A claim on the words as spoken beats a claim on a mishearing-corrected
   retry ("Joan laughed" → "join left").
6. **`perform`:** Mercury calls the plugin's `perform` with that command and allows it 5 seconds.
   AeroSpace runs `aerospace workspace -- 3`.
7. **The result:** `perform` returns `.done("Workspace 3")`, and Mercury shows it in the feedback
   card by the mascot and in Recent Actions. Mercury also handles the mascot's working state and
   the latency measurement. The plugin never touches the UI.

## A tour of the AeroSpace plugin

Everything lives in `Sources/Plugins/AeroSpace/`. It imports `MercuryPluginKit` and nothing else
from Mercury.

| File | What it does |
|---|---|
| `AeroSpacePlugin.swift` | The `MercuryPlugin` conformance: `id`, `displayName`, `triggerWords`, `verbs`, and `parse`, `perform` and `windowProvider`, which hand the work to the files below. |
| `AeroCommand.swift` | AeroSpace's commands as a typed Swift enum, converted to and from the plain-string `PluginCommand` that crosses the plugin boundary. |
| `AeroSpaceParser.swift` | Turns words into an `AeroCommand`. It contains several small parsers, each of which returns nil unless the phrase is clearly its own. |
| `WorkspaceName.swift` | Turns spoken workspace names into AeroSpace's: "three" → `3`, "see" or "charlie" → `C`. |
| `AeroSpaceActions.swift` | Runs an `AeroCommand` through the `aerospace` CLI and says what happened as a `PluginResult`. |
| `AeroSpaceCLI.swift` | The `AeroSpaceCLI` protocol and the real implementation, which runs `/opt/homebrew/bin/aerospace` or `/usr/local/bin/aerospace`. Tests replace it with a fake. |
| `AeroSpaceWindowProvider.swift` | Optional extra: lists windows on *every* workspace and focuses them, for "switch to the X window", "another Safari" and agents. |
| `AeroSpaceEntry.swift` | The C entry point `mercury_plugin_entry`, which hands the plugin to the app after it loads the library. |
| `Info.plist` | The manifest: ID, name, summary, version, SDK version, and how to detect AeroSpace. Excluded from the target and copied into the bundle by `scripts/build-app.sh`. |

### `AeroSpacePlugin.swift`: the front door

```swift
public struct AeroSpacePlugin: MercuryPlugin {
    public let id = "aerospace"
    public let displayName = "AeroSpace"
    public let triggerWords: Set<String> = ["workspace", "desktop", "join", "layout", "tiles", ...]
    public let verbs = ["join", "move", "float", "tile"]
    ...
    public func parse(_ utterance: Utterance) -> PluginCommand? {
        AeroSpaceParser.parse(utterance)?.pluginCommand
    }

    public func perform(_ command: PluginCommand, host: any PluginHost) async -> PluginResult {
        guard let command = AeroCommand(command) else { return .failed("AeroSpace didn't understand …") }
        return await AeroSpaceActions(cli: cli).perform(command, host: host)
    }
}
```

- **`id`** must match `MercuryPlugin.ID` in `Info.plist`. Mercury refuses to load a plugin whose
  code and manifest disagree.
- **`triggerWords`** are the cheap first filter, so keep them specific. AeroSpace uses "forth" for
  "back and forth" rather than "back", because "back" would wake the plugin on every "go back".
  The list includes common mishearings ("tyling", "tilling").
- **`verbs`** feed the mishearing fixer. When a short phrase isn't a command, Mercury looks for a
  first word that sounds like a known verb and retries: "Joan laughed" becomes "join left".
- **`init()`** finds the CLI. An internal `init(cli:)` lets tests pass a fake.

### `AeroCommand.swift`: typed inside, strings across the boundary

`PluginCommand` is plain strings (`action` plus `arguments`) so it stays stable across SDK
versions. AeroSpace converts it to an enum straight away, so the rest of its code is
type-checked:

```swift
case .moveToWorkspace(let name, let follow):
    PluginCommand(action: "move-to-workspace", arguments: follow ? [name, "follow"] : [name])
```

`init?(_ command: PluginCommand)` is the reverse, and returns nil for anything malformed. Keep
the two directions in step: `AeroCommandEncodingTests` checks every case round-trips.

### `AeroSpaceParser.swift`: be strict

```swift
static func parse(_ utterance: Utterance) -> AeroCommand? {
    ...
    return parseEnable(utterance.words)
        ?? parseWorkspace(utterance.rawWords)
        ?? parseJoin(utterance.words)
        ?? parseMoveWindow(utterance.words)
        ?? parseLayout(utterance.rawWords)
}
```

- **Pick the right word list.** `utterance.words` has fillers ("um", "please") and articles
  ("the", "a") removed: "join with the window on the left" → `join with window on left`.
  `utterance.rawWords` keeps articles and trailing words. "workspace a" needs its "a", and
  "double you" (W) needs its "you".
- **Return nil unless the phrase is clearly yours.** For example, `parseLayout` only accepts
  phrases where every word belongs to a layout phrase. So "open the accordion menu" is left for
  the click matcher, while "accordion layout" is AeroSpace's. Anything you return nil for gets a
  chance to click something on screen, which is usually what the user meant.
- **`parse` must be synchronous, pure and fast.** It runs on the main thread for every phrase
  that contains a trigger word. No files, no processes, no network. Calls over 10 ms are logged
  as slow.

### `AeroSpaceActions.swift` and `AeroSpaceCLI.swift`: doing the work

`perform` is where I/O happens. AeroSpace maps each command to CLI arguments and runs them:

```swift
case .joinWith(let direction):
    arguments = ["join-with", direction]
    description = "Joined with the window on the left"   // (built from the direction)
```

Choose the result carefully, because the user sees it:

- **`.done(text)`:** it worked. The text appears with a check mark.
- **`.refused(text)`:** nothing was attempted, because a precondition wasn't met. For example,
  "No workspace Q" (AeroSpace refuses unknown names rather than creating a stray workspace), "Only
  one display is connected", or "Workspaces need AeroSpace" when the CLI is missing. It isn't
  treated as an error.
- **`.failed(text)`:** something was attempted and didn't work. For example, "No window to join
  with that way".

`host.log(_:)` and `host.logError(_:)` write to Mercury's log under `[plugin.<id>]`. Each
`perform` call gets 5 seconds before Mercury gives up on it.

Wrapping the external tool in a protocol (`AeroSpaceCLI`) is what makes the plugin testable
without AeroSpace installed. Do the same for whatever your plugin talks to.

### `AeroSpaceWindowProvider.swift`: optional

Most plugins don't need a window provider. AeroSpace has one because macOS's Accessibility API
can't see windows on other AeroSpace workspaces. It implements `windows()`,
`focus(windowID:)`, `focusedWindowID()` and `focusedSpace()`. Mercury uses the first active
plugin that provides one, gives each call 2 seconds, and falls back to Accessibility if a call
returns nil or false.

### `AeroSpaceEntry.swift`: the entry point

```swift
@_cdecl("mercury_plugin_entry")
public func mercuryPluginEntry(_ hostSDKVersion: Int32) -> UnsafeMutableRawPointer? {
    PluginEntry.export(AeroSpacePlugin(), hostSDKVersion: hostSDKVersion, builtAgainst: PluginSDK.builtAgainst)
}
```

Copy this as is, with your plugin's type. `PluginEntry.export` refuses an app built for a
different SDK version.

### `Info.plist`: the manifest

Mercury reads it without loading any code:

```xml
<key>MercuryPlugin</key>
<dict>
    <key>ID</key>          <string>aerospace</string>
    <key>Name</key>        <string>AeroSpace</string>
    <key>Summary</key>     <string>Workspaces, layouts and window moves for the AeroSpace tiling window manager</string>
    <key>SDKVersion</key>  <integer>1</integer>
    <key>Detect</key>
    <dict>
        <key>Executables</key>       <array><string>/opt/homebrew/bin/aerospace</string> …</array>
        <key>BundleIdentifiers</key> <array><string>bobko.aerospace</string></array>
    </dict>
</dict>
```

If any listed executable exists, or any listed app is installed, the plugin turns itself on the
first time Mercury sees it, and tells the user it did. After that, the user's choice in
Settings → Plugins always wins. Find an app's bundle ID with `osascript -e 'id of app "Name"'`.
`CFBundleExecutable` must be the bundle name you use in `build-app.sh`, which is `AeroSpace` here.

## How the AeroSpace plugin is tested

`Tests/AeroSpacePluginTests/` shows the three kinds of test a plugin needs:

- **Parsing, through the real parser** (`AeroSpaceParsingTests.swift`). Phrases go through
  `CommandParser.parse(_, plugins: [AeroSpacePlugin(cli: nil)])`, so the tests also prove the
  trigger words and the parse order work. Include phrases that must **not** be yours:
  ```swift
  #expect(parse("join the meeting") == .other("join the meeting"))
  #expect(parse("Switch to Safari.") == .switchToApp("safari"))
  ```
- **Actions, against a fake** (`AeroSpaceActionTests.swift`). `FakeCLI` is an actor that scripts
  the CLI's answers and records every call. The tests check the exact arguments and the
  `PluginResult`, including refusals and failures, and the case where AeroSpace isn't installed.
- **The entry point** (`AeroSpaceEntryTests.swift`). `mercuryPluginEntry(PluginSDK.version)`
  hands over a plugin with the right `id`, and refuses another SDK version.

`AeroSpaceCLITests.swift` and `AeroSpaceWindowTests.swift` cover the real CLI wrapper (using
`/bin/sh` as a stand-in) and the parsing of window lists.

## Adding your own plugin, step by step

Say you're adding a plugin called **Example**.

1. **Source:** create `Sources/Plugins/Example/` with:
   - a `public struct ExamplePlugin: MercuryPlugin` with a `public init()`;
   - an `ExampleEntry.swift` containing the entry point above, using `ExamplePlugin()`;
   - an `Info.plist` copied from AeroSpace's, with your ID, name, summary, `CFBundleIdentifier`
     (`com.mercurycontrol.plugin.example`), `CFBundleExecutable` (`Example`) and detection rules.
2. **`Package.swift`:**
   - add a product: `.library(name: "ExamplePlugin", type: .dynamic, targets: ["ExamplePlugin"])`;
   - add a target that depends on the SDK only, with the manifest excluded:
     ```swift
     .target(
         name: "ExamplePlugin",
         dependencies: [.product(name: "MercuryPluginKit", package: "MercuryPluginKit")],
         path: "Sources/Plugins/Example",
         exclude: ["Info.plist"]
     ),
     ```
   - add a test target:
     ```swift
     .testTarget(
         name: "ExamplePluginTests",
         dependencies: ["ExamplePlugin", "MercuryCore", .product(name: "MercuryPluginKit", package: "MercuryPluginKit")]
     ),
     ```
   - **don't** add your plugin to the `MercuryControl` target's dependencies. The app never links
     plugins.
3. **`scripts/build-app.sh`:** add your plugin to the `PLUGINS` array:
   ```bash
   PLUGINS=("AeroSpace:AeroSpacePlugin:Sources/Plugins/AeroSpace/Info.plist"
            "Example:ExamplePlugin:Sources/Plugins/Example/Info.plist")
   ```
4. **Tests:** add `Tests/ExamplePluginTests/` covering parsing (yours *and* not yours), actions
   against a fake, and the entry point.
5. **Check it:**
   ```bash
   swift test
   ```
   ```bash
   scripts/test-plugin-loading.sh
   ```
   ```bash
   scripts/build-app.sh debug --run
   ```
   Your plugin should appear in Settings → Plugins. To try phrases without a microphone, run the
   app binary with `--say`, which plays each phrase as if spoken, 3 seconds apart. Quit the
   running copy of Mercury first, so the two don't both listen:
   ```bash
   build/MercuryControl.app/Contents/MacOS/MercuryControl --say "first phrase|second phrase"
   ```
   Launch the built app with `open build/MercuryControl.app --args --log-to-file`, then watch `~/Library/Logs/MercuryControl.log` for `[plugin.example]` lines.
6. **Open a pull request,** following [CONTRIBUTING.md](../CONTRIBUTING.md).

Plugin parsing runs synchronously inside Mercury. If a parser hangs, the watchdog logs the plugin ID, but the app can only recover by relaunching.
