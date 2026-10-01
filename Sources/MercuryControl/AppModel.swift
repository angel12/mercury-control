import ApplicationServices
import AVFoundation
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
        default:
            send(.actionStarted)
            let actionStarted = Date()
            do {
                let result = try await executor.execute(command)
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
        guard AXIsProcessTrusted() else { return }
        snapshotTask = Task.detached { await ElementCollector.snapshot() }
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

        guard let best = candidates.first else {
            show(Feedback(heard: text, result: "Couldn't find that on screen", succeeded: false))
            send(.actionFinished)
            return
        }
        send(.actionStarted)
        flashHighlight(best.element.frame)
        try? await Task.sleep(for: .milliseconds(150)) // let the outline register before the page changes
        let actionStarted = Date()
        do {
            let result = try await executor.press(best.element, handle: snapshot.handles[best.element.id])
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
        if let best = candidates.first { flashHighlight(best.element.frame) }
        if CommandLine.arguments.contains("--dump") {
            for element in elements {
                log.info("  · \(element.role) “\(element.label)” \(NSStringFromRect(element.frame))")
            }
        }
    }

    /// Runs a typed phrase through the same path as speech.
    func simulateTranscript(_ text: String) {
        Task {
            send(.speechStarted)
            prefetchSnapshot()
            send(.speechEnded)
            speechEndedAt = Date()
            await perform(text)
        }
    }
}
