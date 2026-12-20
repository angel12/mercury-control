import FluidAudio
import Foundation
import Observation
import MercuryCore

/// A single local template. Calibrate against the user's own three samples,
/// rejecting enrollment if FluidAudio would cluster them as different speakers.
struct SpeakerProfile: Codable, Sendable {
    // FluidAudio's clustering default admitted similar voices on short clips.
    // Apply a conservative minimum even to already-enrolled profiles.
    private static let minimumSimilarity: Float = 0.60
    let center: [Float]
    let minimum: Float
    var usesSimilarityFloor: Bool { minimum <= Self.minimumSimilarity }
    enum Failure: Error { case unclear, mixed, inconsistent, missing }

    static func unit(_ vector: [Float]) throws -> [Float] {
        let length = vector.reduce(Float.zero) { $0 + $1 * $1 }.squareRoot()
        guard vector.count == 256, length.isFinite, length > 0 else { throw Failure.unclear }
        return vector.map { $0 / length }
    }

    private static func similarity(_ a: [Float], _ b: [Float]) -> Float {
        zip(a, b).reduce(0) { $0 + $1.0 * $1.1 }
    }

    init(samples: [[Float]], probes: [(source: Int, vector: [Float])] = []) throws {
        guard samples.count == 3 else { throw Failure.unclear }
        let vectors = try samples.map(Self.unit)
        let scores = [(0, 1), (0, 2), (1, 2)].map { Self.similarity(vectors[$0.0], vectors[$0.1]) }
        let floor = 1 - DiarizerConfig.default.clusteringThreshold
        guard let weakest = scores.min(), weakest >= Self.minimumSimilarity else { throw Failure.inconsistent }
        // A short command is less like a long reading than two long readings
        // are like each other. Hold out each probe's parent to avoid self-matches.
        var shortScores = [Float]()
        for probe in probes {
            guard vectors.indices.contains(probe.source) else { throw Failure.unclear }
            let a = vectors[(probe.source + 1) % 3], b = vectors[(probe.source + 2) % 3]
            let other = try Self.unit(zip(a, b).map(+))
            shortScores.append(Self.similarity(other, try Self.unit(probe.vector)))
        }
        shortScores.sort()
        let lowerDecile = shortScores.isEmpty ? weakest : shortScores[shortScores.count / 10]
        guard lowerDecile >= floor else { throw Failure.inconsistent }
        minimum = max(Self.minimumSimilarity, min(1, weakest, lowerDecile))
        center = try Self.unit(vectors.reduce([Float](repeating: 0, count: 256)) { zip($0, $1).map(+) })
    }

    func verdict(_ vector: [Float], id: UUID) -> WakeSession.Speaker {
        guard minimum.isFinite, minimum >= 1 - DiarizerConfig.default.clusteringThreshold, minimum <= 1,
              let template = try? Self.unit(center), let sample = try? Self.unit(vector) else { return .unknown }
        return Self.similarity(template, sample) >= max(Self.minimumSimilarity, minimum) ? .match(utterance: id) : .mismatch
    }
}

actor SpeakerEncoder {
    private var models: DiarizerModels?

    func loadCached() throws {
        guard models == nil else { return }
        let root = DiarizerModels.defaultModelsDirectory()
        models = try DiarizerModels.load(
            localSegmentationModel: root.appendingPathComponent(ModelNames.Diarizer.segmentationFile),
            localEmbeddingModel: root.appendingPathComponent(ModelNames.Diarizer.embeddingFile))
    }

    func prepare() async throws {
        if models == nil { models = try await DiarizerModels.downloadIfNeeded() }
    }

    /// Pyannote returns one binary activity column per local speaker. Reject
    /// multiple columns even if two people take turns without overlapping.
    static func mask(_ frames: [[Float]], samples: Int) throws -> [Float] {
        guard !frames.isEmpty, (8_000...160_000).contains(samples) else { throw SpeakerProfile.Failure.unclear }
        let count = frames.count * samples / 160_000
        var speaker: Int?
        var active = 0
        var mask = [Float](repeating: 0, count: frames.count)
        for (index, row) in frames.prefix(count).enumerated() {
            guard row.count == 3, row.allSatisfy({ $0 == 0 || $0 == 1 }) else { throw SpeakerProfile.Failure.unclear }
            for channel in row.indices where row[channel] == 1 {
                if let speaker, speaker != channel { throw SpeakerProfile.Failure.mixed }
                speaker = channel
                active += 1
                mask[index] = 1
            }
        }
        guard active >= 10 else { throw SpeakerProfile.Failure.unclear }
        return mask
    }

    func encode(_ audio: [Float]) throws -> [Float] {
        guard let models, (8_000...160_000).contains(audio.count), audio.allSatisfy(\.isFinite)
        else { throw SpeakerProfile.Failure.unclear }
        let result = try SegmentationProcessor().getSegments(audioChunk: audio[...], segmentationModel: models.segmentationModel)
        guard let frames = result.segments.first else { throw SpeakerProfile.Failure.unclear }
        let mask = try Self.mask(frames, samples: audio.count)
        let extractor = EmbeddingExtractor(embeddingModel: models.embeddingModel)
        guard let vector = try extractor.getEmbeddings(audio: audio, masks: [mask]).first else {
            throw SpeakerProfile.Failure.unclear
        }
        return try SpeakerProfile.unit(vector)
    }
}

/// The Keychain is the only persistent copy of the template. Never persist
/// samples or scores from subsequent commands, and never train on them.
actor SpeakerVault {
    private let store: any SecretStore
    private let account = "wespeaker-v2.profile.1"
    init(store: any SecretStore = ModelKeychain(service: "MercuryControl.Speaker")) {
        self.store = store
    }

    func load() throws -> SpeakerProfile {
        guard let text = try store.read(account), let data = Data(base64Encoded: text) else {
            throw SpeakerProfile.Failure.missing
        }
        return try JSONDecoder().decode(SpeakerProfile.self, from: data)
    }

    func save(_ profile: SpeakerProfile) throws {
        let data = try JSONEncoder().encode(profile).base64EncodedString()
        try Task.checkCancellation() // The synchronous Keychain write is the commit point.
        try store.store(data, for: account)
    }

    func delete() throws { try store.store(nil, for: account) }
}

@Observable @MainActor
final class SpeakerMatching {
    private let encoder = SpeakerEncoder()
    private let vault: SpeakerVault
    private var profile: SpeakerProfile?
    private var revision = UUID()
    private(set) var busy = false
    private(set) var ready = false
    private(set) var message = ""
    var enrolled: Bool { profile != nil }
    var usesSimilarityFloor: Bool { profile?.usesSimilarityFloor == true }

    init(vault: SpeakerVault = SpeakerVault()) { self.vault = vault }

    func prepare(download: Bool) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        revision = UUID()
        profile = nil
        message = download ? "Preparing local voice models…" : "Loading voice profile…"
        do {
            if download { try await encoder.prepare() }
            else { try await encoder.loadCached() }
            ready = true
            message = "Voice models ready."
        } catch {
            message = "Voice models unavailable. Choose Prepare to download them."
            return
        }
        do {
            profile = try await vault.load()
            message = "Voice profile loaded."
        } catch SpeakerProfile.Failure.missing {
            message = "No profile. Record your voice to enable matching."
        } catch { message = "Could not read the voice profile from Keychain." }
    }

    func enroll(_ audio: [Float]) async throws {
        guard !busy, audio.count == 240_000 else { throw SpeakerProfile.Failure.unclear }
        busy = true
        defer { busy = false }
        message = "Checking three samples…"
        var vectors: [[Float]] = []
        for offset in stride(from: 0, to: audio.count, by: 80_000) {
            try Task.checkCancellation()
            vectors.append(try await encoder.encode(Array(audio[offset..<(offset + 80_000)])))
        }
        // All three five-second readings have passed single-speaker checks.
        // Use only clear short fragments for calibration. A fragment beginning
        // mid-syllable can be ambiguous even when its full reading is clear.
        var probes: [(Int, [Float])] = []
        for offset in stride(from: 0, to: audio.count, by: 10_000) {
            try Task.checkCancellation()
            do {
                let vector = try await encoder.encode(Array(audio[offset..<(offset + 10_000)]))
                probes.append((offset / 80_000, vector))
            } catch SpeakerProfile.Failure.unclear, SpeakerProfile.Failure.mixed { continue }
        }
        guard probes.count >= 10, Set(probes.map { $0.0 }).count == 3 else { throw SpeakerProfile.Failure.unclear }
        let newProfile = try SpeakerProfile(samples: vectors, probes: probes)
        try Task.checkCancellation()
        try await vault.save(newProfile)
        revision = UUID()
        profile = newProfile
        message = "Voice profile saved in Keychain."
    }

    func delete() async {
        guard !busy else { return }
        busy = true
        revision = UUID()
        profile = nil
        defer { busy = false }
        do {
            try await vault.delete()
            message = "Profile deleted. If matching is enabled, repeat “Mercury” until you enroll again or turn matching off."
        } catch { message = "Keychain deletion failed. Retry Delete to remove the saved profile." }
    }

    func verdict(_ samples: [Float], id: UUID) async -> WakeSession.Speaker {
        guard let profile, !busy else { return .unavailable }
        let generation = revision
        do {
            let vector = try await encoder.encode(samples)
            guard generation == revision, !Task.isCancelled else { return .unavailable }
            return profile.verdict(vector, id: id)
        } catch SpeakerProfile.Failure.mixed { return .overlapping }
        catch SpeakerProfile.Failure.unclear { return .unknown }
        catch { return .unavailable }
    }
}
