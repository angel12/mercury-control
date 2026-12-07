import Testing
@testable import MercuryCore

@Suite struct HoldToTalkTrackerTests {
    @Test func holdThenRelease() {
        var t = HoldToTalkTracker()
        #expect(t.holdKey(isDown: true, at: 10) == .began)
        #expect(t.isHolding)
        #expect(t.holdKey(isDown: false, at: 11.2) == .ended)
        #expect(!t.isHolding)
    }

    @Test func acceptsExactMinimumAndRecoversAfterLostRelease() {
        var t = HoldToTalkTracker()
        #expect(t.holdKey(isDown: true, at: 0) == .began)
        #expect(t.holdKey(isDown: false, at: 0.3) == .ended)
        #expect(t.holdKey(isDown: true, at: 1) == .began)
        #expect(t.holdKey(isDown: true, at: 5) == .began)
        #expect(t.holdKey(isDown: false, at: 5.5) == .ended)
    }

    @Test func tapIsCancelled() {
        var t = HoldToTalkTracker()
        _ = t.holdKey(isDown: true, at: 10)
        #expect(t.holdKey(isDown: false, at: 10.1) == .cancelled)
    }

    @Test func typingAnOptionCharacterCancels() {
        var t = HoldToTalkTracker()
        _ = t.holdKey(isDown: true, at: 10)
        #expect(t.otherKeyPressed() == .cancelled)
        #expect(t.otherKeyPressed() == nil)            // only reported once
        #expect(t.holdKey(isDown: false, at: 12) == nil) // and the release says nothing more
        #expect(t.holdKey(isDown: true, at: 13) == .began) // next hold works normally
    }

    @Test func repeatedDownEventsDoNotRestart() {
        var t = HoldToTalkTracker()
        #expect(t.holdKey(isDown: true, at: 10) == .began)
        #expect(t.holdKey(isDown: true, at: 10.5) == nil)
        #expect(t.holdKey(isDown: false, at: 11) == .ended)
        #expect(t.holdKey(isDown: false, at: 11.1) == nil)
    }

    @Test func otherKeysWithoutHoldingAreIgnored() {
        var t = HoldToTalkTracker()
        #expect(t.otherKeyPressed() == nil)
    }
}
