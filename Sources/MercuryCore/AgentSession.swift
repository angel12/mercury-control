import Foundation

/// Bounds a single task. Each observation has its own target IDs. A proposal
/// never carries permission to dispatch input or approve an effect.
public struct AgentSession: Sendable {
    public enum Stop: Error, Equatable, Sendable {
        case expired, stepLimit, stalled, stale, cancelled, completed, declined, failed
    }

    public struct Observation: Sendable {
        fileprivate let revision: UUID
        public let request: Arbiter.Request
    }

    public static let stepLimit = 12
    public let deadline: ContinuousClock.Instant
    public private(set) var steps = 0
    public private(set) var stopped: Stop?
    private var revision: UUID?
    private var failures = 0
    private var previous: (String, String)?

    public init(start: ContinuousClock.Instant) {
        deadline = start + .seconds(90)
    }

    public mutating func stop(_ reason: Stop = .cancelled) {
        revision = nil
        if stopped == nil { stopped = reason }
    }

    /// A local correction changes the context even when the user reselects
    /// the same contact. Keep the original deadline and step budget.
    public mutating func correct() {
        revision = nil
        previous = nil
        failures = 0
    }

    public mutating func check(at now: ContinuousClock.Instant) throws {
        if now >= deadline { stop(.expired) }
        if let stopped { throw stopped }
    }

    public mutating func observe(goal: String, app: String, buttons: [String],
                                 at now: ContinuousClock.Instant) throws -> Observation {
        try check(at: now)
        guard steps < Self.stepLimit else { stop(.stepLimit); throw Stop.stepLimit }
        guard (1...Arbiter.maxOptions).contains(buttons.count) else { stop(.stale); throw Stop.stale }
        steps += 1
        let id = UUID()
        revision = id
        let options = buttons.enumerated().map {
            Arbiter.Option(id: String(steps * 10 + $0.offset), role: "AXButton", label: $0.element, action: "click")
        } + [Arbiter.Option(id: Arbiter.abstainID, role: "Decision", label: "None of these", action: "skip")]
        let tree = buttons.map { "AXButton " + $0 }.joined(separator: "\n")
        return Observation(revision: id, request: .init(goal: goal, app: app, axTree: tree, options: options))
    }

    /// A well-formed choice that misses the required control also counts
    /// towards the two-failure limit. Never return it for delivery.
    public mutating func consume(_ proposal: TargetProposal?, from observation: Observation,
                                 expectedIndex: Int? = nil, at now: ContinuousClock.Instant) throws -> Int? {
        try check(at: now)
        guard observation.revision == revision else { throw Stop.stale }
        revision = nil
        let request = observation.request
        guard case .target(let id) = proposal,
              let index = request.options.dropLast().firstIndex(where: { $0.id == String(id) }),
              expectedIndex == nil || index == expectedIndex else {
            failures += 1
            if failures >= 2 { stop(.stalled); throw Stop.stalled }
            return nil
        }
        let label = request.options[index].label
        if let previous, previous == (request.axTree, label) {
            stop(.stalled)
            throw Stop.stalled
        }
        previous = (request.axTree, label)
        failures = 0
        return index
    }
}
