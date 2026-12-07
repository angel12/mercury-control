# Runtime plugin loading (step B)

Date: 2026-10-05 · Status: approved design, awaiting implementation plan
Builds on: `2026-10-05-plugin-system-design.md` (step A, merged in #2/#3)

## Goal

Load plugins at runtime instead of linking them into the app. First-party plugins ship inside the
app bundle and are loaded only when turned on; a plugin turns itself on the first time its app is
detected; the user controls each plugin and the priority order in Settings → Plugins.

**Audience now:** first-party plugins only, signed by the same team as the app, so Library
Validation stays on. **Later:** third-party plugins, through a separate-process loader behind the
same `PluginLoader` seam — this design must not block that.

## Decisions (from brainstorming)

| Question | Decision |
|---|---|
| Who writes plugins | First party now; third party later via the loader seam |
| What "lighter" means | Plugins ship in `Contents/PlugIns/`; only enabled ones are loaded |
| Fresh-install default | Auto-enable when the plugin's app is detected (once); the user's choice wins after |
| Loading mechanism | In-process `dlopen` of a signed bundle with a C entry point |
| Unloading | Not supported (Swift images can't be safely unloaded): turning off stops routing immediately, code stays until relaunch |
| SDK version name | `PluginSDK.version` (a type named like the module would shadow it) |

## Feasibility spike (2026-10-05, throwaway)

A minimal host / kit / plugin package confirmed:

- One shared copy of the SDK across host and plugin (the `as? PluginBox` cast succeeds) **only**
  when the SDK is a `.dynamic` library product in a **separate local package** — inside one
  package SwiftPM links targets statically.
- `@_cdecl` entry + `dlopen`/`dlsym` works.
- `-enable-library-evolution` via `unsafeFlags` is accepted for a local path package.
- App layout works with an executable rpath `@executable_path/../Frameworks` (linker flag; it
  can't be added afterwards with `install_name_tool` — no header room).
- Hardened runtime + Library Validation: a same-team-signed plugin loads; the same plugin
  re-signed ad hoc is refused by `dlopen`.

## Success criteria

- `grep -ri aerospace Sources/MercuryCore Sources/MercuryControl` returns nothing
  (`BuiltInPlugins.swift` is deleted).
- `otool -L` of the app executable lists no AeroSpace library.
- `swift test` passes; `swift build` has no warnings; `scripts/build-app.sh` builds;
  `scripts/test-plugin-loading.sh` passes.
- Manual: with Mercury's defaults cleared, launch → "AeroSpace found" note and the plugin is on;
  the AeroSpace voice checklist works; turning the plugin off makes "workspace 3" fall through to
  element matching; turning it back on (no relaunch) restores it.

## Non-goals

A user Plugins folder, third-party plugins, the separate-process (XPC) loader, voice commands to
enable/disable plugins, unloading plugin code.

## 1. Packaging and layout

```
Packages/MercuryPluginKit/          NEW local package (the SDK moves here from Sources/)
  Package.swift                     .library(name: "MercuryPluginKit", type: .dynamic),
                                    swiftSettings: -enable-library-evolution
  Sources/MercuryPluginKit/
Package.swift (root)                .package(path: "Packages/MercuryPluginKit")
  MercuryCore       → product MercuryPluginKit
  MercuryControl    → MercuryCore, product MercuryPluginKit; no AeroSpacePlugin dependency;
                      linkerSettings rpath @executable_path/../Frameworks
  AeroSpacePlugin   → product MercuryPluginKit; exposed as .library(type: .dynamic)
  test targets      → as today (AeroSpacePluginTests link the AeroSpacePlugin target directly)
```

Built app:

```
MercuryControl.app/Contents/
  MacOS/MercuryControl
  Frameworks/libMercuryPluginKit.dylib
  PlugIns/AeroSpace.mercuryplugin/
    Contents/Info.plist             the manifest (section 2)
    Contents/MacOS/AeroSpace        the plugin dylib
```

- `scripts/build-app.sh` builds, copies the SDK dylib into `Frameworks/`, wraps each plugin dylib
  into a `.mercuryplugin` bundle with its manifest (kept in the repo next to the plugin source,
  e.g. `Sources/Plugins/AeroSpace/Info.plist`, excluded from the target), and signs inside-out
  (SDK, each plugin, app) with the hardened runtime (`-o runtime`). No library-validation
  entitlement.
- `.mercuryplugin` is the plugin bundle extension; discovery looks only for it.

## 2. Manifest and entry point

Manifest = the bundle's `Info.plist`, readable without loading code:

| Key | Type | Meaning |
|---|---|---|
| `CFBundleIdentifier` | string | e.g. `com.mercurycontrol.plugin.aerospace` |
| `CFBundleShortVersionString` | string | plugin version, shown in Settings |
| `CFBundlePackageType` | `BNDL` | |
| `CFBundleExecutable` | string | the dylib's file name in `Contents/MacOS/` |
| `MercuryPlugin.ID` | string | must equal the loaded plugin's `id` |
| `MercuryPlugin.Name` | string | display name |
| `MercuryPlugin.Summary` | string | one line for Settings |
| `MercuryPlugin.SDKVersion` | integer | SDK major version the plugin was built against |
| `MercuryPlugin.Detect.Executables` | [string], optional | absolute paths; any existing → detected |
| `MercuryPlugin.Detect.BundleIdentifiers` | [string], optional | any installed app → detected |

Detection is declarative only — no plugin code runs to decide whether to enable it. A plugin with
no `Detect` is never auto-enabled.

Entry point (one per plugin; the SDK provides the wrapping):

```swift
@_cdecl("mercury_plugin_entry")
public func mercuryPluginEntry(_ hostSDKVersion: Int32) -> UnsafeMutableRawPointer? {
    PluginEntry.export(AeroSpacePlugin(), hostSDKVersion: hostSDKVersion, builtAgainst: PluginSDK.builtAgainst)
}
```

- `PluginEntry.export` returns nil when `hostSDKVersion != builtAgainst`, else a
  retained opaque pointer to an SDK-defined box holding `any MercuryPlugin`.
- `PluginEntry.unwrap(_:) -> (any MercuryPlugin)?` (host side) takes the retained pointer back;
  nil if it isn't a plugin box.

Versioning: `PluginSDK.version = 1` (major). Additive changes (new types, new protocol
requirements with default implementations) keep it; removals or changes bump it. The host checks
the manifest's `SDKVersion` before loading and the entry point checks again. A mismatch is shown
as "Needs an update". Because the SDK is built with library evolution its enums are non-frozen:
the host's `switch` over `PluginResult` adds `@unknown default`, treated as a failure.

## 3. Discovery, state and the loader seam

| Unit | Module | Responsibility |
|---|---|---|
| `PluginManifest` | MercuryCore, pure | `init(infoPlist: [String: Any], bundleURL: URL) throws` → typed manifest; errors name the bad key |
| `PluginDetector` | MercuryCore, pure | `isDetected(_ manifest, fileExists: (String) -> Bool, appInstalled: (String) -> Bool) -> Bool` |
| `PluginRoster` | MercuryCore, pure | `resolve(...)` — the launch rules below → per-plugin decision + priority order |
| `PluginLoader` | protocol, MercuryCore | `func load(_ manifest: PluginManifest) throws -> any MercuryPlugin` |
| `InProcessPluginLoader` | MercuryControl | `dlopen` → `dlsym("mercury_plugin_entry")` → `PluginEntry.unwrap` → check `id == manifest.id` |
| `PluginRegistry` | MercuryControl, `@MainActor @Observable` | scans, applies the roster, loads, exposes `active` and `windowProvider`, handles toggles and reorder |

**The proxy seam:** a later `XPCPluginLoader` returns a proxy type conforming to `MercuryPlugin`;
`PluginRegistry` and everything above it are unchanged.

Launch sequence:

1. Scan `Bundle.main.builtInPlugInsURL` for `*.mercuryplugin`; parse each manifest. Parse
   failure → status *Broken: <reason>*, never loaded.
2. `SDKVersion` mismatch → *Needs an update (built for plugin SDK N, this app has M)*, not loaded.
   Duplicate `ID` → the first found (by bundle path order) wins; others → *Duplicate ID*.
3. Decide (`PluginRoster.resolve`):
   - saved explicit choice exists → use it;
   - else detected → enabled, **saved as the explicit choice**, flagged for the one-time note;
   - else → off.
4. Load enabled plugins with the loader. Failure (dlopen error incl. signature refusal, missing
   symbol, nil box, ID mismatch) → *Failed to load: <reason>*, logged; the app continues.

Persistence (`UserDefaults`):

- `plugins.enabled: [String: Bool]` — explicit choices only.
- `plugins.order: [String]` — priority order. Every ID ever placed is kept (amended 2026-10-21),
  so a plugin that is outdated or uninstalled for now gets its old place back; the usable order
  is this list filtered to usable plugins. New IDs are appended sorted by `Name` (Finder order,
  case-insensitive). Reordering in Settings refills only the usable plugins' slots.

Replaces `BuiltInPlugins.all`:

- `AppModel` passes `registry.active` (enabled, loaded, in priority order) to
  `CommandParser.parse` and looks up plugins by ID in the registry for `performPlugin`.
- `WindowDirectory.provider` becomes the registry's `windowProvider` (first active plugin that has
  one), read per call — enabling/disabling takes effect immediately.
- Enable → load now if not loaded, then active. Disable → removed from `active` at once; code stays
  in memory until relaunch.

In-process parsing runs on the main thread. The watchdog records the plugin ID when parsing stalls. A parser that never returns requires relaunching Mercury.

Parse budget: each plugin's `parse` is timed; over 10 ms logs a warning with the plugin ID (data
for a third-party limit later). The registry wraps each loaded plugin in an app-side
`TimedPlugin` decorator (conforms to `MercuryPlugin`, forwards every member, times `parse`), so
MercuryCore and `CommandParser` stay clock- and logger-free.

Accepted risk: a crash inside plugin code crashes the app (first-party only). The separate-process
loader is the remedy when third-party plugins arrive.

## 4. Settings → Plugins

New **Plugins** tab (after General, Eyes, Recent Actions), same `Form` style as the others.

- Intro text: "Plugins add voice commands for other apps. Higher in the list wins when two plugins
  understand the same phrase."
- One row per plugin: drag handle (hidden when only one plugin), enable switch, name, version,
  summary, and a status line — one of: *Turned on automatically (<Name> found)*, *Not detected on
  this Mac*, *Off*, *Failed to load: <reason>*, *Needs an update (…)*, *Broken: <reason>*,
  *Duplicate ID*. Problem rows show ⚠︎ and have the switch disabled.
- Toggling and reordering apply immediately and persist.
- One-time auto-enable note: shown at launch as Mercury's normal feedback card — "<Name> found —
  its plugin is on. Turn it off in Settings → Plugins." The status line keeps the explanation.

Behaviour change: with the AeroSpace plugin off, its phrases are no longer recognised and fall
through to element matching (as on a Mac without AeroSpace), instead of today's "Workspaces need
AeroSpace". With it on but the CLI missing, the plugin still refuses as today.

## 5. Testing

- `PluginManifestTests` (MercuryCoreTests): valid manifest; each missing / wrong-typed key → error
  naming it; optional `Detect`.
- `PluginDetectorTests`: executables, bundle IDs, none → not detected (injected checks).
- `PluginRosterTests`: saved choice wins; detected → enabled once and saved + note flag; undetected
  → off; SDK mismatch; duplicate IDs; order (saved order kept, missing dropped, new appended by
  name).
- `PluginEntryTests`: export/unwrap round trip; SDK mismatch → nil; foreign pointer → nil.
- `AeroSpacePluginTests`: unchanged.
- `scripts/test-plugin-loading.sh`: builds the app; `--list-plugins` (new diagnostic flag: scans,
  tries to load **every** valid plugin regardless of saved choices, prints each plugin's ID,
  version and status, exits; it never reads or writes `plugins.*` defaults) shows AeroSpace
  loaded; then on a temporary copy of the app with the plugin re-signed ad hoc, the plugin is
  *Failed to load*. Never touches `build/MercuryControl.app`'s signature or the user's defaults.

## 6. Migration order

Each step builds, passes tests, leaves the app working, and is its own commit.

1. SDK into `Packages/MercuryPluginKit` (dynamic, library evolution); root package depends on it;
   app rpath; `build-app.sh` embeds the framework and signs with the hardened runtime. Plugins
   still compiled in.
2. SDK: `sdkVersion`, `PluginEntry`; host `@unknown default`; AeroSpace exports its entry point.
3. Core: `PluginManifest`, `PluginDetector`, `PluginRoster`, `PluginLoader` protocol + tests.
4. Runtime loading: `PluginRegistry`, `InProcessPluginLoader`; AeroSpace as a dynamic library
   bundled with its manifest; `AppModel` / `WindowDirectory` on the registry; delete
   `BuiltInPlugins.swift`; `--list-plugins`; `scripts/test-plugin-loading.sh`.
5. Settings → Plugins tab and the one-time note.
6. Docs: PLAN.md; PluginKit README (entry point, manifest, SDK versioning, signing).
