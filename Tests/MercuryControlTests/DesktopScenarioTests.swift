import ApplicationServices
import Foundation
import MercuryCore
import Testing
@testable import MercuryControl

/// The scene owns all OS effects. No AppModel.start(), microphone, AX reads or model helper.
@MainActor
final class DesktopScene: TargetScorer {
    var windows: [Int: [ScreenElement]] = [:]
    var keyboard: KeyboardDriver?
    var invitee: InviteeField.Driver?
    var apps: WindowDriver?
    var focused: [String] = []
    var onLookup: (() -> Void)?
    var navigated: [String] = []
    var installed: [String] = []
    var calendar: (desktop: CalendarNavigation.Desktop, provider: any ModelProvider)?
    var focus = 1
    var field = 7000
    var draft = "Hello"
    var selection: NSRange?
    var secure = false
    var defaultID: Int?
    var shortcut: Command?
    var appID = "fixture"
    var confirmClicks = true
    var onObservation: (() -> Void)?
    var time = ContinuousClock.now
    var fireTimeout = false
    var targetAccess = InputInterlock()
    var beforePress: (() -> Void)?
    var targetProvider: (any ModelProvider)?
    var scoringError: (any Error)?
    var scores: [String: Double] = [:]
    var events: [String] = []
    var requests: [Arbiter.Request] = []
    var delivered: [Int] = []
    var afterClick: [Int: Int] = [:]

    func window(_ id: Int, _ labels: [String]) {
        windows[id] = labels.enumerated().map { index, label in
            ScreenElement(id: index + 1, role: "AXButton", label: label,
                          frame: CGRect(x: 10, y: index * 80, width: 150, height: 30))
        }
    }

    func choose(_ request: Arbiter.Request, timeout: TimeInterval) async throws
        -> (probabilities: [String: Double], ms: Int) {
        requests.append(request)
        events.append("score")
        if let scoringError { throw scoringError }
        return (scores, 0)
    }

    func snapshot() -> ScreenSnapshot? {
        guard let elements = windows[focus] else { return nil }
        let owner = AXUIElementCreateApplication(pid_t(5000 + focus))
        let handles = Dictionary(uniqueKeysWithValues: elements.map {
            ($0.id, AXHandle(element: AXUIElementCreateApplication(pid_t(6000 + $0.id)), window: owner))
        })
        return ScreenSnapshot(elements: elements, handles: handles, navigationIDs: [], appName: "Fixture",
                              windowFrame: CGRect(x: 0, y: 0, width: 600, height: 600),
                              takenAt: Date(), duration: 0, sourceWindow: AXHandle(element: owner))
    }

    func model(listeningDefaults: UserDefaults = .standard, earlyMatching: Bool = false,
               t3: T3Connection = T3Connection()) -> AppModel {
        AppModel(desktop: ClickDesktop(trusted: { true }, snapshot: { [self] in
            onObservation?()
            events.append("observe \(focus)")
            return snapshot()
        }, navigate: { [self] name, _ in
            if apps == nil { Issue.record("Unexpected navigation") }
            navigated.append(name)
        }, press: { [self] target, handle, confirmed, _ in
            events.append("attempt \(target.id) confirmed=\(confirmed)")
            let focused = AXUIElementCreateApplication(pid_t(5000 + focus))
            let owner = handle.window
            _ = try ActionExecutor.checkedPress(handle, focused: focused, owner: owner) {
                beforePress?()
                try ActionExecutor.checkInput()
                delivered.append(target.id)
                return .success
            }
            focus = afterClick[target.id] ?? focus
            return "Pressed"
        }, scoring: { (self, .decide) }, confirmRiskyClicks: { self.confirmClicks }, context: { [self] _, handle in
            guard let owner = handle.window else { return nil }
            let button = defaultID.flatMap { snapshot()?.handles[$0] }
            let focus = KeyboardFocus(window: AXHandle(element: owner), input: AXHandle(element: AXUIElementCreateApplication(pid_t(field))),
                                      pid: 5000, app: appID, role: "AXTextArea", secure: secure,
                                      button: button == nil ? nil : "Delete", title: nil, document: nil, value: draft,
                                      inputDescription: nil, defaultControl: button, selection: selection)
            return ControlContext(focus: focus, shortcut: shortcut)
        }, now: { self.time },
           waitUntil: { [self] deadline in
               guard fireTimeout else { throw CancellationError() }
               time = deadline
           }, calendar: calendar, invitee: invitee, windows: apps, keyboard: keyboard,
           managedTargetAccess: { self.targetAccess }, managedTargetProvider: { [self] in
               guard let targetProvider else { throw ModelError.unavailable }
               return targetProvider
           }, preview: .zero), listeningDefaults: listeningDefaults, earlyMatching: earlyMatching, t3: t3)
    }

    /// App windows Mercury can find and focus, without touching the real desktop.
    func open(_ names: String...) {
        apps = WindowDriver(running: { names }, windows: { [self] in
            onLookup?()
            return names.map { .init(app: $0, pid: 201, bundleURL: nil, title: "Project", frame: .zero,
                                     minimized: false, element: nil, providerID: $0) }
        }, installed: { [self] in installed }, focus: { [self] window, _ in focused.append(window.app) })
    }

    func say(_ text: String, to app: AppModel) async {
        let replying = app.confirmationPrompt != nil
        await app.dispatchAcceptedTranscript(text)
        if replying { events.append("reply \(text)") }
        if app.confirmationPrompt != nil { events.append("prompt") }
    }
}

@Suite @MainActor struct DesktopScenarioTests {
    @Test(arguments: [true, false])
    func selectingAnAppYieldsToAVisibleControl(earlyMatching: Bool) async {
        let scene = DesktopScene()
        scene.window(1, ["Settings"])
        scene.open("T3 Code (Beta)")
        let app = scene.model(earlyMatching: earlyMatching)
        await scene.say("Select T three code", to: app)
        #expect(scene.focused == ["T3 Code (Beta)"])
        #expect(scene.delivered.isEmpty)
        scene.window(1, ["T3 Code"])
        await scene.say("Select T3 Code", to: app)
        #expect(scene.focused.count == 1)
        #expect(scene.delivered == [1])
    }

    @Test func focusOpensOnlyAnAppNamedInFull() async {
        let scene = DesktopScene()
        scene.windows[1] = [ScreenElement(id: 1, role: "AXStaticText", label: "Download Chrome today", frame: .zero)]
        scene.open()
        scene.installed = ["Google Chrome", "TextEdit", "Terminal", "Window Tidy", "Passwords"]
        let app = scene.model()
        for phrase in ["Can you focus on Chrome", "Switch to Window Tidy", "Focus on the TextEdit app"] { await scene.say(phrase, to: app) }
        for phrase in ["Move focus to the text field", "Move focus to the terminal tab", "Switch to the window menu",
                       "Move focus to the text", "Move focus to the password"] {
            await scene.say(phrase, to: app)
        }
        #expect(scene.navigated == ["Google Chrome", "Window Tidy", "TextEdit"])
        scene.window(1, ["Chrome"])
        await scene.say("Focus on Chrome", to: app)
        #expect(scene.navigated.count == 3)
        #expect(scene.delivered == [1])
    }

    @Test func ambiguousOrInterruptedSelectionFocusesNothing() async {
        let scene = DesktopScene()
        scene.window(1, ["Settings"])
        scene.open("Safari", "Safari")
        let app = scene.model()
        await scene.say("Select Safari", to: app)
        #expect(app.feedback?.result.contains("Multiple windows") == true)
        scene.open("Safari")
        let interrupted = scene.model()
        scene.onLookup = { interrupted.send(.toggleMute) }
        await scene.say("Select Safari", to: interrupted)
        #expect(interrupted.status.isMuted)
        #expect(scene.focused.isEmpty)
        #expect(scene.delivered.isEmpty)
    }

    @Test func clearTargetChangesWindowWithoutInference() async {
        let scene = DesktopScene()
        scene.window(1, ["Profile", "Settings"])
        scene.window(2, ["Details"])
        scene.afterClick[1] = 2
        let app = scene.model()
        await scene.say("click Profile", to: app)
        await scene.say("click Details", to: app)
        #expect(scene.requests.isEmpty)
        #expect(scene.focus == 2)
        #expect(scene.events == ["observe 1", "attempt 1 confirmed=false", "observe 2", "attempt 1 confirmed=false"])
        #expect(scene.delivered == [1, 1])
    }

    @Test func staleConfirmationCannotBecomeAnUnrelatedClick() async {
        let scene = DesktopScene()
        scene.window(1, ["Delete", "Yes", "Profile"])
        let app = scene.model()
        await scene.say("click Delete", to: app)
        await scene.say("click Profile", to: app)
        await scene.say("yes", to: app)
        #expect(scene.delivered == [3])
        #expect(app.confirmationPrompt == nil)
    }

    @Test func autoTimeoutWithoutReply() async {
        let scene = DesktopScene()
        scene.window(1, ["Delete"])
        scene.fireTimeout = true
        let app = scene.model()
        await scene.say("click Delete", to: app)
        for _ in 0..<100 where app.confirmationPrompt != nil { await Task.yield() }
        #expect(app.feedback?.result.contains("no answer") == true)
        #expect(scene.delivered.isEmpty)
    }

    @Test(arguments: [true, false])
    func cancelledScoringStopsButTimeoutUsesMatcher(_ cancelled: Bool) async {
        let scene = DesktopScene()
        scene.window(1, ["Project Alpha", "Project Bravo"])
        scene.scoringError = cancelled ? CancellationError() : URLError(.timedOut)
        await scene.say("click Project", to: scene.model())
        #expect(scene.requests.count == 1)
        #expect(scene.delivered == (cancelled ? [] : [1]))
    }

    @Test func duplicateLabelsKeepReadingOrder() async {
        let scene = DesktopScene()
        scene.window(1, ["Follow", "Follow"])
        await scene.say("click Follow", to: scene.model())
        #expect(scene.requests.isEmpty)
        #expect(scene.delivered == [1])
    }

    @Test(arguments: ["2", Arbiter.abstainID])
    func ambiguousTarget(_ choice: String) async {
        let scene = DesktopScene()
        scene.window(1, ["Project Alpha", "Project Bravo"])
        scene.scores = [choice: 0.95]
        await scene.say("click Project", to: scene.model())
        #expect(scene.requests.count == 1)
        #expect(scene.delivered == (choice == "2" ? [2] : []))
    }

    @Test(arguments: ["accept", "deny", "expire", "switch", "replace"])
    func riskyClick(_ step: String) async {
        let scene = DesktopScene()
        scene.window(1, ["Delete"])
        scene.window(2, ["Delete"])
        let app = scene.model()
        await scene.say("click Delete", to: app)
        #expect(scene.events == ["observe 1", "prompt"])
        #expect(scene.delivered.isEmpty)
        if step == "expire" { scene.time += .seconds(9) }
        if step == "switch" { scene.focus = 2 }
        if step == "replace" { scene.window(1, ["Send"]) }
        await scene.say(step == "deny" ? "no" : "yes", to: app)
        #expect(app.confirmationPrompt == nil)
        #expect(scene.delivered == (step == "accept" ? [1] : []))
        if step == "accept" {
            #expect(scene.events == ["observe 1", "prompt", "observe 1", "attempt 1 confirmed=true", "reply yes"])
        }
        if step == "switch" || step == "replace" { #expect(app.feedback?.succeeded == false) }
    }
}

extension DesktopScenarioTests {
    @Test func physicalInputFiltering() {
        #expect(!InputInterlock.deliberate(own: true, hotkey: false, movement: nil))
        #expect(!InputInterlock.deliberate(own: false, hotkey: true, movement: nil))
        #expect(!InputInterlock.deliberate(own: false, hotkey: false, movement: 1))
        #expect(InputInterlock.deliberate(own: false, hotkey: false, movement: 6))
        #expect(InputInterlock.deliberate(own: false, hotkey: false, movement: nil))
    }

    @Test(arguments: ["resume", "stop", "edited", "changedAfterResume", "partial"])
    func takeoverBetweenTypingAndReturn(_ step: String) async {
        let scene = DesktopScene()
        let token = InputInterlock()
        let handle = AXHandle(element: AXUIElementCreateApplication(7000))
        var text = ""
        var inputs: [Command] = []
        scene.keyboard = KeyboardDriver(read: {
            KeyboardFocus(window: handle, input: handle, pid: 7000, app: "com.apple.MobileSMS",
                          role: "AXTextArea", secure: false, button: nil, title: nil, document: "chat/1",
                          value: text, inputDescription: nil, defaultControl: nil, selection: nil)
        }, execute: { command, _ in
            inputs.append(command)
            if case .type(let body, false) = command {
                text = step == "partial" ? "hel" : body
                token.interrupt()
            }
            return "Delivered"
        })
        let app = scene.model()
        await InputInterlock.$current.withValue(token) {
            await scene.say("type hello and press enter", to: app)
        }
        let typed = Command.type("hello", pressEnter: false)
        #expect(inputs == [typed])
        if step == "partial" {
            #expect(app.confirmationPrompt == nil)
            #expect(app.feedback?.succeeded == false)
            return
        }
        #expect(app.confirmationPrompt?.contains("Paused before Return") == true)
        if step == "resume" {
            // A new takeover can arrive before either reply starts its focus read.
            for reply in ["resume", "yes"] {
                if reply == "yes" { await scene.say("resume", to: app) }
                let again = InputInterlock()
                again.interrupt()
                await InputInterlock.$current.withValue(again) { await scene.say(reply, to: app) }
                #expect(app.confirmationPrompt?.contains("Paused before Return") == true)
                #expect(inputs == [typed])
            }
        }
        if step == "edited" { text = "edited" }
        await scene.say(step == "stop" ? "stop" : "resume", to: app)
        #expect(inputs == [typed])
        if step == "resume" || step == "changedAfterResume" {
            #expect(app.confirmationPrompt?.contains("Send the current message") == true)
            if step == "changedAfterResume" { text = "changed again" }
            await scene.say("yes", to: app)
        }
        #expect(app.confirmationPrompt == nil)
        #expect(inputs == (step == "resume" ? [typed, .pressKey(.enter)] : [typed]))
    }

    @Test(arguments: ["resume", "cancel", "switch", "draft", "field"])
    func takeoverBeforeClick(_ step: String) async {
        let scene = DesktopScene()
        scene.window(1, ["Delete"])
        scene.window(2, ["Delete"])
        let app = scene.model()
        await scene.say("click Delete", to: app)
        let token = InputInterlock()
        token.interrupt()
        await InputInterlock.$current.withValue(token) {
            await scene.say("yes", to: app)
        }
        #expect(app.confirmationPrompt?.contains("resume") == true)
        #expect(scene.delivered.isEmpty)
        await scene.say("yes", to: app)
        #expect(app.confirmationPrompt?.contains("Still paused") == true)
        #expect(scene.delivered.isEmpty)
        if step == "switch" { scene.focus = 2 }
        if step == "draft" { scene.draft = "Edited" }
        if step == "field" { scene.field += 1 }
        await scene.say(step == "cancel" ? "cancel" : "resume please", to: app)
        #expect(scene.delivered.isEmpty)
        if step == "resume" {
            #expect(app.confirmationPrompt?.contains("Delete") == true)
            await scene.say("yes", to: app)
            #expect(scene.delivered == [1])
        }
        #expect(app.confirmationPrompt == nil)
    }
}

extension DesktopScenarioTests {
    @Test func followUpsCannotConfirmOrSurviveMute() async throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "requireWakeWord")
        defaults.set(true, forKey: "allowFollowUps")
        defaults.set(ListeningMode.alwaysOn.rawValue, forKey: "listeningMode")
        let scene = DesktopScene()
        scene.window(1, ["Profile", "Delete"])
        let app = scene.model(listeningDefaults: defaults)
        func speak(_ phrase: String) async {
            if let body = app.applyWakeWord(phrase, utterance: UUID()) {
                await scene.say(body, to: app)
            }
        }
        await speak("Mercury click Profile")
        await speak("click Delete")
        #expect(app.confirmationPrompt != nil)
        #expect(app.wakeSession.remaining(at: scene.time) == nil)
        await speak("yes")
        #expect(scene.delivered == [1])
        await speak("Mercury yes")
        #expect(scene.delivered == [1, 2])
        await speak("Mercury click Profile")
        #expect(app.wakeSession.remaining(at: scene.time) == 10)
        app.send(.toggleMute)
        await speak("Mercury click Profile")
        app.send(.toggleMute)
        await speak("click Profile")
        #expect(scene.delivered == [1, 2, 1])
        #expect(app.wakeSession.remaining(at: scene.time) == nil)
    }
}

extension DesktopScenarioTests {
    @Test func wakeSettingsAndFailureCloseFollowUps() async throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "requireWakeWord")
        defaults.set(true, forKey: "allowFollowUps")
        defaults.set(ListeningMode.alwaysOn.rawValue, forKey: "listeningMode")
        let scene = DesktopScene()
        let app = scene.model(listeningDefaults: defaults)
        func openWindow() {
            _ = app.applyWakeWord("Mercury open Notes", utterance: UUID())
            #expect(app.followUpSeconds == 10)
        }
        openWindow()
        #expect(app.applyWakeWord("new tab", utterance: UUID(), spokenAt: scene.time - .seconds(1)) == nil)
        app.allowFollowUps = false
        #expect(app.followUpSeconds == nil)
        app.allowFollowUps = true
        openWindow()
        app.requireWakeWord = false
        app.requireWakeWord = true
        #expect(!app.allowFollowUps)
        #expect(!defaults.bool(forKey: "allowFollowUps"))
        #expect(app.followUpSeconds == nil)
        app.allowFollowUps = true
        openWindow()
        app.send(.failed("Unavailable"))
        #expect(app.followUpSeconds == nil)
        scene.fireTimeout = true
        openWindow()
        for _ in 0..<100 where app.wakeSession.deadline != nil { await Task.yield() }
        #expect(app.wakeSession.deadline == nil)
    }
}

extension DesktopScenarioTests {
    @Test(arguments: ["yes", "no", "late", "timeout", "mute", "takeover"])
    func visualPointRequiresOneTimelyApproval(_ reply: String) async {
        let scene = DesktopScene()
        scene.fireTimeout = reply == "timeout"
        let app = scene.model()
        let marker = CGRect(x: -100, y: 25, width: 28, height: 28)
        app.confirmVisualPoint(marker, effect: "effect unknown", heard: "click the gear") {
            scene.delivered.append(1)
        }
        #expect(app.highlight == marker)
        #expect(app.confirmationPrompt?.contains("effect unknown") == true)
        #expect(scene.delivered.isEmpty)
        switch reply {
        case "timeout":
            for _ in 0..<100 where app.confirmationPrompt != nil { await Task.yield() }
        case "late":
            scene.time += .seconds(8)
            await scene.say("yes", to: app)
        case "mute":
            app.send(.toggleMute)
        case "takeover":
            let token = InputInterlock()
            token.interrupt()
            await InputInterlock.$current.withValue(token) { await scene.say("yes", to: app) }
        default:
            await scene.say(reply, to: app)
        }
        #expect(app.confirmationPrompt == nil)
        #expect(app.highlight == nil)
        await scene.say("yes", to: app)
        #expect(scene.delivered == (reply == "yes" ? [1] : []))
    }
}

extension DesktopScenarioTests {
    @Test func changingCredentialsRevokesOnlyVisualApprovals() async throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let scene = DesktopScene()
        let app = scene.model()
        let runtime = LlamaServerRuntime()
        runtime.visualAccessChanged = { app.invalidateVisualAccess() }
        let endpoint = ModelEndpoint(model: "fixture", vision: true, visualMode: .confirm, pixelTestPassed: true)
        try runtime.saveConfiguredEndpoint(endpoint, defaults: defaults)
        app.confirmVisualPoint(.zero, effect: "unknown", heard: "click gear") {
            Issue.record("Revoked approval was delivered")
        }
        try runtime.revokeConfiguredVision(for: "http://127.0.0.1:9000/v1", defaults: defaults)
        #expect(app.confirmationPrompt != nil)
        try runtime.revokeConfiguredVision(for: endpoint.resolve().base.absoluteString, defaults: defaults)
        #expect(ModelEndpoint.load(from: defaults).pixelTestPassed == nil)
        #expect(app.highlight == nil)
        #expect(app.confirmationPrompt == nil)
        try runtime.saveConfiguredEndpoint(endpoint, defaults: defaults)
        await scene.say("yes", to: app)
        scene.window(1, ["Delete"])
        await scene.say("click Delete", to: app)
        try runtime.revokeConfiguredVision(for: endpoint.resolve().base.absoluteString, defaults: defaults)
        #expect(app.confirmationPrompt?.contains("Delete") == true)
        await scene.say("no", to: app)
    }

    @Test(arguments: [true, false])
    func interruptWhileRevalidatingVisualClickStopsDelivery(mute: Bool) async {
        let scene = DesktopScene()
        let app = scene.model()
        let deadline = scene.time + .seconds(8)
        #expect(!app.visualDeliveryAllowed(until: deadline))
        app.confirmVisualPoint(.zero, effect: "effect unknown", heard: "click gear", deadline: deadline) {
            #expect(app.visualDeliveryAllowed(until: deadline))
            await Task.yield()
            if mute { app.send(.toggleMute) } else { app.invalidateVisualAccess() }
            #expect(!app.visualDeliveryAllowed(until: deadline))
            throw VisualFailure.stale
        }
        let token = InputInterlock()
        await InputInterlock.$current.withValue(token) { await scene.say("yes", to: app) }
        #expect(token.stopped)
        #expect(app.status.isMuted == mute)
        #expect(scene.delivered.isEmpty)
    }
}

extension DesktopScenarioTests {
    @Test func overlappingInterruptionsInvalidateTheOriginalDesktop() async {
        let app = DesktopScene().model()
        let original = app.desktopSession.generation
        app.send(.speechStarted)
        app.desktopChanged(.screenSaver, active: true)
        app.desktopChanged(.lock, active: true)
        app.desktopChanged(.display, active: true)
        app.desktopChanged(.sleep, active: true)
        app.desktopChanged(.screenSaver, active: false)
        app.desktopChanged(.sleep, active: false)
        #expect(app.desktopSession.suspended)
        #expect(app.status == .listening)
        let reply = await app.observeForMCP {
            Issue.record("Read while locked")
            return .unavailable
        }
        guard case .busy = reply else { Issue.record("Allowed observation"); return }
        app.send(.toggleMute)
        app.desktopChanged(.lock, active: false)
        #expect(app.desktopSession.suspended)
        app.desktopChanged(.display, active: false)
        #expect(!app.desktopSession.suspended)
        #expect(!app.desktopSession.matches(original))
        #expect(app.status.isMuted)
    }

    @Test func switchingUsersDiscardsVisualApproval() async {
        let scene = DesktopScene()
        let app = scene.model()
        app.confirmVisualPoint(.zero, effect: "effect unknown", heard: "click gear") {
            Issue.record("Delivered a previous session's click")
        }
        app.desktopChanged(.userSwitch, active: true)
        #expect(app.confirmationPrompt == nil)
        #expect(app.highlight == nil)
        app.desktopChanged(.userSwitch, active: false)
        await app.dispatchAcceptedTranscript("yes", addressedVoice: true)
        #expect(scene.delivered.isEmpty)
    }

    @Test func lockAndUnlockDuringVisualRevalidationInterruptsApproval() async {
        let scene = DesktopScene()
        let app = scene.model()
        let deadline = scene.time + .seconds(8)
        let token = InputInterlock()
        app.confirmVisualPoint(.zero, effect: "effect unknown", heard: "click gear", deadline: deadline) {
            #expect(app.visualDeliveryAllowed(until: deadline))
            app.desktopChanged(.lock, active: true)
            app.desktopChanged(.lock, active: false)
            #expect(!app.visualDeliveryAllowed(until: deadline))
            throw VisualFailure.stale
        }
        await InputInterlock.$current.withValue(token) {
            await app.dispatchAcceptedTranscript("yes", addressedVoice: true)
        }
        #expect(token.stopped)
        #expect(app.confirmationPrompt == nil)
    }
}

extension DesktopScenarioTests {
    @Test(arguments: ["unchanged", "field", "text", "selection", "default", "secure", "shortcut"])
    func approvedMenuRequiresOriginalContext(_ change: String) async {
        let scene = DesktopScene()
        scene.windows[1] = [ScreenElement(id: 1, role: "AXMenuItem", label: "Dispatch",
                                         frame: CGRect(x: 10, y: 0, width: 150, height: 30)),
                            ScreenElement(id: 2, role: "AXButton", label: "Delete",
                                         frame: CGRect(x: 10, y: 80, width: 150, height: 30))]
        scene.defaultID = 2 // A different control has the default action.
        scene.shortcut = .pressKey(.enter)
        scene.appID = "com.apple.MobileSMS"
        scene.confirmClicks = false
        let app = scene.model()
        await scene.say("click Dispatch", to: app)
        #expect(app.confirmationPrompt?.contains("“Dispatch” — Send the current message") == true)
        #expect(scene.delivered.isEmpty)
        switch change {
        case "field":
            // The approval has already been accepted when the control is read again.
            scene.onObservation = { [weak scene] in scene?.field += 1 }
        case "text": scene.draft = "Updated"
        case "selection": scene.selection = NSRange(location: 0, length: 3)
        case "default": scene.defaultID = 1
        case "secure": scene.secure = true
        case "shortcut": scene.shortcut = .closeTab
        default: break
        }
        await scene.say("yes", to: app)
        #expect(scene.delivered == (change == "unchanged" ? [1] : []))
        #expect(app.confirmationPrompt == nil)
    }

    @Test func protectedAndUnknownControls() async {
        let scene = DesktopScene()
        scene.confirmClicks = false
        scene.window(1, ["Continue"])
        scene.secure = true
        let app = scene.model()
        await scene.say("click Continue", to: app)
        #expect(app.confirmationPrompt == nil)
        scene.secure = false
        await scene.say("click Continue", to: app)
        #expect(app.confirmationPrompt?.contains("effect unknown") == true)
        #expect(scene.delivered.isEmpty)
    }
}

private struct TargetFixture: ModelProvider {
    let id = "fixture"
    var locality: ModelLocality = .managedLocal
    let capabilities: Set<ModelCapability> = [.text, .structuredOutput]
    let answer: @MainActor @Sendable () throws -> String

    func complete(_ request: ModelRequest) async throws -> String {
        #expect(request.imagePNG == nil && request.jsonSchema != nil)
        return try await answer()
    }
}

extension DesktopScenarioTests {
    enum RouteCase: CaseIterable { case pick, abstain, invalid, restart, staleField, staleScreen, disabled, expired, network, unavailable, secure }

    @Test(arguments: RouteCase.allCases)
    func managedTieBreaker(_ scenario: RouteCase) async {
        let scene = DesktopScene()
        scene.window(1, ["Project Alpha", "Project Bravo"])
        scene.secure = scenario == .secure
        var calls = 0
        weak var owner: AppModel?
        if scenario != .unavailable {
            scene.targetProvider = TargetFixture(locality: scenario == .network ? .network(host: "example.invalid") : .managedLocal) { [weak scene] in
                calls += 1
                switch scenario {
                case .abstain: return #"{"target":"none"}"#
                case .invalid: return #"{"target":"99"}"#
                case .restart:
                    scene?.targetAccess.interrupt()
                    scene?.targetAccess = InputInterlock()
                case .staleField: scene?.field += 1
                case .staleScreen: scene?.window(1, ["Project Gamma", "Project Bravo"])
                case .disabled: owner?.useManagedTargets = false; owner?.useManagedTargets = true
                case .expired: scene?.time += .seconds(9)
                default: break
                }
                return #"{"target":"2"}"#
            }
        }
        let app = scene.model()
        owner = app
        app.useManagedTargets = true
        await scene.say("click Project", to: app)
        #expect(calls == ([.network, .unavailable, .secure].contains(scenario) ? 0 : 1))
        #expect(scene.requests.isEmpty)
        #expect(scene.delivered == (scenario == .pick ? [2] : []))
        #expect(app.confirmationPrompt == nil)
    }

    @Test(arguments: ["toggle", "draft", "neighbor", "resume", "stopAtPress"])
    func managedChoiceUsesClickApprovalAndSkipsClearMatches(change: String) async {
        let scene = DesktopScene()
        scene.window(1, ["Profile", "Delete draft", "Delete file"])
        var calls = 0
        scene.targetProvider = TargetFixture {
            calls += 1
            return #"{"target":"3"}"#
        }
        let app = scene.model()
        app.useManagedTargets = true
        await scene.say("click Profile", to: app)
        #expect(calls == 0 && scene.delivered == [1])
        await scene.say("click Delete", to: app)
        #expect(calls == 1 && app.confirmationPrompt != nil)
        #expect(scene.delivered == [1])
        switch change {
        case "toggle": app.useManagedTargets = false
        case "resume":
            scene.beforePress = { InputInterlock.current?.interrupt() }
            await scene.say("yes", to: app)
            #expect(app.confirmationPrompt?.contains("Paused") == true)
            scene.beforePress = nil
            fallthrough
        case "neighbor": scene.window(1, ["Account", "Delete draft", "Delete file"])
        case "stopAtPress": scene.beforePress = { [access = scene.targetAccess] in access.interrupt() }
        default: scene.draft = "changed"
        }
        await scene.say(change == "resume" ? "resume" : "yes", to: app)
        #expect(app.confirmationPrompt == nil)
        #expect(scene.delivered == [1])
    }

    @Test func invalidS1ChoiceCannotFallBackToClick() async {
        let scene = DesktopScene()
        scene.window(1, ["Project Alpha", "Project Bravo"])
        scene.scores = ["99": 0.99]
        scene.targetProvider = TargetFixture { Issue.record("Unexpected escalation"); return "" }
        await scene.say("click Project", to: scene.model())
        #expect(scene.requests.count == 1 && scene.delivered.isEmpty)
    }
}
