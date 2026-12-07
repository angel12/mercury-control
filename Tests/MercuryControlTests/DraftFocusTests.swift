import ApplicationServices
import Testing
@testable import MercuryControl

@Test func draftStaysWithItsOriginalConversation() {
    let window = AXHandle(element: AXUIElementCreateApplication(123))
    let input = AXHandle(element: AXUIElementCreateApplication(124))
    func focus(pid: pid_t = 123, title: String = "Conversation A", value: String = "Draft") -> DraftFocus {
        DraftFocus(pid: pid, window: window, input: input, title: title, value: value)
    }
    let original = focus()
    #expect(original.matches(focus()))
    #expect(!original.matches(focus(title: "Conversation B")))
    #expect(!original.matches(focus(pid: 456)))
    #expect(!original.matches(focus(value: "Other draft")))
}
