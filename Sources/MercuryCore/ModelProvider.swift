import Foundation

/// S1 scores a fixed list of candidates. Chat providers don't supply calibrated probabilities.
public protocol TargetScorer: Sendable {
    func choose(_ request: Arbiter.Request, timeout: TimeInterval) async throws
        -> (probabilities: [String: Double], ms: Int)
}

public enum ModelCapability: Hashable, Sendable { case text, vision, structuredOutput }
public enum ModelLocality: Equatable, Sendable { case managedLocal, loopback, network(host: String) }

public struct ModelRequest: Sendable {
    public let prompt: String
    public let imagePNG: Data?
    public let jsonSchema: Data?
    public let maxTokens: Int

    public init(prompt: String, imagePNG: Data? = nil, jsonSchema: Data? = nil, maxTokens: Int = 128) {
        self.prompt = prompt
        self.imagePNG = imagePNG
        self.jsonSchema = jsonSchema
        self.maxTokens = maxTokens
    }
}

extension ModelProvider {
    public var usesSquareCanvas: Bool { false }
}

public protocol ModelProvider: Sendable {
    var usesSquareCanvas: Bool { get }
    var id: String { get }
    var capabilities: Set<ModelCapability> { get }
    var locality: ModelLocality { get }
    func complete(_ request: ModelRequest) async throws -> String
}

public enum EgressPolicy {
    public static func permits(_ destination: ModelLocality, networkConsent: Bool,
                               image: Bool, imageConsent: Bool) -> Bool {
        if case .network = destination { return networkConsent && !image }
        return !image || imageConsent
    }
}
