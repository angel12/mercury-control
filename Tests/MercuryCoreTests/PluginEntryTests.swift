import Foundation
import MercuryPluginKit
import Testing

@Suite struct PluginEntryTests {
    private let plugin = FakePlugin("fake", triggers: []) { _ in nil }

    @Test func roundTrips() {
        let pointer = PluginEntry.export(plugin, hostSDKVersion: PluginSDK.version, builtAgainst: PluginSDK.builtAgainst)
        #expect(pointer.flatMap(PluginEntry.unwrap)?.id == "fake")
    }

    @Test func refusesAnotherSDKVersion() {
        #expect(PluginEntry.export(plugin, hostSDKVersion: 1, builtAgainst: 2) == nil)
    }

    @Test func refusesObjectsThatAreNotPlugins() {
        #expect(PluginEntry.unwrap(Unmanaged.passRetained(NSObject()).toOpaque()) == nil)
    }

    @Test func entrySymbolName() {
        #expect(PluginEntry.symbol == "mercury_plugin_entry")
        #expect(PluginSDK.version == 1)
    }
}
