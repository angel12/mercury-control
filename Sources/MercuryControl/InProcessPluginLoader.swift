import Darwin
import MercuryCore
import MercuryPluginKit

/// Loads a plugin bundle's library into this process and calls its entry point. Libraries are
/// never closed: Swift code can't be safely unloaded, so a switched-off plugin stays in memory
/// until relaunch.
struct InProcessPluginLoader: PluginLoader {
    func load(_ manifest: PluginManifest) throws -> any MercuryPlugin {
        guard let handle = dlopen(manifest.executableURL.path, RTLD_NOW | RTLD_LOCAL) else {
            throw PluginLoadError.openFailed(Self.reason(dlerror().map { String(cString: $0) } ?? "unknown error"))
        }
        guard let symbol = dlsym(handle, PluginEntry.symbol) else { throw PluginLoadError.missingEntryPoint }
        typealias Entry = @convention(c) (Int32) -> UnsafeMutableRawPointer?
        let entry = unsafeBitCast(symbol, to: Entry.self)
        guard let pointer = entry(PluginSDK.version), let plugin = PluginEntry.unwrap(pointer) else {
            throw PluginLoadError.refused
        }
        guard plugin.id == manifest.id else { throw PluginLoadError.idMismatch(manifest: manifest.id, plugin: plugin.id) }
        return plugin
    }

    /// dlerror's text, made readable: Library Validation refusals become one plain sentence.
    static func reason(_ dlerror: String) -> String {
        if dlerror.contains("Team ID") || dlerror.contains("code signature") {
            return "it isn't signed by the same developer as Mercury Control"
        }
        return dlerror
    }
}
