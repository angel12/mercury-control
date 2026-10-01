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
        #expect(CommandParser.parse(input) == expected)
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
        #expect(CommandParser.parse(input) == expected)
    }

    @Test(arguments: [
        ("Switch to Safari.", "safari"),
        ("switch to the terminal app", "terminal"),
        ("Focus Visual Studio Code", "visual studio code"),
        ("bring up messages", "messages"),
        ("jump to Claude window", "claude"),
    ])
    func appSwitching(_ input: String, _ app: String) {
        #expect(CommandParser.parse(input) == .switchToApp(app))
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
        #expect(CommandParser.parse(input) == .other(input))
    }

    @Test func nextTabIsNotAnAppSwitch() {
        #expect(CommandParser.parse("switch to next tab") == .nextTab)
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
        #expect(CommandParser.parse(input) == expected)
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
        #expect(CommandParser.parse(input) == expected)
    }

    @Test func tabWordsThatAreNotTabCommands() {
        #expect(CommandParser.parse("click on the settings tab") == .other("click on the settings tab"))
        #expect(CommandParser.parse("next tab") == .nextTab)
        #expect(CommandParser.parse("previous tab") == .previousTab)
    }

    @Test(arguments: [
        ("Go to youtube.com.", Command.openURL("youtube.com")),
        ("open github.com/trycua/cua", .openURL("github.com/trycua/cua")),
        ("visit news.ycombinator.com", .openURL("news.ycombinator.com")),
        ("go to youtube dot com", .openURL("youtube.com")),
    ])
    func urls(_ input: String, _ expected: Command) {
        #expect(CommandParser.parse(input) == expected)
    }

    @Test(arguments: [
        ("Type in YouTube.com and press enter.", Command.type("YouTube.com", pressEnter: true)),
        ("type hello world", .type("hello world", pressEnter: false)),
        ("Type: Meeting moved to 3pm.", .type("Meeting moved to 3pm", pressEnter: false)),
        ("Press enter.", .pressKey(.enter)),
        ("hit escape", .pressKey(.escape)),
    ])
    func typingAndKeys(_ input: String, _ expected: Command) {
        #expect(CommandParser.parse(input) == expected)
    }

    @Test func goToANamedThingIsStillAnElementClick() {
        #expect(CommandParser.parse("Go to Profile.") == .other("Go to Profile."))
        #expect(CommandParser.parse("Go to general intuition raises 220 million") == .other("Go to general intuition raises 220 million"))
    }
}
