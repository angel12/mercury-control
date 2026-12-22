import AppKit
import ApplicationServices
import AVFoundation
import FluidAudio
import Foundation
import MercuryCore
import MercuryPluginKit
import MercuryMCPKit
import Observation

/// Single source of truth for the assistant's status. Every subsystem (audio, router, actions)
/// reports through `send(_:)`; every view observes `status`.
@MainActor
@Observable
final class AppModel {
    enum EngineState: Equatable {
        case loading
        case ready
        case failed(String)
    }

    /// What was heard and what happened, shown briefly next to the mascot.
    struct Feedback: Equatable {
        var heard: String
        var result: String
        var succeeded: Bool
    }

    /// One line of the Recent Actions list.
    struct HistoryEntry: Identifiable {
        let id = UUID()
        let date: Date
        let heard: String
        let result: String
        let succeeded: Bool
    }

    /// A risky click waiting for "yes".
    private struct PendingConfirmation {
        let label: String
        let heard: String
        let deadline: ContinuousClock.Instant
        let paused: Bool
        let requiresVoice: Bool
        let mcpID: UUID?
        let run: @MainActor () async -> Void
    }

    let mcp = MCPAccess()
    let t3: T3Connection
    let hermes = HermesDesktop()
    let desktopSession = DesktopSession()
    @ObservationIgnored private var voiceGeneration: UInt64 = 0

    // Speech recognition can finish after a T3 request or its review has ended.
    private var t3Utterances: [UUID: String] = [:]

    private var canObserve: Bool {
        !t3.voice.active && calendarDraft == nil && calendarNavigation == nil && voiceSimulation == nil && !desktopSession.suspended && !enrolling && activeInput == nil && pendingConfirmation == nil && visualTask == nil && !dictating &&
        (pendingSend?.until ?? .distantPast) <= Date() &&
        status != .hearing && status != .thinking && status != .acting
    }

    func observeForMCP(read: @MainActor () async -> MCPReply = MCPReader.observe) async -> MCPReply {
        guard canObserve else { return .busy }
        let generation = voiceGeneration
        let result = await read()
        guard !Task.isCancelled, generation == voiceGeneration, canObserve else { return .busy }
        return result
    }

    private struct MCPAction {
        let owner: UUID
        let key: MCPKey
        var deadline: ContinuousClock.Instant?
        var approval: String { key == .tab ? "approve tab" : "approve escape" }
        let id = UUID()
    }
    private var mcpAction: MCPAction?
    // Retain only opaque receipts. Never store focus, app or voice data here.
    private var mcpReceipts: [(owner: UUID, id: UUID, state: MCPKeyStatus)] = []

    func mcpStatus(owner: UUID, id: UUID) -> MCPKeyStatus? {
        // Approval dismisses the prompt timer, but the final AX read can still
        // be in flight. Resolve expiry before exposing or stopping a request.
        if let action = mcpAction, action.owner == owner, action.id == id,
           let deadline = action.deadline, desktop.now() >= deadline {
            finishMCP(id: id, state: .expired)
            if pendingConfirmation?.mcpID == id { endConfirmation() }
        }
        return mcpReceipts.first { $0.owner == owner && $0.id == id }?.state
    }

    func stopMCP(owner: UUID, id: UUID) -> MCPReply {
        guard let state = mcpStatus(owner: owner, id: id) else { return .noRequest }
        guard state == .pending else { return .status(id, state) }
        return cancelMCP(owner: owner, id: id) ? .stopped(id) : .noRequest
    }

    func disconnectMCP(owner: UUID) {
        cancelMCP(owner: owner)
        mcpReceipts.removeAll { $0.owner == owner }
    }

    private func finishMCP(id: UUID, state: MCPKeyStatus) {
        // A stop during the final focus read wins over its late completion.
        guard mcpAction?.id == id else { return }
        mcpAction = nil
        if let index = mcpReceipts.firstIndex(where: { $0.id == id }) {
            mcpReceipts[index].state = state
        }
    }

    /// A client can withdraw only its own pending request. Keep ownership during
    /// the final asynchronous focus read so a racing stop still prevents delivery.
    @discardableResult
    func cancelMCP(owner: UUID, id: UUID? = nil) -> Bool {
        guard let action = mcpAction, owner == action.owner, id == nil || id == action.id else { return false }
        finishMCP(id: action.id, state: id == nil ? .cancelled : .stopped)
        if pendingConfirmation?.mcpID == action.id { endConfirmation() }
        return true
    }

    func requestMCP(_ key: MCPKey, owner: UUID, current: @escaping @MainActor () -> Bool,
                    read: @escaping @MainActor () async -> KeyboardFocus? = {
                        guard let app = NSWorkspace.shared.frontmostApplication,
                              VisualWindow.permitsApp(app.bundleIdentifier, pid: app.processIdentifier),
                              let focus = await KeyboardFocus.read(mcpPID: app.processIdentifier) else { return nil }
                        return focus
                    },
                    post: @escaping @MainActor (MCPKey, KeyboardFocus) throws -> Void = { key, target in
                        try ActionExecutor().postMCPKey(key, target: target)
                    }) async -> MCPReply {
        guard canObserve, status == .listening, mcpAction == nil, current() else { return .busy }
        let action = MCPAction(owner: owner, key: key)
        mcpAction = action
        let generation = voiceGeneration
        let focus = await read()
        guard mcpAction?.id == action.id, generation == voiceGeneration, current(), canObserve,
              status == .listening else {
            finishMCP(id: action.id, state: .cancelled)
            return .busy
        }
        let command = Command.pressKey(key == .tab ? .tab : .escape)
        guard let focus, VisualWindow.permitsApp(focus.app, pid: focus.pid),
              focus.decision(command) == .allow else {
            finishMCP(id: action.id, state: .cancelled)
            return .unavailable
        }
        let deadline = desktop.now() + .seconds(8)
        let app = NSRunningApplication(processIdentifier: focus.pid)?.localizedName ?? focus.app
        let effect = key == .tab && ["AXTextField", "AXTextArea"].contains(focus.role) ? " (may insert a tab)" : ""
        let label = "MCP: " + key.rawValue + " in " + String(app.prefix(40)) + effect
        mcpAction?.deadline = deadline
        mcpReceipts.append((owner, action.id, .pending))
        if mcpReceipts.count > 16 { mcpReceipts.removeFirst() }
        askToConfirm(nil, risk: label, heard: "MCP", requiresVoice: true, expires: deadline,
                     mcpID: action.id) { [weak self] in
            guard let self else { return }
            var outcome = MCPKeyStatus.cancelled
            defer {
                self.finishMCP(id: action.id, state: outcome)
                self.send(.actionFinished)
            }
            let generation = self.voiceGeneration
            do {
                guard let actual = await read(), focus.matches(actual), self.mcpAction?.id == action.id,
                      self.voiceGeneration == generation, !self.status.isMuted,
                      self.desktop.now() < deadline, current() else { throw ActionExecutor.Failure.focusLost }
                try ActionExecutor.checkInput()
                try post(key, actual)
                outcome = .posted
                self.show(Feedback(heard: "MCP", result: "Sent " + key.rawValue, succeeded: true))
            } catch {
                if self.desktop.now() >= deadline { outcome = .expired }
                self.show(Feedback(heard: "MCP", result: "Cancelled key request", succeeded: false))
            }
        }
        return .accepted(action.id)
    }

    private(set) var status: AssistantStatus = .listening
    private(set) var engineState: EngineState = .loading
    private(set) var feedback: Feedback?
    /// Dictation mode: everything heard is typed into the focused field until "stop dictation".
    private(set) var dictating = false
    private var dictatedSinceStart = false
    /// A draft awaiting "send it".
    private struct PendingSend: Sendable {
        let to: String
        let until: Date
        let focus: DraftFocus
        let provider: WindowDirectory.Window?
        let message: String
    }
    private let delivery = DraftDelivery()
    private var pendingSend: PendingSend?
    private var activeInput: InputInterlock?
    @ObservationIgnored private var visualTask: Task<Void, Never>?
    private var visualID: UUID?
    private var visualAccessSince = ContinuousClock.now
    private var visualDelivery: InputInterlock?
    private(set) var visualMarker = false
    private var overlayLayout = DisplayLayout(displays: [])

    func updateOverlayLayout(_ layout: DisplayLayout) {
        guard layout != overlayLayout else { return }
        overlayLayout = layout
        invalidateVisualAccess()
    }

    private var interruptedVisual = false
    /// The element about to be acted on, outlined by the overlay (global top-left coordinates).
    private(set) var highlight: CGRect? { didSet { visualMarker = false } }
    /// End of speech → action done, for the most recent command.
    private(set) var lastLatency: TimeInterval?
    /// Everything heard and done this session, newest first (in memory only).
    private(set) var history: [HistoryEntry] = []
    /// "Click “Delete”? Say yes or no", shown by the mascot while a risky click waits.
    private(set) var confirmationPrompt: String?
    private var pendingConfirmation: PendingConfirmation?
    private var confirmationTask: Task<Void, Never>?
    private(set) var wakeSession = WakeSession()
    private var wakeExpiry: Task<Void, Never>?
    var followUpSeconds: Int? { wakeSession.remaining(at: desktop.now()) }

    private func scheduleWakeExpiry() {
        wakeExpiry?.cancel()
        guard let deadline = wakeSession.deadline else { return }
        wakeExpiry = Task { [weak self, waitUntil = desktop.waitUntil] in
            do { try await waitUntil(deadline) } catch { return }
            guard !Task.isCancelled, let self, self.wakeSession.deadline == deadline else { return }
            self.wakeSession.close()
        }
    }

    let speaker: SpeakerMatching
    var requireSpeaker: Bool {
        didSet {
            listeningDefaults.set(requireSpeaker, forKey: "requireSpeaker")
            resetVoiceContext()
            if requireSpeaker && !speaker.enrolled {
                Task { await speaker.prepare(download: false) }
            }
        }
    }
    private var enrollment: Task<Void, Never>?
    private(set) var enrollmentMessage = ""
    var enrolling: Bool { enrollment != nil }
    var canEnroll: Bool {
        engineState == .ready && listeningMode == .alwaysOn && requireWakeWord && allowFollowUps &&
        status == .listening && microphone.isRunning && canObserve && speaker.ready && !speaker.busy
    }

    func deleteSpeaker() async {
        guard !enrolling, !speaker.busy else { return }
        resetVoiceContext()
        enrollmentMessage = ""
        await speaker.delete()
    }

    func cancelEnrollment() { enrollment?.cancel() }

    func recordSpeaker() {
        guard canEnroll else { return }
        resetVoiceContext()
        stopMicrophone()
        enrollmentMessage = "Starting microphone…"
        enrollment = Task {
            defer {
                enrollment = nil
                resetVoiceContext()
                updateMicrophone()
            }
            do {
                let samples = try await recordSamples()
                try Task.checkCancellation()
                enrollmentMessage = ""
                try await speaker.enroll(samples)
                requireSpeaker = true
            } catch is CancellationError {
                enrollmentMessage = "Recording cancelled."
            } catch SpeakerProfile.Failure.mixed {
                enrollmentMessage = "Multiple voices detected. Try again in a quiet room."
            } catch SpeakerProfile.Failure.inconsistent {
                enrollmentMessage = "Samples did not match each other. Try speaking steadily."
            } catch SpeakerProfile.Failure.unclear {
                enrollmentMessage = "Not enough clear speech. Speak throughout the recording."
            } catch {
                enrollmentMessage = "Enrollment failed. Check microphone and Keychain access."
            }
        }
    }

    /// A separate tap keeps enrollment audio out of transcription, command
    /// handling and the normal microphone stream's pre-roll and backlog.
    private func recordSamples() async throws -> [Float] {
        try Task.checkCancellation()
        let capture = MicrophoneCapture()
        capture.enrollmentOnly = true
        capture.recoveryFailed = { [weak self] in self?.cancelEnrollment() }
        capture.preferredDeviceUID = microphoneUID
        try capture.start()
        let timeout = Task { [weak self] in
            try await Task.sleep(for: .seconds(20))
            self?.cancelEnrollment()
        }
        defer { timeout.cancel(); capture.stop() }
        var samples = [Float]()
        for await chunk in capture.chunks {
            try Task.checkCancellation()
            samples.append(contentsOf: chunk.samples.prefix(240_000 - samples.count))
            enrollmentMessage = "Recording — keep speaking for \(15 - samples.count / 16_000) seconds"
            if samples.count == 240_000 { return samples }
        }
        throw CancellationError()
    }

    private func speakerEvidence(_ samples: [Float], id: UUID, text: String) async -> WakeSession.Speaker {
        guard requireSpeaker, requireWakeWord, listeningMode == .alwaysOn, !dictating,
              !status.isMuted, pendingConfirmation == nil, let deadline = wakeSession.deadline,
              desktop.now() < deadline, case .absent = WakeWord.match(text) else { return .unchecked }
        let result = await speaker.verdict(samples, id: id)
        guard wakeSession.deadline == deadline, desktop.now() < deadline else { return .unavailable }
        return result
    }

    private let listeningDefaults: UserDefaults
    var allowFollowUps: Bool {
        didSet {
            resetVoiceContext()
            listeningDefaults.set(allowFollowUps, forKey: "allowFollowUps")
        }
    }

    /// Ask "yes or no" before clicking controls that delete, send, post, buy or sign out.
    var confirmRiskyClicks: Bool = UserDefaults.standard.object(forKey: "confirmRiskyClicks") as? Bool ?? true {
        didSet { UserDefaults.standard.set(confirmRiskyClicks, forKey: "confirmRiskyClicks") }
    }
    /// Always-on only: act on utterances that start with "Mercury"; ignore the rest of the room.
    var requireWakeWord: Bool {
        didSet {
            listeningDefaults.set(requireWakeWord, forKey: "requireWakeWord")
            if !requireWakeWord && allowFollowUps { allowFollowUps = false }
            resetVoiceContext()
            log.info("Wake word \(requireWakeWord ? "required" : "off")")
        }
    }
    let permissions = PermissionsModel()
    let s1 = S1Service()
    // A second hold can start before the first transcript opens a draft.
    let pendingSpeech = PendingSpeech()
    private let holdKey = HoldKeyMonitor()
    /// Hold-to-talk opens the microphone only while the key is held (and until the last words
    /// are transcribed).
    private var holdID = UUID()
    private var holdActive = false
    private var releaseTask: Task<Void, Never>?
    private var session = ListeningSession()

    /// Input device UID, or nil for the system default.
    var microphoneUID: String? = UserDefaults.standard.string(forKey: "microphoneUID") {
        didSet {
            UserDefaults.standard.set(microphoneUID, forKey: "microphoneUID")
            resetVoiceContext()
            microphone.preferredDeviceUID = microphoneUID
            log.info("Microphone: \(microphoneUID.flatMap { uid in AudioDevices.inputs().first { $0.uid == uid }?.name } ?? "system default")")
            // Apply the selected input even when the previous device failed.
            if microphone.isRunning {
                stopMicrophone()
            }
            updateMicrophone()
        }
    }

    var listeningMode: ListeningMode {
        didSet {
            listeningDefaults.set(listeningMode.rawValue, forKey: "listeningMode")
            resetVoiceContext()
            applyListeningMode()
        }
    }
    let gaze = GazeTracker()
    /// Where the user was looking when they stopped talking — what "this" refers to.
    private var gazeAtSpeechEnd: GazePoint?

    private let speech: SpeechEngine
    private let microphone = MicrophoneCapture()
    private let executor = ActionExecutor()
    private let injectedDesktop: ClickDesktop?
    init(desktop: ClickDesktop? = nil, listeningDefaults: UserDefaults = .standard, speaker: SpeakerMatching = SpeakerMatching(),
         earlyMatching: Bool = CommandLine.arguments.contains("--speculate"), t3: T3Connection = T3Connection()) {
        self.t3 = t3
        self.earlyMatching = earlyMatching
        speech = SpeechEngine(speculation: earlyMatching)
        self.speaker = speaker
        self.listeningDefaults = listeningDefaults
        self.calendarDraftEnabled = listeningDefaults.bool(forKey: "calendarDraftEnabled")
        self.calendarNavigationEnabled = listeningDefaults.bool(forKey: "calendarNavigationEnabled")
        self.voiceSimulationEnabled = listeningDefaults.bool(forKey: "voiceSimulationEnabled")
        self.requireSpeaker = listeningDefaults.bool(forKey: "requireSpeaker")
        self.allowFollowUps = listeningDefaults.bool(forKey: "requireWakeWord") && listeningDefaults.bool(forKey: "allowFollowUps")
        self.requireWakeWord = listeningDefaults.bool(forKey: "requireWakeWord")
        self.listeningMode = ListeningMode(rawValue: listeningDefaults.string(forKey: "listeningMode") ?? "") ?? .alwaysOn
        injectedDesktop = desktop
    }

    @ObservationIgnored private lazy var desktop: ClickDesktop = injectedDesktop ?? ClickDesktop(
        trusted: { AXIsProcessTrusted() },
        snapshot: { await ElementCollector.snapshot() },
        navigate: { [weak self] name, text in await self?.openAgentOrApp(name, heard: text) },
        press: { [executor] in try await executor.targetedPress($0, handle: $1, confirmed: $2, context: $3) },
        scoring: { [s1] in s1.state == .ready ? (s1, s1.mode) : nil },
        confirmRiskyClicks: { [weak self] in self?.confirmRiskyClicks ?? true }, invitee: .live, windows: .live)

    private let log = Log("app")

    private var recoveryTask: Task<Void, Never>?
    private var feedbackTask: Task<Void, Never>?
    private var speechEndedAt: Date?
    /// Started when speech begins, so reading the window overlaps with the user still talking.
    @ObservationIgnored let speculation = Speculator()
    private let earlyMatching: Bool
    @ObservationIgnored private var pressureUpdate: Task<Void, Never>?
    @ObservationIgnored private var pressureSource: DispatchSourceMemoryPressure?
    private var highlightTask: Task<Void, Never>?
    /// Keeps App Nap from throttling timers while listening; otherwise a background menu-bar
    /// app's short sleeps (smooth scrolling, debounces) stretch into seconds.
    private var listeningActivity: NSObjectProtocol?

    private(set) var microphoneFailure: String?
    private var deviceObserver: NSObjectProtocol?
    private var speechReset: Task<Void, Never>?
    private var resumeListeningTask: Task<Void, Never>?

    func desktopChanged(_ reason: DesktopSession.Interruption, active: Bool) {
        guard desktopSession.update(reason, active: active) else {
            // Mercury may have launched after the corresponding lock notification.
            if !active && !desktopSession.suspended { resumeListening() }
            return
        }
        resetVoiceContext()
        if active {
            resumeListeningTask?.cancel()
            mcp.disconnect()
            releaseTask?.cancel()
            holdActive = false
            highlightTask?.cancel()
            highlight = nil
            if status == .hearing { send(.speechEnded) }
            send(.actionFinished)
            updateMicrophone()
        } else {
            resumeListening()
        }
    }

    private func resumeListening() {
        resumeListeningTask?.cancel()
        // Unlock notifications can arrive before the console state catches up.
        guard !desktopSession.available else { updateMicrophone(); return }
        resumeListeningTask = Task { [weak self] in
            var delay = 250
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(delay)) } catch { return }
                delay = min(delay * 2, 5000)
                guard let self, !desktopSession.suspended else { return }
                if desktopSession.available {
                    updateMicrophone()
                    return
                }
            }
        }
    }

    // A physical takeover may still offer draft review. A reset (including
    // mute followed by unmute) must permanently retire the old approval.
    @ObservationIgnored private var voiceContextID = UUID()

    private func resetVoiceContext(disconnectHermes: Bool = true) {
        if disconnectHermes { hermes.disconnect() }
        t3.voice.cancel()
        speculation.discard()
        voiceContextID = UUID()
        calendarDraft?.stop()
        pendingSpeech.reset()
        t3Utterances.removeAll()
        voiceSimulation?.stop()
        calendarNavigation?.stop()
        cancelEnrollment()
        if let action = mcpAction { finishMCP(id: action.id, state: .cancelled) }
        cancelVisualWork()
        session.invalidateEarlierSpeech(at: Date())
        wakeSession.close()
        pendingSend = nil
        if pendingConfirmation != nil { endConfirmation() }
        dictating = false
        dictatedSinceStart = false
        activeInput?.interrupt()
    }

    private func microphoneFailed(_ reason: String) {
        resetVoiceContext()
        microphoneFailure = reason
        if !status.isMuted { send(.failed(reason)) }
    }

    func retryMicrophone() {
        guard microphoneFailure != nil, !status.isMuted else { return }
        updateMicrophone()
    }

    func send(_ event: AssistantEvent) {
        voiceGeneration &+= 1
        if event == .speechStarted {
            if let id = pendingSpeech.latest, t3.voice.active {
                t3Utterances[id] = t3.voice.reviewID ?? ""
            }
            t3.voice.interruptRequest()
            interruptedVisual = visualTask != nil
            cancelVisualWork()
        }
        let previous = status
        status = status.applying(event)
        if case .failed = event { wakeSession.close(); calendarDraft?.stop(); voiceSimulation?.stop(); calendarNavigation?.stop() }
        if status.isMuted && !previous.isMuted { resetVoiceContext() }
        if previous.isMuted != status.isMuted {
            session.changedMute(to: status.isMuted, at: Date())
            releaseTask?.cancel()
            holdActive = false
            updateMicrophone()
        }
        if let microphoneFailure, !status.isMuted { status = .error(microphoneFailure) }

        recoveryTask?.cancel()
        if case .error = status, microphoneFailure == nil {
            recoveryTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(3))
                guard !Task.isCancelled else { return }
                self?.send(.recovered)
            }
        }
    }

    // MARK: - Startup

    private func applyListeningMode() {
        let hold = listeningMode == .holdToTalk
        releaseTask?.cancel()
        holdActive = false
        Task { await speech.setHoldMode(hold) }
        if hold { holdKey.start() } else { holdKey.stop() }
        updateMicrophone()
        log.info("Listening mode: \(hold ? "hold Right Option" : "always on")")
    }

    private func handleHold(_ event: HoldToTalkTracker.Event) {
        guard desktopSession.available, listeningMode == .holdToTalk, !status.isMuted, engineState == .ready else { return }
        releaseTask?.cancel()
        switch event {
        case .began:
            let pressedAt = ContinuousClock.now
            holdActive = true
            updateMicrophone() // opens the mic now; Bluetooth headsets take ~0.5 s to switch
            let id = UUID()
            holdID = id
            pendingSpeech.begin(id)
            Task { [speechReset] in
                await speechReset?.value
                guard holdActive, holdID == id, desktopSession.available else {
                    t3Utterances[id] = nil
                    pendingSpeech.resolve(id)
                    return
                }
                await speech.beginHold(id, at: pressedAt)
            }
            send(.speechStarted)
            prefetchSnapshot(id: id)
        case .ended:
            let id = holdID
            releaseTask = Task {
                // Audio arrives in 256 ms chunks; wait for the one covering the release.
                try? await Task.sleep(for: .milliseconds(300))
                guard !Task.isCancelled else { return }
                await speech.endHold(id) // emits speechEnded + the transcript, as always-on does
                guard !Task.isCancelled else { return }
                holdActive = false
                updateMicrophone()
            }
        case .cancelled:
            let id = holdID
            t3Utterances[id] = nil
            pendingSpeech.resolve(id)
            releaseTask = Task {
                await speech.cancelHold(id)
                guard !Task.isCancelled else { return }
                holdActive = false
                updateMicrophone()
            }
            speculation.discard()
            send(.speechEnded)
            send(.actionFinished)
        }
    }

    func start() {
        if earlyMatching {
            let pressure = DispatchSource.makeMemoryPressureSource(eventMask: [.normal, .warning, .critical], queue: .main)
            pressureSource = pressure
            pressure.setEventHandler { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, let event = self.pressureSource?.data else { return }
                    let limited = !event.intersection([.warning, .critical]).isEmpty
                    self.speculation.pressure(limited)
                    self.pressureUpdate = Task { [previous = self.pressureUpdate, speech = self.speech] in
                        await previous?.value
                        await speech.setSpeculation(!limited)
                    }
                }
            }
            pressure.resume()
        }
        LlamaServerRuntime.shared.visualAccessChanged = { [weak self] in self?.invalidateVisualAccess() }
        deviceObserver = NotificationCenter.default.addObserver(forName: AVCaptureDevice.wasConnectedNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.retryMicrophone() }
        }
        microphone.recoveryChanged = { [weak self] recovering in
            if recovering { self?.microphoneFailed("Reconnecting microphone") }
            else { self?.microphoneFailure = nil; self?.send(.recovered) }
        }
        microphone.recoveryFailed = { [weak self] in
            self?.stopMicrophone()
            self?.microphoneFailed("Microphone unavailable")
        }
        microphone.preferredDeviceUID = microphoneUID
        log.info("Microphones: \(AudioDevices.inputs().map { "\($0.name) [\($0.uid)]" }.joined(separator: ", ")); using \(microphoneUID ?? "system default")")
        holdKey.onEvent = { [weak self] event in self?.handleHold(event) }
        applyListeningMode()
        s1.start()
        gaze.start()
        let speech = speech
        if requireSpeaker { Task { await speaker.prepare(download: false) } }
        let chunks = microphone.chunks
        // Pump microphone audio into the engine off the main actor.
        Task.detached { [weak self] in
            await speech.setSpeakerCheck { [weak self] samples, id, text in
                await self?.speakerEvidence(samples, id: id, text: text) ?? .unavailable
            }
            for await chunk in chunks { await speech.process(chunk.samples, capturedAt: chunk.start) }
        }
        Task { [weak self] in
            for await event in speech.events { await self?.handle(event) }
        }
        loadModels()
    }

    func retryLoadingModels() {
        guard case .failed(let reason) = engineState else { return }
        log.info("Retrying model load after: \(reason)")
        engineState = .loading
        loadModels()
    }

    private func loadModels() {
        let speech = speech
        Task { [weak self] in
            do {
                try await speech.load()
                self?.log.info("Engine ready; microphone on unless muted")
                self?.engineState = .ready
                let args = CommandLine.arguments
                if let i = args.firstIndex(of: "--transcribe"), i + 1 < args.count {
                    let vocab = args.firstIndex(of: "--vocab").flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil }
                    let terms = vocab?.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) } ?? []
                    await self?.transcribeFileForTesting(args[i + 1], vocabulary: terms)
                    return
                }
                self?.updateMicrophone()
            } catch {
                self?.log.error("Model load failed: \(error)")
                self?.engineState = .failed(error.localizedDescription)
                self?.send(.failed("Couldn't load speech models"))
            }
        }
    }

    private var readingT3 = false

    /// The mic runs only while unmuted and models are ready, so the orange privacy dot means
    /// Mercury is actually listening.
    private func updateMicrophone() {
        let shouldRun = !readingT3 && !hermes.playing && !enrolling && !status.isMuted && engineState == .ready &&
            (listeningMode == .alwaysOn || holdActive) && desktopSession.available
        if shouldRun && !microphone.isRunning {
            switch AVCaptureDevice.authorizationStatus(for: .audio) {
            case .authorized:
                do {
                    // Resuming recognition after T3 playback preserves the paired Desktop.
                    if listeningMode == .alwaysOn { resetVoiceContext(disconnectHermes: false) }
                    try microphone.start()
                    if microphoneFailure != nil { microphoneFailure = nil; send(.recovered) }
                    listeningActivity = ProcessInfo.processInfo.beginActivity(
                        options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
                        reason: "Listening for voice commands"
                    )
                    log.info("Microphone started")
                } catch {
                    microphoneFailed("Microphone: \(error.localizedDescription)")
                }
            case .notDetermined:
                AVCaptureDevice.requestAccess(for: .audio) { [weak self] _ in
                    Task { @MainActor [weak self] in
                        self?.permissions.refresh()
                        self?.updateMicrophone()
                    }
                }
            default:
                microphoneFailed("Needs Microphone permission")
            }
        } else if !shouldRun && microphone.isRunning {
            stopMicrophone()
        }
    }

    private func stopMicrophone() {
        wakeSession.close()
        microphone.stop()
        if let listeningActivity { ProcessInfo.processInfo.endActivity(listeningActivity) }
        listeningActivity = nil
        log.info("Microphone stopped")
        let stoppedHold = holdID, cutoff = ContinuousClock.now
        speechReset = Task { [speech] in await speech.reset(stoppedHold: stoppedHold, cutoff: cutoff) }
    }

    // MARK: - Speech → action

    func handle(_ event: SpeechEngine.Event) async {
        // A console check can fail before a desktop notification resets voice state.
        // Retire even dropped results, but keep accepted speech pending through routing.
        defer {
            switch event {
            case .transcript(_, _, _, let id, _, _), .failed(_, let id), .discarded(let id):
                calendarDraft?.retireInvitee(id)
                t3Utterances[id] = nil
                pendingSpeech.resolve(id)
            default: break
            }
        }
        guard !readingT3, !hermes.playing, !enrolling, desktopSession.available else { return }
        switch event {
        case .discarded(let id):
            if speculation.utterance == id { speculation.discard() }
            if pendingSpeech.latest == id, status == .hearing {
                send(.speechEnded)
                send(.actionFinished)
            }
        case .speechStarted(let id):
            pendingSpeech.begin(id)
            send(.speechStarted)
            prefetchSnapshot(id: id)
        case .partial(let raw, let id):
            guard earlyMatching, speculation.utterance == id, !status.isMuted, !dictating, pendingConfirmation == nil,
                  pendingSend == nil, calendarDraft == nil, voiceSimulation == nil, calendarNavigation == nil else { return }
            let text: String
            if requireWakeWord && listeningMode == .alwaysOn {
                guard case .command(let body) = WakeWord.match(raw) else { return }
                text = body
            } else { text = raw }
            speculation.prepare(text, id: id, mode: desktop.scoring()?.1 ?? .off)
        case .speechEnded(let id, let field):
            gazeAtSpeechEnd = gaze.current(maxAge: 0.5)
            send(.speechEnded)
            calendarDraft?.captureInvitee(id, field: field)
        case .failed(let message, let id):
            log.error(message)
            if let active = pendingSpeech.latest, active != id { return }
            speculation.discard()
            send(.failed(message))
        case .simulated(let text):
            guard pendingConfirmation?.requiresVoice != true else { return }
            send(.speechStarted)
            let id = UUID()
            prefetchSnapshot(id: id)
            gazeAtSpeechEnd = gaze.current(maxAge: 0.5)
            send(.speechEnded)
            speechEndedAt = Date()
            await perform(text, utterance: id)
        case .transcript(let text, let seconds, let endedAt, let utterance, let spokenAt, let speaker):
            guard session.accepts(endedAt: endedAt, capturedAt: spokenAt) else {
                if speculation.utterance == utterance { speculation.discard() }
                send(.actionFinished)
                return
            }
            speechEndedAt = endedAt
            log.info("Recognized \(text.count) characters (ASR \(Int(seconds * 1000)) ms)")
            await perform(text, utterance: utterance, spokenAt: spokenAt, speaker: speaker)
        }
    }

    private func perform(_ heard: String, utterance: UUID = UUID(), spokenAt: ContinuousClock.Instant? = nil, speaker: WakeSession.Speaker = .unchecked) async {
        defer { if speculation.utterance == utterance { speculation.discard() } }
        guard !heard.isEmpty else {
            send(.actionFinished) // noise, a cough, etc.
            return
        }
        if let pendingSend, Date() >= pendingSend.until { self.pendingSend = nil }
        // An always-on MCP approval needs its own wake phrase even when ordinary
        // voice commands don't. Never send a near miss to the on-screen matcher.
        if pendingConfirmation?.mcpID != nil, let reply = Self.mcpApprovalAttempt(heard, hold: listeningMode == .holdToTalk) {
            await InputInterlock.watch {
                await dispatchAcceptedTranscript(reply.text, addressedVoice: spokenAt != nil && reply.addressed)
            }
            return
        }
        guard let text = applyWakeWord(heard, utterance: utterance, spokenAt: spokenAt, speaker: speaker) else { return }
        await InputInterlock.watch {
            let addressed: Bool
            if case .command = WakeWord.match(heard) { addressed = true }
            else { addressed = !requireWakeWord || listeningMode == .holdToTalk }
            await dispatchAcceptedTranscript(text, addressedVoice: spokenAt != nil && addressed, spokenAt: spokenAt, utterance: utterance)
        }
    }

    var voiceSimulationEnabled: Bool {
        didSet {
            listeningDefaults.set(voiceSimulationEnabled, forKey: "voiceSimulationEnabled")
            session.invalidateEarlierSpeech(at: Date())
            if !voiceSimulationEnabled { voiceSimulation?.stop() }
        }
    }
    private(set) var calendarDraft: CalendarDraftReview? {
        didSet {
            guard injectedDesktop == nil else { return }
            speech.inviteeAccess.withLock { $0 = .disabled }
            calendarDraft?.publishAccess = { [speech] access in
                speech.inviteeAccess.withLock { $0 = access }
            }
        }
    }
    var calendarDraftEnabled: Bool {
        didSet {
            listeningDefaults.set(calendarDraftEnabled, forKey: "calendarDraftEnabled")
            session.invalidateEarlierSpeech(at: Date())
            if !calendarDraftEnabled { calendarDraft?.stop() }
        }
    }
    var calendarNavigationEnabled: Bool {
        didSet {
            listeningDefaults.set(calendarNavigationEnabled, forKey: "calendarNavigationEnabled")
            session.invalidateEarlierSpeech(at: Date())
            if !calendarNavigationEnabled {
                calendarNavigation?.stop()
                if calendarDraft?.openingCalendar == true { calendarDraft?.stop() }
            }
        }
    }
    private(set) var calendarNavigation: CalendarNavigation?
    var simulationSheetPresented = false
    private(set) var voiceSimulation: CalendarSimulation?
    @ObservationIgnored var simulationProvider: @MainActor () throws -> any ModelProvider = {
        try LlamaServerRuntime.shared.provider()
    }

    // While a task owns speech, even an unrecognized reply stays out of desktop routing.
    func routeVoiceTask(_ text: String, addressedVoice: Bool,
                         spokenAt: ContinuousClock.Instant?, utterance: UUID? = nil) async -> Bool {
        guard calendarDraftEnabled || calendarDraft != nil || calendarNavigationEnabled || calendarNavigation != nil || voiceSimulation != nil ||
              text.localizedCaseInsensitiveContains("task") ||
              text.localizedCaseInsensitiveContains("simulation") else { return false }
        // With wake filtering off the incoming text still includes the wake phrase.
        let body: String
        let eligible: Bool
        if case .command(let command) = WakeWord.match(text) {
            body = command
            eligible = addressedVoice
        } else {
            body = text
            eligible = addressedVoice && (requireWakeWord || listeningMode == .holdToTalk)
        }
        let words = CommandParser.normalizedWords(body)
        let phrase = words.joined(separator: " ")
        if let started = calendarDraft?.draft.startedAt ?? calendarNavigation?.startedAt ?? voiceSimulation?.startedAt {
            wakeSession.close()
            // Stop and mute belong to the whole run, even if a step finished mid-speech.
            guard eligible, let spokenAt, spokenAt >= started else { return true }
            if CommandParser.parse(body, plugins: []) == .mute {
                if !status.isMuted { send(.toggleMute) }
                return true
            }
            if ["stop", "cancel", "stop task", "cancel task"].contains(phrase) {
                calendarDraft?.stop()
                voiceSimulation?.stop()
                calendarNavigation?.stop()
                return true
            }
            if let calendarDraft {
                if phrase == "fill invitee" {
                    if let driver = desktop.invitee {
                        await calendarDraft.fillInvitee(spokenAt: spokenAt, utterance: utterance, driver: driver)
                    }
                } else {
                    calendarDraft.handle(phrase, spokenAt: spokenAt)
                }
                return true
            }
            if let navigation = calendarNavigation {
                switch phrase {
                case "pause", "pause task": navigation.setPaused(true, spokenAt: spokenAt)
                case "resume", "resume task": navigation.setPaused(false, spokenAt: spokenAt)
                default:
                    if let mode = CalendarToolbar.ViewMode.correction(phrase) {
                        navigation.changeView(mode, spokenAt: spokenAt)
                    }
                }
                return true
            }
            guard let run = voiceSimulation else { return true }
            let correction = phrase == "change time" || phrase == "change recipient"
            guard spokenAt >= (correction ? run.correctionSince : run.stageSince) else { return true }
            switch phrase {
            case "pause", "pause task": run.pause()
            case "resume", "resume task": run.resume()
            case "change recipient": run.changeRecipient()
            case "change time": run.changeTime()
            case "approve simulation": run.answer(true, id: run.generation)
            case "decline", "no": run.answer(false, id: run.generation)
            default:
                if let name = CalendarSimulation.names.first(where: { $0.lowercased() == phrase }) {
                    run.choose(name)
                } else if let time = CalendarSimulation.LunchTime(phrase: phrase) {
                    run.chooseTime(time)
                }
            }
            return true
        }
        // A delayed task control must never resolve to a desktop click.
        if (calendarDraftEnabled && (phrase == "fill invitee" || CalendarDraft.Correction(phrase) != nil)) ||
            (calendarNavigationEnabled && CalendarToolbar.ViewMode.correction(phrase) != nil) ||
            (words.contains("simulation") && SpeechEngine.containsApproval(words)) ||
            ((calendarDraftEnabled || voiceSimulationEnabled || calendarNavigationEnabled) && ["stop task", "pause task", "resume task", "cancel task"].contains(phrase)) {
            return true
        }
        let requestedTime = CalendarSimulation.LunchTime.requested(in: phrase)
        let openCalendar = words.starts(with: ["task", "open", "calendar"])
        let schedule = ["task", "open", "calendar", "and", "schedule"]
        let launchDraft = words.starts(with: schedule)
        let navigate = (openCalendar && !launchDraft) || words.starts(with: ["task", "show", "today"])
        let prefix = openCalendar ? "task open calendar and show today in " : "task show today in "
        let mode = CalendarToolbar.ViewMode.allCases.first { phrase == prefix + $0.rawValue.lowercased() + " view" }
        let drafting = launchDraft || words.starts(with: ["task", "draft"])
        let simulating = words.starts(with: ["task", "simulate"])
        guard drafting || navigate || simulating else {
            return false
        }
        wakeSession.close()
        guard eligible, spokenAt != nil, !status.isMuted, !desktopSession.suspended else { return true }
        let refusal: String?
        if drafting && !calendarDraftEnabled { refusal = "Enable Calendar drafts in Settings → Models." }
        else if (navigate || launchDraft) && !calendarNavigationEnabled { refusal = "Enable Calendar navigation in Settings → Models." }
        else if simulating && !voiceSimulationEnabled { refusal = "Enable voice simulation in Settings → Models." }
        else if simulationSheetPresented { refusal = "Close the Calendar simulation in Settings first." }
        else if pendingSend != nil || pendingConfirmation != nil { refusal = "Finish the pending request first." }
        else if navigate && mode == nil { refusal = "Say “Mercury, \(prefix)month view” or use day or week view." }
        else if simulating && requestedTime == nil { refusal = "Say “Mercury, task simulate lunch with Sam”." }
        else { refusal = nil }
        if let refusal {
            show(Feedback(heard: "", result: refusal, succeeded: false))
            return true
        }
        if drafting {
            let request = launchDraft ? ["task", "draft"] + words.dropFirst(schedule.count) : words
            guard let draft = CalendarDraft(words: request) else {
                show(Feedback(heard: "", result: "Say “Mercury, task draft lunch with Sam tomorrow”. You can add “at noon” or “at one PM”.", succeeded: false))
                return true
            }
            let review = CalendarDraftReview(draft, speech: pendingSpeech) { [weak self] outcome in
                guard let self else { return }
                calendarDraft = nil
                session.invalidateEarlierSpeech(at: Date())
                wakeSession.close()
                let message = switch outcome {
                case .needsAccessibility: "Allow Mercury Control in System Settings → Privacy & Security → Accessibility."
                case .activationFailed: "Couldn’t bring Apple Calendar forward. Open it and try again."
                case .unverified: "Couldn’t verify opening the draft. Check your calendar app."
                case .handedOff: "Mercury stopped. Check the event in your calendar app."
                case .discarded: "Calendar draft discarded."
                case .exported: "Calendar file exported. No invitations sent."
                case .added: "Event added to Calendar. No invitations sent."
                case .uncertain: "Couldn’t confirm the save. Check Calendar before trying again."
                }
                show(Feedback(heard: "", result: message, succeeded: outcome == .exported || outcome == .added || outcome == .handedOff))
            }
            calendarDraft = review
            if launchDraft {
                guard let token = InputInterlock.current,
                      injectedDesktop == nil || injectedDesktop?.calendar?.desktop.open != nil else {
                    review.stop()
                    return true
                }
                review.openCalendar(initialToken: token, fixture: injectedDesktop?.calendar?.desktop.open)
            }
            return true
        }
        if navigate, let mode {
            let fixture = injectedDesktop?.calendar
            guard let token = InputInterlock.current, (try? token.check()) != nil,
                  fixture != nil || (injectedDesktop == nil && desktopSession.available &&
                    (openCalendar || NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.apple.iCal")) else {
                show(Feedback(heard: "", result: "Focus Apple Calendar and check Accessibility access.", succeeded: false))
                return true
            }
            guard let provider = fixture?.provider ?? (try? LlamaServerRuntime.shared.provider()) else {
                show(Feedback(heard: "", result: "Start a local model in Settings → Models first.", succeeded: false))
                return true
            }
            let task = CalendarNavigation(mode: mode, token: InputInterlock(checkConsole: fixture == nil))
            calendarNavigation = task
            task.start(provider: provider, initialToken: token, openCalendar: openCalendar,
                       fixture: fixture?.desktop) { [weak self, weak task] message, success in
                guard let self, let task, calendarNavigation === task else { return }
                calendarNavigation = nil
                session.invalidateEarlierSpeech(at: Date())
                wakeSession.close()
                show(Feedback(heard: "", result: message, succeeded: success))
            }
            return true
        }
        guard let requestedTime else { return true }
        let run = CalendarSimulation(time: requestedTime)
        voiceSimulation = run
        run.onFinish = { [weak self, weak run] message in
            guard let self, let run, voiceSimulation === run else { return }
            voiceSimulation = nil
            session.invalidateEarlierSpeech(at: Date())
            wakeSession.close()
            show(Feedback(heard: "", result: message, succeeded: run.session.stopped == .completed))
        }
        do { run.start(try simulationProvider()) }
        catch { run.stop("Start a local model in Settings → Models first.", reason: .failed) }
        return true
    }

    static func mcpApprovalAttempt(_ heard: String, hold: Bool) -> (text: String, addressed: Bool)? {
        let text: String
        let addressed: Bool
        if case .command(let body) = WakeWord.match(heard) { text = body; addressed = true }
        else { text = heard; addressed = hold }
        let words = CommandParser.normalizedWords(text)
        guard SpeechEngine.containsApproval(words) || words == ["tab"] || words == ["escape"] else { return nil }
        return (text, addressed)
    }

    /// Scenarios enter after speech eligibility, before parsing. Never let an
    /// unsupported fixture command fall through to the real keyboard or apps.
    func dispatchAcceptedTranscript(_ text: String, addressedVoice: Bool = false,
                                    spokenAt: ContinuousClock.Instant? = nil, utterance: UUID? = nil) async {
        voiceGeneration &+= 1
        activeInput = InputInterlock.current
        defer { activeInput = nil }
        if let utterance, let owner = t3Utterances[utterance], owner != t3.voice.reviewID {
            // Never route a late cancellation to the desktop or replace a write receipt.
            let body: String
            if case .command(let stripped) = WakeWord.match(text) { body = stripped } else { body = text }
            if CommandParser.parse(body, plugins: []) == .mute, !status.isMuted { send(.toggleMute) }
            send(.actionFinished)
            return
        }
        if !dictating, calendarDraft == nil, calendarNavigation == nil, voiceSimulation == nil {
            let body: String
            let addressed: Bool
            if case .command(let stripped) = WakeWord.match(text) {
                body = stripped
                addressed = addressedVoice
            } else {
                body = text
                addressed = addressedVoice && (requireWakeWord || listeningMode == .holdToTalk)
            }
            if let request = HermesCommand.parse(body) {
                if addressed, let spokenAt, !status.isMuted, desktopSession.available,
                   !t3.voice.active, pendingConfirmation == nil, pendingSend == nil {
                    wakeSession.close()
                    let generation = desktopSession.generation
                    hermes.permitted = { [weak self] in
                        guard let self else { return false }
                        return !status.isMuted && !t3.voice.active && desktopSession.permits(generation)
                    }
                    hermes.onOutcome = { [weak self] message, succeeded in
                        self?.show(Feedback(heard: "", result: message, succeeded: succeeded), record: false)
                    }
                    hermes.onPlayback = { [weak self] _ in
                        guard let self else { return }
                        session.invalidateEarlierSpeech(at: Date())
                        updateMicrophone()
                    }
                    let result = request.perform(on: hermes, spokenAt: spokenAt)
                    show(result, for: .seconds(5), record: false)
                } else if addressed, spokenAt != nil, !status.isMuted, desktopSession.available {
                    show(Feedback(heard: "", result: "Finish the pending action before using Hermes.", succeeded: false),
                         record: false)
                }
                send(.actionFinished)
                return
            }
            let command = T3Command.parse(body)
            if command != nil || t3.voice.active {
                let phrase = CommandParser.normalizedWords(body).joined(separator: " ")
                if CommandParser.parse(body, plugins: []) == .mute {
                    if !status.isMuted { send(.toggleMute) }
                } else if ["cancel", "no", "stop", "stop task", "cancel task"].contains(phrase) {
                    t3.voice.cancel()
                } else if let command, addressed, let spokenAt, !status.isMuted,
                          pendingConfirmation == nil, pendingSend == nil, desktopSession.available {
                    wakeSession.close()
                    t3.voice.onPlayback = { [weak self] playing in
                        guard let self else { return }
                        readingT3 = playing
                        session.invalidateEarlierSpeech(at: Date())
                        updateMicrophone()
                    }
                    let generation = desktopSession.generation
                    t3.voice.permitted = { [weak self] in
                        guard let self else { return false }
                        return !status.isMuted && desktopSession.permits(generation)
                    }
                    // An overlapping utterance may be a cancellation still awaiting transcription.
                    if command == .confirm, t3.voice.reviewing, pendingSpeech.hasOtherSpeech(than: utterance) {
                        t3.voice.interruptBeforeDispatch()
                    } else {
                        t3.voice.handle(command, connection: t3, spokenAt: spokenAt)
                    }
                }
                send(.actionFinished)
                return
            }
        }
        if !dictating, await routeVoiceTask(text, addressedVoice: addressedVoice, spokenAt: spokenAt, utterance: utterance) {
            send(.actionFinished)
            return
        }
        if !dictating {
            let phrase = CommandParser.normalizedWords(text).joined(separator: " ")
            if let action = mcpAction, pendingConfirmation?.mcpID == action.id,
               Self.mcpApprovalAttempt(text, hold: false) != nil || CommandParser.confirmationReply(text) == .yes {
                if addressedVoice && phrase == action.approval {
                    _ = await answerConfirmation("yes")
                } else {
                    let prefix = listeningMode == .alwaysOn ? "Mercury, " : ""
                    confirmationPrompt = "\(pendingConfirmation?.label ?? "MCP") still waiting. Say “\(prefix)\(action.approval)” or “\(prefix)no”."
                    send(.actionFinished)
                }
                return
            }
            // A late reply can arrive after stop/expiry, including with the
            // optional wake word still attached. Never turn it into a click.
            if let attempt = Self.mcpApprovalAttempt(text, hold: false) {
                let words = CommandParser.normalizedWords(attempt.text)
                if SpeechEngine.containsApproval(words) && (words.contains("tab") || words.contains("escape")) {
                    send(.actionFinished)
                    return
                }
            }
        }
        if pendingConfirmation != nil, await answerConfirmation(text) { return }
        let command = CommandParser.parse(text, plugins: dictating || injectedDesktop != nil ? [] : PluginRegistry.shared.active) { [log] phrase, ids in
            log.info("Plugin conflict on \(phrase.count) characters: \(ids[0]) (used), \(ids.dropFirst().joined(separator: ", "))")
        }
        if interruptedVisual, command == .cancel {
            interruptedVisual = false
            send(.actionFinished)
            return
        }
        interruptedVisual = false
        if let injectedDesktop {
            switch command {
            case .other: break
            case .type(_, true) where injectedDesktop.keyboard != nil && !dictating: break
            default: return
            }
        }
        let hadDraft = pendingSend != nil
        if let pending = pendingSend {
            let contextID = voiceContextID
            pendingSend = nil
            switch await DraftReply.evaluate(text, command: command, until: pending.until, sendIfValid: { [delivery] in
                await delivery.deliver(original: pending.focus, provider: pending.provider, message: pending.message,
                                       confirmedUntil: pending.until) == .sent
            }) {
            case .focusChanged:
                show(Feedback(heard: text, result: "Draft left unsent — couldn’t verify the text and destination", succeeded: false))
                send(.actionFinished)
                return
            case .send:
                log.info("Sent draft to \(pending.to)")
                show(Feedback(heard: text, result: "Sent to \(pending.to)", succeeded: true))
                send(.actionFinished)
                return
            case .clarify:
                // Never route a vague reply to a visible Send control.
                guard voiceContextID == contextID, !status.isMuted else { send(.actionFinished); return }
                pendingSend = pending
                show(Feedback(heard: text, result: "Say “send it” to send the draft to \(pending.to), or “cancel” to leave it unsent", succeeded: false))
                send(.actionFinished)
                return
            case .other:
                break
            }
            log.info("Draft to \(pending.to) left unsent")
        }
        if dictating {
            await dictate(text, command: command)
            return
        }
        if let query = CommandParser.windowAppQuery(command),
           await routeWindow(command, query: query, heard: text, utterance: utterance) { return }
        switch command {
        case .type(let body, true):
            await keyboardAction(.pressKey(.enter), heard: text, typing: body)
        case .pressKey(.enter), .pressKey(.delete), .pressKey(.space), .closeTab, .closeWindow:
            await keyboardAction(command, heard: text)
        case .mute:
            show(Feedback(heard: text, result: "Muted", succeeded: true))
            send(.actionFinished)
            send(.toggleMute)
        case .cancel:
            wakeSession.close()
            await cancel(heard: text, hadDraft: hadDraft)
        case .dictate(let body, let thenStop):
            guard await execute(.type(body, pressEnter: false), heard: text) else { return }
            if !thenStop { wakeSession.close() }
            dictating = !thenStop
            dictatedSinceStart = !thenStop
            log.info("Dictated \(body.count) characters\(thenStop ? "" : "; still dictating")")
            show(Feedback(heard: text, result: thenStop ? "Typed" : "Typed — still typing", succeeded: true))
            recordLatency()
            send(.actionFinished)
        case .plugin(let id, let pluginCommand):
            await performPlugin(id: id, pluginCommand, heard: text)
        case .otherWindow(let app):
            await focusOtherWindow(app: app, heard: text)
        case .quitApp(let name):
            await quitApp(name, heard: text, utterance: utterance)
        case .startDictation:
            wakeSession.close()
            dictating = true
            dictatedSinceStart = false
            log.info("Dictation on")
            show(Feedback(heard: text, result: "Typing — say “stop typing” to finish", succeeded: true))
            send(.actionFinished)
        case .stopDictation:
            show(Feedback(heard: text, result: "Not typing", succeeded: false))
            send(.actionFinished)
        case .focusWindow where CommandParser.windowControlLabel(text) != nil:
            await performOnScreen(text, visualRequest: addressedVoice ? spokenAt : nil, utterance: utterance)
        case .focusWindow(let name):
            show(Feedback(heard: text, result: "Couldn’t find window “\(name)”", succeeded: false))
            send(.actionFinished)
        case .talkTo(let name):
            await openAgent(name, heard: text, focusInput: true)
        case .tell(let name, let message):
            await openAgent(name, heard: text, focusInput: true, message: message)
        case .switchToApp(let name):
            send(.actionStarted)
            do {
                let result = try await executor.execute(command)
                recordLatency()
                show(Feedback(heard: text, result: result, succeeded: true))
                send(.actionFinished)
            } catch ActionExecutor.Failure.noSuchApp where CommandParser.normalizedWords(name).last != "beta" {
                // Not an app: maybe a window title or an agent session ("switch to mercury chat").
                send(.actionFinished)
                await openAgent(name, heard: text)
            } catch {
                show(Feedback(heard: text, result: error.localizedDescription, succeeded: false))
                send(.failed(error.localizedDescription))
            }
        case .other where ConfirmationGate.decide(text, deadline: nil, isUnrecognized: true) == .ignoreReply:
            // A stray "yes" / "no" (nothing to confirm) is conversation, not a click target.
            log.info("Nothing to confirm")
            send(.actionFinished)
        case .other:
            await performOnScreen(text, visualRequest: addressedVoice ? spokenAt : nil, utterance: utterance)
        case .clickGaze:
            await performGazeClick(text)
        case .focusGazeWindow:
            guard let point = gazeAtSpeechEnd?.point else {
                show(Feedback(heard: text, result: gazeUnavailableReason, succeeded: false))
                send(.actionFinished)
                return
            }
            send(.actionStarted)
            do {
                let result = try await executor.focusWindow(at: point)
                recordLatency()
                show(Feedback(heard: text, result: result, succeeded: true))
                send(.actionFinished)
            } catch {
                show(Feedback(heard: text, result: error is CuaDriver.Failure ? error.localizedDescription : "No window there", succeeded: false))
                send(.actionFinished)
            }
        default:
            send(.actionStarted)
            let actionStarted = Date()
            do {
                let result = try await executor.execute(command, gaze: gazeAtSpeechEnd)
                log.info("Action took \(Int(Date().timeIntervalSince(actionStarted) * 1000)) ms")
                recordLatency()
                show(Feedback(heard: text, result: result, succeeded: true))
                send(.actionFinished)
            } catch {
                log.error("Action failed (\((error as NSError).domain) / \((error as NSError).code))")
                show(Feedback(heard: text, result: error.localizedDescription, succeeded: false))
                send(.failed(error.localizedDescription))
            }
        }
    }

    private func routeWindow(_ command: Command, query: String, heard text: String, utterance: UUID?) async -> Bool {
        guard let driver = desktop.windows else { return false }
        let originalSession = desktopSession.generation
        let contextID = voiceContextID
        let key = WindowDirectory.appKey(query)
        var opensApp = false
        if case .other = command {
            opensApp = CommandParser.asksForApp(text)
            // Ordinary screen selections should not wait for a provider inventory.
            guard opensApp || driver.running().contains(where: {
                let candidate = WindowDirectory.appKey($0)
                return candidate == key || candidate == key + "beta"
            }) else { return false }
        }
        let windows = await driver.windows()
        var installed: [String] = []
        if opensApp || windows.contains(where: { WindowDirectory.isBeta($0.app) }) {
            installed = await driver.installed()
        }
        guard desktopSession.matches(originalSession), voiceContextID == contextID else {
            send(.actionFinished)
            return true
        }
        let controlLabel = CommandParser.windowControlLabel(text)
        var readsScreen = controlLabel != nil
        if case .other = command { readsScreen = true }
        var visible: [ScreenElement] = []
        if readsScreen, desktop.trusted() {
            visible = await currentSnapshot(for: utterance)?.elements ?? []
        }
        guard desktopSession.matches(originalSession), voiceContextID == contextID else {
            send(.actionFinished)
            return true
        }
        switch WindowDirectory.route(command, query: query, windows: windows, installed: installed,
                                     visible: visible, controlLabel: controlLabel) {
        case .standard:
            guard opensApp, !WindowDirectory.shows(query, in: visible),
                  let app = WindowDirectory.namedApp(query, in: driver.running() + installed) else { return false }
            await desktop.navigate(app, text)
        case .ambiguous:
            show(Feedback(heard: text, result: "Multiple windows match “\(query)”. Say the title or “next window”.", succeeded: false))
            send(.actionFinished)
        case .focus(let window, let allowActivation):
            await openTarget(.window(window, score: 1), heard: text, focusInput: false, message: nil, contextID: contextID,
                             allowActivation: allowActivation)
        }
        return true
    }

    // MARK: - Quitting apps

    /// "Quit Discord" / "close Discord". Apps still get to ask about unsaved work (this is the
    /// normal ⌘Q quit, not a force quit). Not a running app → maybe an on-screen "close" control.
    private func quitApp(_ name: String, heard text: String, utterance: UUID?) async {
        let running = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }
        let matches = running.filter { CommandParser.matchesQuitTarget(name, appName: $0.localizedName ?? "") }
        guard matches.count == 1, let app = matches.first else {
            await performOnScreen(text, utterance: utterance)
            return
        }
        let appName = app.localizedName ?? name
        send(.actionStarted)
        if app.processIdentifier == ProcessInfo.processInfo.processIdentifier {
            show(Feedback(heard: text, result: "Quitting Mercury Control", succeeded: true))
            try? await Task.sleep(for: .milliseconds(600))
            NSApp.terminate(nil)
            return
        }
        let asked = app.terminate()
        log.info("Quit \(appName): \(asked ? "requested" : "refused")")
        recordLatency()
        show(Feedback(heard: text, result: asked ? "Quit \(appName)" : "\(appName) didn't quit", succeeded: asked))
        send(.actionFinished)
    }

    // MARK: - Other / next window

    /// "Another Safari", "next window": the next matching window on this workspace (cycling),
    /// then other workspaces. Without a window provider, macOS's own ⌘` does the app's next window.
    private func focusOtherWindow(app: String?, heard text: String) async {
        send(.actionStarted)
        guard WindowDirectory.provider != nil else {
            if let app, !(await execute(.switchToApp(app), heard: text)) { return }
            guard await execute(.nextAppWindow, heard: text) else { return }
            recordLatency()
            show(Feedback(heard: text, result: "Next window", succeeded: true))
            send(.actionFinished)
            return
        }
        let windows = await WindowDirectory.all()
        let matching = app.map { name in
            windows.filter { FuzzyMatcher.score(name, $0.app) >= 0.8 || FuzzyMatcher.phoneticScore(name, $0.app) >= 0.75 }
        } ?? windows
        let focusedID = await WindowDirectory.focusedWindowID()
        let workspace = await WindowDirectory.focusedSpace()
        let candidates = matching.compactMap { w in w.providerID.map { WindowCycle.Candidate(id: $0, workspace: w.space) } }
        guard let nextID = WindowCycle.next(after: focusedID, among: candidates, focusedWorkspace: workspace),
              let window = matching.first(where: { $0.providerID == nextID })
        else {
            show(Feedback(heard: text, result: app.map { "No other \($0) window" } ?? "No other window", succeeded: false))
            send(.actionFinished)
            return
        }
        do {
            try await WindowDirectory.focus(window)
            let place = window.space == workspace ? "" : " on workspace \(window.space ?? "?")"
            log.info("Other window: \(window.app) “\(window.title)”\(place)")
            recordLatency()
            show(Feedback(heard: text, result: "\(window.app): \(window.title)\(place)", succeeded: true))
            send(.actionFinished)
        } catch {
            show(Feedback(heard: text, result: error.localizedDescription, succeeded: false))
            send(.failed(error.localizedDescription))
        }
    }

    // MARK: - Plugins

    private func performPlugin(id: String, _ command: PluginCommand, heard text: String) async {
        guard let plugin = PluginRegistry.shared.plugin(id: id) else {
            log.error("No plugin “\(id)”")
            send(.failed("No plugin \(id)"))
            return
        }
        send(.actionStarted)
        let result = await PluginRunner.perform(plugin, command, host: AppPluginHost(pluginID: id), timeout: .seconds(5))
        switch result {
        case .done(let message):
            recordLatency()
            show(Feedback(heard: text, result: message, succeeded: true))
            send(.actionFinished)
        case .refused(let message):
            show(Feedback(heard: text, result: message, succeeded: false))
            send(.actionFinished)
        case .failed(let message):
            show(Feedback(heard: text, result: message, succeeded: false))
            send(.failed(message))
        @unknown default:
            // A newer SDK's result this app doesn't know: treat it as a failure.
            show(Feedback(heard: text, result: "\(plugin.displayName) answered in a way this version doesn't understand", succeeded: false))
            send(.failed("Unknown plugin result"))
        }
    }

    // MARK: - Agents, windows and dictation

    private enum AgentTarget {
        case window(WindowDirectory.Window, score: Double)
        case session(pid: pid_t, app: String, element: ScreenElement, handle: AXHandle, score: Double)

        var score: Double {
            switch self {
            case .window(_, let score), .session(_, _, _, _, let score): score
            }
        }

        var name: String {
            switch self {
            case .window(let window, _): window.title.isEmpty ? window.app : "\(window.app): \(window.title)"
            case .session(_, let app, let element, _, _): "\(app): \(element.label)"
            }
        }

        var pid: pid_t {
            switch self {
            case .window(let window, _): window.pid
            case .session(let pid, _, _, _, _): pid
            }
        }
    }

    /// Apps whose sidebars list agent sessions or conversations worth searching by name.
    private static let agentApps: Set<String> = [
        "Claude", "Hermes", "Codex", "ChatGPT", "Cursor", "Windsurf", "Zed", "Code", "Visual Studio Code",
        "Terminal", "iTerm2", "Ghostty", "Warp", "Supacode", "Conductor",
    ]

    /// Navigation is never permission to run a session action, even on an exact match.
    nonisolated static func isSessionCandidate(_ element: ScreenElement, inNavigation: Bool) -> Bool {
        guard inNavigation, ["AXRow", "AXCell", "AXLink", "AXButton", "AXRadioButton", "AXMenuItem"].contains(element.role) else {
            return false
        }
        let words = CommandParser.normalizedWords(element.label)
        return (1...10).contains(words.count) && RiskPolicy.actionRisk(words: words) == nil && !isSubAction(words, role: element.role)
    }

    nonisolated static func currentSession(_ original: ScreenElement, handle: AXHandle,
                                           snapshot: ScreenSnapshot) -> (element: ScreenElement, handle: AXHandle)? {
        guard let window = handle.window else { return nil }
        for item in snapshot.elements where item.label == original.label && item.role == original.role {
            guard isSessionCandidate(item, inNavigation: snapshot.navigationIDs.contains(item.id)),
                  let live = snapshot.handles[item.id], let liveWindow = live.window,
                  CFEqual(window, liveWindow), CFEqual(handle.element, live.element) else { continue }
            return (item, live)
        }
        return nil
    }

    /// Finds an agent or window by spoken name: window titles across every app, then sessions
    /// in agent apps' sidebars. The best match wins; a near-exact window title wins outright.
    private func locateAgent(_ name: String) async -> AgentTarget? {
        let windows = await WindowDirectory.all()
        let bestWindow = windows
            .map { w in (w, max(FuzzyMatcher.score(name, w.title), FuzzyMatcher.score(name, w.app) * 0.9)) }
            .max { $0.1 < $1.1 }
        var best: AgentTarget? = bestWindow.flatMap { $0.1 >= 0.75 ? .window($0.0, score: $0.1) : nil }
        if (best?.score ?? 0) >= 0.95 { return best }

        let apps = NSWorkspace.shared.runningApplications.filter { Self.agentApps.contains($0.localizedName ?? "") }
        for app in apps {
            guard let snapshot = await ElementCollector.snapshot(pid: app.processIdentifier) else { continue }
            // Session names are short; long text is message content, not something to open.
            let elements = snapshot.elements.filter { Self.isSessionCandidate($0, inNavigation: snapshot.navigationIDs.contains($0.id)) }
            if CommandLine.arguments.contains("--locate") {
                for c in ElementResolver.resolve(name, in: elements).prefix(4) {
                    log.info(String(format: "    %@ %.2f %@ “%@”%@", snapshot.appName, c.score, c.element.role, c.element.label,
                                    c.anchor.map { " near “\($0.label)”" } ?? ""))
                }
            }
            guard let top = Arbiter.mergeOverlapping(ElementResolver.resolve(name, in: elements)).first,
                  top.score >= 0.8, top.score > (best?.score ?? 0),
                  let handle = snapshot.handles[top.element.id] else { continue }
            best = .session(pid: app.processIdentifier, app: snapshot.appName, element: top.element,
                            handle: handle, score: top.score)
        }
        return best
    }

    /// `--locate <name>`: log what a spoken agent/window name would open, without opening it.
    func dryRunLocate(_ names: [String]) async {
        for name in names {
            let started = Date()
            let target = await locateAgent(name)
            let ms = Int(Date().timeIntervalSince(started) * 1000)
            log.info(target.map { String(format: "Locate “%@” → %@ (%.2f, %d ms)", name, $0.name, $0.score, ms) } ?? "Locate “\(name)” → nothing (\(ms) ms)")
            if let target, let input = await ElementCollector.textInput(pid: target.pid) {
                log.info("    text box at \(NSStringFromRect(input.frame))\(input.focused ? " (focused)" : "")")
            } else if target != nil {
                log.info("    no text box found")
            }
        }
    }

    /// The name after "go to" / "open" / "show" / "switch to", if the utterance is navigation.
    private static func navigationTarget(_ text: String) -> String? {
        let words = CommandParser.normalizedWords(text).filter { !["the", "a", "an", "my", "please"].contains($0) }
        for lead in [["go", "to"], ["switch", "to"], ["open", "up"], ["open"], ["show"], ["bring", "up"], ["launch"]] where words.starts(with: lead) {
            let rest = words.dropFirst(lead.count)
            if rest.first == "window" { return nil }
            if !rest.isEmpty { return rest.joined(separator: " ") }
        }
        return nil
    }

    /// Apps first (what "go to Safari" usually means), then windows and agent sessions.
    private func openAgentOrApp(_ name: String, heard text: String) async {
        send(.actionStarted)
        do {
            let result = try await executor.execute(.switchToApp(name))
            recordLatency()
            show(Feedback(heard: text, result: result, succeeded: true))
            send(.actionFinished)
            return
        } catch ActionExecutor.Failure.noSuchApp {
            send(.actionFinished)
            await openAgent(name, heard: text)
        } catch {
            show(Feedback(heard: text, result: error.localizedDescription, succeeded: false))
            send(.failed(error.localizedDescription))
        }
    }

    /// "Project clone plan, rename session", "More options for …": controls *about* an item.
    nonisolated private static func isSubAction(_ words: [String], role: String) -> Bool {
        let actions: Set<String> = ["rename", "pin", "unpin", "more", "options", "menu", "share", "close", "edit", "duplicate"]
        let objects: Set<String> = ["session", "chat", "thread", "conversation", "project", "item", "options", "menu", "file", "document", "draft", "tab", "tabs", "window", "windows", "all", "message", "messages", "everything"]
        // A row title can start with a noun like “Share extension”. An embedded
        // action (“Frontend, share …”) or a management command is not a session.
        guard let first = words.first else { return true }
        if words.dropFirst().contains(where: actions.contains) { return true }
        guard actions.contains(first) else { return false }
        guard ["AXRow", "AXCell"].contains(role),
              ["share", "close", "edit", "duplicate"].contains(first) else { return true }
        let rest = words.dropFirst().drop(while: { $0 == "the" })
        return rest.isEmpty || rest.contains { objects.contains($0) || ["for", "with", "this", "current", "to"].contains($0) }
    }

    /// Opens an agent/window, optionally focuses its text input and sends a message.
    private func openAgent(_ name: String, heard text: String, focusInput: Bool = false, message: String? = nil) async {
        let originalSession = desktopSession.generation
        let contextID = voiceContextID
        let located = await locateAgent(name)
        guard desktopSession.matches(originalSession) else { return }
        guard let target = located else {
            log.info("No matching window or agent")
            show(Feedback(heard: text, result: "Couldn't find “\(name)”", succeeded: false))
            send(.actionFinished)
            return
        }
        await openTarget(target, heard: text, focusInput: focusInput, message: message, contextID: contextID)
    }

    private func openTarget(_ target: AgentTarget, heard text: String, focusInput: Bool, message: String?, contextID: UUID, allowActivation: Bool = false) async {
        let originalSession = desktopSession.generation
        var provider: WindowDirectory.Window?
        log.info(String(format: "Agent match score %.2f", target.score))
        send(.actionStarted)
        do {
            try ActionExecutor.checkInput()
            switch target {
            case .window(let window, _):
                if window.providerID != nil { provider = window }
                guard let driver = desktop.windows else { throw ActionExecutor.Failure.focusLost }
                try await driver.focus(window, allowActivation)
            case .session(let pid, _, let element, let handle, _):
                // With a window provider the app may sit on another workspace: focus its window there.
                if WindowDirectory.provider != nil {
                    guard let window = await WindowDirectory.sessionWindow(pid: pid, handle: handle) else {
                        throw ActionExecutor.Failure.focusLost
                    }
                    if window.providerID != nil { provider = window }
                    try await WindowDirectory.focus(window)
                } else if let url = NSRunningApplication(processIdentifier: pid)?.bundleURL {
                    let configuration = NSWorkspace.OpenConfiguration()
                    configuration.activates = true
                    _ = try await NSWorkspace.shared.openApplication(at: url, configuration: configuration)
                }
                try? await Task.sleep(for: .milliseconds(150))
                // Activation can replace the sidebar or bring a different window forward.
                guard let current = await ElementCollector.snapshot(),
                      let live = Self.currentSession(element, handle: handle, snapshot: current) else {
                    throw ActionExecutor.Failure.targetChanged
                }
                try ActionExecutor.checkInput()
                _ = try await executor.press(live.element, handle: live.handle)
                try? await Task.sleep(for: .milliseconds(400)) // let the session's view load
                // Selecting a conversation may retitle the same provider window.
                if message != nil, let id = provider?.providerID {
                    guard let updated = await WindowDirectory.sessionWindow(pid: pid, handle: handle),
                          updated.providerID == id, updated.nativeWindowID == provider?.nativeWindowID else {
                        throw ActionExecutor.Failure.focusLost
                    }
                    provider = updated
                }
            }
            try ActionExecutor.checkInput()
            var result = "Opened \(target.name)"
            var selectedInput: AXHandle?
            if focusInput || message != nil {
                guard let input = try await focusTextInput(pid: target.pid) else {
                    show(Feedback(heard: text, result: "Opened \(target.name), but found no text box", succeeded: false))
                    send(.actionFinished)
                    return
                }
                result = "Talking to \(target.name)"
                selectedInput = input
            }
            if let message, let selectedInput {
                try? await Task.sleep(for: .milliseconds(150))
                let expectedWindow: AXUIElement?
                switch target {
                case .session(_, _, _, let handle, _):
                    expectedWindow = handle.window
                case .window(let window, _):
                    expectedWindow = window.element
                }
                guard let original = await delivery.capture(pid: target.pid, provider: provider),
                      original.matchesSelection(selectedInput) else { throw ActionExecutor.Failure.focusLost }
                if let expectedWindow {
                    guard CFEqual(expectedWindow, original.window.element) else { throw ActionExecutor.Failure.focusLost }
                } else if provider == nil {
                    throw ActionExecutor.Failure.focusLost
                }
                guard let field = await KeyboardFocus.read(), field.matchesDraft(original) else {
                    throw ActionExecutor.Failure.focusLost
                }
                _ = try await executor.execute(.type(message, pressEnter: false), verifiedTarget: field)
                switch await delivery.deliver(original: original, provider: provider, message: message) {
                case .sent:
                    log.info("Sent message (\(message.count) characters)")
                    result = "Sent to \(target.name)"
                case .awaitingConfirmation:
                    guard voiceContextID == contextID, !status.isMuted else { send(.actionFinished); return }
                    wakeSession.close()
                    session.invalidateEarlierSpeech(at: Date())
                    pendingSend = PendingSend(to: target.name, until: Date().addingTimeInterval(30),
                                              focus: original, provider: provider, message: message)
                    log.info("Draft awaiting confirmation (\(message.count) characters)")
                    result = "Drafted — say “send it” to send"
                case .manual:
                    result = "Drafted — review and send manually"
                case .changed:
                    throw ActionExecutor.Failure.focusLost
                }
            }
            recordLatency()
            show(Feedback(heard: text, result: result, succeeded: true))
            send(.actionFinished)
        } catch {
            guard desktopSession.matches(originalSession) else { return }
            log.error("Opening \(target.name) failed: \(error.localizedDescription)")
            show(Feedback(heard: text, result: error.localizedDescription, succeeded: false))
            send(.failed(error.localizedDescription))
        }
    }

    /// Focuses the app's text box: AXFocused first, a click on it if the app ignores that.
    private func focusTextInput(pid: pid_t) async throws -> AXHandle? {
        guard let input = await ElementCollector.textInput(pid: pid) else { return nil }
        if input.focused { return input.handle }
        let status = try await Task.detached { [token = InputInterlock.current] in
            try token?.check()
            return AXUIElementSetAttributeValue(input.handle.element, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        }.value
        try? await Task.sleep(for: .milliseconds(80))
        let nowFocused = await Task.detached { Accessibility.attribute(input.handle.element, kAXFocusedAttribute) as Bool? ?? false }.value
        if status == .success && nowFocused { return input.handle }
        let element = ScreenElement(id: 0, role: "AXTextArea", label: "text box", frame: input.frame)
        try ActionExecutor.checkInput()
        guard (try? await executor.press(element, handle: input.handle)) != nil else { return nil }
        let focused = await Task.detached { Accessibility.attribute(input.handle.element, kAXFocusedAttribute) as Bool? ?? false }.value
        return focused ? input.handle : nil
    }

    /// Keep the approval tied to the field and contents observed after typing.
    private func keyboardAction(_ command: Command, heard: String, typing: String? = nil,
                                resuming: KeyboardFocus? = nil, approved: KeyboardFocus? = nil) async {
        let expected = approved ?? resuming
        let driver = desktop.keyboard ?? KeyboardDriver(read: { await KeyboardFocus.read() }, execute: { [executor] in
            try await executor.execute($0, verifiedTarget: $1)
        })
        let voice = voiceContextID
        // The reply consumed the previous prompt. Keep its target if takeover
        // happens before the first read, without carrying forward approval.
        var pendingReturn = command == .pressKey(.enter) && typing == nil && expected?.value != nil ? expected : nil

        do {
            try ActionExecutor.checkInput()
            guard var focus = await driver.read(), focus.decision(command) != .block,
                  expected?.matches(focus, for: command) != false else {
                throw ActionExecutor.Failure.focusLost
            }
            if let typing {
                _ = try await driver.execute(.type(typing, pressEnter: false), focus)
                try await Task.sleep(for: .milliseconds(100))
                guard let updated = await driver.read(), focus.sameDestination(updated),
                      KeyboardFocus.verifiedEdit(before: focus.value, selection: focus.selection,
                                                 inserted: typing, after: updated.value) else {
                    show(Feedback(heard: heard, result: "Couldn’t verify the typed text. Return wasn’t sent. Check the field before retrying.", succeeded: false))
                    send(.actionFinished)
                    return
                }
                focus = updated
            }
            // Only an entirely verified edit can be resumed. Never replay any typing.
            if command == .pressKey(.enter), focus.value != nil, typing != nil || expected != nil {
                pendingReturn = focus
            }
            try ActionExecutor.checkInput()
            if approved == nil, case .confirm(let effect) = focus.decision(command) {
                askToConfirm(nil, risk: effect, heard: heard) { [weak self, focus] in
                    await self?.keyboardAction(command, heard: heard, approved: focus)
                }
                return
            }
            guard let final = await driver.read(), focus.matches(final, for: command) else { throw ActionExecutor.Failure.focusLost }
            try ActionExecutor.checkInput()
            let result = try await driver.execute(command, final)
            if dictating { dictatedSinceStart = false }
            show(Feedback(heard: heard, result: result, succeeded: true))
            send(.actionFinished)
        } catch ActionExecutor.Failure.interrupted where pendingReturn != nil {
            guard let pendingReturn, voice == voiceContextID, !status.isMuted,
                  !desktopSession.suspended, !Task.isCancelled else { send(.actionFinished); return }
            askToConfirm(nil, risk: "Return", heard: heard, paused: true) { [weak self] in
                await self?.keyboardAction(command, heard: heard, resuming: pendingReturn)
            }
        } catch {
            show(Feedback(heard: heard, result: error.localizedDescription, succeeded: false))
            send(.actionFinished)
        }
    }

    private func execute(_ command: Command, heard: String) async -> Bool {
        do {
            _ = try await executor.execute(command)
            return true
        } catch {
            show(Feedback(heard: heard, result: error.localizedDescription, succeeded: false))
            send(.failed(error.localizedDescription))
            return false
        }
    }

    /// In dictation, speech is text: typed as heard, except a few spoken controls.
    private func dictate(_ text: String, command: Command) async {
        let spoken = CommandParser.normalizedWords(text).joined(separator: " ")
        switch (command, spoken) {
        case (.stopDictation, _), (.mute, _), (.cancel, _):
            dictating = false
            log.info("Dictation off")
            show(Feedback(heard: text, result: "Stopped typing", succeeded: true))
            send(.actionFinished)
            if command == .mute { send(.toggleMute) }
            return
        case (_, "send it"), (_, "send"), (_, "press enter"), (_, "submit"):
            await keyboardAction(.pressKey(.enter), heard: text)
            return
        case (_, "new line"), (_, "next line"), (_, "new paragraph"):
            guard await execute(.type("\n", pressEnter: false), heard: text) else { return }
            dictatedSinceStart = false
        case (_, "scratch that"), (_, "undo that"), (_, "delete that"):
            guard await execute(.undo, heard: text) else { return }
            show(Feedback(heard: text, result: "Undone", succeeded: true))
        default:
            // Parakeet punctuates and capitalises; just keep utterances apart.
            let (body, stops) = CommandParser.trailingDictationStop(text)
            if !body.isEmpty {
                guard await execute(.type((dictatedSinceStart ? " " : "") + body, pressEnter: false), heard: text) else { return }
                dictatedSinceStart = true
            }
            if stops {
                dictating = false
                log.info("Dictation off")
            }
            show(Feedback(heard: text, result: stops ? "Typed — stopped typing" : "Typed", succeeded: true))
        }
        recordLatency()
        send(.actionFinished)
    }

    // MARK: - On-screen elements

    private func prefetchSnapshot(id: UUID) {
        speculation.discard()
        guard !speculation.underPressure else { return }
        guard calendarDraft == nil, voiceSimulation == nil, calendarNavigation == nil else { return }
        let appNames = NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular }
            .compactMap(\.localizedName)
        let speech = speech
        guard AXIsProcessTrusted() else {
            Task { await speech.prepareVocabulary(Self.vocabulary(appNames: appNames, labels: [])) }
            return
        }
        // Before routing, avoid adding private Calendar content to speech vocabulary.
        // Ordinary desktop commands can still request a fresh snapshot after routing.
        let task = Task.detached { await ElementCollector.snapshot(excludingBundleID: "com.apple.iCal") }
        speculation.begin(id, snapshot: task)
        // Once the window is read, bias the transcript toward what's on screen.
        Task.detached {
            let labels = await task.value?.elements.map(\.label) ?? []
            guard !task.isCancelled else { return }
            await speech.prepareVocabulary(Self.vocabulary(appNames: appNames, labels: labels))
        }
    }

    /// Terms worth boosting: app names plus short on-screen labels (names, buttons, tab
    /// titles). Long sentences add noise and cost without helping recognition.
    nonisolated private static func vocabulary(appNames: [String], labels: [String]) -> [String] {
        var seen: Set<String> = []
        var terms: [String] = []
        for candidate in ["Claude", "Mercury"] + appNames + labels {
            let term = candidate.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
            let words = term.split(separator: " ")
            guard (1...4).contains(words.count), (3...40).contains(term.count),
                  term.contains(where: \.isLetter),
                  seen.insert(term.lowercased()).inserted
            else { continue }
            terms.append(term)
            if terms.count == 300 { break }
        }
        return terms
    }

    /// More words than any element label a person would say: background speech, not a command.
    private static let maxTargetWords = 14

    // Session-only opt-in. Turning it back on cannot revive a pending answer.
    var useManagedTargets = false {
        didSet {
            guard oldValue != useManagedTargets else { return }
            targetRoute.interrupt()
            targetRoute = InputInterlock()
            session.invalidateEarlierSpeech(at: Date())
        }
    }
    @ObservationIgnored private var targetRoute = InputInterlock()

    private struct TargetBinding {
        let focus: KeyboardFocus
        let route, provider: InputInterlock
        let snapshot: ScreenSnapshot
        let contenders: [Resolution]
    }

    private func permits(_ binding: TargetBinding?) -> Bool {
        guard let binding else { return true }
        return !binding.route.stopped && !binding.provider.stopped &&
            (useManagedTargets || desktop.scoring()?.1 == .decide)
    }

    /// This utterance's prefetched window if it's still fresh, otherwise a new read.
    /// Early matching always checks its prediction against a new read.
    private func currentSnapshot(for utterance: UUID?) async -> ScreenSnapshot? {
        let originalSession = desktopSession.generation
        let prefetch = !earlyMatching && speculation.utterance == utterance ? speculation.snapshot : nil
        let snapshot = await prefetch?.value
        guard desktopSession.matches(originalSession) else { return nil }
        if let snapshot, Date().timeIntervalSince(snapshot.takenAt) <= 5 { return snapshot }
        return await desktop.snapshot()
    }

    private func performOnScreen(_ text: String, visualRequest: ContinuousClock.Instant? = nil, utterance: UUID?) async {
        if CommandParser.normalizedWords(text).count > Self.maxTargetWords {
            log.info("Ignored: too long to be a command (\(CommandParser.normalizedWords(text).count) words)")
            send(.actionFinished)
            return
        }
        guard desktop.trusted() else {
            show(Feedback(heard: text, result: "Needs Accessibility permission", succeeded: false))
            send(.failed("Needs Accessibility permission"))
            return
        }
        let originalSession = desktopSession.generation
        let route = targetRoute
        let voice = voiceContextID
        let snapshot = await currentSnapshot(for: utterance)
        guard desktopSession.matches(originalSession) else { return }
        guard let snapshot else {
            show(Feedback(heard: text, result: "Can't read this window", succeeded: false))
            send(.actionFinished)
            return
        }
        let elements = snapshot.elements
        let resolveStarted = Date()
        let windowFrame = snapshot.windowFrame
        guard desktopSession.matches(originalSession) else { return }
        let prepared = (earlyMatching ? utterance : nil).flatMap {
            speculation.consume(text, id: $0, live: snapshot, mode: desktop.scoring()?.1 ?? .off)
        }
        let candidates: [Resolution]
        if let prepared { candidates = prepared.candidates }
        else { candidates = await Task.detached { ElementResolver.resolve(text, in: elements, window: windowFrame) }.value }
        log.info("Read \(elements.count) elements from \(snapshot.appName) in \(Int(snapshot.duration * 1000)) ms; matched in \(Int(Date().timeIntervalSince(resolveStarted) * 1000)) ms")
        guard desktopSession.matches(originalSession), voice == voiceContextID, route === targetRoute else {
            send(.actionFinished)
            return
        }
        if candidates.isEmpty, let name = Self.navigationTarget(text) {
            await desktop.navigate(name, text)
            return
        }
        if let visualRequest, injectedDesktop == nil, VisualTarget.requested(text, hasCandidates: !candidates.isEmpty) {
            // Include time spent transcribing and resolving the Accessibility snapshot.
            guard visualRequest >= visualAccessSince else { send(.actionFinished); return }
            if let endpoint = LlamaServerRuntime.shared.visualEndpoint, endpoint.allowsCapture {
                startVisualWork { [weak self] in
                    await self?.previewVisualTarget(text, snapshot: snapshot, endpoint: endpoint)
                }
                return
            }
            if let reminder = LlamaServerRuntime.shared.visualReminder {
                show(Feedback(heard: text, result: reminder, succeeded: false))
                send(.actionFinished)
                return
            }
        }
        guard let (target, binding) = await chooseTarget(text, candidates: candidates, snapshot: snapshot, prepared: prepared?.request) else { return }
        guard desktopSession.matches(originalSession), voice == voiceContextID, route === targetRoute else {
            send(.actionFinished)
            return
        }
        await act(on: target, handle: snapshot.handles[target.id], heard: text, binding: binding)
    }

    /// Re-enabling the same endpoint must not revive an earlier visual command.
    /// Leave unrelated keyboard, Accessibility and MCP prompts alone.
    func invalidateVisualAccess() {
        visualAccessSince = .now
        cancelVisualWork()
        visualDelivery?.interrupt()
        if visualMarker {
            highlightTask?.cancel()
            endConfirmation()
        }
    }

    private func cancelVisualWork() {
        guard let task = visualTask else { return }
        visualTask = nil
        visualID = nil
        task.cancel()
        send(.actionFinished)
    }

    /// Let the speech stream continue draining while the local server works.
    /// Only this job's monitor can cancel it or clear its ownership.
    func startVisualWork(_ operation: @escaping @MainActor () async -> Void) {
        cancelVisualWork()
        guard !desktopSession.suspended, !status.isMuted, !Task.isCancelled, InputInterlock.current?.stopped != true else {
            send(.actionFinished)
            return
        }
        wakeSession.close()
        send(.actionStarted)
        let id = UUID()
        visualID = id
        visualTask = Task { [weak self] in
            guard let self, !Task.isCancelled else { return }
            defer {
                if visualID == id {
                    visualID = nil
                    visualTask = nil
                }
            }
            guard InputInterlock.current?.stopped != true else { send(.actionFinished); return }
            await InputInterlock.watch(onInterrupt: { [weak self] in
                Task { @MainActor in
                    guard let self, self.visualID == id else { return }
                    self.cancelVisualWork()
                }
            }) {
                guard !Task.isCancelled else { return }
                await operation()
            }
        }
    }

    private func previewVisualTarget(_ text: String, snapshot: ScreenSnapshot, endpoint: ModelEndpoint) async {
        do {
            try ActionExecutor.checkInput()
            let context = try await VisualWindow.bind(snapshot, endpoint: endpoint, session: desktopSession, layout: overlayLayout)
            let provider: any ModelProvider
            if endpoint.managedSession != nil {
                provider = try LlamaServerRuntime.shared.provider(validate: context.current)
            } else {
                provider = try await endpoint.provider(validateImage: context.current)
            }
            let proposal = try await VisualTarget.propose(text, provider: provider, consent: endpoint.allowsCapture,
                                                          capture: context.capture, current: context.current)
            try ActionExecutor.checkInput()
            guard context.layout == .current else { throw VisualFailure.stale }
            guard context.layout.supportsPreview(at: proposal.point) else { throw VisualFailure.offscreen }
            guard let owner = ActionExecutor.windowOwner(at: proposal.point),
                  owner.pid == context.window.pid, owner.id == context.window.id else { throw VisualFailure.stale }
            let marker = CGRect(x: proposal.point.x - 14, y: proposal.point.y - 14, width: 28, height: 28)
            guard endpoint.visualMode == .confirm else {
                flashHighlight(marker, duration: .seconds(3))
                visualMarker = true
                show(Feedback(heard: text, result: "Visual preview only — no click", succeeded: true))
                send(.actionFinished)
                return
            }
            let hit = try await context.hit(at: proposal.point)
            try ActionExecutor.checkInput()
            guard context.layout == .current else { throw VisualFailure.stale }
            let deadline = desktop.now().advanced(by: .seconds(8))
            confirmVisualPoint(marker, effect: hit.effect, heard: text, deadline: deadline) { [weak self] in
                guard let self else { throw VisualFailure.stale }
                try await executor.confirmedVisualClick(proposal, context: context, original: hit) {
                    self.visualDeliveryAllowed(until: deadline)
                }
            }
        } catch {
            guard !Task.isCancelled else { return }
            if !status.isMuted { show(Feedback(heard: text, result: error.localizedDescription, succeeded: false)) }
            send(.actionFinished)
        }
    }

    /// The approval utterance owns a fresh monitor. Mute and context
    /// resets interrupt that same token even during the final recapture.
    func visualDeliveryAllowed(until deadline: ContinuousClock.Instant) -> Bool {
        guard let token = InputInterlock.current else { return false }
        return !desktopSession.suspended && token === activeInput && !token.stopped && !status.isMuted && desktop.now() < deadline
    }

    /// A model location never inherits the ordinary risky-click opt-out.
    func confirmVisualPoint(_ marker: CGRect, effect: String, heard text: String,
                            deadline: ContinuousClock.Instant? = nil, deliver: @escaping @MainActor () async throws -> Void) {
        askToConfirm(nil, risk: "Click highlighted point (\(effect))", heard: text, requiresVoice: true, expires: deadline) { [weak self] in
            guard let self else { return }
            send(.actionStarted)
            do {
                try ActionExecutor.checkInput()
                visualDelivery = InputInterlock.current
                defer { visualDelivery = nil }
                try await deliver()
                show(Feedback(heard: text, result: "Sent click at highlighted point", succeeded: true))
            } catch {
                show(Feedback(heard: text, result: error.localizedDescription, succeeded: false))
            }
            send(.actionFinished)
        }
        highlight = marker
        visualMarker = true
    }

    private func act(on target: ScreenElement, handle: AXHandle?, heard text: String,
                     resuming original: ControlContext? = nil, binding: TargetBinding? = nil) async {
        let generation = desktopSession.generation
        let voice = voiceContextID
        guard let handle, let context = await desktop.context(target, handle),
              original?.matches(context) != false, binding?.focus.matches(context.focus) != false, permits(binding),
              desktopSession.matches(generation), voice == voiceContextID, !Task.isCancelled else {
            show(Feedback(heard: text, result: "Couldn’t verify the focused control", succeeded: false))
            send(.actionFinished)
            return
        }
        let focus = context.focus
        let isDefault = focus.defaultControl.map { CFEqual($0.element, handle.element) } ?? false
        switch KeyboardPolicy.activation(app: focus.app, role: focus.role, secure: focus.secure,
                                         defaultButton: focus.button, target: target, isDefault: isDefault,
                                         shortcut: context.shortcut, confirmRiskyClicks: desktop.confirmRiskyClicks()) {
        case .block:
            show(Feedback(heard: text, result: "Protected input — click manually", succeeded: false))
            send(.actionFinished)
        case .confirm(let effect):
            let deadline = desktop.now().advanced(by: .seconds(8))
            askToConfirm(target, risk: effect, heard: text, expires: deadline) { [weak self] in
                await self?.press(target, handle: handle, heard: text, context: context, binding: binding, approvedUntil: deadline)
            }
        case .allow:
            await press(target, handle: handle, heard: text, context: context, binding: binding)
        }
    }

    private func stillMatches(_ target: ScreenElement, handle: AXHandle, binding: TargetBinding?) async -> Bool {
        guard let binding else { return await desktop.stillMatches(target, handle: handle) }
        guard let live = await desktop.snapshot() else { return false }
        return binding.snapshot.matches(live, candidates: binding.contenders)
    }

    private func press(_ target: ScreenElement, handle: AXHandle, heard text: String,
                       context: ControlContext, binding: TargetBinding?, approvedUntil: ContinuousClock.Instant? = nil) async {
        let voice = voiceContextID
        let confirmed = approvedUntil != nil
        let originalSession = desktopSession.generation
        send(.actionStarted)
        flashHighlight(target.frame)
        try? await Task.sleep(for: desktop.preview) // let the outline register before the page changes
        let actionStarted = Date()
        do {
            try Task.checkCancellation()
            if confirmed || binding != nil {
                guard await stillMatches(target, handle: handle, binding: binding) else { throw ActionExecutor.Failure.targetChanged }
            }
            try ActionExecutor.checkInput()
            guard let live = await desktop.context(target, handle), context.matches(live),
                  desktopSession.matches(originalSession), permits(binding),
                  approvedUntil.map({ desktop.now() < $0 }) ?? true else { throw ActionExecutor.Failure.targetChanged }
            try ActionExecutor.checkInput()
            // Detached AX, pointer and Cua delivery all check the utterance token at dispatch.
            let delivery = binding.map {
                InputInterlock(dependencies: [InputInterlock.current, $0.route, $0.provider].compactMap { $0 })
            } ?? InputInterlock.current
            let result = try await InputInterlock.$current.withValue(delivery) {
                try await desktop.press(target, handle, confirmed, context)
            }
            log.info("Action took \(Int(Date().timeIntervalSince(actionStarted) * 1000)) ms")
            recordLatency()
            show(Feedback(heard: text, result: result, succeeded: true))
            send(.actionFinished)
        } catch ActionExecutor.Failure.interrupted {
            guard permits(binding), voice == voiceContextID, !status.isMuted, desktopSession.matches(originalSession),
                  !Task.isCancelled else { send(.actionFinished); return }
            askToConfirm(target, risk: "click", heard: text, paused: true) { [weak self] in
                guard let self else { return }
                guard await stillMatches(target, handle: handle, binding: binding), voice == voiceContextID else {
                    show(Feedback(heard: text, result: "Target changed — cancelled", succeeded: false))
                    send(.actionFinished)
                    return
                }
                // A resume is never an approval. Run the risk check again.
                guard desktopSession.matches(originalSession) else { return }
                await act(on: target, handle: handle, heard: text, resuming: context, binding: binding)
            }
        } catch is CancellationError {
            send(.actionFinished)
        } catch {
            log.error("Action failed (\((error as NSError).domain) / \((error as NSError).code))")
            show(Feedback(heard: text, result: error.localizedDescription, succeeded: false))
            send(.failed(error.localizedDescription))
        }
    }

    // MARK: - Safety

    /// Outlines the control and waits up to 8 s for "yes" (or "no").
    private func askToConfirm(_ target: ScreenElement?, risk: String, heard text: String, paused: Bool = false, requiresVoice: Bool = false, expires: ContinuousClock.Instant? = nil, mcpID: UUID? = nil, run: @escaping @MainActor () async -> Void) {
        endConfirmation()
        highlightTask?.cancel()
        highlight = target?.frame
        let label = paused ? "Resume \(risk)" : risk
        let deadline = expires ?? desktop.now().advanced(by: .seconds(8))
        wakeSession.close()
        session.invalidateEarlierSpeech(at: Date())
        pendingConfirmation = PendingConfirmation(label: label, heard: text, deadline: deadline, paused: paused, requiresVoice: requiresVoice, mcpID: mcpID, run: run)
        let prefix = requireWakeWord && listeningMode == .alwaysOn ? "Mercury, " : ""
        confirmationPrompt = "\(label)? Say “\(prefix)yes” or “\(prefix)no”."
        if let mcpID, let action = mcpAction, action.id == mcpID {
            let prefix = listeningMode == .alwaysOn ? "Mercury, " : ""
            confirmationPrompt = "\(label)? Say “\(prefix)\(action.approval)” or “\(prefix)no”."
        }
        if paused { confirmationPrompt = "Paused before \(risk). Say “\(prefix)resume” or “\(prefix)cancel”." }
        confirmationTask = Task { [weak self, waitUntil = desktop.waitUntil] in
            do { try await waitUntil(deadline) } catch { return }
            guard !Task.isCancelled, let self, let pending = self.pendingConfirmation else { return }
            self.log.info("No answer; didn't press “\(pending.label)”")
            self.endConfirmation(outcome: .expired)
            self.show(Feedback(heard: pending.heard, result: "Cancelled (no answer)", succeeded: false))
        }
        if mcpID == nil { recordLatency() }
        send(.actionFinished)
    }

    private func endConfirmation(accepting: Bool = false, outcome: MCPKeyStatus = .cancelled) {
        if !accepting, let id = pendingConfirmation?.mcpID { finishMCP(id: id, state: outcome) }
        if pendingConfirmation != nil { wakeSession.close() }
        pendingConfirmation = nil
        confirmationPrompt = nil
        confirmationTask?.cancel()
        highlight = nil
    }

    /// Handles the reply to a pending confirmation. Returns false when the utterance is
    /// something else, to be run as a normal command (which drops the confirmation).
    private func answerConfirmation(_ text: String) async -> Bool {
        guard let pending = pendingConfirmation else { return false }
        let phrase = CommandParser.normalizedWords(text).joined(separator: " ")
        let resume = pending.paused && WakeWord.resumeReplies.contains(phrase)
        if pending.paused && CommandParser.confirmationReply(text) == .yes && desktop.now() < pending.deadline {
            let prefix = requireWakeWord && listeningMode == .alwaysOn ? "Mercury, " : ""
            confirmationPrompt = "Still paused. Say “\(prefix)resume” to continue or “\(prefix)cancel”."
            send(.actionFinished)
            return true
        }
        let decision = ConfirmationGate.decide(resume ? "yes" : text, deadline: pending.deadline, now: desktop.now(),
                                               isUnrecognized: CommandParser.parse(text, plugins: injectedDesktop == nil ? PluginRegistry.shared.active : []) == .other(text))
        switch decision {
        case .ignoreReply:
            endConfirmation(outcome: .expired)
            send(.actionFinished)
            return true
        case .accept:
            log.info("Confirmed: pressing “\(pending.label)”")
            endConfirmation(accepting: true)
            // Resume triggers a new risk decision and must not inherit an approval.
            await ActionExecutor.$approvalDeadline.withValue(pending.paused ? nil : pending.deadline) {
                await pending.run()
            }
            return true
        case .decline:
            log.info("Declined: not pressing “\(pending.label)”")
            endConfirmation(outcome: .declined)
            show(Feedback(heard: text, result: "Cancelled", succeeded: true))
            send(.actionFinished)
            return true
        case .wait:
            send(.actionFinished)
            return true
        case .dismiss, .continueCommand:
            log.info("Dropped pending click for a new command")
            endConfirmation(outcome: decision == .continueCommand ? .expired : .cancelled)
            return false
        }
    }

    /// With the wake word required (always-on only), returns the command after "Mercury", or
    /// nil if the utterance wasn't addressed to Mercury (or was just "Mercury").
    func applyWakeWord(_ text: String, utterance: UUID, spokenAt: ContinuousClock.Instant? = nil, speaker: WakeSession.Speaker = .unchecked) -> String? {
        guard !status.isMuted else { return nil }
        guard requireWakeWord, listeningMode == .alwaysOn else { return text }
        if pendingConfirmation == nil {
            if dictating { return text }
            if WakeWord.permitsDraftReply(text, until: pendingSend?.until, now: Date()) {
                wakeSession.close()
                return text
            }
        }
        let previousDeadline = wakeSession.deadline
        let decision = wakeSession.receive(text, at: desktop.now(), followUps: allowFollowUps,
                                           confirmation: pendingConfirmation != nil, draft: pendingSend != nil,
                                           utterance: utterance, spokenAt: spokenAt, requireSpeaker: requireSpeaker, speaker: speaker)
        if previousDeadline != wakeSession.deadline { scheduleWakeExpiry() }
        switch decision {
        case .command(let rest): return rest
        case .armed: show(Feedback(heard: text, result: "Go ahead…", succeeded: true))
        case .dismissed: show(Feedback(heard: text, result: "Follow-up window closed", succeeded: true))
        case .repeatWithWakeWord:
            // Record the retry message with a blank transcript. The speech may belong to someone else.
            show(Feedback(heard: "", result: "Please repeat your command starting with “Mercury”.", succeeded: false))
        case .needsWakeWord: show(Feedback(heard: text, result: "Say “Mercury, start dictation” to keep typing", succeeded: false))
        case .ignore: break
        }
        send(.actionFinished)
        return nil
    }

    /// "Stop" / "cancel" / "never mind" with no confirmation pending (that case is handled as
    /// a "no"): drop a pending draft, or press a visible Stop/Cancel button; never anything else.
    private func cancel(heard text: String, hadDraft: Bool) async {
        if hadDraft {
            show(Feedback(heard: text, result: "Draft left unsent", succeeded: true))
            send(.actionFinished)
            return
        }
        let words = CommandParser.normalizedWords(text)
        if let word = words.first, ["stop", "cancel"].contains(word), AXIsProcessTrusted(),
           let snapshot = await ElementCollector.snapshot(),
           let button = snapshot.elements.first(where: { element in
               RiskPolicy.matchesCancelControl(word: word, label: element.label, role: element.role)
           }) {
            log.info("“\(word)”: pressing the on-screen “\(button.label)”")
            await act(on: button, handle: snapshot.handles[button.id], heard: text)
            return
        }
        show(Feedback(heard: text, result: "Nothing to stop", succeeded: true))
        send(.actionFinished)
    }

    private var gazeUnavailableReason: String {
        switch gaze.state {
        case .off: "Eye tracking is off"
        case .needsCalibration: "Calibrate eye tracking first"
        case .failed(let message): message
        default: "Couldn't see where you're looking"
        }
    }

    /// "Click this": the clickable element nearest where the user was looking.
    private func performGazeClick(_ text: String) async {
        guard let gazePoint = gazeAtSpeechEnd else {
            show(Feedback(heard: text, result: gazeUnavailableReason, succeeded: false))
            send(.actionFinished)
            return
        }
        let originalSession = desktopSession.generation
        // Gaze is sampled at speech end. Controls may have moved since speech started.
        let snapshot = await desktop.snapshot()
        guard desktopSession.matches(originalSession) else { return }
        guard let snapshot, let target = Arbiter.elementAtGaze(snapshot.elements, gaze: gazePoint) else {
            log.info("Gaze click: nothing clickable near \(gazePoint.point) (radius \(Int(gazePoint.radius)))")
            show(Feedback(heard: text, result: "Nothing clickable where you're looking", succeeded: false))
            send(.actionFinished)
            return
        }
        log.info("Gaze click: \(target.role) “\(target.label)” near \(gazePoint.point)")
        guard desktopSession.matches(originalSession) else { return }
        await act(on: target, handle: snapshot.handles[target.id], heard: text)
    }

    /// Only decisions that waited for inference need a pre-inference focus binding.
    private func chooseTarget(_ text: String, candidates: [Resolution], snapshot: ScreenSnapshot,
                              prepared: Arbiter.Request? = nil) async -> (ScreenElement, TargetBinding?)? {
        if let top = candidates.first, Arbiter.isLooseGuess(text, topScore: top.score) {
            log.info(String(format: "Short phrase without a verb matched too loosely (%.2f)", top.score))
            show(Feedback(heard: text, result: "Not sure what you meant — say “click …” to click it", succeeded: false))
            send(.actionFinished)
            return nil
        }
        let gazePoint = gazeAtSpeechEnd
        let verdict = Arbiter.judge(candidates, gaze: gazePoint)
        if gazePoint != nil, case .confident(let pick) = verdict, Arbiter.judge(candidates) != verdict {
            log.info("Gaze settled it: “\(pick.element.label)”")
        }
        switch verdict {
        case .none:
            log.info("No on-screen match (\(text.count) characters)")
            show(Feedback(heard: text, result: "Couldn't find that on screen", succeeded: false))
            send(.actionFinished)
            return nil
        case .confident(let best):
            return (best.element, nil)
        case .ambiguous(let contenders):
            let first = contenders[0].element
            let managed = useManagedTargets
            let scoring = managed ? nil : desktop.scoring()
            if !managed && (scoring == nil || scoring?.1 == .off) { return (first, nil) }
            let request = prepared ?? Arbiter.request(goal: text, app: snapshot.appName, contenders: contenders, screen: snapshot.elements)
            if case let (scorer, .shadow)? = scoring {
                shadowCheck(request, scorer: scorer, matcherPick: first)
                return (first, nil)
            }
            let route = targetRoute
            let voice = voiceContextID
            let token = InputInterlock.current
            do {
                guard let access = managed ? desktop.managedTargetAccess() : s1.targetAccess else { throw ModelError.unavailable }
                guard let handle = snapshot.handles[first.id], let before = await desktop.context(first, handle),
                      !before.focus.secure, !KeyboardPolicy.protectedApp(before.focus.app) else {
                    throw TargetProposal.Failure.stale
                }
                let binding = TargetBinding(focus: before.focus, route: route, provider: access,
                                            snapshot: snapshot, contenders: contenders)
                func current() -> Bool {
                    permits(binding) && voice == voiceContextID && !Task.isCancelled && token?.stopped != true
                }
                guard current() else { throw TargetProposal.Failure.stale }
                let choice: TargetProposal
                if managed {
                    let provider = try desktop.managedTargetProvider()
                    guard provider.locality == .managedLocal, provider.capabilities.contains(.text) else { throw ModelError.unsupported }
                    let deadline = desktop.now() + .seconds(8)
                    let reply = await PluginRunner.withTimeout(.seconds(8)) {
                        (try? await TargetProposal.ask(provider, request: request) { token?.stopped != true }) ?? .abstain
                    }
                    guard let reply, desktop.now() < deadline else { throw ModelError.timeout }
                    choice = reply
                } else if case let (scorer, .decide)? = scoring {
                    choice = try await s1Choice(request, scorer: scorer, fallback: first.id)
                } else { throw ModelError.unavailable }
                guard case .target(let id) = choice,
                      let pick = contenders.first(where: { $0.element.id == id }), current(),
                      let live = await desktop.snapshot(), snapshot.matches(live, candidates: contenders),
                      current() else { throw TargetProposal.Failure.stale }
                return (pick.element, binding)
            } catch {
                let message = managed && (error as? ModelError) == .unavailable
                    ? "Start the local model or turn off the managed tie-breaker in Settings → Models."
                    : "Couldn’t verify a choice. Say a more specific label."
                show(Feedback(heard: text, result: message, succeeded: false))
                send(.actionFinished)
                return nil
            }
        }
    }

    private func s1Choice(_ request: Arbiter.Request, scorer: any TargetScorer, fallback: Int) async throws -> TargetProposal {
        let probabilities: [String: Double]
        do { probabilities = try await scorer.choose(request, timeout: 3).probabilities }
        catch is CancellationError { throw CancellationError() }
        catch let error as URLError where error.code == .cancelled || error.code == .cannotParseResponse { throw error }
        catch { return .target(fallback) }
        return try TargetProposal.s1(probabilities, request: request, fallback: fallback)
    }

    /// Shadow mode: act now, ask S1 afterwards, and log whether it would have chosen differently.
    private func shadowCheck(_ request: Arbiter.Request, scorer: any TargetScorer, matcherPick: ScreenElement) {
        Task { [log] in
            guard let (probabilities, ms) = try? await scorer.choose(request, timeout: 10) else { return }
            let verdict: String
            switch Arbiter.choice(from: probabilities) {
            case .element(let id, let p):
                verdict = String(format: "%@ (p %.2f)", id == matcherPick.id ? "agrees" : "disagrees", p)
            case .abstain: verdict = "DISAGREES: would not act"
            case .unsure: verdict = "unsure"
            }
            log.info("S1 shadow: \(verdict) (\(ms) ms)")
        }
    }

    private func flashHighlight(_ frame: CGRect, duration: Duration = .milliseconds(700)) {
        highlight = frame
        highlightTask?.cancel()
        highlightTask = Task { [weak self] in
            try? await Task.sleep(for: duration)
            guard !Task.isCancelled else { return }
            self?.highlight = nil
        }
    }

    private func recordLatency() {
        guard let speechEndedAt else { return }
        let latency = Date().timeIntervalSince(speechEndedAt)
        lastLatency = latency
        log.info("End of speech → action: \(Int(latency * 1000)) ms")
    }

    func clearHistory() {
        history.removeAll()
    }

    /// A message not tied to anything heard (e.g. plugins switched on at launch); stays up longer.
    func announce(_ message: String) {
        show(Feedback(heard: "", result: message, succeeded: true), for: .seconds(8))
    }

    private func show(_ feedback: Feedback, for duration: Duration = .seconds(2.5), record: Bool = true) {
        if !feedback.succeeded { wakeSession.close() }
        self.feedback = feedback
        if record {
            history.insert(HistoryEntry(date: Date(), heard: feedback.heard, result: feedback.result, succeeded: feedback.succeeded), at: 0)
        }
        if history.count > 200 { history.removeLast(history.count - 200) }
        feedbackTask?.cancel()
        feedbackTask = Task { [weak self] in
            try? await Task.sleep(for: duration)
            guard !Task.isCancelled else { return }
            self?.feedback = nil
        }
    }

    // MARK: - Debug

    /// Runs one fake command cycle to preview the overlay states.
    func simulateCommand() {
        Task {
            send(.speechStarted)
            try? await Task.sleep(for: .seconds(1.2))
            send(.speechEnded)
            try? await Task.sleep(for: .seconds(0.8))
            send(.actionStarted)
            try? await Task.sleep(for: .seconds(0.6))
            send(.actionFinished)
        }
    }

    /// Reads the front window and logs what a phrase would match, highlighting the winner
    /// without clicking it.
    func dryRunResolve(_ text: String) async {
        guard let snapshot = await ElementCollector.snapshot() else {
            log.error("Dry run: can't read the front window (Accessibility granted?)")
            return
        }
        await dryRunResolve(text, snapshot: snapshot)
    }

    func dryRunResolve(_ text: String, snapshot: ScreenSnapshot) async {
        let elements = snapshot.elements
        let started = Date()
        let windowFrame = snapshot.windowFrame
        let candidates = await Task.detached { ElementResolver.resolve(text, in: elements, window: windowFrame) }.value
        log.info("Dry run “\(text)”: \(elements.count) elements from \(snapshot.appName) in \(Int(snapshot.duration * 1000)) ms, matched in \(Int(Date().timeIntervalSince(started) * 1000)) ms")
        for candidate in candidates.prefix(5) {
            let anchor = candidate.anchor.map { " near “\($0.label)”" } ?? ""
            log.info(String(format: "  %.2f %@ “%@” at %@%@", candidate.score, candidate.element.role, candidate.element.label,
                            NSStringFromRect(candidate.element.frame), anchor))
        }
        // Same decision path as a real command (including S1), minus the click.
        for _ in 0..<180 where s1.state == .starting { try? await Task.sleep(for: .seconds(1)) }
        if let (target, _) = await chooseTarget(text, candidates: candidates, snapshot: snapshot) {
            log.info("Dry run would click \(target.role) “\(target.label)”")
            flashHighlight(target.frame)
        }
        if CommandLine.arguments.contains("--dump") {
            for element in elements {
                log.info("  · \(element.role) “\(element.label)” \(NSStringFromRect(element.frame))")
            }
        }
    }

    /// `--transcribe <file> [--vocab "a,b"]`: transcribes an audio file with and without the
    /// given boosting vocabulary, logging both — for measuring recognition changes.
    func transcribeFileForTesting(_ path: String, vocabulary: [String]) async {
        do {
            let samples = try AudioConverter().resampleAudioFile(URL(fileURLWithPath: path))
            var started = Date()
            let plain = try await speech.transcribe(samples)
            log.info("Test plain: “\(plain)” (\(Int(Date().timeIntervalSince(started) * 1000)) ms)")
            for _ in 0..<3 { // first run includes CTC warm-up
                await speech.prepareVocabulary(vocabulary)
                try? await Task.sleep(for: .milliseconds(300)) // let the session build, as it would mid-speech
                started = Date()
                let boosted = try await speech.transcribe(samples)
                log.info("Test boosted: “\(boosted)” (\(Int(Date().timeIntervalSince(started) * 1000)) ms, \(vocabulary.count) terms)")
            }
        } catch {
            log.error("Test transcription failed: \(error)")
        }
    }

    /// Runs a typed phrase through the same path as speech.
    func simulateTranscript(_ text: String) {
        Task { await speech.enqueueSimulation(text) }
    }
}

enum DraftReply {
    case other, clarify, focusChanged, send

    static func evaluate(_ text: String, command: Command? = nil, until: Date, sendIfValid: @Sendable () async -> Bool) async -> Self {
        let words = CommandParser.normalizedWords(text).joined(separator: " ")
        guard Date() < until else { return .other }
        // Unmatched quit targets also fall back to on-screen controls.
        switch command {
        case .pressKey(.enter), .pressKey(.space), .clickGaze, .quitApp, .type(_, pressEnter: true): return .clarify
        // Any unmatched phrase can resolve to a localized submit control.
        case .other where !WakeWord.draftSendReplies.contains(words): return .clarify
        default: break
        }
        if ["send", "send that", "send this", "send now", "yes send"].contains(words) { return .clarify }
        guard WakeWord.draftSendReplies.contains(words) else { return .other }
        return await sendIfValid() ? .send : .focusChanged
    }
}
