import MercuryPluginKit

/// What a plugin gets from the app: its own log category.
struct AppPluginHost: PluginHost {
    private let logger: Log

    init(pluginID: String) { logger = Log("plugin.\(pluginID)") }

    func log(_ message: String) { logger.info(message) }
    func logError(_ message: String) { logger.error(message) }
}
