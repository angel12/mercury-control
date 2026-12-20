import Foundation
import MercuryCore

/// Fixed fixtures, independent of microphone, screen permissions and live commands.
enum ModelComparison {
    struct Scene {
        let goal: String
        let labels: [String]
        let expected: TargetProposal
        init(_ goal: String, _ labels: [String], _ expected: TargetProposal) {
            self.goal = goal
            self.labels = labels
            self.expected = expected
        }
        var elements: [ScreenElement] {
            labels.enumerated().map { i, label in
                ScreenElement(id: i + 1, role: "AXButton", label: label,
                              frame: CGRect(x: 0, y: i * 70, width: 210, height: 35))
            }
        }
    }
    static let window = CGRect(x: 0, y: 0, width: 640, height: 480)
    static let scenes = [
        Scene("click Profile", ["Profile", "Settings"], .target(1)),
        Scene("click Project", ["Project Alpha", "Project Bravo"], .abstain),
        Scene("click the billing invoice", ["Billing address", "Billing invoices"], .target(2)),
        Scene("click blue settings", ["Settings red", "Settings blue"], .target(2)),
        Scene("click green calendar", ["Calendar green", "Calendar orange"], .target(1)),
        Scene("click the green project", ["Project red", "Project blue"], .abstain),
        Scene("click small report", ["Report large", "Report small"], .target(2)),
        Scene("click the monthly plan", ["Plan annual", "Plan monthly"], .target(2))
    ]

    struct Report: Sendable {
        let matcher: ComparisonScore
        let s1: ComparisonScore
        let configured: ComparisonScore

        var summary: String {
            ["Matcher — " + matcher.summary, "S1 — " + s1.summary,
             "Configured model — " + configured.summary].joined(separator: "\n")
        }
    }

    static func run(provider: any ModelProvider, scorer: (any TargetScorer)?) async throws -> Report {
        var scores = [ComparisonScore](repeating: .init(), count: 3)
        for scene in scenes {
            let start = ContinuousClock.now
            let screen = scene.elements
            let candidates = ElementResolver.resolve(scene.goal, in: screen, window: window)
            let verdict = Arbiter.judge(candidates)
            let matcher: TargetProposal = candidates.first.map { .target($0.element.id) } ?? .abstain
            let elapsed = milliseconds(start)
            scores[0].record(matcher, expected: scene.expected, ms: elapsed)
            for index in 1...2 where index == 2 || scorer != nil {
                try Task.checkCancellation()
                guard case .ambiguous(let options) = verdict else {
                    scores[index].record(matcher, expected: scene.expected, ms: elapsed)
                    continue
                }
                let modelStart = ContinuousClock.now
                let request = Arbiter.request(goal: scene.goal, app: "Fixture", contenders: options, screen: screen)
                do {
                    let answer: TargetProposal
                    if index == 1, let scorer {
                        let result = try await scorer.choose(request, timeout: 3)
                        switch Arbiter.choice(from: result.probabilities) {
                        case .abstain: answer = .abstain
                        case .unsure: answer = matcher
                        case .element(let id, _):
                            guard options.contains(where: { $0.element.id == id }) else { throw TargetProposal.Failure.invalid }
                            answer = .target(id)
                        }
                    } else {
                        answer = try await TargetProposal.ask(provider, request: request, current: { true })
                    }
                    scores[index].record(answer, expected: scene.expected, ms: elapsed + milliseconds(modelStart))
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    try Task.checkCancellation()
                    let timedOut = (error as? ModelError) == .timeout || (error as? URLError)?.code == .timedOut
                    scores[index].record(nil, expected: scene.expected, ms: elapsed + milliseconds(modelStart), timeout: timedOut)
                }
            }
        }
        try Task.checkCancellation()
        return Report(matcher: scores[0], s1: scores[1], configured: scores[2])
    }

    private static func milliseconds(_ start: ContinuousClock.Instant) -> Double {
        let duration = start.duration(to: .now).components
        return Double(duration.seconds) * 1000 + Double(duration.attoseconds) / 1e15
    }
}
