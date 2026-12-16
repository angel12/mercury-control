import ApplicationServices
import Foundation
import MercuryCore
import Testing
@testable import MercuryControl

@Test func sessionLookupRejectsActionsEvenForExactNames() {
    func candidate(_ label: String, role: String = "AXButton", navigation: Bool = true) -> Bool {
        AppModel.isSessionCandidate(ScreenElement(id: 1, role: role, label: label, frame: .zero),
                                    inNavigation: navigation)
    }
    #expect(CommandParser.parse("talk to Send", plugins: []) == .talkTo("send"))
    for label in ["Send", "Delete", "Pay", "Sign out", "Rename session", "More options"] {
        #expect(!candidate(label))
    }
    #expect(!candidate("Frontend", navigation: false))
    #expect(!candidate("Frontend", role: "AXStaticText"))
    #expect(candidate("Frontend", role: "AXRow"))
    #expect(candidate("Frontend", role: "AXLink"))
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
