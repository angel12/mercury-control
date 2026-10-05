import MercuryPluginKit

/// Forwards to a loaded plugin, logging any `parse` slower than 10 ms: parsing runs on the main
/// thread for every phrase, and these numbers will set the limit for third-party plugins.
struct TimedPlugin: MercuryPlugin {
    let base: any MercuryPlugin
    let log: Log

    var id: String { base.id }
    var displayName: String { base.displayName }
    var triggerWords: Set<String> { base.triggerWords }
    var verbs: [String] { base.verbs }
    var windowProvider: (any WindowProvider)? { base.windowProvider }

    func parse(_ utterance: Utterance) -> PluginCommand? {
        let start = ContinuousClock.now
        let command = base.parse(utterance)
        let elapsed = ContinuousClock.now - start
        if elapsed > .milliseconds(10) { log.info("Slow parse: \(base.id) took \(elapsed) for “\(utterance.transcript)”") }
        return command
    }

    func perform(_ command: PluginCommand, host: any PluginHost) async -> PluginResult {
        await base.perform(command, host: host)
    }
}
