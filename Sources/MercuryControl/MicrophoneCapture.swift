@preconcurrency import AVFoundation
import FluidAudio

/// Streams the default microphone as 16 kHz mono Float32 chunks of `VadManager.chunkSize`
/// samples (256 ms) — exactly what the voice detector wants.
@MainActor
final class MicrophoneCapture {
    let chunks: AsyncStream<[Float]>
    private let continuation: AsyncStream<[Float]>.Continuation
    private var engine = AVAudioEngine()
    private(set) var isRunning = false
    private let log = Log("mic")
    private var configObserver: NSObjectProtocol?
    private var restartTask: Task<Void, Never>?

    init() {
        (chunks, continuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(64))
    }

    func start() throws {
        guard !isRunning else { return }
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        input.installTap(onBus: 0, bufferSize: 4096, format: format, block: Self.makeTap(continuation))
        engine.prepare()
        try engine.start()
        isRunning = true
        observeConfigurationChanges()
    }

    func stop() {
        restartTask?.cancel()
        stopEngine()
    }

    private func stopEngine() {
        guard isRunning else { return }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        isRunning = false
    }

    /// The engine stops itself when the input device or its format changes (AirPods switching
    /// Bluetooth profile as the mic opens, a device plugged in). Rebuild it and carry on.
    private func observeConfigurationChanges() {
        if let configObserver { NotificationCenter.default.removeObserver(configObserver) }
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.restartAfterConfigurationChange() }
        }
    }

    private func restartAfterConfigurationChange() {
        guard isRunning else { return }
        log.info("Audio configuration changed; restarting input")
        stopEngine()
        restartTask?.cancel()
        restartTask = Task { [weak self] in
            for attempt in 1...6 {
                // Give the device time to settle; the new format isn't readable mid-switch.
                try? await Task.sleep(for: .milliseconds(300 * attempt))
                guard let self, !Task.isCancelled else { return }
                // A stopped-by-reconfiguration engine can stay wedged; start from a fresh one.
                engine = AVAudioEngine()
                let format = engine.inputNode.outputFormat(forBus: 0)
                guard format.sampleRate > 0, format.channelCount > 0 else {
                    log.info("Restart attempt \(attempt): input not ready (\(format))")
                    continue
                }
                do {
                    try start()
                    log.info("Input restarted at \(Int(format.sampleRate)) Hz")
                    return
                } catch {
                    log.error("Restart attempt \(attempt) failed: \(error)")
                }
            }
            self?.log.error("Gave up restarting the microphone")
        }
    }

    /// Built outside the main actor: the tap runs on a realtime audio thread, and a closure
    /// formed in a `@MainActor` context would trap there under Swift 6 isolation checks.
    nonisolated private static func makeTap(
        _ continuation: AsyncStream<[Float]>.Continuation
    ) -> AVAudioNodeTapBlock {
        let converter = AudioConverter()
        let chunker = Chunker(size: VadManager.chunkSize)
        let log = Log("mic")
        return { buffer, _ in
            do {
                let samples = try converter.resampleBuffer(buffer)
                chunker.append(samples) { continuation.yield($0) }
                chunker.noteBuffer { count in log.info("Audio buffer #\(count): \(buffer.format)") }
            } catch {
                chunker.noteFailure { log.error("Resampling failed: \(error) (format \(buffer.format))") }
            }
        }
    }
}

/// Re-slices arbitrary-length sample runs into fixed-size chunks. Only touched from the audio
/// thread, hence `@unchecked Sendable`.
private final class Chunker: @unchecked Sendable {
    private let size: Int
    private var pending: [Float] = []
    private var buffers = 0
    private var sawFailure = false

    /// Reports buffers 1, 10, 100, 1000… so a stalled input is visible in the log.
    func noteBuffer(_ report: (Int) -> Void) {
        buffers += 1
        var n = buffers
        while n % 10 == 0 { n /= 10 }
        if n == 1 { report(buffers) }
    }

    func noteFailure(_ report: () -> Void) {
        if !sawFailure { sawFailure = true; report() }
    }

    init(size: Int) {
        self.size = size
        pending.reserveCapacity(size * 2)
    }

    func append(_ samples: [Float], emit: ([Float]) -> Void) {
        pending.append(contentsOf: samples)
        while pending.count >= size {
            emit(Array(pending.prefix(size)))
            pending.removeFirst(size)
        }
    }
}
