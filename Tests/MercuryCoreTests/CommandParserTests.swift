import CoreGraphics
import Testing
@testable import MercuryCore

@Suite struct CommandParserTests {
    @Test(arguments: [
        ("Scroll down.", Command.scroll(.down, .normal)),
        ("scroll up", .scroll(.up, .normal)),
        ("Scroll down a little", .scroll(.down, .little)),
        ("scroll down a bit please", .scroll(.down, .little)),
        ("Scroll up a lot.", .scroll(.up, .lot)),
        ("Page down", .scroll(.down, .page)),
        ("scroll down one page", .scroll(.down, .page)),
        ("scroll down more", .scroll(.down, .normal)),
        ("scroll right", .scroll(.right, .normal)),
        ("Scroll to the top.", .scrollToTop),
        ("go to the bottom", .scrollToBottom),
    ])
    func scrolling(_ input: String, _ expected: Command) {
        #expect(CommandParser.parse(input, plugins: []) == expected)
    }

    @Test(arguments: [
        ("Go back.", Command.goBack),
        ("back", .goBack),
        ("Go forward", .goForward),
        ("Close this tab.", .closeTab),
        ("close the tab", .closeTab),
        ("um, close tab please", .closeTab),
        ("New tab", .newTab),
        ("open a new tab", .newTab),
        ("Next tab.", .nextTab),
        ("previous tab", .previousTab),
        ("Refresh the page", .reload),
        ("Can you reload?", .reload),
        ("Stop listening.", .mute),
    ])
    func fixedPhrases(_ input: String, _ expected: Command) {
        #expect(CommandParser.parse(input, plugins: []) == expected)
    }

    @Test(arguments: [
        ("Switch to Safari.", "safari"),
        ("switch to the terminal app", "terminal"),
        ("Focus Visual Studio Code", "visual studio code"),
        ("bring up messages", "messages"),
        ("jump to Claude window", "claude"),
    ])
    func appSwitching(_ input: String, _ app: String) {
        #expect(CommandParser.parse(input, plugins: []) == .switchToApp(app))
    }

    @Test(arguments: [
        "Click what Manuel Neuer did in twenty fourteen.",
        "Go to Profile.",
        "Follow Vision IA.",
        "Check out Explore.",
        "Go to general intuition raises two hundred and twenty million.",
        "scroll the sidebar",
        "",
    ])
    func everythingElseIsOther(_ input: String) {
        #expect(CommandParser.parse(input, plugins: []) == .other(input))
    }

    @Test func nextTabIsNotAnAppSwitch() {
        #expect(CommandParser.parse("switch to next tab", plugins: []) == .nextTab)
    }
}

// Phrases from the first real-voice session's log.
@Suite struct CommandParserSessionTests {
    @Test(arguments: [
        ("Scroll all the way up.", Command.scrollToTop),
        ("scroll all the way down", .scrollToBottom),
        ("Scroll up all the way", .scrollToTop),
        ("scroll down a little bit more", .scroll(.down, .little)),
        ("scroll further down", .scroll(.down, .lot)),
    ])
    func scrollPhrasings(_ input: String, _ expected: Command) {
        #expect(CommandParser.parse(input, plugins: []) == expected)
    }

    @Test(arguments: [
        ("Go to the third tab from the left.", Command.selectTab(3)),
        ("switch to the first tab", .selectTab(1)),
        ("second tab from the right", .selectTab(-2)),
        ("Go to the last tab.", .selectTab(-1)),
        ("tab three", .selectTab(3)),
        ("go to tab number 4", .selectTab(4)),
        ("Switch to the lazy IT guy tab.", .switchToTab("lazy it guy")),
        ("go to the YouTube tab", .switchToTab("youtube")),
    ])
    func tabs(_ input: String, _ expected: Command) {
        #expect(CommandParser.parse(input, plugins: []) == expected)
    }

    @Test func tabWordsThatAreNotTabCommands() {
        #expect(CommandParser.parse("click on the settings tab", plugins: []) == .other("click on the settings tab"))
        #expect(CommandParser.parse("next tab", plugins: []) == .nextTab)
        #expect(CommandParser.parse("previous tab", plugins: []) == .previousTab)
    }

    @Test(arguments: [
        ("Go to youtube.com.", Command.openURL("youtube.com")),
        ("open github.com/trycua/cua", .openURL("github.com/trycua/cua")),
        ("visit news.ycombinator.com", .openURL("news.ycombinator.com")),
        ("go to youtube dot com", .openURL("youtube.com")),
    ])
    func urls(_ input: String, _ expected: Command) {
        #expect(CommandParser.parse(input, plugins: []) == expected)
    }

    @Test(arguments: [
        ("Type in YouTube.com and press enter.", Command.type("YouTube.com", pressEnter: true)),
        ("type hello world", .type("hello world", pressEnter: false)),
        ("Type: Meeting moved to 3pm.", .type("Meeting moved to 3pm", pressEnter: false)),
        ("Press enter.", .pressKey(.enter)),
        ("hit escape", .pressKey(.escape)),
    ])
    func typingAndKeys(_ input: String, _ expected: Command) {
        #expect(CommandParser.parse(input, plugins: []) == expected)
    }

    @Test func goToANamedThingIsStillAnElementClick() {
        #expect(CommandParser.parse("Go to Profile.", plugins: []) == .other("Go to Profile."))
        #expect(CommandParser.parse("Go to general intuition raises 220 million", plugins: []) == .other("Go to general intuition raises 220 million"))
    }
}

@Suite struct AgentCommandTests {
    @Test(arguments: [
        ("Talk to the frontend agent.", Command.talkTo("frontend")),
        ("talk to Hermes", .talkTo("hermes")),
        ("Chat with mercury chat", .talkTo("mercury")),
        ("Switch to the mercury control window.", .focusWindow("mercury control")),
        ("go to the Coding window", .focusWindow("coding")),
        ("Start dictation.", .startDictation),
        ("stop dictating", .stopDictation),
    ])
    func agentCommands(_ input: String, _ expected: Command) {
        #expect(CommandParser.parse(input, plugins: []) == expected)
    }

    @Test func tellKeepsTheMessageAsSpoken() {
        #expect(CommandParser.parse("Tell the frontend agent to run the tests and fix any failures.", plugins: [])
            == .tell("frontend", message: "Run the tests and fix any failures"))
        #expect(CommandParser.parse("Ask Hermes to summarize today's PRs.", plugins: []) == .tell("hermes", message: "Summarize today's PRs"))
        #expect(CommandParser.parse("Tell Claude that the build is green.", plugins: []) == .tell("claude", message: "The build is green"))
        #expect(CommandParser.parse("Ask Hermes, what's on my calendar?", plugins: []) == .tell("hermes", message: "What's on my calendar?"))
    }

    @Test func multiWordTargetsSplitAtTheFirstTo() {
        #expect(CommandParser.parse("Tell the mercury control session to commit the changes", plugins: [])
            == .tell("mercury control", message: "Commit the changes"))
    }

    @Test func plainSwitchStillMeansApps() {
        #expect(CommandParser.parse("Switch to Safari.", plugins: []) == .switchToApp("safari"))
        #expect(CommandParser.parse("switch to this window", plugins: []) == .focusGazeWindow)
    }
}

@Suite struct OneBreathDictationTests {
    @Test func startTextAndStopInOneUtterance() {
        #expect(CommandParser.parse("Start dictation. Can you check and see if this issue is still happening or if upstream has fixed it? Stop dictation.", plugins: [])
            == .dictate("Can you check and see if this issue is still happening or if upstream has fixed it?", thenStop: true))
    }

    @Test func startAndTextKeepsDictating() {
        #expect(CommandParser.parse("Start dictation, the build is green.", plugins: []) == .dictate("the build is green.", thenStop: false))
        #expect(CommandParser.parse("Dictate meeting moved to three.", plugins: []) == .dictate("meeting moved to three.", thenStop: false))
    }

    @Test func barePhrasesStillToggle() {
        #expect(CommandParser.parse("Start dictation.", plugins: []) == .startDictation)
        #expect(CommandParser.parse("Stop dictation.", plugins: []) == .stopDictation)
    }

    @Test func trailingStopInsideDictation() {
        #expect(CommandParser.trailingDictationStop("Ship it tonight. Stop dictation.") == ("Ship it tonight.", true))
        #expect(CommandParser.trailingDictationStop("Ship it tonight.") == ("Ship it tonight.", false))
    }
}

@Suite struct WorkspaceCommandTests {
    @Test(arguments: [
        ("Switch to workspace one.", Command.workspace("1")),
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
    ])
    func workspaces(_ input: String, _ expected: Command) {
        #expect(CommandParser.parse(input, plugins: []) == expected)
    }

    @Test func notWorkspaceCommands() {
        #expect(CommandParser.parse("Switch to Safari.", plugins: []) == .switchToApp("safari"))
        #expect(CommandParser.parse("open the workspace settings", plugins: []) == .other("open the workspace settings"))
        #expect(WorkspaceName.parse(["banana"]) == nil)
    }
}

@Suite struct OtherWindowTests {
    @Test(arguments: [
        ("Switch to another Safari.", Command.otherWindow(app: "safari")),
        ("switch to the other Safari window", .otherWindow(app: "safari")),
        ("next Safari window", .otherWindow(app: "safari")),
        ("Other window.", .otherWindow(app: nil)),
        ("switch windows", .otherWindow(app: nil)),
        ("go to the next window", .otherWindow(app: nil)),
    ])
    func otherWindows(_ input: String, _ expected: Command) {
        #expect(CommandParser.parse(input, plugins: []) == expected)
    }

    @Test func nextThingsThatAreNotWindows() {
        #expect(CommandParser.parse("next tab", plugins: []) == .nextTab)
        #expect(CommandParser.parse("next workspace", plugins: []) == .nextWorkspace)
        #expect(CommandParser.parse("next page", plugins: []) == .goForward)
    }

    // The user's setup: two Safari windows on workspace 2, one on workspace 1.
    private let safari = [
        WindowCycle.Candidate(id: 779, workspace: "1"),
        WindowCycle.Candidate(id: 13465, workspace: "2"),
        WindowCycle.Candidate(id: 604, workspace: "2"),
    ]

    @Test func prefersTheCurrentWorkspace() {
        // From Claude (not Safari) on workspace 2: a Safari window on 2, not the one on 1.
        #expect(WindowCycle.next(after: 2820, among: safari, focusedWorkspace: "2") == 604)
    }

    @Test func cyclesBetweenWindowsOnThisWorkspace() {
        #expect(WindowCycle.next(after: 604, among: safari, focusedWorkspace: "2") == 13465)
        #expect(WindowCycle.next(after: 13465, among: safari, focusedWorkspace: "2") == 604)
    }

    @Test func goesElsewhereOnlyWhenAlone() {
        #expect(WindowCycle.next(after: 779, among: safari, focusedWorkspace: "1") == 604)
        #expect(WindowCycle.next(after: nil, among: [], focusedWorkspace: "2") == nil)
    }
}

@Suite struct TypingModeTests {
    @Test(arguments: [
        ("Start typing.", Command.startDictation),
        ("stop typing", .stopDictation),
        ("Done typing.", .stopDictation),
        ("Start dictation.", .startDictation), // the old phrases still work
    ])
    func toggles(_ input: String, _ expected: Command) {
        #expect(CommandParser.parse(input, plugins: []) == expected)
    }

    @Test func oneBreath() {
        #expect(CommandParser.parse("Start typing. Can you rerun the build? Stop typing.", plugins: [])
            == .dictate("Can you rerun the build?", thenStop: true))
        #expect(CommandParser.trailingDictationStop("Looks good to me. Stop typing.") == ("Looks good to me.", true))
    }

    @Test func typeCommandIsUnchanged() {
        #expect(CommandParser.parse("Type hello world", plugins: []) == .type("hello world", pressEnter: false))
    }
}

@Suite struct SessionFourCommandTests {
    @Test(arguments: [
        ("Close Discord.", Command.quitApp("discord")),
        ("quit Safari", .quitApp("safari")),
        ("Close this window.", .closeWindow),
        ("Close this tab.", .closeTab),
        ("Minimize this window.", .minimizeWindow),
        ("Move window to the next screen in aerospace.", .moveToMonitor(next: true)),
        ("move this window to the previous monitor", .moveToMonitor(next: false)),
        ("Move this window to the next workspace.", .moveToWorkspace("next", follow: false)),
        ("move window to previous workspace and follow it", .moveToWorkspace("prev", follow: true)),
        ("Move this window to workspace two.", .moveToWorkspace("2", follow: false)),
        ("Next workspace.", .nextWorkspace),
    ])
    func commands(_ input: String, _ expected: Command) {
        #expect(CommandParser.parse(input, plugins: []) == expected)
    }
}

@Suite struct IconVocabularyTests {
    private let discordTopRight = [
        ScreenElement(id: 1, role: "AXButton", label: "Inbox", frame: CGRect(x: 3732, y: 45, width: 24, height: 24)),
        ScreenElement(id: 2, role: "AXButton", label: "Help", frame: CGRect(x: 3768, y: 45, width: 24, height: 24)),
        ScreenElement(id: 3, role: "AXButton", label: "Update Ready!", frame: CGRect(x: 3804, y: 45, width: 24, height: 24)),
        ScreenElement(id: 4, role: "AXButton", label: "Notification Settings", frame: CGRect(x: 3464, y: 82, width: 32, height: 32)),
    ]
    private let window = CGRect(x: 2055, y: 30, width: 1790, height: 1185)

    @Test func downloadButtonIsTheUpdateButton() {
        #expect(ElementResolver.resolve("Click on the download button on the top right.", in: discordTopRight, window: window).first?.element.id == 3)
    }

    @Test func questionMarkIsHelp() {
        #expect(ElementResolver.resolve("click the question mark", in: discordTopRight).first?.element.id == 2)
    }

    @Test func bellIsNotifications() {
        #expect(ElementResolver.resolve("click the bell", in: discordTopRight).first?.element.id == 4)
    }

    @Test func alternatives() {
        #expect(IconVocabulary.alternatives(for: ["three", "dots"]).contains(["more"]))
        #expect(IconVocabulary.alternatives(for: ["question", "mark"]) == [["help"]])
        #expect(IconVocabulary.alternatives(for: ["profile"]).isEmpty)
    }
}

@Suite struct JoinWithTests {
    @Test(arguments: [
        ("Join with left.", Command.joinWith("left")),
        ("join with the window on the right", .joinWith("right")),
        ("Join the window above.", .joinWith("up")),
        ("join down", .joinWith("down")),
        ("join with the one below", .joinWith("down")),
    ])
    func joins(_ input: String, _ expected: Command) {
        #expect(CommandParser.parse(input, plugins: []) == expected)
    }

    @Test func notJoins() {
        #expect(CommandParser.parse("join the meeting", plugins: []) == .other("join the meeting"))
    }
}

@Suite struct MoveWindowTests {
    @Test(arguments: [
        ("Move window left.", Command.moveWindow("left")),
        ("move this window right", .moveWindow("right")),
        ("Move left.", .moveWindow("left")),
        ("move window out to the right", .moveWindow("right")),
        ("Unjoin right.", .moveWindow("right")),
        ("separate the window up", .moveWindow("up")),
    ])
    func moves(_ input: String, _ expected: Command) {
        #expect(CommandParser.parse(input, plugins: []) == expected)
    }

    @Test func otherMovesUnchanged() {
        #expect(CommandParser.parse("Move window to the next screen.", plugins: []) == .moveToMonitor(next: true))
        #expect(CommandParser.parse("Move this window to workspace two.", plugins: []) == .moveToWorkspace("2", follow: false))
        #expect(CommandParser.parse("scroll left", plugins: []) == .scroll(.left, .normal))
    }
}

@Suite struct LayoutCommandTests {
    @Test(arguments: [
        ("Tiles.", Command.layout(["tiles"])),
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
    func layouts(_ input: String, _ expected: Command) {
        #expect(CommandParser.parse(input, plugins: []) == expected)
    }

    @Test func notLayouts() {
        #expect(CommandParser.parse("scroll horizontal", plugins: []) != .layout(["horizontal"]))
        #expect(CommandParser.parse("open the accordion menu", plugins: []) == .other("open the accordion menu"))
        #expect(CommandParser.parse("Move window left.", plugins: []) == .moveWindow("left"))
    }
}

@Suite struct MishearingTests {
    @Test(arguments: [
        ("Joan laughed.", Command.joinWith("left")),
        ("Presenter.", .pressKey(.enter)),
    ])
    func corrected(_ input: String, _ expected: Command) {
        #expect(CommandParser.parse(input, plugins: []) == expected)
    }

    @Test func realSpeechIsLeftAlone() {
        // Not short, or the fix isn't a command: stays as spoken.
        #expect(CommandParser.parse("Joan said hello to everyone at the party", plugins: []) == .other("Joan said hello to everyone at the party"))
        #expect(CommandParser.parse("In the second time.", plugins: []) == .other("In the second time."))
        #expect(CommandParser.parse("Click on Joan", plugins: []) == .other("Click on Joan"))
    }
}
