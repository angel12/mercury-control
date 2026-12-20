import Foundation

/// How Mercury decides when you're talking to it.
public enum ListeningMode: String, CaseIterable, Sendable {
    /// Voice detection on an always-open microphone.
    case alwaysOn
    /// Only while the hold key (Right Option) is held.
    case holdToTalk
}

/// Turns Right-Option presses into push-to-talk events. A tap is ignored, and pressing any
/// other key while holding it cancels — Option is also how people type ©, é, ™…
public struct HoldToTalkTracker: Sendable {
    public enum Event: Equatable, Sendable {
        case began
        case ended
        /// Released too soon, or another key was pressed: discard what was heard.
        case cancelled
    }

    /// Shorter holds are taps, not speech.
    public var minimumHold: TimeInterval

    private var pressedAt: TimeInterval?
    private var interrupted = false

    public init(minimumHold: TimeInterval = 0.3) {
        self.minimumHold = minimumHold
    }

    public var isHolding: Bool { pressedAt != nil && !interrupted }

    /// Repeated downs within two seconds are treated as modifier noise. After a lost
    /// release, a fresh down outside that window starts a new utterance.
    /// The hold key's state changed (from a modifier-flags event).
    public mutating func holdKey(isDown: Bool, at time: TimeInterval) -> Event? {
        if isDown {
            if let pressedAt, time - pressedAt < 2 { return nil } // Ignore flags noise; recover from a missed release.
            pressedAt = time
            interrupted = false
            return .began
        }
        guard let start = pressedAt else { return nil }
        pressedAt = nil
        if interrupted { return nil } // already reported as cancelled
        return time - start < minimumHold ? .cancelled : .ended
    }

    /// Any other key went down.
    public mutating func otherKeyPressed() -> Event? {
        guard pressedAt != nil, !interrupted else { return nil }
        interrupted = true
        return .cancelled
    }
}

/// A recognition result belongs to the unmuted interval in which speech ended.
public struct ListeningSession {
    private var since = Date.distantPast
    private var captureBoundary: ContinuousClock.Instant?
    private var muted = false
    public init() {}
    public mutating func changedMute(to muted: Bool, at time: Date) {
        self.muted = muted
        invalidateEarlierSpeech(at: time)
    }
    /// Reject recognition that was already queued before an input policy
    /// change or before the question it would otherwise answer.
    public mutating func invalidateEarlierSpeech(at time: Date) {
        since = time
        captureBoundary = .now
    }
    public func accepts(endedAt: Date, capturedAt: ContinuousClock.Instant? = nil) -> Bool {
        if let capturedAt, let captureBoundary, capturedAt < captureBoundary { return false }
        return !muted && endedAt >= since
    }
}
