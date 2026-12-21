import Foundation
import MercuryCore
import Testing
@testable import MercuryControl

private struct FixedProvider: ModelProvider {
    let id = "test"
    let locality = ModelLocality.loopback
    let capabilities: Set<ModelCapability> = [.text]
    func complete(_ request: ModelRequest) async throws -> String { #"{"target":"none"}"# }
}

@Suite struct ComparisonTests {
    @Test func scenesExerciseBothRoutes() async throws {
        var ambiguous = 0
        for scene in ModelComparison.scenes {
            let matches = ElementResolver.resolve(scene.goal, in: scene.elements, window: ModelComparison.window)
            if case .ambiguous = Arbiter.judge(matches) { ambiguous += 1 }
        }
        #expect(ambiguous == 6)
        let result = try await ModelComparison.run(provider: FixedProvider(), scorer: nil)
        #expect(result.s1.summary == "Unavailable")
        #expect(result.configured.hits == 2)
        #expect(result.configured.correctSkips == 2)
        #expect(result.configured.missed == 4)
        #expect(result.configured.errors == 0)
    }

    @Test func validatedChoices() async throws {
        let scene = ModelComparison.scenes[1]
        let request = Arbiter.request(goal: scene.goal, app: "Test", contenders: ElementResolver.resolve(scene.goal, in: scene.elements, window: ModelComparison.window), screen: scene.elements)
        #expect(try TargetProposal.decode(#"{"target":"2"}"#, request: request) == .target(2))
        for value in [#"{"target":"99"}"#, #"{"target":"1","extra":"2"}"#, "none"] {
            #expect(throws: TargetProposal.Failure.invalid) { try TargetProposal.decode(value, request: request) }
        }
        await #expect(throws: TargetProposal.Failure.stale) {
            try await TargetProposal.ask(FixedProvider(), request: request, current: { false })
        }
    }

    @MainActor @Test(.enabled(if: ProcessInfo.processInfo.environment["MERCURY_COMPARE_URL"] != nil))
    func liveComparison() async throws {
        let settings = ModelEndpoint.load(from: try #require(UserDefaults(suiteName: "com.mercurycontrol.MercuryControl")))
        try #require(settings.address == ProcessInfo.processInfo.environment["MERCURY_COMPARE_URL"])
        try #require(settings.model == ProcessInfo.processInfo.environment["MERCURY_COMPARE_ID"])
        _ = try await Self.compareWithS1(settings.provider())
    }

    @MainActor static func compareWithS1(_ provider: any ModelProvider) async throws -> ModelComparison.Report {
        let defaults = try #require(UserDefaults(suiteName: UUID().uuidString))
        let log = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let s1 = S1Service(defaults: defaults, logURL: log)
        defer { s1.stop(); try? FileManager.default.removeItem(at: log) }
        s1.start()
        for _ in 0..<120 where s1.state == .starting { try await Task.sleep(for: .seconds(1)) }
        try #require(s1.state == .ready)
        let report = try await ModelComparison.run(provider: provider, scorer: s1)
        print(report.summary)
        for score in [report.s1, report.configured] {
            #expect(score.errors == 0)
            #expect(score.timeouts == 0)
            #expect(score.hits + score.wrong + score.correctSkips + score.missed == ModelComparison.scenes.count)
        }
        return report
    }
}
