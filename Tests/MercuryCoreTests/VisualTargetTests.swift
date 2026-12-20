import Foundation
import Synchronization
import Testing
import MercuryCore

private struct VisionFixture: ModelProvider {
    let id = "fixture"
    var capabilities: Set<ModelCapability> = [.vision]
    var locality: ModelLocality = .loopback
    var answer = #"{"matches":[{"x":39,"y":19}]}"#
    var responded: @Sendable () -> Void = {}
    func complete(_ request: ModelRequest) async throws -> String {
        #expect(request.imagePNG == Data([1, 2]))
        #expect(request.prompt.contains("click gear"))
        responded()
        return answer
    }
}

@Suite struct VisualTargetTests {
    let frame = VisualFrame(bounds: CGRect(x: -250, y: 70, width: 200, height: 100),
                            width: 400, height: 200, png: Data([1, 2]))

    @Test func routing() {
        #expect(VisualTarget.requested("Click the gear icon", hasCandidates: false))
        #expect(!VisualTarget.requested("Click the gear icon", hasCandidates: true))
        for text in ["click", "gear icon", "open Safari", "clickbait", "yes"] {
            #expect(!VisualTarget.requested(text, hasCandidates: false))
        }
    }

    @Test func mapsPixelsFromWindowOrigin() throws {
        let regular = VisualFrame(bounds: CGRect(x: 120, y: -500, width: 800, height: 500),
                                  width: 800, height: 500, png: Data())
        #expect(try regular.point(x: 0, y: 0) == CGPoint(x: 120.5, y: -499.5))
        #expect(try frame.point(x: 399, y: 199) == CGPoint(x: -50.25, y: 169.75))
        for (x, y) in [(-1, 0), (400, 1), (1, 200), (0, -1)] {
            #expect(throws: VisualFailure.invalid) { try frame.point(x: x, y: y) }
        }
    }

    @Test func unchangedUnlabelledIconAndChangedWindow() async throws {
        let proposal = try await VisualTarget.propose("click gear", provider: VisionFixture(), consent: true,
                                                      capture: { frame }, current: { true })
        #expect(proposal.point == CGPoint(x: -230.25, y: 79.75))
        for change in [true, false] {
            let other = VisualFrame(bounds: change ? frame.bounds.offsetBy(dx: 2, dy: 0) : frame.bounds,
                                    width: 400, height: 200, png: change ? frame.png : Data([3]))
            await #expect(throws: VisualFailure.stale) {
                try await proposal.revalidate(capture: { other }, current: { true })
            }
        }
    }

    @Test func rejectsBeforeCapture() async {
        let forbidden: VisualTarget.Capture = { Issue.record("Unexpected capture"); throw VisualFailure.capture }
        for (provider, consent) in [(VisionFixture(), false), (VisionFixture(capabilities: [.text]), true),
                                    (VisionFixture(locality: .network(host: "LAN")), true)] {
            await #expect(throws: VisualFailure.unavailable) {
                try await VisualTarget.propose("click gear", provider: provider, consent: consent,
                                               capture: forbidden, current: { true })
            }
        }
        await #expect(throws: VisualFailure.permission) {
            try await VisualTarget.propose("click gear", provider: VisionFixture(), consent: true,
                                           capture: { throw VisualFailure.permission }, current: { true })
        }
    }

    @Test func lostFocusWhileWaiting() async {
        let valid = Mutex(true)
        let provider = VisionFixture(responded: { valid.withLock { $0 = false } })
        await #expect(throws: VisualFailure.stale) {
            try await VisualTarget.propose("click gear", provider: provider, consent: true,
                                           capture: { frame }, current: { valid.withLock { $0 } })
        }
    }

    @Test(arguments: [
        #"{"matches":[{"x":1,"x":2,"y":5}]}"#, #"{"matches":[],"matches":[{"x":2,"y":5}]}"#,
        #"{"matches":[]}"#, #"{"matches":[{"x":1,"y":2},{"x":2,"y":3}]}"#,
        #"{"matches":[{"x":-1,"y":2}]}"#, #"{"matches":[{"x":1,"y":200}]}"#,
        #"{"matches":[{"x":1,"y":2}],"click":true}"#, #"{"matches":[{"x":1.2,"y":0}]}"#, "click now"
    ])
    func refusesUnusableAnswers(_ answer: String) async {
        await #expect(throws: VisualFailure.self) {
            try await VisualTarget.propose("click gear", provider: VisionFixture(answer: answer), consent: true,
                                           capture: { frame }, current: { true })
        }
    }
}
