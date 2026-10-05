import Foundation
import MercuryPluginKit
import Testing
@testable import MercuryCore

@Suite struct PluginKitTests {
    @Test func pluginCommandsSurviveEncoding() throws {
        let command = PluginCommand(action: "layout", arguments: ["tiles", "accordion"])
        let decoded = try JSONDecoder().decode(PluginCommand.self, from: JSONEncoder().encode(command))
        #expect(decoded == command)
        #expect(PluginCommand(action: "next").arguments.isEmpty)
    }
}
