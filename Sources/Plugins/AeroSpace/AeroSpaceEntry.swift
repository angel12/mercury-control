import MercuryPluginKit

/// The bundle's entry point: Mercury Control looks this up after loading the library.
@_cdecl("mercury_plugin_entry")
public func mercuryPluginEntry(_ hostSDKVersion: Int32) -> UnsafeMutableRawPointer? {
    PluginEntry.export(AeroSpacePlugin(), hostSDKVersion: hostSDKVersion, builtAgainst: PluginSDK.builtAgainst)
}
