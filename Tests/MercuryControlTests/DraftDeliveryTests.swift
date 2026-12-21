import ApplicationServices
import Foundation
import MercuryPluginKit
import Synchronization
import Testing
@testable import MercuryControl

/// Exercise the production delivery actor with scripted AX reads and provider
/// replies. The event recorder replaces the only operation that posts a key.
private final class DeliveryFixture: Sendable {
    let target = WindowDirectory.Window(app: "ChatGPT", pid: 201, bundleURL: nil, title: "Frontend",
                                        frame: .zero, minimized: false, element: nil, providerID: "42", nativeWindowID: 42)
    let original = DraftFocus(pid: 201, window: AXHandle(element: AXUIElementCreateApplication(201)),
                              input: AXHandle(element: AXUIElementCreateApplication(202)), title: "Frontend",
                              verifiedComposer: true, document: "chat/1", placeholder: "Message ChatGPT", providerID: "42")
    let events = Mutex<[String]>([])

    func worker(ids: [String?] = ["42", "42"], duplicate: Bool = false, frontID: UInt32? = 42,
                reads: [DraftFocus], values: [String] = ["Hello", "Hello"],
                onNativeCheck: @escaping @Sendable () -> Void = {},
                beforePost: @escaping @Sendable () throws -> Void = {}) -> DraftDelivery {
        let focus = Mutex(ids)
        let snapshots = Mutex(reads)
        let drafts = Mutex(values)
        return DraftDelivery(inventory: { [self] in
            events.withLock { $0.append("windows") }
            await Task.yield()
            return (duplicate ? ["42", "99"] : ["42"]).map {
                PluginWindow(id: $0, app: target.app, pid: target.pid, title: target.title, space: nil, nativeWindowID: UInt32($0))
            }
        }, focusedID: { [self] in
            events.withLock { $0.append("provider") }
            await Task.yield()
            return focus.withLock { $0.isEmpty ? nil : $0.removeFirst() }
        }, frontWindowID: { [self] _ in
            events.withLock { $0.append("native") }
            onNativeCheck()
            return frontID
        }, read: { [self] pid, provider, expected in
            events.withLock { $0.append("AX") }
            guard var snapshot = snapshots.withLock({ $0.isEmpty ? nil : $0.removeFirst() }),
                  snapshot.pid == pid else { return nil }
            if let provider, !snapshot.matchesProviderWindow(provider, titles: [snapshot.title]) {
                return nil
            }
            if let expected {
                let value = drafts.withLock { $0.isEmpty ? nil : $0.removeFirst() }
                snapshot.draftMatches = DraftFocus.matchesDraft(value, expected: expected)
            }
            return snapshot
        }, postReturn: { [self] pid in
            try beforePost()
            events.withLock { $0.append("Return \(pid)") }
        })
    }

    var recorded: [String] { events.withLock { $0 } }
}

@Test func providerFocusChangeDuringCapturePreventsTyping() async {
    let f = DeliveryFixture()
    let worker = f.worker(ids: ["42", "99"], reads: [f.original, f.original])
    #expect(await worker.capture(pid: 201, provider: f.target) == nil)
    #expect(f.recorded == ["windows", "provider", "AX", "windows", "provider"])
}

@Test func providerDuplicateHiddenFromAXPreventsDelivery() async {
    let f = DeliveryFixture()
    let worker = f.worker(duplicate: true, reads: [f.original, f.original])
    #expect(await worker.capture(pid: 201, provider: f.target) == nil)
    #expect(await worker.deliver(original: f.original, provider: f.target, message: "Hello") == .changed)
    #expect(f.recorded == ["windows", "windows"])
}

@Test func providerFocusChangeDuringVerificationBlocksBothSendPaths() async {
    for confirmed in [false, true] {
        let f = DeliveryFixture()
        var original = f.original
        original.verifiedComposer = !confirmed
        let worker = f.worker(ids: ["42", "99"], reads: [original, original])
        let result = await worker.deliver(original: original, provider: f.target, message: "Hello",
                                          confirmedUntil: confirmed ? .distantFuture : nil)
        #expect(result == .changed)
        #expect(f.recorded == ["windows", "provider", "AX", "windows", "provider"])
    }
}

@Test func changedDraftOrEditorAtFinalReadNeverPostsReturn() async {
    for confirmed in [false, true] {
        for editText in [false, true] {
            let f = DeliveryFixture()
            var original = f.original
            original.verifiedComposer = !confirmed
            let replacement = DraftFocus(pid: 201, window: original.window,
                                         input: AXHandle(element: AXUIElementCreateApplication(203)), title: original.title,
                                         verifiedComposer: !confirmed, document: original.document,
                                         placeholder: original.placeholder, providerID: "42")
            let worker = f.worker(reads: [original, editText ? original : replacement],
                                  values: ["Hello", editText ? "New text" : "Hello"])
            let result = await worker.deliver(original: original, provider: f.target, message: "Hello",
                                              confirmedUntil: confirmed ? .distantFuture : nil)
            #expect(result == .changed)
            #expect(f.recorded == ["windows", "provider", "AX", "windows", "provider", "AX"])
        }
    }
}

@Test func genericOrMissingConversationContextRequiresManualSend() async {
    for description in [nil, "", "   ", "Message ChatGPT", "Text area", "Message input", "Reply to Claude…"] as [String?] {
        let f = DeliveryFixture()
        var original = f.original
        original.document = nil
        original.inputDescription = description
        let worker = f.worker(ids: ["42", "42", "42", "42"], reads: Array(repeating: original, count: 4))
        #expect(await worker.deliver(original: original, provider: f.target, message: "Hello") == .manual)
        #expect(await worker.deliver(original: original, provider: f.target, message: "Hello",
                                     confirmedUntil: .distantFuture) == .manual)
        #expect(!f.recorded.contains("Return 201"))
    }
}

@Test func verifiedDeliveryPostsExactlyOnceAfterFinalRead() async {
    let f = DeliveryFixture()
    let worker = f.worker(reads: [f.original, f.original])
    #expect(await worker.deliver(original: f.original, provider: f.target, message: "Hello") == .sent)
    #expect(f.recorded == ["windows", "provider", "AX", "windows", "provider", "AX", "native", "Return 201"])
}

@Test func spokenConfirmationRevalidatesDraftAndDeadline() async {
    for expired in [false, true] {
        let f = DeliveryFixture()
        var original = f.original
        original.providerID = nil
        original.nativeWindowID = 42
        original.verifiedComposer = false
        let worker = f.worker(reads: [original, original, original], values: ["Hello", "Hello", "Hello"])
        #expect(await worker.deliver(original: original, provider: nil, message: "Hello") == .awaitingConfirmation)
        #expect(f.recorded == ["AX"])
        let result = await worker.deliver(original: original, provider: nil, message: "Hello",
                                          confirmedUntil: expired ? .distantPast : .distantFuture)
        #expect(result == (expired ? .changed : .sent))
        #expect(f.recorded.filter { $0 == "Return 201" }.count == (expired ? 0 : 1))
    }
}

@Test func missingOrWrongProviderFocusStopsBeforeReadingEditor() async {
    for id in [nil, "43"] as [String?] {
        let f = DeliveryFixture()
        let worker = f.worker(ids: [id], reads: [f.original])
        #expect(await worker.capture(pid: 201, provider: f.target) == nil)
        #expect(f.recorded == ["windows", "provider"])
    }
}

@Test func recipientDescriptionCanIdentifyConversationWithoutDocument() async {
    let f = DeliveryFixture()
    var original = f.original
    original.document = nil
    original.inputDescription = "Message #frontend"
    original.verifiedComposer = false
    let worker = f.worker(reads: [original, original])
    let reply = await DraftReply.evaluate("send it", until: .distantFuture) { [original] in
        await worker.deliver(original: original, provider: f.target, message: "Hello", confirmedUntil: .distantFuture) == .sent
    }
    #expect(reply == .send)
    #expect(f.recorded.last == "Return 201")
}

@Test func nativeWindowChangeDuringLastAXReadBlocksTypingAndReturn() async {
    for frontID in [nil, 99] as [UInt32?] {
        let f = DeliveryFixture()
        let capture = f.worker(frontID: frontID, reads: [f.original, f.original])
        #expect(await capture.capture(pid: 201, provider: f.target) == nil)
        for confirmation in [nil, Date.distantFuture] as [Date?] {
            let worker = f.worker(frontID: frontID, reads: [f.original, f.original])
            let result = await worker.deliver(original: f.original, provider: f.target, message: "Hello",
                                              confirmedUntil: confirmation)
            #expect(result == .changed)
        }
        #expect(f.recorded.filter { $0 == "native" }.count == 3)
        #expect(!f.recorded.contains("Return 201"))
    }
}

@Test func nativeFocusUsesFrontmostNormalWindowOfVerifiedProcess() {
    func entry(_ pid: pid_t, _ layer: Int, _ id: CGWindowID) -> [String: Any] {
        [kCGWindowOwnerPID as String: pid, kCGWindowLayer as String: layer, kCGWindowNumber as String: id]
    }
    let windows = [entry(12, 0, 1), entry(201, 8, 2), entry(201, 0, 99), entry(201, 0, 42)]
    #expect(WindowDirectory.frontWindowID(pid: 201, windows: windows) == 99)
    #expect(WindowDirectory.frontWindowID(pid: 7, windows: windows) == nil)
}

@Test func providerCannotSubstituteOrOmitNativeWindowIdentity() async {
    let f = DeliveryFixture()
    for id in [nil, 0, 99] as [UInt32?] {
        var target = f.target
        target.nativeWindowID = id
        let worker = f.worker(reads: [f.original, f.original])
        #expect(await worker.capture(pid: 201, provider: target) == nil)
        #expect(await worker.deliver(original: f.original, provider: target, message: "Hello") == .changed)
    }
    #expect(f.recorded.allSatisfy { $0 == "windows" })
}

@Test func nonProviderWindowSwitchPreventsCaptureAndBothReturnPaths() async throws {
    let f = DeliveryFixture()
    var editor = f.original
    editor.providerID = nil
    let windows = Mutex<[UInt32]>([42, 99])
    let capture = DraftDelivery(frontWindowID: { _ in windows.withLock { $0.removeFirst() } },
                                read: { [editor] _, _, _ in editor })
    #expect(await capture.capture(pid: 201, provider: nil) == nil)
    for confirmed in [false, true] {
        editor.verifiedComposer = !confirmed
        let stable = f.worker(reads: [editor])
        let original = try #require(await stable.capture(pid: 201, provider: nil))
        #expect(original.nativeWindowID == 42)
        for id in [nil, 99] as [UInt32?] {
            let worker = f.worker(frontID: id, reads: [editor, editor])
            let result = await worker.deliver(original: original, provider: nil, message: "Hello",
                                              confirmedUntil: confirmed ? .distantFuture : nil)
            #expect(result == .changed)
            #expect(Array(f.recorded.suffix(3)) == ["AX", "AX", "native"])
        }
    }
    #expect(!f.recorded.contains("Return 201"))
}

@Test func sessionSelectionUsesTheSidebarOwnerInsteadOfFirstProcessMatch() {
    func window(_ title: String, _ id: String, pid: pid_t = 201) -> WindowDirectory.Window {
        WindowDirectory.Window(app: "ChatGPT", pid: pid, bundleURL: nil, title: title, frame: .zero,
                               minimized: false, element: nil, providerID: id)
    }
    let windows = [window("Billing", "1"), window("Frontend", "2", pid: 202), window("Frontend", "3")]
    func pick(_ titles: [String?], _ candidates: [WindowDirectory.Window]) -> String? {
        WindowDirectory.sessionWindow(pid: 201, title: "Frontend", axTitles: titles, candidates: candidates)?.providerID
    }
    #expect(pick(["Frontend", "Billing"], windows) == "3")
    #expect(pick(["Frontend"], windows + [window("Frontend", "4")]) == nil)
    #expect(pick(["Frontend", "Frontend"], windows) == nil)
    #expect(pick(["Frontend", nil], windows) == nil)
    #expect(pick(["Frontend"], Array(windows.dropLast())) == nil)
}

@Test func sameTitleAndEditorWithChangedRecipientNeverReceivesReturn() async {
    let fixture = DeliveryFixture()
    var other = fixture.original
    other.document = "chat/2"
    let worker = fixture.worker(reads: [fixture.original, other])
    let result = await worker.deliver(original: fixture.original, provider: fixture.target, message: "Hello",
                                      confirmedUntil: .distantFuture)
    #expect(result == .changed)
    #expect(fixture.recorded == ["windows", "provider", "AX", "windows", "provider", "AX"])
}

@Test(arguments: [true, false])
func takeoverBeforeReturnRequiresFreshDraftVerification(edited: Bool) async {
    let fixture = DeliveryFixture()
    let token = InputInterlock()
    let worker = fixture.worker(ids: Array(repeating: "42", count: 4),
                                reads: Array(repeating: fixture.original, count: 4),
                                values: ["Hello", "Hello", "Hello", edited ? "Edited" : "Hello"],
                                onNativeCheck: { token.interrupt() })
    let result = await InputInterlock.$current.withValue(token) {
        await worker.deliver(original: fixture.original, provider: fixture.target, message: "Hello")
    }
    #expect(result == .awaitingConfirmation)
    #expect(fixture.recorded.last == "native")
    #expect(!fixture.recorded.contains("Return 201"))
    let retry = await InputInterlock.$current.withValue(InputInterlock()) {
        await worker.deliver(original: fixture.original, provider: fixture.target, message: "Hello",
                             confirmedUntil: .distantFuture)
    }
    #expect(retry == (edited ? .changed : .sent))
    #expect(fixture.recorded.filter { $0 == "Return 201" }.count == (edited ? 0 : 1))
}

@Test(arguments: [false, true])
func takeoverInsideReturnPost(confirmed: Bool) async {
    let fixture = DeliveryFixture()
    let token = InputInterlock()
    let worker = fixture.worker(reads: [fixture.original, fixture.original], beforePost: {
        token.interrupt()
        try token.check()
    })
    let result = await InputInterlock.$current.withValue(token) {
        await worker.deliver(original: fixture.original, provider: fixture.target, message: "Hello",
                             confirmedUntil: confirmed ? .distantFuture : nil)
    }
    #expect(token.stopped)
    #expect(result == (confirmed ? .changed : .awaitingConfirmation))
    #expect(!fixture.recorded.contains("Return 201"))
}
