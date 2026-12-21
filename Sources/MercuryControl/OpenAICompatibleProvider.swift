import Foundation
import MercuryCore

enum ModelError: String, LocalizedError {
    case endpoint = "Enter an HTTP(S) server URL and a model ID."
    case denied = "This destination or payload is not enabled."
    case credentials = "Could not access the API key in Keychain."
    case unauthorized = "Server rejected the credentials."
    case timeout = "Server timed out. Try a longer timeout if the model is loading."
    case rejected = "Server rejected the request. Check the API path, model ID and supported parameters."
    case busy = "Model server rate limit reached. Try again later."
    case serverError = "The model server reported an internal error."
    case noText = "Connected, but the model returned no answer text."
    case truncated = "Connected, but the model reached its token limit before finishing."
    case refused = "Connected, but the model declined the request."
    case networkDisabled = "Enable network requests for this host before connecting."
    case unavailable = "Could not reach the model server."
    case malformed = "Invalid model request or response."
    case unsupported = "The selected model doesn't support that request."
    case redirect = "The model server redirected the request. Use its final URL."
    var errorDescription: String? { rawValue }
}

struct ModelEndpoint: Codable, Equatable, Sendable {
    var address = "http://127.0.0.1:8080" {
        didSet { if address != oldValue { networkConsent = false; visualMode = nil; pixelTestPassed = nil } }
    }
    var model = "" { didSet { if oldValue != model { visualMode = nil; pixelTestPassed = nil } } }
    var timeout = 30
    var networkConsent = false
    var structured = false
    var vision = false { didSet { if !vision { visualMode = nil; pixelTestPassed = nil } } }
    enum VisualMode: String, Codable { case preview, confirm }
    var visualMode: VisualMode?
    var pixelTestPassed: Bool?
    var managedSession: UUID?
    var allowsCapture: Bool {
        vision && pixelTestPassed == true && visualMode != nil && !model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        (try? resolve().locality) == .loopback
    }

    /// Resolve the URL once. Consent and credentials apply to this exact base URL.
    func resolve() throws -> (base: URL, locality: ModelLocality) {
        guard var parts = URLComponents(string: address), ["http", "https"].contains(parts.scheme?.lowercased()),
              let host = parts.host?.lowercased(), !host.isEmpty, parts.user == nil, parts.password == nil,
              parts.query == nil, parts.fragment == nil, (1...120).contains(timeout),
              !address.contains(where: { $0.isWhitespace || $0.isNewline }),
              !parts.path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }),
              (1...65535).contains(parts.port ?? 1),
              !address.contains("\\"), !address.contains("%") else { throw ModelError.endpoint }
        if host == "localhost" { parts.host = "127.0.0.1" }
        let octets = host.split(separator: ".", omittingEmptySubsequences: false)
        let loopback = host == "localhost" || host == "[::1]" || host == "::1" ||
            (octets.count == 4 && octets.first == "127" && octets.allSatisfy { UInt8($0).map(String.init) == String($0) })
        while parts.path.hasSuffix("/") { parts.path.removeLast() }
        if !parts.path.hasSuffix("/v1") { parts.path += "/v1" }
        guard let url = parts.url, url.host != nil else { throw ModelError.endpoint }
        return (url, loopback ? .loopback : .network(host: host))
    }
}

private final class NoRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

struct OpenAICompatibleProvider: ModelProvider {
    let id: String
    let locality: ModelLocality
    let capabilities: Set<ModelCapability>
    private let base: URL
    private let endpoint: ModelEndpoint
    private let key: String?
    private let imageConsent: Bool
    private let checkListener: (@Sendable () -> Bool)?
    private let sessionConfiguration: @Sendable () -> URLSessionConfiguration
    private let validateImage: VisualTarget.Current?

    init(_ endpoint: ModelEndpoint, key: String? = nil, imageConsent: Bool = false,
         sessionConfiguration: @escaping @Sendable () -> URLSessionConfiguration = { .ephemeral },
         validateImage: VisualTarget.Current? = nil, checkListener: (@Sendable () -> Bool)? = nil) throws {
        if endpoint.managedSession != nil {
            guard checkListener != nil, try endpoint.resolve().locality == .loopback else { throw ModelError.denied }
        }
        self.sessionConfiguration = sessionConfiguration
        self.checkListener = checkListener
        (base, locality) = try endpoint.resolve()
        self.endpoint = endpoint
        self.key = key
        self.imageConsent = imageConsent
        self.validateImage = validateImage
        id = endpoint.model.trimmingCharacters(in: .whitespacesAndNewlines)
        var supported: Set<ModelCapability> = [.text]
        if endpoint.structured { supported.insert(.structuredOutput) }
        if endpoint.vision { supported.insert(.vision) }
        capabilities = supported
    }

    private func send(_ path: String, body: Data? = nil, image: Bool = false) async throws -> Data {
        try Task.checkCancellation()
        guard EgressPolicy.permits(locality, networkConsent: endpoint.networkConsent,
                                   image: image, imageConsent: imageConsent) else { throw ModelError.denied }
        let root = path == "health" ? base.deletingLastPathComponent() : base
        var request = URLRequest(url: root.appendingPathComponent(path))
        if let key, !key.isEmpty {
            guard !key.contains(where: { $0.isNewline }) else { throw ModelError.credentials }
            request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        }
        if let body {
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = body
        }
        let config = sessionConfiguration()
        if locality == .loopback { config.connectionProxyDictionary = [:] }
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = Double(endpoint.timeout)
        config.timeoutIntervalForResource = Double(image && endpoint.managedSession == nil ? min(15, endpoint.timeout) : endpoint.timeout)
        let session = URLSession(configuration: config, delegate: NoRedirects(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        // Encoding a large image can outlive consent or the original window.
        if image, let validateImage, !(await validateImage()) { throw VisualFailure.stale }
        try Task.checkCancellation()
        do {
            guard checkListener?() != false else { throw ModelError.unavailable }
            let (bytes, response) = try await session.bytes(for: request)
            guard let http = response as? HTTPURLResponse else { throw ModelError.malformed }
            switch http.statusCode {
            case 200...299: break
            case 300...399: throw ModelError.redirect
            case 401, 403: throw ModelError.unauthorized
            case 408, 504: throw ModelError.timeout
            case 429: throw ModelError.busy
            case 400...499: throw ModelError.rejected
            case 500...599: throw ModelError.serverError
            default: throw ModelError.unavailable
            }
            var data = Data()
            for try await byte in bytes {
                guard data.count < 2_097_152 else { throw ModelError.malformed }
                data.append(byte)
            }
            try Task.checkCancellation()
            return data
        } catch {
            if Task.isCancelled { throw CancellationError() }
            if let failure = error as? ModelError { throw failure }
            if (error as? URLError)?.code == .timedOut { throw ModelError.timeout }
            throw ModelError.unavailable
        }
    }

    func health() async throws -> Bool {
        struct Health: Decodable { let status: String }
        let data = try await send("health")
        return try JSONDecoder().decode(Health.self, from: data).status == "ok"
    }

    func models() async throws -> [String] {
        struct List: Decodable {
            struct Entry: Decodable { let id: String }
            let data: [Entry]
        }
        let data = try await send("models")
        guard let list = try? JSONDecoder().decode(List.self, from: data) else { throw ModelError.malformed }
        let ids = list.data.map(\.id).filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        return Set(ids).sorted()
    }

    func complete(_ request: ModelRequest) async throws -> String {
        try Task.checkCancellation()
        guard request.maxTokens > 0 else { throw ModelError.malformed }
        guard !id.isEmpty else { throw ModelError.endpoint }
        guard EgressPolicy.permits(locality, networkConsent: endpoint.networkConsent,
                                   image: request.imagePNG != nil, imageConsent: imageConsent) else { throw ModelError.denied }
        let compactImage = request.imagePNG != nil && endpoint.managedSession != nil && id == ModelInstaller.Weights.compactAlias
        var message: [String: Any] = ["role": "user", "content": request.prompt]
        if let image = request.imagePNG {
            guard capabilities.contains(.vision) else { throw ModelError.unsupported }
            let text: [String: Any] = ["type": "text", "text": request.prompt]
            let picture: [String: Any] = ["type": "image_url", "image_url": ["url": "data:image/png;base64," + image.base64EncodedString()]]
            message["content"] = compactImage ? [picture, text] : [text, picture]
        }
        var body: [String: Any] = ["model": id, "messages": [message], "max_tokens": request.maxTokens, "stream": false]
        if compactImage {
            body["temperature"] = 0
            body["cache_prompt"] = false
        }
        if let schema = request.jsonSchema {
            guard capabilities.contains(.structuredOutput) else { throw ModelError.unsupported }
            guard let object = try? JSONSerialization.jsonObject(with: schema) as? [String: Any] else { throw ModelError.malformed }
            body["response_format"] = ["type": "json_schema", "json_schema": ["name": "result", "strict": true, "schema": object]]
        }
        let data = try await send("chat/completions", body: JSONSerialization.data(withJSONObject: body),
                                  image: request.imagePNG != nil)
        struct Response: Decodable {
            struct Choice: Decodable {
                struct Message: Decodable {
                    let content: String?
                    let refusal: String?
                }
                let finish_reason: String?
                let message: Message
            }
            let choices: [Choice]
        }
        guard let choice = try? JSONDecoder().decode(Response.self, from: data).choices.first else {
            throw ModelError.malformed
        }
        if choice.finish_reason == "length" { throw ModelError.truncated }
        if choice.finish_reason == "content_filter" || choice.message.refusal?.isEmpty == false {
            throw ModelError.refused
        }
        guard choice.finish_reason == nil || choice.finish_reason == "stop" else { throw ModelError.malformed }
        guard let text = choice.message.content, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ModelError.noText
        }
        if request.jsonSchema != nil, (try? JSONSerialization.jsonObject(with: Data(text.utf8))) == nil {
            throw ModelError.malformed
        }
        return text
    }
}
