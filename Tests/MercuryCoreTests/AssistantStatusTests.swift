import Testing
@testable import MercuryCore

@Suite struct AssistantStatusTests {
    @Test func fullCommandCycle() {
        var status = AssistantStatus.listening
        status = status.applying(.speechStarted)
        #expect(status == .hearing)
        status = status.applying(.speechEnded)
        #expect(status == .thinking)
        status = status.applying(.actionStarted)
        #expect(status == .acting)
        status = status.applying(.actionFinished)
        #expect(status == .listening)
    }

    @Test func thinkingCanFinishWithoutActing() {
        #expect(AssistantStatus.thinking.applying(.actionFinished) == .listening)
    }

    @Test func toggleMuteFromAnyStatus() {
        let all: [AssistantStatus] = [.listening, .hearing, .thinking, .acting, .error("x")]
        for status in all {
            #expect(status.applying(.toggleMute) == .muted)
        }
        #expect(AssistantStatus.muted.applying(.toggleMute) == .listening)
    }

    @Test func mutedIgnoresEverythingElse() {
        let events: [AssistantEvent] = [
            .speechStarted, .speechEnded, .actionStarted, .actionFinished, .failed("x"), .recovered,
        ]
        for event in events {
            #expect(AssistantStatus.muted.applying(event) == .muted)
        }
    }

    @Test func errorsRecoverOrRestartOnSpeech() {
        let error = AssistantStatus.listening.applying(.failed("no mic"))
        #expect(error == .error("no mic"))
        #expect(error.applying(.recovered) == .listening)
        #expect(error.applying(.speechStarted) == .hearing)
    }

    @Test func outOfOrderEventsAreIgnored() {
        #expect(AssistantStatus.listening.applying(.speechEnded) == .listening)
        #expect(AssistantStatus.listening.applying(.actionStarted) == .listening)
        #expect(AssistantStatus.hearing.applying(.actionFinished) == .hearing)
        #expect(AssistantStatus.thinking.applying(.speechStarted) == .hearing)
        #expect(AssistantStatus.acting.applying(.speechStarted) == .hearing)
    }

    @Test func borderOnlyWhileEngaged() {
        #expect(!AssistantStatus.muted.showsBorder)
        #expect(!AssistantStatus.listening.showsBorder)
        #expect(AssistantStatus.hearing.showsBorder)
        #expect(AssistantStatus.thinking.showsBorder)
        #expect(AssistantStatus.acting.showsBorder)
        #expect(!AssistantStatus.muted.showsMascot)
        #expect(AssistantStatus.listening.showsMascot)
    }
}
