import AppKit
import MercuryCore
import Synchronization
import Testing
@testable import MercuryControl

private final class DriverFixture: Sendable {
    let calls = Mutex<[CuaDriver.Tool]>([])
    let window = CuaDriver.Window(pid: 25, id: 37, frame: CGRect(x: -500, y: 50, width: 480, height: 352))
    let snapshot = """
    {"pid":25,"window_id":37,"snapshot_id":"s00000001","elements":[
      {"role":"AXWindow","element_token":"s00000001:0","frame":{"x":-500,"y":50,"w":480,"h":352}},
      {"role":"AXButton","element_token":"s00000001:1","frame":{"x":-450,"y":100,"w":90,"h":30}}]}
    """

    func driver(reply: String = #"{"delivery":{"mode":"background"},"effect":"unverifiable"}"#,
                expectedToken: String = "s00000001:0") -> CuaDriver {
        CuaDriver { [self] tool, data, _ in
            calls.withLock { $0.append(tool) }
            let args = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
            if tool == .end { return Data() }
            #expect(args["pid"] as? Int == 25)
            #expect(args["window_id"] as? Int == 37)
            if tool == .read {
                #expect(args["include_screenshot"] as? Bool == false)
                return Data(snapshot.utf8)
            }
            #expect(args["element_token"] as? String == expectedToken)
            #expect(args["direction"] as? String == "down")
            #expect(args["amount"] as? Int == 9)
            #expect(args["delivery_mode"] as? String == "background")
            return Data(reply.utf8)
        }
    }
}

@Suite struct CuaDriverTests {
    @Test func gazeAndWindowTargeting() async throws {
        for gaze in [true, false] {
            let fixture = DriverFixture()
            let driver = fixture.driver(expectedToken: gaze ? "s00000001:1" : "s00000001:0")
            let result = try await driver.scroll(.down, amount: .normal, window: fixture.window,
                                                 point: gaze ? CGPoint(x: -420, y: 112) : nil, current: { true })
            #expect(result.contains("unverified"))
            #expect(fixture.calls.withLock { $0 } == [.read, .scroll, .end])
        }
    }

    @Test func changedWindowStopsBeforeInput() async {
        let fixture = DriverFixture()
        await #expect(throws: CuaDriver.Failure.stale) {
            try await fixture.driver().scroll(.down, amount: .normal, window: fixture.window, point: nil, current: { false })
        }
        #expect(fixture.calls.withLock { $0 } == [.read, .end])
    }

    @Test func takeoverBeforeDelivery() async {
        let fixture = DriverFixture()
        let token = InputInterlock()
        await InputInterlock.$current.withValue(token) {
            await #expect(throws: ActionExecutor.Failure.self) {
                try await fixture.driver().scroll(.down, amount: .normal, window: fixture.window, point: nil) {
                    token.interrupt()
                    return true
                }
            }
        }
        #expect(fixture.calls.withLock { $0 } == [.read, .end])
    }

    @Test func noReplayOnMalformedResponse() async {
        let fixture = DriverFixture()
        await #expect(throws: CuaDriver.Failure.uncertain) {
            try await fixture.driver(reply: "{}").scroll(.down, amount: .normal, window: fixture.window,
                                                          point: nil, current: { true })
        }
        #expect(fixture.calls.withLock { $0 } == [.read, .scroll, .end])
    }
}

extension CuaDriverTests {
    @Test func staleWindowGeometryRejectsToken() async {
        let fixture = DriverFixture()
        let moved = CuaDriver.Window(pid: 25, id: 37, frame: fixture.window.frame.offsetBy(dx: 1, dy: 0))
        await #expect(throws: CuaDriver.Failure.stale) {
            try await fixture.driver().scroll(.down, amount: .normal, window: moved, point: nil, current: { true })
        }
        #expect(fixture.calls.withLock { $0 } == [.read, .end])
    }

    @Test func cancellationCleansUpWithoutSending() async throws {
        let fixture = DriverFixture()
        let task = Task {
            try await fixture.driver().scroll(.down, amount: .normal, window: fixture.window, point: nil) {
                withUnsafeCurrentTask { $0?.cancel() }
                return true
            }
        }
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(fixture.calls.withLock { $0 } == [.read, .end])
    }
}

extension CuaDriverTests {
    @Test(arguments: ["activated", "partial", "wrongWindow", "unverified", "neverFocused"])
    func focusRequiresExactWindowReadback(outcome: String) async throws {
        let fixture = DriverFixture()
        let driver = CuaDriver { tool, data, _ in
            fixture.calls.withLock { $0.append(tool) }
            if tool == .read { return Data(fixture.snapshot.utf8) }
            if tool == .focus {
                let args = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
                #expect(Set(args.keys) == ["pid", "window_id", "session"])
                #expect(args["pid"] as? Int == 25 && args["window_id"] as? Int == 37)
            }
            let reply = """
            {"status":"\(outcome == "partial" ? "partial" : "activated")","pid":25,"window_id":\(outcome == "wrongWindow" ? 38 : 37),
             "activated":true,"exact_window_effect":{"verified":\(outcome != "unverified")}}
            """
            return Data(reply.utf8)
        }
        let checks = Mutex(0)
        let action = CuaDriver.Action.focus {
            checks.withLock { $0 += 1; return $0 == 3 && outcome != "neverFocused" }
        }
        if outcome == "activated" {
            _ = try await driver.perform(action, window: fixture.window) { true }
        } else {
            await #expect(throws: CuaDriver.Failure.uncertain) {
                try await driver.perform(action, window: fixture.window) { true }
            }
        }
        if outcome == "activated" { #expect(checks.withLock { $0 } == 3) }
        if outcome != "activated" && outcome != "neverFocused" { #expect(checks.withLock { $0 } == 0) }
        #expect(fixture.calls.withLock { $0 } == [.read, .focus, .end])
    }

    @Test(arguments: ["renamed", "disabled", "duplicate", "secure", "truncated", "incomplete", "moved", "oversized"])
    func rejectsUnsafeControls(reason: String) async {
        let fixture = DriverFixture()
        let typing = reason == "secure" || reason == "oversized"
        let role = typing ? "AXTextField" : "AXButton"
        let control = """
        {"role":"\(role)","label":"Save","actions":["AXPress"],"enabled":\(reason != "disabled"),
         "subrole":"\(reason == "secure" ? "AXSecureTextField" : "")","element_token":"s1:1",
         "frame":{"x":-450,"y":100,"w":90,"h":30}}
        """
        let snapshot = """
        {"pid":25,"window_id":37,"snapshot_id":"s1","returned_element_count":\(reason == "duplicate" ? 3 : 2),"total_element_count":\(reason == "incomplete" || reason == "duplicate" ? 3 : 2),"truncated":\(reason == "truncated"),"elements":[
        {"role":"AXWindow","element_token":"s1:0","frame":{"x":-500,"y":50,"w":480,"h":352}},
        \(control)\(reason == "duplicate" ? "," + control : "")]}
        """
        let driver = CuaDriver { tool, _, _ in
            fixture.calls.withLock { $0.append(tool) }
            return Data(snapshot.utf8)
        }
        let rect = CGRect(x: -450, y: reason == "moved" ? 101 : 100, width: 90, height: 30)
        let action: CuaDriver.Action = typing
            ? .type(role, rect, String(repeating: "a", count: reason == "oversized" ? 4096 : 1))
            : .click(role, rect, reason == "renamed" ? "Delete" : "Save")
        let failure: CuaDriver.Failure = reason == "oversized" ? .tooLong : .stale
        await #expect(throws: failure) {
            try await driver.perform(action, window: fixture.window) { true }
        }
        #expect(fixture.calls.withLock { $0 } == [.read, .end])
    }
}

extension CuaDriverTests {
    @Test func focusMustBeStableAndUnambiguous() {
        let window = DriverFixture().window
        let twin = CuaDriver.Window(pid: window.pid, id: window.id + 1, frame: window.frame)
        let moved = window.frame.offsetBy(dx: 20, dy: 0)
        #expect(ActionExecutor.stableWindow(window, focusedFrame: window.frame, visible: [window]) == window)
        #expect(ActionExecutor.stableWindow(window, focusedFrame: moved, visible: [window]) == nil)
        #expect(ActionExecutor.stableWindow(window, focusedFrame: window.frame, visible: [twin]) == nil)
        #expect(ActionExecutor.stableWindow(window, focusedFrame: window.frame, visible: [window, twin]) == nil)
    }
}

extension CuaDriverTests {
    @Test(arguments: [CuaDriver.Tool.click, .type])
    func exactDeliveryUsesOnlyTheBoundToken(tool: CuaDriver.Tool) async throws {
        let fixture = DriverFixture()
        let role = tool == .type ? "AXTextField" : "AXButton"
        let rect = CGRect(x: -450, y: 100, width: 90, height: 30)
        let phrase = "private phrase 🌎"
        let action: CuaDriver.Action = tool == .type ? .type(role, rect, phrase) : .click(role, rect, "Save")
        let session = Mutex<String?>(nil)
        let driver = CuaDriver { step, data, validate in
            fixture.calls.withLock { $0.append(step) }
            let args = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
            let id = try #require(args["session"] as? String)
            if step == .read { session.withLock { $0 = id } }
            #expect(session.withLock { $0 } == id)
            #expect(args["text"] as? String == (step == .type ? phrase : nil))
            if step == .end { return Data() }
            #expect(args["pid"] as? Int == 25 && args["window_id"] as? Int == 37)
            if step == .read {
                #expect(args["include_screenshot"] as? Bool == false)
                #expect(args["query"] as? String == role)
                let snapshot = fixture.snapshot
                    .replacingOccurrences(of: #""elements":["#, with: #""returned_element_count":2,"total_element_count":2,"truncated":false,"elements":["#)
                    .replacingOccurrences(of: #""AXButton""#, with: "\"\(role)\",\"actions\":[\"AXPress\"],\"label\":\"Save\"")
                return Data(snapshot.utf8)
            }
            #expect(step == tool)
            #expect(validate != nil)
            #expect(args["element_token"] as? String == "s00000001:1")
            #expect(args["delivery_mode"] as? String == "background")
            #expect(args["x"] == nil && args["y"] == nil)
            return Data(#"{"delivery":{"mode":"background"},"effect":"confirmed"}"#.utf8)
        }
        _ = try await driver.perform(action, window: fixture.window) { true }
        #expect(fixture.calls.withLock { $0 } == [.read, tool, .end])
    }
}

extension CuaDriverTests {
    @Test func delayedEditWaitsForExactReplacement() async throws {
        let values = Mutex(["Hello old friend", "Hello Me friend", "Hello Mercury 🌎 friend"])
        try await CuaDriver.observe {
            let value = values.withLock { $0.isEmpty ? nil : $0.removeFirst() }
            return KeyboardFocus.verifiedEdit(before: "Hello old friend", selection: NSRange(location: 6, length: 3),
                                              inserted: "Mercury 🌎", after: value)
        }
        #expect(values.withLock { $0.isEmpty })
    }

    @Test(arguments: [true, false])
    func cancellationDependsOnDispatch(started: Bool) async {
        let fixture = DriverFixture()
        let driver = CuaDriver { tool, _, _ in
            fixture.calls.withLock { $0.append(tool) }
            if tool == .read { return Data(fixture.snapshot.utf8) }
            if tool == .end { return Data() }
            if started { throw CancellationError() }
            throw CuaDriver.Failure.cancelled
        }
        do {
            _ = try await driver.scroll(.down, amount: .normal, window: fixture.window, point: nil) { true }
            Issue.record("Unexpected success")
        } catch is CancellationError {
            #expect(!started)
        } catch {
            #expect(started && error as? CuaDriver.Failure == .uncertain)
        }
        #expect(fixture.calls.withLock { $0 } == [.read, .scroll, .end])
    }
}
