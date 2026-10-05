import MercuryPluginKit

/// Turns a manifest into a running plugin. The app loads in-process today; a separate-process
/// loader that returns a proxy plugin can sit behind this same protocol later.
public protocol PluginLoader: Sendable {
    func load(_ manifest: PluginManifest) throws -> any MercuryPlugin
}

public enum PluginLoadError: Error, Equatable, CustomStringConvertible {
    /// The library wouldn't load (bad signature, missing file…); the reason as shown to the user.
    case openFailed(String)
    case missingEntryPoint
    /// The entry point returned nothing: the plugin doesn't support this SDK version.
    case refused
    case idMismatch(manifest: String, plugin: String)

    public var description: String {
        switch self {
        case .openFailed(let reason): reason
        case .missingEntryPoint: "it has no mercury_plugin_entry function"
        case .refused: "it doesn't support this version of Mercury Control"
        case .idMismatch(let manifest, let plugin): "its manifest says \u{201C}\(manifest)\u{201D} but its code says \u{201C}\(plugin)\u{201D}"
        }
    }
}
