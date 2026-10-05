/// The plugin SDK's major version. Additions keep it; removals or changes bump it, and the app
/// refuses plugins built for another major version.
public enum PluginSDK {
    public static let version: Int32 = 1
}

/// How a plugin bundle hands its plugin to the app: one C function, `mercury_plugin_entry`, that
/// returns `export(...)`.
///
///     @_cdecl("mercury_plugin_entry")
///     public func mercuryPluginEntry(_ hostSDKVersion: Int32) -> UnsafeMutableRawPointer? {
///         PluginEntry.export(MyPlugin(), hostSDKVersion: hostSDKVersion)
///     }
public enum PluginEntry {
    /// The C symbol the app looks up in a plugin's library.
    public static let symbol = "mercury_plugin_entry"

    /// A retained, opaque handle to the plugin, or nil if the app speaks another SDK version.
    public static func export(_ plugin: any MercuryPlugin, hostSDKVersion: Int32) -> UnsafeMutableRawPointer? {
        guard hostSDKVersion == PluginSDK.version else { return nil }
        return Unmanaged.passRetained(PluginBox(plugin)).toOpaque()
    }

    /// The app's side: takes ownership of a handle from `export`. Nil if it holds something else.
    /// The pointer must come from an `export` (it consumes one retain: pass a +1 object pointer — anything else is undefined behaviour).
    public static func unwrap(_ pointer: UnsafeMutableRawPointer) -> (any MercuryPlugin)? {
        (Unmanaged<AnyObject>.fromOpaque(pointer).takeRetainedValue() as? PluginBox)?.plugin
    }
}

/// A class around the existential, so it can travel as one retained pointer.
private final class PluginBox: Sendable {
    let plugin: any MercuryPlugin

    init(_ plugin: any MercuryPlugin) { self.plugin = plugin }
}
