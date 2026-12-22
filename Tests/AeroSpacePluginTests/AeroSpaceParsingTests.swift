import MercuryCore
import MercuryPluginKit
import Testing
@testable import AeroSpacePlugin

private let plugins: [any MercuryPlugin] = [AeroSpacePlugin(cli: nil)]
private func parse(_ text: String) -> Command { CommandParser.parse(text, plugins: plugins) }
private func aero(_ command: AeroCommand) -> Command { .plugin(id: "aerospace", command.pluginCommand) }

@Suite struct WorkspaceCommandTests {
    @Test(arguments: [
        ("Switch to workspace one.", AeroCommand.workspace("1")),
        ("go to workspace 3", .workspace("3")),
        ("to workspace too.", .workspace("2")),
        ("Switch to workspace for.", .workspace("4")),
        ("Workspace ten.", .workspace("10")),
        ("switch to workspace A", .workspace("A")),
        ("Switch to workspace C.", .workspace("C")),
        ("go to workspace see", .workspace("C")),
        ("switch to workspace bee", .workspace("B")),
        ("workspace charlie", .workspace("C")),
        ("Switch to workspace R.", .workspace("R")),
        ("switch to workspace double you", .workspace("W")),
        ("Next workspace.", .nextWorkspace),
        ("previous workspace", .previousWorkspace),
        ("Go back to the last workspace.", .lastWorkspace),
        ("back and forth", .lastWorkspace),
        ("Move this window to workspace two.", .moveToWorkspace("2", follow: false)),
        ("send this window to workspace C and follow it", .moveToWorkspace("C", follow: true)),
        ("Move window to the next screen in aerospace.", .moveToMonitor(next: true)),
        ("move this window to the previous monitor", .moveToMonitor(next: false)),
        ("Move this window to the next workspace.", .moveToWorkspace("next", follow: false)),
        ("move window to previous workspace and follow it", .moveToWorkspace("prev", follow: true)),
    ])
    func workspaces(_ input: String, _ expected: AeroCommand) {
        #expect(parse(input) == aero(expected))
    }

    @Test func notWorkspaceCommands() {
        #expect(parse("Switch to Safari.") == .switchToApp("safari"))
        #expect(parse("open the workspace settings") == .other("open the workspace settings"))
        #expect(WorkspaceName.parse(["banana"]) == nil)
        #expect(parse("next tab") == .nextTab)
        #expect(parse("next page") == .goForward)
    }
}

@Suite struct JoinWithTests {
    @Test(arguments: [
        ("Join with left.", AeroCommand.joinWith("left")),
        ("join with the window on the right", .joinWith("right")),
        ("Join the window above.", .joinWith("up")),
        ("join down", .joinWith("down")),
        ("join with the one below", .joinWith("down")),
        ("Joan laughed.", .joinWith("left")),
    ])
    func joins(_ input: String, _ expected: AeroCommand) {
        #expect(parse(input) == aero(expected))
    }

    @Test func notJoins() {
        #expect(parse("join the meeting") == .other("join the meeting"))
    }
}

@Suite struct MoveWindowTests {
    @Test(arguments: [
        ("Move window left.", AeroCommand.moveWindow("left")),
        ("move this window right", .moveWindow("right")),
        ("move window out to the right", .moveWindow("right")),
        ("Unjoin right.", .moveWindow("right")),
        ("separate the window up", .moveWindow("up")),
    ])
    func moves(_ input: String, _ expected: AeroCommand) {
        #expect(parse(input) == aero(expected))
    }

    @Test func otherMovesUnchanged() {
        #expect(parse("Move window to the next screen.") == aero(.moveToMonitor(next: true)))
        #expect(parse("Move this window to workspace two.") == aero(.moveToWorkspace("2", follow: false)))
        #expect(parse("scroll left") == .scroll(.left, .normal))
        #expect(parse("move down") == .scroll(.down, .normal))
    }
}

@Suite struct LayoutCommandTests {
    @Test(arguments: [
        ("Tiles.", AeroCommand.layout(["tiles"])),
        ("switch to tiles", .layout(["tiles"])),
        ("Accordion layout.", .layout(["accordion"])),
        ("use accordion", .layout(["accordion"])),
        ("Toggle accordion.", .layout(["accordion", "tiles"])),
        ("toggle layout", .layout(["tiles", "accordion"])),
        ("Floating.", .layout(["floating"])),
        ("make this window float", .layout(["floating"])),
        ("Make it float.", .layout(["floating"])),
        ("Tiling.", .layout(["tiling"])),
        ("Tyling", .layout(["tiling"])),
        ("Tile.", .layout(["tiling"])),
        ("tile this window", .layout(["tiling"])),
        ("Stop floating.", .layout(["tiling"])),
        ("toggle floating", .layout(["floating", "tiling"])),
        ("Horizontal layout.", .layout(["horizontal"])),
        ("vertical", .layout(["vertical"])),
        ("Toggle orientation.", .layout(["horizontal", "vertical"])),
        ("rotate layout", .layout(["horizontal", "vertical"])),
        ("flip layout", .layout(["horizontal", "vertical"])),
        ("Horizontal tiling.", .layout(["h_tiles"])),
        ("vertical tiles", .layout(["v_tiles"])),
        ("Vertical files.", .layout(["v_tiles"])),
        ("Vertical accordion layout.", .layout(["v_accordion"])),
        ("switch to horizontal accordion", .layout(["h_accordion"])),
    ])
    func layouts(_ input: String, _ expected: AeroCommand) {
        #expect(parse(input) == aero(expected))
    }

    @Test func notLayouts() {
        #expect(parse("scroll horizontal") == .other("scroll horizontal"))
        #expect(parse("open the accordion menu") == .other("open the accordion menu"))
        #expect(parse("Move window left.") == aero(.moveWindow("left")))
    }
}

@Suite struct EnableCommandTests {
    @Test(arguments: [
        ("Enable AeroSpace.", AeroCommand.enable(true)),
        ("turn aerospace on", .enable(true)),
        ("Turn on Aero Space.", .enable(true)),
        ("aerospace on please", .enable(true)),
        ("Disable AeroSpace.", .enable(false)),
        ("turn off aerospace", .enable(false)),
        ("pause aerospace", .enable(false)),
        ("Toggle AeroSpace.", .enable(nil)),
    ])
    func enables(_ input: String, _ expected: AeroCommand) {
        #expect(parse(input) == aero(expected))
    }

    @Test func notEnables() {
        #expect(parse("disable the wifi") == .other("disable the wifi"))
        #expect(parse("open aerospace settings") == .other("open aerospace settings"))
    }
}

@Suite struct AeroCommandEncodingTests {
    @Test(arguments: [
        AeroCommand.workspace("C"), .nextWorkspace, .previousWorkspace, .lastWorkspace,
        .moveToWorkspace("2", follow: false), .moveToWorkspace("next", follow: true),
        .moveToMonitor(next: true), .moveToMonitor(next: false),
        .joinWith("up"), .moveWindow("left"), .layout(["tiles", "accordion"]),
        .enable(true), .enable(false), .enable(nil),
    ])
    func roundTrips(_ command: AeroCommand) {
        #expect(AeroCommand(command.pluginCommand) == command)
    }

    @Test func unknownActionsAreRejected() {
        #expect(AeroCommand(PluginCommand(action: "move-to-monitor", arguments: ["bad"])) == nil)
        #expect(AeroCommand(PluginCommand(action: "teleport")) == nil)
        #expect(AeroCommand(PluginCommand(action: "workspace")) == nil)
    }
}

@Test func windowRequestsPreserveWorkspaceAndScreenCommands() {
    #expect(parse("Focus to workspace 2") == aero(.workspace("2")))
    #expect(parse("Move focus to workspace 2") == aero(.workspace("2")))
    #expect(parse("Focus on workspace 2") == aero(.workspace("2")))
    #expect(parse("Move focus to the next window") == .otherWindow(app: nil))
    #expect(parse("Focus on the other Safari window") == .otherWindow(app: "safari"))
    #expect(parse("Select the other Safari window") == .otherWindow(app: "safari"))
    #expect(parse("Focus to another window") == .otherWindow(app: nil))
    for phrase in ["Select the window menu", "Choose the window layout", "Switch to the window menu",
                   "Move focus to the next field", "Move focus to the next screen", "Focus on Move to Workspace 2", "Move focus to the address bar", "Focus on the address bar"] {
        #expect(parse(phrase) == .other(phrase))
    }
}

@Test func allWindowLeadsRecognizeExplicitTitleMarkers() {
    for lead in ["show", "open", "go to", "bring up", "focus", "select", "choose", "switch to",
                 "move focus to", "focus on", "focus to"] {
        for marker in ["called", "named", "titled"] {
            #expect(parse("\(lead) window \(marker) Project Notes") == .focusWindow("project notes"))
        }
    }
}
