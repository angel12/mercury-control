import ApplicationServices
import Foundation
import MercuryCore
import Testing
@testable import MercuryControl

private func session(_ label: String, role: String = "AXButton", navigation: Bool = true) -> Bool {
    AppModel.isSessionCandidate(ScreenElement(id: 1, role: role, label: label, frame: .zero),
                                inNavigation: navigation)
}

@Test func sessionLookupRejectsActionsEvenForExactNames() {
    #expect(CommandParser.parse("talk to Send", plugins: []) == .talkTo("send"))
    for label in ["Send", "Delete", "Pay", "Sign out", "Rename session", "More options"] {
        #expect(!session(label))
    }
    #expect(!session("Frontend", navigation: false))
    #expect(!session("Frontend", role: "AXStaticText"))
    #expect(session("Frontend", role: "AXRow"))
    #expect(session("Frontend", role: "AXLink"))
}

@Test func onlyRecognizedAgentComposersCanAutoSend() {
    for bundle in ["com.apple.Terminal", "com.microsoft.VSCode", "com.tinyspeck.slackmacgap"] {
        #expect(!DraftFocus.isComposer(bundleID: bundle, role: "AXTextArea", placeholder: "Message ChatGPT"))
    }
    let chat = "com.openai.chat"
    #expect(!DraftFocus.isComposer(bundleID: chat, role: "AXTextArea", placeholder: nil))
    #expect(!DraftFocus.isComposer(bundleID: chat, role: "AXTextArea", placeholder: "Search"))
    #expect(!DraftFocus.isComposer(bundleID: chat, role: "AXTextField", placeholder: "Message ChatGPT"))
    #expect(DraftFocus.isComposer(bundleID: chat, role: "AXTextArea", placeholder: "Message ChatGPT"))
}

@Test func focusMustStillMatchSelectedWindowAndEditorBeforeTyping() {
    let window = AXUIElementCreateApplication(120)
    let editor = AXUIElementCreateApplication(121)
    let other = AXUIElementCreateApplication(122)
    let focus = DraftFocus(pid: 120, window: AXHandle(element: window), input: AXHandle(element: editor), title: "Chat")
    #expect(focus.matchesSelection(AXHandle(element: editor, window: window)))
    #expect(!focus.matchesSelection(AXHandle(element: other, window: window)))
    #expect(!focus.matchesSelection(AXHandle(element: editor, window: other)))
}

@MainActor @Test func dryRunDoesNotNavigateWhenNothingMatches() async {
    let model = AppModel()
    let snapshot = ScreenSnapshot(elements: [], handles: [:], navigationIDs: [], appName: "Fixture",
                                  windowFrame: .zero, takenAt: Date(), duration: 0)
    await model.dryRunResolve("open MercuryFixtureApp", snapshot: snapshot)
    #expect(model.history.map(\.result) == ["Couldn't find that on screen"])
    #expect(model.highlight == nil)
}

@Test func coordinateFallbackRequiresOriginalWindowGeometryAndHit() {
    let window = AXUIElementCreateApplication(130)
    let target = AXUIElementCreateApplication(131)
    let other = AXUIElementCreateApplication(132)
    let rect = CGRect(x: 10, y: 10, width: 100, height: 40)
    let handle = AXHandle(element: target, snapshotFrame: rect, window: window)
    func matches(_ frame: CGRect?, _ focused: AXUIElement?, _ hit: AXUIElement?, parent: AXUIElement? = nil) -> Bool {
        ActionExecutor.matchesHit(handle, point: CGPoint(x: 60, y: 30), frame: frame,
                                  focusedWindow: focused, hit: hit, passiveParent: { _ in parent })
    }
    #expect(matches(rect, window, target))
    #expect(matches(rect, window, other, parent: target))
    #expect(!matches(rect, other, target))
    #expect(!matches(rect, window, other))
    #expect(!matches(rect, window, nil))
    #expect(!matches(nil, window, target))
    #expect(!matches(rect.offsetBy(dx: 20, dy: 0), window, target))
}

@Test func sessionMustSurviveActivationWithoutChangingIdentityOrAction() {
    let row = AXUIElementCreateApplication(140)
    let window = AXUIElementCreateApplication(141)
    let other = AXUIElementCreateApplication(142)
    let handle = AXHandle(element: row, window: window)
    func resolves(_ label: String, live: AXHandle, original: String = "Frontend") -> Bool {
        let item = ScreenElement(id: 1, role: "AXButton", label: original, frame: .zero)
        let refreshed = ScreenElement(id: 2, role: "AXButton", label: label, frame: .zero)
        let snapshot = ScreenSnapshot(elements: [refreshed], handles: [2: live], navigationIDs: [2],
                                      appName: "Fixture", windowFrame: .zero, takenAt: Date(), duration: 0)
        return AppModel.currentSession(item, handle: handle, snapshot: snapshot) != nil
    }
    #expect(resolves("Frontend", live: handle))
    #expect(!resolves("Delete", live: handle))
    #expect(!resolves("Send", live: handle, original: "Send"))
    #expect(!resolves("Frontend", live: AXHandle(element: other, window: window)))
    #expect(!resolves("Frontend", live: AXHandle(element: row, window: other)))
}

@Test func longNavigationLabelsStillRequireRiskScreening() {
    for role in ["AXLink", "AXRow", "AXCell"] {
        #expect(!session("Send the signed contract to the client", role: role))
        #expect(!session("Sign out of all your active devices", role: role))
        #expect(!session("Pay the invoice for the latest release", role: role))
        #expect(session("Planning the next release with the team", role: role))
    }
}

@Test func sessionTitlesCanContainActionWords() {
    for title in ["Share extension", "Close the loop", "Edit mode bot", "Duplicate content analysis"] {
        #expect(session(title, role: "AXRow"))
    }
    for action in ["More options for Frontend", "Frontend, rename session", "Frontend, edit", "Share conversation", "Close the conversation", "Close"] {
        #expect(!session(action))
    }
}

@Test func menuSessionsRequireNavigationAndSafeLabels() {
    #expect(session("Frontend", role: "AXMenuItem"))
    #expect(!session("Frontend", role: "AXMenuItem", navigation: false))
    #expect(!session("Delete conversation", role: "AXMenuItem"))
    #expect(!session("More options for Frontend", role: "AXMenuItem"))
}

@Test func directPressRejectsChangedFocusAndReparentedControls() throws {
    let window = AXUIElementCreateApplication(150)
    let other = AXUIElementCreateApplication(151)
    let handle = AXHandle(element: AXUIElementCreateApplication(152), window: window)
    var presses = 0
    func attempt(_ focused: AXUIElement?, _ owner: AXUIElement?) throws -> AXError {
        try ActionExecutor.checkedPress(handle, focused: focused, owner: owner) {
            presses += 1
            return .success
        }
    }
    #expect(throws: ActionExecutor.Failure.self) { try attempt(other, window) }
    #expect(throws: ActionExecutor.Failure.self) { try attempt(window, other) }
    #expect(throws: ActionExecutor.Failure.self) { try attempt(nil, window) }
    #expect(throws: ActionExecutor.Failure.self) { try attempt(window, nil) }
    #expect(presses == 0)
    #expect(try attempt(window, window) == .success)
    #expect(presses == 1)
}

@Test func coordinateFallbackStopsAtPressableGroups() {
    let window = AXUIElementCreateApplication(160)
    let row = AXUIElementCreateApplication(161)
    let group = AXUIElementCreateApplication(162)
    let rect = CGRect(x: 0, y: 0, width: 80, height: 40)
    let handle = AXHandle(element: row, snapshotFrame: rect, window: window)
    func accepts(_ actions: [String]?) -> Bool {
        ActionExecutor.matchesHit(handle, point: CGPoint(x: 40, y: 20), frame: rect,
                                  focusedWindow: window, hit: group) { _ in
            ActionExecutor.isPassiveChild(role: "AXGroup", actions: actions) ? row : nil
        }
    }
    #expect(accepts([]))
    #expect(!accepts(["AXShowMenu"]))
    #expect(!accepts(["AXShowMenu", "AXPress"]))
    #expect(!accepts(nil))
}

@Test func rowAndCellSessionTitlesRejectContextMenuActions() {
    for role in ["AXRow", "AXCell"] {
        for label in ["Frontend, share with team", "Share with team", "Rename Frontend"] {
            #expect(!session(label, role: role))
        }
        for title in ["Share extension", "Close the loop", "Edit mode bot", "Duplicate content analysis"] {
            #expect(session(title, role: role))
        }
    }
}

@Test func providerFocusMustAgreeWithUniqueAccessibilityWindow() {
    let target = WindowDirectory.Window(app: "ChatGPT", pid: 170, bundleURL: nil, title: "Frontend",
                                        frame: .zero, minimized: false, element: nil, providerID: "42")
    let titles = ["Frontend", "Billing"]
    func focus(_ title: String) -> DraftFocus {
        DraftFocus(pid: 170, window: AXHandle(element: AXUIElementCreateApplication(171)),
                   input: AXHandle(element: AXUIElementCreateApplication(172)), title: title, verifiedComposer: true, providerID: "42")
    }
    #expect(!focus("Billing").matchesProviderWindow(target, titles: titles))
    #expect(!focus("Frontend").matchesProviderWindow(target, titles: titles + ["Frontend"]))
    #expect(focus("Frontend").matchesProviderWindow(target, titles: titles))
    let unnamed = WindowDirectory.Window(app: target.app, pid: target.pid, bundleURL: nil, title: "",
                                     frame: .zero, minimized: false, element: nil, providerID: "42")
    #expect(!focus("").matchesProviderWindow(unnamed, titles: [""]))
}

@Test func sendItRejectsReusedEditorsAndChangedDrafts() async {
    let original = DraftFocus(pid: 180, window: AXHandle(element: AXUIElementCreateApplication(181)),
                              input: AXHandle(element: AXUIElementCreateApplication(182)), title: "Workspace",
                              document: "channel-a", inputDescription: "Message A", placeholder: "Reply")
    func reply(value: String?, document: String = "channel-a", label: String = "Message A") async -> DraftReply {
        var current = original
        current.document = document
        current.inputDescription = label
        current.draftMatches = DraftFocus.matchesDraft(value, expected: "Hello")
        return await DraftReply.evaluate("send it", until: .distantFuture) { [current] in original.canSend(current) }
    }
    #expect(await reply(value: "Hello") == .send)
    #expect(await reply(value: "Hello", document: "channel-b") == .focusChanged)
    #expect(await reply(value: "Hello", label: "Message B") == .focusChanged)
    #expect(await reply(value: "Edited Hello") == .focusChanged)
    #expect(await reply(value: "") == .focusChanged)
    #expect(await reply(value: nil) == .focusChanged)
}

@Test func navigationCommandsCannotMasqueradeAsSessions() {
    for role in ["AXButton", "AXLink", "AXMenuItem", "AXRadioButton", "AXRow", "AXCell"] {
        for label in ["Close the file", "Edit the draft", "Pin Frontend", "Share the document"] {
            #expect(!session(label, role: role))
        }
    }
    for role in ["AXButton", "AXLink", "AXMenuItem", "AXRow", "AXCell"] {
        #expect(!session("Frontend, share with team", role: role))
        #expect(session("Frontend", role: role))
    }
}

@Test func rowCommandsWithQuantifiersAndLaterObjectsAreNotSessions() {
    for role in ["AXRow", "AXCell"] {
        for label in ["Close all", "Edit message", "Share photos with team", "Close selected tabs", "Edit the last message"] {
            #expect(!session(label, role: role))
        }
    }
}

@Test func focusChangeAfterHitTestCancelsMouseDown() {
    let window = AXUIElementCreateApplication(101)
    let other = AXUIElementCreateApplication(102)
    let handle = AXHandle(element: window, window: window)
    var clicks = 0
    for focused in [other, nil, window] {
        let posted = ActionExecutor.postClickIfFocused(handle, focused: focused) { clicks += 1 }
        #expect(posted == (focused == window))
    }
    let token = InputInterlock()
    token.interrupt()
    let interrupted = ActionExecutor.postClickIfFocused(handle, focused: window, token: token) { clicks += 1 }
    #expect(!interrupted)
    let expired = ActionExecutor.postClickIfFocused(handle, focused: window, deadline: .now) { clicks += 1 }
    #expect(!expired)
    #expect(clicks == 1)
}

@Test func visualApprovalBindsActionMetadataAndIdentity() {
    func hit(_ title: String = "Save", role: String = "AXButton", hint: String? = nil,
             pid: pid_t = 151, window: pid_t = 150, x: CGFloat = 10) -> VisualWindow.Hit {
        let handle = AXHandle(element: AXUIElementCreateApplication(pid),
                              snapshotFrame: CGRect(x: x, y: 10, width: 20, height: 20),
                              window: AXUIElementCreateApplication(window))
        return VisualWindow.Hit(handle: handle, role: role, title: title, description: hint)
    }
    let approved = hit()
    #expect(approved.matches(hit()))
    #expect(!approved.matches(hit("Delete")))
    #expect(!approved.matches(hit(role: "AXLink")))
    #expect(!approved.matches(hit(hint: "Send")))
    #expect(!approved.matches(hit(pid: 152)))
    #expect(!approved.matches(hit(window: 153)))
    #expect(!approved.matches(hit(x: 11)))
    #expect(hit(hint: "Delete").effect == "may delete")
}

@Test func selectAndFocusMatchTheRunningT3CodeWindow() throws {
    let app = WindowDirectory.Window(app: "T3 Code (Beta)", pid: 201, bundleURL: nil, title: "Project",
                                     frame: .zero, minimized: false, element: nil, providerID: "25632")
    for phrase in ["Select T3 Code", "select T three code.", "Select tea three code", "Focus T 3 Code", "Focus on T3 Code",
                   "Move focus to the T3 Code window", "switch to T3 Code", "Select the T3 Code window"] {
        let command = CommandParser.parse(phrase, plugins: [])
        let query = try #require(CommandParser.windowAppQuery(command))
        guard case .focus(let selected, _) = WindowDirectory.route(command, query: query, windows: [app], installed: []) else {
            Issue.record("Failed to focus for \(phrase)")
            continue
        }
        #expect(selected.providerID == "25632")
        guard case .ambiguous = WindowDirectory.route(command, query: query, windows: [app, app], installed: []) else {
            Issue.record("Ambiguous windows must stop dispatch for \(phrase)")
            continue
        }
    }
    for phrase in ["Select Profile", "Select Code", "Select T3 Code settings", "Click T3 Code", "Tell T3 Code to run tests"] {
        let route = destination(phrase, [app])
        #expect(route == "standard" || route == "no query")
    }
}

private func testWindow(_ app: String, title: String = "Project") -> WindowDirectory.Window {
    .init(app: app, pid: 201, bundleURL: URL(fileURLWithPath: "/Applications/\(app).app"),
          title: title, frame: .zero, minimized: false, element: nil, providerID: app)
}

private func destination(_ phrase: String, _ windows: [WindowDirectory.Window],
                         installed: [String] = [], visible: [String] = [], role: String = "AXButton") -> String {
    let command = CommandParser.parse(phrase, plugins: [])
    guard let query = CommandParser.windowAppQuery(command) else { return "no query" }
    let controls = visible.map { ScreenElement(id: 1, role: role, label: $0, frame: .zero) }
    switch WindowDirectory.route(command, query: query, windows: windows, installed: installed, visible: controls,
                                 controlLabel: CommandParser.windowControlLabel(phrase)) {
    case .ambiguous: return "ambiguous"
    case .standard: return "standard"
    case .focus(let window, _): return window.app
    }
}

@Test @MainActor func stableAndBetaWindowsStayDistinct() {
    let stable = testWindow("T3 Code"), beta = testWindow("T3 Code (Beta)")
    #expect(destination("Select T3 Code", [beta, stable]) == stable.app)
    #expect(destination("Select T3 Code Beta", [stable, beta]) == beta.app)
    #expect(destination("Select T3 Code Beta", [stable]) == "standard")
    #expect(destination("Switch to Firefox", [testWindow("Firefox Beta")], installed: ["Firefox"]) == "standard")
    let apps = [beta, stable].map { (name: $0.app, url: $0.bundleURL!) }
    #expect(ActionExecutor.bestApp(for: "t three code", in: apps)?.name == stable.app)
    #expect(ActionExecutor.bestApp(for: "t3 code beta", in: [apps[1]]) == nil)
    #expect(ActionExecutor.bestApp(for: "t3 beta", in: apps)?.name == beta.app)
    #expect(destination("Switch to the T3 window", [beta]) == beta.app)
    #expect(destination("Switch to the T3 window", [beta], installed: [stable.app]) == "standard")
}

@Test @MainActor func selectionHonorsVisibleControlsAndAmbiguity() {
    let code = testWindow("Code")
    #expect(destination("Select Code", [code], visible: ["Code"]) == "standard")
    #expect(destination("Choose Code", [code], visible: ["Code"]) == "standard")
    #expect(destination("Select Code", [code], visible: ["Profile"]) == "Code")
    #expect(destination("Select Code", [code, code], visible: ["Code"]) == "ambiguous")
    #expect(destination("Select Code", [code], visible: ["Code"], role: "AXStaticText") == "Code")
    #expect(destination("Select New Window", [testWindow("Chrome", title: "New Tab")], visible: ["New Window"]) == "standard")
    #expect(destination("Select New Window", [testWindow("Chrome", title: "New Tab")]) == "standard")
    #expect(destination("Select T three code", [testWindow("T3 Code")], visible: ["T3 Code"]) == "standard")
    #expect(destination("Select Profile", [code]) == "standard")
    #expect(destination("Select The Unarchiver", [testWindow("The Unarchiver")]) == "The Unarchiver")
    #expect(destination("Switch to Safari", []) == "standard")
}

@Test func namedWindowsPreferExactTitlesAndRejectTies() {
    let editor = testWindow("Editor", title: "Notes")
    let first = testWindow("Editor", title: "Frontend — Editor")
    let second = testWindow("Browser", title: "Frontend — Browser")
    #expect(destination("Focus the Frontend window", [first]) == "Editor")
    #expect(destination("Focus the Frontend window", [first, second]) == "ambiguous")
    let word = testWindow("Microsoft Word", title: "Document1")
    #expect(destination("Switch to the Word window", [word, editor]) == word.app)
    #expect(destination("Switch to the Word window", [word, word]) == "ambiguous")
    #expect(destination("Switch to the Firefox window", [testWindow("Firefox Beta")], installed: ["Firefox"]) == "standard")
    #expect(destination("Focus window called Notes", [testWindow("Notes"), editor]) == "Editor")
    #expect(destination("Show window named Notes", [editor, testWindow("Safari", title: "Notes")]) == "ambiguous")
}

@Test @MainActor func providerFailureOnlyActivatesAnUnambiguousApp() async throws {
    let window = testWindow("Code")
    var events: [String] = []
    for allowed in [true, false] {
        do {
            try await WindowDirectory.focusSelected(window, allowActivation: allowed, focusWindow: {
                events.append($0.providerID!)
                throw ActionExecutor.Failure.focusLost
            }, activate: { events.append($0.lastPathComponent) })
            #expect(allowed)
        } catch ActionExecutor.Failure.focusLost { #expect(!allowed) }
    }
    try await WindowDirectory.focusSelected(window, allowActivation: true,
        focusWindow: { events.append($0.providerID!) }, activate: { _ in Issue.record("Duplicate activation") })
    #expect(events == ["Code", "Code.app", "Code", "Code"])
}

@Test @MainActor func interruptedProviderFocusCannotFallBackToActivation() async throws {
    let token = InputInterlock()
    try await InputInterlock.$current.withValue(token) {
        do {
            try await WindowDirectory.focusSelected(testWindow("Code"), allowActivation: true, focusWindow: { _ in
                token.interrupt()
                throw ActionExecutor.Failure.focusLost
            }, activate: { _ in Issue.record("Activated after input interruption") })
            Issue.record("Expected interruption")
        } catch ActionExecutor.Failure.interrupted {}
    }
}
