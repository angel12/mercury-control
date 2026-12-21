import Foundation
import MercuryCore
import Network
import Synchronization
import Testing
@testable import MercuryControl

/// Single-response HTTP fixture. Bind only to IPv4 loopback, letting the OS choose the port.
private final class ModelServer: Sendable {
    let listener: NWListener
    let requests = Mutex<[String]>([])
    let connections = Mutex<[NWConnection]>([])
    let queue = DispatchQueue(label: "model-fixture")

    init() throws {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: params)
    }

    func start(status: Int = 200, body: String = "", location: String? = nil,
               contentRange: String? = nil) async throws -> ModelEndpoint {
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            self.connections.withLock { $0.append(connection) }
            connection.start(queue: self.queue)
            self.receive(connection, data: Data(), status: status, body: body, location: location, contentRange: contentRange)
        }
        let port: UInt16 = try await withCheckedThrowingContinuation { ready in
            listener.stateUpdateHandler = { [listener] state in
                switch state {
                case .ready:
                    listener.stateUpdateHandler = nil
                    ready.resume(returning: listener.port!.rawValue)
                case .failed(let error):
                    listener.stateUpdateHandler = nil
                    ready.resume(throwing: error)
                default: break
                }
            }
            listener.start(queue: queue)
        }
        return ModelEndpoint(address: "http://127.0.0.1:\(port)/v1", model: "fixture", timeout: 3)
    }

    private func receive(_ connection: NWConnection, data: Data, status: Int, body: String, location: String?,
                         contentRange: String?) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] part, _, _, error in
            guard let self, let part, error == nil else { return }
            let bytes = data + part
            let raw = String(decoding: bytes, as: UTF8.self)
            let pieces = raw.components(separatedBy: "\r\n\r\n")
            let length = pieces[0].components(separatedBy: "\r\n")
                .first { $0.lowercased().hasPrefix("content-length:") }
                .flatMap { Int($0.split(separator: " ").last ?? "") } ?? 0
            guard pieces.count > 1, pieces[1].utf8.count >= length else {
                self.receive(connection, data: bytes, status: status, body: body, location: location, contentRange: contentRange)
                return
            }
            self.requests.withLock { $0.append(raw) }
            guard status != 0 else { return } // hang until the client times out or cancels
            let redirect = location.map { "Location: \($0)\r\n" } ?? ""
            let range = contentRange.map { "Content-Range: \($0)\r\n" } ?? ""
            let response = "HTTP/1.1 \(status) Fixture\r\n\(redirect)\(range)Connection: close\r\nContent-Length: \(body.utf8.count)\r\n\r\n\(body)"
            connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in connection.cancel() })
        }
    }

    func stop() {
        listener.cancel()
        connections.withLock { $0.forEach { $0.cancel() } }
    }
}

@Suite struct ModelProviderTests {
    @Test(arguments: [200, 206])
    func installerRequiresPartialStatusAndContentRange(_ status: Int) async throws {
        let server = try ModelServer()
        defer { server.stop() }
        let endpoint = try await server.start(status: status, body: "abcd", contentRange: status == 200 ? "bytes 4-7/12" : nil)
        let url = try #require(URL(string: endpoint.address))
        await #expect(throws: ModelInstaller.Failure.invalidRange) {
            try await ModelInstaller.download(url, 4..<8, 12)
        }
        #expect(server.requests.withLock { $0.first?.lowercased().contains("range: bytes=4-7") == true })
    }

    @Test(arguments: [("bytes 4-7/13", "abcd"), ("bytes 4-7/12", "abc"),
                      ("bytes 4-7/12", "abcde"), ("bytes 0-3/12", "abcd")])
    func installerRejectsInvalidRange(_ header: String, _ body: String) async throws {
        let server = try ModelServer()
        defer { server.stop() }
        let endpoint = try await server.start(status: 206, body: body, contentRange: header)
        let url = try #require(URL(string: endpoint.address))
        await #expect(throws: ModelInstaller.Failure.invalidRange) {
            try await ModelInstaller.download(url, 4..<8, 12)
        }
    }

    @Test(arguments: [403, 429, 503])
    func installerReportsServerFailure(_ code: Int) async throws {
        let server = try ModelServer()
        defer { server.stop() }
        let endpoint = try await server.start(status: code)
        let url = try #require(URL(string: endpoint.address))
        await #expect(throws: ModelInstaller.Failure.server(code)) {
            try await ModelInstaller.download(url, 4..<8, 12)
        }
    }

    @Test func installerCancelsStalledTransfer() async throws {
        let server = try ModelServer()
        defer { server.stop() }
        let endpoint = try await server.start(status: 0)
        let url = try #require(URL(string: endpoint.address))
        let task = Task { try await ModelInstaller.download(url, 4..<8, 12) }
        for _ in 0..<100 where server.requests.withLock({ $0.isEmpty }) {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(server.requests.withLock { $0.count } == 1)
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    @Test func installerFollowsRedirectAndChecksFinalRange() async throws {
        let origin = try ModelServer()
        let cdn = try ModelServer()
        defer { origin.stop(); cdn.stop() }
        let destination = try await cdn.start(status: 206, body: "abcd", contentRange: "bytes 4-7/12")
        let endpoint = try await origin.start(status: 302, location: destination.address)
        let url = try #require(URL(string: endpoint.address))
        #expect(try await ModelInstaller.download(url, 4..<8, 12) == Data("abcd".utf8))
        #expect(cdn.requests.withLock { $0.first?.lowercased().contains("range: bytes=4-7") == true })
    }

    @Test func discoveryAndChat() async throws {
        let server = try ModelServer()
        defer { server.stop() }
        let endpoint = try await server.start(body: #"{"data":[{"id":"fixture"}],"choices":[{"message":{"content":"OK"}}]}"#)
        let provider = try OpenAICompatibleProvider(endpoint, key: "fixture-key")
        #expect(try await provider.models() == ["fixture"])
        #expect(try await provider.complete(.init(prompt: "Hello")) == "OK")
        let requests = server.requests.withLock { $0 }
        #expect(requests.first?.hasPrefix("GET /v1/models ") == true)
        #expect(requests.last?.hasPrefix("POST /v1/chat/completions ") == true)
        #expect(requests.last?.contains("Hello") == true)
        #expect(requests.allSatisfy { $0.contains("Bearer fixture-key") })
    }

    @Test func networkRequestsRequireConsentAndKeepScreensLocal() async throws {
        // Serve a reserved network hostname through the loopback fixture as an
        // HTTP proxy. This exercises URLSession without DNS or an external server.
        let server = try ModelServer()
        defer { server.stop() }
        let fixture = try await server.start(body: #"{"data":[{"id":"fixture"}],"choices":[{"message":{"content":"OK"}}]}"#)
        let port = try #require(try fixture.resolve().base.port)
        var endpoint = ModelEndpoint(address: "http://models.invalid/api", model: "fixture", timeout: 3, vision: true)
        func provider() throws -> OpenAICompatibleProvider {
            try OpenAICompatibleProvider(endpoint, key: "fixture-key", imageConsent: true, sessionConfiguration: {
                let config = URLSessionConfiguration.ephemeral
                config.connectionProxyDictionary = ["HTTPEnable": 1, "HTTPProxy": "127.0.0.1", "HTTPPort": port]
                return config
            })
        }

        let denied = try provider()
        #expect(denied.locality == .network(host: "models.invalid"))
        await #expect(throws: ModelError.denied) { try await denied.models() }
        await #expect(throws: ModelError.denied) { try await denied.complete(.init(prompt: "Blocked")) }
        #expect(server.requests.withLock { $0.isEmpty })

        endpoint.networkConsent = true
        let allowed = try provider()
        #expect(try await allowed.models() == ["fixture"])
        #expect(try await allowed.complete(.init(prompt: "Hello")) == "OK")
        await #expect(throws: ModelError.denied) {
            try await allowed.complete(.init(prompt: "Blocked", imagePNG: Data([1])))
        }
        let requests = server.requests.withLock { $0 }
        #expect(requests.count == 2)
        #expect(requests.first?.hasPrefix("GET http://models.invalid/api/v1/models ") == true)
        #expect(requests.last?.hasPrefix("POST http://models.invalid/api/v1/chat/completions ") == true)
        #expect(requests.last?.contains("Hello") == true)
        #expect(requests.allSatisfy { $0.contains("Bearer fixture-key") })
    }

    @Test func policy() async throws {
        for address in ["http://localhost:8080", "http://127.0.0.2", "http://[::1]"] {
            #expect(try ModelEndpoint(address: address).resolve().locality == .loopback)
        }
        for address in ["ftp://127.0.0.1", "http://user:pass@localhost", "http://example.org/?key=value"] {
            #expect(throws: ModelError.endpoint) { try ModelEndpoint(address: address).resolve() }
        }
        for host in ["127.0.0.1.example.org", "localhost.example.org", "192.0.2.1"] {
            var endpoint = ModelEndpoint(address: "https://" + host, model: "fixture", vision: true)
            let denied = try OpenAICompatibleProvider(endpoint)
            #expect(denied.locality == .network(host: host))
            await #expect(throws: ModelError.denied) { try await denied.models() }
            await #expect(throws: ModelError.denied) { try await denied.complete(.init(prompt: "private")) }
            endpoint.networkConsent = true
            let enabled = try OpenAICompatibleProvider(endpoint, imageConsent: true)
            #expect(EgressPolicy.permits(enabled.locality, networkConsent: true, image: false, imageConsent: false))
            await #expect(throws: ModelError.denied) { try await enabled.complete(.init(prompt: "", imagePNG: Data())) }
        }
    }

    @Test func redirectCannotForwardCredentials() async throws {
        let other = try ModelServer()
        let server = try ModelServer()
        defer { other.stop(); server.stop() }
        let destination = try await other.start()
        let endpoint = try await server.start(status: 307, location: destination.address)
        let provider = try OpenAICompatibleProvider(endpoint, key: "secret")
        await #expect(throws: ModelError.redirect) { try await provider.complete(.init(prompt: "private")) }
        #expect(other.requests.withLock { $0.isEmpty })
    }

    @Test(arguments: [400, 401, 403, 404, 422, 429, 200, 500, 0])
    func failures(_ status: Int) async throws {
        let server = try ModelServer()
        defer { server.stop() }
        var endpoint = try await server.start(status: status, body: "private error body")
        endpoint.timeout = 1
        let provider = try OpenAICompatibleProvider(endpoint)
        let expected: ModelError = switch status {
        case 0: .timeout
        case 401, 403: .unauthorized
        case 200: .malformed
        case 429: .busy
        case 400...499: .rejected
        default: .serverError
        }
        await #expect(throws: expected) { try await provider.complete(.init(prompt: "private")) }
    }

    @Test func cancelInFlight() async throws {
        let server = try ModelServer()
        defer { server.stop() }
        let endpoint = try await server.start(status: 0)
        let provider = try OpenAICompatibleProvider(endpoint)
        let task = Task { try await provider.complete(.init(prompt: "cancel")) }
        for _ in 0..<100 where server.requests.withLock({ $0.isEmpty }) {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(server.requests.withLock { $0.count } == 1)
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
    }
}

private final class FixtureSecrets: SecretStore {
    let reads = Mutex<[String]>([])
    func read(_ account: String) throws -> String? {
        reads.withLock { $0.append(account) }
        return "stored-key"
    }
    func store(_ value: String?, for account: String) throws {
        Issue.record("A connection test must not change stored credentials")
    }
}

extension ModelProviderTests {
    @Test func consentAndKeysAreScopedToTheServer() async throws {
        let server = try ModelServer()
        defer { server.stop() }
        let secrets = FixtureSecrets()
        var endpoint = try await server.start(body: #"{"data":[]}"#)
        _ = try await endpoint.provider(secrets: secrets).models()
        #expect(secrets.reads.withLock { $0 } == [endpoint.address])
        #expect(server.requests.withLock { $0.first?.contains("Bearer stored-key") } == true)
        endpoint.address = "https://models.example.org"
        endpoint.networkConsent = true
        _ = try await endpoint.provider(secrets: secrets)
        #expect(secrets.reads.withLock { $0.last } == "https://models.example.org/v1")
        endpoint.address = "https://other.example.org"
        #expect(!endpoint.networkConsent)
        await #expect(throws: ModelError.networkDisabled) { try await endpoint.provider(secrets: secrets) }
        #expect(secrets.reads.withLock { $0.count } == 2)
    }

    @Test func localImageAndSchemaRequireExplicitSupport() async throws {
        let server = try ModelServer()
        defer { server.stop() }
        var endpoint = try await server.start(body: #"{"choices":[{"message":{"content":"invalid JSON"}}]}"#)
        let image = ModelRequest(prompt: "test", imagePNG: Data([1, 2, 3]))
        let schema = Data(#"{"type":"object"}"#.utf8)
        let structured = ModelRequest(prompt: "test", jsonSchema: schema)
        let basic = try OpenAICompatibleProvider(endpoint)
        await #expect(throws: ModelError.denied) { try await basic.complete(image) }
        await #expect(throws: ModelError.unsupported) { try await basic.complete(structured) }
        #expect(server.requests.withLock { $0.isEmpty })
        endpoint.vision = true
        endpoint.structured = true
        let enabled = try OpenAICompatibleProvider(endpoint, imageConsent: true)
        _ = try await enabled.complete(image)
        await #expect(throws: ModelError.malformed) { try await enabled.complete(structured) }
        #expect(server.requests.withLock { $0.first?.contains("AQID") } == true)
        #expect(server.requests.withLock { $0.last?.contains("json_schema") } == true)
    }
}

extension ModelProviderTests {
    @Test(arguments: [
        (#"{"choices":[{"finish_reason":"length","message":{"content":"partial"}}]}"#, ModelError.truncated),
        (#"{"choices":[{"finish_reason":"stop","message":{"content":"text","refusal":"declined"}}]}"#, .refused),
        (#"{"choices":[{"message":{"content":null,"reasoning_content":"work"}}]}"#, .noText),
        (#"{"choices":[{"message":{"content":"  "}}]}"#, .noText)
    ])
    func rejectsIncompleteReplies(_ body: String, _ expected: ModelError) async throws {
        let server = try ModelServer()
        defer { server.stop() }
        let endpoint = try await server.start(body: body)
        let provider = try OpenAICompatibleProvider(endpoint)
        await #expect(throws: expected) { try await provider.complete(.init(prompt: "test")) }
    }

    @Test(arguments: ["http://localhost:0", "http://localhost:99999", "https://example.org/a/../b", "https://example.org/key here"])
    func invalidBaseURL(_ address: String) {
        #expect(throws: ModelError.endpoint) { try ModelEndpoint(address: address).resolve() }
    }
}

/// Explicit opt-in only. Pin the expected URL as well as the model so changed
/// settings cannot silently redirect this check to another provider.
@Test(.enabled(if: ProcessInfo.processInfo.environment["MERCURY_TEST_MODEL_URL"] != nil))
func savedModelConnection() async throws {
    let environment = ProcessInfo.processInfo.environment
    let expectedURL = try #require(environment["MERCURY_TEST_MODEL_URL"])
    let expectedID = try #require(environment["MERCURY_TEST_MODEL_ID"])
    let defaults = try #require(UserDefaults(suiteName: "com.mercurycontrol.MercuryControl"))
    let endpoint = ModelEndpoint.load(from: defaults)
    try #require(endpoint.address == expectedURL && endpoint.model == expectedID)
    let provider = try await endpoint.provider()
    let models = try await provider.models()
    try #require(models.contains(expectedID))
    let answer = try await provider.complete(.init(prompt: "What is 17 + 26? Reply with only the number.", maxTokens: 256))
    let correct = answer.trimmingCharacters(in: .whitespacesAndNewlines) == "43"
    #expect(correct)
}

extension ModelProviderTests {
    @Test func visualConsentBoundToModelAndServer() throws {
        var endpoint = ModelEndpoint(model: "local", vision: true)
        #expect(!endpoint.allowsCapture)
        endpoint.pixelTestPassed = true
        endpoint.visualMode = .preview
        #expect(endpoint.allowsCapture)
        endpoint.model = "replacement"
        #expect(!endpoint.allowsCapture)
        endpoint.pixelTestPassed = true
        endpoint.visualMode = .confirm
        endpoint.address = "http://127.0.0.1:9000"
        #expect(!endpoint.allowsCapture)
        endpoint.pixelTestPassed = true
        endpoint.visualMode = .confirm
        endpoint.vision = false
        endpoint.vision = true
        #expect(!endpoint.allowsCapture)
        endpoint.address = "http://192.0.2.1:8080"
        endpoint.networkConsent = true
        endpoint.pixelTestPassed = true
        endpoint.visualMode = .confirm
        #expect(!endpoint.allowsCapture)
        let old = #"{"address":"http://127.0.0.1:8080","model":"old","vision":true,"structured":false,"networkConsent":false,"timeout":30}"#
        let restored = try JSONDecoder().decode(ModelEndpoint.self, from: Data(old.utf8))
        #expect(restored.model == "old")
        #expect(!restored.allowsCapture)
    }
}

extension ModelProviderTests {
    @Test func localVisionRequestUsesOneImageAcrossRechecks() async throws {
        let server = try ModelServer()
        defer { server.stop() }
        var endpoint = try await server.start(body: #"{"choices":[{"message":{"content":"{\"matches\":[{\"x\":3,\"y\":1}]}"}}]}"#)
        endpoint.vision = true
        endpoint.pixelTestPassed = true
        endpoint.visualMode = .preview
        let provider = try await endpoint.provider(key: "fixture", validateImage: { true })
        let frame = VisualFrame(bounds: CGRect(x: -20, y: 0, width: 4, height: 2), width: 8, height: 4,
                                png: Data([1, 2, 3]))
        let target = try await VisualTarget.propose("click the gear", provider: provider, consent: endpoint.allowsCapture,
                                                    capture: { frame }, current: { true })
        #expect(target.point == CGPoint(x: -18.25, y: 0.75))
        try await target.revalidate(capture: { frame }, current: { true })
        let requests = server.requests.withLock { $0 }
        #expect(requests.count == 1)
        #expect(requests.first?.contains("click the gear") == true)
        #expect(requests.first?.contains("AQID") == true)
    }
}

extension ModelProviderTests {
    @Test func revokedVisualConsentStopsBeforeUpload() async throws {
        let server = try ModelServer()
        defer { server.stop() }
        var endpoint = try await server.start()
        endpoint.vision = true
        endpoint.pixelTestPassed = true
        endpoint.visualMode = .preview
        let image = ModelRequest(prompt: "click the gear", imagePNG: Data([1, 2]))
        let ordinary = try await endpoint.provider(key: "fixture")
        await #expect(throws: ModelError.denied) { try await ordinary.complete(image) }
        let revoked = try await endpoint.provider(key: "fixture", validateImage: { false })
        await #expect(throws: VisualFailure.stale) { try await revoked.complete(image) }
        #expect(server.connections.withLock { $0.isEmpty })
    }
}
