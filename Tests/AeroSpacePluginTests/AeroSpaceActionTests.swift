import MercuryPluginKit
import Testing
@testable import AeroSpacePlugin

/// Scripted AeroSpace: answers by the first argument, and records every call.
actor FakeCLI: AeroSpaceCLI {
    private let answers: [String: String?]
    private(set) var calls: [[String]] = []

    /// A subcommand missing from `answers` succeeds with empty output.
    init(_ answers: [String: String?] = [:]) { self.answers = answers }

    func run(_ arguments: [String]) async -> String? {
        calls.append(arguments)
        guard let first = arguments.first, let answer = answers[first] else { return "" }
        return answer
    }
}

struct SilentHost: PluginHost {
    func log(_ message: String) {}
    func logError(_ message: String) {}
}

@Suite struct AeroSpaceActionTests {
    private func perform(_ command: AeroCommand, _ cli: FakeCLI?) async -> PluginResult {
        await AeroSpaceActions(cli: cli).perform(command, host: SilentHost())
    }

    @Test func switchesToAnExistingWorkspace() async {
        let cli = FakeCLI(["list-workspaces": "1\n2\n3\n"])
        #expect(await perform(.workspace("3"), cli) == .done("Workspace 3"))
        #expect(await cli.calls.last == ["workspace", "--", "3"])
    }

    @Test func refusesAnUnknownWorkspace() async {
        let cli = FakeCLI(["list-workspaces": "1\n2\n3\n"])
        #expect(await perform(.workspace("Q"), cli) == .refused("No workspace Q"))
        #expect(await cli.calls == [["list-workspaces", "--all"]])
    }

    @Test func failedListingPreventsAction() async {
        let cli = FakeCLI(["list-workspaces": nil])
        #expect(await perform(.workspace("A"), cli) == .failed("Couldn't list workspaces"))
        #expect(await cli.calls.count == 1)
    }

    @Test func preservesWorkspaceCase() async {
        let cli = FakeCLI(["list-workspaces": "a"])
        #expect(await perform(.workspace("A"), cli) == .done("Workspace a"))
        #expect(await cli.calls.last == ["workspace", "--", "a"])
    }

    @Test func movesAndFollows() async {
        let cli = FakeCLI(["list-workspaces": "1\nC\n"])
        #expect(await perform(.moveToWorkspace("C", follow: true), cli) == .done("Moved window to workspace C and followed"))
        #expect(await cli.calls.last == ["move-node-to-workspace", "--focus-follows-window", "--", "C"])
    }

    @Test func movesToTheNextWorkspace() async {
        let cli = FakeCLI()
        #expect(await perform(.moveToWorkspace("next", follow: false), cli) == .done("Moved window to the next workspace"))
        #expect(await cli.calls == [["move-node-to-workspace", "--wrap-around", "next"]])
    }

    @Test func refusesAMonitorMoveWithOneDisplay() async {
        let cli = FakeCLI(["list-monitors": "1  Built-in\n"])
        #expect(await perform(.moveToMonitor(next: true), cli) == .refused("Only one display is connected"))
    }

    @Test func explainsAFailedJoin() async {
        let cli = FakeCLI(["join-with": nil])
        #expect(await perform(.joinWith("left"), cli) == .failed("No window to join with that way"))
    }

    @Test func explainsAFailedMove() async {
        let cli = FakeCLI(["move": nil])
        #expect(await perform(.moveWindow("up"), cli) == .failed("Can't move the window that way"))
        #expect(await cli.calls == [["move", "up"]])
    }

    @Test func togglesLayouts() async {
        let cli = FakeCLI()
        #expect(await perform(.layout(["tiles", "accordion"]), cli) == .done("Toggled Tiles / Accordion"))
        #expect(await cli.calls == [["layout", "tiles", "accordion"]])
    }

    @Test func enablesAndDisables() async {
        let cli = FakeCLI()
        #expect(await perform(.enable(false), cli) == .done("AeroSpace disabled"))
        #expect(await perform(.enable(true), cli) == .done("AeroSpace enabled"))
        #expect(await perform(.enable(nil), cli) == .done("Toggled AeroSpace"))
        #expect(await cli.calls == [["enable", "off"], ["enable", "on"], ["enable", "toggle"]])
    }

    @Test func needsAeroSpaceInstalled() async {
        #expect(await perform(.nextWorkspace, nil) == .refused("Workspaces need AeroSpace"))
    }

    @Test func pluginRejectsCommandsItDidNotMake() async {
        let plugin = AeroSpacePlugin(cli: FakeCLI())
        #expect(await plugin.perform(PluginCommand(action: "teleport"), host: SilentHost()) == .failed("AeroSpace didn't understand “teleport”"))
    }
}
