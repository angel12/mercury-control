# Contributing to Mercury Control

Thanks for helping. Bug fixes and improvements are welcome as pull requests. This guide covers
the most common contribution: **a plugin** that adds voice commands for another app.

## Contributing a plugin

Mercury Control doesn't load plugins from anywhere else: every plugin lives in this repository.
To add one:

1. Fork the repository and create a branch.
2. Add your plugin under `Sources/Plugins/<Name>/`, with its tests. Follow the walkthrough in
   [docs/writing-a-plugin.md](docs/writing-a-plugin.md), which uses the AeroSpace plugin as the
   worked example. The API reference is the
   [SDK README](Packages/MercuryPluginKit/Sources/MercuryPluginKit/README.md).
3. Open a pull request that describes:
   - the app your plugin controls, and how Mercury detects it (`Detect` in the manifest);
   - the phrases it understands, with a few examples;
   - anything it runs or talks to (a CLI, a local socket, an app's scripting interface).
4. A maintainer reviews it against the checklist below. Once approved and merged, the plugin is
   built into the next version of Mercury Control and signed with the app. You don't need a
   signing certificate.

### Review checklist

A plugin is accepted when:

- **Isolation:** its target depends only on the `MercuryPluginKit` product, and the
  `MercuryControl` app target doesn't depend on it.
- **Narrow trigger words:** `triggerWords` are specific to its phrases. Common words ("back",
  "open", "go", "next") only appear if every phrase that uses them is clearly the plugin's.
- **No stealing:** `parse` returns nil for anything that isn't clearly its own, so other phrases
  still reach the core and on-screen clicking. It doesn't try to take over core commands such
  as "stop", "scroll down", "go back" or "switch to <app>".
- **A fast, pure `parse`:** no file, process or network access. It runs on the main thread for
  every phrase with a trigger word, and must stay well under 10 ms.
- **Honest results:** `perform` returns `.refused` when nothing was attempted (missing app, unknown
  name), `.failed` when something was attempted and didn't work, and `.done` with a short, plain
  description otherwise. It finishes within 5 seconds.
- **A correct manifest:** `Info.plist` has a matching `ID`, a one-line `Summary`, `SDKVersion` 1,
  and `Detect` rules, so the plugin turns itself on only for people who have the app.
- **Tests:**
  - parsing, through `CommandParser.parse`, including phrases that must *not* be claimed;
  - actions, against a fake of whatever the plugin talks to;
  - the entry point.
- **Privacy:** no network access or telemetry unless the plugin's purpose needs it and the pull
  request says why. Mercury runs entirely on the user's Mac.
- **The build is clean:** `swift build` has no warnings, and `swift test` and
  `scripts/test-plugin-loading.sh` pass. Without a signing identity, the script may report
  `SKIPPED` and exit 77 after checking the bundled plugin loads. This is acceptable for local builds.
- **License:** contributions are released under the repository's [MIT license](LICENSE).

## Development basics

Requirements and setup are in the [README](README.md#getting-started).

Run the tests:

```bash
swift test
```

Check that bundled plugins load. With a signing identity, the script verifies refusal of both ad-hoc-signed and unsigned copies. Without an identity it reports `SKIPPED` for signature refusal and exits with status 77.

```bash
scripts/test-plugin-loading.sh
```

Build a debug app bundle and relaunch it:

```bash
scripts/build-app.sh debug --run
```

Quit the running copy of Mercury, then run the built binary to try phrases and capture plugin diagnostics:

```sh
build/MercuryControl.app/Contents/MacOS/MercuryControl --log-to-file --say "first phrase|second phrase"
```

Look for `[plugin.<id>]` in the terminal or in `~/Library/Logs/MercuryControl.log`.

If an incremental build fails at link time with undefined `MercuryPluginKit` symbols, clear the
build folder and build again:

```bash
rm -rf .build
```

Match the surrounding code: `///` doc comments on types and non-obvious members, and short
comments that explain *why*.
