import MercuryCore
import SwiftUI

/// The only effects available here are transitions of a fictional Calendar.
/// No AX handles, screen capture, calendar access or real input sink.
@MainActor @Observable
final class CalendarSimulation {
    enum LunchTime: String, CaseIterable {
        case afternoon = "1 PM", noon = "noon"

        init?(phrase: String) {
            switch phrase {
            case "noon", "12 pm", "12 p m", "12pm", "12 00 pm", "12 00 p m": self = .noon
            case "one pm", "one p m", "1 pm", "1 p m", "1pm", "1 00 pm", "1 00 p m": self = .afternoon
            default: return nil
            }
        }

        static func requested(in phrase: String) -> Self? {
            let start = "task simulate lunch with sam"
            if phrase == start { return .noon }
            let prefix = start + " tomorrow at "
            guard phrase.hasPrefix(prefix) else { return nil }
            return Self(phrase: String(phrase.dropFirst(prefix.count)))
        }

        var label: String { "Lunch tomorrow at " + rawValue }
    }

    private(set) var time: LunchTime

    enum Stage: Equatable {
        case desktop, calendar, composer(String?), changeTime(String), recipient, review(String), approval(String), finished(String)
    }
    nonisolated static let names = ["Sam Lee", "Sam Patel"]
    private(set) var stage = Stage.desktop {
        didSet {
            // A correction can span review and approval of the same draft.
            // Approval itself always requires speech after the new prompt.
            if case .review = oldValue, case .approval = stage {
                reviewStart = stageSince
            } else {
                reviewStart = nil
            }
            stageSince = now()
        }
    }
    private var reviewStart: ContinuousClock.Instant?
    var correctionSince: ContinuousClock.Instant { reviewStart ?? stageSince }
    let startedAt: ContinuousClock.Instant
    private(set) var stageSince: ContinuousClock.Instant
    private(set) var paused = false
    var onFinish: ((String) -> Void)?
    private(set) var progress: [String] = []
    private(set) var session: AgentSession
    private let now: () -> ContinuousClock.Instant
    private(set) var worker: Task<Void, Never>?
    private let sleepUntil: @MainActor (ContinuousClock.Instant) async throws -> Void
    private var timer: Task<Void, Never>?
    private var provider: (any ModelProvider)?
    private(set) var generation = UUID()

    init(time: LunchTime = .noon, now: @escaping () -> ContinuousClock.Instant = { .now },
         sleepUntil: @escaping @MainActor (ContinuousClock.Instant) async throws -> Void = {
             try await Task.sleep(until: $0, clock: .continuous)
         }) {
        self.time = time
        self.sleepUntil = sleepUntil
        self.now = now
        let start = now()
        startedAt = start
        stageSince = start
        session = AgentSession(start: start)
    }

    var voicePrompt: String {
        if paused { return "Paused. Say “resume task” to continue." }
        switch stage {
        case .desktop: return "Opening fictional Calendar…"
        case .calendar: return "Creating a fictional event…"
        case .composer: return "Scheduling lunch tomorrow at \(time.rawValue)…"
        case .changeTime(let name): return "Lunch with \(name) tomorrow. Say “noon” or “one PM”."
        case .recipient: return "Which Sam? Say “Sam Lee” or “Sam Patel”."
        case .review(let name): return "Checking the simulated invitation to \(name)…"
        case .approval(let name): return "\(time.label) with \(name)? Say “approve simulation”, “decline”, “change time” or “change recipient”."
        case .finished(let message): return message
        }
    }

    var active: Bool {
        if case .finished = stage { return false }
        return true
    }

    func start(_ provider: any ModelProvider) {
        start { provider }
    }

    func start(makeProvider: @escaping @MainActor () async throws -> any ModelProvider) {
        guard current(), worker == nil else { return }
        let deadline = session.deadline
        timer = Task { [weak self, sleepUntil] in
            do { try await sleepUntil(deadline) } catch { return }
            guard !Task.isCancelled else { return }
            self?.expire()
        }
        worker = Task { [weak self] in
            guard !Task.isCancelled, self?.current() == true else { return }
            do {
                let resolved = try await makeProvider()
                guard let self, current(), !Task.isCancelled else { return }
                provider = resolved
                if !paused { advance() }
            } catch {
                guard let self, current() else { return }
                stop((error as? ModelError)?.rawValue ?? "Model unavailable.", reason: .failed)
            }
        }
    }

    func stop(_ message: String = "Simulation stopped.", reason: AgentSession.Stop = .cancelled) {
        guard active else { return }
        generation = UUID()
        session.stop(reason)
        stage = .finished(message)
        timer?.cancel()
        worker?.cancel()
        provider = nil
        onFinish?(message)
        onFinish = nil
    }

    private func expire() {
        stop("Simulation timed out.", reason: .expired)
    }

    private func current() -> Bool {
        guard active else { return false }
        guard now() < session.deadline else { expire(); return false }
        return true
    }

    // A pause retires the proposal, but keeps the original clock and step count.
    func pause() {
        guard current(), !paused else { return }
        paused = true
        generation = UUID()
        if provider != nil { worker?.cancel() }
        session.correct()
        if case .approval(let name) = stage { stage = .review(name) }
        stageSince = now()
    }

    func resume() {
        guard current(), paused else { return }
        paused = false
        stageSince = now()
        advance()
    }

    func choose(_ name: String) {
        guard current(), !paused, stage == .recipient, Self.names.contains(name) else { return }
        progress.append("Selected " + name)
        stage = .review(name)
        advance()
    }

    func changeRecipient() { correct { _ in .recipient } }
    func changeTime() { correct { .changeTime($0) } }

    private func correct(_ destination: (String) -> Stage) {
        guard current(), !paused else { return }
        let recipient: String
        switch stage {
        case .review(let name), .approval(let name): recipient = name
        default: return
        }
        generation = UUID()
        worker?.cancel()
        session.correct()
        stage = destination(recipient)
    }

    func chooseTime(_ choice: LunchTime) {
        guard current(), !paused, case .changeTime(let name) = stage else { return }
        time = choice
        stage = .composer(name)
        advance()
    }

    func answer(_ approved: Bool, id: UUID) {
        guard current(), !paused, generation == id, case .approval(let recipient) = stage else { return }
        stop(approved ? "Simulated invitation to \(recipient). Nothing was sent." : "Invitation declined.",
             reason: approved ? .completed : .declined)
    }

    private func finish(_ error: Error) {
        let reason = error as? AgentSession.Stop ?? .failed
        switch reason {
        case .expired: expire()
        case .stale: stop("The simulated screen changed.", reason: reason)
        case .stepLimit: stop("Simulation step limit reached.", reason: reason)
        default: stop("Stopped without progress.", reason: reason)
        }
    }

    private func advance() {
        guard current(), let provider else { return }
        let goal: String, buttons: [String], expected: Int, next: Stage
        switch stage {
        case .desktop:
            (goal, buttons, expected, next) = ("Open Calendar", ["Mail", "Calendar"], 1, .calendar)
        case .calendar:
            (goal, buttons, expected, next) = ("Create a new event", ["New event", "Search"], 0, .composer(nil))
        case .composer(let recipient):
            goal = "Schedule lunch tomorrow at " + time.rawValue
            buttons = LunchTime.allCases.map(\.label)
            expected = LunchTime.allCases.firstIndex(of: time)!
            next = recipient.map(Stage.review) ?? .recipient
        case .review(let name):
            let invitation = "Invite " + name + " to lunch tomorrow at " + time.rawValue
            (goal, buttons, expected, next) = (invitation, [invitation, "Discard draft"], 0, .approval(name))
        default: return
        }
        let observation: AgentSession.Observation
        do {
            observation = try session.observe(goal: goal, app: "Fictional Calendar", buttons: buttons, at: now())
        } catch { finish(error); return }
        let token = UUID()
        generation = token
        worker = Task { [weak self] in
            let proposal: TargetProposal?
            do {
                proposal = try await TargetProposal.ask(provider, request: observation.request, current: { !Task.isCancelled })
            } catch is TargetProposal.Failure {
                proposal = nil
            } catch {
                guard let self, generation == token, current() else { return }
                stop((error as? ModelError)?.rawValue ?? "Model request interrupted.", reason: .failed)
                return
            }
            guard let self, generation == token, current(), !Task.isCancelled else { return }
            do {
                guard let index = try session.consume(proposal, from: observation, at: now()) else {
                    progress.append("No valid target. Observing again.")
                    advance()
                    return
                }
                let label = buttons[index]
                if index != expected { progress.append("No progress after choosing " + label) }
                else if case .approval(let name) = next { progress.append("Proposed inviting " + name) }
                else { progress.append(label) }
                // A wrong choice leaves this fixture unchanged. Observe it
                // again so a repeated action trips the no-progress guard.
                if index == expected { stage = next }
                advance()
            } catch { finish(error) }
        }
    }
}

struct CalendarSimulationView: View {
    let makeProvider: @MainActor () async throws -> any ModelProvider
    @State private var run = CalendarSimulation()
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Calendar simulation").font(.headline)
            Text("\(run.time.label) with Sam. All events and contacts are fictional.")
            ScrollView {
                VStack(alignment: .leading) {
                    ForEach(run.progress.indices, id: \.self) { index in
                        Text("\(index + 1). \(run.progress[index])")
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }.frame(height: 150).defaultScrollAnchor(.bottom)
            switch run.stage {
            case .recipient:
                Text("Which Sam?")
                HStack {
                    ForEach(CalendarSimulation.names, id: \.self) { name in
                        Button(name) { run.choose(name) }
                    }
                }
            case .changeTime(let name):
                Text("When should lunch with \(name) start tomorrow?")
                HStack {
                    ForEach(CalendarSimulation.LunchTime.allCases, id: \.self) { time in
                        Button(time.rawValue) { run.chooseTime(time) }
                    }
                }
            case .approval(let name):
                let id = run.generation
                Text("Simulate inviting \(name) to lunch tomorrow at \(run.time.rawValue)?")
                HStack {
                    Button("Approve simulation") { run.answer(true, id: id) }
                    Button("Decline") { run.answer(false, id: id) }
                }
                HStack {
                    Button("Change time") { run.changeTime() }
                    Button("Change recipient") { run.changeRecipient() }
                }
            case .finished(let message): Text(message)
            default: ProgressView("Choosing the next control…")
            }
            Button(run.active ? "Stop" : "Close") {
                if run.active { run.stop() } else { dismiss() }
            }.keyboardShortcut(.cancelAction)
        }
        .padding(24).frame(width: 490, alignment: .leading)
        .onAppear { run.start(makeProvider: makeProvider) }
        .onDisappear { run.stop() }
    }
}
