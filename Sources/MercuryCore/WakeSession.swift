import Foundation

/// A wake phrase opens a fixed interval. Ordinary speech never extends it.
public struct WakeSession: Sendable {
    public enum Decision: Equatable, Sendable {
        case ignore, armed, dismissed, needsWakeWord, repeatWithWakeWord, command(String)
    }

    public enum Speaker: Sendable, Equatable {
        case unchecked, unavailable, unknown, overlapping, mismatch, match(utterance: UUID)
    }

    private enum Mode: Sendable {
        case closed, single(Range<ContinuousClock.Instant>), followUps(Range<ContinuousClock.Instant>)
    }
    private var mode: Mode = .closed
    public init() {}

    public mutating func close() { mode = .closed }

    public var deadline: ContinuousClock.Instant? {
        switch mode {
        case .closed: nil
        case .single(let range), .followUps(let range): range.upperBound
        }
    }

    public func remaining(at now: ContinuousClock.Instant) -> Int? {
        guard case let .followUps(range) = mode, range.contains(now) else { return nil }
        let time = now.duration(to: range.upperBound).components
        return Int(time.seconds) + (time.attoseconds > 0 ? 1 : 0)
    }

    public mutating func receive(_ text: String, at now: ContinuousClock.Instant, followUps: Bool,
                                 confirmation: Bool = false, draft: Bool = false,
                                 utterance: UUID, spokenAt: ContinuousClock.Instant? = nil, requireSpeaker: Bool = false,
                                 speaker: Speaker = .unchecked) -> Decision {
        // Speaker evidence restricts wake-free commands only. A fresh wake
        // phrase is always usable, including after a mismatch or profile loss.
        // Pending interactions have their own grammar and approval requirements.
        let allowWindow = followUps && !confirmation && !draft
        switch WakeWord.match(text) {
        case .alone:
            mode = .single(now..<(now + .seconds(6)))
            return .armed
        case .command(let body):
            mode = allowWindow ? .followUps(now..<(now + .seconds(10))) : .closed
            return .command(body)
        case .absent:
            break
        }

        guard let deadline, now < deadline else {
            close()
            return .ignore
        }
        let spoken = spokenAt ?? now
        // A stale verdict must not dismiss a newer session. The explicit
        // two-part wake + confirmation keeps its own rule in either mode.
        switch mode {
        case .closed: return .ignore
        case .single(let range), .followUps(let range):
            guard spoken <= now, range.contains(spoken) else { return .ignore }
        }
        guard confirmation || !requireSpeaker || speaker == .match(utterance: utterance) else {
            close()
            return .repeatWithWakeWord
        }
        switch mode {
        case .single:
            mode = allowWindow ? .followUps(now..<(now + .seconds(10))) : .closed
            return .command(text)
        case .followUps where allowWindow:
            let words = CommandParser.normalizedWords(text).joined(separator: " ")
            switch CommandParser.parse(text, plugins: []) {
            case .mute:
                close()
                return .command(text)
            case .cancel:
                close()
                return .dismissed
            case .startDictation, .dictate(_, thenStop: false):
                // A short follow-up must not enable indefinite ambient typing.
                close()
                return .needsWakeWord
            default: break
            }
            if words == "that's all" {
                close()
                return .dismissed
            }
            guard CommandParser.confirmationReply(text) == nil,
                  !WakeWord.draftSendReplies.contains(words), !WakeWord.resumeReplies.contains(words) else { return .ignore }
            return .command(text)
        default:
            close()
            return .ignore
        }
    }
}
