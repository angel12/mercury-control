import ApplicationServices
import Foundation
import MercuryCore

/// The on-screen command path uses the same routing and confirmation code in
/// desktop scenarios. Only observations, model scores and OS effects vary.
@MainActor
struct ClickDesktop {
    var trusted: () -> Bool
    var snapshot: () async -> ScreenSnapshot?
    var navigate: (String, String) async -> Void
    var press: (ScreenElement, AXHandle?, Bool) async throws -> String
    var scoring: () -> (any TargetScorer, S1Service.Mode)?
    var confirmRiskyClicks: () -> Bool
    var now: () -> ContinuousClock.Instant = { .now }
    var waitUntil: (ContinuousClock.Instant) async throws -> Void = { try await Task.sleep(until: $0, clock: .continuous) }
    var calendar: (desktop: CalendarNavigation.Desktop, provider: any ModelProvider)?
    var invitee: InviteeField.Driver?
    var preview: Duration = .milliseconds(150)

    /// AX can reuse a button in place. A previous approval only applies to
    /// the same control in the same window with the same label and role.
    func stillMatches(_ target: ScreenElement, handle: AXHandle?) async -> Bool {
        guard let handle, let window = handle.window, let current = await snapshot() else { return false }
        return current.elements.contains { candidate in
            guard candidate.role == target.role, candidate.label == target.label,
                  let live = current.handles[candidate.id], let owner = live.window else { return false }
            return CFEqual(window, owner) && CFEqual(handle.element, live.element)
        }
    }
}
