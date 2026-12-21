import AppKit
import ApplicationServices
import Foundation
import MercuryCore
import Testing
@testable import MercuryControl

private actor NavigationProvider: ModelProvider {
    let id = "navigation"
    let locality: ModelLocality
    let capabilities: Set<ModelCapability> = [.structuredOutput, .text]
    private var ids: [String]
    let mode: CalendarToolbar.ViewMode
    let revisedAfter: Int?
    var remaining: Int { ids.count }
    let beforeReply: @Sendable (String) async -> Void

    init(_ ids: [String], mode: CalendarToolbar.ViewMode = .month, revisedAfter: Int? = nil, locality: ModelLocality = .managedLocal,
         beforeReply: @escaping @Sendable (String) async -> Void = { _ in }) {
        self.mode = mode
        self.revisedAfter = revisedAfter
        self.beforeReply = beforeReply
        self.ids = ids
        self.locality = locality
    }

    func complete(_ request: ModelRequest) async throws -> String {
        #expect(request.imagePNG == nil && request.jsonSchema != nil)
        let expected = revisedAfter.map { ids.count <= $0 ? mode : .month } ?? mode
        #expect(request.prompt.contains(expected.rawValue) && request.prompt.contains("Today"))
        let id = try #require(ids.first)
        ids.removeFirst()
        await beforeReply(id)
        if id == "malformed" { return "{invalid" }
        return #"{"target":"\#(id)"}"#
    }
}

/// No live Accessibility reads or posts. The same fixture accepts the installed
/// managed model in the opt-in runtime test.
actor NavigationFixture {
    enum Scenario: CaseIterable { case normal, alreadyMonth, changedWindow, moved, replaced, delayed, takeover, unchanged, failedPost }
    let scenario: Scenario
    private(set) var reads = 0
    private(set) var rejectedWindow = false
    private var settling = false
    private(set) var pressed: [CalendarToolbar.Control] = []
    private let owner = AXHandle(element: AXUIElementCreateApplication(4001))

    init(_ scenario: Scenario = .normal) {
        self.scenario = scenario
    }

    var desktop: CalendarNavigation.Desktop {
        .init(read: { try await self.read(expected: $0, mode: $1) }, press: { _, action, _, _ in try await self.press(action) })
    }

    // Retire the first choice during its final read. The replacement
    // proposal must refer to fresh target IDs, even for the live model.
    func pausingBeforeFirstPress(_ run: CalendarNavigation, changeTo mode: CalendarToolbar.ViewMode? = nil) -> CalendarNavigation.Desktop {
        var desktop = self.desktop
        let read = desktop.read
        desktop.read = { expected, requested in
            let snapshot = try await read(expected, requested)
            if await self.reads == 2 {
                await MainActor.run {
                    let pause = run.startedAt + .milliseconds(1)
                    run.setPaused(true, spokenAt: pause)
                    if let mode { run.changeView(mode, spokenAt: pause + .milliseconds(1)) }
                    run.setPaused(false, spokenAt: pause + .milliseconds(2))
                }
            }
            return snapshot
        }
        return desktop
    }

    private func read(expected: CuaDriver.Window?, mode: CalendarToolbar.ViewMode) throws -> CalendarToolbar {
        let frame = CGRect(x: 0, y: 0, width: 800, height: 600)
        let id: CGWindowID = scenario == .changedWindow && reads >= 1 ? 2 : 1
        let window = CuaDriver.Window(pid: 4001, id: id, frame: frame)
        if let expected, expected != window {
            rejectedWindow = true
            throw AgentSession.Stop.stale
        }
        reads += 1
        let lastView = pressed.last { $0 != .today }
        let selected = !settling && scenario != .unchanged &&
            (lastView == .view(mode) || (lastView == nil && scenario == .alreadyMonth && mode == .month))
        settling = false
        let toolbar = AXHandle(element: AXUIElementCreateApplication(4002))
        let viewButton = AXHandle(element: AXUIElementCreateApplication(scenario == .replaced && reads >= 2 ? 4005 : 4003))
        let todayButton = AXHandle(element: AXUIElementCreateApplication(4004))
        let viewFrame = CGRect(x: scenario == .moved && reads >= 2 ? 80 : 50, y: 10, width: 60, height: 24)
        return CalendarToolbar(mode: mode, window: window, owner: owner, buttons: [
            .view(mode): .init(handle: viewButton, container: toolbar, role: "AXRadioButton", frame: viewFrame, selected: selected),
            .today: .init(handle: todayButton, container: toolbar, role: "AXButton", frame: CGRect(x: 200, y: 10, width: 60, height: 24), selected: false)
        ])
    }

    private func press(_ action: CalendarToolbar.Control) throws {
        pressed.append(action)
        settling = scenario == .delayed
        if scenario == .failedPost { throw AgentSession.Stop.failed }
    }
}

@MainActor @Suite struct CalendarNavigationTests {
    // The opt-in check never activates Calendar or presses a control.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["MERCURY_TEST_CALENDAR_AX"] == "1"))
    func installedCalendarControls() throws {
        let app = try #require(NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.iCal").first)
        let pid = app.processIdentifier
        let window = try #require(Accessibility.attribute(AXUIElementCreateApplication(pid), kAXMainWindowAttribute) as AXUIElement?)
        let frame = try #require(ElementCollector.frame(of: window))
        // A hidden window has no on-screen ID. Only exercise discovery, never delivery.
        let identity = CuaDriver.Window(pid: pid, id: kCGNullWindowID, frame: frame)
        for mode in CalendarToolbar.ViewMode.allCases {
            let first = try CalendarToolbar.scan(window: identity, focused: window, mode: mode)
            let second = try CalendarToolbar.scan(window: identity, focused: window, mode: mode)
            #expect(first.matches(second))
            for control in mode.controls {
                let button = try #require(first.buttons[control])
                var actions: CFArray?
                #expect(AXUIElementCopyActionNames(button.handle.element, &actions) == .success)
                #expect((actions as? [String])?.contains("AXPress") == true)
            }
        }
    }

    @Test func navigationRequiresSeparateOptInAndAddressedVoice() async throws {
        let defaults = try #require(UserDefaults(suiteName: UUID().uuidString))
        let scene = DesktopScene()
        scene.window(1, ["Show today in month view"])
        let app = scene.model(listeningDefaults: defaults)
        app.voiceSimulationEnabled = true
        let command = "Mercury, task show today in month view"
        await app.dispatchAcceptedTranscript(command, addressedVoice: true, spokenAt: .now)
        #expect(app.feedback?.result.contains("Enable Calendar navigation") == true)
        app.voiceSimulationEnabled = false
        app.calendarNavigationEnabled = true
        await app.dispatchAcceptedTranscript(command)
        await app.dispatchAcceptedTranscript("task show today in month view", addressedVoice: true, spokenAt: .now)
        #expect(app.history.count == 1)
        await app.dispatchAcceptedTranscript(command, addressedVoice: true, spokenAt: .now)
        #expect(app.feedback?.result.contains("Focus Apple Calendar") == true)
        #expect(app.calendarNavigation == nil && scene.events.isEmpty)
    }

    private let launchCommand = "Mercury, task open Calendar and show today in month view"

    private func speak(_ text: String, to app: AppModel) async {
        await InputInterlock.$current.withValue(InputInterlock()) {
            await app.dispatchAcceptedTranscript(text, addressedVoice: true, spokenAt: .now)
        }
    }

    private func waitFor(_ ready: () async -> Bool) async throws {
        let limit = ContinuousClock.now + .seconds(3)
        while !(await ready()) {
            try #require(ContinuousClock.now < limit)
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    private let scheduleLunch = "Mercury, task open Calendar and schedule lunch with Sam tomorrow at noon"

    @Test func scheduleRequiresBothPermissionsAndAValidDraft() async throws {
        let scene = DesktopScene()
        var desktop = await NavigationFixture().desktop
        desktop.open = { _, _ in
            Issue.record("Unauthorized Calendar activation")
            throw ActionExecutor.Failure.interrupted
        }
        scene.calendar = (desktop, NavigationProvider([]))
        let app = scene.model(listeningDefaults: try #require(UserDefaults(suiteName: UUID().uuidString)))
        app.calendarNavigationEnabled = true
        await speak(scheduleLunch, to: app)
        #expect(app.calendarDraft == nil)
        app.calendarNavigationEnabled = false
        app.calendarDraftEnabled = true
        await speak(scheduleLunch, to: app)
        #expect(app.calendarDraft == nil)
        app.calendarNavigationEnabled = true
        await speak(scheduleLunch + " and send it", to: app)
        #expect(app.calendarDraft == nil)
        await InputInterlock.$current.withValue(InputInterlock()) {
            await app.dispatchAcceptedTranscript(scheduleLunch, addressedVoice: false, spokenAt: .now)
        }
        #expect(app.calendarDraft == nil && app.calendarNavigation == nil && scene.events.isEmpty)
    }

    // Run the real recognizer and wake gate without microphone input or a live event store.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["MERCURY_TEST_CALENDAR_SPEECH"] == "1"))
    func spokenSchedulingWorkflow() async throws {
        let scene = DesktopScene()
        var desktop = await NavigationFixture().desktop
        desktop.open = { _, _ in
            scene.events.append("open")
            return .init(pid: 4001, id: 1, frame: CGRect(x: 0, y: 0, width: 800, height: 600))
        }
        scene.calendar = (desktop, NavigationProvider([]))
        let defaults = try #require(UserDefaults(suiteName: UUID().uuidString))
        defaults.set(true, forKey: "requireWakeWord")
        let app = scene.model(listeningDefaults: defaults)
        app.calendarDraftEnabled = true
        app.calendarNavigationEnabled = true
        let engine = try await cachedHoldEngine(speculation: true)
        func hear(_ phrase: String) async throws {
            let samples = try syntheticAudio("Samantha", phrase)
            let id = UUID()
            await engine.beginHold(id)
            await engine.process(samples)
            await engine.endHold(id)
            for await event in engine.events {
                await app.handle(event)
                switch event {
                case .transcript(_, _, _, let owner, _, _):
                    try #require(owner == id)
                    return
                case .failed(let message, _): Issue.record("Recognition failed: \(message)"); return
                default: continue
                }
            }
        }
        try await hear(scheduleLunch)
        let review = try #require(app.calendarDraft)
        defer { review.stop() }
        try await waitFor { !review.openingCalendar }
        #expect(review.draft.title == "Lunch with Sam" && review.canExport)
        let noon = try #require(review.draft.start)
        try await hear("Mercury, change time to one PM")
        #expect(review.draft.start == noon.addingTimeInterval(3600))
        try await hear("Mercury, stop task")
        #expect(app.calendarDraft == nil && scene.events == ["open"])
    }

    enum Scheduling: CaseIterable { case review, stop, takeover, disable, failed, denied, interrupted }

    @Test(arguments: Scheduling.allCases)
    func launchAndSchedule(_ scenario: Scheduling) async throws {
        let scene = DesktopScene()
        let fixture = NavigationFixture()
        var desktop = await fixture.desktop
        let (release, gate) = AsyncStream<Void>.makeStream()
        defer { gate.finish() }
        desktop.open = { token, _ in
            scene.events.append("launch Calendar")
            for await _ in release { break }
            if scenario == .takeover { token.interrupt() }
            if scenario == .denied { throw ActionExecutor.Failure.needsAccessibility }
            if scenario == .interrupted { throw ActionExecutor.Failure.interrupted }
            if scenario == .failed { throw ActionExecutor.Failure.targetChanged }
            return .init(pid: 4001, id: 1, frame: CGRect(x: 0, y: 0, width: 800, height: 600))
        }
        scene.calendar = (desktop, NavigationProvider([]))
        let app = scene.model(listeningDefaults: try #require(UserDefaults(suiteName: UUID().uuidString)))
        app.calendarDraftEnabled = true
        app.calendarNavigationEnabled = true
        await speak(scheduleLunch, to: app)
        let review = try #require(app.calendarDraft)
        defer { review.stop() }
        try await waitFor { !scene.events.isEmpty }
        #expect(review.openingCalendar && !review.canExport)
        review.commit(revision: review.draft.revision) { _ in Issue.record("Export during activation") }
        switch scenario {
        case .stop: await speak("Mercury, stop task", to: app)
        case .disable: app.calendarNavigationEnabled = false
        case .review:
            await speak("Mercury, change name to Alex", to: app)
            await speak("Mercury, pause task", to: app)
        default: break
        }
        gate.finish()
        try await waitFor { !review.openingCalendar }
        #expect(scene.events == ["launch Calendar"])
        #expect(await fixture.reads == 0)
        if scenario == .review {
            #expect(review.draft.paused && !review.canExport)
            await speak("Mercury, resume task", to: app)
            #expect(review.canExport && review.draft.title == "Lunch with Alex")
            var saved: [String] = []
            let writer = CalendarEventWriter(requestAccess: { true }, save: { saved.append($0.title); return .saved })
            await review.prepareCalendar(revision: review.draft.revision, using: writer)?.value
            guard case .confirming(let id) = review.calendarStep else { Issue.record("Missing approval"); return }
            #expect(saved.isEmpty)
            review.confirmCalendar(id)
            #expect(saved == ["Lunch with Alex"] && app.calendarDraft == nil)
        } else {
            #expect(app.calendarDraft == nil && !review.canExport)
            switch scenario {
            case .failed: #expect(app.feedback?.result.contains("bring Apple Calendar") == true)
            case .denied: #expect(app.feedback?.result.contains("Accessibility") == true)
            default: #expect(app.feedback?.result == "Calendar draft discarded.")
            }
        }
    }

    enum Launch: CaseIterable { case resume, stop, mute, takeover, otherWindow, activationFailed, alreadyFocused }

    @Test(arguments: Launch.allCases)
    func voiceWorkflow(_ scenario: Launch) async throws {
        let scene = DesktopScene()
        scene.window(1, ["Mail", "Stop", "Calendar"])
        let fixture = NavigationFixture()
        var desktop = await fixture.desktop
        let (release, gate) = AsyncStream<Void>.makeStream()
        defer { gate.finish() }
        var waitingForResume = false
        desktop.pauseTick = {
            waitingForResume = true
            try await Task.sleep(for: .milliseconds(5))
            return .now
        }
        var launchToken: InputInterlock?
        desktop.open = { token, _ in
            scene.events.append("launch Calendar")
            launchToken = token
            for await _ in release { break }
            if scenario == .activationFailed { throw ActionExecutor.Failure.targetChanged }
            return .init(pid: 4001, id: scenario == .otherWindow ? 9 : 1,
                         frame: CGRect(x: 0, y: 0, width: 800, height: 600))
        }
        let deliver = desktop.press
        desktop.press = { snapshot, action, token, deadline in
            await MainActor.run { scene.events.append(action.label) }
            try await deliver(snapshot, action, token, deadline)
        }
        let provider = NavigationProvider(["10", "21"])
        scene.calendar = (desktop, provider)
        let defaults = try #require(UserDefaults(suiteName: UUID().uuidString))
        let app = scene.model(listeningDefaults: defaults)
        app.calendarNavigationEnabled = true
        let focused = scenario == .alreadyFocused
        await speak(focused ? "Mercury, task show today in month view" : launchCommand, to: app)
        let run = try #require(app.calendarNavigation)
        defer { run.stop() }
        if !focused {
            try await waitFor { launchToken != nil }
            switch scenario {
            case .resume:
                await speak("Mercury, pause task", to: app)
                gate.finish()
                try await waitFor { waitingForResume }
                #expect(await fixture.reads == 0)
                await speak("Mercury, click Mail", to: app)
                await speak("resume task", to: app)
                #expect(run.paused && scene.events == ["launch Calendar"])
                let reply = await app.observeForMCP { Issue.record("Observed while paused"); return .unavailable }
                guard case .busy = reply else { Issue.record("Expected busy"); return }
                await speak("Mercury, resume task", to: app)
                #expect(!run.paused)
            case .stop: await speak("Mercury, stop task", to: app)
            case .mute: await speak("Mercury, mute", to: app)
            case .takeover: launchToken?.interrupt()
            case .otherWindow, .activationFailed, .alreadyFocused: break
            }
            gate.finish()
        }
        try await waitFor { app.calendarNavigation == nil }
        await run.worker?.value
        if focused || scenario == .resume {
            #expect(scene.events == (focused ? ["Month", "Today"] : ["launch Calendar", "Month", "Today"]))
            #expect(app.feedback?.succeeded == true)
        } else {
            #expect(scene.events == ["launch Calendar"])
            #expect(app.feedback?.succeeded == false)
            if scenario == .activationFailed {
                #expect(app.feedback?.result.contains("bring Apple Calendar forward") == true)
            }
            #expect(await fixture.rejectedWindow == (scenario == .otherWindow))
            #expect(await fixture.reads == 0)
            #expect(await provider.remaining == 2)
            #expect(await fixture.pressed.isEmpty)
        }
    }

    @Test(arguments: [CalendarToolbar.ViewMode.day, .week])
    func requestedViewControlsNavigation(_ mode: CalendarToolbar.ViewMode) async throws {
        let scene = DesktopScene()
        let fixture = NavigationFixture(.delayed)
        var desktop = await fixture.desktop
        desktop.open = { _, _ in
            scene.events.append("launch Calendar")
            return .init(pid: 4001, id: 1, frame: CGRect(x: 0, y: 0, width: 800, height: 600))
        }
        scene.calendar = (desktop, NavigationProvider(["10", "21"], mode: mode))
        let app = scene.model(listeningDefaults: try #require(UserDefaults(suiteName: UUID().uuidString)))
        app.calendarNavigationEnabled = true
        let prefix = mode == .day ? "task open Calendar and show" : "task show"
        await speak("Mercury, " + prefix + " today in " + mode.rawValue + " view", to: app)
        let run = try #require(app.calendarNavigation)
        defer { run.stop() }
        try await waitFor { app.calendarNavigation == nil }
        #expect(app.feedback?.succeeded == true)
        #expect(scene.events == (mode == .day ? ["launch Calendar"] : []))
        #expect(await fixture.pressed == [.view(mode), .today])
    }

    @Test func vocabularyCannotInventOrReplaceViewCorrections() {
        let correction = "Mercury, change to week view"
        let label = "Mercury, Weekly review"
        #expect(SpeechEngine.rescoredTranscript(raw: label, candidate: correction) == label)
        #expect(SpeechEngine.rescoredTranscript(raw: correction, candidate: label) == correction)
    }

    @Test func correctViewDuringVoicePause() async throws {
        let scene = DesktopScene()
        let fixture = NavigationFixture()
        let (stream, gate) = AsyncStream<Void>.makeStream()
        defer { gate.finish() }
        let provider = NavigationProvider(["10", "20", "31"], mode: .week, revisedAfter: 2) { id in
            if id == "10" {
                for await _ in stream { break }
            }
        }
        scene.calendar = (await fixture.desktop, provider)
        let app = scene.model(listeningDefaults: try #require(UserDefaults(suiteName: UUID().uuidString)))
        app.calendarNavigationEnabled = true
        await speak("Mercury, task show today in month view", to: app)
        let run = try #require(app.calendarNavigation)
        defer { run.stop() }
        try await waitFor { await provider.remaining == 2 }
        let old = ContinuousClock.now
        await speak("Mercury, pause task", to: app)
        await speak("change to day view", to: app)
        await speak("Mercury, change to week view and send", to: app)
        #expect(run.mode == .month)
        await speak("Mercury, change to week view", to: app)
        await app.dispatchAcceptedTranscript("Mercury, change to day view", addressedVoice: true, spokenAt: old)
        #expect(run.paused && run.mode == .week)
        gate.finish()
        await speak("Mercury, resume task", to: app)
        try await waitFor { app.calendarNavigation == nil }
        #expect(app.feedback?.succeeded == true)
        #expect(await fixture.pressed == [.view(.week), .today])
    }

    @Test func correctionRetiresTodayProposalAfterViewPress() async throws {
        let fixture = NavigationFixture()
        let run = CalendarNavigation(token: InputInterlock())
        let provider = NavigationProvider(["10", "21", "30", "41"], mode: .day, revisedAfter: 2) { id in
            if id == "21" { await run.changeView(.day, spokenAt: .now) }
        }
        var desktop = await fixture.desktop
        let press = desktop.press
        desktop.press = { snapshot, action, token, deadline in
            if action == .today { await run.changeView(.week, spokenAt: .now) }
            try await press(snapshot, action, token, deadline)
        }
        try await run.navigate(provider: provider, desktop: desktop) { _ in }
        #expect(run.mode == .day)
        #expect(await fixture.pressed == [.view(.month), .view(.day), .today])
    }

    @Test func idleCorrectionsCannotSwitchApps() async throws {
        let app = DesktopScene().model(listeningDefaults: try #require(UserDefaults(suiteName: UUID().uuidString)))
        func consumed(_ text: String) async -> Bool {
            await app.routeVoiceTask(text, addressedVoice: true, spokenAt: .now)
        }
        #expect(await !consumed("change to week view"))
        app.calendarNavigationEnabled = true
        #expect(await consumed("Mercury, change to week view"))
        #expect(await consumed("change to day view"))
        #expect(await !consumed("change to Mail"))
        #expect(await !consumed("change to weekly review"))
    }

    @Test func wrongViewCannotAuthorizeToday() async throws {
        let fixture = NavigationFixture(.alreadyMonth)
        let run = CalendarNavigation(token: InputInterlock())
        let provider = NavigationProvider(["11"])
        var desktop = await fixture.desktop
        let read = desktop.read
        desktop.read = { window, mode in
            let first = await fixture.reads == 0
            return try await read(window, first ? mode : .week)
        }
        await #expect(throws: AgentSession.Stop.stale) {
            try await run.navigate(provider: provider, desktop: desktop) { _ in }
        }
        #expect(await provider.remaining == 0)
        #expect(await fixture.pressed.isEmpty)
    }

    @Test func launchRequiresExactAddressedOptIn() async throws {
        let scene = DesktopScene()
        let fixture = NavigationFixture()
        var desktop = await fixture.desktop
        desktop.open = { _, _ in
            Issue.record("Unexpected activation")
            throw AgentSession.Stop.failed
        }
        scene.calendar = (desktop, NavigationProvider([]))
        let app = scene.model(listeningDefaults: try #require(UserDefaults(suiteName: UUID().uuidString)))
        await speak(launchCommand, to: app)
        #expect(app.calendarNavigation == nil)
        app.calendarNavigationEnabled = true
        let priorCount = app.history.count
        await InputInterlock.$current.withValue(InputInterlock()) {
            await app.dispatchAcceptedTranscript(launchCommand, addressedVoice: false, spokenAt: .now)
        }
        #expect(app.calendarNavigation == nil && app.history.count == priorCount)
        await speak("task open calendar and show today in month view", to: app)
        await speak(launchCommand + " and send an invitation", to: app)
        await speak("Mercury, task open Calendar and show today in year view", to: app)
        #expect(app.calendarNavigation == nil && scene.events.isEmpty)
        #expect(SpeechEngine.rescoredTranscript(raw: "click Calendar", candidate: launchCommand) == "click Calendar")
        #expect(SpeechEngine.rescoredTranscript(raw: launchCommand, candidate: "click Calendar") == launchCommand)
    }

    @Test(arguments: NavigationFixture.Scenario.allCases)
    func observeBeforeAndAfterEachPress(_ scenario: NavigationFixture.Scenario) async throws {
        let fixture = NavigationFixture(scenario)
        let provider = NavigationProvider(scenario == .alreadyMonth ? ["11"] : ["10", "21"])
        let token = InputInterlock()
        let desktop = await fixture.desktop
        do {
            try await CalendarNavigation(token: token).navigate(provider: provider, desktop: desktop) { _ in
                if scenario == .takeover { token.interrupt() }
            }
            #expect(scenario == .normal || scenario == .delayed || scenario == .alreadyMonth)
        } catch {
            #expect(scenario != .normal && scenario != .delayed && scenario != .alreadyMonth)
        }
        let presses = await fixture.pressed
        switch scenario {
        case .normal, .delayed:
            #expect(presses == [.view(.month), .today])
        case .alreadyMonth: #expect(presses == [.today])
        case .unchanged, .failedPost: #expect(presses == [.view(.month)])
        default: #expect(presses.isEmpty)
        }
    }

    @Test func pauseDuringInferenceRequiresNewProposal() async throws {
        let fixture = NavigationFixture()
        let run = CalendarNavigation(token: InputInterlock())
        let provider = NavigationProvider(["10", "21", "31"]) { id in
            guard id == "21" else { return }
            await MainActor.run {
                let pause = run.startedAt + .milliseconds(1)
                run.setPaused(true, spokenAt: pause)
                run.setPaused(false, spokenAt: run.startedAt)
                #expect(run.paused)
                run.setPaused(false, spokenAt: pause + .milliseconds(1))
                #expect(!run.paused)
            }
        }
        try await run.navigate(provider: provider, desktop: await fixture.desktop) { _ in }
        #expect(await fixture.pressed == [.view(.month), .today])
        #expect(await provider.remaining == 0)
    }

    @Test func changedWindowDuringPauseBlocksDelivery() async throws {
        let fixture = NavigationFixture(.changedWindow)
        let run = CalendarNavigation(token: InputInterlock())
        let provider = NavigationProvider(["10", "20"]) { id in
            guard id == "10" else { return }
            await MainActor.run {
                run.setPaused(true, spokenAt: .now)
                run.setPaused(false, spokenAt: .now)
            }
        }
        do {
            try await run.navigate(provider: provider, desktop: await fixture.desktop) { _ in }
            Issue.record("Resumed in a different window")
        } catch AgentSession.Stop.stale {}
        #expect(await provider.remaining == 1)
        #expect(await fixture.pressed.isEmpty)
    }

    @Test func pauseDuringFinalReadRetiresChoice() async throws {
        let fixture = NavigationFixture()
        let run = CalendarNavigation(token: InputInterlock())
        let desktop = await fixture.pausingBeforeFirstPress(run)
        let provider = NavigationProvider(["10", "20", "31"])
        try await run.navigate(provider: provider, desktop: desktop) { _ in }
        #expect(await fixture.pressed == [.view(.month), .today])
        #expect(await provider.remaining == 0)
    }

    @Test(arguments: [true, false])
    func pauseAtDeliveryRetriesOnlyKnownSkips(skipped: Bool) async throws {
        let fixture = NavigationFixture()
        let run = CalendarNavigation(token: InputInterlock())
        var desktop = await fixture.desktop
        let deliver = desktop.press
        desktop.press = { snapshot, action, token, deadline in
            if await fixture.reads == 2 {
                await MainActor.run {
                    run.setPaused(true, spokenAt: .now)
                    run.setPaused(false, spokenAt: .now)
                }
                try #require(Task.isCancelled)
                if skipped { throw ActionExecutor.CalendarPressSkipped() }
                // Calendar may have applied the press despite returning an error.
                try await deliver(snapshot, action, token, deadline)
                throw ActionExecutor.Failure.pressFailed(.cannotComplete)
            }
            try await deliver(snapshot, action, token, deadline)
        }
        let provider = NavigationProvider(["10", "20", "31"])
        do {
            try await run.navigate(provider: provider, desktop: desktop) { _ in }
            #expect(skipped)
        } catch ActionExecutor.Failure.pressFailed(.cannotComplete) {
            #expect(!skipped)
        }
        #expect(await fixture.pressed == (skipped ? [.view(.month), .today] : [.view(.month)]))
        #expect(await provider.remaining == (skipped ? 0 : 2))
    }

    @Test func parentCancellationDuringDeliveryDoesNotLeakSkip() async throws {
        let fixture = NavigationFixture()
        let run = CalendarNavigation(token: InputInterlock())
        let (started, signal) = AsyncStream<Void>.makeStream()
        var desktop = await fixture.desktop
        desktop.press = { _, _, _, _ in
            signal.yield()
            do { try await Task.sleep(for: .seconds(5)) }
            catch is CancellationError { throw ActionExecutor.CalendarPressSkipped() }
            Issue.record("Parent cancellation did not reach the press")
        }
        let worker = Task {
            defer { signal.finish() }
            try await run.navigate(provider: NavigationProvider(["10"]), desktop: desktop) { _ in }
        }
        for await _ in started { break }
        worker.cancel()
        do {
            try await worker.value
            Issue.record("Navigation ignored cancellation")
        } catch is CancellationError {}
    }

    @Test func repeatedPausesCannotResetStepBudget() async throws {
        let fixture = NavigationFixture()
        let run = CalendarNavigation(token: InputInterlock())
        let provider = NavigationProvider(Array(repeating: "10", count: AgentSession.stepLimit)) { _ in
            await MainActor.run {
                run.setPaused(true, spokenAt: .now)
                run.setPaused(false, spokenAt: .now)
            }
        }
        do {
            try await run.navigate(provider: provider, desktop: await fixture.desktop) { _ in }
            Issue.record("Pause reset the step limit")
        } catch AgentSession.Stop.stepLimit {}
        #expect(await provider.remaining == 0)
        #expect(await fixture.pressed.isEmpty)
    }

    @Test func pausedTaskStillExpires() async throws {
        let fixture = NavigationFixture()
        let run = CalendarNavigation(token: InputInterlock())
        var desktop = await fixture.desktop
        run.setPaused(true, spokenAt: .now)
        desktop.pauseTick = {
            try #require(run.paused)
            return run.startedAt + .seconds(90)
        }
        do {
            try await run.navigate(provider: NavigationProvider([]), desktop: desktop) { _ in }
            Issue.record("Pause extended deadline")
        } catch AgentSession.Stop.expired {}
        #expect(run.paused)
        #expect(await fixture.pressed.isEmpty)
    }

    @Test func takeoverDuringFinalReadPreventsSecondPress() async throws {
        let fixture = NavigationFixture()
        let token = InputInterlock()
        var desktop = await fixture.desktop
        let read = desktop.read
        desktop.read = { expected, mode in
            let snapshot = try await read(expected, mode)
            if await fixture.reads == 4 { token.interrupt() }
            return snapshot
        }
        do {
            try await CalendarNavigation(token: token).navigate(provider: NavigationProvider(["10", "21"]), desktop: desktop) { _ in }
            Issue.record("Takeover was ignored")
        } catch ActionExecutor.Failure.interrupted {}
        #expect(await fixture.pressed == [.view(.month)])
    }

    @Test func invalidRepliesRecoverWithFreshIDsWithoutReplayingPresses() async throws {
        let fixture = NavigationFixture()
        let run = CalendarNavigation(token: InputInterlock())
        // A valid Month choice breaks the failure streak. Its ID cannot
        // authorize the next action, so Today also needs a fresh proposal.
        let provider = NavigationProvider(["malformed", "20", "20", "41"])
        try await run.navigate(provider: provider, desktop: await fixture.desktop) { _ in }
        #expect(await fixture.pressed == [.view(.month), .today])
        #expect(await provider.remaining == 0)
    }

    @Test func changedToolbarPreventsSecondProposal() async throws {
        let fixture = NavigationFixture(.replaced)
        let provider = NavigationProvider(["999", "20"])
        let run = CalendarNavigation(token: InputInterlock())
        await #expect(throws: AgentSession.Stop.stale) {
            try await run.navigate(provider: provider, desktop: fixture.desktop) { _ in }
        }
        #expect(await provider.remaining == 1)
        #expect(await fixture.pressed.isEmpty)
    }

    @Test(arguments: ["none", "11", "999", "remote", "expired"])
    func rejectedBeforeDelivery(_ mode: String) async {
        let fixture = NavigationFixture()
        let provider = NavigationProvider([mode, "10", "30"], locality: mode == "remote" ? .network(host: "example.com") : .managedLocal)
        let start = ContinuousClock.now - .seconds(mode == "expired" ? 91 : 0)
        do {
            try await CalendarNavigation(token: InputInterlock(), start: start).navigate(provider: provider, desktop: await fixture.desktop) { _ in }
            Issue.record("Unexpected navigation")
        } catch let reason as AgentSession.Stop {
            let expected: AgentSession.Stop = mode == "remote" ? .failed : mode == "expired" ? .expired : .stalled
            #expect(reason == expected)
        } catch { Issue.record("Unexpected failure: \(error)") }
        #expect(await fixture.pressed.isEmpty)
        if mode == "remote" || mode == "expired" { #expect(await fixture.reads == 0) }
        else { #expect(await provider.remaining == (mode == "999" ? 1 : 2)) }
    }
}
