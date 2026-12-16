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

@Test func ambiguousRepliesNeverSendPendingDraft() async {
    let sent = SendRecorder()
    for phrase in ["send", "Send.", "send that", "send this", "send now", "yes send"] {
        let reply = await DraftReply.evaluate(phrase, until: .distantFuture) {
            await sent.record()
            return true
        }
        #expect(reply == .clarify)
    }
    for phrase in ["ok", "yes", "scroll down"] {
        #expect(await DraftReply.evaluate(phrase, until: .distantFuture) { true } == .other)
    }
    #expect(await sent.count == 0)
    for phrase in ["send it", "Yes, send it.", "send the message"] {
        #expect(await DraftReply.evaluate(phrase, until: .distantFuture) { true } == .send)
    }
}

private actor SendRecorder {
    private(set) var count = 0
    func record() { count += 1 }
}
