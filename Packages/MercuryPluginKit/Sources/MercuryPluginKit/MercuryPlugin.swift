/// Adds voice commands (and optionally cross-workspace window access) to Mercury Control.
/// A plugin may import only MercuryPluginKit — never MercuryCore or the app.
public protocol MercuryPlugin: Sendable {
    /// Stable identifier, e.g. "aerospace": priority order, logs and settings key.
    var id: String { get }
    var displayName: String { get }
    /// The core asks this plugin to parse only when the phrase contains one of these words.
    var triggerWords: Set<String> { get }
    /// First-word verbs for the core's mishearing fixer ("Joan laughed" → "join left").
    var verbs: [String] { get }
    /// Synchronous and pure — no I/O. nil when the phrase isn't this plugin's.
    func parse(_ utterance: Utterance) -> PluginCommand?
    /// Does the work; may be slow. The host shows the result and owns status and latency.
    func perform(_ command: PluginCommand, host: any PluginHost) async -> PluginResult
    /// Windows on every workspace, for "switch to the X window", "another Safari" and agents.
    var windowProvider: (any WindowProvider)? { get }
}

extension MercuryPlugin {
    public var verbs: [String] { [] }
    public var windowProvider: (any WindowProvider)? { nil }
}

/// What the app offers a plugin while it performs. Kept small: easy to grow, hard to shrink.
public protocol PluginHost: Sendable {
    func log(_ message: String)
    func logError(_ message: String)
}

/// One spoken phrase, prepared once by the core for every plugin.
public struct Utterance: Sendable {
    public let transcript: String
    /// Lowercased, punctuation removed, leading fillers ("um", "please", "mercury") dropped.
    /// Articles and trailing words are kept: "workspace a" needs its "a", "double you" its "you".
    public let rawWords: [String]
    /// The core's view: fillers, "can you" and articles removed ("close this tab" → close, tab).
    public let words: [String]

    public init(transcript: String, rawWords: [String], words: [String]) {
        self.transcript = transcript
        self.rawWords = rawWords
        self.words = words
    }
}

/// A plugin's parsed command. Plain strings, so it can be logged, compared and later cross a
/// dynamic-library or process boundary; plugins convert it to their own typed enum.
public struct PluginCommand: Equatable, Sendable, Codable {
    public let action: String
    public let arguments: [String]

    public init(action: String, arguments: [String] = []) {
        self.action = action
        self.arguments = arguments
    }
}

public enum PluginResult: Equatable, Sendable {
    /// Done; the text is shown as the result.
    case done(String)
    /// Nothing was attempted ("No workspace Q"): shown, but not an error.
    case refused(String)
    /// Attempted and failed.
    case failed(String)
}
