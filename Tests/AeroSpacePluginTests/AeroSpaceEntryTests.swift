import MercuryPluginKit
import Testing
@testable import AeroSpacePlugin

@Suite struct AeroSpaceEntryTests {
    @Test func entryPointHandsOverThePlugin() {
        let plugin = mercuryPluginEntry(PluginSDK.version).flatMap(PluginEntry.unwrap)
        #expect(plugin?.id == "aerospace")
    }

    @Test func entryPointRefusesAnotherSDK() {
        #expect(mercuryPluginEntry(PluginSDK.version + 1) == nil)
    }
}
