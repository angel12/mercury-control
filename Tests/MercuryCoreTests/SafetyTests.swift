import Foundation
import Testing
@testable import MercuryCore

@Suite struct RiskPolicyTests {
    @Test func destructiveAndSendingButtonsAreRisky() {
        #expect(RiskPolicy.risk(label: "Delete", role: "AXButton") == "delete")
        #expect(RiskPolicy.risk(label: "Move to Trash", role: "AXMenuItem") == "trash")
        #expect(RiskPolicy.risk(label: "Send message", role: "AXButton") == "send")
        #expect(RiskPolicy.risk(label: "Post", role: "AXButton") == "post")
        #expect(RiskPolicy.risk(label: "Buy now", role: "AXLink") == "buy")
        #expect(RiskPolicy.risk(label: "Place order", role: "AXButton") == "place order")
        #expect(RiskPolicy.risk(label: "Sign Out", role: "AXMenuItem") == "sign out")
        #expect(RiskPolicy.risk(label: "Proceed to check out", role: "AXButton") == "check out")
    }

    @Test func everydayControlsAreNot() {
        // The demo's commands must not ask for confirmation.
        for label in ["Follow", "Profile", "Explore", "Posts", "Sent", "Sort order", "Reply", "Home", "Subscribe"] {
            #expect(RiskPolicy.risk(label: label, role: "AXButton") == nil, "\(label)")
        }
    }

    @Test func shortRiskyLabelsAcrossRoles() {
        #expect(RiskPolicy.risk(label: "Delete", role: "AXImage") == "delete")
        #expect(RiskPolicy.risk(label: "Don’t Save", role: "AXButton") == "don't save")
        for label in ["Delete all local files and preferences", "Delete all local files and preferences permanently"] {
            #expect(RiskPolicy.risk(label: label, role: "AXButton") == "delete")
        }
        // A headline or post that happens to mention a risky word.
        #expect(RiskPolicy.risk(label: "How to delete your old accounts and buy back your time", role: "AXLink") == nil)
        #expect(RiskPolicy.risk(label: "Delete", role: "AXStaticText") == "delete")
        #expect(RiskPolicy.risk(label: "Send", role: "AXHeading") == "send")
    }
}

@Suite struct ConfirmationReplyTests {
    @Test func yes() {
        for text in ["Yes.", "Yeah", "Do it.", "Go ahead", "Okay.", "Yes, please.", "Uh, yes."] {
            #expect(CommandParser.confirmationReply(text) == .yes, "\(text)")
        }
    }

    @Test func no() {
        for text in ["No.", "Cancel.", "Never mind.", "Stop!", "Don't.", "Nope"] {
            #expect(CommandParser.confirmationReply(text) == .no, "\(text)")
        }
    }

    @Test func otherSpeechIsNeither() {
        #expect(CommandParser.confirmationReply("Scroll down") == nil)
        #expect(CommandParser.confirmationReply("Yes I think we should go to lunch") == nil)
    }
}

@Suite struct CancelCommandTests {
    @Test func stopWords() {
        for text in ["Stop.", "Cancel.", "Cancel that.", "Never mind.", "Forget it", "Stop that."] {
            #expect(CommandParser.parse(text, plugins: []) == .cancel, "\(text)")
        }
    }

    @Test func longerStopsKeepTheirMeaning() {
        #expect(CommandParser.parse("Stop listening", plugins: []) == .mute)
        #expect(CommandParser.parse("Stop typing", plugins: []) == .stopDictation)
    }
}

@Suite struct WakeWordTests {
    @Test func commandAfterWakeWord() {
        #expect(WakeWord.match("Mercury, scroll down.") == .command("scroll down."))
        #expect(WakeWord.match("Hey Mercury, click Profile") == .command("click Profile"))
        #expect(WakeWord.match("Merkury switch to Safari") == .command("switch to Safari"))
    }

    @Test func wakeWordAlone() {
        #expect(WakeWord.match("Mercury.") == .alone)
        #expect(WakeWord.match("Hey, Mercury?") == .alone)
    }

    @Test func notAddressed() {
        #expect(WakeWord.match("Scroll down") == .absent)
        #expect(WakeWord.match("Have mercy on me") == .absent)
        #expect(WakeWord.match("The planet Mercury is small") == .absent)
    }

    @Test func agentNamedMercuryStillWorks() {
        #expect(WakeWord.match("Mercury, switch to mercury chat") == .command("switch to mercury chat"))
    }
}

@Test func confirmationDeadlineAndInterveningSpeech() {
    let start = ContinuousClock.now
    let end = start.advanced(by: .seconds(8))
    #expect(ConfirmationGate.decide("yes", deadline: end, now: start, isUnrecognized: true) == .accept)
    #expect(ConfirmationGate.decide("yes", deadline: end, now: end, isUnrecognized: true) == .ignoreReply)
    #expect(ConfirmationGate.decide("no", deadline: end, now: start, isUnrecognized: true) == .decline)
    #expect(ConfirmationGate.decide("scroll down", deadline: end, now: end, isUnrecognized: false) == .continueCommand)
    #expect(ConfirmationGate.decide("click Profile", deadline: end, now: start, isUnrecognized: true) == .dismiss)
    #expect(ConfirmationGate.decide("background noise", deadline: end, now: start, isUnrecognized: true) == .wait)
    #expect(ConfirmationGate.decide("scroll down", deadline: end, now: start, isUnrecognized: false) == .dismiss)
    #expect(ConfirmationGate.decide("yes", deadline: nil, now: start, isUnrecognized: true) == .ignoreReply)
}

@Test func sidebarFoldersAndDestructivePhrases() {
    for role in ["AXRow", "AXCell", "AXOutlineItem"] {
        #expect(RiskPolicy.risk(label: "Trash", role: role) == nil)
        #expect(RiskPolicy.risk(label: "Archive", role: role) == nil)
        #expect(RiskPolicy.risk(label: "Delete", role: role) == "delete")
    }
    for phrase in ["shut down", "clear history"] {
        #expect(RiskPolicy.risk(label: phrase, role: "AXButton") == phrase)
    }
}

@Test func cancelRequiresExactControlLabel() {
    #expect(RiskPolicy.matchesCancelControl(word: "cancel", label: " Cancel ", role: "AXButton"))
    #expect(RiskPolicy.matchesCancelControl(word: "stop", label: "Stop", role: "AXMenuItem"))
    #expect(!RiskPolicy.matchesCancelControl(word: "cancel", label: "Cancel subscription", role: "AXButton"))
    #expect(!RiskPolicy.matchesCancelControl(word: "stop", label: "Stop", role: "AXStaticText"))
}

@Test func wakeWordExceptionOnlyAppliesToTimelyDraftReplies() {
    let expiry = Date()
    for offset in [-1.0, 0, 1] {
        let now = expiry.addingTimeInterval(offset)
        #expect(!WakeWord.permitsDraftReply("quit Safari", until: expiry, now: now))
        #expect(WakeWord.permitsDraftReply("Send it!", until: expiry, now: now) == (offset < 0))
    }
}

@Test func bareAndVagueSendDoNotBypassWakeWord() {
    let expiry = Date().addingTimeInterval(30)
    let now = Date()
    for phrase in ["send", "Send.", "send that", "send this", "send now", "yes send", "Mercury, send"] {
        #expect(!WakeWord.permitsDraftReply(phrase, until: expiry, now: now))
    }
    for phrase in ["send it", "Yes, send it.", "send the message"] {
        #expect(WakeWord.permitsDraftReply(phrase, until: expiry, now: now))
    }
}
