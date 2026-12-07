/// What the assistant is doing right now. Drives the overlay, mascot and menu status.
public enum AssistantStatus: Equatable, Sendable {
    /// Microphone ignored; nothing is shown on screen.
    case muted
    /// Always-on mode, waiting for speech.
    case listening
    /// Voice detector says someone is speaking.
    case hearing
    /// Speech ended; transcribing and choosing an action.
    case thinking
    /// Performing the chosen action.
    case acting
    /// Something went wrong; recovers back to listening.
    case error(String)

    public var title: String {
        switch self {
        case .muted: "Muted"
        case .listening: "Listening"
        case .hearing: "Hearing you…"
        case .thinking: "Thinking…"
        case .acting: "Acting"
        case .error(let message): "Error: \(message)"
        }
    }

    /// SF Symbol for the status shown in the menu.
    public var symbolName: String {
        switch self {
        case .muted: "mic.slash"
        case .listening: "waveform"
        case .hearing: "waveform.circle.fill"
        case .thinking: "ellipsis.circle"
        case .acting: "cursorarrow.click.2"
        case .error: "exclamationmark.triangle"
        }
    }

    /// Whether the glowing screen border is visible.
    public var showsBorder: Bool {
        switch self {
        case .hearing, .thinking, .acting: true
        case .muted, .listening, .error: false
        }
    }

    /// Whether the mascot is on screen at all.
    public var showsMascot: Bool { self != .muted }

    public var isMuted: Bool { self == .muted }
}

/// Inputs that move the assistant between statuses.
public enum AssistantEvent: Equatable, Sendable {
    case toggleMute
    case speechStarted
    case speechEnded
    case actionStarted
    case actionFinished
    case failed(String)
    case recovered
}

extension AssistantStatus {
    /// Pure transition function. Events that make no sense in the current status are ignored.
    public func applying(_ event: AssistantEvent) -> AssistantStatus {
        if event == .toggleMute {
            return self == .muted ? .listening : .muted
        }
        switch (self, event) {
        case (.muted, _):
            return .muted
        case (.listening, .speechStarted), (.error, .speechStarted), (.thinking, .speechStarted), (.acting, .speechStarted):
            return .hearing
        case (.hearing, .speechEnded):
            return .thinking
        case (.thinking, .actionStarted):
            return .acting
        case (.thinking, .actionFinished), (.acting, .actionFinished):
            return .listening
        case (_, .failed(let message)):
            return .error(message)
        case (.error, .recovered):
            return .listening
        default:
            return self
        }
    }
}
