@preconcurrency import AVFoundation
import AudioToolbox
import CoreAudio
import FluidAudio

/// Streams the default microphone as 16 kHz mono Float32 chunks of `VadManager.chunkSize`
/// samples (256 ms) — exactly what the voice detector wants.
@MainActor
final class MicrophoneCapture {
    struct Chunk: Sendable {
        let samples: [Float]
        let start: ContinuousClock.Instant
    }
    let chunks: AsyncStream<Chunk>
    private let continuation: AsyncStream<Chunk>.Continuation
    private var engine = AVAudioEngine()
    /// Includes recovery while a replacement device settles.
    private let lifecycle = CaptureLifecycle()
    var isRunning: Bool { lifecycle.wantsInput }
    var recoveryChanged: ((Bool) -> Void)?
    var recoveryFailed: (() -> Void)?

    enum InputError: LocalizedError {
        case unavailable
        var errorDescription: String? { "No microphone with a usable input format is available" }
    }
    private let log = Log("mic")
    private var configObserver: NSObjectProtocol?
    private var restartTask: Task<Void, Never>?
    /// The chosen input device's UID; nil (or a device that's gone) means the system default.
    var preferredDeviceUID: String?
    var enrollmentOnly = false

    init() {
        (chunks, continuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(64))
    }

    func start() throws {
        guard !isRunning else { return }
        try startEngine()
    }

    private func startEngine() throws {
        let input = engine.inputNode
        // Point the engine's input unit at the chosen device before reading its format.
        // Through AUAudioUnit, not the raw property: that one switches the device but leaves the
        // node's cached format behind (44.1 kHz tap on a 48 kHz mic → no buffers at all).
        let selectedDevice = preferredDeviceUID.flatMap { AudioDevices.device(uid: $0) }
        if enrollmentOnly, preferredDeviceUID != nil, selectedDevice == nil {
            throw InputError.unavailable
        }
        if let uid = preferredDeviceUID, let device = selectedDevice {
            do {
                try input.auAudioUnit.setDeviceID(device)
            } catch {
                if enrollmentOnly { throw InputError.unavailable }
                log.error("Couldn't select microphone \(uid) (\(error)); using the default")
            }
        }
        // The hardware's own rate and channels, in case the node still reports a stale format.
        let hardware = input.inputFormat(forBus: 0)
        guard hardware.sampleRate.isFinite, hardware.sampleRate > 0, hardware.channelCount > 0,
              let format = AVAudioFormat(standardFormatWithSampleRate: hardware.sampleRate, channels: hardware.channelCount)
        else { throw InputError.unavailable }
        input.installTap(onBus: 0, bufferSize: 4096, format: format, block: Self.makeTap(continuation))
        try lifecycle.startInstalledTap(start: {
            engine.prepare()
            try engine.start()
        }, remove: { input.removeTap(onBus: 0); engine.stop() })
        observeConfigurationChanges()
        if CommandLine.arguments.contains("--debug-audio") {
            var current = AudioDeviceID(0)
            var size = UInt32(MemoryLayout<AudioDeviceID>.size)
            if let unit = input.audioUnit {
                AudioUnitGetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &current, &size)
            }
            let name = AudioDevices.inputs().first { $0.id == current }?.name ?? "id \(current)"
            log.info("Input device \(name); tap format \(format); hardware \(input.inputFormat(forBus: 0)); running \(engine.isRunning)")
            let engine = engine
            Task { @MainActor [log] in
                try? await Task.sleep(for: .seconds(1.5))
                log.info("Engine running after 1.5 s: \(engine.isRunning)")
            }
        }
    }

    func stop() {
        restartTask?.cancel()
        lifecycle.stop { removeTap() }
    }

    private func removeTap() {
        if let configObserver {
            NotificationCenter.default.removeObserver(configObserver)
            self.configObserver = nil
        }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
    }

    /// The engine stops itself when the input device or its format changes (AirPods switching
    /// Bluetooth profile as the mic opens, a device plugged in). Rebuild it and carry on.
    private func observeConfigurationChanges() {
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.restartAfterConfigurationChange() }
        }
    }

    private func restartAfterConfigurationChange() {
        guard lifecycle.hasTap else { return }
        // Choosing a device posts a configuration change too, without stopping anything; only
        // an engine that actually stopped (a device switch like AirPods' 48 → 24 kHz) needs it.
        guard !engine.isRunning else { return }
        log.info("Audio configuration changed; restarting input")
        lifecycle.suspend { removeTap() }
        if enrollmentOnly {
            recoveryFailed?()
            return
        }
        recoveryChanged?(true)
        restartTask?.cancel()
        restartTask = Task { [weak self] in
            for attempt in 1...6 {
                // Give the device time to settle; the new format isn't readable mid-switch.
                try? await Task.sleep(for: .milliseconds(300 * attempt))
                guard let self, lifecycle.shouldRetry, !Task.isCancelled else { return }
                // A stopped-by-reconfiguration engine can stay wedged; start from a fresh one.
                engine = AVAudioEngine()
                // startEngine selects the preferred input before validating its format.
                do {
                    try startEngine()
                    recoveryChanged?(false)
                    log.info("Input restarted")
                    return
                } catch {
                    log.error("Restart attempt \(attempt) failed: \(error)")
                }
            }
            self?.log.error("Gave up restarting the microphone")
            self?.recoveryFailed?()
        }
    }

    /// Built outside the main actor: the tap runs on a realtime audio thread, and a closure
    /// formed in a `@MainActor` context would trap there under Swift 6 isolation checks.
    nonisolated private static func makeTap(
        _ continuation: AsyncStream<Chunk>.Continuation
    ) -> AVAudioNodeTapBlock {
        let converter = AudioConverter()
        let chunker = Chunker(size: VadManager.chunkSize)
        let log = Log("mic")
        return { buffer, time in
            // Stamp the first sample before yielding to the stream, including any
            // partial 16 kHz chunk left from the preceding tap.
            let now = ContinuousClock.now
            let host = mach_absolute_time()
            let age = time.isHostTimeValid && host >= time.hostTime
                ? AVAudioTime.seconds(forHostTime: host - time.hostTime)
                : Double(buffer.frameLength) / buffer.format.sampleRate
            var start = now - .seconds(age + Double(chunker.buffered) / 16_000)
            do {
                let samples = try converter.resampleBuffer(buffer)
                chunker.append(samples) { samples in
                    continuation.yield(Chunk(samples: samples, start: start))
                    start += .seconds(Double(samples.count) / 16_000)
                }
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
    var buffered: Int { pending.count }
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
