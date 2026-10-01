import FluidAudio
import Foundation

/// Voice detection + Parakeet transcription. Feed it microphone chunks with `process(_:)`;
/// it emits start/end events and one transcript per utterance on `events`.
actor SpeechEngine {
    enum Event: Sendable {
        case speechStarted
        case speechEnded
        /// `seconds` is the time spent transcribing; `speechEndedAt` is when the detector
        /// decided the utterance was over (stamped here, not when the event is handled).
        case transcript(String, seconds: TimeInterval, speechEndedAt: Date)
        case failed(String)
    }

    nonisolated let events: AsyncStream<Event>
    private let continuation: AsyncStream<Event>.Continuation
    private let log = Log("speech")

    private var vad: VadManager?
    private var asr: AsrManager?
    private var vadState: VadStreamState?

    /// Ends an utterance after ~0.5 s of silence (the default 0.75 s feels sluggish for commands).
    private let segmentation = VadSegmentationConfig(minSilenceDuration: 0.45, maxSpeechDuration: 14)
    /// Chunks kept from before the detector fires, so the first syllable isn't clipped.
    private let preRollChunks = 2
    private var preRoll: [[Float]] = []
    private var utterance: [Float] = []
    private var speaking = false

    /// `--debug-audio`: log input level and speech probability about once a second.
    private let debugAudio = CommandLine.arguments.contains("--debug-audio")
    private var debugChunks = 0
    private var debugPeak: Float = 0
    private var debugMaxProbability: Float = 0

    init() {
        (events, continuation) = AsyncStream.makeStream()
    }

    var isLoaded: Bool { vad != nil && asr != nil }

    /// Downloads (first run only, ~600 MB) and loads both models.
    func load() async throws {
        guard !isLoaded else { return }
        let started = Date()
        log.info("Loading speech models…")
        let vad = try await VadManager()
        let models = try await AsrModels.downloadAndLoad(version: .v3)
        let asr = AsrManager(config: .default)
        try await asr.loadModels(models)
        self.vad = vad
        self.asr = asr
        vadState = await vad.makeStreamState()
        log.info("Speech models ready in \(String(format: "%.1f", Date().timeIntervalSince(started)))s")
    }

    /// Drops any half-heard utterance, e.g. when muting.
    func reset() async {
        speaking = false
        utterance = []
        preRoll = []
        if let vad { vadState = await vad.makeStreamState() }
    }

    func process(_ chunk: [Float]) async {
        guard let vad, let state = vadState else { return }
        let result: VadStreamResult
        do {
            result = try await vad.processStreamingChunk(chunk, state: state, config: segmentation, returnSeconds: true)
        } catch {
            continuation.yield(.failed("Voice detection: \(error.localizedDescription)"))
            return
        }
        vadState = result.state
        if debugAudio { traceLevels(chunk, probability: result.probability) }

        if speaking { utterance.append(contentsOf: chunk) }

        switch result.event?.kind {
        case .speechStart where !speaking:
            speaking = true
            utterance = preRoll.flatMap { $0 } + chunk
            continuation.yield(.speechStarted)
        case .speechEnd where speaking:
            await finishUtterance()
        default:
            // Safety cap in case the detector never reports an end (e.g. constant background talk).
            if speaking, utterance.count > 15 * VadManager.sampleRate {
                await finishUtterance()
                vadState = await vad.makeStreamState()
            }
        }

        preRoll.append(chunk)
        if preRoll.count > preRollChunks { preRoll.removeFirst() }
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
        let endedAt = Date()
        continuation.yield(.speechEnded)
        var samples = utterance
        utterance = []
        guard let asr else { return }

        // Parakeet wants at least ~1 s of audio; pad very short commands with silence.
        if samples.count < VadManager.sampleRate {
            samples.append(contentsOf: [Float](repeating: 0, count: VadManager.sampleRate - samples.count))
        }
        let started = Date()
        do {
            var decoderState = TdtDecoderState.make(decoderLayers: await asr.decoderLayerCount)
            let result = try await asr.transcribe(samples, decoderState: &decoderState)
            let text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
            continuation.yield(.transcript(text, seconds: Date().timeIntervalSince(started), speechEndedAt: endedAt))
        } catch {
            continuation.yield(.failed("Transcription: \(error.localizedDescription)"))
        }
    }
}
