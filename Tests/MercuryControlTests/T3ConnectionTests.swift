import CryptoKit
import Foundation
import Synchronization
import Testing
@testable import MercuryControl

final class TestGrantStore: SecretStore {
    let value = Mutex<String?>(nil)
    func read(_ account: String) -> String? { value.withLock { $0 } }
    func store(_ newValue: String?, for account: String) { value.withLock { $0 = newValue } }
}

@Suite(.serialized) @MainActor struct T3ConnectionTests {
    private func connection(_ store: TestGrantStore, port: Int = 9100) -> T3Connection {
        let model = T3Connection(store: store, configuration: {
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [MetadataServer.self, SignInServer.self]
            return config
        }, open: { url in
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems!
            func field(_ name: String) -> String { query.first { $0.name == name }!.value! }
            #expect(field("scope") == "orchestration:read")
            #expect(field("code_challenge_method") == "S256")
            #expect(field("resource") == "http://localhost:\(port)/mcp")
            let challenge = field("code_challenge")
            SignInServer.challenge.withLock { $0 = challenge }
            if port == 9103 { return true }
            var reply = URLComponents(string: field("redirect_uri"))!
            reply.queryItems = [URLQueryItem(name: "code", value: "test-code"),
                                URLQueryItem(name: "iss", value: "http://localhost:\(port)"),
                                URLQueryItem(name: "state", value: port == 9101 ? "invalid" : field("state"))]
            let callback = reply.url!
            Task { _ = try? await URLSession.shared.data(from: callback) }
            return true
        })
        model.address = "http://localhost:\(port)/mcp"
        SignInServer.paths.withLock { $0 = [] }
        SignInServer.challenge.withLock { $0 = "" }
        return model
    }

    private func settle(_ model: T3Connection) async throws {
        let limit = ContinuousClock.now + .seconds(5)
        while model.busy && ContinuousClock.now < limit { try await Task.sleep(for: .milliseconds(10)) }
        try #require(!model.busy)
    }

    @Test func signInRestoreRefreshDisconnect() async throws {
        let store = TestGrantStore()
        let model = connection(store)
        model.start()
        try await settle(model)
        #expect(model.saved)
        #expect(model.tools == ["t3_project_list", "t3_thread_list"])
        #expect(SignInServer.paths.withLock { $0 } == ["/oauth/mcp/register", "/oauth/mcp/token",
                                                       "initialize", "notifications/initialized", "tools/list", "tools/list"])
        let restored = connection(store)
        restored.restore()
        #expect(restored.saved)
        restored.start()
        try await settle(restored)
        #expect(restored.tools.count == 2)
        restored.disconnect()
        #expect(store.read("") == nil)
        try await settle(restored)
        #expect(!restored.saved && restored.tools.isEmpty)
        #expect(SignInServer.paths.withLock { $0.last } == "/oauth/mcp/revoke")
    }

    @Test func failedInitializationEndsSession() async throws {
        let model = connection(TestGrantStore(), port: 9105)
        model.start()
        try await settle(model)
        #expect(!model.saved)
        let deadline = ContinuousClock.now + .seconds(2)
        while !SignInServer.paths.withLock({ $0.contains("DELETE") }), .now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(SignInServer.paths.withLock { $0.contains("DELETE") })
    }

    @Test(arguments: [9101, 9102, 9104]) func rejectedGrants(port: Int) async throws {
        let store = TestGrantStore()
        let model = connection(store, port: port)
        model.start()
        try await settle(model)
        #expect(!model.saved && model.tools.isEmpty)
        #expect(store.read("") == nil)
        let paths = SignInServer.paths.withLock { $0 }
        if port == 9101 { #expect(paths == ["/oauth/mcp/register"]) }
        else { #expect(paths.last == "/oauth/mcp/revoke") }
        if port == 9102 { #expect(!paths.contains("initialize")) }
        if port == 9104 { #expect(model.status == T3Error.expired.rawValue) }
    }

    @Test func cancelBrowser() async throws {
        let store = TestGrantStore()
        let model = connection(store, port: 9103)
        model.start()
        let limit = ContinuousClock.now + .seconds(5)
        while SignInServer.challenge.withLock({ $0.isEmpty }) && ContinuousClock.now < limit {
            try await Task.sleep(for: .milliseconds(10))
        }
        model.cancel()
        #expect(!model.busy && !model.saved)
        #expect(SignInServer.paths.withLock { $0 } == ["/oauth/mcp/register"])
    }
}

private final class SignInServer: URLProtocol, @unchecked Sendable {
    static let paths = Mutex<[String]>([])
    static let challenge = Mutex("")
    override class func canInit(with request: URLRequest) -> Bool { request.httpMethod == "POST" || request.httpMethod == "DELETE" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let url = request.url!
        if request.httpMethod == "DELETE" {
            if url.port == 9105 { Self.paths.withLock { $0.append("DELETE") } }
            #expect(request.value(forHTTPHeaderField: "Mcp-Session-Id") == "session")
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer test-grant")
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: 204,
                httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        let body = request.fixtureBody
        typealias Object = [String: Any]
        var status = 200
        var mime = "application/json"
        var result: Object = [:]
        var headers = [String: String]()
        if url.path != "/mcp" { Self.paths.withLock { $0.append(url.path) } }
        switch url.path {
        case "/oauth/mcp/register":
            result = ["client_id": "test-client"]
            status = 201
        case "/oauth/mcp/token":
            let fields = URLComponents(string: "?" + String(decoding: body, as: UTF8.self))!.queryItems!
            let verifier = fields.first { $0.name == "code_verifier" }!.value!
            let challenge = Data(SHA256.hash(data: Data(verifier.utf8))).base64EncodedString()
                .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
            #expect(challenge == Self.challenge.withLock { $0 })
            result = ["access_token": "test-grant", "token_type": "Bearer", "expires_in": 600,
                      "scope": url.port == 9102 ? "orchestration:read orchestration:operate" : "orchestration:read"]
        case "/oauth/mcp/revoke":
            #expect(String(decoding: body, as: UTF8.self) == "token=test-grant")
        case "/mcp":
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer test-grant")
            let rpc = try! JSONSerialization.jsonObject(with: body) as! Object
            let method = rpc["method"] as! String
            Self.paths.withLock { $0.append(method) }
            if method != "initialize" {
                #expect(request.value(forHTTPHeaderField: "Mcp-Session-Id") == "session")
                #expect(request.value(forHTTPHeaderField: "MCP-Protocol-Version") == "2025-06-18")
            }
            var payload: Object = [:]
            switch method {
            case "initialize":
                if url.port == 9104 { status = 401 }
                if url.port == 9105 { mime = "text/plain" }
                headers["Mcp-Session-Id"] = "session"
                payload = ["protocolVersion": "2025-06-18", "capabilities": ["tools": [:]]]
            case "notifications/initialized":
                #expect(rpc["id"] == nil)
                status = 202
            case "tools/list":
                if (rpc["params"] as? Object)?["cursor"] as? String == "next" {
                    mime = "text/event-stream"
                    payload = ["tools": [["name": "t3_project_list"]]]
                } else { payload = ["tools": [["name": "t3_thread_list"]], "nextCursor": "next"] }
            default: Issue.record("Unexpected MCP method")
            }
            result = ["jsonrpc": "2.0", "id": rpc["id"] ?? NSNull(), "result": payload]
        default: Issue.record("Unexpected path")
        }
        headers["Content-Type"] = mime
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        let data = try! JSONSerialization.data(withJSONObject: result)
        client?.urlProtocol(self, didLoad: mime == "text/event-stream" ? Data("data: {\"jsonrpc\":\"2.0\",\"method\":\"notifications/tools/list_changed\"}\n\ndata: ".utf8) + data + Data("\n\n".utf8) : data)
        client?.urlProtocolDidFinishLoading(self)
    }
}

extension URLRequest {
    var fixtureBody: Data {
        var body = httpBody ?? Data()
        if let stream = httpBodyStream {
            stream.open()
            defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count <= 0 { break }
                body.append(contentsOf: buffer.prefix(count))
            }
        }
        return body
    }
}
