import Foundation
import Testing
@testable import MercuryControl

@Suite struct T3DiscoveryTests {
    @Test(arguments: ["https://prod-test.t3coderelay.com/mcp", "http://localhost:4040/mcp", "https://127.0.0.1/mcp", "http://[::1]:8000/mcp"])
    func localURLs(address: String) throws {
        #expect(try T3Discovery(" \(address)/\n").resource.absoluteString == address)
    }

    @Test(arguments: ["http://prod-test.t3coderelay.com/mcp", "https://a.t3coderelay.com.example.org/mcp",
                      "http://localhost.example/mcp", "https://example.org/mcp", "http://localhost@remote/mcp",
                      "http://user@localhost/mcp", "http://localhost/mcp?token=x", "http://localhost/mcp#x",
                      "http://localhost:0/mcp", "http://127.0.0.1/other", "file://localhost/mcp"])
    func rejectsInvalidAddresses(address: String) {
        #expect(throws: T3Discovery.Failure.address) { try T3Discovery(address) }
    }

    private func discover(port: Int) async throws -> T3Discovery.Endpoints {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MetadataServer.self]
        return try await T3Discovery("http://localhost:\(port)/mcp").discover(configuration: config)
    }

    @Test func discoversReadOnlySignIn() async throws {
        let endpoints = try await discover(port: 9000)
        #expect(endpoints.authorization.absoluteString == "http://localhost:9000/oauth/mcp/authorize")
        #expect(endpoints.token.absoluteString == "http://localhost:9000/oauth/mcp/token")
    }

    @Test(arguments: [9001, 9002, 9003, 9004, 9005, 9006])
    func rejectsIncompatibleMetadata(port: Int) async {
        await #expect(throws: T3Discovery.Failure.incompatible) { try await discover(port: port) }
    }
}

/// Vary fixtures by port so parallel tests never share mutable state.
final class MetadataServer: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { request.httpMethod == "GET" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url, let port = url.port, url.host == "localhost",
              request.httpMethod == "GET", request.value(forHTTPHeaderField: "Authorization") == nil,
              request.value(forHTTPHeaderField: "Cookie") == nil else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let origin = "http://localhost:\(port)"
        let read = "orchestration:read"
        let operate = "orchestration:operate"
        let body: [String: Any]
        switch url.path {
        case "/.well-known/oauth-protected-resource/mcp":
            body = ["resource": origin + (port == 9001 ? "/other" : "/mcp"),
                    "authorization_servers": [port == 9002 ? "https://example.org" : origin],
                    "scopes_supported": port == 9003 ? [operate] : [read, operate]]
        case "/.well-known/oauth-authorization-server":
            body = ["issuer": origin, "registration_endpoint": origin + "/oauth/mcp/register",
                    "authorization_endpoint": origin + "/oauth/mcp/authorize",
                    "token_endpoint": (port == 9004 ? "https://example.org" : origin) + "/oauth/mcp/token",
                    "revocation_endpoint": origin + "/oauth/mcp/revoke",
                    "scopes_supported": port == 9005 ? [operate] : [read],
                    "code_challenge_methods_supported": [port == 9006 ? "plain" : "S256"],
                    "token_endpoint_auth_methods_supported": ["none"],
                    "response_types_supported": ["code"], "grant_types_supported": ["authorization_code"]]
        default:
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: try! JSONSerialization.data(withJSONObject: body))
        client?.urlProtocolDidFinishLoading(self)
    }
}
