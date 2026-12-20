import Foundation
import MercuryCore
import Testing
@testable import MercuryControl

private actor Script: ModelProvider {
    let id = "fixture"
    let locality = ModelLocality.loopback
    let capabilities: Set<ModelCapability> = [.text, .structuredOutput]
    private var answers: [String]
    private(set) var calls = 0
    private var suspended: CheckedContinuation<Void, Never>?

    init(_ answers: [String]) { self.answers = answers }

    func complete(_ request: ModelRequest) async throws -> String {
        calls += 1
        #expect(request.imagePNG == nil && request.jsonSchema != nil)
        guard !answers.isEmpty else { Issue.record("Unexpected model request"); throw ModelError.unavailable }
        let answer = answers.removeFirst()
        if answer == "wait" || answer == "lateError" {
            await withCheckedContinuation { suspended = $0 }
            if answer == "lateError" { throw ModelError.timeout }
            return #"{"target":"11"}"#
        }
        return #"{"target":"\#(answer)"}"#
    }

    func release() { suspended?.resume(); suspended = nil }
}

@Suite @MainActor struct CalendarSimulationTests {
    private func wait(_ condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !(await condition()) {
            try #require(ContinuousClock.now < deadline)
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    @Test(arguments: [true, false])
    func approvalFollowsCorrection(_ approve: Bool) async throws {
        let name = approve ? "Sam Patel" : "Sam Lee"
        let model = Script(["11", "20", "31", "40", "50"])
        let run = CalendarSimulation()
        run.start(model)
        try await wait { run.stage == .recipient }
        #expect(await model.calls == 3)
        run.choose("Unknown")
        #expect(run.stage == .recipient)
        run.choose("Sam Lee")
        try await wait { run.stage == .approval("Sam Lee") }
        let old = run.generation
        run.changeRecipient()
        run.choose(name)
        try await wait { run.stage == .approval(name) }
        run.answer(true, id: old)
        #expect(run.stage == .approval(name))
        run.answer(approve, id: run.generation)
        run.answer(!approve, id: run.generation)
        #expect(run.stage == .finished(approve ? "Simulated invitation to \(name). Nothing was sent." : "Invitation declined."))
        #expect(run.session.stopped == (approve ? .completed : .declined))
        #expect(await model.calls == 5)
    }

    @Test(arguments: [["10", "20"], ["none", "none"], ["999", "11"]])
    func stallsAndInvalidIDs(_ answers: [String]) async throws {
        let run = CalendarSimulation()
        let model = Script(answers)
        run.start(model)
        try await wait { !run.active }
        #expect(run.session.stopped == .stalled)
        #expect(await model.calls == 2)
    }

    @Test(arguments: [true, false])
    func stopDuringSetup(_ timeout: Bool) async throws {
        let (ticks, tick) = AsyncStream<Void>.makeStream()
        let model = Script([])
        var setup: CheckedContinuation<Void, Never>?
        let run = CalendarSimulation(sleepUntil: { _ in
            for await _ in ticks { return }
        })
        run.start {
            await withCheckedContinuation { setup = $0 }
            #expect(Task.isCancelled)
            return model
        }
        try await wait { setup != nil }
        if timeout { tick.yield() } else { run.stop() }
        try await wait { !run.active }
        setup?.resume()
        await run.worker?.value
        #expect(run.session.stopped == (timeout ? .expired : .cancelled))
        #expect(await model.calls == 0)
    }

    @Test func lateErrorExpiresBeforeTimerRuns() async throws {
        var now = ContinuousClock.now
        let run = CalendarSimulation(now: { now })
        let model = Script(["lateError"])
        run.start(model)
        try await wait { await model.calls == 1 }
        now = run.session.deadline
        await model.release()
        await run.worker?.value
        #expect(run.session.stopped == .expired)
    }

    @Test func stopDuringInference() async throws {
        let run = CalendarSimulation()
        let model = Script(["wait"])
        run.start(model)
        try await wait { await model.calls == 1 }
        run.stop()
        await model.release()
        await run.worker?.value
        #expect(run.progress.isEmpty && run.session.stopped == .cancelled)
        #expect(await model.calls == 1)
    }

    @Test func deadlineDuringApproval() async throws {
        let start = ContinuousClock.now
        var now = start
        let run = CalendarSimulation(now: { now })
        run.start(Script(["11", "20", "31", "40"]))
        try await wait { run.stage == .recipient }
        run.choose("Sam Lee")
        try await wait { run.stage == .approval("Sam Lee") }
        now = start + .seconds(90)
        run.answer(true, id: run.generation)
        #expect(run.session.stopped == .expired && !run.active)
    }

    @Test func staleAndConsumedObservationsAndStepBudget() throws {
        let now = ContinuousClock.now
        var session = AgentSession(start: now)
        let stale = try session.observe(goal: "Test", app: "Fixture", buttons: ["One"], at: now)
        for step in 2...12 {
            let observation = try session.observe(goal: "Test", app: "Fixture", buttons: ["Step \(step)"], at: now)
            if step == 2 {
                #expect(throws: AgentSession.Stop.stale) { try session.consume(.target(10), from: stale, at: now) }
            }
            #expect(try session.consume(.target(step * 10), from: observation, at: now) == 0)
            if step == 2 {
                #expect(throws: AgentSession.Stop.stale) { try session.consume(.target(step * 10), from: observation, at: now) }
            }
        }
        #expect(throws: AgentSession.Stop.stepLimit) {
            try session.observe(goal: "Test", app: "Fixture", buttons: ["Extra"], at: now)
        }
    }
}
