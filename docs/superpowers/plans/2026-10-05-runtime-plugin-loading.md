# Runtime Plugin Loading Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Load plugins at runtime from signed `.mercuryplugin` bundles in `Contents/PlugIns/`, turned on by detection or by the user in Settings → Plugins, with no plugin linked into the app.

**Architecture:** The SDK moves to its own local package and becomes one shared dynamic library (`Contents/Frameworks/libMercuryPluginKit.dylib`, built with library evolution). Each plugin is a dynamic library wrapped by `build-app.sh` into a bundle whose `Info.plist` is its manifest, and exports one C entry point. MercuryCore gets pure manifest / detection / roster logic and a `PluginLoader` protocol (the future separate-process seam). The app's `PluginRegistry` scans, decides, loads with `dlopen`, and replaces `BuiltInPlugins.all`.

**Tech Stack:** Swift 6 (tools 6.0), SwiftPM, macOS 15, Swift Testing, SwiftUI, `dlopen`/`dlsym`, `codesign` with the hardened runtime.

**Spec:** `docs/superpowers/specs/2026-10-05-runtime-plugin-loading-design.md`

## Global Constraints

- The app executable must not link any plugin: after Task 4, `Package.swift`'s `MercuryControl` target has no plugin dependency and `nm build/MercuryControl.app/Contents/MacOS/MercuryControl | grep -c AeroSpacePlugin` is `0`.
- Done means: `grep -ri aerospace Sources/MercuryCore Sources/MercuryControl` returns nothing; `swift test` passes; `swift build` has no warnings; `scripts/build-app.sh` builds; `scripts/test-plugin-loading.sh` passes.
- A plugin target depends on the `MercuryPluginKit` **product** only — never MercuryCore or MercuryControl.
- The SDK is a `.dynamic` library product in `Packages/MercuryPluginKit`, built with `-enable-library-evolution`.
- `PluginSDK.version` is `1` (Int32). The entry symbol is exactly `mercury_plugin_entry`, signature `(Int32) -> UnsafeMutableRawPointer?`.
- Plugin bundles use the extension `.mercuryplugin`; manifest keys exactly as in spec §2.
- Persistence keys exactly `plugins.enabled` (`[String: Bool]`) and `plugins.order` (`[String]`).
- Parse budget warning threshold: 10 ms.
- `scripts/test-plugin-loading.sh` and `--list-plugins` never re-sign `build/MercuryControl.app` and never read or write `plugins.*` defaults.
- Baseline before starting: `swift test` → 127 core + 26 plugin tests pass (re-check the numbers at the start; acceptance is "all pass, count rose by the new @Test functions").
- Style: `///` doc comments on types and non-obvious members, short `//` comments for *why*, `// MARK: -` only where the file already uses it.
- Commit trailer, exactly: `Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>`
- Never `git add` the untracked `.claude/` or `.superpowers/` directories.

## Decisions made while planning (deviations from the spec text)

- `MercuryPluginKit.sdkVersion` in the spec becomes `PluginSDK.version`: a type named like the module would shadow the module name.
- The hardened runtime needs the `com.apple.security.device.audio-input` and `com.apple.security.device.camera` entitlements, or the microphone and camera stop working. Added in Task 1.
- Without a signing identity (ad-hoc build) the hardened runtime is skipped: Library Validation would otherwise refuse the app's own ad-hoc plugins.
- Library evolution makes `PluginResult` non-frozen, so the host's `@unknown default` lands in Task 1 (it doesn't compile without it), not Task 2.
- Status line "Turned on automatically (<Name> found)" shows on the launch it happened; afterwards an enabled, detected plugin reads "On · <Name> found". No extra persisted state.
- The Plugins tab uses a `List` (not a `Form`): `onMove` drag-reordering needs a list.

## File map

| File | Responsibility |
|---|---|
| `Packages/MercuryPluginKit/Package.swift` (new) | SDK package: dynamic product, library evolution |
| `Packages/MercuryPluginKit/Sources/MercuryPluginKit/*` (moved from `Sources/MercuryPluginKit/`) | SDK sources + README |
| `Packages/MercuryPluginKit/Sources/MercuryPluginKit/PluginEntry.swift` (new) | `PluginSDK.version`, `PluginEntry.export/unwrap` |
| `Resources/MercuryControl.entitlements` (new) | mic + camera under the hardened runtime |
| `Sources/MercuryCore/PluginManifest.swift` (new) | manifest parsing, `PluginManifestError`, `PluginDetector` |
| `Sources/MercuryCore/PluginRoster.swift` (new) | launch rules → decisions, saved choices, order |
| `Sources/MercuryCore/PluginLoader.swift` (new) | `PluginLoader` protocol, `PluginLoadError` |
| `Sources/Plugins/AeroSpace/AeroSpaceEntry.swift` (new) | the plugin's `mercury_plugin_entry` |
| `Sources/Plugins/AeroSpace/Info.plist` (new) | the AeroSpace manifest (excluded from the target, copied by build-app.sh) |
| `Sources/MercuryControl/InProcessPluginLoader.swift` (new) | `dlopen` loader |
| `Sources/MercuryControl/TimedPlugin.swift` (new) | parse-timing decorator |
| `Sources/MercuryControl/PluginRegistry.swift` (new) | scan, decide, load, active list, toggles, order, diagnostics |
| `Sources/MercuryControl/BuiltInPlugins.swift` | deleted (Task 4) |
| `Sources/MercuryControl/AppModel.swift`, `WindowDirectory.swift`, `MercuryControlApp.swift`, `SettingsWindow.swift`, `OverlayView.swift` | use the registry; Plugins tab; announcement |
| `scripts/build-app.sh` | embed SDK, bundle plugins, sign inside-out with the hardened runtime |
| `scripts/test-plugin-loading.sh` (new) | loading smoke test |
| `Tests/MercuryCoreTests/PluginEntryTests.swift`, `PluginRosterTests.swift` (new) | unit tests |
| `Tests/AeroSpacePluginTests/AeroSpaceEntryTests.swift` (new) | the real entry point |

---

### Task 1: SDK as a shared dynamic library; hardened runtime

**Files:**
- Move: `Sources/MercuryPluginKit/` → `Packages/MercuryPluginKit/Sources/MercuryPluginKit/`
- Create: `Packages/MercuryPluginKit/Package.swift`, `Resources/MercuryControl.entitlements`
- Modify: `Package.swift`, `Sources/MercuryControl/AppModel.swift` (`performPlugin` switch), `scripts/build-app.sh`

**Interfaces:**
- Produces: product `.product(name: "MercuryPluginKit", package: "MercuryPluginKit")`; `build/MercuryControl.app/Contents/Frameworks/libMercuryPluginKit.dylib`; app signed with `--options runtime` + entitlements when an identity exists.

- [ ] **Step 1: Move the SDK**

```bash
mkdir -p Packages/MercuryPluginKit/Sources
git mv Sources/MercuryPluginKit Packages/MercuryPluginKit/Sources/MercuryPluginKit
```

- [ ] **Step 2: Write `Packages/MercuryPluginKit/Package.swift`**

```swift
// swift-tools-version: 6.0
import PackageDescription

// The plugin SDK, in its own package so it builds as one shared dynamic library: the app and
// every plugin bundle link this single copy. (A target inside the app's package would be linked
// statically, giving the app and each plugin their own, incompatible copies of the types.)
let package = Package(
    name: "MercuryPluginKit",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "MercuryPluginKit", type: .dynamic, targets: ["MercuryPluginKit"]),
    ],
    targets: [
        // Library evolution: additions to the SDK don't break plugins built against an earlier one.
        .target(
            name: "MercuryPluginKit",
            exclude: ["README.md"],
            swiftSettings: [.unsafeFlags(["-enable-library-evolution"])]
        ),
    ]
)
```

- [ ] **Step 3: Point the root `Package.swift` at it**

Replace the whole file with:

```swift
// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "MercuryControl",
    platforms: [.macOS(.v15)],
    dependencies: [
        .package(url: "https://github.com/FluidInference/FluidAudio.git", from: "0.17.4"),
        // The plugin SDK: the only module a plugin may import (see its Package.swift).
        .package(path: "Packages/MercuryPluginKit"),
    ],
    targets: [
        // Pure, testable logic: status state machine, command parsing and matching.
        .target(name: "MercuryCore", dependencies: [.product(name: "MercuryPluginKit", package: "MercuryPluginKit")]),
        // AeroSpace window-manager control, as a plugin: depends on the SDK only.
        .target(
            name: "AeroSpacePlugin",
            dependencies: [.product(name: "MercuryPluginKit", package: "MercuryPluginKit")],
            path: "Sources/Plugins/AeroSpace"
        ),
        // The menu-bar app: overlay, permissions, hotkey, audio, accessibility.
        .executableTarget(
            name: "MercuryControl",
            dependencies: [
                "MercuryCore",
                .product(name: "MercuryPluginKit", package: "MercuryPluginKit"),
                "AeroSpacePlugin",
                .product(name: "FluidAudio", package: "FluidAudio"),
            ],
            // The SDK dylib ships in Contents/Frameworks. Must be set at link time: there's no
            // header room to add it to the binary afterwards.
            linkerSettings: [.unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"])]
        ),
        .testTarget(
            name: "MercuryCoreTests",
            dependencies: ["MercuryCore", .product(name: "MercuryPluginKit", package: "MercuryPluginKit")]
        ),
        .testTarget(
            name: "AeroSpacePluginTests",
            dependencies: ["AeroSpacePlugin", "MercuryCore", .product(name: "MercuryPluginKit", package: "MercuryPluginKit")]
        ),
    ]
)
```

- [ ] **Step 4: Build and see what library evolution demands**

Run: `swift build 2>&1 | grep -E "error|warning" | head`
Expected: an error (or warning) in `Sources/MercuryControl/AppModel.swift` `performPlugin`: the `switch result` over `PluginResult` is no longer exhaustive (non-frozen enum from a resilient module). Nothing else.

- [ ] **Step 5: Add the `@unknown default`**

In `AppModel.performPlugin`, after the `case .failed(let message):` branch, add:

```swift
        @unknown default:
            // A newer SDK's result this app doesn't know: treat it as a failure.
            show(Feedback(heard: text, result: "\(plugin.displayName) answered in a way this version doesn't understand", succeeded: false))
            send(.failed("Unknown plugin result"))
```

- [ ] **Step 6: Entitlements file** — `Resources/MercuryControl.entitlements`:

```xml
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<!-- The hardened runtime blocks the microphone and camera without these. -->
	<key>com.apple.security.device.audio-input</key>
	<true/>
	<key>com.apple.security.device.camera</key>
	<true/>
</dict>
</plist>
```

- [ ] **Step 7: `scripts/build-app.sh`** — replace everything from `cp Resources/Info.plist "$APP/Contents/Info.plist"` to the end with:

```bash
cp Resources/Info.plist "$APP/Contents/Info.plist"

# The plugin SDK is one shared library: the app and every plugin link this copy.
mkdir -p "$APP/Contents/Frameworks"
cp "$BIN_DIR/libMercuryPluginKit.dylib" "$APP/Contents/Frameworks/"

# Sign with a stable identity when available so Accessibility/Microphone grants survive
# rebuilds; ad-hoc signatures change every build and macOS forgets the grant.
IDENTITY="$(security find-identity -v -p codesigning | awk -F'"' '/Apple Development|Developer ID Application/ {print $2; exit}')"
if [[ -n "$IDENTITY" ]]; then
  # Hardened runtime, as a release will have: Library Validation then loads only plugins
  # signed by this same team.
  SIGN=(--force --sign "$IDENTITY" --options runtime)
  ENTITLEMENTS=(--entitlements Resources/MercuryControl.entitlements)
else
  # Ad hoc: no hardened runtime, which would refuse the app's own ad-hoc-signed plugins.
  SIGN=(--force --sign -)
  ENTITLEMENTS=()
fi
# Inside out: nested code first, the app last.
codesign "${SIGN[@]}" "$APP/Contents/Frameworks/libMercuryPluginKit.dylib"
# (The odd expansion keeps an empty array legal under `set -u` in macOS's bash 3.2.)
codesign "${SIGN[@]}" ${ENTITLEMENTS[@]+"${ENTITLEMENTS[@]}"} "$APP"
echo "Built $APP (signed: ${IDENTITY:-ad-hoc})"

if [[ " $* " == *" --run "* ]]; then
  pkill -x MercuryControl 2>/dev/null || true
  open "$APP"
fi
```

- [ ] **Step 8: Verify**

```bash
swift build 2>&1 | grep -ci warning        # expect 0
swift test 2>&1 | grep "Test run with"     # expect both runs pass, same counts as baseline
scripts/build-app.sh
otool -L build/MercuryControl.app/Contents/MacOS/MercuryControl | grep MercuryPluginKit   # @rpath/libMercuryPluginKit.dylib
codesign -dv build/MercuryControl.app 2>&1 | grep flags                                    # flags=0x10000(runtime)
codesign -d --entitlements - build/MercuryControl.app 2>&1 | grep -c "device\."           # 2
scripts/build-app.sh debug --run; sleep 4; grep -E "Engine ready|ERROR" ~/Library/Logs/MercuryControl.log | tail -3
```
Expected: app launches; log shows `Engine ready; microphone on unless muted` and no new errors.

- [ ] **Step 9: Commit**

```bash
git add -A Packages Package.swift Sources Resources/MercuryControl.entitlements scripts/build-app.sh
git commit -m "Plugin SDK becomes a shared dynamic library; hardened runtime

Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>"
```

---

### Task 2: SDK version and entry point

**Files:**
- Create: `Packages/MercuryPluginKit/Sources/MercuryPluginKit/PluginEntry.swift`, `Sources/Plugins/AeroSpace/AeroSpaceEntry.swift`
- Test: `Tests/MercuryCoreTests/PluginEntryTests.swift`, `Tests/AeroSpacePluginTests/AeroSpaceEntryTests.swift`

**Interfaces:**
- Consumes: `FakePlugin` (in `Tests/MercuryCoreTests/PluginParsingTests.swift`: `FakePlugin(_ id:, triggers:, verbs: = [], claim:)`).
- Produces: `public enum PluginSDK { public static let version: Int32 }`; `public enum PluginEntry { public static let symbol: String; public static func export(_: any MercuryPlugin, hostSDKVersion: Int32) -> UnsafeMutableRawPointer?; public static func unwrap(_: UnsafeMutableRawPointer) -> (any MercuryPlugin)? }`; AeroSpace's `public func mercuryPluginEntry(_ hostSDKVersion: Int32) -> UnsafeMutableRawPointer?` exported as `mercury_plugin_entry`.

- [ ] **Step 1: Failing tests**

`Tests/MercuryCoreTests/PluginEntryTests.swift`:
```swift
import Foundation
import MercuryPluginKit
import Testing

@Suite struct PluginEntryTests {
    private let plugin = FakePlugin("fake", triggers: []) { _ in nil }

    @Test func roundTrips() {
        let pointer = PluginEntry.export(plugin, hostSDKVersion: PluginSDK.version)
        #expect(pointer.flatMap(PluginEntry.unwrap)?.id == "fake")
    }

    @Test func refusesAnotherSDKVersion() {
        #expect(PluginEntry.export(plugin, hostSDKVersion: PluginSDK.version + 1) == nil)
    }

    @Test func refusesObjectsThatAreNotPlugins() {
        #expect(PluginEntry.unwrap(Unmanaged.passRetained(NSObject()).toOpaque()) == nil)
    }

    @Test func entrySymbolName() {
        #expect(PluginEntry.symbol == "mercury_plugin_entry")
        #expect(PluginSDK.version == 1)
    }
}
```

`Tests/AeroSpacePluginTests/AeroSpaceEntryTests.swift`:
```swift
import MercuryPluginKit
import Testing
@testable import AeroSpacePlugin

@Suite struct AeroSpaceEntryTests {
    @Test func entryPointHandsOverThePlugin() {
        let plugin = mercuryPluginEntry(PluginSDK.version).flatMap(PluginEntry.unwrap)
        #expect(plugin?.id == "aerospace")
    }

    @Test func entryPointRefusesAnotherSDK() {
        #expect(mercuryPluginEntry(PluginSDK.version + 1) == nil)
    }
}
```

- [ ] **Step 2: Run to verify failure**

Run: `swift test --filter "PluginEntryTests|AeroSpaceEntryTests" 2>&1 | grep error: | head -3`
Expected: `cannot find 'PluginEntry' in scope` / `cannot find 'mercuryPluginEntry' in scope`.

- [ ] **Step 3: `Packages/MercuryPluginKit/Sources/MercuryPluginKit/PluginEntry.swift`**

```swift
/// The plugin SDK's major version. Additions keep it; removals or changes bump it, and the app
/// refuses plugins built for another major version.
public enum PluginSDK {
    public static let version: Int32 = 1
}

/// How a plugin bundle hands its plugin to the app: one C function, `mercury_plugin_entry`, that
/// returns `export(...)`.
///
///     @_cdecl("mercury_plugin_entry")
///     public func mercuryPluginEntry(_ hostSDKVersion: Int32) -> UnsafeMutableRawPointer? {
///         PluginEntry.export(MyPlugin(), hostSDKVersion: hostSDKVersion)
///     }
public enum PluginEntry {
    /// The C symbol the app looks up in a plugin's library.
    public static let symbol = "mercury_plugin_entry"

    /// A retained, opaque handle to the plugin, or nil if the app speaks another SDK version.
    public static func export(_ plugin: any MercuryPlugin, hostSDKVersion: Int32) -> UnsafeMutableRawPointer? {
        guard hostSDKVersion == PluginSDK.version else { return nil }
        return Unmanaged.passRetained(PluginBox(plugin)).toOpaque()
    }

    /// The app's side: takes ownership of a handle from `export`. Nil if it holds something else.
    /// The pointer must come from an `export` (any retained object pointer is safe; nothing else is).
    public static func unwrap(_ pointer: UnsafeMutableRawPointer) -> (any MercuryPlugin)? {
        (Unmanaged<AnyObject>.fromOpaque(pointer).takeRetainedValue() as? PluginBox)?.plugin
    }
}

/// A class around the existential, so it can travel as one retained pointer.
private final class PluginBox: Sendable {
    let plugin: any MercuryPlugin

    init(_ plugin: any MercuryPlugin) { self.plugin = plugin }
}
```

`Sources/Plugins/AeroSpace/AeroSpaceEntry.swift`:
```swift
import MercuryPluginKit

/// The bundle's entry point: Mercury Control looks this up after loading the library.
@_cdecl("mercury_plugin_entry")
public func mercuryPluginEntry(_ hostSDKVersion: Int32) -> UnsafeMutableRawPointer? {
    PluginEntry.export(AeroSpacePlugin(), hostSDKVersion: hostSDKVersion)
}
```

- [ ] **Step 4: Run tests**

Run: `swift test 2>&1 | grep -E "Test run with|✘"` — expect all pass (+4 core, +2 plugin). `swift build 2>&1 | grep -ci warning` → 0.

- [ ] **Step 5: Commit**

```bash
git add Packages/MercuryPluginKit/Sources/MercuryPluginKit/PluginEntry.swift Sources/Plugins/AeroSpace/AeroSpaceEntry.swift Tests/MercuryCoreTests/PluginEntryTests.swift Tests/AeroSpacePluginTests/AeroSpaceEntryTests.swift
git commit -m "Plugin SDK version and the mercury_plugin_entry entry point

Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>"
```

---

### Task 3: Manifest, detection, roster, loader protocol (MercuryCore)

**Files:**
- Create: `Sources/MercuryCore/PluginManifest.swift`, `Sources/MercuryCore/PluginRoster.swift`, `Sources/MercuryCore/PluginLoader.swift`
- Test: `Tests/MercuryCoreTests/PluginRosterTests.swift`

**Interfaces:**
- Produces (all `public`, module MercuryCore):
  - `struct PluginManifest: Equatable, Sendable { id, name, summary, version, executableName: String; sdkVersion: Int; detectExecutables, detectBundleIdentifiers: [String]; bundleURL: URL; var executableURL: URL; init(infoPlist: [String: Any], bundleURL: URL) throws }`
  - `enum PluginManifestError: Error, Equatable, CustomStringConvertible { case missing(String), wrongType(String) }`
  - `enum PluginDetector { static func isDetected(_: PluginManifest, fileExists: (String) -> Bool, appInstalled: (String) -> Bool) -> Bool }`
  - `enum PluginRoster` with `struct Entry { manifest; detected }`, `enum State { on(automatically: Bool), off, needsUpdate, duplicate }`, `struct Decision { entry; state }`, `struct Resolution { decisions; enabled: [String: Bool]; order: [String] }`, `static func resolve(_ entries: [Entry], hostSDKVersion: Int, savedEnabled: [String: Bool], savedOrder: [String]) -> Resolution`
  - `protocol PluginLoader: Sendable { func load(_ manifest: PluginManifest) throws -> any MercuryPlugin }`
  - `enum PluginLoadError: Error, Equatable, CustomStringConvertible { case openFailed(String), missingEntryPoint, refused, idMismatch(manifest: String, plugin: String) }`

- [ ] **Step 1: Failing tests** — `Tests/MercuryCoreTests/PluginRosterTests.swift`:

```swift
import Foundation
import Testing
@testable import MercuryCore

private let bundleURL = URL(fileURLWithPath: "/Applications/Mercury Control.app/Contents/PlugIns/AeroSpace.mercuryplugin")

private func validPlist() -> [String: Any] {
    [
        "CFBundleExecutable": "AeroSpace",
        "CFBundleShortVersionString": "1.0.0",
        "MercuryPlugin": [
            "ID": "aerospace", "Name": "AeroSpace", "Summary": "Workspaces and layouts", "SDKVersion": 1,
            "Detect": ["Executables": ["/opt/homebrew/bin/aerospace"], "BundleIdentifiers": ["bobko.aerospace"]],
        ] as [String: Any],
    ]
}

private func withPlugin(_ change: (inout [String: Any]) -> Void) -> [String: Any] {
    var plist = validPlist()
    var plugin = plist["MercuryPlugin"] as! [String: Any]
    change(&plugin)
    plist["MercuryPlugin"] = plugin
    return plist
}

@Suite struct PluginManifestTests {
    @Test func parsesAValidManifest() throws {
        let m = try PluginManifest(infoPlist: validPlist(), bundleURL: bundleURL)
        #expect(m.id == "aerospace")
        #expect(m.name == "AeroSpace")
        #expect(m.summary == "Workspaces and layouts")
        #expect(m.version == "1.0.0")
        #expect(m.sdkVersion == 1)
        #expect(m.detectExecutables == ["/opt/homebrew/bin/aerospace"])
        #expect(m.detectBundleIdentifiers == ["bobko.aerospace"])
        #expect(m.executableURL.path == bundleURL.path + "/Contents/MacOS/AeroSpace")
    }

    @Test func detectIsOptional() throws {
        let m = try PluginManifest(infoPlist: withPlugin { $0["Detect"] = nil }, bundleURL: bundleURL)
        #expect(m.detectExecutables.isEmpty && m.detectBundleIdentifiers.isEmpty)
    }

    @Test func namesTheMissingKey() {
        var noExecutable = validPlist()
        noExecutable["CFBundleExecutable"] = nil
        #expect(throws: PluginManifestError.missing("CFBundleExecutable")) { try PluginManifest(infoPlist: noExecutable, bundleURL: bundleURL) }
        var noPlugin = validPlist()
        noPlugin["MercuryPlugin"] = nil
        #expect(throws: PluginManifestError.missing("MercuryPlugin")) { try PluginManifest(infoPlist: noPlugin, bundleURL: bundleURL) }
        #expect(throws: PluginManifestError.missing("MercuryPlugin.ID")) {
            try PluginManifest(infoPlist: withPlugin { $0["ID"] = nil }, bundleURL: bundleURL)
        }
    }

    @Test func namesTheWrongType() {
        #expect(throws: PluginManifestError.wrongType("MercuryPlugin.SDKVersion")) {
            try PluginManifest(infoPlist: withPlugin { $0["SDKVersion"] = "1" }, bundleURL: bundleURL)
        }
        #expect(throws: PluginManifestError.wrongType("MercuryPlugin.Detect.Executables")) {
            try PluginManifest(infoPlist: withPlugin { $0["Detect"] = ["Executables": "/opt/homebrew/bin/aerospace"] }, bundleURL: bundleURL)
        }
    }

    @Test func describesErrors() {
        #expect(PluginManifestError.missing("MercuryPlugin.ID").description == "missing MercuryPlugin.ID")
        #expect(PluginManifestError.wrongType("MercuryPlugin.SDKVersion").description == "MercuryPlugin.SDKVersion has the wrong type")
    }
}

@Suite struct PluginDetectorTests {
    private let manifest = try! PluginManifest(infoPlist: validPlist(), bundleURL: bundleURL)

    @Test func byExecutable() {
        #expect(PluginDetector.isDetected(manifest, fileExists: { $0 == "/opt/homebrew/bin/aerospace" }, appInstalled: { _ in false }))
    }

    @Test func byBundleIdentifier() {
        #expect(PluginDetector.isDetected(manifest, fileExists: { _ in false }, appInstalled: { $0 == "bobko.aerospace" }))
    }

    @Test func notDetected() {
        #expect(!PluginDetector.isDetected(manifest, fileExists: { _ in false }, appInstalled: { _ in false }))
    }
}

@Suite struct PluginRosterTests {
    private func entry(_ id: String, name: String? = nil, sdk: Int = 1, detected: Bool = false, file: String? = nil) -> PluginRoster.Entry {
        let plist = withPlugin {
            $0["ID"] = id
            $0["Name"] = name ?? id.capitalized
            $0["SDKVersion"] = sdk
        }
        let url = URL(fileURLWithPath: "/P/\(file ?? id).mercuryplugin")
        return PluginRoster.Entry(manifest: try! PluginManifest(infoPlist: plist, bundleURL: url), detected: detected)
    }

    private func states(_ r: PluginRoster.Resolution) -> [String] {
        r.decisions.map { d in
            switch d.state {
            case .on(let automatically): "\(d.entry.manifest.id):on\(automatically ? "(auto)" : "")"
            case .off: "\(d.entry.manifest.id):off"
            case .needsUpdate: "\(d.entry.manifest.id):needsUpdate"
            case .duplicate: "\(d.entry.manifest.id):duplicate"
            }
        }
    }

    @Test func aSavedChoiceWins() {
        let r = PluginRoster.resolve([entry("a", detected: true), entry("b")], hostSDKVersion: 1,
                                     savedEnabled: ["a": false, "b": true], savedOrder: ["a", "b"])
        #expect(states(r) == ["a:off", "b:on"])
        #expect(r.enabled == ["a": false, "b": true])
    }

    @Test func detectionTurnsAPluginOnOnceAndSavesIt() {
        let r = PluginRoster.resolve([entry("a", detected: true)], hostSDKVersion: 1, savedEnabled: [:], savedOrder: [])
        #expect(states(r) == ["a:on(auto)"])
        #expect(r.enabled == ["a": true])
        // Next launch: the saved choice, not detection.
        let again = PluginRoster.resolve([entry("a", detected: true)], hostSDKVersion: 1, savedEnabled: r.enabled, savedOrder: r.order)
        #expect(states(again) == ["a:on"])
    }

    @Test func undetectedStaysOffAndUnsaved() {
        let r = PluginRoster.resolve([entry("a")], hostSDKVersion: 1, savedEnabled: [:], savedOrder: [])
        #expect(states(r) == ["a:off"])
        #expect(r.enabled.isEmpty)
    }

    @Test func refusesAnotherSDKVersionAndDuplicates() {
        let r = PluginRoster.resolve([entry("a", file: "a1"), entry("a", file: "a2"), entry("b", sdk: 2)], hostSDKVersion: 1,
                                     savedEnabled: ["a": true, "b": true], savedOrder: [])
        #expect(states(r) == ["a:on", "a:duplicate", "b:needsUpdate"])
        #expect(r.order == ["a"])
        #expect(r.decisions[1].entry.manifest.bundleURL.lastPathComponent == "a2.mercuryplugin")
    }

    @Test func orderKeepsSavedDropsMissingAppendsNewByName() {
        let r = PluginRoster.resolve([entry("zed", name: "Zed"), entry("c", name: "Charlie"), entry("b", name: "Bravo"), entry("a", name: "Alpha")],
                                     hostSDKVersion: 1, savedEnabled: [:], savedOrder: ["c", "gone", "zed"])
        #expect(r.order == ["c", "zed", "a", "b"])
        #expect(r.decisions.map(\.entry.manifest.id) == ["c", "zed", "a", "b"])
    }
}

@Suite struct PluginLoadErrorTests {
    @Test func describesErrors() {
        #expect(PluginLoadError.missingEntryPoint.description == "it has no mercury_plugin_entry function")
        #expect(PluginLoadError.refused.description == "it doesn't support this version of Mercury Control")
        #expect(PluginLoadError.idMismatch(manifest: "a", plugin: "b").description == "its manifest says “a” but its code says “b”")
        #expect(PluginLoadError.openFailed("bad").description == "bad")
    }
}
```

- [ ] **Step 2: Run to verify failure**

Run: `swift test --filter "PluginManifestTests|PluginDetectorTests|PluginRosterTests|PluginLoadErrorTests" 2>&1 | grep error: | head -3`
Expected: `cannot find 'PluginManifest' in scope` (etc.).

- [ ] **Step 3: `Sources/MercuryCore/PluginManifest.swift`**

```swift
import Foundation

/// A plugin bundle's manifest: its `Info.plist`, read without loading any of its code.
public struct PluginManifest: Equatable, Sendable {
    public let id: String
    public let name: String
    public let summary: String
    public let version: String
    /// The SDK major version the plugin was built against.
    public let sdkVersion: Int
    public let executableName: String
    /// Absolute paths; any that exists means the plugin's app is here.
    public let detectExecutables: [String]
    /// Any of these apps installed means the plugin's app is here.
    public let detectBundleIdentifiers: [String]
    public let bundleURL: URL

    /// The plugin's library inside the bundle.
    public var executableURL: URL { bundleURL.appending(path: "Contents/MacOS/\(executableName)") }

    public init(infoPlist: [String: Any], bundleURL: URL) throws {
        executableName = try Self.string(infoPlist, "CFBundleExecutable", at: "CFBundleExecutable")
        version = try Self.string(infoPlist, "CFBundleShortVersionString", at: "CFBundleShortVersionString")
        guard let pluginValue = infoPlist["MercuryPlugin"] else { throw PluginManifestError.missing("MercuryPlugin") }
        guard let plugin = pluginValue as? [String: Any] else { throw PluginManifestError.wrongType("MercuryPlugin") }
        id = try Self.string(plugin, "ID", at: "MercuryPlugin.ID")
        name = try Self.string(plugin, "Name", at: "MercuryPlugin.Name")
        summary = try Self.string(plugin, "Summary", at: "MercuryPlugin.Summary")
        guard let sdk = plugin["SDKVersion"] else { throw PluginManifestError.missing("MercuryPlugin.SDKVersion") }
        guard let sdkVersion = sdk as? Int else { throw PluginManifestError.wrongType("MercuryPlugin.SDKVersion") }
        self.sdkVersion = sdkVersion
        var detect: [String: Any] = [:]
        if let value = plugin["Detect"] {
            guard let dictionary = value as? [String: Any] else { throw PluginManifestError.wrongType("MercuryPlugin.Detect") }
            detect = dictionary
        }
        detectExecutables = try Self.strings(detect, "Executables", at: "MercuryPlugin.Detect.Executables")
        detectBundleIdentifiers = try Self.strings(detect, "BundleIdentifiers", at: "MercuryPlugin.Detect.BundleIdentifiers")
        self.bundleURL = bundleURL
    }

    private static func string(_ dictionary: [String: Any], _ key: String, at path: String) throws -> String {
        guard let value = dictionary[key] else { throw PluginManifestError.missing(path) }
        guard let string = value as? String else { throw PluginManifestError.wrongType(path) }
        return string
    }

    /// Optional lists: absent means empty.
    private static func strings(_ dictionary: [String: Any], _ key: String, at path: String) throws -> [String] {
        guard let value = dictionary[key] else { return [] }
        guard let list = value as? [String] else { throw PluginManifestError.wrongType(path) }
        return list
    }
}

/// What's wrong with a manifest, naming the key ("MercuryPlugin.SDKVersion").
public enum PluginManifestError: Error, Equatable, CustomStringConvertible {
    case missing(String)
    case wrongType(String)

    public var description: String {
        switch self {
        case .missing(let key): "missing \(key)"
        case .wrongType(let key): "\(key) has the wrong type"
        }
    }
}

/// Whether a plugin's app is on this Mac, from the manifest alone — no plugin code runs.
public enum PluginDetector {
    public static func isDetected(_ manifest: PluginManifest, fileExists: (String) -> Bool, appInstalled: (String) -> Bool) -> Bool {
        manifest.detectExecutables.contains(where: fileExists) || manifest.detectBundleIdentifiers.contains(where: appInstalled)
    }
}
```

- [ ] **Step 4: `Sources/MercuryCore/PluginRoster.swift`**

```swift
/// The launch rules: which plugins are on, which are refused, and the priority order.
public enum PluginRoster {
    public struct Entry: Equatable, Sendable {
        public let manifest: PluginManifest
        /// Whether the plugin's app is on this Mac (`PluginDetector`).
        public let detected: Bool

        public init(manifest: PluginManifest, detected: Bool) {
            self.manifest = manifest
            self.detected = detected
        }
    }

    public enum State: Equatable, Sendable {
        /// `automatically`: switched on this launch because its app was detected.
        case on(automatically: Bool)
        case off
        /// Built for another SDK major version; not loaded.
        case needsUpdate
        /// Another plugin found earlier has the same ID; not loaded.
        case duplicate
    }

    public struct Decision: Equatable, Sendable {
        public let entry: Entry
        public let state: State
    }

    public struct Resolution: Equatable, Sendable {
        /// Usable plugins in priority order, then refused ones in the order found.
        public let decisions: [Decision]
        /// The choices to save: the saved ones plus any made automatically now.
        public let enabled: [String: Bool]
        /// The priority order to save: usable plugin IDs only.
        public let order: [String]
    }

    /// `entries` in the order found (bundle path order). A saved choice wins; otherwise a detected
    /// plugin is switched on and that is saved, so it happens once; otherwise it's off.
    public static func resolve(_ entries: [Entry], hostSDKVersion: Int, savedEnabled: [String: Bool], savedOrder: [String]) -> Resolution {
        var seen: Set<String> = []
        var usable: [Entry] = []
        var refused: [Decision] = []
        for entry in entries {
            let id = entry.manifest.id
            guard seen.insert(id).inserted else {
                refused.append(Decision(entry: entry, state: .duplicate))
                continue
            }
            guard entry.manifest.sdkVersion == hostSDKVersion else {
                refused.append(Decision(entry: entry, state: .needsUpdate))
                continue
            }
            usable.append(entry)
        }

        var enabled = savedEnabled
        var decided: [String: Decision] = [:]
        for entry in usable {
            let id = entry.manifest.id
            let state: State
            if let choice = savedEnabled[id] {
                state = choice ? .on(automatically: false) : .off
            } else if entry.detected {
                state = .on(automatically: true)
                enabled[id] = true
            } else {
                state = .off
            }
            decided[id] = Decision(entry: entry, state: state)
        }

        var order: [String] = []
        for id in savedOrder where decided[id] != nil && !order.contains(id) { order.append(id) }
        let new = usable.filter { !order.contains($0.manifest.id) }
            .sorted { ($0.manifest.name, $0.manifest.id) < ($1.manifest.name, $1.manifest.id) }
        order += new.map(\.manifest.id)
        return Resolution(decisions: order.compactMap { decided[$0] } + refused, enabled: enabled, order: order)
    }
}
```

- [ ] **Step 5: `Sources/MercuryCore/PluginLoader.swift`**

```swift
import MercuryPluginKit

/// Turns a manifest into a running plugin. The app loads in-process today; a separate-process
/// loader that returns a proxy plugin can sit behind this same protocol later.
public protocol PluginLoader: Sendable {
    func load(_ manifest: PluginManifest) throws -> any MercuryPlugin
}

public enum PluginLoadError: Error, Equatable, CustomStringConvertible {
    /// The library wouldn't load (bad signature, missing file…); the reason as shown to the user.
    case openFailed(String)
    case missingEntryPoint
    /// The entry point returned nothing: the plugin doesn't support this SDK version.
    case refused
    case idMismatch(manifest: String, plugin: String)

    public var description: String {
        switch self {
        case .openFailed(let reason): reason
        case .missingEntryPoint: "it has no mercury_plugin_entry function"
        case .refused: "it doesn't support this version of Mercury Control"
        case .idMismatch(let manifest, let plugin): "its manifest says “\(manifest)” but its code says “\(plugin)”"
        }
    }
}
```

- [ ] **Step 6: Run tests**

Run: `swift test 2>&1 | grep -E "Test run with|✘"` — all pass (+14 core tests). `swift build 2>&1 | grep -ci warning` → 0.

- [ ] **Step 7: Commit**

```bash
git add Sources/MercuryCore/PluginManifest.swift Sources/MercuryCore/PluginRoster.swift Sources/MercuryCore/PluginLoader.swift Tests/MercuryCoreTests/PluginRosterTests.swift
git commit -m "Plugin manifests, detection, launch rules and the loader protocol

Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>"
```

---

### Task 4: Load plugins at runtime

**Files:**
- Create: `Sources/Plugins/AeroSpace/Info.plist`, `Sources/MercuryControl/InProcessPluginLoader.swift`, `Sources/MercuryControl/TimedPlugin.swift`, `Sources/MercuryControl/PluginRegistry.swift`, `scripts/test-plugin-loading.sh`
- Delete: `Sources/MercuryControl/BuiltInPlugins.swift`
- Modify: `Package.swift`, `Sources/MercuryControl/AppModel.swift`, `Sources/MercuryControl/WindowDirectory.swift`, `Sources/MercuryControl/MercuryControlApp.swift`, `scripts/build-app.sh`

**Interfaces:**
- Consumes: Task 2 `PluginSDK`, `PluginEntry`; Task 3 `PluginManifest`, `PluginDetector`, `PluginRoster`, `PluginLoader`, `PluginLoadError`; existing `Log`, `PluginRunner`, `AppPluginHost`.
- Produces (MercuryControl, used by Task 5):
  - `@MainActor @Observable final class PluginRegistry` with `static let shared`, `func start(pluginsURL: URL? = Bundle.main.builtInPlugInsURL, defaults: UserDefaults = .standard)`, `private(set) var rows: [Row]`, `var orderedRows: [Row]`, `var problemRows: [Row]`, `private(set) var active: [any MercuryPlugin]`, `private(set) var turnedOnAutomatically: [String]`, `var windowProvider: (any WindowProvider)?`, `func plugin(id: String) -> (any MercuryPlugin)?`, `func setEnabled(_ pluginID: String, _ on: Bool)`, `func move(fromOffsets: IndexSet, toOffset: Int)`, `static func diagnose(pluginsURL: URL?) -> String`
  - `PluginRegistry.Row: Identifiable, Equatable` with `id` (bundle file name), `pluginID`, `name`, `version`, `summary`, `status: Status`, `isOn`, `canToggle`, `hasProblem`, `statusText`
  - `WindowDirectory.provider` becomes `@MainActor static var`.
  - App flag `--list-plugins`.

- [ ] **Step 1: The AeroSpace manifest** — `Sources/Plugins/AeroSpace/Info.plist`:

First confirm AeroSpace's bundle ID: `osascript -e 'id of app "AeroSpace"'` (expected `bobko.aerospace`; if it prints something else, use that value below).

```xml
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleIdentifier</key>
	<string>com.mercurycontrol.plugin.aerospace</string>
	<key>CFBundleName</key>
	<string>AeroSpace</string>
	<key>CFBundleExecutable</key>
	<string>AeroSpace</string>
	<key>CFBundlePackageType</key>
	<string>BNDL</string>
	<key>CFBundleShortVersionString</key>
	<string>1.0.0</string>
	<key>CFBundleVersion</key>
	<string>1</string>
	<key>MercuryPlugin</key>
	<dict>
		<key>ID</key>
		<string>aerospace</string>
		<key>Name</key>
		<string>AeroSpace</string>
		<key>Summary</key>
		<string>Workspaces, layouts and window moves for the AeroSpace tiling window manager</string>
		<key>SDKVersion</key>
		<integer>1</integer>
		<key>Detect</key>
		<dict>
			<key>Executables</key>
			<array>
				<string>/opt/homebrew/bin/aerospace</string>
				<string>/usr/local/bin/aerospace</string>
			</array>
			<key>BundleIdentifiers</key>
			<array>
				<string>bobko.aerospace</string>
			</array>
		</dict>
	</dict>
</dict>
</plist>
```

- [ ] **Step 2: `Package.swift`** — three edits:
  1. After `platforms: [.macOS(.v15)],` add:
     ```swift
         products: [
             // Each plugin is its own dynamic library; scripts/build-app.sh wraps it into
             // Contents/PlugIns/<Name>.mercuryplugin. The app never links one.
             .library(name: "AeroSpacePlugin", type: .dynamic, targets: ["AeroSpacePlugin"]),
         ],
     ```
  2. In the `AeroSpacePlugin` target add `exclude: ["Info.plist"],` after `path: "Sources/Plugins/AeroSpace"` (with a comma before it).
  3. Remove `"AeroSpacePlugin",` from `MercuryControl`'s dependencies.

- [ ] **Step 3: `Sources/MercuryControl/InProcessPluginLoader.swift`**

```swift
import Darwin
import MercuryCore
import MercuryPluginKit

/// Loads a plugin bundle's library into this process and calls its entry point. Libraries are
/// never closed: Swift code can't be safely unloaded, so a switched-off plugin stays in memory
/// until relaunch.
struct InProcessPluginLoader: PluginLoader {
    func load(_ manifest: PluginManifest) throws -> any MercuryPlugin {
        guard let handle = dlopen(manifest.executableURL.path, RTLD_NOW | RTLD_LOCAL) else {
            throw PluginLoadError.openFailed(Self.reason(dlerror().map { String(cString: $0) } ?? "unknown error"))
        }
        guard let symbol = dlsym(handle, PluginEntry.symbol) else { throw PluginLoadError.missingEntryPoint }
        typealias Entry = @convention(c) (Int32) -> UnsafeMutableRawPointer?
        let entry = unsafeBitCast(symbol, to: Entry.self)
        guard let pointer = entry(PluginSDK.version), let plugin = PluginEntry.unwrap(pointer) else {
            throw PluginLoadError.refused
        }
        guard plugin.id == manifest.id else { throw PluginLoadError.idMismatch(manifest: manifest.id, plugin: plugin.id) }
        return plugin
    }

    /// dlerror's text, made readable: Library Validation refusals become one plain sentence.
    static func reason(_ dlerror: String) -> String {
        if dlerror.contains("Team ID") || dlerror.contains("code signature") {
            return "it isn't signed by the same developer as Mercury Control"
        }
        return dlerror
    }
}
```

- [ ] **Step 4: `Sources/MercuryControl/TimedPlugin.swift`**

```swift
import MercuryPluginKit

/// Forwards to a loaded plugin, logging any `parse` slower than 10 ms: parsing runs on the main
/// thread for every phrase, and these numbers will set the limit for third-party plugins.
struct TimedPlugin: MercuryPlugin {
    let base: any MercuryPlugin
    let log: Log

    var id: String { base.id }
    var displayName: String { base.displayName }
    var triggerWords: Set<String> { base.triggerWords }
    var verbs: [String] { base.verbs }
    var windowProvider: (any WindowProvider)? { base.windowProvider }

    func parse(_ utterance: Utterance) -> PluginCommand? {
        let start = ContinuousClock.now
        let command = base.parse(utterance)
        let elapsed = ContinuousClock.now - start
        if elapsed > .milliseconds(10) { log.info("Slow parse: \(base.id) took \(elapsed) for “\(utterance.transcript)”") }
        return command
    }

    func perform(_ command: PluginCommand, host: any PluginHost) async -> PluginResult {
        await base.perform(command, host: host)
    }
}
```

- [ ] **Step 5: `Sources/MercuryControl/PluginRegistry.swift`**

```swift
import AppKit
import MercuryCore
import MercuryPluginKit
import Observation

/// The plugins in Contents/PlugIns: which exist, which are on, and the loaded ones in priority
/// order. Replaces a compiled-in plugin list; everything that asks plugins goes through `active`.
@MainActor @Observable
final class PluginRegistry {
    static let shared = PluginRegistry()

    struct Row: Identifiable, Equatable {
        enum Status: Equatable {
            /// `automatically`: switched on at this launch because its app was found.
            case on(automatically: Bool, detected: Bool)
            case off(detected: Bool)
            case failed(String)
            case needsUpdate(pluginSDK: Int)
            case broken(String)
            case duplicate
        }

        /// The bundle's file name: unique even when two bundles claim one plugin ID.
        let id: String
        let pluginID: String
        let name: String
        let version: String
        let summary: String
        var status: Status

        var isOn: Bool {
            switch status {
            case .on, .failed: true
            default: false
            }
        }

        var canToggle: Bool {
            switch status {
            case .on, .off: true
            default: false
            }
        }

        var hasProblem: Bool { !canToggle }

        var statusText: String {
            switch status {
            case .on(let automatically, let detected):
                automatically ? "Turned on automatically (\(name) found)" : detected ? "On · \(name) found" : "On"
            case .off(let detected): detected ? "Off" : "Not detected on this Mac"
            case .failed(let reason): "Failed to load: \(reason)"
            case .needsUpdate(let sdk): "Needs an update (built for plugin SDK \(sdk), this app has \(PluginSDK.version))"
            case .broken(let reason): "Broken: \(reason)"
            case .duplicate: "Duplicate ID: another plugin already uses “\(pluginID)”"
            }
        }
    }

    private(set) var rows: [Row] = []
    /// Switched-on, loaded plugins, highest priority first: what the parser asks.
    private(set) var active: [any MercuryPlugin] = []
    /// Names of plugins switched on automatically at this launch, for the one-time note.
    private(set) var turnedOnAutomatically: [String] = []

    /// Usable plugins in priority order (these can be reordered).
    var orderedRows: [Row] { order.compactMap { id in rows.first { $0.pluginID == id && !$0.isRefused } } }
    /// Broken, outdated or duplicate bundles.
    var problemRows: [Row] { rows.filter(\.isRefused) }

    /// The first active plugin with a window provider.
    var windowProvider: (any WindowProvider)? { active.lazy.compactMap { $0.windowProvider }.first }

    func plugin(id: String) -> (any MercuryPlugin)? { active.first { $0.id == id } }

    private var manifests: [String: PluginManifest] = [:]
    private var loaded: [String: any MercuryPlugin] = [:]
    private var order: [String] = []
    private var enabled: [String: Bool] = [:]
    private var detected: Set<String> = []
    private var defaults: UserDefaults = .standard
    private let loader: any PluginLoader = InProcessPluginLoader()
    private let log = Log("plugins")

    private static let enabledKey = "plugins.enabled"
    private static let orderKey = "plugins.order"

    /// Scans, applies saved choices and detection, and loads what's on. Call once at launch.
    func start(pluginsURL: URL? = Bundle.main.builtInPlugInsURL, defaults: UserDefaults = .standard) {
        self.defaults = defaults
        var entries: [PluginRoster.Entry] = []
        var broken: [Row] = []
        for item in Self.scan(pluginsURL) {
            switch item.manifest {
            case .success(let manifest):
                entries.append(PluginRoster.Entry(manifest: manifest, detected: Self.isDetected(manifest)))
            case .failure(let error):
                log.error("Broken plugin \(item.url.lastPathComponent): \(error)")
                broken.append(Row(id: item.url.lastPathComponent, pluginID: "", name: item.url.deletingPathExtension().lastPathComponent,
                                  version: "", summary: "", status: .broken("\(error)")))
            }
        }
        let resolution = PluginRoster.resolve(entries, hostSDKVersion: Int(PluginSDK.version),
                                              savedEnabled: defaults.dictionary(forKey: Self.enabledKey) as? [String: Bool] ?? [:],
                                              savedOrder: defaults.stringArray(forKey: Self.orderKey) ?? [])
        enabled = resolution.enabled
        order = resolution.order
        save()

        var rows: [Row] = []
        for decision in resolution.decisions {
            let manifest = decision.entry.manifest
            let found = decision.entry.detected
            let status: Row.Status
            switch decision.state {
            case .needsUpdate:
                status = .needsUpdate(pluginSDK: manifest.sdkVersion)
            case .duplicate:
                status = .duplicate
            case .off:
                manifests[manifest.id] = manifest
                status = .off(detected: found)
            case .on(let automatically):
                manifests[manifest.id] = manifest
                status = ensureLoaded(manifest).map { .failed($0) } ?? .on(automatically: automatically, detected: found)
                // Announce only what actually came on.
                if automatically, case .on = status { turnedOnAutomatically.append(manifest.name) }
            }
            if found { detected.insert(manifest.id) }
            rows.append(Row(id: manifest.bundleURL.lastPathComponent, pluginID: manifest.id, name: manifest.name,
                            version: manifest.version, summary: manifest.summary, status: status))
        }
        self.rows = rows + broken
        refreshActive()
        log.info("Plugins: \(self.rows.map { "\($0.name) (\($0.statusText))" }.joined(separator: ", "))")
    }

    /// Switches a plugin on (loading it now if needed) or off (it stops being asked at once).
    func setEnabled(_ pluginID: String, _ on: Bool) {
        guard let index = rows.firstIndex(where: { $0.pluginID == pluginID && $0.canToggle }),
              let manifest = manifests[pluginID] else { return }
        enabled[pluginID] = on
        save()
        let found = detected.contains(pluginID)
        if on, let reason = ensureLoaded(manifest) {
            rows[index].status = .failed(reason)
        } else {
            rows[index].status = on ? .on(automatically: false, detected: found) : .off(detected: found)
        }
        log.info("\(manifest.name) turned \(on ? "on" : "off")")
        refreshActive()
    }

    /// Reorders the usable plugins (offsets into `orderedRows`).
    func move(fromOffsets source: IndexSet, toOffset destination: Int) {
        var ids = orderedRows.map(\.pluginID)
        ids.move(fromOffsets: source, toOffset: destination)
        order = ids
        save()
        refreshActive()
    }

    /// For `--list-plugins`: tries to load every valid plugin, ignoring (and never touching)
    /// saved choices. One line per bundle: "<id> <version> <status>".
    static func diagnose(pluginsURL: URL?) -> String {
        let scanned = scan(pluginsURL)
        guard !scanned.isEmpty else { return "no plugins\n" }
        let loader = InProcessPluginLoader()
        var seen: Set<String> = []
        return scanned.map { item in
            switch item.manifest {
            case .failure(let error):
                return "\(item.url.lastPathComponent) - broken: \(error)"
            case .success(let manifest):
                let head = "\(manifest.id) \(manifest.version)"
                guard seen.insert(manifest.id).inserted else { return "\(head) duplicate id" }
                guard manifest.sdkVersion == Int(PluginSDK.version) else {
                    return "\(head) needs an update (plugin SDK \(manifest.sdkVersion), app \(PluginSDK.version))"
                }
                do {
                    _ = try loader.load(manifest)
                    return "\(head) loaded"
                } catch {
                    return "\(head) failed to load: \(error)"
                }
            }
        }.joined(separator: "\n") + "\n"
    }

    // MARK: - Private

    /// Loads the plugin if it isn't yet: nil once loaded, else the reason it failed.
    private func ensureLoaded(_ manifest: PluginManifest) -> String? {
        if loaded[manifest.id] != nil { return nil }
        do {
            loaded[manifest.id] = TimedPlugin(base: try loader.load(manifest), log: log)
            log.info("Loaded \(manifest.name) \(manifest.version)")
            return nil
        } catch {
            log.error("Couldn't load \(manifest.name): \(error)")
            return "\(error)"
        }
    }

    private func refreshActive() {
        active = order.compactMap { id in
            guard rows.contains(where: { $0.pluginID == id && $0.status.isLoadedOn }) else { return nil }
            return loaded[id]
        }
    }

    private func save() {
        defaults.set(enabled, forKey: Self.enabledKey)
        defaults.set(order, forKey: Self.orderKey)
    }

    private struct Scanned {
        let url: URL
        let manifest: Result<PluginManifest, any Error>
    }

    private static func scan(_ folder: URL?) -> [Scanned] {
        guard let folder,
              let items = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        else { return [] }
        return items.filter { $0.pathExtension == "mercuryplugin" }.sorted { $0.path < $1.path }.map { url in
            let plist = NSDictionary(contentsOf: url.appending(path: "Contents/Info.plist")) as? [String: Any] ?? [:]
            return Scanned(url: url, manifest: Result { try PluginManifest(infoPlist: plist, bundleURL: url) })
        }
    }

    private static func isDetected(_ manifest: PluginManifest) -> Bool {
        PluginDetector.isDetected(manifest,
                                  fileExists: { FileManager.default.isExecutableFile(atPath: $0) },
                                  appInstalled: { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) != nil })
    }
}

private extension PluginRegistry.Row {
    /// Not loadable at all: broken, outdated or a duplicate.
    var isRefused: Bool {
        switch status {
        case .needsUpdate, .broken, .duplicate: true
        default: false
        }
    }
}

private extension PluginRegistry.Row.Status {
    var isLoadedOn: Bool {
        if case .on = self { true } else { false }
    }
}
```

- [ ] **Step 6: Switch the app over**

6a. `git rm Sources/MercuryControl/BuiltInPlugins.swift`

6b. `AppModel.swift`: replace each `BuiltInPlugins.all` (both `CommandParser.parse` calls) with `PluginRegistry.shared.active`, and in `performPlugin` replace
```swift
        guard let plugin = BuiltInPlugins.all.first(where: { $0.id == id }) else {
```
with
```swift
        guard let plugin = PluginRegistry.shared.plugin(id: id) else {
```

6c. `WindowDirectory.swift`: replace
```swift
    /// The first built-in plugin's window provider: it sees windows on every workspace, which
    /// Accessibility alone can't.
    static let provider: (any WindowProvider)? = BuiltInPlugins.all.lazy.compactMap { $0.windowProvider }.first
```
with
```swift
    /// The first switched-on plugin's window provider (it sees windows on every workspace, which
    /// Accessibility alone can't). Read per call, so turning a plugin on or off applies at once.
    @MainActor static var provider: (any WindowProvider)? { PluginRegistry.shared.windowProvider }

    private static func currentProvider() async -> (any WindowProvider)? {
        await MainActor.run { provider }
    }
```
Then in `all()`, `focusedSpace()` and `focusedWindowID()` (which aren't main-actor), replace `if let provider,` / `guard let provider else` with `if let provider = await currentProvider(),` / `guard let provider = await currentProvider() else`. `focus(_:)` is `@MainActor` and keeps using `provider` directly.

6d. `MercuryControlApp.swift`, at the very top of `applicationDidFinishLaunching`, before `overlay = …`:
```swift
        if CommandLine.arguments.contains("--list-plugins") {
            // Diagnostic: report every bundled plugin's state and quit, touching no settings.
            print(PluginRegistry.diagnose(pluginsURL: Bundle.main.builtInPlugInsURL), terminator: "")
            exit(0)
        }
        PluginRegistry.shared.start()
```

- [ ] **Step 7: `scripts/build-app.sh`** — after the `cp "$BIN_DIR/libMercuryPluginKit.dylib" …` line add:
```bash

# Each plugin library becomes Contents/PlugIns/<Name>.mercuryplugin, with its manifest.
# Format: <bundle name>:<SwiftPM product>:<manifest>
PLUGINS=("AeroSpace:AeroSpacePlugin:Sources/Plugins/AeroSpace/Info.plist")
mkdir -p "$APP/Contents/PlugIns"
for plugin in "${PLUGINS[@]}"; do
  IFS=: read -r name product manifest <<<"$plugin"
  contents="$APP/Contents/PlugIns/$name.mercuryplugin/Contents"
  mkdir -p "$contents/MacOS"
  cp "$BIN_DIR/lib$product.dylib" "$contents/MacOS/$name"
  cp "$manifest" "$contents/Info.plist"
done
```
and between signing the SDK dylib and signing the app add:
```bash
for bundle in "$APP"/Contents/PlugIns/*.mercuryplugin; do
  codesign "${SIGN[@]}" "$bundle"
done
```

- [ ] **Step 8: `scripts/test-plugin-loading.sh`** (`chmod +x`):

```bash
#!/usr/bin/env bash
# Runtime plugin loading on a real build: the bundled AeroSpace plugin loads, and the same plugin
# with a foreign signature is refused by Library Validation. Works on a temporary copy; never
# re-signs build/MercuryControl.app and never touches saved plugin settings.
set -euo pipefail
cd "$(dirname "$0")/.."

scripts/build-app.sh >/dev/null
APP=build/MercuryControl.app
EXE="$APP/Contents/MacOS/MercuryControl"

# grep -c, not -q: an early grep exit would SIGPIPE nm and, with pipefail, hide a match.
if [[ "$(nm "$EXE" | grep -c AeroSpacePlugin || true)" != 0 ]]; then
  echo "FAIL: the app executable links the AeroSpace plugin"; exit 1
fi

out="$("$EXE" --list-plugins)"
echo "$out"
grep -Eq '^aerospace [^ ]+ loaded$' <<<"$out" || { echo "FAIL: AeroSpace didn't load"; exit 1; }

if ! codesign -dv "$APP" 2>&1 | grep -q "flags=.*runtime"; then
  echo "SKIP: no signing identity, so no hardened runtime to test the refusal"; echo "PASS"; exit 0
fi

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
cp -R "$APP" "$tmp/"
codesign --force --sign - "$tmp/MercuryControl.app/Contents/PlugIns/AeroSpace.mercuryplugin" 2>/dev/null
out="$("$tmp/MercuryControl.app/Contents/MacOS/MercuryControl" --list-plugins)"
echo "$out"
grep -Eq '^aerospace [^ ]+ failed to load: ' <<<"$out" || { echo "FAIL: a foreign-signed plugin was not refused"; exit 1; }
echo "PASS"
```

- [ ] **Step 9: Verify**

```bash
swift build 2>&1 | grep -E "error|warning"            # nothing
swift test 2>&1 | grep -E "Test run with|✘"            # all pass
grep -rni aerospace Sources/MercuryCore Sources/MercuryControl   # nothing
scripts/test-plugin-loading.sh                         # prints "aerospace 1.0.0 loaded", then the refusal line, then PASS
```
Then launch for real: `scripts/build-app.sh debug --run; sleep 4; grep "\[plugins\]" ~/Library/Logs/MercuryControl.log` — expect `Loaded AeroSpace 1.0.0` and the Plugins summary line. (On this Mac AeroSpace is detected, so on a first run without saved choices it is turned on automatically.)

- [ ] **Step 10: Commit**

```bash
git add -A Package.swift Sources scripts/build-app.sh scripts/test-plugin-loading.sh
git commit -m "Load plugins at runtime from signed bundles in Contents/PlugIns

Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>"
```

---

### Task 5: Settings → Plugins and the one-time note

**Files:**
- Modify: `Sources/MercuryControl/SettingsWindow.swift`, `Sources/MercuryControl/AppModel.swift`, `Sources/MercuryControl/OverlayView.swift`, `Sources/MercuryControl/MercuryControlApp.swift`

**Interfaces:**
- Consumes: `PluginRegistry` (Task 4): `shared`, `orderedRows`, `problemRows`, `rows`, `setEnabled`, `move`, `turnedOnAutomatically`, `Row` (`id`, `pluginID`, `name`, `version`, `summary`, `isOn`, `canToggle`, `hasProblem`, `statusText`).
- Produces: `SettingsWindowController.Tab.plugins`; `AppModel.announce(_ message: String)`.

- [ ] **Step 1: Announcements in `AppModel.swift`**

Change `private func show(_ feedback: Feedback)` to take a duration, keeping callers unchanged:
```swift
    private func show(_ feedback: Feedback, for duration: Duration = .seconds(2.5)) {
```
and inside it replace `try? await Task.sleep(for: .seconds(2.5))` with `try? await Task.sleep(for: duration)`.

Add (near `show`):
```swift
    /// A message not tied to anything heard (e.g. plugins switched on at launch); stays up longer.
    func announce(_ message: String) {
        show(Feedback(heard: "", result: message, succeeded: true), for: .seconds(8))
    }
```

- [ ] **Step 2: Hide the empty "heard" line**

In `OverlayView.swift` `FeedbackBubble.body`, wrap the heard text:
```swift
            if !feedback.heard.isEmpty {
                Text("“\(feedback.heard)”")
                    .font(.callout.weight(.medium))
                    .lineLimit(2)
            }
```
In `SettingsWindow.swift` `HistoryList`, wrap `Text("“\(entry.heard)”").fontWeight(.medium)` the same way (`if !entry.heard.isEmpty { … }`).

- [ ] **Step 3: The note at launch** — in `MercuryControlApp.swift`, right after `model.start()`:
```swift
        let found = PluginRegistry.shared.turnedOnAutomatically
        if !found.isEmpty {
            let names = ListFormatter.localizedString(byJoining: found)
            model.announce(found.count == 1
                ? "\(names) found — its plugin is on. Turn it off in Settings → Plugins."
                : "\(names) found — their plugins are on. Turn them off in Settings → Plugins.")
        }
```

- [ ] **Step 4: The Plugins tab** — in `SettingsWindow.swift`:

4a. `enum Tab: Hashable { case general, eyes, history }` → `enum Tab: Hashable { case general, eyes, history, plugins }`, and update the type's doc comment to "(General, Eyes, Recent Actions, Plugins)".

4b. In `SettingsView.body`'s `TabView`, after the Recent Actions tab add:
```swift
            PluginSettings(registry: .shared)
                .tabItem { Label("Plugins", systemImage: "puzzlepiece.extension") }
                .tag(SettingsWindowController.Tab.plugins)
```

4c. Add at the end of the file:
```swift
/// Settings → Plugins: switch plugins on or off, and drag to set which wins a shared phrase.
private struct PluginSettings: View {
    let registry: PluginRegistry

    var body: some View {
        // A List, not a Form: drag-to-reorder (onMove) needs one.
        List {
            Section {
                ForEach(registry.orderedRows) { row in
                    PluginRow(row: row, showsHandle: registry.orderedRows.count > 1, registry: registry)
                }
                .onMove { registry.move(fromOffsets: $0, toOffset: $1) }
            } header: {
                Text("Plugins add voice commands for other apps. Higher in the list wins when two plugins understand the same phrase.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .textCase(nil)
            }
            if !registry.problemRows.isEmpty {
                Section("Problems") {
                    ForEach(registry.problemRows) { row in
                        PluginRow(row: row, showsHandle: false, registry: registry)
                    }
                }
            }
        }
        .overlay {
            if registry.rows.isEmpty {
                ContentUnavailableView("No plugins", systemImage: "puzzlepiece.extension",
                                       description: Text("This copy of Mercury Control has no plugins."))
            }
        }
    }
}

private struct PluginRow: View {
    let row: PluginRegistry.Row
    let showsHandle: Bool
    let registry: PluginRegistry

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            if showsHandle {
                Image(systemName: "line.3.horizontal").foregroundStyle(.tertiary)
            }
            Toggle("", isOn: Binding(get: { row.isOn }, set: { registry.setEnabled(row.pluginID, $0) }))
                .labelsHidden()
                .toggleStyle(.switch)
                .disabled(!row.canToggle)
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline) {
                    if row.hasProblem {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.yellow)
                    }
                    Text(row.name).fontWeight(.medium)
                    Spacer()
                    Text(row.version).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
                if !row.summary.isEmpty {
                    Text(row.summary).font(.callout).foregroundStyle(.secondary)
                }
                Text(row.statusText).font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
    }
}
```

- [ ] **Step 5: Verify**

```bash
swift build 2>&1 | grep -E "error|warning"   # nothing
swift test 2>&1 | grep -E "Test run with|✘"   # all pass
```
Manual (the implementer does what it can; the user does the rest at the end):
1. `defaults delete com.mercurycontrol.MercuryControl plugins.enabled; defaults delete com.mercurycontrol.MercuryControl plugins.order` (ignore "does not exist"), then `scripts/build-app.sh debug --run`: the note "AeroSpace found — its plugin is on…" appears by the mascot for ~8 s; Recent Actions shows it without an empty quote line.
2. Settings (⌘,) → Plugins: AeroSpace row, switch on, "Turned on automatically (AeroSpace found)", no drag handle (one plugin).
3. Switch off → log `AeroSpace turned off`; switch on → back on with no relaunch.

- [ ] **Step 6: Commit**

```bash
git add Sources/MercuryControl/SettingsWindow.swift Sources/MercuryControl/AppModel.swift Sources/MercuryControl/OverlayView.swift Sources/MercuryControl/MercuryControlApp.swift
git commit -m "Settings → Plugins, and a note when a plugin turns itself on

Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>"
```

---

### Task 6: Docs and final verification

**Files:**
- Modify: `Packages/MercuryPluginKit/Sources/MercuryPluginKit/README.md`, `PLAN.md`, `docs/superpowers/specs/2026-10-05-runtime-plugin-loading-design.md`

- [ ] **Step 1: Replace the README** with:

```markdown
# Writing a Mercury Control plugin

A plugin adds voice commands, and optionally windows on every workspace, to Mercury Control. It
ships inside the app as a signed bundle, `Contents/PlugIns/<Name>.mercuryplugin`, and is loaded at
runtime only when switched on (automatically when its app is detected, or in Settings → Plugins).

## The code

1. Add a target under `Sources/Plugins/<Name>/` that depends on the **`MercuryPluginKit` product
   only**, and a `.library(name: "<Name>Plugin", type: .dynamic, targets: [...])` product for it in
   the root `Package.swift`. The app must not depend on it.
2. Conform a type to `MercuryPlugin`:
   - `id` — stable, lowercase ("aerospace"); must match the manifest's `ID`. `displayName` — shown in messages.
   - `triggerWords` — you're only asked to parse phrases containing one of these.
   - `verbs` — first words the mishearing fixer may sound-match to ("Joan" → "join").
   - `parse(_:)` — synchronous, no I/O, runs on the main thread for every phrase: keep it well under
     10 ms (slower calls are logged). Return a `PluginCommand` (plain strings) or nil.
     `Utterance.rawWords` keeps articles; `words` is the core's article-free view.
   - `perform(_:host:)` — do the work; return `.done`, `.refused` (nothing tried) or `.failed`.
     You get 5 seconds. The app shows the result and handles status and latency.
   - `windowProvider` — optional; each call gets 2 seconds before the app falls back to Accessibility.
3. Export the entry point:

       @_cdecl("mercury_plugin_entry")
       public func mercuryPluginEntry(_ hostSDKVersion: Int32) -> UnsafeMutableRawPointer? {
           PluginEntry.export(MyPlugin(), hostSDKVersion: hostSDKVersion)
       }

## The manifest

`Sources/Plugins/<Name>/Info.plist` (excluded from the target) becomes the bundle's `Info.plist`.
Besides `CFBundleIdentifier`, `CFBundleExecutable` (= `<Name>`), `CFBundlePackageType` (`BNDL`) and
`CFBundleShortVersionString`, it has a `MercuryPlugin` dictionary:

| Key | Type | |
|---|---|---|
| `ID` | string | equals the plugin's `id` |
| `Name` | string | shown in Settings |
| `Summary` | string | one line for Settings |
| `SDKVersion` | integer | `PluginSDK.version` you built against |
| `Detect.Executables` | [string], optional | any existing path → detected |
| `Detect.BundleIdentifiers` | [string], optional | any installed app → detected |

A detected plugin is switched on once, the first time; after that the user's choice wins.

## Building and signing

Add `"<Name>:<Name>Plugin:Sources/Plugins/<Name>/Info.plist"` to `PLUGINS` in
`scripts/build-app.sh`. The script signs the SDK, each plugin, then the app, with the hardened
runtime when a signing identity exists — so Library Validation loads only plugins signed by the
same team. `scripts/test-plugin-loading.sh` checks loading and that a foreign signature is refused.

## SDK versions

`PluginSDK.version` is the major version. Additions (new types, new requirements with default
implementations) keep it — the SDK is built with library evolution, so existing plugins keep
working. Removing or changing anything bumps it; the app then shows older plugins as "Needs an
update" and doesn't load them. SDK enums aren't frozen: switch over them with `@unknown default`.

Order: core fixed phrases ("stop", "scroll down") → dictation → plugins → core catch-alls
("switch to <app>", clicking on-screen labels). A claim on the words as spoken beats a claim on a
mishearing-corrected retry; between plugins, the Settings order decides and the conflict is logged.

See `Sources/Plugins/AeroSpace/` for a complete example.
```

- [ ] **Step 2: `PLAN.md`** — replace the `| Plugins | … |` architecture row with:
```
| Plugins | `MercuryPluginKit` SDK (shared dynamic library, library evolution) in `Packages/MercuryPluginKit`. Plugins are signed `.mercuryplugin` bundles in `Contents/PlugIns`, loaded at runtime with `dlopen` when switched on — automatically the first time their app is detected, or in Settings → Plugins (which also sets priority). Plugins parse their own phrases (after core fixed phrases, before catch-alls) and may provide windows across workspaces. See `Packages/MercuryPluginKit/Sources/MercuryPluginKit/README.md` |
```

- [ ] **Step 3: Spec naming fix** — in the spec, replace `MercuryPluginKit.sdkVersion` with `PluginSDK.version` (all occurrences) and add under "Decisions" a row `| SDK version name | `PluginSDK.version` (a type named like the module would shadow it) |`.

- [ ] **Step 4: Full verification**

```bash
swift build 2>&1 | grep -ci warning                          # 0
swift test 2>&1 | grep -E "Test run with|✘"                   # all pass
grep -rni aerospace Sources/MercuryCore Sources/MercuryControl # nothing
scripts/test-plugin-loading.sh                               # PASS
```

- [ ] **Step 5: Commit**

```bash
git add Packages/MercuryPluginKit/Sources/MercuryPluginKit/README.md PLAN.md docs/superpowers/specs/2026-10-05-runtime-plugin-loading-design.md
git commit -m "Docs: runtime plugins, manifests and SDK versions

Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>"
```

- [ ] **Step 6: Manual check (the user)**

With Mercury's plugin defaults cleared (`defaults delete com.mercurycontrol.MercuryControl plugins.enabled` and `… plugins.order`): launch → "AeroSpace found" note; Settings → Plugins shows it on; AeroSpace voice checklist ("workspace 3", "next workspace", "join left", "accordion", "float", "another Safari", "talk to <agent>" on another workspace); switch the plugin off → "workspace 3" falls through to element matching; switch on (no relaunch) → works again; microphone and (if used) eye tracking still work under the hardened runtime.
