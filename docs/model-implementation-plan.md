# Model implementation plan

Companion to [implementation-plan.md](implementation-plan.md), which owns shared execution, safety (#73), takeover (#72), simulation (#76), voice, MCP and the overall sequence. This document covers the model work: provider (#77), managed Qwen4 (#78), routing (#79), visual fallback (#69), agent (#74) and selection/speculation (#75). Line references are to `7ca2448`.

## Where things stand

- `S1Service` (`Sources/MercuryControl/S1Service.swift`) is the only model path: a child process over pipes, `choose(_: Arbiter.Request) -> (probabilities, ms)`.
- `AppModel.chooseTarget` (`AppModel.swift:1132`) hard-codes it: `Arbiter.judge` → `.ambiguous` → `s1.choose` → `Arbiter.choice(from:)` with `minimumProbability = 0.65`.
- `AppModel.performOnScreen` (`:919`) is where an unresolved click ends; `perform` (`:349`) is where a parsed `Command` is dispatched.
- `SpeechEngine.Event` has no partial transcript; Parakeet runs once per utterance.
- `PermissionsModel` has no Screen Recording entry. The README says "the only network access is downloading models".

## Interface decisions

**1. Separate scoring and generation.** S1 returns a probability per option. Chat models return text. Keep S1’s existing thresholds in its scoring path.

```swift
// MercuryCore
public protocol TargetScorer: Sendable {            // S1Service conforms unchanged
    func choose(_ request: Arbiter.Request, timeout: TimeInterval) async throws
        -> (probabilities: [String: Double], ms: Int)
}

public enum ModelCapability: Hashable, Sendable { case text, vision, structuredOutput }
public typealias ModelCapabilities = Set<ModelCapability>
public enum ModelLocality: Equatable, Sendable { case managedLocal, loopback, network(host: String) }

public protocol ModelProvider: Sendable {
    var id: String { get }
    var capabilities: ModelCapabilities { get }
    var locality: ModelLocality { get }
    func complete(_ request: ModelRequest) async throws -> String
}
```

Phase one implements `ModelRequest` with a prompt, optional in-memory PNG, optional JSON schema and token limit. The endpoint sets the timeout. The provider returns nonempty text and propagates Swift `CancellationError`. `ModelError` distinguishes consent, capability, transport, HTTP rejection and incomplete-response errors. The provider checks JSON syntax for structured requests. M3 and M7 must still validate decoded fields and current target IDs before acting.

**2. Egress is decided in one pure place.** `EgressPolicy.permits(_ payload: Set<PayloadKind>, to: ModelLocality, consent: EgressConsent)`, with `PayloadKind` = `.transcript`, `.screenLabels`, `.screenshot`. The provider calls it before building any request. Non-loopback needs `consent.network`; screenshots require separate consent and a local provider. Reject network images even with network consent. Document that a user-configured loopback proxy must itself run inference locally. Bind consent and credentials to the endpoint and require renewed consent when it changes. Defaults are all off.

**3. Loopback is literal.** Only `127.0.0.0/8`, `::1` and `localhost` count, and `localhost` is connected as `127.0.0.1`. A hostname that merely resolves to loopback is treated as network.

**4. Routing is a pure function.** `RequestRouter.route(_ context: RoutingContext) -> Route` in MercuryCore, with no provider reference, so #76 can run it unchanged.

```swift
public enum Route: Equatable, Sendable {
    case deterministic                      // parsed Command, or .confident verdict
    case scorer([Resolution])               // existing S1 shadow/decide
    case structuredTarget([Resolution])     // explicit Qwen4 tie-break
    case visual
    case agent(task: String)
    case clarify(String)
    case stop(String)
}
```

**5. Model answers are validated against what is on screen now.** `TargetValidator.validate(_ raw: String, options: [Arbiter.Option]) -> TargetDecision` accepts only an ID in the current option list or `Arbiter.abstainID`. Return a typed selection, abstention or invalid response without inventing a probability. Reject stale revisions even if the same ID reappears. `Arbiter.minimumProbability` stays S1-only.

**6. The agent emits a closed action set**, decoded by schema into `AgentAction` (`click(targetID)`, `type`, `key`, `scroll`, `openApp`, `ask`, `done`). Each maps to an existing `Command` or a press and goes through the shared executor. The agent never holds an `ActionExecutor`.

**7. Speculation returns a value, never an effect.** `Speculator` produces a `PreparedDecision` keyed by normalized transcript and snapshot identity. It has no reference to the executor or the confirmation prompt, so "prepare only" is enforced by construction.

## Staged PRs

Each PR is independently mergeable and leaves ordinary commands and S1 working.

### M1. Provider types and S1 extraction (#77)
- Add `ModelProvider.swift` and `EgressPolicy.swift` to MercuryCore; conform `S1Service` to `TargetScorer`; `AppModel.s1` is used through the protocol in `chooseTarget` and `shadowCheck`.
- No behavior change.
- Tests: `EgressPolicyTests` (table over locality × payload × consent); existing `S1ServiceTests` pass untouched.

### M2. OpenAI-compatible provider (#77)
- `OpenAICompatibleProvider` (MercuryControl): `POST /v1/chat/completions`, `response_format` JSON schema, `image_url` data URIs for vision. Ephemeral `URLSession`, no cookies or cache. The session delegate refuses every redirect.
- `ModelEndpoint` (URL, model ID, timeout, declared capabilities) in `UserDefaults`; bearer token behind a `SecretStore` protocol with a Keychain implementation.
- Settings section in `SettingsWindow.swift`: endpoint, manual model ID (with `/v1/models` discovery when it answers), "Test connection" sending a fixed synthetic prompt, the network opt-in with a plain list of what leaves the Mac, and a separate screenshot toggle that stays disabled until M6.
- Logging: status, duration and byte counts only. Update the README privacy section and add setup docs for both modes.
- Tests: an in-process `NWListener` mock server covering loopback success, a redirect carrying `Authorization` to another host (refused), 401, timeout, task cancellation closing the connection, malformed JSON, and schema-violating content. A network host with consent off must make zero connections.

### M3. Router and structured tie-break (#79)
- `RequestRouter`, `RoutingSettings`, `TargetValidator` in MercuryCore. `chooseTarget` becomes: judge → route → dispatch.
- New setting "Tie-breaker model": S1 (current modes) or Qwen4. Qwen4 asks for `{"target": "<id>|none"}` with the enum built from the current options.
- Begin with shadow comparisons using M9. Enable live choices only after #72 and #73. If the selected Qwen4 provider is unavailable, times out or returns an invalid choice, stop or clarify without clicking. Preserve S1’s existing independent behavior.
- Tests: `RequestRouterTests` (opt-outs, agent mode off, no vision provider, network consent off), `TargetValidatorTests` (unknown ID, abstain, prose around JSON), and mock-provider tests for timeout and a response arriving after the snapshot changed.

### M4. Catalog, hardware recommendation and installer (#78, #75)
- `ModelCatalog`: a pinned manifest per quantization (source repo and revision, every GGUF shard and the vision projector with size and SHA-256, license).
- `HardwareProbe` protocol (physical memory, current memory headroom, free disk, architecture) and pure `ModelRecommender.recommend(profile, catalog) -> Recommendation` including `.modelFree`. The user can override.
- `ModelInstaller` actor: approval sheet showing size, source and license; `Range`-based resume into `.partial` files; per-shard hash check; atomic move into `Application Support/MercuryControl/models/`; removal; cleanup of orphaned partials at launch.
- Tests: recommendation over simulated profiles (8, 16, 32, 64, 128 GB; low disk; Intel); installer against the mock server for interruption and resume, a corrupted shard, cancellation, disk full and a missing projector.

### M5. Managed llama.cpp runtime (#78)
- `LlamaServerRuntime`, modelled on `S1Service` (`@MainActor @Observable`, same `State` shape): launches a pinned `llama-server` on `127.0.0.1`, an ephemeral port and a random per-launch API key; polls `/health`; restarts once after a crash, then reports failure.
- Stops on idle timeout, `DispatchSource` memory-pressure warning and app termination. Verify the child exits on parent loss and add a supervising wrapper if needed.
- Exposes a `ModelProvider` with `locality == .managedLocal` by wrapping M2's provider.
- Tests: a fixture executable standing in for `llama-server` (slow start, crash, never ready, wrong key). Document the real-device smoke test: load time, peak memory and warm latency for UD-Q4_K_XL on a 64 GB Mac.

### M6. Visual fallback (#69)

Implemented in `AppModel.performOnScreen` using `VisualTarget.requested`, `VisualWindow` and `VisualFrame.point`. The route requires explicit speech, no AX candidate, loopback consent and a successful two-image pixel test. Confirm mode always needs fresh voice approval. Managed Qwen4 located a generated toolbar icon in two runs. Live app event delivery and physical multi-display compatibility still require manual testing.

Original scope
- Entered only from `Route.visual`: an unresolved explicit click, the feature on, and a local vision-capable provider that passes `EgressPolicy` for `.screenshot`.
- `ScreenCapturer` protocol over ScreenCaptureKit, capturing the focused window to memory only. Add Screen Recording to `PermissionsModel` and explain it at opt-in.
- `VisualTargeter` asks for up to three matches or an abstention; more than one match aborts. `CoordinateMapper` (pure, MercuryCore) converts image pixels to global points from the window frame and capture scale.
- Before clicking: preview with the existing highlight, re-read the window frame and owner (`ActionExecutor.windowOwner(at:)`), hit-test the Accessibility element at the point for a label and role to classify, and confirm when the effect is unknown.
- Tests: `CoordinateMapperTests` (1x and 2x displays, a secondary display with negative origin), plus fake capturer and provider for an unlabeled icon, a moved window, two matches and denied permission.

### M7. Agent (#74)
- `Command.task(String)` parsed from an explicit spoken prefix, and only when agent mode is enabled. Long utterances are never promoted to tasks.
- `AgentSession`: observe (`ElementCollector.snapshot`, compacted with IDs) → `complete` with the `AgentAction` schema → validate against the snapshot → shared executor → observe again. Limits: 12 steps, 90 seconds, two consecutive failures.
- Accept only eligible speech after the coordinator’s wake and speaker checks. Handle stop, cancellation and approval before corrections. Invalidate pending proposals on correction. Require local approval for invitations and halt on repeated steps without progress. Progress is shown through the existing overlay feedback.
- Tests on #76: calendar success, ambiguous recipient (asks), repeated failure (stops), denied confirmation, cancellation mid-step, step and time limits.

### M8. Speculation (#75)
- Tag partials and finals with the same utterance ID as #71. Trial bounded, low-priority re-transcription of the growing buffer with at most one partial in flight. Do not send partial speech over the network. Off by default until measured.
- `Speculator` prepares the snapshot (replacing `prefetchSnapshot`), candidate resolution and a provider prompt prefix. Adopt only after the final transcript passes eligibility checks and the utterance ID, content including literal text, provider settings and snapshot revision all match; discarded on change, mute, cancel or memory pressure.
- Tests: no executor call or confirmation before the final transcript; stale discard for each trigger. Report median and p95 time to first action and peak memory, on and off.

### M9. Shared-scenario comparison (#79)
- Run matcher, S1 and Qwen4 over #76 scenarios; report accuracy, abstentions and latency as counts and timings, without transcript or label text.

## Dependencies on shared work

| Needs | From | Blocks |
| --- | --- | --- |
| A destination and focus recheck callable immediately before any action, including a coordinate click | #73 | M6 click, M7 |
| Risk classification from app, role and label, with "unresolved" as an outcome | #73 | M6, M7 (invitations) |
| Pause, resume and revalidate hooks an agent step can await | #72 | M7 |
| Fake desktop driver, scripted transcripts and deterministic `ModelProvider` and `TargetScorer` fakes | #76 | M7 tests, M9 |
| A snapshot identity (pid, window, focus generation) usable as a staleness key | shared execution | M3, M6, M8 |

M numbers identify work packages. Follow the companion plan’s waves. Start M1–M2 alongside #76, then pair M3 with M9 in simulation before installing managed weights. Live M3, M6 and M7 require the coordinator’s snapshot revision, #72 and #73. Split M4’s recommendation policy from installer work so it can ship independently.

## Risks

- **Port squatting on loopback.** Another local process could take the port and receive prompts. Confirm the listener is our child process before the first request, in addition to the API key.
- **`llama-server` distribution.** Apple silicon builds bundle pinned b13549 with a companion process guard. The archive is checksummed and helpers are signed inside the app. The README describes the opt-out and on-device test.
- **Qwen4 verification.** The manifest pins the two text shards and optional F16 projector. A small instruction model exercises the packaged server. The [M4 Max results](../README.md#measured-on-a-64-gib-m4-max) cover the full verified installation, projector and generated visual probes. Each launch starts with screenshot access off.
- **Memory.** Qwen4 beside Parakeet, S1 and gaze may not fit comfortably below 64 GB. The recommender must be able to say "model-free", and the runtime unloads on pressure.
- **Partial transcripts cost ASR time.** Re-transcribing can delay the final transcript and erase the gain. M8 ships behind a flag with the measurement as its exit criterion.
- **Schema adherence varies by server.** A network endpoint may ignore `response_format`; `TargetValidator` and `AgentAction` decoding are the enforcement, not the server.
- **Prompt content in logs.** `Arbiter.request` embeds screen labels. Provider logs must stay at counts and timings, and the mock-server tests should assert this.
