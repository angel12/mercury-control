# Mercury Control

Control your Mac with your voice, and optionally with your eyes. Voice control runs on your Mac.

Mercury Control is a macOS menu-bar app. It listens for spoken commands, reads what's on screen through the Accessibility API, and clicks, scrolls, types or switches windows for you. Say *"click on Profile"*, *"close this tab"*, *"switch to Safari"* or *"tell the frontend agent to run the tests"*, and it does it. Speech recognition runs on your Mac. Optional visual targeting requires a local model server.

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

### Control T3 Code by voice

Copy **MCP URL** from T3 Code’s **Settings → Sharing & access**. Paste it into Mercury’s **Settings → MCP → T3 Code** and choose **Connect read-only**. Select **Read only** in the browser. Loopback URLs stay local. HTTPS T3 Connect URLs send requests through the relay.

Say **“Mercury, which agents need my attention?”** or **“Mercury, T3 threads in Mercury Control.”** To send messages, answer questions, launch threads or stop a run, upgrade to supervised operations and confirm each preview with **“Mercury, T3 confirm.”** See the [T3 voice guide](docs/t3-code.md) for setup, commands, permissions, notifications and limitations. The desktop bridge below is independent.

### Control shared Hermes Desktop chats

In **Settings → MCP → Hermes Desktop**, install the Desktop plugin and pair it.
Select a local or already connected remote agent in Hermes Desktop. Share a saved
chat as **Research**, then say **“Mercury, Hermes status Research.”** You can
check live status, request reply playback and opt into reviewed follow-ups
and new tasks. Approve each send in Desktop. Mercury never connects to a gateway.
See the [Hermes Desktop guide](docs/hermes-desktop.md) for setup and limits.

### Local MCP access

Mercury includes a local [MCP stdio](https://modelcontextprotocol.io/specification/2025-11-25/basic/transports) bridge. It exposes `observe`, `execute`, `stop` and `status`. Observation-only pairing leaves command requests disabled. The bridge has no Accessibility code. The running Mercury app reads the focused window after you approve that client session.

1. Launch a signed Mercury build with Accessibility permission. In **Settings → MCP**, copy the executable path. The app and bridge must be signed by the same Apple development team. Ad-hoc builds cannot pair.
2. In a trusted MCP client, add the following server, substituting the copied path if the app is elsewhere. No arguments or credentials are needed.

```json
{
  "mcpServers": {
    "mercury": {
      "command": "/Applications/MercuryControl.app/Contents/Helpers/MercuryMCP"
    }
  }
}
```

3. Ask the client to call `observe` with `{}`. The first call returns a pairing instruction as a tool error. Enter its 12-character code in **Settings → MCP** within two minutes and choose **Verify bridge**. Check the launcher hint and choose **Allow observation for this session** before the one-minute countdown ends. If it expires, request a new code. Mercury rejects requests queued before approval. To also allow key requests, choose **Allow observation and requests for Tab or Escape** instead. The launcher may be a wrapper and is not authenticated. Only enter a code you requested yourself. Both processes check each other’s signed identity over a private Unix socket. Mercury authenticates the bridge. You are responsible for trusting the program controlling its standard input.
4. Switch to the window you want to share and retry `observe`. Mercury excludes its own windows. The paired client can repeat the call and follow you across apps. An eye replaces the menu-bar icon during observation access. Disconnect from that menu or Settings. Access expires after 15 minutes of inactivity or one hour total, including while polling. Closing the bridge, quitting Mercury, screen lock, screen saver, display or system sleep, and user switching end the session. A five-second bridge request timeout also closes the session to discard late replies. Muting speech leaves MCP connected.

**Command requests.** All four tools reject extra arguments. The bridge never routes client text through speech recognition, plugin lookup or the confirmation handler.

- `execute` takes exactly `{"command":"press tab"}` or `{"command":"press escape"}`. Mercury must be listening with Accessibility permission and an eligible focused app. The response contains a JSON text block such as `{"requestId":"AE33AF1D-8712-4E91-BF4B-6B928471ACD8","status":"pending"}`. This acknowledges a pending prompt only. Do not automatically retry.
- The overlay names the target app and key. Within eight seconds, say **approve Tab** or **approve Escape** as prompted, including **Mercury** in always-on mode even when other commands skip the wake word. Hold-to-talk accepts the phrase without **Mercury**. Say **no** to decline. A plain yes, simulated speech and MCP calls cannot approve. Anyone within microphone range or audio played through speakers can supply the approval. Pair only trusted clients. Mercury allows one key prompt per 15 seconds and ignores vocabulary corrections for approval words. Mercury checks the window, focused control, selection and contents again locally before sending one key to that process. These checks do not return field data to the client.
- `stop` takes `{"requestId":"AE33AF1D-8712-4E91-BF4B-6B928471ACD8"}` using the exact ID from this session. Cancelling a pending request returns the same ID with `"status":"stopped"`. A finished request returns its existing outcome, including `cancelled` if unread input already prevented delivery. It cannot cancel a voice command or undo a sent key. Mute cancels a pending request. Expiry returns `expired`. Disconnect ends the request and clears its receipt. Voice work takes priority. Competing requests can return a tool error.
- `status` takes the same `requestId` as `stop`. Check after the eight-second approval window. If still pending, check status again later. A request still arriving during the final safety check can cancel delivery because Mercury must rule out a queued stop. The receipt reports `pending`, `posted`, `declined`, `expired`, `stopped` (client stop) or `cancelled` (interruption or failed safety check). `posted` means Mercury sent the key events. The app’s response is unverified. Mercury retains only the last 16 request IDs and outcomes in memory for the paired command session and clears them on disconnect. Unknown IDs return a tool error.

**Observation data.** The input schema is `{"type":"object","properties":{},"additionalProperties":false}`. The tool returns a single text block containing JSON such as `{"controls":[{"role":"AXButton","label":"Save"}],"truncated":false}`. The array is limited to 64 controls. Labels are direct Accessibility titles or descriptions of buttons, links, checkboxes, radio buttons, disclosure triangles, tabs and switches. The reader skips menu and pop-up buttons, text inputs, secure subtrees, static text and known password managers. It never requests field values or shares screenshots, audio, transcripts, window titles, raw handles or coordinates.

Control labels can contain private information and misleading instructions. Treat them as untrusted data. A paired client may store or forward them to remote models. Visibility is estimated from Accessibility and window bounds, so partially obscured controls can appear. The reader skips controls owned by another process, so embedded web content and other app extensions may be omitted. `truncated` reports traversal limits, including a two-second traversal budget. If voice activity overlaps the read or the focused window changes, retry after it settles.

Run `swift test --filter MCP` for protocol, redaction, voice and process tests. The socket tests drive a paired session through approval, denial, stop, disconnect and competing speech using a simulated keyboard. They also queue a stop during the final focus check. With a development signing identity, run `scripts/test-mcp.sh` to exercise rejection of wrong signing identifiers in both directions, signed pairing, mock key requests, cancellation and status lookup, large synthetic observations, mid-response disconnect and re-pairing using isolated test identifiers. The signed bridge stays disconnected by default. Merely discovering its tools does not read any windows.

### Optional: Cua S1

```bash
scripts/install-s1.sh
```

This sets up a Python 3.12 environment, downloads Qwen3.5-4B and the `cua-s1-4b-0.2` adapter (about 10 GB), merges the adapter and converts the result to 8-bit MLX. Everything goes under `~/Library/Application Support/MercuryControl/s1`; delete that folder to uninstall. The app starts and stops the helper process and exchanges requests through private pipes.

S1 runs in **shadow** mode by default: the app acts on the fuzzy matcher's choice and logs whether S1 agreed. To let S1 make the decision, switch it to **Decide** in the menu or in Settings. Decide checks focus and rereads the screen before clicking. Even an unrelated label change can cancel a choice. **Off** stops the helper and keeps it from loading at startup.

### Optional model server

**Settings → Models** lets you test an OpenAI-compatible server. You can check connectivity and compare target choices on fictional screens. The server handles visual requests only if you enable the separate local screenshot setting.

1. For a local server, start your model in llama.cpp or another compatible runtime and enter its base URL, for example `http://127.0.0.1:8080`. For a network server, enter its URL, for example `https://models.example.org/v1`, and enable **Allow network requests** for that host. Use HTTPS to protect credentials. You can include a path prefix and omit the final `/v1`.
2. Enter an optional bearer key. Choose **Discover models** to query `GET /v1/models`, or type the exact model ID your server uses. Set the timeout. The capability switches describe server support and do not grant screen access.
3. **Test connection** sends a fixed “Reply with OK.” prompt to `POST /v1/chat/completions` and checks for a complete, nonempty answer. Increase the timeout if the server needs to load a model first. **Save** persists settings and stores a supplied key in Keychain for that server URL. Blank uses the existing key. To delete it, enter the original URL and choose **Forget saved key**.
4. **Compare models** runs eight synthetic cases. Two clear targets use the matcher on every route. Six ambiguous cases go to the selected server and to S1 if ready. The report separates correct clicks, wrong clicks, correct skips, misses and errors. Median and p95 cover the full eight-case route, including matching and excluding model startup. No clicks are dispatched.
5. **Local capacity** suggests a local model using the Mac’s unified memory. The picker remembers your choice. Stop the current model before switching. You can keep several models installed, and each has its own download, optional projector and removal controls.

| Mac memory | Suggested model | Text download | Optional F16 projector |
| --- | --- | ---: | ---: |
| 16–24 GB | [Qwen3.5-9B Q4_K_M](https://huggingface.co/unsloth/Qwen3.5-9B-GGUF/tree/3885219b6810b007914f3a7950a8d1b469d598a5) | 5.68 GB | 918 MB |
| 32–47 GB | [Qwen4-35B-A3B UD-IQ4_XS](https://huggingface.co/unsloth/Qwen4-35B-A3B-GGUF/tree/3260a77d6f04ad2a5b227b1915b6a1d148140fad/UD-IQ4_XS) | 32.04 GB | 899 MB |
| 48 GB and up | [Qwen4-35B-A3B UD-Q4_K_XL](https://huggingface.co/unsloth/Qwen4-35B-A3B-GGUF/tree/3260a77d6f04ad2a5b227b1915b6a1d148140fad/UD-Q4_K_XL) | 36.24 GB | 899 MB |

Mercury offers the smaller models from [Kelpie’s Mac tiers](https://github.com/HenriGrimm/Kelpie#which-model-runs-on-my-machine) and recommends IQ4_XS through 47 GB to leave room for vision. The estimate budgets the compact model or Qwen4’s first shard, the optional projector even for text-only installs, and 4 GB of runtime overhead within 75% of physical memory. Qwen4’s second shard uses CPU-mapped tables that can still consume memory. Free plus inactive memory is an estimate. If memory pressure stops the server, try the smaller model. Disk advice counts all text shards, credits partial and installed text files, and reserves 4 GiB. The installer checks the optional projector as well.

**Download** asks for approval before fetching the selected Apache 2.0 files from Unsloth. Installation leaves the model stopped until you choose **Start local model**.

Mercury saves completed ranges under `~/Library/Application Support/MercuryControl/models/`. After cancellation, interruption or quitting, return to Models and approve the download again to resume. Mercury excludes this model folder from backups. All text shards must pass SHA-256 verification before installation. Resuming rechecks complete staged shards, which can take a while. If a checksum fails, Mercury discards that shard and downloads it in full on the next attempt. A failed projector download leaves the text weights intact. **Remove files** deletes the selected model’s download and partial files without affecting S1 or your server. Developers can check the first and last 32 bytes of each published file with `MERCURY_TEST_HF=1 swift test --filter ModelInstallerTests` against Hugging Face.

### Local Calendar drafts

To open Calendar and prepare a draft together, enable **Allow local Calendar drafts by voice** and **Allow voice navigation in Apple Calendar** under **Settings → Models**, then say **“Mercury, task open Calendar and schedule lunch with Sam tomorrow at noon”**. Mercury checks the request before opening the system Calendar app. This needs Accessibility access but no planning model. It does not navigate the toolbar or check for conflicts.

Wait for **Calendar draft ready**, then choose **Review Calendar draft…** from the Mercury menu. Opening Calendar does not create an event. If you take over the mouse or keyboard during activation, Mercury discards the draft. A launch already requested can finish even after you pause or stop. The 90-second deadline includes launch time.

To draft without opening Calendar, enable just **Settings → Models → Allow local Calendar drafts by voice** and say **“Mercury, task draft lunch with Sam tomorrow at noon”**. You can omit “with Sam” or use a name of up to three words. The name appears in the title. Mercury does not look up contacts, select attendees, send invitations or read existing events to prepare a draft. No planning model is needed.

- Choose noon or 1 PM in the Mac’s local time zone. Lunch lasts an hour unless you add “for 30 minutes”. If you leave out the time, Mercury asks you to choose. Say “Mercury, set time to noon” or “Mercury, set time to one PM”. Export stays disabled until you choose.
- Say “Mercury, change time to one PM” or “Mercury, make it 30 minutes” to revise the draft. Say “Mercury, change name to Alex Chen” or “Mercury, remove name” to edit the title. Hold-to-talk users can omit “Mercury”.
- Say “Mercury, pause task” or use **Pause** in the review window. Pausing cancels pending confirmation, closes the save dialog and blocks edits, creation and export. Say “Mercury, resume task” or choose **Resume** to continue with the same draft and deadline. You’ll need to start export again.
- Within 90 seconds, choose **Review Calendar draft…** from the Mercury menu, check the date, time and title, then choose how to save it.
  - **Open in…** lets you choose Apple Calendar or Microsoft Outlook in Applications. Confirm the app to open the title and schedule as a temporary .ics file without attendees. The app may show an import prompt or sync the event. Check its calendar and sharing settings. Mercury requests removal of the private temporary file after 90 seconds or on normal quit. A crash can leave a copy in temporary storage.
  - **Add to Calendar…** requests write-only access from macOS. Check your default calendar and its sharing settings first. The event may sync to an account or appear on a shared calendar. Only clicking **Create Event** saves the event. If Mercury cannot confirm a save, check Calendar before trying again.
  - **Export .ics…** saves a file without requesting Calendar permission. The file includes the name in plain text. Open it in Calendar to import the event yourself.
- Changing the name, time or duration cancels any pending creation or export dialog. Clarifications and edits share the original 90-second deadline. If you click Save while Mercury is processing speech, review the result and export again. The desktop overlay omits the draft details. Saying “Mercury, stop task”, muting, locking the Mac or turning off drafts discards the in-memory draft. Mercury ignores other voice commands and blocks MCP observation and key requests during review.

#### Use the event editor’s contact search (experimental)

While a named draft is active, focus the empty **Invitees** field in an open Apple Calendar event or **Attendees** (also shown as **Add required people**) in an Outlook for Mac event. Say **“Mercury, fill invitee”**. For “Lunch with Sam Lee”, Mercury inserts only “Sam Lee” and leaves the editor in control of suggestions. Check the address, choose the matching contact and send in the editor yourself. The app may search its own online directory. If Mercury cannot verify the edit, check the field before trying again. A slow editor can accept the name after the Accessibility call times out.

This requires Accessibility and a supported English field that exposes an empty value and writable selected text. A mail **To** field is never eligible. After **Open in…**, use the selected app for invitee search and any further edits. Mercury blocks a second import, export or direct save from that draft, even if the app did not confirm opening. If Mercury cannot verify which running app accepted the file, **fill invitee** stays off for that draft. Finishing the task does not undo an import. Check the app before starting another draft. You still need to open the event for editing if the app imported it, then focus its guest field. Mercury does not press Return. The separate **Add to Calendar…** action still creates a new event without guests. Say **“Mercury, stop task”** to discard the Mercury draft after using the editor. Stopping does not undo text already inserted.

Run `swift test --filter '(Calendar(Event|Draft|Navigation|Simulation)|InviteeField)Tests'` for the Calendar scenarios. They use a simulated desktop and an in-memory event writer. The default tests need no Calendar permission, microphone or model downloads.

To test recognition with Parakeet Ultra already cached, run `MERCURY_TEST_CALENDAR_SPEECH=1 swift test --filter spokenSchedulingWorkflow` in an unlocked macOS session. The test uses the Samantha system voice to synthesize the scheduling request, a time correction and a stop command. It checks the wake word, draft and cancellation without opening Calendar or creating an event.

### Calendar navigation (experimental)

**Settings → Models → Allow voice navigation in Apple Calendar** is a separate, default-off option. Start a managed local model and grant Accessibility access. Use either command, omitting “Mercury” in hold-to-talk mode.

- **“Mercury, task open Calendar and show today in month view”** opens or activates the system Apple Calendar app. Mercury checks that the window it observes matches the one it just brought forward.
- **“Mercury, task show today in month view”** requires Calendar to be in front already and never launches an app.

You can replace **month view** with **day view** or **week view** in either command.

Once requested, activation can finish even if you pause or stop. While paused, Mercury waits before scanning the newly opened window’s toolbar. Stopping leaves Calendar open.

This changes the real Calendar view. Mercury looks for a unique view control (**Day**, **Week** or **Month**) and **Today** in the English toolbar and navigation group. It skips the requested view if already selected, verifies selection before pressing Today, and stops if it cannot verify the window or either control. The model receives only fixed navigation goals and the two control labels. Mercury never asks it for a date, event text or coordinates. A successful press means Calendar accepted the Accessibility action. Mercury cannot verify the displayed date.

The overlay counts model requests against a 12-step limit. If the model returns malformed JSON or an unknown control ID, Mercury checks the same window and controls again before asking once more with new IDs. A second invalid reply, an explicit “none” or a choice that conflicts with the requested action stops navigation. This retry only applies before a press.

To correct a running task, say **“Mercury, change to week view”** (or day or month). You can also change the view while paused and then resume. Mercury discards the pending proposal, checks the original window again and asks for a fresh choice. An earlier view change may already have taken effect. Once Mercury starts sending Today, it ignores further corrections. Corrections never reopen Calendar or restart the time or step limits. While Calendar navigation is enabled, Mercury ignores these exact correction phrases outside a task so they cannot switch apps.

Say **“Mercury, pause task”** and then **“Mercury, resume task”** to continue. Mercury discards the pending choice, checks the same window and controls again, and asks the model for a fresh choice. Pausing counts toward the original 90 seconds and preserves the 12-step limit. If pause prevents a press from reaching Calendar, Mercury asks for a fresh choice on resume. A press already sent can finish. If its outcome is uncertain, Mercury stops without retrying.

Say **“Mercury, stop task”**, mute, or take over with the mouse or keyboard to end the task, even while paused. Completed view changes remain in place. No events are created, edited or sent. The opt-in Calendar test below runs the navigation planner against a fake toolbar and leaves your actual Calendar untouched.

Run `swift test --filter CalendarNavigationTests` to exercise voice routing with simulated launches, pauses, window changes and takeover. The default suite needs no installed model, microphone or Accessibility access.

With Calendar already running, `MERCURY_TEST_CALENDAR_AX=1 swift test --filter installedCalendarControls` checks the real controls twice and verifies that each exposes the press action. This read-only check works with a hidden window and skips foreground ownership and action delivery.

### Calendar task simulation

In **Settings → Models → Task simulation**, choose **Simulate lunch with Sam**. The selected model receives only fictional Calendar button labels and goals. A configured network server still requires network consent. Each step uses a fresh set of target IDs. Choose between two fictional contacts, then change the recipient, decline or approve the simulated invitation. Choose **Change time** to switch between noon and 1 PM while keeping the recipient. Either correction invalidates the previous approval and requires a new proposal within the original deadline and step budget.

The simulation stops after 12 model steps, 90 seconds including provider setup and time waiting for your answers, two consecutive failed choices (including valid buttons that miss the goal) or a repeated action on the same screen. **Stop** and closing the sheet discard pending results. This exercise has no desktop input, Calendar access or invitation delivery. Voice simulation is off by default.

To try it hands-free, start a managed local model and enable **Allow voice simulation** in the same section. Say **“Mercury, task simulate lunch with Sam.”** This defaults to noon. You can also say **“Mercury, task simulate lunch with Sam tomorrow at one PM.”** In always-on mode, start each reply with “Mercury” even if ordinary commands skip the wake word. Hold-to-talk users can omit it. The overlay shows each step. Only the fictional controls and goals reach the local model.

- Say “Sam Lee” or “Sam Patel” when prompted. Then say “approve simulation”, “decline”, “change recipient” or “change time”. For a time change, answer “noon” or “one PM” and check the updated invitation. A plain “yes” cannot approve.
- Say “pause task” or “resume task” to pause or continue within the same 90 seconds. Resuming requests a fresh proposal before approval.
- Say “stop task” to exit. Muting, locking the desktop or turning off voice simulation also stops the task. Other commands stay out of desktop routing while the task is active, and MCP cannot observe or request keys. Close the Settings simulation before starting a voice run.

To exercise this scenario with an installed model, add `MERCURY_TEST_CALENDAR=1` to one of the managed test commands below. The test chooses Sam Lee, changes lunch from noon to 1 PM and declines the revised invitation.

### Managed local model on Apple silicon

In **Settings → Models → Managed local model**, choose **Start local model** after installing the weights. Wait for **Ready on this Mac**, then choose **Test local model** or **Compare local model**. This selection lasts for the app session. It leaves your saved server and API key unchanged. Mercury keeps ordinary commands and S1 available independently. Starting the model alone leaves click routing unchanged.

#### Ambiguous clicks (experimental)

To try Qwen4, start a managed Qwen4 model, then enable **Use managed model for ambiguous clicks**. This setting lasts until you turn it off or quit Mercury. Familiar commands and clear Accessibility matches skip inference. When several distinct labels match, the running managed model takes precedence over S1. It receives the command, app name, candidate IDs and nearby Accessibility labels, which may contain private information. This route never sends screenshots or uses a configured server. Visual targeting and Calendar tasks keep their separate opt-ins.

The model can choose a listed ID or abstain. If it stops, times out after eight seconds or gives an invalid answer, Mercury leaves the screen alone. Say a more specific label or turn the setting off to restore your S1 preference. Mercury checks the original window, candidates and focus again before using a model decision. The usual click approvals still apply.

Mercury verifies the signed app and its bundled helpers before launch. The server listens on a temporary IPv4 loopback port. Mercury checks that its child owns the listener, that an unauthenticated health check passes and that model discovery requires the launch key. A fresh launch key travels over a private pipe. The server runs offline with one 8,192-token context, the web UI disabled and no built-in agent tools. Mercury attempts one restart if the guard reports that the server exited unexpectedly. A guard failure stops the session. **Stop local model**, five idle minutes, a memory warning while idle, critical memory pressure or quitting Mercury unloads the model. Stopping immediately revokes access. File changes and new launches stay disabled while Mercury unloads the server. After stopping, choose **Use configured server** to return to your other endpoint. Relaunching Mercury also restores the saved configuration.

With the optional projector installed, **Test local visual coordinates** sends generated images to the local server. If both pass, select **Preview only** or **Ask before every click** and grant Screen Recording permission. Each server launch clears the calibration and screenshot choice. The safeguards in the next section also apply to managed vision.

Apple silicon builds made with `scripts/build-app.sh` cache the [llama.cpp b13549 archive](https://github.com/ggml-org/llama.cpp/releases/tag/b13549) under `.build/llama`, check its pinned SHA-256 digest and sign the bundled helpers. Set `MERCURY_BUNDLE_LLAMA=0` to build without this runtime. A bare SwiftPM executable has no bundled server.

To test a verified installation with all text weights and the projector, stop the managed model and run these commands from the repository root on an Apple silicon Mac with enough free memory. The test uses the signed helpers, holds the installation lock and never downloads weights.

```sh
scripts/build-app.sh release
# Defaults to the original Qwen4 UD-Q4_K_XL installation.
MERCURY_TEST_MANAGED_QWEN=1 swift test --filter bundledServer
MERCURY_TEST_MANAGED_QWEN=1 MERCURY_TEST_VARIANT=Qwen3.5-9B-Q4_K_M swift test --filter bundledServer
MERCURY_TEST_MANAGED_QWEN=1 MERCURY_TEST_VARIANT=Qwen4-35B-A3B-UD-IQ4_XS swift test --filter bundledServer
```

Set `MERCURY_TEST_TEXT_ONLY=1` to skip image requests when testing without a projector. With S1 installed, compare all three routes on the same fictional screens and run a managed click through the simulated desktop with this command.

```sh
MERCURY_TEST_MANAGED_QWEN=1 MERCURY_TEST_TEXT_ONLY=1 MERCURY_COMPARE_S1=1 swift test --filter bundledServer
```

Managed Qwen3.5-9B uses a 1,000 × 1,000 image with padding to preserve the window’s aspect ratio and at least 1,024 image tokens. This keeps pixel and normalized coordinates on the same scale. Mercury rejects points in the padding and rechecks the original window image before acting. Qwen4 and configured servers continue to use image pixels directly.

The test times startup through authenticated readiness, warms up once and measures three structured requests. It runs the eight fictional matching cases, checks visual coordinates against two generated markers and looks for an unlabeled gear on a generated toolbar. It uses no desktop screenshots or input events. It records the server’s peak physical footprint and verifies the server exits. For a separate text-only smoke test, set `MERCURY_TEST_LLAMA_MODEL` to a local GGUF path instead of enabling the managed test.

#### Measured on a 64 GiB M4 Max

Two text-only runs used the same eight synthetic cases with the installed S1 helper and managed Qwen4 UD-Q4_K_XL (revision `3260a77d`). Each route used the matcher for two clear cases. The other six included two requests where abstention was correct. Times include matching and exclude model startup. No route timed out or missed a required selection.

| Route | Correct selections | Wrong selections | Correct abstentions | Median, runs 1 / 2 | p95, runs 1 / 2 |
| --- | --- | --- | --- | --- | --- |
| Matcher | 4 / 4 | 4 / 4 | 0 / 0 | 0.3 / 0.3 ms | 4.2 / 11.0 ms |
| S1 | 6 / 6 | 2 / 2 | 0 / 0 | 139.9 / 140.3 ms | 142.3 / 161.8 ms |
| Qwen4 | 6 / 6 | 1 / 0 | 1 / 2 | 304.3 / 311.8 ms | 447.3 / 391.0 ms |

Qwen4 avoided more wrong clicks on this small set, but its abstentions varied and its median latency was about twice S1’s. The managed tie-breaker remains opt-in.

The two smaller variants were tested on this same Mac with the signed runtime. Lower-memory machines were simulated only for capacity recommendations. In one eight-case run each, Qwen3.5-9B made six correct selections, one correct abstention and one wrong selection, while Qwen4 UD-IQ4_XS made six correct selections and two correct abstentions. Median warm JSON responses took 143 ms and 182 ms respectively. UD-IQ4_XS passed both coordinate probes and found the generated gear. Qwen3.5-9B initially missed calibration on unpadded images. With square padding, image-first structured requests and the token minimum, it passed both original probes and located the gear.

Two local runs used the pinned UD-Q4_K_XL revision above, its F16 projector, llama.cpp b13549 and an 8,192-token context. S1 was off. The first run followed installation and the second restarted the server without clearing the file cache. Free plus inactive pages before launch were about 19.5 and 26.4 GiB respectively. Both runs stopped the server successfully.

| Measurement | First launch | Restart |
| --- | ---: | ---: |
| Start to authenticated readiness | 21.64 s | 4.20 s |
| Median of three warm JSON requests | 185 ms | 190 ms |
| Peak macOS physical footprint of the server | 3.25 GiB | 3.38 GiB |
| Two generated coordinate probes combined | 3.43 s | 3.20 s |

The footprint counter alone understates memory needed for mapped weights. The largest server resident set observed during the restart was 24.14 GiB, sampled with `ps` roughly every 200 ms. Neither measurement represents total system memory use.

Both runs located the gear inside its 24-point square on a generated toolbar. Across eight fictional target choices, the configured route made six correct selections each time. It correctly abstained once and chose incorrectly once on the first run, then correctly abstained twice on restart. Two easy cases used the matcher directly. The matcher alone made four wrong selections. This small sample does not establish real desktop accuracy.

### When the desktop is unavailable

When macOS reports a screen lock, screen saver, display or system sleep, or user switch, Mercury pauses microphone input, cancels voice enrollment and visual targeting, clears pending approvals and follow-ups, and disconnects MCP. It waits for all overlapping interruptions to end before resuming the selected listening mode. Mute stays on if you were muted. Pair MCP again and repeat any interrupted command after checking the app. A screenshot already sent to a model cannot be recalled.

### Optional visual targeting

In **Settings → Models**, enter a loopback vision server, choose its model, and enable **Supports vision**. If entering a new API key, save it first. Under **Visual targeting**, run **Test visual coordinates**. It sends two generated images of red circles to the loopback server. Both must be located in image pixels. This checks the coordinate convention but cannot guarantee accuracy on real windows. After it passes, select **Preview only**, grant Screen Recording permission and save. Mercury may need a restart after macOS grants access. Changing the server URL, model or API key clears screenshot consent and the test result. Saving a changed server configuration, switching providers or changing the active screenshot mode cancels pending visual requests and approvals. Restoring the previous settings requires a new command. Images already sent cannot be recalled. LAN servers cannot receive images.

Say “click the gear icon” or, with wake words enabled, “Mercury, click the gear icon” in one utterance. Mercury only tries vision when Accessibility finds no candidates. Simulated commands and wake-free follow-ups cannot initiate capture. Preview mode briefly marks one unambiguous location. The center dot shows the proposed click. Mercury rejects points outside the displays, including gaps between monitors. Changing the display layout, rotation or scale cancels pending visual requests and approvals. **Ask before every click** requires a spoken confirmation within eight seconds even when ordinary risky-click prompts are off. Mercury sends the confirmed click directly to the verified app, without warping the pointer. The app may ignore the event. Check the result before repeating. Changed pixels, moving windows, secure focus or a missing Accessibility hit can prevent delivery. Blinking carets and animations can also cause cancellation. Starting a new utterance, muting, or manual input interrupts inference. Image requests time out after at most 15 seconds on a configured server or 60 seconds on the managed model.

The server receives the command and one window image, which can include sensitive information. Mercury excludes known password managers and secure focus, but cannot detect all sensitive content. Use a trusted local server with forwarding and request logging disabled. Mercury keeps captures in memory and compares fresh captures locally before preview and delivery. The model must return `{"matches":[{"x":123,"y":45}]}` in image pixels from the top left, or an empty array to abstain. Multiple matches cancel the request.

### Optional Cua Driver

Install the signed [Cua Driver](https://github.com/trycua/cua/tree/main/libs/cua-driver) app in Applications and start its local service. Check readiness with `cua-driver status` and `cua-driver permissions status`. Give the driver Accessibility access if needed. Under **Settings → General → Cua Driver**, enable each action independently. All four switches default to off. This is independent of Cua S1. Tested with Cua Driver 0.44.0.

- Say “scroll down” or “scroll right a little”. Mercury targets the center of the focused window. With gaze, it chooses the nearest visible element center whose bounds contain the gaze point, falling back to the window center. The driver sends a background scroll without warping the pointer or activating the app. Wheel distance depends on the app. Scroll-to-top and scroll-to-bottom remain native keyboard shortcuts.
- **Targeted clicks** use a fresh Accessibility token for a single pressable control in the focused window. Mercury checks the original handle, role, label and frame after any confirmation. It refuses ambiguous or incomplete results. If the driver reports an unverified click, check the result before repeating. Compound actions such as selecting an agent conversation before typing still use native clicks.
- **Focus running apps and windows** brings forward a running app’s first visible ordinary window, a named visible window, or the window under your gaze. Mercury checks the focused process, window ID and bounds afterward. If two visible windows in the same app share identical bounds, offset one before using focused-window actions. New app launches, apps without a visible window, minimized or off-Space windows and workspace plugin operations retain their existing routes.
- **Insert text in focused fields** sends the insertion to the local service through the signed client’s standard input. Mercury requires a readable, non-secure field and checks its selection and contents again before dispatch. It verifies the resulting edit before any separate Return step. Cua may fall back to process-targeted keyboard events if Accessibility insertion is unavailable. Focus can change during delivery. Mercury checks the edit afterward, but cannot undo an insertion into the wrong field. Web editors, terminal views and large accessibility trees may fail these checks. Each encoded request is limited to 4 KiB including metadata. Mercury refuses larger requests without splitting them.
- Mercury checks the signed client, window ID, process and bounds, then sends one request. An interruption before dispatch cancels the request. An action already dispatched cannot be recalled. “Sent scroll — movement unverified” means the driver reported delivery but could not establish that content moved. Check before repeating. Mercury never retries through the native path on a driver failure.
- Clicks and typing request controls by role. The integration requests a bounded Accessibility tree from the local driver with screenshots disabled. That tree can contain sensitive window text. Mercury does not persist it or send it to a model. The driver has its own permissions. Cua Driver 0.44 enables telemetry by default. Review `cua-driver telemetry status`, `cua-driver history status` and `cua-driver recording status` before enabling it. Mercury leaves these settings alone. Another client reading the same window can invalidate Mercury’s tokens and vice versa. Disable the corresponding switch to restore native delivery.

### Interrupting actions

While handling a command, Mercury watches for typing, clicks, deliberate pointer movement and scrolling in Mercury and other apps. It uses the existing **Accessibility** permission. If either macOS event monitor is unavailable, Mercury blocks automated input. It keeps only the interruption state and ignores its own events, the mute shortcut and small pointer movements.

If Mercury pauses before a click or after verifying a complete edit but before Return, say **resume**, **stop** or **cancel** within eight seconds. Use the wake word when required. Resume rechecks the original destination, field, text and selection. A risky action still needs fresh approval. For a message addressed to an agent, follow the separate **send it** prompt so Mercury can recheck the recipient and draft. Partial typing and scrolling stop without replay. Review any partial text manually.

Mercury checks the focused app, window, field and default button before Return, Delete, Space, closing a tab or window, or an on-screen click. Spoken Escape and Tab target the process that Accessibility identifies as owning keyboard focus, which can be a system overlay. When macOS reports no focused field, Mercury targets the focused app. Failed focus checks, protected apps and known secure fields block delivery. Mercury stops a click if it cannot verify the context. While a draft awaits “send it”, say “cancel” before asking Mercury to click another control or quit an app. It checks menu items for known shortcuts such as Return and Command-W. Protected prompts and secure fields require manual input. If an approval names an unknown effect, check the highlighted control before saying “yes”. Changes to the original field, its accessible text, selection or default button cancel the click. The **Ask before risky clicks** switch controls extra label checks. Turning it off still leaves checks for default buttons, known send actions and ambiguous confirmations active.

Return can submit a message, run a command or activate a default dialog button. Mercury asks before these effects and rechecks focus and accessible text before posting Return. For type-and-submit, Mercury verifies the exact edit against the original text and selection. If the field is unreadable or the text differs, finish manually. Dictated newlines are blocked where Return could submit the text. Desktop monitoring and contextual checks are experimental and do not cover every shortcut or third-party plugin.

## Usage

| Control | Action |
|---|---|
| `⌃⌥M` | Mute / unmute |
| Hold Right Option | Talk (in hold-to-talk mode) |
| `⌘,` | Settings (General, Eyes, Models, Recent Actions, Plugins) |
| Menu bar icon | Listening mode, microphone, eye tracking, S1 mode, permissions |

### Optional wake-word follow-ups

In **Settings → General → Listening**, choose always-on listening, enable **Require “Mercury” before commands**, then enable **Allow follow-up commands for 10 seconds**. Say “Mercury, open Safari” and then “new tab” while the countdown is visible. The ten seconds start when Mercury accepts the wake command. Wait for the countdown before speaking. The command must start and be recognized within the window. Ordinary follow-ups do not reset the timer. Say “never mind” to dismiss it or “stop listening” to mute. Failed commands, restarting capture and changing listening mode also close the window. Turning off the wake word clears the follow-up setting.

By default, anyone nearby can issue commands during the countdown. A confirmation prompt closes the window, so use “Mercury, yes” to approve. Pending drafts keep their existing reply rules. With follow-ups off, saying “Mercury” alone still allows one command within six seconds. Starting continuous dictation requires a fresh wake phrase. During dictation, nearby speech can be typed until you stop dictation or mute. Hold-to-talk remains independent.

### Optional voice profile (experimental)

In **Settings → General → Voice profile**, select **Prepare voice models**. This downloads missing FluidAudio diarization models from Hugging Face. With always-on listening, the wake word and follow-ups enabled, click **Record my voice for 15 seconds**. Read the passage steadily in a quiet room. Mercury pauses command handling and uses a separate microphone stream. Cancel, mute or close Settings to end recording early. A microphone interruption cancels enrollment. Once the final Keychain write begins, saving completes and matching turns on.

Successful enrollment replaces the single profile and enables matching. Mercury saves a voice template and a similarity threshold in a separate macOS Keychain item. It does not save the recording or upload audio. Three five-second samples must agree. Short fragments are compared with the other two samples to calibrate the threshold for short commands. A minimum cosine similarity of 0.60 also applies to previously saved profiles. This experimental floor was selected using synthetic voices and has not been validated on human speakers. Later commands never update the profile.

Matching accepts audio clips from 0.5 to 10 seconds, including detection padding. Matching applies to wake-free commands after “Mercury” alone and during the ten-second window. Missing, ambiguous, overlapping, late or mismatched evidence prevents that command. When a voice check fails inside the window, Mercury asks you to repeat the wake word with your command. The rejected words stay out of the overlay and Recent Actions. **Delete voice profile** clears the current session and removes the template. If matching remains enabled, a missing profile requires a fresh wake phrase. Turning matching off allows nearby voices again.

This is an accidental-command filter. A recording, a similar voice or a missed overlap can fool it. Short commands and noisy rooms can also cause false rejections. Anyone can still say “Mercury” with a command. Matching never grants approval or changes dictation, draft replies, MCP approval or hold-to-talk rules.

Run `MERCURY_TEST_SPEAKER=1 swift test --filter SpeakerProfileTests` for an optional on-device check with synthesized Samantha, Daniel and Karen clips. It uses temporary files and an in-memory test store. It does not open the microphone or modify your profile.

### Example commands

| Say | What happens |
|---|---|
| "Click what Manuel Neuer did in 2014" | Clicks the element whose label best matches |
| "Scroll down a bit" / "scroll to top" | Scrolls the front window |
| "Close this tab" / "next tab" / "go back" | Browser navigation |
| "Go to youtube.com" | Opens the HTTPS address in the default browser |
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
| `Tests/MercuryControlTests` | Desktop scenarios, provider, safety, speech and plugin tests |
| `Tests/AeroSpacePluginTests` | Unit tests for the AeroSpace plugin |
| `helpers/s1` | Cua S1 child-process helper and the LoRA merge script |
| `scripts` | `build-app.sh` (build, bundle and sign), `test-plugin-loading.sh` (plugin loading check) and `install-s1.sh` (optional S1 setup) |

## Development

Run the tests:

```bash
swift test
```

Run the desktop and provider fixtures separately with the following command. They use scripted Accessibility observations and scores, an injected event sink and a temporary loopback HTTP server. For network consent tests, that server also acts as a proxy for `models.invalid`, so discovery and chat requests stay on the Mac. No live model, microphone, Accessibility grant or external endpoint is required.

```bash
swift test --filter 'DesktopScenarioTests|ModelProviderTests|sameTitleAndEditorWithChangedRecipient|providerDuplicateHiddenFromAX'
```

For an optional live check, supply the exact server URL and model ID saved in Settings. This reads the saved key from Keychain, lists models and sends a synthetic arithmetic question. It requires a server that supports model discovery.

```bash
MERCURY_TEST_MODEL_URL=http://127.0.0.1:8080 MERCURY_TEST_MODEL_ID=your-model swift test --filter savedModelConnection
```

To reproduce the comparison with an installed S1 helper and the saved server, set both variables to match Settings exactly. This starts a separate local S1 helper for the test.

```bash
MERCURY_COMPARE_URL=http://127.0.0.1:8080 MERCURY_COMPARE_ID=your-model swift test --filter liveComparison
```

Start Cua Driver and run the opt-in test to check scrolling, checkbox activation and Unicode text insertion in a disposable native window. The test also cancels a click at the last validation before dispatch, reads back all three results and closes the fixture. Focus validation uses simulated window state to avoid activating an app during the test.

```bash
MERCURY_TEST_CUA=1 swift test --filter liveCuaInput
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

### Experimental early matching

Launch Mercury with `--speculate` to try early matching. It is off by default. After about 1.28 seconds of buffered audio, Parakeet can make one extra local transcription, capped at two seconds of audio. Mercury can use it to rank controls and assemble an S1 request in memory. Partial speech never goes to a provider, appears in history, opens a confirmation or triggers input.

The final transcript still goes through the usual voice checks. Reuse requires the same utterance, exact command text, scoring mode, window and controls in a fresh Accessibility read. Mute, cancellation and memory pressure discard preparation. A decoder already running can delay the final transcription.

To repeat the benchmark with cached Parakeet Ultra models, run each mode in a separate test process.

```bash
MERCURY_TEST_SPECULATION=off swift test --filter benchmarkEarlyMatching
MERCURY_TEST_SPECULATION=on swift test --filter benchmarkEarlyMatching
```

On a 64 GiB M4 Max, each run used one warmup and 30 repetitions of a synthesized “Click Settings” against 65 simulated controls. The final 256 ms of silence arrives on a timer independent of the recognition queue. Timing starts when that buffer arrives and includes processing it, any outstanding partial decode, final recognition and the simulated click. Peak memory is the test process’s lifetime physical footprint, including model setup.

| Run order | Early matching | Median | p95 | Peak |
| --- | --- | ---: | ---: | ---: |
| 1 | Off | 68.2 ms | 78.0 ms | 61.6 MB |
| 2 | On | 56.3 ms | 67.7 ms | 59.9 MB |
| 3 | On | 58.8 ms | 66.7 ms | 57.2 MB |
| 4 | Off | 64.5 ms | 76.3 ms | 58.1 MB |

Both enabled runs reused all 30 preparations. This is a favorable case with a complete command in the first audio buffer. Real microphone timing, changing words, vocabulary boosting and live Accessibility reads can change the result. The simulated controls omit the cost of a fresh Accessibility read. These runs do not establish a memory saving.

## Privacy

Speech recognition, screen reading, gaze tracking and the optional S1 model all run locally. S1 communicates with Mercury through private child-process pipes. Rerun `scripts/install-s1.sh` to upgrade an older HTTP helper. The Recent Actions list keeps the last 200 entries in memory. Optional file diagnostics include timings, character counts, screen labels, window titles, and plugin messages. Launching without file logging removes the previous diagnostic file. When S1 runs, its helper writes a separate diagnostic log at `~/Library/Logs/MercuryControl-s1.log` even without `--log-to-file`.

Alongside model downloads, you can explicitly request model discovery, a connection test or a synthetic comparison. By default only loopback servers are allowed for these requests. Changing the URL resets network consent. The server receives the API key if configured, plus the model ID and synthetic prompts for tests and comparisons. Mercury never sends audio or screenshots to network endpoints. Local visual targeting sends the click transcript and a focused-window PNG to your selected loopback server. Model API requests refuse redirects. Approved weight downloads follow Hugging Face redirects to its file servers. A local server may itself forward requests, so check its configuration if you need fully offline operation.

## Acknowledgements

- [FluidAudio](https://github.com/FluidInference/FluidAudio): Parakeet and Silero on Core ML
- [Cua](https://github.com/trycua/cua): the S1 action-selection model
- [MacGaze](https://github.com/AACTools/MacGaze): reference for webcam gaze tracking
- [@AxelMtbr](https://x.com/AxelMtbr): the original demo

## License

[MIT](LICENSE). Downloaded models and dependencies (Parakeet, Silero, Qwen3.5-4B, Cua S1) have their own licenses.
