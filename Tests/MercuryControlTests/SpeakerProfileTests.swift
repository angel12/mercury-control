import FluidAudio
import Foundation
import MercuryCore
import Testing
import Synchronization
@testable import MercuryControl

@Suite struct SpeakerProfileTests {
    private func audio(_ voice: String, _ text: String) async throws -> [Float] {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".aiff")
        defer { try? FileManager.default.removeItem(at: path) }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        process.arguments = ["-v", voice, "-o", path.path, text]
        try process.run()
        process.waitUntilExit()
        try #require(process.terminationStatus == 0)
        return try AudioConverter().resampleAudioFile(path)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["MERCURY_TEST_SPEAKER"] == "1"))
    @MainActor func syntheticVoices() async throws {
        let encoder = SpeakerEncoder()
        try await encoder.prepare()
        let id = UUID()
        let vault = SpeakerVault(store: MemorySecrets())
        let matching = SpeakerMatching(vault: vault)
        await matching.prepare(download: false)
        var passage = try await audio("Samantha", SpeakerSettings.passage)
        passage += [Float](repeating: 0, count: max(0, 240_000 - passage.count))
        try await matching.enroll(Array(passage.prefix(240_000)))
        let restored = SpeakerMatching(vault: vault)
        await restored.prepare(download: false)
        #expect(restored.enrolled)
        let command = try await audio("Samantha", "Open a new tab.")
        for phrase in ["New tab", "Scroll down", "Next window", "Switch to Safari", "Move left", "Show downloads", "Open settings", "Go back"] {
            let enrolled = try await audio("Samantha", phrase)
            #expect(await restored.verdict(enrolled, id: id) == .match(utterance: id))
            for voice in ["Daniel", "Karen"] {
                let different = try await audio(voice, phrase)
                let result = await restored.verdict(different, id: id)
                #expect(result == .mismatch)
            }
        }
        await restored.delete()
        #expect(await restored.verdict(command, id: id) == .unavailable)
        await restored.prepare(download: false)
        #expect(!restored.enrolled)
    }
}

private final class MemorySecrets: SecretStore {
    private let contents = Mutex<String?>(nil)
    func read(_ account: String) throws -> String? { contents.withLock { $0 } }
    func store(_ value: String?, for account: String) throws { contents.withLock { $0 = value } }
}

extension SpeakerProfileTests {
    @Test func onlySingleSpeakerMasks() throws {
        let voice: [Float] = [0, 1, 0]
        let frames = Array(repeating: voice, count: 100)
        let mask = try SpeakerEncoder.mask(frames, samples: 80_000)
        #expect(mask.reduce(0, +) == 50)
        for extra: [Float] in [[1, 1, 0], [0, 0, 1]] {
            #expect(throws: SpeakerProfile.Failure.mixed) {
                try SpeakerEncoder.mask([extra] + frames, samples: 80_000)
            }
        }
        for invalid in [[], [[0,0,0]], [[Float.nan,0,0]], [[1,0]]] as [[[Float]]] {
            #expect(throws: SpeakerProfile.Failure.unclear) {
                try SpeakerEncoder.mask(invalid, samples: 160_000)
            }
        }
    }

    @Test func invalidSamplesAndMismatches() throws {
        let a = [Float(1)] + [Float](repeating: 0, count: 255)
        let b = Array(a.reversed())
        #expect(throws: SpeakerProfile.Failure.inconsistent) { try SpeakerProfile(samples: [a, b, a]) }
        let profile = try SpeakerProfile(samples: [a, a, a])
        let id = UUID()
        #expect(profile.verdict(a, id: id) == .match(utterance: id))
        #expect(profile.verdict(b, id: id) == .mismatch)
        for vector in [[Float](), [Float](repeating: 0, count: 256), [Float](repeating: .nan, count: 256)] {
            #expect(profile.verdict(vector, id: id) == .unknown)
            #expect(throws: SpeakerProfile.Failure.unclear) { try SpeakerProfile(samples: [a, a, vector]) }
        }
    }

    @Test @MainActor func profileDeletionClosesSessionAndDoesNotRelaxPolicy() async throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        for key in ["requireWakeWord", "allowFollowUps", "requireSpeaker"] { defaults.set(true, forKey: key) }
        let vault = SpeakerVault(store: MemorySecrets())
        let model = AppModel(listeningDefaults: defaults, speaker: SpeakerMatching(vault: vault))
        let id = UUID()
        func hear(_ phrase: String, _ result: WakeSession.Speaker) -> String? {
            model.applyWakeWord(phrase, utterance: id, speaker: result)
        }
        #expect(hear("Mercury scroll down", .unavailable) == "scroll down")
        #expect(hear("new tab", .unavailable) == nil)
        #expect(model.followUpSeconds == nil)
        #expect(model.feedback?.result.contains("Mercury") == true)
        #expect(model.history.first?.heard == "")
        _ = hear("Mercury scroll down", .unchecked)
        #expect(hear("new tab", .match(utterance: id)) == "new tab")
        #expect(hear("yes", .match(utterance: id)) == nil)
        let sample = [Float(1)] + [Float](repeating: 0, count: 255)
        try await vault.save(SpeakerProfile(samples: [sample, sample, sample]))
        await model.deleteSpeaker()
        await #expect(throws: SpeakerProfile.Failure.missing) { try await vault.load() }
        #expect(model.requireSpeaker && model.followUpSeconds == nil)
        #expect(hear("new tab", .match(utterance: id)) == nil)
    }
}
