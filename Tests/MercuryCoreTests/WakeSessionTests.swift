import Foundation
import Testing
import MercuryCore

@Suite struct WakeSessionTests {
    let start = ContinuousClock.now
    let id = UUID()

    @Test func defaultIsOneCommand() {
        var session = WakeSession()
        #expect(session.receive("Mercury", at: start, followUps: false, utterance: id) == .armed)
        #expect(session.receive("new tab", at: start + .seconds(5), followUps: false, utterance: id) == .command("new tab"))
        #expect(session.receive("next tab", at: start + .seconds(5), followUps: false, utterance: id) == .ignore)
        _ = session.receive("Mercury", at: start, followUps: false, utterance: id)
        #expect(session.receive("new tab", at: start + .seconds(6), followUps: false, utterance: id) == .ignore)
        #expect(session.receive("Mercury, type Hello!", at: start, followUps: false, utterance: id) == .command("type Hello!"))
        #expect(session.remaining(at: start) == nil)
    }

    @Test func countdownNeverSlides() {
        var session = WakeSession()
        _ = session.receive("Mercury open Safari", at: start, followUps: true, utterance: id)
        #expect(session.remaining(at: start) == 10)
        let last = start + .milliseconds(9999)
        #expect(session.remaining(at: last) == 1)
        #expect(session.receive("new tab", at: last, followUps: true, utterance: id) == .command("new tab"))
        #expect(session.remaining(at: start + .seconds(10)) == nil)
        #expect(session.receive("close tab", at: start + .seconds(10), followUps: true, utterance: id) == .ignore)
    }

    @Test func dismissalAndReset() {
        for phrase in ["never mind", "stop", "cancel", "cancel that", "abort", nil] {
            var session = WakeSession()
            _ = session.receive("Mercury scroll", at: start, followUps: true, utterance: id)
            if let phrase {
                #expect(session.receive(phrase, at: start, followUps: true, utterance: id) == .dismissed)
            } else {
                session.close()
            }
            #expect(session.remaining(at: start) == nil)
            #expect(session.receive("new tab", at: start, followUps: true, utterance: id) == .ignore)
        }
    }

    @Test func protectedInteractions() {
        for reply in ["yes", "confirm", "resume", "send it", "yes send it", "send the message"] {
            var session = WakeSession()
            _ = session.receive("Mercury click Delete", at: start, followUps: true, utterance: id)
            #expect(session.receive(reply, at: start, followUps: true, utterance: id) == .ignore)
            #expect(session.receive(reply, at: start, followUps: true, confirmation: true, utterance: id,
                                    requireSpeaker: true, speaker: .match(utterance: id)) == .ignore)
            #expect(session.receive("Mercury yes", at: start, followUps: true, confirmation: true, utterance: id) == .command("yes"))
            #expect(session.remaining(at: start) == nil)
        }
        var session = WakeSession()
        _ = session.receive("Mercury open Mail", at: start, followUps: true, utterance: id)
        #expect(session.receive("send", at: start, followUps: true, draft: true, utterance: id) == .ignore)
    }

    @Test func speakerMustMatchThisUtterance() {
        let evidence: [WakeSession.Speaker] = [.unknown, .mismatch, .overlapping, .unchecked, .unavailable, .match(utterance: UUID())]
        for verdict in evidence {
            var session = WakeSession()
            _ = session.receive("Mercury open Safari", at: start, followUps: true, utterance: UUID())
            #expect(session.receive("new tab", at: start, followUps: true, utterance: id,
                                    requireSpeaker: true, speaker: verdict) == .repeatWithWakeWord)
            #expect(session.receive("new tab", at: start, followUps: true, utterance: id,
                                    requireSpeaker: true, speaker: .match(utterance: id)) == .ignore)
        }
        var session = WakeSession()
        _ = session.receive("Mercury open Safari", at: start, followUps: true, utterance: UUID())
        #expect(session.receive("new tab", at: start, followUps: true, utterance: id,
                                requireSpeaker: true, speaker: .match(utterance: id)) == .command("new tab"))
    }
}

extension WakeSessionTests {
    @Test func followUpCannotEnableContinuousTyping() {
        for phrase in ["start typing", "dictate", "start dictation Hello"] {
            var session = WakeSession()
            _ = session.receive("Mercury open Notes", at: start, followUps: true, utterance: id)
            #expect(session.receive(phrase, at: start, followUps: true, utterance: id) == .needsWakeWord)
            #expect(session.remaining(at: start) == nil)
            #expect(session.receive("Mercury " + phrase, at: start, followUps: true, utterance: id) == .command(phrase))
        }
    }

    @Test func muteStillMeansMute() {
        var session = WakeSession()
        _ = session.receive("Mercury open Notes", at: start, followUps: true, utterance: id)
        #expect(session.receive("stop listening", at: start, followUps: true, utterance: id) == .command("stop listening"))
        #expect(session.remaining(at: start) == nil)
    }

    @Test func queuedSpeechCannotAnswerNewPromptOrCrossModeChange() {
        var session = ListeningSession()
        let now = Date()
        session.invalidateEarlierSpeech(at: now)
        #expect(!session.accepts(endedAt: now.addingTimeInterval(-1)))
        #expect(session.accepts(endedAt: now.addingTimeInterval(1)))
        session.changedMute(to: true, at: now)
        session.invalidateEarlierSpeech(at: now)
        #expect(!session.accepts(endedAt: now.addingTimeInterval(1)))
    }
}

extension WakeSessionTests {
    @Test(arguments: ["Mercury", "Mercury open Safari"])
    func speechAndDispatchMustBothBeInsideWindow(wake: String) {
        var session = WakeSession()
        _ = session.receive(wake, at: start, followUps: true, utterance: UUID())
        let end = session.deadline!
        #expect(session.receive("new tab", at: start + .seconds(1), followUps: true, utterance: id,
                                spokenAt: start - .milliseconds(1)) == .ignore)
        #expect(session.deadline == end)
        #expect(session.receive("new tab", at: end, followUps: true, utterance: id,
                                spokenAt: end - .milliseconds(1)) == .ignore)
        #expect(session.deadline == nil)
    }

    @Test func staleMismatchCannotCloseANewerWindow() {
        var session = WakeSession()
        _ = session.receive("Mercury open Safari", at: start, followUps: true, utterance: UUID())
        #expect(session.receive("new tab", at: start + .seconds(1), followUps: true, utterance: id,
                                spokenAt: start - .milliseconds(1), requireSpeaker: true, speaker: .mismatch) == .ignore)
        #expect(session.remaining(at: start + .seconds(1)) == 9)
        var listening = ListeningSession()
        listening.invalidateEarlierSpeech(at: Date())
        #expect(!listening.accepts(endedAt: Date(), capturedAt: start - .seconds(1)))
    }

    @Test(arguments: [true, false]) func twoPartConfirmationUsesExplicitWake(matching: Bool) {
        var session = WakeSession()
        _ = session.receive("Mercury", at: start, followUps: true, confirmation: true, utterance: UUID())
        #expect(session.receive("yes", at: start + .seconds(1), followUps: true, confirmation: true,
                                utterance: id, requireSpeaker: matching) == .command("yes"))
        #expect(session.deadline == nil)
    }

    @Test func standaloneWakeReplacesFollowUps() {
        var session = WakeSession()
        _ = session.receive("Mercury open Safari", at: start, followUps: true, utterance: UUID(),
                            requireSpeaker: true, speaker: .mismatch)
        #expect(session.remaining(at: start) == 10)
        for phrase in WakeWord.resumeReplies {
            #expect(session.receive(phrase, at: start, followUps: true, utterance: id) == .ignore)
        }
        #expect(session.receive("Mercury", at: start, followUps: true, utterance: id) == .armed)
        #expect(session.remaining(at: start) == nil)
        #expect(session.receive("new tab", at: start + .seconds(6), followUps: true, utterance: id) == .ignore)
    }
}
