# Mercury Control — Plan

See the [implementation plan for issues 69–79](docs/implementation-plan.md) for the proposed execution, safety, voice, MCP and model work after this roadmap.

A local-first macOS app that lets you control your Mac with your voice (and later, your eyes).
Clone of the project shown in [@AxelMtbr's demo](https://x.com/AxelMtbr/status/2104936368119943469)
(Parakeet speech-to-text + Cua S1 action selection, 100% on-device). The original is not
open-source; everything here is inferred from the 59-second demo video.

## Decisions

- **Native Swift** menu-bar app, macOS 15+, Apple Silicon. Distributed outside the App Store
  (the App Store sandbox blocks driving other apps through Accessibility).
- **Always listening** (voice detection gated), with a global hotkey and menu item to mute — or
  **hold Right Option to talk** (menu → Listening): mic opens only while held, no voice detection,
  taps and Option-typing cancel. Menu → Microphone picks the input device (by UID).
- **Eyes later** — gaze tracking is Phase 5; voice must be fully usable on its own.
- Cua S1 is the only non-Swift piece (a local Python helper process), and it's optional —
  fuzzy matching ships first.

## What the demo shows

| Spoken | Result |
|---|---|
| "Click what Manuel Neuer did in 2014" | Opens the YouTube video with that title |
| "Close this tab" | Closes the current tab |
| "Go to General Intuition raises $220 million" | Opens that headline on X Explore |
| "Scroll down" | Scrolls |
| "Click on Paula Wehmeyer" (transcribed "Vmeyer") | Opens that person's post — fuzzy match |
| "Go to Profile" / "Follow Vision IA" / "Check out Explore" | Clicks the labelled element |

On-screen interface: an animated mascot bottom-right (status), a glowing gradient border around
the screen edge (listening), a red gaze dot, and a menu-bar icon.

## Architecture

```
Mic → voice detector → Parakeet ──► Command router ─┬─ Fixed commands (scroll/back/close tab/switch app) ─► Do it
Webcam → face landmarks → gaze model ─┐             └─ Open-ended commands ─► Build options ─► Choose one ─► Do it
                                      └──────────────────────► gaze helps pick the target   (Phase 5)
Accessibility tree of the front window ──► list of clickable items + labels + positions
Overlay (screen border, gaze dot, mascot) ◄── status
```

| Layer | Technology |
|---|---|
| App shell | SwiftUI `MenuBarExtra` + AppKit, SwiftPM package bundled into a `.app` by `scripts/build-app.sh` |
| Speech-to-text | [FluidAudio](https://github.com/FluidInference/FluidAudio): Parakeet Ultra (moondream's post-trained TDT 0.6B v3) on the Neural Engine + Silero voice detection. CTC vocabulary boosting is available behind `--boost` but off: on the demo clips it hurt more than it helped and added 250–400 ms |
| Screen reading | Accessibility API (`AXUIElement`) on the front window: visible, clickable items with labels and positions |
| Target choice | Fuzzy-match the utterance against visible labels → top ≤25 → optionally [Cua S1](https://github.com/trycua/cua/tree/main/libs/cua-s1) (`cua-ai/cua-s1-4b-0.2`) in a local Python helper |
| Actions | `AXPress` first → `CGEvent` click at the element's centre → scroll-wheel events → keyboard shortcuts (⌘W etc.) → `NSWorkspace` / AX for apps and windows |
| Plugins | `MercuryPluginKit` SDK (shared dynamic library, library evolution) in `Packages/MercuryPluginKit`. Plugins are signed `.mercuryplugin` bundles in `Contents/PlugIns`, loaded at runtime with `dlopen` when switched on — automatically the first time their app is detected, or in Settings → Plugins (which also sets priority). Plugins parse their own phrases (after core fixed phrases, before catch-alls) and may provide windows across workspaces. See `Packages/MercuryPluginKit/Sources/MercuryPluginKit/README.md` |
| Overlay | Transparent, click-through, full-screen `NSPanel` per display: glow border, mascot, optional gaze dot |
| Eyes (experimental) | AVFoundation webcam + Vision face landmarks → 9-point calibration → regression → smoothing filter. Ref: [MacGaze](https://github.com/AACTools/MacGaze) |

## Phases

1. ✅ **Skeleton** — menu-bar app, permission onboarding (mic, accessibility), overlay with border
   and mascot states, global mute hotkey, `.app` bundling script.
2. ✅ **Voice → fixed commands** — always-on listening with Parakeet, plus scroll up/down, go back,
   close/new tab, "switch to <app>". Goal: under 500 ms from end of speech to action.
3. ✅ **Voice → any visible element** — accessibility tree → option list, fuzzy matching, press/click.
   Feed on-screen labels into matching so mis-transcribed names resolve. Done = every demo command
   works on YouTube and X in Safari.
4. ✅ **Cua S1** — `scripts/install-s1.sh` + `helpers/s1/server.py` over private pipes, started by the
   app. `Arbiter` asks it only when the matcher is unsure (top < 0.9 or a close rival with a
   different label). Runs on **MLX**: the text LoRA is merged into Qwen3.5-4B (`merge_lora.py`) and
   converted with mlx-vlm to 8-bit, vision tower kept for a future screenshot mode. M4 Max:
   160–320 ms per decision vs 600–1070 ms on PyTorch/MPS, same picks on all checks (probabilities
   within 0.03). Shadow mode by default (act on the matcher, log S1's view); **Decide** is a menu
   switch — worth turning on once shadow logs show S1 right where the matcher was wrong.
5. 🧪 **Eyes** — Apple Vision (face rectangles for head pose + landmarks for eyes) at 30 fps;
   13 features per frame (Vision pupils, darkest-pixel pupil centroids, head pose, face position);
   9-point calibration fit with ridge regression, 4-point validation, fixation filter (~30 pt jitter while still, ~230 ms to follow a jump).
   Gaze is sampled when speech ends and used for: tie-breaks (incl. identical "Follow" rows),
   "click this/that/here", "focus this window", and scrolling the window being looked at.
   Off by default (menu → Eye Tracking). Fit uses **eye features only, linear**: on two real
   calibrations, head pose/face position let the fit learn from head movement during calibration
   (553 pt on held-out dots without glasses) vs 67–84 pt (2.7–3.4% of the diagonal) eyes-only —
   glasses made little difference. Assumes the head stays roughly put; if drift after head
   movement is a problem, add head-pose compensation or swap in BlazeGaze (MIT, see MacGaze).
   Raw calibration frames are saved (`gaze-samples-*.json`) and `--refit-gaze` rebuilds from them.
6. 🧪 **Agent and window switching** — "switch to the <title> window", "talk to <agent>", "tell
   <agent> to <message>", "start/stop typing" (or "dictation"; with "send it", "new line", "scratch that").
   Agents are found by window title across all apps (AX), then by session entries in agent apps'
   sidebars (Claude, Hermes, Codex, terminals, editors); sub-action buttons ("…, rename session")
   are excluded. "tell" auto-sends only in recognized ChatGPT or Claude composers. Elsewhere it drafts and
   waits for "send it". "switch to X" / "go to X" / "open X" fall back from apps to windows/agents.
   AeroSpace (the AeroSpacePlugin, when the CLI is installed): windows listed and focused across all workspaces, plus voice
   workspace control — "switch to workspace 3 / C / charlie", next/previous/last workspace,
   "move this window to workspace 2 (and follow it)", "join with left/right/up/down", "move window left/right" (or "unjoin right") to move a window out of its container, layouts (tiles/accordion, tiling/floating, horizontal/vertical, with toggles); unknown names are refused rather than
   creating a stray workspace. Limit: sessions must be visible (sidebar open).
7. 🧪 **Safety and polish** — risky clicks (a button/link/menu item of ≤6 words naming delete,
   remove, trash, send, post, publish, submit, buy, pay, check out, place order, sign/log out,
   unsubscribe, block, leave…) are outlined and wait 8 s for "yes"/"no" (`RiskPolicy`;
   Settings → Safety). One- or two-word noise doesn't cancel the wait; a real command does. A stray
   "yes"/"no" with nothing pending does nothing. "Stop" / "cancel" / "never mind" decline a
   pending click, drop an unsent draft, end typing, or press a visible Stop/Cancel button —
   never a fuzzy match. Optional wake word (always-on only): "Mercury, …", or "Mercury" then the
   command within 6 s; everything else is ignored. Settings window (General / Eyes / Recent Actions /
   Plugins, ⌘,), open at login. Recent actions are kept in memory only (last 200).

## Cua Driver for input delivery

Mercury uses the signed installed CLI and local service for opt-in background scrolling, targeted clicks, visible window focus and text insertion. See [setup and limitations](README.md#optional-cua-driver). The live fixture checks scroll offset, checkbox state and text. Focus verification uses simulated window state. Evaluate the C ABI against CLI latency and deployment costs before switching transports.

### Original assessment

Reviewed 2026-10-01; paused. [Cua Driver](https://github.com/trycua/cua/tree/main/libs/cua-driver)
(MIT, Rust, stable C ABI `cua_driver_*_v1`, in-process embedding inherits the host app's
permissions) delivers clicks, keys and scrolls to a specific process via SkyLight
`SLEventPostToPid` — no cursor movement, no focus change — with Chromium/Catalyst handling
(auth envelopes on macOS 14+) and a tested Electron/WKWebView/AppKit matrix. It would not improve
resolution (our collector/matcher/S1), so adopting it wholesale isn't worth it.

**Revisit if any of these show up:**
- Scrolling (or the click fallback) jumping the user's pointer becomes an annoyance — today
  `ActionExecutor` warps the cursor onto the focused window before scrolling.
- AXPress fails and the pixel-click fallback misfires, especially in Chrome/Electron/Catalyst apps.
- We need to act on a window that isn't frontmost (e.g. talking to a background agent window).
- Synthetic keys/typing are ignored by a Chromium-based app.
- Voice commands for menus ("File, Export…") — its `invoke_menu` tool.
- Icon-only buttons with no AX label ("click the X") — its perception extension (OmniParser;
  **AGPL-3.0**, needs a licence decision).

**Plan when revisited:** embed via the C ABI for input only (scroll, pixel click, key-to-pid),
keeping our snapshot and matcher; first spike the prebuilt release, confirm in-process permission
inheritance, and time background scroll/click against the current path (~1 day). Lighter
alternative for WebKit/AppKit only: port the minimal SkyLight post-to-pid path to Swift (~150 lines).

## Risks

- **S1 maturity** — optional research checkpoint running on MLX. Phase 4 measured 160–320 ms for model inference.
- **Webcam gaze accuracy** — ~2–4 cm error; use for regions, not pixels.
- **Accessibility coverage** — good in Safari/Chrome, thin in some Electron/canvas apps. Later
  fallback: screenshots (S1 image mode or OCR).
- **Always-on false triggers** — voice detection, a 14-word cap on on-screen targets, short verbless
  phrases (≤3 words) only click on a close match (≥0.9), risky-click
  confirmation, and the optional "Mercury" wake word (or hold-to-talk).
- **Bluetooth mics** — AirPods switch profile (48 → 24 kHz) when the mic opens, which stops
  `AVAudioEngine`; `MicrophoneCapture` rebuilds the engine once the device settles.
- **Main-thread pacing** — a background menu-bar app is App Napped, and full-screen SwiftUI
  redraws starve the main thread; the border is Core Animation and input pacing runs off-main.
- **Permission resets** — ad-hoc-signed rebuilds lose the Accessibility grant; sign with a stable
  identity when one is available.
