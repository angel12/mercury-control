import AppKit
import ApplicationServices
import AVFoundation
import FluidAudio
import Foundation
import MercuryCore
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

    private(set) var status: AssistantStatus = .listening
    private(set) var engineState: EngineState = .loading
    private(set) var feedback: Feedback?
    /// The element about to be acted on, outlined by the overlay (global top-left coordinates).
    private(set) var highlight: CGRect?
    /// End of speech → action done, for the most recent command.
    private(set) var lastLatency: TimeInterval?
    let permissions = PermissionsModel()
    let s1 = S1Service()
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

    func send(_ event: AssistantEvent) {
        let previous = status
        status = status.applying(event)
        if previous.isMuted != status.isMuted { updateMicrophone() }

        recoveryTask?.cancel()
        if case .error = status {
            recoveryTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(3))
                guard !Task.isCancelled else { return }
                self?.send(.recovered)
            }
        }
    }

    // MARK: - Startup

    func start() {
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
        let shouldRun = !status.isMuted && engineState == .ready
        if shouldRun && !microphone.isRunning {
            switch AVCaptureDevice.authorizationStatus(for: .audio) {
            case .authorized:
                do {
                    try microphone.start()
                    listeningActivity = ProcessInfo.processInfo.beginActivity(
                        options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
                        reason: "Listening for voice commands"
                    )
                    log.info("Microphone started")
                } catch {
                    send(.failed("Microphone: \(error.localizedDescription)"))
                }
            case .notDetermined:
                AVCaptureDevice.requestAccess(for: .audio) { [weak self] _ in
                    Task { @MainActor [weak self] in
                        self?.permissions.refresh()
                        self?.updateMicrophone()
                    }
                }
            default:
                send(.failed("Needs Microphone permission"))
            }
        } else if !shouldRun && microphone.isRunning {
            microphone.stop()
            if let listeningActivity { ProcessInfo.processInfo.endActivity(listeningActivity) }
            listeningActivity = nil
            log.info("Microphone stopped")
            Task { await speech.reset() }
        }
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
        case .transcript(let text, let seconds, let endedAt):
            speechEndedAt = endedAt
            log.info("Heard “\(text)” (ASR \(Int(seconds * 1000)) ms)")
            await perform(text)
        }
    }

    private func perform(_ text: String) async {
        guard !text.isEmpty else {
            send(.actionFinished) // noise, a cough, etc.
            return
        }
        let command = CommandParser.parse(text)
        log.info("Command: \(command)")
        switch command {
        case .mute:
            show(Feedback(heard: text, result: "Muted", succeeded: true))
            send(.actionFinished)
            send(.toggleMute)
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
                log.info("Action took \(Int(Date().timeIntervalSince(actionStarted) * 1000)) ms: \(result)")
                recordLatency()
                show(Feedback(heard: text, result: result, succeeded: true))
                send(.actionFinished)
            } catch {
                log.error("Action failed: \(error.localizedDescription)")
                show(Feedback(heard: text, result: error.localizedDescription, succeeded: false))
                send(.failed(error.localizedDescription))
            }
        }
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

    private func performOnScreen(_ text: String) async {
        guard AXIsProcessTrusted() else {
            show(Feedback(heard: text, result: "Needs Accessibility permission", succeeded: false))
            send(.failed("Needs Accessibility permission"))
            return
        }
        var snapshot = await snapshotTask?.value
        snapshotTask = nil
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
        let candidates = await Task.detached { ElementResolver.resolve(text, in: elements) }.value
        log.info("Read \(elements.count) elements from \(snapshot.appName) in \(Int(snapshot.duration * 1000)) ms; matched in \(Int(Date().timeIntervalSince(resolveStarted) * 1000)) ms")
        for candidate in candidates.prefix(3) {
            let anchor = candidate.anchor.map { " near “\($0.label)”" } ?? ""
            log.info(String(format: "  %.2f %@ “%@”%@", candidate.score, candidate.element.role, candidate.element.label, anchor))
        }

        guard let target = await chooseTarget(text, candidates: candidates, snapshot: snapshot) else { return }
        send(.actionStarted)
        flashHighlight(target.frame)
        try? await Task.sleep(for: .milliseconds(150)) // let the outline register before the page changes
        let actionStarted = Date()
        do {
            let result = try await executor.press(target, handle: snapshot.handles[target.id])
            log.info("Action took \(Int(Date().timeIntervalSince(actionStarted) * 1000)) ms: \(result)")
            recordLatency()
            show(Feedback(heard: text, result: result, succeeded: true))
            send(.actionFinished)
        } catch {
            log.error("Action failed: \(error.localizedDescription)")
            show(Feedback(heard: text, result: error.localizedDescription, succeeded: false))
            send(.failed(error.localizedDescription))
        }
    }

    /// The matcher's pick when it's clear; otherwise Cua S1 breaks the tie (if installed and
    /// ready), falling back to the matcher if S1 is slow or fails. Nil means "don't act".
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
        var snapshot = await snapshotTask?.value
        snapshotTask = nil
        if snapshot == nil { snapshot = await ElementCollector.snapshot() }
        guard let snapshot, let target = Arbiter.elementAtGaze(snapshot.elements, gaze: gazePoint) else {
            log.info("Gaze click: nothing clickable near \(gazePoint.point) (radius \(Int(gazePoint.radius)))")
            show(Feedback(heard: text, result: "Nothing clickable where you're looking", succeeded: false))
            send(.actionFinished)
            return
        }
        log.info("Gaze click: \(target.role) “\(target.label)” near \(gazePoint.point)")
        send(.actionStarted)
        flashHighlight(target.frame)
        try? await Task.sleep(for: .milliseconds(150))
        do {
            let result = try await executor.press(target, handle: snapshot.handles[target.id])
            recordLatency()
            show(Feedback(heard: text, result: result, succeeded: true))
            send(.actionFinished)
        } catch {
            show(Feedback(heard: text, result: error.localizedDescription, succeeded: false))
            send(.failed(error.localizedDescription))
        }
    }

    private func chooseTarget(_ text: String, candidates: [Resolution], snapshot: ScreenSnapshot) async -> ScreenElement? {
        let gazePoint = gazeAtSpeechEnd
        let verdict = Arbiter.judge(candidates, gaze: gazePoint)
        if gazePoint != nil, case .confident(let pick) = verdict, Arbiter.judge(candidates) != verdict {
            log.info("Gaze settled it: “\(pick.element.label)”")
        }
        switch verdict {
        case .none:
            log.info("No on-screen match for “\(text)”")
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
            log.info("S1 shadow for “\(request.goal)”: matcher “\(matcherPick.label)”; S1 \(verdict); \(ms) ms")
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

    private func show(_ feedback: Feedback) {
        self.feedback = feedback
        feedbackTask?.cancel()
        feedbackTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2.5))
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
        let elements = snapshot.elements
        let started = Date()
        let candidates = await Task.detached { ElementResolver.resolve(text, in: elements) }.value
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
        Task {
            send(.speechStarted)
            prefetchSnapshot()
            gazeAtSpeechEnd = gaze.current(maxAge: 0.5)
            send(.speechEnded)
            speechEndedAt = Date()
            await perform(text)
        }
    }
}
