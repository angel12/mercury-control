# Writing a Mercury Control plugin

A plugin adds voice commands, and optionally windows on every workspace, to Mercury Control. It
ships inside the app as a signed bundle, `Contents/PlugIns/<Name>.mercuryplugin`, and is loaded at
runtime only when switched on (automatically when its app is detected, or in Settings → Plugins).

This is the API reference. For a walkthrough of the AeroSpace plugin and step-by-step
instructions, see [docs/writing-a-plugin.md](../../../../docs/writing-a-plugin.md). Plugins are
added by pull request: see [CONTRIBUTING.md](../../../../CONTRIBUTING.md).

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
   - `windowProvider` — optional. For window discovery, the app falls back to Accessibility after 2 seconds.
     Set `PluginWindow.nativeWindowID` to the macOS `CGWindowID` when available. The provider's own
     `id` stays opaque. Mercury requires the native ID to verify the front window before typing or
     sending a message to a provider-selected window. Listing and focusing still work without it.
3. Export the entry point:

       @_cdecl("mercury_plugin_entry")
       public func mercuryPluginEntry(_ hostSDKVersion: Int32) -> UnsafeMutableRawPointer? {
           PluginEntry.export(MyPlugin(), hostSDKVersion: hostSDKVersion, builtAgainst: PluginSDK.builtAgainst)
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
