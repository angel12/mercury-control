import Foundation
import Synchronization
import Testing
@testable import MercuryControl

@Suite(.serialized) @MainActor struct T3OperationTests {
    private let options = T3LaunchOptions(provider: "provider", model: "model", worktree: true)
    private func session(operate: Bool = true) async throws -> T3Session {
        T3Fixture.state.withLock { $0 = .init() }
        let endpoint = try T3Discovery("http://localhost:9292/mcp")
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [T3Fixture.self]
        let client = T3Client(endpoint, configuration: config)
        let grant = T3Grant(address: endpoint.resource.absoluteString, token: "fixture",
                            expiration: .now.addingTimeInterval(600), operate: operate)
        let session = T3Session(client: client, grant: grant)
        _ = try await session.discover()
        return session
    }

    @Test(arguments: ["approve", "cancel", "disconnect", "mute", "interrupted", "preflight", "overlap"])
    func voiceReview(_ action: String) async throws {
        T3Fixture.state.withLock { $0 = .init() }
        let store = TestGrantStore()
        let grant = T3Grant(address: "http://localhost:9292/mcp", token: "test", expiration: .now.addingTimeInterval(600), operate: true)
        store.store(String(decoding: try JSONEncoder().encode(grant), as: UTF8.self), for: "")
        let connection = T3Connection(store: store, configuration: {
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [T3Fixture.self]
            return config
        })
        connection.voice.presentPanel = false
        let model = AppModel(t3: connection)
        func say(_ text: String) async {
            await model.dispatchAcceptedTranscript("Mercury, " + text, addressedVoice: true, spokenAt: .now)
        }
        func settle() async throws {
            let deadline = ContinuousClock.now + .seconds(3)
            while (connection.busy || (connection.voice.active && !connection.voice.reviewing)), .now < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
        }
        await say("T3 send Build saying Exact message.")
        try await settle()
        try #require(connection.voice.reviewing)
        #expect(connection.voice.result.contains("Exact message."))
        let utterance = UUID()
        if action == "approve" {
            await model.dispatchAcceptedTranscript("T3 confirm", spokenAt: .now)
            await say("yes")
        }
        #expect(T3Fixture.state.withLock { $0.writes.isEmpty })
        switch action {
        case "interrupted":
            T3Fixture.state.withLock { $0.interrupt = { await model.handle(.speechStarted(utterance)) } }
        case "cancel": await say("stop task")
        case "disconnect": connection.disconnect()
        case "mute": model.send(.toggleMute)
        default: break
        }
        if action == "overlap" {
            let approval = UUID()
            await model.handle(.speechStarted(approval))
            await model.handle(.speechStarted(utterance))
            await model.dispatchAcceptedTranscript("Mercury, T3 confirm", addressedVoice: true, spokenAt: .now, utterance: approval)
            await model.dispatchAcceptedTranscript("Mercury, cancel", addressedVoice: true, spokenAt: .now, utterance: utterance)
            #expect(connection.voice.result.contains("Nothing was sent"))
        } else {
            await say("T3 confirm")
        }
        if action == "preflight" {
            await model.handle(.speechStarted(utterance))
            await model.dispatchAcceptedTranscript("Mercury, cancel", addressedVoice: true, spokenAt: .now, utterance: utterance)
            #expect(connection.voice.result.contains("Nothing was sent"))
        }
        try await settle()
        if action == "approve" {
            await say("T3 confirm")
            try await settle()
        }
        if action == "interrupted" {
            await model.dispatchAcceptedTranscript("Mercury, T3 confirm", addressedVoice: true, spokenAt: .now, utterance: utterance)
            #expect(connection.voice.result == T3Failure.uncertain.rawValue)
        }
        let sent = action == "approve" || action == "interrupted"
        #expect(T3Fixture.state.withLock { $0.writes } == (sent ? ["t3_thread_send"] : []))
        #expect(model.history.isEmpty)
        connection.voice.cancel()
    }

    /// “T3 …” controls threads, “select T3 Code” brings the app forward, and
    /// neither can disturb the other's pending work.
    @Test func windowSelectionStaysSeparateFromThreadCommands() async throws {
        T3Fixture.state.withLock { $0 = .init() }
        let store = TestGrantStore()
        let grant = T3Grant(address: "http://localhost:9292/mcp", token: "test", expiration: .now.addingTimeInterval(600), operate: true)
        store.store(String(decoding: try JSONEncoder().encode(grant), as: UTF8.self), for: "")
        let connection = T3Connection(store: store, configuration: {
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [T3Fixture.self]
            return config
        })
        connection.voice.presentPanel = false
        let scene = DesktopScene()
        scene.window(1, ["Settings"])
        scene.open("T3 Code (Beta)", "Hermes")
        let model = scene.model(t3: connection)
        func say(_ text: String) async throws {
            await model.dispatchAcceptedTranscript("Mercury, " + text, addressedVoice: true, spokenAt: .now)
            let deadline = ContinuousClock.now + .seconds(3)
            while (connection.busy || (connection.voice.active && !connection.voice.reviewing)), .now < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
        }
        for phrase in ["Select T3 Code", "select T three code", "Move focus to T3 Code", "Focus on T3 Code"] {
            scene.focused = []
            try await say(phrase)
            #expect(scene.focused == ["T3 Code (Beta)"], "\(phrase)")
            #expect(connection.voice.result.isEmpty)
        }
        scene.focused = []
        try await say("Select Hermes")
        #expect(scene.focused == ["Hermes"])

        scene.focused = []
        try await say("T3 status Build")
        #expect(connection.voice.result.contains("Build"))
        try await say("Hermes open Build")
        #expect(scene.focused.isEmpty)

        // A pending review holds other commands until it's confirmed or cancelled.
        try await say("T3 send Build saying Exact message.")
        try #require(connection.voice.reviewing)
        try await say("Select T3 Code")
        #expect(connection.voice.reviewing)
        #expect(scene.focused.isEmpty)
        try await say("cancel")
        try await say("Select T3 Code")
        #expect(scene.focused == ["T3 Code (Beta)"])
        #expect(scene.delivered.isEmpty)
        #expect(T3Fixture.state.withLock { $0.writes.isEmpty })
    }

    @Test func grammar() {
        #expect(T3Command.parse("Which agents need my attention?") == .attention)
        #expect(T3Command.parse("T three send Build in Fixture Project saying Keep CAPS, please.") ==
                .send("Build in Fixture Project", "Keep CAPS, please."))
        #expect(T3Command.parse("T3 stop Build") == .stop("Build"))
        #expect(T3Command.parse("T 3 confirm.") == .confirm)
        #expect(T3Command.parse("T3 send build") == .invalid)
        #expect(T3Command.parse("T3 council Build saying Check this") ==
                .send("Build", "Use your council workflow to address this request: Check this"))
        #expect(T3Command.parse("stop task") == nil)
        #expect(T3Command.parse("yes") == nil)
    }

    @Test func readOnlyAndDuplicateNames() async throws {
        let s = try await session(operate: false)
        defer { s.client.close() }
        T3Fixture.state.withLock { $0.duplicates = true }
        let directory = try await s.directory()
        #expect(directory.summary.contains("1 need attention"))
        #expect(throws: T3Ambiguous.self) { try directory.thread("build") }
        #expect(try directory.thread("Build in Fixture Project").threadId == "target")
        await #expect(throws: T3Failure.upgrade) { try await s.prepare(.stop("Build"), options: options) }
        #expect(T3Fixture.state.withLock { $0.writes.isEmpty })
    }

    @Test(arguments: ["run", "environment", "duplicate", "question", "cancel", "stale", "revoked"])
    func invalidated(_ change: String) async throws {
        let s = try await session()
        defer { s.client.close() }
        let review = T3Review(proposal: try await s.prepare(.send("Build", "Proceed."), options: options))
        T3Fixture.state.withLock {
            $0.change = change
            $0.duplicates = change == "duplicate"
            $0.question = change == "question"
        }
        let operation = Task {
            if change == "cancel" { withUnsafeCurrentTask { $0?.cancel() } }
            return try await s.confirm(review, options: options,
                                       spokenAt: change == "stale" ? review.created - .seconds(1) : .now)
        }
        do { _ = try await operation.value; Issue.record("Unexpected dispatch") } catch {}
        #expect(T3Fixture.state.withLock { $0.writes.isEmpty })
    }

    @Test func queueAndStop() async throws {
        let s = try await session()
        defer { s.client.close() }
        let proposal = try await s.prepare(.send("Build", "Exact message."), options: options)
        #expect(proposal.preview.contains("Exact message."))
        T3Fixture.state.withLock { $0.change = "stream" }
        let queued = try await s.confirm(T3Review(proposal: proposal), options: options, spokenAt: .now)
        #expect(queued.message == "Message queued.")
        let stop = try await s.prepare(.stop("Build"), options: options)
        T3Fixture.state.withLock { $0.change = "more" }
        let outcome = try await s.confirm(T3Review(proposal: stop), options: options, spokenAt: .now)
        #expect(outcome.runID == "run")
        #expect(T3Fixture.state.withLock { $0.writes } == ["t3_thread_send", "t3_thread_interrupt"])
    }

    @Test func notificationRecovery() async throws {
        let s = try await session(operate: false)
        defer { s.client.close() }
        let initial = try await s.directory()
        T3Fixture.state.withLock { $0.duplicates = true }
        let updated = try await s.directory()
        var progress = T3Progress()
        #expect(progress.update(initial) == nil)
        #expect(progress.update(updated) == "Need attention: 1. Completed: 0.")
        #expect(progress.update(updated) == nil)
        for run in ["first", "second"] {
            T3Fixture.state.withLock { $0.completed = run; $0.duplicates = false }
            let completed = try await s.directory()
            #expect(progress.update(completed) == "Need attention: 0. Completed: 1.")
        }
    }

    @Test func pendingQuestion() async throws {
        let s = try await session()
        defer { s.client.close() }
        T3Fixture.state.withLock { $0.question = true }
        await #expect(throws: T3Failure.question) { try await s.prepare(.send("Build", "yes"), options: options) }
        let answer = try await s.prepare(.answer("Build", "Blue"), options: options)
        #expect(answer.preview.contains("Which color?"))
        _ = try await s.confirm(T3Review(proposal: answer), options: options, spokenAt: .now)
        #expect(T3Fixture.state.withLock { $0.writes } == ["t3_pending_request"])
    }

    @Test func lostResponses() async throws {
        let s = try await session()
        defer { s.client.close() }
        T3Fixture.state.withLock { $0.change = "lost" }
        let launch = T3Review(proposal: try await s.prepare(.launch("Fixture Project", "Check"), options: options))
        let found = try await s.confirm(launch, options: options, spokenAt: .now)
        #expect(found.threadID == "target")
        #expect(T3Fixture.state.withLock { $0.reconciled } == launch.requestID)
        let send = T3Review(proposal: try await s.prepare(.send("Build", "Exact message."), options: options))
        await #expect(throws: T3Failure.uncertain) { try await s.confirm(send, options: options, spokenAt: .now) }
        #expect(T3Fixture.state.withLock { $0.writes } == ["t3_thread_launch", "t3_thread_send"])
    }
}

private final class T3Fixture: URLProtocol, @unchecked Sendable {
    struct State {
        var writes = [String]()
        var change = ""
        var completed: String?
        var interrupt: (@MainActor @Sendable () async -> Void)?
        var question = false
        var duplicates = false
        var reconciled: String?
    }
    static let state = Mutex(State())
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    typealias Object = [String: Any]

    private func dropReply() {
        client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
    }

    override func startLoading() {
        if request.url?.path == "/oauth/mcp/revoke" {
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
            return
        }
        let data = request.fixtureBody
        let rpc = try! JSONSerialization.jsonObject(with: data) as! Object
        let method = rpc["method"] as! String
        let state = Self.state.withLock { $0 }
        let result: Object
        switch method {
        case "initialize": result = ["protocolVersion": "2025-06-18", "capabilities": ["tools": [:]]]
        case "notifications/initialized": result = [:]
        case "tools/list":
            let names = ["environment_read", "project_list", "thread_list", "thread_read", "thread_send",
                         "thread_launch", "thread_interrupt", "pending_request"]
            result = ["tools": names.map { ["name": "t3_" + $0] }]
        case "tools/call":
            let params = rpc["params"] as! Object
            let tool = params["name"] as! String
            let args = params["arguments"] as! Object
            let write = ["t3_thread_launch", "t3_thread_send", "t3_thread_interrupt"].contains(tool) ||
                args["action"] as? String == "respond"
            if write {
                Self.state.withLock { $0.writes.append(tool) }
                if let interrupt = state.interrupt {
                    let fail: @Sendable () -> Void = self.dropReply
                    Task { @MainActor in
                        await interrupt()
                        fail()
                    }
                    return
                }
                if state.change == "lost" {
                    dropReply()
                    return
                }
            }
            result = ["structuredContent": respond(tool, args: args, state: state)]
        default: Issue.record("Unexpected RPC"); result = [:]
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: state.change == "revoked" ? 401 : 200,
                                       httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        let reply: Object = ["id": rpc["id"] ?? NSNull(), "jsonrpc": "2.0", "result": result]
        client?.urlProtocol(self, didLoad: try! JSONSerialization.data(withJSONObject: reply))
        client?.urlProtocolDidFinishLoading(self)
    }

    func respond(_ name: String, args: Object, state: State) -> Object {
        var thread: Object = ["threadId": "target", "projectId": "project", "title": "Build",
            "updatedAt": state.change, "status": "running", "itemCount": state.change.count, "activeRunId": state.change == "run" ? "new" : "run",
            "providerInstanceId": "provider", "model": "model", "runtimeMode": "approval-required",
            "archived": false, "pendingRequestCount": state.question ? 1 : 0]
        if let run = state.completed { thread["latestRunId"] = run; thread["status"] = "completed" }
        if state.question { thread["pendingQuestionRequestIds"] = ["request"] }
        switch name {
        case "t3_environment_read": return ["environmentId": state.change == "environment" ? "other" : "local"]
        case "t3_project_list":
            return ["projects": [["id": "project", "title": "Fixture_Project", "workspaceRoot": "/tmp/test"],
                                 ["id": "second", "title": "Other", "workspaceRoot": "/tmp/other"]]]
        case "t3_thread_list":
            if let key = args["clientRequestId"] as? String { Self.state.withLock { $0.reconciled = key } }
            var other = thread
            other["projectId"] = "second"
            other["threadId"] = "duplicate"
            other["waitingForInput"] = true
            return ["threads": state.duplicates ? [thread, other] : [thread]]
        case "t3_thread_read": return ["thread": thread, "items": []]
        case "t3_pending_request":
            if args["action"] as? String == "read" {
                return ["requestId": "request", "questions": [["id": "color", "question": "Which color?"]]]
            }
            #expect(args["answers"] as? [String: String] == ["color": "Blue"])
            return ["sequence": 1]
        case "t3_thread_send":
            #expect(args["mode"] as? String == "queue")
            #expect(args["message"] as? String == "Exact message.")
            return ["threadId": "target", "messageId": "message", "delivery": "queued"]
        case "t3_thread_interrupt":
            #expect(args["runId"] as? String == "run")
            return ["threadId": "target", "runId": "run", "status": "interrupt_requested"]
        default: Issue.record("Unexpected tool"); return [:]
        }
    }
}
