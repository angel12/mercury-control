import Foundation
import MercuryMCPKit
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

    @Test func vocabularyCannotReplaceOrInventInterruptions() {
        let label = "Mercury, Task Manager"
        for command in ["Mercury, stop", "cancel", "Mercury, stop listening", "mute"] {
            #expect(SpeechEngine.rescoredTranscript(raw: command, candidate: label) == command)
            #expect(SpeechEngine.rescoredTranscript(raw: label, candidate: command) == label)
        }
        #expect(SpeechEngine.rescoredTranscript(raw: "Mercury, task manger", candidate: label) == label)
    }

    @Test func voiceSimulationRequiresAddressedSpeechAndFreshApproval() async throws {
        let defaults = try #require(UserDefaults(suiteName: UUID().uuidString))
        let scene = DesktopScene()
        scene.window(1, ["Task Manager", "Approve simulation"])
        let app = scene.model(listeningDefaults: defaults)
        let model = Script(["11", "20", "31", "40", "50"])
        app.simulationProvider = { model }
        let start = "Mercury, task simulate lunch with Sam"
        func speak(_ phrase: String, at instant: ContinuousClock.Instant = .now) async {
            await app.dispatchAcceptedTranscript(phrase, addressedVoice: true, spokenAt: instant)
        }
        await speak(start)
        #expect(app.voiceSimulation == nil)
        app.voiceSimulationEnabled = true
        app.simulationSheetPresented = true
        await speak(start)
        #expect(app.voiceSimulation == nil)
        app.simulationSheetPresented = false
        await app.dispatchAcceptedTranscript(start)
        await speak("task simulate lunch with Sam")
        #expect(app.voiceSimulation == nil)
        await speak(start)
        let run = try #require(app.voiceSimulation)
        try await wait { run.stage == .recipient }
        let reply = await app.observeForMCP { Issue.record("Unexpected observation"); return .unavailable }
        guard case .busy = reply else { Issue.record("MCP should be busy"); return }
        let key = await app.requestMCP(.tab, owner: UUID(), current: { true }, read: {
            Issue.record("Unexpected focus read")
            return nil
        })
        guard case .busy = key else { Issue.record("MCP key should be busy"); return }
        for control in ["stop", "mute"] {
            await speak(control)
            await speak("Mercury, " + control, at: run.startedAt - .seconds(1))
        }
        #expect(!app.status.isMuted && run.stage == .recipient)
        await speak("Mercury, Sam Lee")
        try await wait { run.stage == .approval("Sam Lee") }
        let previous = run.stageSince
        await speak("Mercury, change recipient")
        await speak("Mercury, Sam Patel")
        try await wait { run.stage == .approval("Sam Patel") }
        await speak("Mercury, approve simulation", at: previous)
        await app.dispatchAcceptedTranscript("Mercury, approve simulation")
        await speak("Mercury, yes")
        await speak("approve simulation")
        #expect(run.stage == .approval("Sam Patel"))
        await speak("Mercury, approve simulation")
        #expect(run.session.stopped == .completed && app.voiceSimulation == nil)
        await speak("Mercury, approve the simulation")
        await speak("Mercury, approof simulation")
        #expect(scene.events.isEmpty)
        await speak("Task Manager")
        #expect(scene.delivered == [1])
    }

    @Test func voiceTimeCorrectionRequiresFreshApproval() async throws {
        let scene = DesktopScene()
        let app = scene.model(listeningDefaults: try #require(UserDefaults(suiteName: UUID().uuidString)))
        let model = Script(["11", "20", "30", "40", "51", "60"])
        app.voiceSimulationEnabled = true
        app.simulationProvider = { model }
        func speak(_ phrase: String, at instant: ContinuousClock.Instant = .now) async {
            await app.dispatchAcceptedTranscript("Mercury, " + phrase, addressedVoice: true, spokenAt: instant)
        }
        let request = "task simulate lunch with Sam tomorrow at "
        await speak(request + "two PM")
        await speak(request + "one PM and send it")
        #expect(app.voiceSimulation == nil)
        await speak(request + "one PM")
        let run = try #require(app.voiceSimulation)
        defer { run.stop() }
        let deadline = run.session.deadline
        try await wait { run.stage == .recipient }
        run.choose("Sam Patel")
        let review = run.stageSince
        try await wait { run.stage == .approval("Sam Patel") }
        #expect(run.voicePrompt.contains("1 PM with Sam Patel"))
        let oldID = run.generation
        let earlier = run.stageSince
        await speak("approve simulation", at: review)
        #expect(run.active)
        await speak("change time", at: review)
        await speak("noon", at: earlier)
        await speak("two PM")
        #expect(run.stage == .changeTime("Sam Patel"))
        await speak("noon")
        try await wait { run.stage == .approval("Sam Patel") }
        #expect(run.voicePrompt.contains("noon with Sam Patel"))
        #expect(run.session.deadline == deadline && run.session.steps == 6)
        await speak("change recipient", at: earlier)
        #expect(run.stage == .approval("Sam Patel"))
        run.answer(true, id: oldID)
        await speak("approve simulation", at: earlier)
        #expect(run.active)
        await speak("approve simulation")
        #expect(run.session.stopped == .completed && app.voiceSimulation == nil)
    }

    @Test func timeCorrectionRetiresPendingReview() async throws {
        let run = CalendarSimulation()
        defer { run.stop() }
        let model = Script(["11", "20", "31", "wait", "50", "60"])
        run.start(model)
        try await wait { run.stage == .recipient }
        run.choose("Sam Lee")
        try await wait { await model.calls == 4 }
        let retired = run.worker
        run.changeTime()
        run.chooseTime(.afternoon)
        try await wait { run.stage == .approval("Sam Lee") }
        let approval = run.generation
        await model.release()
        await retired?.value
        #expect(run.generation == approval && run.stage == .approval("Sam Lee"))
        #expect(run.time == .afternoon && run.session.steps == 6)
    }

    @Test func voicePauseRetiresInferenceAndStopOwnsSpeech() async throws {
        let defaults = try #require(UserDefaults(suiteName: UUID().uuidString))
        defaults.set(ListeningMode.holdToTalk.rawValue, forKey: "listeningMode")
        let scene = DesktopScene()
        scene.window(1, ["Mail"])
        let app = scene.model(listeningDefaults: defaults)
        app.voiceSimulationEnabled = true
        let model = Script(["wait", "21", "30", "41", "50", "60"])
        app.simulationProvider = { model }
        func speak(_ phrase: String) async {
            await app.dispatchAcceptedTranscript(phrase, addressedVoice: true, spokenAt: .now)
        }
        await speak("task simulate lunch with Sam")
        let run = try #require(app.voiceSimulation)
        try await wait { await model.calls == 1 }
        let retired = run.worker
        let deadline = run.session.deadline
        await speak("pause task")
        await speak("click Mail")
        #expect(scene.events.isEmpty)
        await model.release()
        await retired?.value
        #expect(run.paused && run.progress.isEmpty)
        await speak("resume task")
        try await wait { run.stage == .recipient }
        #expect(run.session.steps == 4 && run.session.deadline == deadline)
        await speak("Sam Lee")
        try await wait { run.stage == .approval("Sam Lee") }
        let oldPrompt = run.stageSince
        await speak("pause task")
        await speak("resume task")
        try await wait { run.stage == .approval("Sam Lee") }
        #expect(await model.calls == 6)
        await app.dispatchAcceptedTranscript("approve simulation", addressedVoice: true, spokenAt: oldPrompt)
        #expect(run.active)
        await app.dispatchAcceptedTranscript("stop", addressedVoice: true, spokenAt: oldPrompt)
        #expect(run.session.stopped == .cancelled && app.voiceSimulation == nil)
    }

    @Test(arguments: ["mute", "lock", "disable"])
    func interruptedVoiceTaskCannotResume(_ reason: String) async throws {
        let defaults = try #require(UserDefaults(suiteName: UUID().uuidString))
        let app = AppModel(listeningDefaults: defaults)
        let model = Script(["wait"])
        app.voiceSimulationEnabled = true
        app.simulationProvider = { model }
        await app.dispatchAcceptedTranscript("Mercury, task simulate lunch with Sam", addressedVoice: true, spokenAt: .now)
        let run = try #require(app.voiceSimulation)
        try await wait { await model.calls == 1 }
        switch reason {
        case "mute": app.send(.toggleMute)
        case "lock": app.desktopChanged(.lock, active: true)
        default: app.voiceSimulationEnabled = false
        }
        await model.release()
        await run.worker?.value
        #expect(run.session.stopped == .cancelled && run.progress.isEmpty)
        #expect(app.voiceSimulation == nil)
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

    @Test(arguments: [["10", "20"], ["none", "none"], ["999", "11"], ["10", "none"], ["999", "20"]])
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
