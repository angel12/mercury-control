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

    init(_ ids: [String], locality: ModelLocality = .managedLocal) {
        self.ids = ids
        self.locality = locality
    }

    func complete(_ request: ModelRequest) async throws -> String {
        #expect(request.imagePNG == nil && request.jsonSchema != nil)
        #expect(request.prompt.contains("Month") && request.prompt.contains("Today"))
        let id = try #require(ids.first)
        ids.removeFirst()
        return #"{"target":"\#(id)"}"#
    }
}

/// No live Accessibility reads or posts. The same fixture accepts the installed
/// managed model in the opt-in runtime test.
actor NavigationFixture {
    enum Scenario: CaseIterable { case normal, alreadyMonth, changedWindow, moved, takeover, unchanged, failedPost }
    let scenario: Scenario
    private(set) var reads = 0
    private(set) var pressed: [CalendarToolbar.Control] = []
    private let owner = AXHandle(element: AXUIElementCreateApplication(4001))

    init(_ scenario: Scenario = .normal) { self.scenario = scenario }

    var desktop: CalendarNavigation.Desktop {
        .init(read: { await self.read() }, press: { _, action, _, _ in try await self.press(action) })
    }

    private func read() -> CalendarToolbar {
        reads += 1
        let frame = CGRect(x: 0, y: 0, width: 800, height: 600)
        let id: CGWindowID = scenario == .changedWindow && reads >= 2 ? 2 : 1
        let selected = scenario == .alreadyMonth || (scenario != .unchanged && pressed.contains(.month))
        let month = CGRect(x: scenario == .moved && reads >= 2 ? 80 : 50, y: 10, width: 60, height: 24)
        return CalendarToolbar(window: .init(pid: 4001, id: id, frame: frame), owner: owner, buttons: [
            .month: .init(handle: owner, role: "AXRadioButton", frame: month, selected: selected),
            .today: .init(handle: owner, role: "AXButton", frame: CGRect(x: 200, y: 10, width: 60, height: 24), selected: false)
        ])
    }

    private func press(_ action: CalendarToolbar.Control) throws {
        pressed.append(action)
        if scenario == .failedPost { throw AgentSession.Stop.failed }
    }
}

@MainActor @Suite struct CalendarNavigationTests {
    @Test func navigationRequiresSeparateOptInAndAddressedVoice() async throws {
        let defaults = try #require(UserDefaults(suiteName: UUID().uuidString))
        let scene = DesktopScene()
        scene.window(1, ["Show today in month view"])
        let app = scene.model(listeningDefaults: defaults)
        app.voiceSimulationEnabled = true
        let command = "Mercury, task show today in month view"
        await app.dispatchAcceptedTranscript(command, addressedVoice: true, spokenAt: .now)
        #expect(app.feedback?.result.contains("Enable Calendar navigation") == true)
        app.calendarNavigationEnabled = true
        await app.dispatchAcceptedTranscript(command)
        await app.dispatchAcceptedTranscript("task show today in month view", addressedVoice: true, spokenAt: .now)
        #expect(app.history.count == 1)
        await app.dispatchAcceptedTranscript(command, addressedVoice: true, spokenAt: .now)
        #expect(app.feedback?.result.contains("Focus Apple Calendar") == true)
        #expect(app.calendarNavigation == nil && scene.events.isEmpty)
    }

    @Test(arguments: NavigationFixture.Scenario.allCases)
    func observeBeforeAndAfterEachPress(_ scenario: NavigationFixture.Scenario) async throws {
        let fixture = NavigationFixture(scenario)
        let provider = NavigationProvider(scenario == .alreadyMonth ? ["11"] : ["10", "21"])
        let token = InputInterlock()
        let desktop = await fixture.desktop
        do {
            try await CalendarNavigation.navigate(provider: provider, desktop: desktop, token: token, start: .now) { _ in
                if scenario == .takeover { token.interrupt() }
            }
            #expect(scenario == .normal || scenario == .alreadyMonth)
        } catch {
            #expect(scenario != .normal && scenario != .alreadyMonth)
        }
        let presses = await fixture.pressed
        switch scenario {
        case .normal:
            #expect(presses == [.month, .today])
            #expect(await fixture.reads == 5)
        case .alreadyMonth: #expect(presses == [.today])
        case .unchanged, .failedPost: #expect(presses == [.month])
        default: #expect(presses.isEmpty)
        }
    }

    @Test func takeoverDuringFinalReadPreventsSecondPress() async throws {
        let fixture = NavigationFixture()
        let token = InputInterlock()
        var desktop = await fixture.desktop
        let read = desktop.read
        desktop.read = {
            let snapshot = try await read()
            if await fixture.reads == 4 { token.interrupt() }
            return snapshot
        }
        do {
            try await CalendarNavigation.navigate(provider: NavigationProvider(["10", "21"]), desktop: desktop,
                                                  token: token, start: .now) { _ in }
            Issue.record("Takeover was ignored")
        } catch ActionExecutor.Failure.interrupted {}
        #expect(await fixture.pressed == [.month])
    }

    @Test(arguments: ["none", "11", "999", "remote", "expired"])
    func rejectedBeforeDelivery(_ mode: String) async {
        let fixture = NavigationFixture()
        let provider = NavigationProvider([mode], locality: mode == "remote" ? .network(host: "example.com") : .managedLocal)
        let start = ContinuousClock.now - .seconds(mode == "expired" ? 91 : 0)
        do {
            try await CalendarNavigation.navigate(provider: provider, desktop: await fixture.desktop,
                                                  token: InputInterlock(), start: start) { _ in }
            Issue.record("Unexpected navigation")
        } catch {}
        #expect(await fixture.pressed.isEmpty)
        if mode == "remote" || mode == "expired" { #expect(await fixture.reads == 0) }
    }
}
