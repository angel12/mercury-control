# Mercury Control

Control your Mac with your voice, and optionally with your eyes. Everything runs on your Mac.

Mercury Control is a macOS menu-bar app. It listens for spoken commands, reads what's on screen through the Accessibility API, and clicks, scrolls, types or switches windows for you. Say *"click on Profile"*, *"close this tab"*, *"switch to Safari"* or *"tell the frontend agent to run the tests"*, and it does it. No audio, video or screen content leaves your Mac.

It's an open reimplementation of the idea shown in [@AxelMtbr's demo](https://x.com/AxelMtbr/status/2104936368119943469), which pairs Parakeet speech-to-text with Cua S1 action selection. The original isn't open source, so this version was built from what the video shows.

> **Status:** early and under active development. Voice control works day to day. Eye tracking, agent/window switching and the safety features are still experimental (🧪 in [PLAN.md](PLAN.md)).

## Features

- **On-device speech recognition.** Uses [FluidAudio](https://github.com/FluidInference/FluidAudio): Parakeet Ultra runs on the Neural Engine, and Silero detects when you're speaking.
- **Two ways to listen.** Always-on, with voice detection and an optional "Mercury" wake word. Or hold **Right Option** to talk.
- **Click anything visible.** It collects the front window's clickable elements, fuzzy-matches what you said against their labels, and presses the best one. A misheard name usually still lands, because matching uses the labels on screen.
- **Fixed commands.** Scroll, go back/forward, open/close/switch tabs, reload, undo, open a URL, type text, press keys, dictate, switch apps and windows, quit apps.
- **Agent switching.** *"Talk to <agent>"* and *"tell <agent> to <message>"* find agent sessions by window title or by entries in the sidebar of apps like Claude, Codex, terminals and editors. Session lookup accepts visible navigation entries, including menu items, and skips risky controls. When AeroSpace selects a window for a message, its title must be unique in both AeroSpace and Accessibility for that app. Mercury rechecks the conversation, draft text, and front window before pressing Return. Mercury checks the native macOS window ID even when AeroSpace is off. Automatic and voice-confirmed sends also require a document identifier or an editor description that names the recipient or channel. If Mercury cannot verify the destination or text, review and send manually.
- **[AeroSpace](https://github.com/nikitabobko/AeroSpace) integration** (when installed). Switch workspaces, move windows between workspaces and monitors, join and split windows, and change layouts by voice.
- **Optional Cua S1 tie-breaker.** A local [Cua S1](https://github.com/trycua/cua/tree/main/libs/cua-s1) model on MLX picks the target when the fuzzy matcher is unsure. It decides in about 160–320 ms on an M4 Max.
- **Optional eye tracking.** Webcam gaze via Apple Vision with 9-point calibration. It powers *"click this"*, *"focus this window"*, scrolling the window you're looking at, and breaking ties between identical buttons.
- **Safety.** Clicks on risky buttons (delete, send, buy, sign out…) are outlined and wait for a spoken "yes". *"Stop"*, *"cancel"* or *"never mind"* drops anything pending. With the wake word enabled, say “Mercury, yes” to confirm a risky click. When nothing is pending, “stop” and “cancel” can press a control with that exact label.
- **Status overlay.** A glowing screen border while listening, an animated mascot, and an optional gaze dot. The border and dot are click-through. Drag the mascot anywhere; clicking it mutes/unmutes by default, or opens Settings, shows Recent Actions or runs a command of your choice (Settings → General → Mascot, or right-click it).

## Requirements

- macOS 15 or later on Apple Silicon
- Xcode 16 / Swift 6 toolchain
- Microphone and Accessibility permissions, plus Camera if you use eye tracking
- *Optional:* about 24 GB of free disk space during the Cua S1 install (about 16 GB once done)
- *Optional:* [AeroSpace](https://github.com/nikitabobko/AeroSpace) for workspace commands

The app runs outside the App Store sandbox, because the sandbox blocks driving other apps through Accessibility.

## Getting started

Clone the repo, then build and launch the app bundle:

```bash
git clone https://github.com/angel12/mercury-control.git
```

```bash
cd mercury-control
```

```bash
scripts/build-app.sh release --run
```

This builds with SwiftPM, wraps the binary in `build/MercuryControl.app`, signs it, and opens it. On first launch, an onboarding window walks you through granting permissions. The speech model downloads the first time listening starts.

> **Tip:** if you have an Apple Development or Developer ID certificate, the build script signs with it automatically. Ad-hoc signatures change on every build, so macOS forgets the Accessibility grant each time you rebuild.

### Optional: Cua S1

```bash
scripts/install-s1.sh
```

This sets up a Python 3.12 environment, downloads Qwen3.5-4B and the `cua-s1-4b-0.2` adapter (about 10 GB), merges the adapter and converts the result to 8-bit MLX. Everything goes under `~/Library/Application Support/MercuryControl/s1`; delete that folder to uninstall. The app starts and stops the helper process and exchanges requests through private pipes.

S1 runs in **shadow** mode by default: the app acts on the fuzzy matcher's choice and logs what S1 would have picked. To let S1 make the decision, switch it to **Decide** in the menu or in Settings. **Off** stops the helper and keeps it from loading at startup.

## Usage

| Control | Action |
|---|---|
| `⌃⌥M` | Mute / unmute |
| Hold Right Option | Talk (in hold-to-talk mode) |
| `⌘,` | Settings (General, Eyes, Recent Actions, Plugins) |
| Menu bar icon | Listening mode, microphone, eye tracking, S1 mode, permissions |

### Example commands

| Say | What happens |
|---|---|
| "Click what Manuel Neuer did in 2014" | Clicks the element whose label best matches |
| "Scroll down a bit" / "scroll to top" | Scrolls the front window |
| "Close this tab" / "next tab" / "go back" | Browser navigation |
| "Go to youtube.com" | Focuses the address bar, types the URL, presses Return |
| "Type hello world and press enter" | Types the text |
| "Start dictation … stop dictation" | Dictation mode ("new line", "scratch that", "send it") |
| "Select T3 Code" / "move focus to T3 Code" | Focuses a unique running app window across AeroSpace workspaces. If several windows match, Mercury asks for a title or “next window” |
| "Focus window named Project Notes" | Prefers an exact window title over an app name. For “select” or “choose” with one matching app window, a visible control with the same name takes priority. |
| "Switch to Safari" / "switch to the mercury-control window" | Brings that app or window forward |
| "Quit Discord" | Quits the app |
| "Talk to the frontend agent" | Opens that agent session and focuses its input |
| "Tell the frontend agent to run the tests" | Sends in a recognized ChatGPT or Claude composer. Elsewhere, review the draft and say "send it" within 30 seconds if prompted |
| "Switch to workspace 3" / "move this window to workspace 2" | AeroSpace workspaces |
| "Join with left" / "layout tiles" | AeroSpace layout |
| "Click this" / "focus this window" | Acts on what you're looking at (eye tracking) |
| "Send it" / "yes send it" / "send the message" | Confirms a pending draft within 30 seconds. “Send”, “send that”, “press Enter” and “type … and send” leave the pending draft unsent. |
| "Stop" / "cancel" / "never mind" | Drops a pending confirmation, draft or dictation |
| "Stop listening" | Mutes |

The full grammar is in [`Sources/MercuryCore/Command.swift`](Sources/MercuryCore/Command.swift).

## How it works

```
Mic → voice detection → Parakeet ──► Command parser ─┬─ Fixed command ───────────────────────────► Act
                                                     └─ Anything else ─► Visible elements ─► Match ─► Act
Accessibility tree of the front window ──► clickable elements, labels and positions    ▲
Webcam → face landmarks → gaze estimate ───────────────────────────────────────────────┘ (tie-breaks, "this")
Cua S1 (optional) ─────────────────────────────────────────────────────────────────────┘ (when unsure)
```

Actions try `AXPress` first, then fall back to a synthetic click at the element's centre. Keyboard shortcuts and scroll events are synthesized. Apps and windows are handled through `NSWorkspace`, Accessibility and plugins such as AeroSpace.

[PLAN.md](PLAN.md) covers the design, phases, measurements and known risks in detail.

### Plugins

Commands for specific apps come from plugins. [AeroSpace](https://github.com/nikitabobko/AeroSpace)
(workspaces, layouts and window moves) is the first. Plugins ship inside the app and load only
when switched on: automatically the first time their app is detected, or in Settings → Plugins,
which also sets which plugin wins when two understand the same phrase.

New plugins are added to this repository by pull request. See
[docs/writing-a-plugin.md](docs/writing-a-plugin.md) for a walkthrough of the AeroSpace plugin,
and [CONTRIBUTING.md](CONTRIBUTING.md) for how plugins are reviewed.

### Project layout

| Path | Contents |
|---|---|
| `Sources/MercuryCore` | Pure, testable logic: command parsing, fuzzy matching, element resolution, S1 arbitration, gaze math, safety policy, wake word |
| `Sources/MercuryControl` | The menu-bar app: audio capture, speech engine, Accessibility, action execution, overlay, gaze tracking, settings, onboarding, plugin loading |
| `Packages/MercuryPluginKit` | The plugin SDK: the only module a plugin imports |
| `Sources/Plugins/AeroSpace` | The AeroSpace plugin |
| `Tests/MercuryCoreTests` | Unit tests for `MercuryCore` |
| `Tests/MercuryControlTests` | Unit tests for the app's plugin registry |
| `Tests/AeroSpacePluginTests` | Unit tests for the AeroSpace plugin |
| `helpers/s1` | Cua S1 child-process helper and the LoRA merge script |
| `scripts` | `build-app.sh` (build, bundle and sign), `test-plugin-loading.sh` (plugin loading check) and `install-s1.sh` (optional S1 setup) |

## Development

Run the tests:

```bash
swift test
```

Build a debug bundle and relaunch it:

```bash
scripts/build-app.sh debug --run
```

Log messages are private in the unified log. Command-line diagnostics print to stdout. Launch with `--log-to-file` to enable diagnostic output at `~/Library/Logs/MercuryControl.log`.

The app binary accepts a few developer flags, for example `build/MercuryControl.app/Contents/MacOS/MercuryControl --resolve "profile"`:

| Flag | Purpose |
|---|---|
| `--say "a\|b\|c"` | Run phrases through the command path as if spoken, 3 s apart |
| `--resolve "<phrase>"` | Show what a phrase would click in the front window, without clicking |
| `--locate "<a>,<b>"` | Dry-run locating agents or windows by name |
| `--list-windows` | Log every window the app can see |
| `--list-plugins` | Print each bundled plugin's state (loaded, failed, needs an update…) and quit |
| `--transcribe <file>` | Transcribe an audio file |
| `--simulate` | Cycle through the overlay states |
| `--gaze-probe` | Log gaze features |
| `--refit-gaze <file>` | Rebuild the gaze calibration from saved samples |
| `--settings` | Open Settings on launch |

## Privacy

Speech recognition, screen reading, gaze tracking and the optional S1 model all run locally. S1 communicates with Mercury through private child-process pipes. Rerun `scripts/install-s1.sh` to upgrade an older HTTP helper. The Recent Actions list keeps the last 200 entries in memory. Optional file diagnostics include timings, character counts, screen labels, window titles, and plugin messages. Launching without file logging removes the previous diagnostic file. When S1 runs, its helper writes a separate diagnostic log at `~/Library/Logs/MercuryControl-s1.log` even without `--log-to-file`. The only network access is downloading models.

## Acknowledgements

- [FluidAudio](https://github.com/FluidInference/FluidAudio): Parakeet and Silero on Core ML
- [Cua](https://github.com/trycua/cua): the S1 action-selection model
- [MacGaze](https://github.com/AACTools/MacGaze): reference for webcam gaze tracking
- [@AxelMtbr](https://x.com/AxelMtbr): the original demo

## License

[MIT](LICENSE). Downloaded models and dependencies (Parakeet, Silero, Qwen3.5-4B, Cua S1) have their own licenses.
