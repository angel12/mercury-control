import ApplicationServices
import Foundation
import Testing
@testable import MercuryControl

/// Simulate changes within one synchronous AX read, including apps that keep
/// the same window and editor when switching conversations.
private final class ScriptedDraftAX: DraftFocus.AXReader {
    let pid: pid_t = 77
    let window = AXUIElementCreateApplication(41)
    let input = AXUIElementCreateApplication(42)
    let other = AXUIElementCreateApplication(43)
    var fronts: [pid_t] = [77, 77, 77]
    var values: [String: [Any]] = [:]
    var order: [String] = []
    var onSecondValue: ((ScriptedDraftAX) -> Void)?

    init() {
        values = [
            kAXFocusedWindowAttribute: [window, window, window],
            kAXFocusedUIElementAttribute: [input, input, input],
            kAXRoleAttribute: ["AXTextArea"],
            kAXTitleAttribute: ["Frontend", "Frontend", "Frontend"],
            kAXDocumentAttribute: ["chat/1", "chat/1", "chat/1"],
            kAXDescriptionAttribute: ["Message #frontend", "Message #frontend", "Message #frontend"],
            kAXPlaceholderValueAttribute: ["Message ChatGPT", "Message ChatGPT", "Message ChatGPT"],
            kAXValueAttribute: ["Hello", "Hello"],
        ]
    }

    func frontmost() -> (pid: pid_t, bundleID: String?)? {
        guard !fronts.isEmpty else { return nil }
        return (fronts.removeFirst(), "com.openai.chat")
    }

    func attribute<T>(_ element: AXUIElement, _ name: String) -> T? {
        order.append(name)
        if name == kAXValueAttribute, order.filter({ $0 == name }).count == 2 { onSecondValue?(self) }
        guard values[name]?.isEmpty == false else { return nil }
        return values[name]?.removeFirst() as? T
    }

    func read(provider: WindowDirectory.Window? = nil) -> DraftFocus? {
        DraftFocus.read(pid: pid, provider: provider, expectedDraft: "Hello", reader: self)
    }
}

@Test func bothDraftReadsMustMatchAndFocusMustBeRechecked() throws {
    for texts in [["Hello", "Hello"], ["Hello", "Edited"], ["Edited", "Hello"], ["Hello"]] {
        let ax = ScriptedDraftAX()
        ax.values[kAXValueAttribute] = texts
        let focus = try #require(ax.read())
        #expect(focus.canSend(focus) == (texts == ["Hello", "Hello"]))
        #expect(Array(ax.order.suffix(7)) == [kAXValueAttribute, kAXTitleAttribute, kAXDocumentAttribute,
            kAXDescriptionAttribute, kAXPlaceholderValueAttribute, kAXFocusedWindowAttribute, kAXFocusedUIElementAttribute])
    }
}

@Test func changedConversationDuringReadIsRejectedEvenWithSameEditor() {
    for attribute in [kAXTitleAttribute, kAXDocumentAttribute, kAXDescriptionAttribute, kAXPlaceholderValueAttribute] {
        let ax = ScriptedDraftAX()
        ax.values[attribute]?[1] = "Billing"
        #expect(ax.read() == nil)
    }
}

@Test func providerWindowListMustBeCompleteAndStayConsistent() {
    let unique = ["Frontend", "Other"]
    let duplicate = ["Frontend", "Frontend"]
    for (first, last, valid) in [(unique, unique, true), (duplicate, unique, false),
                                 (unique, duplicate, false), (unique, ["Frontend"], false)] {
        let ax = ScriptedDraftAX()
        ax.values[kAXTitleAttribute] = ["Frontend"] + first + last + (last.count == 2 ? ["Frontend", "Frontend"] : [])
        ax.values[kAXWindowsAttribute] = [[ax.window, ax.other], [ax.window, ax.other]]
        let target = WindowDirectory.Window(app: "ChatGPT", pid: ax.pid, bundleURL: nil, title: "Frontend",
                                            frame: .zero, minimized: false, element: nil, providerID: "42")
        #expect((ax.read(provider: target) != nil) == valid)
    }
}

@Test func lostFocusOrMissingClosingTitleStopsDraftRead() {
    for attribute in [kAXFocusedWindowAttribute, kAXFocusedUIElementAttribute, kAXTitleAttribute, "frontmost"] {
        let ax = ScriptedDraftAX()
        switch attribute {
        case "frontmost": ax.fronts = [ax.pid, 88]
        case kAXTitleAttribute: ax.values[attribute] = ["Frontend"]
        default: ax.values[attribute]?[1] = ax.other
        }
        #expect(ax.read() == nil)
        #expect(ax.order.filter { $0 == kAXValueAttribute }.count == 1)
    }
}

@Test func focusOrConversationSwitchDuringSecondValueReadRejectsDraft() {
    for attribute in [kAXFocusedWindowAttribute, kAXFocusedUIElementAttribute, kAXTitleAttribute,
                      kAXDocumentAttribute, kAXDescriptionAttribute, kAXPlaceholderValueAttribute, "frontmost"] {
        let ax = ScriptedDraftAX()
        ax.onSecondValue = { reader in
            switch attribute {
            case "frontmost": reader.fronts = [88]
            case kAXFocusedWindowAttribute, kAXFocusedUIElementAttribute: reader.values[attribute] = [reader.other]
            default: reader.values[attribute] = ["Billing"]
            }
        }
        #expect(ax.read() == nil, "Accepted a change to \(attribute) during the final value read")
    }
}
