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
