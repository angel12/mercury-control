import ApplicationServices
import Testing
@testable import MercuryControl

@Test func draftStaysWithItsOriginalConversation() {
    let window = AXHandle(element: AXUIElementCreateApplication(123))
    let input = AXHandle(element: AXUIElementCreateApplication(124))
    func focus(pid: pid_t = 123, title: String = "Conversation A", editor: AXHandle? = nil) -> DraftFocus {
        DraftFocus(pid: pid, window: window, input: editor ?? input, title: title)
    }
    let original = focus()
    #expect(original.sameInput(as: focus()))
    #expect(!original.sameInput(as: focus(title: "Conversation B")))
    #expect(!original.sameInput(as: focus(pid: 456)))
    #expect(!original.sameInput(as: focus(editor: window)))
}

@Test func sendItRequiresTimelyReplyAndOriginalFocus() async {
    #expect(await DraftReply.evaluate("Send it.", until: .distantFuture) { false } == .focusChanged)
    #expect(await DraftReply.evaluate("Send it.", until: .distantFuture) { true } == .send)
    #expect(await DraftReply.evaluate("send it", until: .distantPast) { true } == .other)
    #expect(await DraftReply.evaluate("scroll down", until: .distantFuture) { true } == .other)
}
