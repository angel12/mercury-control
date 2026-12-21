import Foundation
import ApplicationServices
import MercuryMCPKit
import Testing
@testable import MercuryControl

@Suite struct MCPTests {
    typealias Object = [String: Any]
    private func object(_ data: Data?) throws -> Object {
        let bytes = try #require(data)
        return try #require(JSONSerialization.jsonObject(with: bytes) as? Object)
    }

    @Test func lifecycleAndClosedToolList() throws {
        var server = MCPProtocol()
        var reads = 0
        func call(_ json: String) -> Data? {
            server.handle(Data(json.utf8)) { operation in
                #expect(operation == .observe)
                reads += 1
                return .observation(.init(controls: [.init(role: "AXButton", label: "Save")], truncated: false))
            }
        }
        let observe = #"{"jsonrpc":"2.0","id":"abc","method":"tools/call","params":{"name":"observe","arguments":{}}}"#
        #expect(try object(call(observe))["error"] != nil)
        #expect(try object(call("not valid JSON"))["error"] != nil)
        #expect(try object(call(#"{"jsonrpc":"2.0","id":true,"method":"ping"}"#))["error"] != nil)
        let initReply = try object(call(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}"#))
        #expect((initReply["result"] as? Object)?["protocolVersion"] as? String == "2025-06-18")
        #expect(try object(call(observe))["error"] != nil)
        #expect(call(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#) == nil)
        let list = try object(call(#"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#))
        let tools = try #require((list["result"] as? Object)?["tools"] as? [Object])
        #expect(tools.compactMap { $0["name"] as? String } == ["observe", "execute", "stop", "status"])
        for name in ["execute", "stop", "status", "yes", "observe"] {
            let invalid = #"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"\#(name)","arguments":{"command":"yes"}}}"#
            #expect(try object(call(invalid))["error"] != nil)
        }
        #expect(call(#"{"jsonrpc":"2.0","method":"tools/call","params":{"name":"observe"}}"#) == nil)
        #expect(reads == 0)
        let reply = try object(call(observe))
        #expect(reads == 1)
        #expect(reply["id"] as? String == "abc")
        let content = try #require((reply["result"] as? Object)?["content"] as? [Object])
        let text = try #require(content.first?["text"] as? String)
        let snapshot = try JSONDecoder().decode(MCPObservation.self, from: Data(text.utf8))
        #expect(snapshot.controls == [.init(role: "AXButton", label: "Save")])
    }

    @Test func screenVocabularyCannotSupplyApproval() {
        #expect(SpeechEngine.rescoredTranscript(raw: "a blue tab", candidate: "Approve Tab.") == "a blue tab")
        #expect(SpeechEngine.rescoredTranscript(raw: "approve escape", candidate: "Mercury, approve Escape!") == "approve escape")
        #expect(SpeechEngine.rescoredTranscript(raw: "open cloud", candidate: "open Claude") == "open Claude")
    }

    @Test func strictCommandAndStopSchemas() throws {
        var server = MCPProtocol()
        var operations: [MCPRequest] = []
        let id = UUID()
        func send(_ line: String) -> Data? {
            server.handle(Data(line.utf8)) { request in
                operations.append(request)
                switch request {
                case .execute: return .accepted(id)
                case .stop: return .stopped(id)
                case .status: return .status(id, .posted)
                case .observe: return .unavailable
                }
            }
        }
        _ = send(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25"}}"#)
        _ = send(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#)
        func call(_ name: String, _ args: String) throws -> Object {
            try object(send(#"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"\#(name)","arguments":\#(args)}}"#))
        }
        for text in ["yes", "approve tab", "mute", "plugin", "press enter", "press tab and press escape"] {
            #expect(try call("execute", #"{"command":"\#(text)"}"#)["error"] != nil)
        }
        #expect(try call("execute", #"{"command":"press tab","approved":true}"#)["error"] != nil)
        #expect(try call("stop", "{}")["error"] != nil)
        #expect(try call("stop", #"{"requestId":"all"}"#)["error"] != nil)
        #expect(try call("status", #"{"requestId":"all"}"#)["error"] != nil)
        #expect(try call("status", #"{"requestId":"\#(id.uuidString)","approved":true}"#)["error"] != nil)
        #expect(operations.isEmpty)
        #expect(try call("execute", #"{"command":"press escape"}"#)["result"] != nil)
        #expect(try call("stop", #"{"requestId":"\#(id.uuidString)"}"#)["result"] != nil)
        #expect(try call("status", #"{"requestId":"\#(id.uuidString)"}"#)["result"] != nil)
        #expect(operations == [.execute(.escape), .stop(id), .status(id)])
    }

    @MainActor private func focus(_ pid: pid_t = 40, secure: Bool = false) -> KeyboardFocus {
        let handle = AXHandle(element: AXUIElementCreateApplication(pid))
        return KeyboardFocus(window: handle, input: handle, pid: pid, app: "test.fixture", role: "AXButton",
                             secure: secure, button: nil, title: nil, document: nil, value: nil,
                             inputDescription: nil, defaultControl: nil, selection: nil)
    }

    @Test @MainActor func alwaysOnRequiresWakeAndNearMissNeverFallsThrough() async throws {
        let model = AppModel()
        var sent = 0
        let reply = await model.requestMCP(.tab, owner: UUID(), current: { true }, read: { focus() },
                                           post: { _, _ in sent += 1 })
        guard case .accepted = reply else { Issue.record("Expected prompt"); return }
        for text in ["approve tab", "Mercury approve the tab", "uh approve tab", "approve tab please", "Mercury tab",
                     "Mercury approved the tab", "Mercury a proof the tab", "Mercury approof tab"] {
            let attempt = try #require(AppModel.mcpApprovalAttempt(text, hold: false))
            await model.dispatchAcceptedTranscript(attempt.text, addressedVoice: attempt.addressed)
            #expect(model.confirmationPrompt?.contains("approve tab") == true)
            #expect(sent == 0)
        }
        #expect(AppModel.mcpApprovalAttempt("approve tab", hold: true)?.addressed == true)
        #expect(AppModel.mcpApprovalAttempt("open Safari", hold: false) == nil)
        let valid = try #require(AppModel.mcpApprovalAttempt("Mercury, approve tab", hold: false))
        await model.dispatchAcceptedTranscript(valid.text, addressedVoice: valid.addressed)
        #expect(sent == 1)
    }

    @Test @MainActor func localApprovalOnlyAndSingleDelivery() async throws {
        let model = AppModel()
        let owner = UUID()
        var delivered = [MCPKey]()
        let reply = await model.requestMCP(.tab, owner: owner, current: { true },
                                           read: { focus() }, post: { key, _ in delivered.append(key) })
        guard case .accepted(let id) = reply else { Issue.record("Request rejected"); return }
        #expect(model.confirmationPrompt?.contains("approve tab") == true)
        #expect(model.mcpStatus(owner: UUID(), id: id) == nil)
        #expect(model.mcpStatus(owner: owner, id: id) == .pending)
        #expect(!model.cancelMCP(owner: UUID(), id: id))
        #expect(!model.cancelMCP(owner: owner, id: UUID()))
        await model.dispatchAcceptedTranscript("yes", addressedVoice: true)
        await model.dispatchAcceptedTranscript("approve escape", addressedVoice: true)
        await model.dispatchAcceptedTranscript("approve tab")
        #expect(delivered.isEmpty)
        await model.dispatchAcceptedTranscript("approve tab", addressedVoice: true)
        await model.dispatchAcceptedTranscript("approve tab", addressedVoice: true)
        #expect(delivered == [.tab])
        #expect(model.mcpStatus(owner: owner, id: id) == .posted)
        guard case .status(id, .posted) = model.stopMCP(owner: owner, id: id) else {
            Issue.record("Late stop lost the posted outcome"); return
        }
        model.disconnectMCP(owner: owner)
        #expect(model.mcpStatus(owner: owner, id: id) == nil)
        #expect(!model.cancelMCP(owner: owner, id: id))
    }

    @Test(arguments: ["stop", "disconnect", "duringRead", "focus", "deny", "revoked", "mute"])
    @MainActor func cancelledMCPNeverPosts(_ step: String) async {
        let model = AppModel()
        let owner = UUID()
        var reads = 0
        var requestID: UUID?
        let reply = await model.requestMCP(.escape, owner: owner, current: { step != "revoked" || reads < 2 },
            read: {
                reads += 1
                if reads == 2 && step == "duringRead" { model.cancelMCP(owner: owner, id: requestID) }
                return focus(reads == 2 && step == "focus" ? 41 : 40)
            }, post: { _, _ in Issue.record("Unexpected key delivery") })
        guard case .accepted(let id) = reply else { Issue.record("Request rejected"); return }
        requestID = id
        let competing = await model.requestMCP(.tab, owner: owner, current: { true }, read: {
            Issue.record("Read during prompt"); return nil
        })
        guard case .busy = competing else { Issue.record("Competing request accepted"); return }
        switch step {
        case "stop":
            guard case .stopped(id) = model.stopMCP(owner: owner, id: id) else {
                Issue.record("Pending request did not stop"); return
            }
        case "disconnect": model.disconnectMCP(owner: owner)
        case "deny": await model.dispatchAcceptedTranscript("no", addressedVoice: true)
        case "mute": model.send(.toggleMute)
        default: break
        }
        await model.dispatchAcceptedTranscript("approve escape", addressedVoice: true)
        #expect(model.confirmationPrompt == nil)
        let expected: MCPKeyStatus? = switch step {
        case "disconnect": nil
        case "stop", "duringRead": .stopped
        case "deny": .declined
        default: .cancelled
        }
        #expect(model.mcpStatus(owner: owner, id: id) == expected)
        if step == "revoked" {
            guard case .status(id, .cancelled) = model.stopMCP(owner: owner, id: id) else {
                Issue.record("Queued stop lost the cancellation"); return
            }
        }
        #expect(!model.cancelMCP(owner: owner))
    }

    @Test @MainActor func recentReceiptsAreBounded() async {
        let model = AppModel()
        let owner = UUID()
        var ids = [UUID]()
        for _ in 0..<17 {
            let reply = await model.requestMCP(.tab, owner: owner, current: { true }, read: { focus() },
                                               post: { _, _ in Issue.record("Unexpected key delivery") })
            guard case .accepted(let id) = reply else { Issue.record("Request rejected"); return }
            ids.append(id)
            #expect(model.cancelMCP(owner: owner, id: id))
        }
        #expect(model.mcpStatus(owner: owner, id: ids[0]) == nil)
        #expect(ids.dropFirst().allSatisfy { model.mcpStatus(owner: owner, id: $0) == .stopped })
    }

    @Test @MainActor func physicalInputDuringFinalReadCancelsKey() async {
        let model = AppModel()
        let interlock = InputInterlock()
        var reads = 0
        let result = await model.requestMCP(.tab, owner: UUID(), current: { true }, read: {
            reads += 1
            if reads == 2 { interlock.interrupt() }
            return focus()
        }, post: { _, _ in Issue.record("Posted after physical input") })
        guard case .accepted = result else { Issue.record("Expected prompt"); return }
        await InputInterlock.$current.withValue(interlock) {
            await model.dispatchAcceptedTranscript("approve tab", addressedVoice: true)
        }
        #expect(reads == 2)
        #expect(model.confirmationPrompt == nil)
        #expect(model.feedback?.succeeded == false)
    }

    @Test(arguments: [false, true])
    @MainActor func approvalCannotOutliveDeadlineDuringFocusCheck(queryDuringRead: Bool) async {
        var now = ContinuousClock.now
        let desktop = ClickDesktop(trusted: { true }, snapshot: { nil }, navigate: { _, _ in },
                                   press: { _, _, _, _ in throw CancellationError() }, scoring: { nil },
                                   confirmRiskyClicks: { true }, now: { now },
                                   waitUntil: { _ in throw CancellationError() })
        let model = AppModel(desktop: desktop)
        var reads = 0
        let owner = UUID()
        var requestID: UUID?
        let reply = await model.requestMCP(.tab, owner: owner, current: { true }, read: {
            reads += 1
            if reads == 2 { now += .seconds(8) }
            if reads == 2, queryDuringRead, let id = requestID {
                #expect(model.mcpStatus(owner: owner, id: id) == .expired)
                guard case .status(id, .expired) = model.stopMCP(owner: owner, id: id) else {
                    Issue.record("Late stop replaced expiry"); return nil
                }
            }
            return focus()
        }, post: { _, _ in Issue.record("Posted after expiry") })
        guard case .accepted(let id) = reply else { Issue.record("Expected a pending prompt"); return }
        requestID = id
        await model.dispatchAcceptedTranscript("approve tab", addressedVoice: true)
        #expect(model.mcpStatus(owner: owner, id: id) == .expired)
        #expect(reads == 2)
        #expect(model.confirmationPrompt == nil)
    }

    @Test @MainActor func voicePreemptsPreparationAndSecureFocusIsDenied() async {
        let model = AppModel()
        let owner = UUID()
        let reply = await model.requestMCP(.tab, owner: owner, current: { true }, read: {
            model.send(.speechStarted)
            model.send(.speechEnded)
            model.send(.actionFinished)
            return focus()
        })
        guard case .busy = reply else { Issue.record("Voice lost priority"); return }
        let secure = await model.requestMCP(.tab, owner: owner, current: { true }, read: { focus(secure: true) })
        guard case .unavailable = secure else { Issue.record("Secure target accepted"); return }
        #expect(model.confirmationPrompt == nil)
    }

    private let frame = CGRect(x: 0, y: 0, width: 100, height: 100)

    @Test func pruneBeforeReadingSensitiveLabelsOrChildren() throws {
        var inspected = [Int]()
        var labelled = [Int]()
        let snapshot = MCPReader.walk(0, visible: frame, inspect: { id in
            inspected.append(id)
            let roles = ["AXWindow", "AXGroup", "AXTextField", "AXTextArea", "AXStaticText",
                         "AXSecureTextField", "AXGroup", "AXButton", "AXButton", "AXButton", "AXGroup"]
            return .init(role: roles[id], subrole: id == 1 ? "AXSecureTextField" : "",
                         frame: id == 7 ? frame.offsetBy(dx: 300, dy: 0) : frame, hidden: id == 6)
        }, children: { id in
            if id == 0 { return Array(1...8) }
            Issue.record("Unexpected traversal of \(id)")
            return [9]
        }, label: { id, _ in
            labelled.append(id)
            return id == 8 ? "  Save\n\t as\u{0}…" : "PRIVATE"
        })
        #expect(inspected == Array(0...8))
        #expect(labelled == [8])
        #expect(snapshot.controls == [.init(role: "AXButton", label: "Save as …")])
        let encoded = String(decoding: try JSONEncoder().encode(snapshot), as: UTF8.self)
        #expect(!encoded.contains("PRIVATE"))
    }

    @Test func clipToDisplayBeforeReadingLabels() {
        // The child spans the display edge but its visible portion is entirely offscreen.
        let display = CGRect(x: 0, y: 0, width: 50, height: 100)
        for clip in [CGRect.zero, CGRect(x: 60, y: 0, width: 40, height: 100), CGRect.infinite] {
            let snapshot = MCPReader.walk(0, visible: frame, displays: [display], inspect: { id in
                .init(role: id == 0 ? "AXGroup" : "AXButton", subrole: "", frame: id == 0 ? clip : frame)
            }, children: { _ in [1] }, label: { _, _ in
                Issue.record("Read a clipped label")
                return "PRIVATE"
            })
            #expect(snapshot.controls.isEmpty)
        }
    }

    @Test func skipSelectionControls() {
        for role in ["AXMenuButton", "AXPopUpButton"] {
            let snapshot = MCPReader.walk(0, visible: frame, inspect: { _ in
                .init(role: role, subrole: "", frame: frame)
            }, children: { _ in Issue.record("Read selection children"); return [] },
               label: { _, _ in Issue.record("Read selected value"); return "PRIVATE" })
            #expect(snapshot.controls.isEmpty)
        }
    }

    @Test @MainActor func cancelledPairingCannotActivate() async throws {
        let model = AppModel()
        let access = model.mcp
        access.approve(UUID())
        #expect(!access.connected)
        access.pair("invalid", model: model)
        #expect(access.active)
        access.disconnect()
        access.approve(UUID())
        try await Task.sleep(for: .milliseconds(50))
        #expect(!access.active && !access.connected && access.launcher == nil)
        #expect(access.status == "Disconnected")
    }

    @Test func boundedTreeAndLabels() {
        let snapshot = MCPReader.walk(0, visible: frame, inspect: { id in
            .init(role: id == 0 ? "AXWindow" : "AXLink", subrole: "", frame: frame)
        }, children: { _ in Array(1...500) }, label: { _, _ in String(repeating: "x", count: 5000) })
        #expect(snapshot.truncated)
        #expect(snapshot.controls.count == 64)
        #expect(snapshot.controls.allSatisfy { $0.label.count == 96 })
        let cycle = MCPReader.walk(0, visible: frame, inspect: { _ in
            .init(role: "AXGroup", subrole: "", frame: frame)
        }, children: { [$0] }, label: { _, _ in "unreachable" })
        #expect(cycle.truncated && cycle.controls.isEmpty)
    }

    @Test @MainActor func voicePreemptsReadEvenIfCommandFinishes() async {
        let model = AppModel()
        let result = await model.observeForMCP {
            model.send(.speechStarted)
            model.send(.speechEnded)
            model.send(.actionFinished)
            return .observation(.init(controls: [], truncated: false))
        }
        guard case .busy = result else { Issue.record("Stale result released"); return }
        model.send(.speechStarted)
        let busy = await model.observeForMCP { Issue.record("Read while hearing"); return .unavailable }
        guard case .busy = busy else { Issue.record("Expected busy"); return }
    }

    private final class BundleMarker: NSObject {}

    @Test func bridgeRepliesBeforeEOFAndRejectsOversizedFrames() throws {
        let process = Process()
        process.executableURL = Bundle(for: BundleMarker.self).bundleURL.deletingLastPathComponent()
            .appending(path: "MercuryMCP")
        let input = Pipe(), output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        try process.run()
        defer { if process.isRunning { process.terminate() } }
        let writer = input.fileHandleForWriting
        let reader = output.fileHandleForReading
        func exchange(_ line: String) throws -> Object {
            try writer.write(contentsOf: Data((line + "\n").utf8))
            var event = pollfd(fd: reader.fileDescriptor, events: Int16(POLLIN), revents: 0)
            try #require(poll(&event, 1, 3000) == 1)
            return try object(reader.availableData)
        }
        let initReply = try exchange(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25"}}"#)
        #expect(initReply["result"] != nil)
        try writer.write(contentsOf: Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8) + Data([10]))
        let invalid = try exchange(String(repeating: "x", count: MCPChannel.limit + 1))
        #expect(invalid["error"] != nil)
        let observe = #"{"jsonrpc":"2.0","method":"tools/call","id":3,"params":{"name":"observe"}}"#
        let first = try exchange(observe)
        let second = try exchange(observe)
        let result = try #require(first["result"] as? Object)
        #expect(result["isError"] as? Bool == true)
        let text = try #require((result["content"] as? [Object])?.first?["text"] as? String)
        #expect(text.contains("pair a trusted client"))
        #expect((second["result"] as? NSDictionary) == (first["result"] as? NSDictionary))
        try writer.close()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)
    }

    @Test func refusesUntrustedPeersAndInvalidCodes() throws {
        let code = String(UUID().uuidString.suffix(12))
        #expect(throws: MCPChannel.Failure.invalid) { try MCPChannel.connect(code: "../../unsafe") }
        #expect(throws: MCPChannel.Failure.unavailable) { try MCPChannel.connect(code: code) }
        let listener = try MCPChannel.listener(code: code)
        #expect(throws: MCPChannel.Failure.untrusted) { try MCPChannel.connect(code: code) }
        // The rejected client has already closed. Either socket setup or authentication can reject it.
        #expect(throws: MCPChannel.Failure.self) { try listener.acceptApp() }
    }
}
