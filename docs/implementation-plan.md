# Mercury Control implementation plan for issues 69–79

Based on `7ca2448`. This is a proposed delivery sequence. The [model and agent plan](model-implementation-plan.md) covers the six model-related tickets in detail.

**First milestone:** compare Qwen4 with S1 on the same ambiguous targets, using a configured local server and a simulated desktop. Record the choices without clicking anything. This tests whether a larger model helps before investing in a 36 GB download or giving it control of the desktop.

## Phase three verification

| Issue | User-facing behavior | Verification |
| --- | --- | --- |
| #69 | Unresolved explicit clicks can use a calibrated local model. The preview shows the proposed point. Changed displays, windows or consent invalidate approval. | `VisualTargetTests`, `VisualSafetyTests`, `DesktopScenarioTests` and the generated toolbar in the managed benchmark |
| #70 | A signed MCP client can request redacted observations and locally approved Tab or Escape. Stop and status are session-scoped. | `MCPTests`, `MCPPairingTests` and `scripts/test-mcp.sh` |
| #71 | Voice profiles and bounded follow-ups are optional. An uncertain speaker must use the wake phrase again. | `WakeSessionTests`, `SpeakerProfileTests`, `SpeechOwnershipTests` and the opt-in synthesized voices |
| #78 | Mercury installs verified Qwen4 files and supervises a loopback-only llama.cpp process. | `ModelInstallerTests`, `LlamaRuntimeTests` and the [managed benchmark](../README.md#managed-qwen4-on-apple-silicon) |

The hardware benchmark uses generated content. Testing a real UI still requires Screen Recording and Accessibility permission. Speaker accuracy in noisy rooms and event delivery across different apps require separate checks.

## Delivery order

Each row is an independently reviewable change or a series of small PRs. Work within a wave can overlap. Dependencies in the last column govern when to enable the feature. A partial PR should reference its issue and leave it open until all acceptance criteria pass.

| Wave | Issue and deliverable | Prerequisite or release check |
|---|---|---|
| 1 | [#76](https://github.com/angel12/mercury-control/issues/76) Extract execution boundaries and add the first scripted desktop scenarios | Reproduce current behavior before changing policy. Extend the suite with every later PR. |
| 1 | [#77](https://github.com/angel12/mercury-control/issues/77) Add provider contracts, then endpoint settings and transport | Test against a mock endpoint. No live desktop access required. |
| 2 | [#79](https://github.com/angel12/mercury-control/issues/79) Compare matcher, S1 and structured model choices in shadow mode | Use #76 and #77. Defer live decisions until #73 and #72. |
| 2 | [#73](https://github.com/angel12/mercury-control/issues/73) Classify actual effects and bind approvals to context | Start with #76 fixtures for keyboard and click parity. |
| 2 | [#72](https://github.com/angel12/mercury-control/issues/72) Interrupt queued inputs and add resume controls | Use #76 execution boundaries and recheck #73 before resuming. |
| 2 | [#75](https://github.com/angel12/mercury-control/issues/75) Extract capacity policy first | Test synthetic hardware profiles. Keep speech speculation for wave 4. |
| 3 | [#78](https://github.com/angel12/mercury-control/issues/78) Install verified weights and supervise llama.cpp | Reuse #75 capacity policy and #77 transport. External local servers remain usable independently. |
| 3 | [#71](https://github.com/angel12/mercury-control/issues/71) Add bounded follow-ups, then optional voice matching | Verify #73 approvals still require the original wake and draft rules. |
| 3 | [#70](https://github.com/angel12/mercury-control/issues/70) Ship read-only MCP observation, then execute and stop | Enable mutations after #72 and #73. No planner dependency. |
| 3 | [#69](https://github.com/angel12/mercury-control/issues/69) Preview local visual targets, then enable confirmed clicks | Use #79 with an authorized local vision provider and #72/#73. |
| 4 | [#74](https://github.com/angel12/mercury-control/issues/74) Run an explicit task in simulation, then in a real app | Require #79, #72 and #73. Start with Accessibility only. Vision and managed weights are optional. |
| 4 | Finish #75 speculation and #76 regression coverage | Compare against the non-speculative baseline and exercise stalled #74 tasks. |

## Wave 4 verification

**Phase 4 is complete.** The delivered scope covers bounded Calendar tasks (#74), opt-in early matching and hardware-aware model selection (#75), and simulated desktop regression tests (#76). See [PR #84](https://github.com/angel12/mercury-control/pull/84), [PR #85](https://github.com/angel12/mercury-control/pull/85) and [PR #86](https://github.com/angel12/mercury-control/pull/86).

Live .ics import verification, immediate hint refresh when an editor quits, and direct Outlook event creation without a file handoff remain outside the completed scope. If the editor quits, Mercury blocks guest insertion even while the old hint is visible.

The Calendar task has three distinct paths. The local model can navigate Day, Week and Month with Accessibility. Scheduling uses a fixed grammar, an editable draft and a local Create Event button. The local event writer keeps the name in the title. During draft review, “fill invitee” can insert that name into a focused Calendar Invitees or Outlook Attendees field. The editor handles contact search, selection and sending. Mercury’s own recipient selection and invitation approval use fictional contacts in simulation.

| Check | Evidence on the 64 GiB M4 Max |
|---|---|
| Scheduling and interruption (#74) | The signed app brought Calendar forward. A separate live test created, verified and removed one event. Keyboard input in Mercury and Calendar discarded the draft during a deliberately prolonged activation. These runs entered after speech recognition. |
| Local speech and planning (#74) | Synthesized speech passed through cached Parakeet, the wake gate, time correction and stop against a simulated desktop. Managed Qwen3.5 9B revised a simulated invitation and completed Day, Week and Month navigation after pause and resume against a fake toolbar. In a separate eight-scene comparison it chose six correct targets, skipped one correctly and chose one wrong target. |
| Early matching (#75) | A repeat of the [synthetic benchmark](../README.md#experimental-early-matching) measured median/p95 of 64.1/73.4 ms off and 53.9/66.3 ms on, with peak process footprints of 55.3 and 59.4 MB respectively. All 30 enabled runs reused preparation. Early matching remains opt-in. |
| Regression coverage (#76) | Run `swift test` for deterministic scenarios, including interrupted launches, wrong recipients, stale approvals, repeated proposals and unexpected input. The [Calendar checks](../README.md#local-calendar-drafts) describe the additional speech test. |

### Live Calendar verification, 20 December 2026

The following checks used temporary test harnesses on the same Mac. The default suite never opens the microphone or presses Calendar controls.

- **Microphone and draft.** A signed build captured three prompted commands through the default microphone and ran cached Parakeet Ultra and the wake gate. The combined scheduling command activated Calendar and prepared lunch for noon. The correction to 1 PM matched on the third attempt. It invalidated the pending confirmation, and invoking that stale confirmation produced zero writes. “Stop task” discarded the draft. This used timed recording windows and an in-memory event writer. It did not test continuous listening or send an invitation.
- **Real toolbar.** Managed Qwen3.5 9B selected Day, Week and Month in that order, each followed by Today. Calendar accepted all six Accessibility presses. Fresh reads confirmed the requested views. Calendar showed December 20 in Day view and December 2026 in Week and Month views. The original Month view was restored. Mercury itself checks view selection, not the displayed date.
- **Physical takeover.** A signed build held a real model reply for Day before returning it to the navigation task. Moving the mouse over Calendar stopped the task. The provider then returned the delayed reply and Calendar remained in Month view. This exercised AppKit input monitoring in the running app. The command-line runner alone gave no reliable takeover result.

### Live invitee search, 20 December 2026

A temporary harness ran the draft’s real Accessibility insertion in disposable event editors. Outlook exposed its empty Attendees field as “Add required people” without an AXEnabled attribute. Inserting “Sam” produced two matches. Apple Calendar exposed “Add Invitees”. One edit reported an uncertain result although the text appeared. After clearing the field, inserting “Jo” produced inline completion and a list of matches. No suggestion was accepted or invitation sent. Both test events were discarded. These checks started after speech recognition.

### Calendar and Outlook file handoff

The review window can open a guest-free .ics file with an explicitly selected app. The Swift tests exercise stale confirmation, pending speech, uncertain submission, duplicate prevention and guest-field routing. A separate local check verified the two installed signatures, the destination paths and temporary file cleanup with Launch Services simulated.

Live .ics import verification is deferred and is optional for Phase 4. To check it later with a disposable calendar, confirm **Open in…** separately for each app. Record whether the app imports immediately or asks first. Verify the title, date, start and duration, then focus the empty guest field and say “Mercury, fill invitee”. Verify suggestions without choosing a recipient or sending. Remove only the disposable events.

### Repeat the live checks

1. Use a disposable calendar and note the current view. Verify that the combined scheduling command reaches review and that a correction invalidates a pending confirmation. Discard the draft.
2. With the managed model ready, request each view and Today. Check the displayed date and view in Calendar. Restore the original view.
3. Move the mouse or click in Mercury during inference. Verify that no later control is pressed, even after the model replies.

## Shared execution contract

1. **Separate speech intake from work.** In [AppModel.start](../Sources/MercuryControl/AppModel.swift), the speech stream awaits `handle`, which awaits `perform`. Move long-running work into one owned task. Have a main-actor coordinator accept short events from speech, simulation, local UI and MCP. Carry a request ID, source, generation and deadline. Preserve the existing transcript session check, dictation order, plugin precedence and wake rules. Serialize ordinary voice requests in order and return busy for competing MCP execution. Expire queued work when its context changes.
2. **Make interruption independent of the queue.** After the applicable wake checks, route active-task stop, local approval, clarification and pause directly to the coordinator. Never interpret stop during a task as a click on a visible Stop button. Preserve the existing idle behavior. Cancellation invalidates outstanding proposals, approvals and queued continuations before requesting task cancellation. A late model response cannot revive them.
3. **Keep decisions separate from input.** Put immutable, Sendable observation summaries, proposed actions and policy decisions in MercuryCore. Keep AX handles, process access and event posting in MercuryControl. The coordinator owns a snapshot revision (PID, native window ID, focus generation and observation sequence) and a short-lived mapping from target IDs to handles. Accept an ID only for its originating snapshot. Re-observe after a change and revalidate immediately before input. Never give a model direct event-posting access.
4. **Use one approval path.** Bind approval to the request, specific effect, target identity, relevant content and expiry. Consume it once. A new destination or edited draft invalidates it. Only the local UI or an eligible voice reply can approve. Model output, screen text, simulated transcripts and MCP payloads cannot authorize a live action.

### #76 — Build the test harness first

- Start in `Tests/MercuryControlTests` with a fake desktop, clock, event sink and scripted model. Follow the injected closures in [DraftDelivery](../Sources/MercuryControl/DraftDelivery.swift). Replace direct snapshot reads and input posts at the boundary. Keep parsing, routing, approval policy and dispatch production code.
- A scene specifies windows, focused field, candidate IDs, timed input and expected state transitions. Record ordered proposals, approvals and delivered effects separately. Assert prohibited effects even when the final state looks right.
- First fixtures: a clear click with zero model calls, duplicate labels, stale focus after resolution, and two same-title agent windows. Add takeover during typing, changed recipient, unknown shortcut, disconnect, cancelled inference and a planner repeating an unchanged step as those features land.
- Run `swift test --filter DesktopScenarioTests` once the suite exists, then `swift test`. Default tests must require no microphone, Accessibility permission, network inference or model weights. Keep hardware benchmarks separately opt-in.

### #73 — Apply policy at the last meaningful step

Extend [RiskPolicy](../Sources/MercuryCore/Safety.swift) with a pure effect classifier. Feed it the app identifier, focused role, secure-field status, default control, shortcut and relevant target label. Return allow, confirm with a human-readable consequence, request clarification, or block. Start with a table of editor newline, chat send, destructive dialog, menu equivalent, protected prompt and unresolved high-risk context.

Split `type(pressEnter:)` and `openURL` in [ActionExecutor](../Sources/MercuryControl/ActionExecutor.swift) into separately validated steps. Re-read focus before Return. Apply equivalent checks to direct keys, AX presses and coordinate fallbacks. Preserve DraftDelivery’s stronger conversation, native window ID, text and provider checks and its uninterrupted final read-to-post sequence. A general approval cannot override a failed draft check. Add tests alongside ActionSafetyTests and DraftDeliveryTests for focus changes while a card is visible.

### #72 — Yield before the next input

- First inject an interruptible input sink. The existing background typing loop posts UTF-16 chunks and scrolls run in steps. Check a thread-safe generation token before each chunk, scroll step, click and Return, including after sleeps. Complete paired key-up events. Report partially delivered text and never replay it automatically.
- Then add a passive macOS input monitor scoped to active work. Tag Mercury-generated events, ignore its own hotkeys and filter pointer jitter. Store only event category and timing needed for takeover. Document permissions and test denied access. If monitoring is unavailable, leave unattended sequences disabled and explain why.
- Show the paused step with Resume and Cancel. Resume from a fresh observation only if the window, target, recipient and expected draft still match. Otherwise leave the draft for manual review. Test real and synthetic input, a stop while paused and intervention between the last character and Return.

### #71 — Preserve explicit confirmation semantics

Replace the one-use six-second `wakeArmedUntil` logic with a clock-driven state machine that retains the current behavior by default. Offer a separate opt-in follow-up window with a visible countdown and fixed expiry. Close on dismissal, mute, capture restart or listening-mode change. Keep hold-to-talk and dictation independent. A follow-up cannot waive the wake requirement for risky confirmations or broaden permitted draft replies.

Add an utterance ID to [SpeechEngine](../Sources/MercuryControl/SpeechEngine.swift) and associate a local speaker verdict with that exact utterance. Prototype an on-device embedding backend against consented samples before choosing a threshold. Make enrollment explicit, retain only the protected profile locally, discard audio and provide deletion. Unknown, overlapping, mismatched or unavailable speaker evidence requires a fresh wake phrase when matching is enabled. A positive match only permits a follow-up. Test expiry, delayed verdicts, missing profiles and deletion during a session with fake time.

### #70 — Keep MCP authority inside the app

Add a SwiftPM stdio bridge and package it in the signed bundle. Forward typed requests over authenticated local IPC to the running app, which retains Accessibility access. Verify the bridge identity and require local opt-in for each client session. Start with a protocol and packaging spike covering app unavailable, unsigned development builds and disconnect. Document a sample client launch and exactly what leaves Mercury.

- `observe` returns a bounded allowlist of visible roles and sanitized labels. Omit secure subtrees, field values, raw handles and screenshots. Treat client-visible output as an external disclosure.
- `execute` accepts one supported command and returns a request ID and status. Reject approval phrases, settings changes and unsupported plugin operations before dispatch. Never feed client text into the voice reply handler. Show the client source in local confirmation UI.
- `status` reads one of the last 16 request outcomes for the paired command session. Clear receipts on disconnect. Report event posting separately from any effect in the receiving app.
- `stop` cancels the client's own request directly. Disconnect invalidates its pending approvals. Keep the stdio reader responsive during execution. Exercise cancellation, approval denial, malformed messages, competing voice work and redaction with a mock client.

## First milestone decision

Freeze a small labeled set of synthetic screens before tuning prompts. Include repeated labels with distinguishing nearby text, a missing target where abstention is correct, and a clear target as a control. Replay the same snapshot and utterance through each route. In the offline suite use scripted responses to test the harness. In the opt-in benchmark record the actual model, quantization, hardware, prompt version and cold or warm state. Never count a mock response as a model result.

Report correct selections, wrong selections, correct abstentions, unnecessary abstentions, timeouts and median and p95 latency by route. Inspect disagreements individually. Any unauthorized input or accepted stale ID fails the release check. If Qwen4 adds wrong selections or offers no benefit on ambiguous cases, keep it experimental for that route and evaluate planning and vision separately.

## Release checks

Run the existing Swift suites and build the signed app using `scripts/build-app.sh release`. Verify the default experience with all new settings off, S1 absent, and no new permission prompts. Test optional permissions individually on a Mac using disposable documents and unsent drafts. Verify that disabling a provider cancels in-flight work and never changes the destination to another server. Update README privacy and setup guidance alongside each exposed feature. Keep the existing command path available if any optional component fails.
