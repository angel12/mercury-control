import AppKit
import ApplicationServices
import AVFoundation
import FluidAudio
import Foundation
import MercuryCore
import MercuryPluginKit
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
        let deadline = ContinuousClock.now.advanced(by: .seconds(8))
        let run: @MainActor () async -> Void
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
    /// The element about to be acted on, outlined by the overlay (global top-left coordinates).
    private(set) var highlight: CGRect?
    /// End of speech → action done, for the most recent command.
    private(set) var lastLatency: TimeInterval?
    /// Everything heard and done this session, newest first (in memory only).
    private(set) var history: [HistoryEntry] = []
    /// "Click “Delete”? Say yes or no", shown by the mascot while a risky click waits.
    private(set) var confirmationPrompt: String?
    private var pendingConfirmation: PendingConfirmation?
    private var confirmationTask: Task<Void, Never>?
    /// "Mercury" said on its own: the next utterance is a command even without the wake word.
    private var wakeArmedUntil: Date?

    /// Ask "yes or no" before clicking controls that delete, send, post, buy or sign out.
    var confirmRiskyClicks: Bool = UserDefaults.standard.object(forKey: "confirmRiskyClicks") as? Bool ?? true {
        didSet { UserDefaults.standard.set(confirmRiskyClicks, forKey: "confirmRiskyClicks") }
    }
    /// Always-on only: act on utterances that start with "Mercury"; ignore the rest of the room.
    var requireWakeWord: Bool = UserDefaults.standard.bool(forKey: "requireWakeWord") {
        didSet {
            UserDefaults.standard.set(requireWakeWord, forKey: "requireWakeWord")
            wakeArmedUntil = nil
            log.info("Wake word \(requireWakeWord ? "required" : "off")")
        }
    }
    let permissions = PermissionsModel()
    let s1 = S1Service()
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
            microphone.preferredDeviceUID = microphoneUID
            log.info("Microphone: \(microphoneUID.flatMap { uid in AudioDevices.inputs().first { $0.uid == uid }?.name } ?? "system default")")
            // Apply the selected input even when the previous device failed.
            if microphone.isRunning {
                stopMicrophone()
            }
            updateMicrophone()
        }
    }

    var listeningMode: ListeningMode = ListeningMode(rawValue: UserDefaults.standard.string(forKey: "listeningMode") ?? "") ?? .alwaysOn {
        didSet {
            UserDefaults.standard.set(listeningMode.rawValue, forKey: "listeningMode")
            applyListeningMode()
        }
    }
    let gaze = GazeTracker()
    /// Where the user was looking when they stopped talking — what "this" refers to.
    private var gazeAtSpeechEnd: GazePoint?

    private let speech = SpeechEngine()
    private let microphone = MicrophoneCapture()
    private let executor = ActionExecutor()
    private let log = Log("app")

    private var recoveryTask: Task<Void, Never>?
    private var feedbackTask: Task<Void, Never>?
    private var speechEndedAt: Date?
    /// Started when speech begins, so reading the window overlaps with the user still talking.
    private var snapshotTask: Task<ScreenSnapshot?, Never>?
    private var highlightTask: Task<Void, Never>?
    /// Keeps App Nap from throttling timers while listening; otherwise a background menu-bar
    /// app's short sleeps (smooth scrolling, debounces) stretch into seconds.
    private var listeningActivity: NSObjectProtocol?

    private(set) var microphoneFailure: String?
    private var deviceObserver: NSObjectProtocol?

    private func microphoneFailed(_ reason: String) {
        microphoneFailure = reason
        if !status.isMuted { send(.failed(reason)) }
    }

    func retryMicrophone() {
        guard microphoneFailure != nil, !status.isMuted else { return }
        updateMicrophone()
    }

    func send(_ event: AssistantEvent) {
        let previous = status
        status = status.applying(event)
        if previous.isMuted != status.isMuted {
            session.changedMute(to: status.isMuted, at: Date())
            releaseTask?.cancel()
            holdActive = false
            updateMicrophone()
        }
        if let microphoneFailure, !status.isMuted { status = .error(microphoneFailure) }
        if status.isMuted, pendingConfirmation != nil { endConfirmation() }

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
        guard listeningMode == .holdToTalk, !status.isMuted, engineState == .ready else { return }
        releaseTask?.cancel()
        switch event {
        case .began:
            holdActive = true
            updateMicrophone() // opens the mic now; Bluetooth headsets take ~0.5 s to switch
            let id = UUID()
            holdID = id
            Task { await speech.beginHold(id) }
            send(.speechStarted)
            prefetchSnapshot()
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
            releaseTask = Task {
                await speech.cancelHold(id)
                guard !Task.isCancelled else { return }
                holdActive = false
                updateMicrophone()
            }
            snapshotTask = nil
            send(.speechEnded)
            send(.actionFinished)
        }
    }

    func start() {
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
        let chunks = microphone.chunks
        // Pump microphone audio into the engine off the main actor.
        Task.detached {
            for await chunk in chunks { await speech.process(chunk) }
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

    /// The mic runs only while unmuted and models are ready, so the orange privacy dot means
    /// Mercury is actually listening.
    private func updateMicrophone() {
        let shouldRun = !status.isMuted && engineState == .ready && (listeningMode == .alwaysOn || holdActive)
        if shouldRun && !microphone.isRunning {
            switch AVCaptureDevice.authorizationStatus(for: .audio) {
            case .authorized:
                do {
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
        microphone.stop()
        if let listeningActivity { ProcessInfo.processInfo.endActivity(listeningActivity) }
        listeningActivity = nil
        log.info("Microphone stopped")
        let stoppedHold = holdID
        Task { await speech.reset(stoppedHold: stoppedHold) }
    }

    // MARK: - Speech → action

    private func handle(_ event: SpeechEngine.Event) async {
        switch event {
        case .speechStarted:
            send(.speechStarted)
            prefetchSnapshot()
        case .speechEnded:
            gazeAtSpeechEnd = gaze.current(maxAge: 0.5)
            send(.speechEnded)
        case .failed(let message):
            log.error(message)
            send(.failed(message))
        case .simulated(let text):
            send(.speechStarted)
            prefetchSnapshot()
            gazeAtSpeechEnd = gaze.current(maxAge: 0.5)
            send(.speechEnded)
            speechEndedAt = Date()
            await perform(text)
        case .transcript(let text, let seconds, let endedAt):
            guard session.accepts(endedAt: endedAt) else { return }
            speechEndedAt = endedAt
            log.info("Recognized \(text.count) characters (ASR \(Int(seconds * 1000)) ms)")
            await perform(text)
        }
    }

    private func perform(_ heard: String) async {
        guard !heard.isEmpty else {
            send(.actionFinished) // noise, a cough, etc.
            return
        }
        if let pendingSend, Date() >= pendingSend.until { self.pendingSend = nil }
        guard let text = applyWakeWord(heard) else { return }
        if pendingConfirmation != nil, await answerConfirmation(text) { return }
        let command = CommandParser.parse(text, plugins: dictating ? [] : PluginRegistry.shared.active) { [log] phrase, ids in
            log.info("Plugin conflict on \(phrase.count) characters: \(ids[0]) (used), \(ids.dropFirst().joined(separator: ", "))")
        }
        let hadDraft = pendingSend != nil
        if let pending = pendingSend {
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
                pendingSend = pending
                show(Feedback(heard: text, result: "Say “send it” to send the draft to \(pending.to)", succeeded: false))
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
           await routeWindow(command, query: query, heard: text) { return }
        switch command {
        case .mute:
            show(Feedback(heard: text, result: "Muted", succeeded: true))
            send(.actionFinished)
            send(.toggleMute)
        case .cancel:
            await cancel(heard: text, hadDraft: hadDraft)
        case .dictate(let body, let thenStop):
            guard await execute(.type(body, pressEnter: false), heard: text) else { return }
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
            await quitApp(name, heard: text)
        case .startDictation:
            dictating = true
            dictatedSinceStart = false
            log.info("Dictation on")
            show(Feedback(heard: text, result: "Typing — say “stop typing” to finish", succeeded: true))
            send(.actionFinished)
        case .stopDictation:
            show(Feedback(heard: text, result: "Not typing", succeeded: false))
            send(.actionFinished)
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
            snapshotTask = nil
            send(.actionFinished)
        case .other:
            await performOnScreen(text)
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
                show(Feedback(heard: text, result: "No window there", succeeded: false))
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

    private func routeWindow(_ command: Command, query: String, heard text: String) async -> Bool {
        let key = WindowDirectory.appKey(query)
        if case .other = command {
            // Ordinary screen selections should not wait for a provider inventory.
            guard NSWorkspace.shared.runningApplications.contains(where: {
                guard let name = $0.localizedName else { return false }
                let candidate = WindowDirectory.appKey(name)
                return candidate == key || candidate == key + "beta"
            }) else { return false }
        }
        let windows = await WindowDirectory.all()
        var installed: [String] = []
        if windows.contains(where: { WindowDirectory.appKey($0.app) == key + "beta" }) {
            installed = await ActionExecutor.installedApps().map(\.name)
        }
        var visible: [ScreenElement] = []
        if case .other = command {
            if let snapshot = await snapshotTask?.value, Date().timeIntervalSince(snapshot.takenAt) <= 5 {
                visible = snapshot.elements
            } else {
                snapshotTask = Task { await ElementCollector.snapshot() }
                visible = await snapshotTask?.value?.elements ?? []
            }
        }
        switch WindowDirectory.route(command, query: query, windows: windows, installed: installed, visible: visible) {
        case .standard: return false
        case .ambiguous:
            snapshotTask = nil
            show(Feedback(heard: text, result: "Multiple windows match “\(query)”. Say the title or “next window”.", succeeded: false))
            send(.actionFinished)
        case .focus(let window, let allowActivation):
            snapshotTask = nil
            await openTarget(.window(window, score: 1), heard: text, focusInput: false, message: nil,
                             allowActivation: allowActivation)
        }
        return true
    }

    // MARK: - Quitting apps

    /// "Quit Discord" / "close Discord". Apps still get to ask about unsaved work (this is the
    /// normal ⌘Q quit, not a force quit). Not a running app → maybe an on-screen "close" control.
    private func quitApp(_ name: String, heard text: String) async {
        let running = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }
        let matches = running.filter { CommandParser.matchesQuitTarget(name, appName: $0.localizedName ?? "") }
        guard matches.count == 1, let app = matches.first else {
            await performOnScreen(text)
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
        if let result = try? await executor.execute(.switchToApp(name)) {
            recordLatency()
            show(Feedback(heard: text, result: result, succeeded: true))
            send(.actionFinished)
            return
        }
        send(.actionFinished)
        await openAgent(name, heard: text)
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
        guard let target = await locateAgent(name) else {
            log.info("No matching window or agent")
            show(Feedback(heard: text, result: "Couldn't find “\(name)”", succeeded: false))
            send(.actionFinished)
            return
        }
        await openTarget(target, heard: text, focusInput: focusInput, message: message)
    }

    private func openTarget(_ target: AgentTarget, heard text: String, focusInput: Bool, message: String?, allowActivation: Bool = false) async {
        var provider: WindowDirectory.Window?
        log.info(String(format: "Agent match score %.2f", target.score))
        send(.actionStarted)
        do {
            switch target {
            case .window(let window, _):
                if window.providerID != nil { provider = window }
                try await WindowDirectory.focusSelected(window, allowActivation: allowActivation)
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
            var result = "Opened \(target.name)"
            var selectedInput: AXHandle?
            if focusInput || message != nil {
                guard let input = await focusTextInput(pid: target.pid) else {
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
                _ = try await executor.execute(.type(message, pressEnter: false))
                switch await delivery.deliver(original: original, provider: provider, message: message) {
                case .sent:
                    log.info("Sent message (\(message.count) characters)")
                    result = "Sent to \(target.name)"
                case .awaitingConfirmation:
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
            log.error("Opening \(target.name) failed: \(error.localizedDescription)")
            show(Feedback(heard: text, result: error.localizedDescription, succeeded: false))
            send(.failed(error.localizedDescription))
        }
    }

    /// Focuses the app's text box: AXFocused first, a click on it if the app ignores that.
    private func focusTextInput(pid: pid_t) async -> AXHandle? {
        guard let input = await ElementCollector.textInput(pid: pid) else { return nil }
        if input.focused { return input.handle }
        let status = await Task.detached { AXUIElementSetAttributeValue(input.handle.element, kAXFocusedAttribute as CFString, kCFBooleanTrue) }.value
        try? await Task.sleep(for: .milliseconds(80))
        let nowFocused = await Task.detached { Accessibility.attribute(input.handle.element, kAXFocusedAttribute) as Bool? ?? false }.value
        if status == .success && nowFocused { return input.handle }
        let element = ScreenElement(id: 0, role: "AXTextArea", label: "text box", frame: input.frame)
        guard (try? await executor.press(element, handle: input.handle)) != nil else { return nil }
        let focused = await Task.detached { Accessibility.attribute(input.handle.element, kAXFocusedAttribute) as Bool? ?? false }.value
        return focused ? input.handle : nil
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
            guard await execute(.pressKey(.enter), heard: text) else { return }
            dictatedSinceStart = false
            show(Feedback(heard: text, result: "Sent", succeeded: true))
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

    private func prefetchSnapshot() {
        let appNames = NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular }
            .compactMap(\.localizedName)
        let speech = speech
        guard AXIsProcessTrusted() else {
            Task { await speech.prepareVocabulary(Self.vocabulary(appNames: appNames, labels: [])) }
            return
        }
        let task = Task.detached { await ElementCollector.snapshot() }
        snapshotTask = task
        // Once the window is read, bias the transcript toward what's on screen.
        Task.detached {
            let labels = await task.value?.elements.map(\.label) ?? []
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

    private func performOnScreen(_ text: String) async {
        if CommandParser.normalizedWords(text).count > Self.maxTargetWords {
            log.info("Ignored: too long to be a command (\(CommandParser.normalizedWords(text).count) words)")
            snapshotTask = nil
            send(.actionFinished)
            return
        }
        guard AXIsProcessTrusted() else {
            show(Feedback(heard: text, result: "Needs Accessibility permission", succeeded: false))
            send(.failed("Needs Accessibility permission"))
            return
        }
        let prefetch = snapshotTask
        snapshotTask = nil
        var snapshot = await prefetch?.value
        if snapshot == nil || Date().timeIntervalSince(snapshot!.takenAt) > 5 {
            snapshot = await ElementCollector.snapshot()
        }
        guard let snapshot else {
            show(Feedback(heard: text, result: "Can't read this window", succeeded: false))
            send(.actionFinished)
            return
        }
        let elements = snapshot.elements
        let resolveStarted = Date()
        let windowFrame = snapshot.windowFrame
        let candidates = await Task.detached { ElementResolver.resolve(text, in: elements, window: windowFrame) }.value
        log.info("Read \(elements.count) elements from \(snapshot.appName) in \(Int(snapshot.duration * 1000)) ms; matched in \(Int(Date().timeIntervalSince(resolveStarted) * 1000)) ms")
        for candidate in candidates.prefix(3) {
            let anchor = candidate.anchor.map { " near “\($0.label)”" } ?? ""
            log.info(String(format: "  %.2f %@ “%@”%@", candidate.score, candidate.element.role, candidate.element.label, anchor))
        }

        if candidates.isEmpty, let name = Self.navigationTarget(text) {
            await openAgentOrApp(name, heard: text)
            return
        }
        guard let target = await chooseTarget(text, candidates: candidates, snapshot: snapshot) else { return }
        await act(on: target, handle: snapshot.handles[target.id], heard: text)
    }

    /// Clicks the element, or asks first if it looks risky.
    private func act(on target: ScreenElement, handle: AXHandle?, heard text: String) async {
        if confirmRiskyClicks, let risk = RiskPolicy.risk(label: target.label, role: target.role) {
            askToConfirm(target, risk: risk, heard: text) { [weak self] in
                await self?.press(target, handle: handle, heard: text, confirmed: true)
            }
            return
        }
        await press(target, handle: handle, heard: text)
    }

    private func press(_ target: ScreenElement, handle: AXHandle?, heard text: String, confirmed: Bool = false) async {
        send(.actionStarted)
        flashHighlight(target.frame)
        try? await Task.sleep(for: .milliseconds(150)) // let the outline register before the page changes
        let actionStarted = Date()
        do {
            let result = try await executor.press(target, handle: handle, confirmed: confirmed)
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

    // MARK: - Safety

    /// Outlines the control and waits up to 8 s for "yes" (or "no").
    private func askToConfirm(_ target: ScreenElement, risk: String, heard text: String, run: @escaping @MainActor () async -> Void) {
        endConfirmation()
        log.info("Risky (“\(risk)”): asking before pressing \(target.role) “\(target.label)”")
        highlightTask?.cancel()
        highlight = target.frame
        let label = target.label.count > 40 ? String(target.label.prefix(40)) + "…" : target.label
        pendingConfirmation = PendingConfirmation(label: label, heard: text, run: run)
        let prefix = requireWakeWord && listeningMode == .alwaysOn ? "Mercury, " : ""
        confirmationPrompt = "Click “\(label)”? Say “\(prefix)yes” or “\(prefix)no”."
        confirmationTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(8))
            guard !Task.isCancelled, let self, let pending = self.pendingConfirmation else { return }
            self.log.info("No answer; didn't press “\(pending.label)”")
            self.endConfirmation()
            self.show(Feedback(heard: pending.heard, result: "Didn't click “\(pending.label)” (no answer)", succeeded: false))
        }
        recordLatency()
        send(.actionFinished)
    }

    private func endConfirmation() {
        pendingConfirmation = nil
        confirmationPrompt = nil
        confirmationTask?.cancel()
        highlight = nil
    }

    /// Handles the reply to a pending confirmation. Returns false when the utterance is
    /// something else, to be run as a normal command (which drops the confirmation).
    private func answerConfirmation(_ text: String) async -> Bool {
        guard let pending = pendingConfirmation else { return false }
        let decision = ConfirmationGate.decide(text, deadline: pending.deadline,
                                               isUnrecognized: CommandParser.parse(text, plugins: PluginRegistry.shared.active) == .other(text))
        switch decision {
        case .ignoreReply:
            endConfirmation()
            send(.actionFinished)
            return true
        case .accept:
            log.info("Confirmed: pressing “\(pending.label)”")
            endConfirmation()
            await pending.run()
            return true
        case .decline:
            log.info("Declined: not pressing “\(pending.label)”")
            endConfirmation()
            show(Feedback(heard: text, result: "Cancelled — didn't click “\(pending.label)”", succeeded: true))
            send(.actionFinished)
            return true
        case .wait:
            send(.actionFinished)
            return true
        case .dismiss, .continueCommand:
            log.info("Dropped pending click for a new command")
            endConfirmation()
            return false
        }
    }

    /// With the wake word required (always-on only), returns the command after "Mercury", or
    /// nil if the utterance wasn't addressed to Mercury (or was just "Mercury").
    private func applyWakeWord(_ text: String) -> String? {
        guard requireWakeWord, listeningMode == .alwaysOn, !dictating else { return text }
        if pendingConfirmation == nil, WakeWord.permitsDraftReply(text, until: pendingSend?.until, now: Date()) { return text }
        switch WakeWord.match(text) {
        case .command(let rest):
            wakeArmedUntil = nil
            return rest
        case .alone:
            wakeArmedUntil = Date().addingTimeInterval(6)
            log.info("Wake word: listening for a command")
            show(Feedback(heard: text, result: "Go ahead…", succeeded: true))
            snapshotTask = nil
            send(.actionFinished)
            return nil
        case .absent:
            if let until = wakeArmedUntil, Date() < until {
                wakeArmedUntil = nil
                return text
            }
            snapshotTask = nil
            send(.actionFinished)
            return nil
        }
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
            await press(button, handle: snapshot.handles[button.id], heard: text)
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
        let prefetch = snapshotTask
        snapshotTask = nil
        var snapshot = await prefetch?.value
        if snapshot == nil { snapshot = await ElementCollector.snapshot() }
        guard let snapshot, let target = Arbiter.elementAtGaze(snapshot.elements, gaze: gazePoint) else {
            log.info("Gaze click: nothing clickable near \(gazePoint.point) (radius \(Int(gazePoint.radius)))")
            show(Feedback(heard: text, result: "Nothing clickable where you're looking", succeeded: false))
            send(.actionFinished)
            return
        }
        log.info("Gaze click: \(target.role) “\(target.label)” near \(gazePoint.point)")
        await act(on: target, handle: snapshot.handles[target.id], heard: text)
    }

    /// The matcher's pick when it's clear; otherwise Cua S1 breaks the tie (if installed and
    /// ready), falling back to the matcher if S1 is slow or fails. Nil means "don't act".
    private func chooseTarget(_ text: String, candidates: [Resolution], snapshot: ScreenSnapshot) async -> ScreenElement? {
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
            return best.element
        case .ambiguous(let contenders):
            let matcherPick = contenders[0].element
            guard s1.state == .ready, s1.mode != .off else {
                log.info("Ambiguous; S1 \(s1.state)/\(s1.mode), using matcher's pick “\(matcherPick.label)”")
                return matcherPick
            }
            let request = Arbiter.request(goal: text, app: snapshot.appName, contenders: contenders, screen: snapshot.elements)
            if s1.mode == .shadow {
                shadowCheck(request, contenders: contenders, matcherPick: matcherPick)
                return matcherPick
            }
            let started = Date()
            do {
                let (probabilities, modelMs) = try await s1.choose(request)
                let total = Int(Date().timeIntervalSince(started) * 1000)
                switch Arbiter.choice(from: probabilities) {
                case .element(let id, let p):
                    guard let pick = contenders.first(where: { $0.element.id == id })?.element else { return matcherPick }
                    let agreement = pick.id == matcherPick.id ? "agrees with matcher" : "matcher had “\(matcherPick.label)”"
                    log.info(String(format: "S1 picked “%@” (p %.2f, %d ms model / %d ms total); %@", pick.label, p, modelMs, total, agreement))
                    return pick
                case .unsure:
                    log.info("S1 unsure (\(Self.summarize(probabilities)); \(total) ms); using matcher's pick “\(matcherPick.label)”")
                    return matcherPick
                case .abstain:
                    let summary = probabilities.sorted { $0.value > $1.value }.prefix(3)
                        .map { String(format: "%@ %.2f", $0.key, $0.value) }.joined(separator: ", ")
                    log.info("S1 abstained (\(summary); \(total) ms); matcher had “\(matcherPick.label)”")
                    show(Feedback(heard: text, result: "Not sure which one you mean", succeeded: false))
                    send(.actionFinished)
                    return nil
                }
            } catch {
                log.error("S1 failed (\(error.localizedDescription)); using matcher's pick")
                return matcherPick
            }
        }
    }

    /// Shadow mode: act now, ask S1 afterwards, and log whether it would have chosen differently.
    private func shadowCheck(_ request: Arbiter.Request, contenders: [Resolution], matcherPick: ScreenElement) {
        Task { [s1, log] in
            guard let (probabilities, ms) = try? await s1.choose(request, timeout: 10) else { return }
            let verdict: String
            switch Arbiter.choice(from: probabilities) {
            case .element(let id, let p):
                let label = contenders.first { $0.element.id == id }?.element.label ?? "?"
                verdict = id == matcherPick.id
                    ? String(format: "agrees (p %.2f)", p)
                    : String(format: "DISAGREES: would pick “%@” (p %.2f)", label, p)
            case .abstain: verdict = "DISAGREES: would not act"
            case .unsure: verdict = "unsure (\(Self.summarize(probabilities)))"
            }
            log.info("S1 shadow: \(verdict) (\(ms) ms)")
        }
    }

    private static func summarize(_ probabilities: [String: Double]) -> String {
        probabilities.sorted { $0.value > $1.value }.prefix(3)
            .map { String(format: "%@ %.2f", $0.key, $0.value) }.joined(separator: ", ")
    }

    private func flashHighlight(_ frame: CGRect) {
        highlight = frame
        highlightTask?.cancel()
        highlightTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(700))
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

    private func show(_ feedback: Feedback, for duration: Duration = .seconds(2.5)) {
        self.feedback = feedback
        history.insert(HistoryEntry(date: Date(), heard: feedback.heard, result: feedback.result, succeeded: feedback.succeeded), at: 0)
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
        if let target = await chooseTarget(text, candidates: candidates, snapshot: snapshot) {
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
        // A pending draft must not fall through to global keyboard input.
        switch command {
        case .pressKey(.enter), .type(_, pressEnter: true): return .clarify
        default: break
        }
        if ["send", "send that", "send this", "send now", "yes send"].contains(words) { return .clarify }
        guard WakeWord.draftSendReplies.contains(words) else { return .other }
        return await sendIfValid() ? .send : .focusChanged
    }
}
