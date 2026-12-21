import CryptoKit
import Foundation

enum T3Error: String, Error {
    case authorization = "Sign-in failed or was cancelled. Try connecting again."
    case scope = "The granted permissions did not match the requested access. Check the grant in T3 Code before retrying."
    case expired = "Access expired or was revoked. Disconnect and sign in again."
    case response = "Couldn’t verify the T3 Code response."
    case storage = "Couldn’t access the T3 Code grant in Keychain."
}

struct T3Grant: Codable, Sendable {
    let address: String
    let token: String
    let expiration: Date
    var operate: Bool? = nil
}

struct T3Client: Sendable {
    let server: T3Discovery
    fileprivate let session: URLSession

    init(_ server: T3Discovery, configuration: URLSessionConfiguration = .ephemeral) {
        self.server = server
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForResource = 20
        session = URLSession(configuration: configuration, delegate: T3NoRedirects(), delegateQueue: nil)
    }

    func close() { session.invalidateAndCancel() }

    fileprivate func post(_ url: URL, json: [String: Any]) throws -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: json)
        return request
    }

    private func form(_ url: URL, _ fields: [String: String]) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        var parts = URLComponents()
        parts.queryItems = fields.map { URLQueryItem(name: $0.key, value: $0.value) }
        request.httpBody = parts.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B").data(using: .utf8)
        return request
    }

    fileprivate func send(_ request: URLRequest, empty: Bool = false, rpcID: String? = nil,
                          onHeaders: (@MainActor @Sendable (HTTPURLResponse) -> Void)? = nil) async throws -> (Data, HTTPURLResponse) {
        try Task.checkCancellation()
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else { throw T3Error.response }
        if http.statusCode == 401 || http.statusCode == 403 { throw T3Error.expired }
        guard (200..<300).contains(http.statusCode) else { throw T3Error.response }
        await onHeaders?(http)
        if empty { return (Data(), http) }
        let stream = rpcID != nil && http.mimeType == "text/event-stream"
        guard stream || http.mimeType == "application/json" else { throw T3Error.response }
        var data = Data()
        var line = Data()
        var count = 0
        for try await byte in bytes {
            count += 1
            guard count <= 4 * 1024 * 1024 else { throw T3Error.response }
            if !stream { data.append(byte); continue }
            if byte == 13 { continue }
            if byte != 10 { line.append(byte); continue }
            if line.isEmpty && !data.isEmpty {
                // A stream may deliver notifications before the response to this request.
                if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   object["id"] as? String == rpcID { return (data, http) }
                data.removeAll(keepingCapacity: true)
                continue
            }
            if line.starts(with: "data:".utf8) {
                data.append(contentsOf: line.dropFirst(5))
                data.append(10)
            }
            line.removeAll(keepingCapacity: true)
        }
        return (data, http)
    }

    private static func base64URL(_ bytes: Data) -> String {
        bytes.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    func authorize(_ endpoints: T3Discovery.Endpoints, redirect: URL, operate: Bool = false,
                   browser: @Sendable (URL) async throws -> URL) async throws -> T3Grant {
        guard !operate || endpoints.supportsOperations else { throw T3Failure.unsupported }
        let registration = try post(endpoints.registration, json: [
            "client_name": "Mercury Control", "redirect_uris": [redirect.absoluteString],
            "token_endpoint_auth_method": "none"
        ])
        let (data, _) = try await send(registration)
        struct Client: Decodable { let client_id: String }
        let id = try JSONDecoder().decode(Client.self, from: data).client_id
        guard !id.isEmpty else { throw T3Error.authorization }
        let verifier = Self.base64URL(Data((0..<32).map { _ in UInt8.random(in: .min ... .max) }))
        let challenge = Self.base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
        let state = UUID().uuidString
        let common = ["client_id": id, "redirect_uri": redirect.absoluteString,
                      "resource": server.resource.absoluteString]
        var query = common
        let scopes = operate ? [T3Discovery.readScope, "orchestration:operate"] : [T3Discovery.readScope]
        query["scope"] = scopes.joined(separator: " ")
        query["state"] = state
        query["response_type"] = "code"
        query["code_challenge_method"] = "S256"
        query["code_challenge"] = challenge
        var parts = URLComponents(url: endpoints.authorization, resolvingAgainstBaseURL: false)
        parts?.queryItems = query.map { URLQueryItem(name: $0.key, value: $0.value) }
        guard let url = parts?.url else { throw T3Error.authorization }
        try Task.checkCancellation()
        let reply = try await browser(url)
        guard var callback = URLComponents(url: reply, resolvingAgainstBaseURL: false),
              let items = callback.queryItems else { throw T3Error.authorization }
        callback.query = nil
        func single(_ name: String) -> String? {
            let matches = items.filter { $0.name == name }
            return matches.count == 1 ? matches[0].value : nil
        }
        guard callback.url == redirect, single("state") == state, single("iss") == server.issuer,
              !items.contains(where: { $0.name == "error" }),
              let code = single("code"), !code.isEmpty else { throw T3Error.authorization }

        var exchange = common
        exchange["code"] = code
        exchange["code_verifier"] = verifier
        exchange["grant_type"] = "authorization_code"
        let (body, _) = try await send(form(endpoints.token, exchange))
        struct Token: Decodable {
            let access_token, token_type, scope: String
            let expires_in: Int
        }
        let token = try JSONDecoder().decode(Token.self, from: body)
        guard !token.access_token.isEmpty, token.token_type == "Bearer", token.expires_in > 0,
              Set(token.scope.split(separator: " ").map(String.init)) == Set(scopes) else {
            _ = await Task { try await revoke(token.access_token) }.result
            throw T3Error.scope
        }
        return T3Grant(address: server.resource.absoluteString, token: token.access_token,
                       expiration: Date().addingTimeInterval(TimeInterval(token.expires_in)), operate: operate)
    }

    func revoke(_ token: String) async throws {
        let url = server.resource.deletingLastPathComponent().appending(path: "oauth/mcp/revoke")
        _ = try await send(form(url, ["token": token]), empty: true)
    }

}

@MainActor
final class T3Session {
    typealias Object = [String: Any]
    let client: T3Client
    let grant: T3Grant
    private let version = "2025-06-18"
    private var sessionID: String?
    private(set) var advertised: [String] = []
    private(set) var events = false

    init(client: T3Client, grant: T3Grant) {
        self.client = client
        self.grant = grant
    }

    func close() {
        guard let sessionID else { client.close(); return }
        // DELETE ends only this MCP session. Keep the grant for the next command.
        var request = URLRequest(url: client.server.resource)
        request.httpMethod = "DELETE"
        request.setValue("Bearer " + grant.token, forHTTPHeaderField: "Authorization")
        request.setValue(sessionID, forHTTPHeaderField: "Mcp-Session-Id")
        request.setValue(version, forHTTPHeaderField: "MCP-Protocol-Version")
        client.session.dataTask(with: request).resume()
        client.session.finishTasksAndInvalidate()
    }

    private func rpc(_ method: String, _ params: Object, notification: Bool = false) async throws -> Object {
        guard grant.address == client.server.resource.absoluteString, grant.expiration > Date() else {
            throw T3Error.expired
        }
        let id = UUID().uuidString
        var message: Object = ["jsonrpc": "2.0", "method": method, "params": params]
        if !notification { message["id"] = id }
        var request = try client.post(client.server.resource, json: message)
        request.setValue("Bearer " + grant.token, forHTTPHeaderField: "Authorization")
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        request.setValue(sessionID, forHTTPHeaderField: "Mcp-Session-Id")
        if method != "initialize" { request.setValue(version, forHTTPHeaderField: "MCP-Protocol-Version") }
        let (data, _) = try await client.send(request, empty: notification, rpcID: id) { response in
            // A session already exists even if its initialization body is interrupted.
            if method == "initialize" { self.sessionID = response.value(forHTTPHeaderField: "Mcp-Session-Id") }
        }
        try Task.checkCancellation()
        if notification { return [:] }
        guard let reply = try JSONSerialization.jsonObject(with: data) as? Object,
              reply["jsonrpc"] as? String == "2.0", reply["id"] as? String == id,
              reply["error"] == nil, let result = reply["result"] as? Object else { throw T3Error.response }
        return result
    }

    func discover() async throws -> [String] {
        let hello = try await rpc("initialize", ["protocolVersion": version, "capabilities": [:],
                                                "clientInfo": ["name": "Mercury Control", "version": "1"]])
        guard hello["protocolVersion"] as? String == version,
              (hello["capabilities"] as? Object)?["tools"] is Object else { throw T3Error.response }
        let capabilities = hello["capabilities"] as? Object
        let extensions = capabilities?["extensions"] as? Object
        events = extensions?["io.modelcontextprotocol/events"] != nil
        _ = try await rpc("notifications/initialized", [:], notification: true)
        var names = Set<String>()
        var cursors = Set<String>()
        var params: Object = [:]
        while true {
            let page = try await rpc("tools/list", params)
            guard let tools = page["tools"] as? [Object] else { throw T3Error.response }
            for tool in tools {
                guard let name = tool["name"] as? String, !name.isEmpty, name.utf8.count <= 128,
                      names.count < 2048 else { throw T3Error.response }
                names.insert(name)
            }
            guard let next = page["nextCursor"] else { advertised = names.sorted(); return advertised }
            guard let cursor = next as? String, !cursor.isEmpty, cursors.count < 64,
                  cursors.insert(cursor).inserted else { throw T3Error.response }
            params = ["cursor": cursor]
        }
    }

    func call<T: Decodable>(_ name: String, _ arguments: Object = [:], as: T.Type = T.self,
                            deadline: ContinuousClock.Instant? = nil) async throws -> T {
        guard advertised.contains(name) else { throw T3Failure.unsupported }
        switch name {
        case "t3_environment_read", "t3_environment_links", "t3_project_list", "t3_thread_list", "t3_thread_read": break
        case "t3_pending_request" where arguments["action"] as? String == "read": break
        case "t3_thread_send", "t3_thread_launch", "t3_thread_interrupt", "t3_pending_request":
            guard grant.operate == true, let deadline, .now < deadline else { throw T3Failure.changed }
        default: throw T3Failure.unsupported
        }
        try Task.checkCancellation()
        let result = try await rpc("tools/call", ["name": name, "arguments": arguments])
        guard result["isError"] as? Bool != true else { throw T3Failure.rejected }
        let data: Data
        if let object = result["structuredContent"] as? Object {
            data = try JSONSerialization.data(withJSONObject: object)
        } else if let text = (result["content"] as? [Object])?.first?["text"] as? String {
            data = Data(text.utf8)
        } else { throw T3Error.response }
        return try JSONDecoder().decode(T.self, from: data)
    }
}
