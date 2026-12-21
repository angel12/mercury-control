import FluidAudio
import MercuryCore
import Foundation
import Synchronization

/// Voice detection + Parakeet transcription. Feed it microphone chunks with `process(_:)`;
/// it emits start/end events and one transcript per utterance on `events`.
actor SpeechEngine {
    enum Event: Sendable {
        case simulated(String)
        case speechStarted(UUID)
        case discarded(UUID)
        case partial(String, utterance: UUID)
        case speechEnded(UUID, InviteeField?)
        /// `seconds` is the time spent transcribing; `speechEndedAt` is when the detector
        /// decided the utterance was over (stamped here, not when the event is handled).
        case transcript(String, seconds: TimeInterval, speechEndedAt: Date, utterance: UUID, spokenAt: ContinuousClock.Instant, speaker: WakeSession.Speaker)
        case failed(String, utterance: UUID)
    }

    nonisolated let events: AsyncStream<Event>
    private let continuation: AsyncStream<Event>.Continuation
    private let log = Log("speech")

    nonisolated let inviteeAccess = Mutex<InviteeField.Access>(.disabled)

    private var vad: VadManager?
    private var asr: AsrManager?
    private var vadState: VadStreamState?

    /// Ends an utterance after ~0.5 s of silence (the default 0.75 s feels sluggish for commands).
    private let segmentation = VadSegmentationConfig(minSilenceDuration: 0.45, maxSpeechDuration: 14)
    /// Chunks kept from before the detector fires, so the first syllable isn't clipped.
    private let preRollChunks = 2
    private var preRoll: [(samples: [Float], start: ContinuousClock.Instant)] = []
    private var utterance: [Float] = []
    private var speaking = false
    private var utteranceID = UUID()
    private var partialID: UUID?
    private(set) var partialTask: Task<Void, Never>?
    private var speculation = false

    func setSpeculation(_ enabled: Bool) {
        speculation = enabled
        if !enabled { partialTask?.cancel() }
    }

    // At most one short prefix per utterance. Share the existing ASR queue:
    // never overlap decoder calls, consume a boost session, or run speaker checks.
    private func preparePartial() {
        guard speculation, partialTask == nil, partialID != utteranceID,
              utterance.count >= 20_480, utterance.count <= 32_000,
              recognizer != nil || asr != nil else { return }
        let samples = utterance
        let id = utteranceID
        partialID = id
        let previous = previousRecognition
        let task = Task(priority: .utility) {
            defer { partialTask = nil }
            await previous?.value
            guard speaking || currentHold != nil, utteranceID == id, !Task.isCancelled else { return }
            do {
                let text: String
                if let recognizer { text = try await recognizer(samples) }
                else { text = try await transcribe(samples, boosting: false) }
                guard !Task.isCancelled, speculation, utteranceID == id, !text.isEmpty else { return }
                continuation.yield(.partial(text, utterance: id))
            } catch { /* Optional preparation cannot fail the final transcription. */ }
        }
        partialTask = task
        previousRecognition = task
    }

    private var speechStart: ContinuousClock.Instant?

    /// `--debug-audio`: log input level and speech probability about once a second.
    private let debugAudio = CommandLine.arguments.contains("--debug-audio")
    private var debugChunks = 0
    private var debugPeak: Float = 0
    private var debugMaxProbability: Float = 0

    private let recognizer: (@Sendable ([Float]) async throws -> String)?
    typealias SpeakerCheck = @Sendable ([Float], UUID, String) async -> WakeSession.Speaker
    private var speakerCheck: SpeakerCheck?
    func setSpeakerCheck(_ check: @escaping SpeakerCheck) { speakerCheck = check }
    private var previousRecognition: Task<Void, Never>?

    init(speculation: Bool = false, recognizer: (@Sendable ([Float]) async throws -> String)? = nil) {
        self.speculation = speculation
        self.recognizer = recognizer
        (events, continuation) = AsyncStream.makeStream()
    }

    func enqueueSimulation(_ text: String) {
        let previous = previousRecognition
        previousRecognition = Task {
            await previous?.value
            continuation.yield(.simulated(text))
        }
    }

    var isLoaded: Bool { vad != nil && asr != nil }

    /// Parakeet Ultra: moondream's post-training of v3 — same size and speed, lower WER.
    private let asrVersion: AsrModelVersion = .ultra

    /// Downloads (first run only, ~600 MB) and loads the models. Vocabulary boosting, when
    /// enabled, is optional: if its model fails to load, transcription carries on without it.
    func load() async throws {
        guard !isLoaded else { return }
        let started = Date()
        log.info("Loading speech models…")
        let vad = try await VadManager()
        let models = try await AsrModels.downloadAndLoad(version: asrVersion)
        let asr = AsrManager(config: .default)
        try await asr.loadModels(models)
        self.vad = vad
        self.asr = asr
        vadState = await vad.makeStreamState()
        log.info("Speech models ready in \(String(format: "%.1f", Date().timeIntervalSince(started)))s (\(asrVersion))")

        if boostingEnabled {
            let boostStarted = Date()
            do {
                let ctc = try await CtcModels.downloadAndLoad(variant: .ctc110m)
                ctcTokenizer = try await CtcTokenizer.load(from: CtcModels.defaultCacheDirectory(for: .ctc110m))
                ctcModels = ctc
                log.info("Vocabulary boosting ready in \(String(format: "%.1f", Date().timeIntervalSince(boostStarted)))s")
            } catch {
                log.error("Vocabulary boosting unavailable: \(error)")
            }
        }
    }

    // MARK: - Vocabulary boosting

    /// Off by default (`--boost` turns it on). Measured on the demo clips with Parakeet Ultra:
    /// it fixed 1 of 5 ("Manuel New" → "Neuer", which element matching already tolerates),
    /// damaged 3 by swallowing neighbouring words ("Follow Vision IA" → "Vision IA"), and added
    /// 250–400 ms to every command.
    private let boostingEnabled = CommandLine.arguments.contains("--boost")
    private var ctcModels: CtcModels?
    private var ctcTokenizer: CtcTokenizer?
    private var tokenCache: [String: [Int]] = [:]
    /// Built while the user is still talking; awaited when the utterance ends.
    private var boostingSession: Task<VocabularyBoostingSession?, Never>?

    /// Sets the terms the next transcript is checked against: app names and the short labels on
    /// screen, so "cloud" can become "Claude" and "Vmeyer" can become "Wehmeyer".
    func prepareVocabulary(_ terms: [String]) {
        guard let ctcModels, let ctcTokenizer else { return }
        var vocabularyTerms: [CustomVocabularyTerm] = []
        for term in terms {
            let tokens = tokenCache[term] ?? ctcTokenizer.encode(term)
            tokenCache[term] = tokens
            guard !tokens.isEmpty else { continue }
            vocabularyTerms.append(CustomVocabularyTerm(text: term, ctcTokenIds: tokens))
        }
        if tokenCache.count > 5000 { tokenCache.removeAll() }
        let vocabulary = CustomVocabularyContext(terms: vocabularyTerms)
        let log = log
        boostingSession = Task {
            let started = Date()
            do {
                let session = try await VocabularyBoostingSession(vocabulary: vocabulary, ctcModels: ctcModels)
                log.info("Vocabulary of \(vocabularyTerms.count) terms ready in \(Int(Date().timeIntervalSince(started) * 1000)) ms")
                return session
            } catch {
                log.error("Vocabulary session failed: \(error)")
                return nil
            }
        }
    }

    /// Returns the rescored text, or the original when nothing applies.
    private func boost(_ text: String, timings: [TokenTiming]?, samples: [Float]) async -> String {
        guard let task = boostingSession else { return text }
        boostingSession = nil
        guard let session = await task.value, let timings, !timings.isEmpty else { return text }
        let started = Date()
        guard let output = await session.rescore(text: text, tokenTimings: timings, audioSamples: samples) else {
            log.info("Boost: no change (\(Int(Date().timeIntervalSince(started) * 1000)) ms)")
            return text
        }
        log.info("Vocabulary rescoring took \(Int(Date().timeIntervalSince(started) * 1000)) ms")
        return output.wasModified ? Self.rescoredTranscript(raw: text, candidate: output.text) : text
    }

    // Recognizer variants only suppress command fallback. They never authorize a key.
    nonisolated static func containsApproval(_ words: [String]) -> Bool {
        words.contains { $0.hasPrefix("approv") || $0 == "approof" } ||
            zip(words, words.dropFirst()).contains { $0 == "a" && $1 == "proof" }
    }

    // A visible label may be a vocabulary suggestion. It must never supply an
    // approval phrase, invent an interruption or replace a spoken stop command.
    nonisolated static func rescoredTranscript(raw: String, candidate: String) -> String {
        for text in [raw, candidate] {
            let words = CommandParser.normalizedWords(text)
            let taskControl = zip(words, words.dropFirst()).contains {
                ($0 == "task" && ["draft", "simulate", "show", "open"].contains($1)) ||
                    ($1 == "task" && ["stop", "cancel", "pause", "resume"].contains($0))
            }
            if containsApproval(words) || taskControl { return raw }
            let body = if case .command(let command) = WakeWord.match(text) { command } else { text }
            let phrase = CommandParser.normalizedWords(body).joined(separator: " ")
            if phrase == "fill invitee" || CalendarToolbar.ViewMode.correction(phrase) != nil || CalendarDraft.Correction(phrase) != nil {
                return raw
            }
            switch CommandParser.parse(body, plugins: []) {
            case .cancel, .mute: return raw
            default: break
            }
        }
        return candidate
    }

    /// Drops any half-heard utterance, e.g. when muting.
    func reset(stoppedHold: UUID, cutoff: ContinuousClock.Instant = .now) async {
        if let captureCutoff, cutoff <= captureCutoff { return }
        guard currentHold == nil || currentHold == stoppedHold else { return }
        discardCapture()
        captureCutoff = cutoff
        preRoll = []
        vadState = nil
        if let vad {
            let fresh = await vad.makeStreamState()
            if captureCutoff == cutoff { vadState = fresh }
        }
    }

    // MARK: - Hold to talk

    /// In hold-to-talk mode the voice detector is bypassed: the key decides when speech
    /// starts and ends, so pauses mid-sentence and background noise don't matter.
    private var holdMode = false
    private var currentHold: UUID?
    private var captureCutoff: ContinuousClock.Instant?

    func setHoldMode(_ on: Bool) {
        discardCapture()
        holdMode = on
    }

    private func discardCapture() {
        // A queued speechStarted can arrive after the app cleared its pending IDs.
        if speaking || currentHold != nil { continuation.yield(.discarded(utteranceID)) }
        partialTask?.cancel()
        speechStart = nil
        currentHold = nil
        speaking = false
        utterance = []
    }

    func beginHold(_ id: UUID, at pressedAt: ContinuousClock.Instant = .now) async {
        guard holdMode else { return }
        let interrupted = currentHold != nil
        let previous = utterance
        let previousStart = speechStart
        let previousID = utteranceID
        partialTask?.cancel()
        utteranceID = id
        currentHold = id
        // Include buffered audio and keep the previous hold's own timestamp on rapid repress.
        speechStart = interrupted ? pressedAt : min(pressedAt, preRoll.first?.start ?? pressedAt)
        utterance = interrupted ? [] : preRoll.flatMap { $0.samples }
        preRoll = []
        if interrupted, let previousStart { await recognize(previous, spokenAt: previousStart, id: previousID) }
    }

    func endHold(_ id: UUID) async {
        guard holdMode, currentHold == id else { return }
        currentHold = nil
        await finishUtterance()
    }

    func cancelHold(_ id: UUID) {
        guard currentHold == id else { return }
        partialTask?.cancel()
        currentHold = nil
        utterance = []
    }

    func process(_ chunk: [Float], capturedAt: ContinuousClock.Instant = .now) async {
        // The stream may still contain buffered chunks from a stopped tap.
        guard captureCutoff.map({ capturedAt >= $0 }) ?? true else { return }
        if holdMode {
            if let currentHold {
                speechStart = min(speechStart ?? capturedAt, capturedAt)
                utterance.append(contentsOf: chunk)
                preparePartial()
                if utterance.count > 30 * VadManager.sampleRate { await endHold(currentHold) } // held far too long
                return
            }
            preRoll.append((chunk, capturedAt))
            if preRoll.count > preRollChunks { preRoll.removeFirst() }
            return
        }
        guard let vad, let state = vadState else { return }
        let result: VadStreamResult
        do {
            result = try await vad.processStreamingChunk(chunk, state: state, config: segmentation, returnSeconds: true)
        } catch {
            guard captureCutoff.map({ capturedAt >= $0 }) ?? true else { return }
            continuation.yield(.failed("Voice detection: \(error.localizedDescription)", utterance: utteranceID))
            return
        }
        guard captureCutoff.map({ capturedAt >= $0 }) ?? true else { return }
        vadState = result.state
        if debugAudio { traceLevels(chunk, probability: result.probability) }

        if speaking { utterance.append(contentsOf: chunk) }

        switch result.event?.kind {
        case .speechStart where !speaking:
            speaking = true
            // VAD can place the onset before the chunk that triggered detection.
            let onset = result.event?.sampleIndex ?? state.processedSamples
            let lead = max(0, state.processedSamples - onset)
            speechStart = capturedAt - .seconds(Double(lead) / Double(VadManager.sampleRate))
            utterance = preRoll.flatMap { $0.samples } + chunk
            utteranceID = UUID()
            continuation.yield(.speechStarted(utteranceID))
        case .speechEnd where speaking:
            await finishUtterance()
        default:
            if speaking { preparePartial() }
            // Safety cap in case the detector never reports an end (e.g. constant background talk).
            if speaking, utterance.count > 15 * VadManager.sampleRate {
                await finishUtterance()
                let fresh = await vad.makeStreamState()
                guard captureCutoff.map({ capturedAt >= $0 }) ?? true else { return }
                vadState = fresh
            }
        }

        guard captureCutoff.map({ capturedAt >= $0 }) ?? true else { return }
        preRoll.append((chunk, capturedAt))
        if preRoll.count > preRollChunks { preRoll.removeFirst() }
    }

    /// Parakeet, then vocabulary boosting if a session was prepared for this utterance.
    func transcribe(_ input: [Float], boosting: Bool = true) async throws -> String {
        guard let asr else { return "" }
        var samples = input
        // Parakeet wants at least ~1 s of audio; pad very short commands with silence.
        if samples.count < VadManager.sampleRate {
            samples.append(contentsOf: [Float](repeating: 0, count: VadManager.sampleRate - samples.count))
        }
        var decoderState = TdtDecoderState.make(decoderLayers: await asr.decoderLayerCount)
        let result = try await asr.transcribe(samples, decoderState: &decoderState)
        let raw = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard boosting else { return raw }
        let text = await boost(raw, timings: result.tokenTimings, samples: samples)
        return text
    }

    private func traceLevels(_ chunk: [Float], probability: Float) {
        debugChunks += 1
        debugPeak = max(debugPeak, chunk.map(abs).max() ?? 0)
        debugMaxProbability = max(debugMaxProbability, probability)
        guard debugChunks % 4 == 0 else { return }
        log.info(String(format: "audio peak %.3f, speech p %.2f", debugPeak, debugMaxProbability))
        debugPeak = 0
        debugMaxProbability = 0
    }

    private func finishUtterance() async {
        speaking = false
        let samples = utterance
        utterance = []
        guard let onset = speechStart else { return }
        speechStart = nil
        partialTask?.cancel()
        await recognize(samples, spokenAt: onset, id: utteranceID)
    }

    private func recognize(_ samples: [Float], spokenAt: ContinuousClock.Instant, id utteranceID: UUID) async {
        let endedAt = Date()
        // Bind focus before queueing. The consumer may still be routing an earlier command.
        let field = InviteeField.capture(inviteeAccess.withLock { $0 })
        continuation.yield(.speechEnded(utteranceID, field))
        guard !samples.isEmpty, asr != nil || recognizer != nil else {
            // Even a hold released before the first audio buffer needs a terminal event.
            continuation.yield(.transcript("", seconds: 0, speechEndedAt: endedAt, utterance: utteranceID,
                                           spokenAt: spokenAt, speaker: .unchecked))
            return
        }

        let previous = previousRecognition
        let task = Task {
            await previous?.value
            let started = Date()
            do {
                let text: String
                if let recognizer { text = try await recognizer(samples) }
                else { text = try await transcribe(samples) }
                let speaker = await speakerCheck?(samples, utteranceID, text) ?? .unchecked
                continuation.yield(.transcript(text, seconds: Date().timeIntervalSince(started), speechEndedAt: endedAt, utterance: utteranceID, spokenAt: spokenAt, speaker: speaker))
            } catch {
                continuation.yield(.failed("Transcription: \(error.localizedDescription)", utterance: utteranceID))
            }
        }
        previousRecognition = task
        await task.value
    }
}
