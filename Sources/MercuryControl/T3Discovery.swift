import Foundation

/// Public metadata only. Keep the outbound T3 client independent of desktop pairing.
struct T3Discovery: Sendable {
    static let readScope = "orchestration:read"
    let resource: URL
    let issuer: String

    enum Failure: String, Error {
        case address = "Paste a loopback or HTTPS T3 Connect MCP URL ending in /mcp."
        case unavailable = "Couldn’t load T3 Code metadata. Check that T3 Code is running and the URL is current."
        case incompatible = "The server didn’t advertise compatible read-only T3 Code sign-in."
    }

    init(_ address: String) throws {
        let value = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parts = URLComponents(string: value),
              let scheme = parts.scheme, ["http", "https"].contains(scheme),
              let host = parts.host,
              ["localhost", "127.0.0.1", "[::1]"].contains(host) ||
                (scheme == "https" && parts.port == nil &&
                 host.wholeMatch(of: /[a-z0-9-]+\.t3coderelay\.com/) != nil),
              (1...65535).contains(parts.port ?? 1) else { throw Failure.address }
        // Rebuild from an allowlist. Reject user info, query tokens and encoded paths.
        let origin = scheme + "://" + host + (parts.port.map { ":\($0)" } ?? "")
        guard value == origin + "/mcp" || value == origin + "/mcp/",
              let url = URL(string: origin + "/mcp") else { throw Failure.address }
        resource = url
        issuer = origin
    }

    struct Endpoints: Equatable, Sendable {
        let supportsOperations: Bool
        let registration: URL
        let authorization: URL
        let token: URL
        let revocation: URL
    }

    private struct Resource: Decodable {
        let resource: String
        let authorizationServers, scopesSupported: [String]
    }

    private struct Server: Decodable {
        let issuer, registrationEndpoint, authorizationEndpoint, tokenEndpoint, revocationEndpoint: String
        let scopesSupported, codeChallengeMethodsSupported, tokenEndpointAuthMethodsSupported: [String]
        let responseTypesSupported, grantTypesSupported: [String]
    }

    func discover(configuration: URLSessionConfiguration = .ephemeral) async throws -> Endpoints {
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForResource = 10
        let session = URLSession(configuration: configuration, delegate: T3NoRedirects(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        func metadata<T: Decodable>(_ path: String) async throws -> T {
            try Task.checkCancellation()
            let url = resource.deletingLastPathComponent().appending(path: ".well-known/" + path)
            var request = URLRequest(url: url)
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            let (bytes, response) = try await session.bytes(for: request)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200,
                  http.mimeType == "application/json" else { throw Failure.unavailable }
            var data = Data()
            for try await byte in bytes {
                guard data.count < 65536 else { throw Failure.incompatible }
                data.append(byte)
            }
            try Task.checkCancellation()
            let decoder = JSONDecoder()
            decoder.keyDecodingStrategy = .convertFromSnakeCase
            guard let result = try? decoder.decode(T.self, from: data) else { throw Failure.incompatible }
            return result
        }

        let info: Resource = try await metadata("oauth-protected-resource/mcp")
        guard info.resource == resource.absoluteString, info.authorizationServers.contains(issuer),
              info.scopesSupported.contains(Self.readScope) else { throw Failure.incompatible }
        let server: Server = try await metadata("oauth-authorization-server")
        guard server.issuer == issuer, server.scopesSupported.contains(Self.readScope),
              server.codeChallengeMethodsSupported.contains("S256"),
              server.tokenEndpointAuthMethodsSupported.contains("none"),
              server.responseTypesSupported.contains("code"),
              server.grantTypesSupported.contains("authorization_code") else { throw Failure.incompatible }

        func endpoint(_ value: String, _ action: String) throws -> URL {
            guard value == issuer + "/oauth/mcp/" + action, let url = URL(string: value)
            else { throw Failure.incompatible }
            return url
        }
        let operate = "orchestration:operate"
        let supportsOperations = info.scopesSupported.contains(operate) && server.scopesSupported.contains(operate)
        return try Endpoints(supportsOperations: supportsOperations, registration: endpoint(server.registrationEndpoint, "register"),
                             authorization: endpoint(server.authorizationEndpoint, "authorize"),
                             token: endpoint(server.tokenEndpoint, "token"),
                             revocation: endpoint(server.revocationEndpoint, "revoke"))
    }
}

final class T3NoRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
