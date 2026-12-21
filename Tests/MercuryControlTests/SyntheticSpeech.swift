import FluidAudio
import Foundation
import Testing
@testable import MercuryControl

func syntheticAudio(_ voice: String, _ text: String, rate: Int? = nil) throws -> [Float] {
    let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".aiff")
    defer { try? FileManager.default.removeItem(at: path) }
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/say")
    process.arguments = ["-v", voice] + (rate.map { ["-r", String($0)] } ?? []) + ["-o", path.path, text]
    try process.run()
    process.waitUntilExit()
    try #require(process.terminationStatus == 0)
    return try AudioConverter().resampleAudioFile(path)
}

func cachedHoldEngine(speculation enabled: Bool) async throws -> SpeechEngine {
    let asr = AsrManager(config: .default)
    try await asr.loadModels(AsrModels.loadFromCache(version: .ultra))
    let engine = SpeechEngine(speculation: enabled) { samples in
        var state = TdtDecoderState.make(decoderLayers: await asr.decoderLayerCount)
        let result = try await asr.transcribe(samples, decoderState: &state)
        return result.text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    await engine.setHoldMode(true)
    return engine
}
