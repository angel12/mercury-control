import AppKit
import ApplicationServices
import Carbon.HIToolbox
import Foundation
import MercuryCore

@MainActor
struct KeyboardDriver {
    var read: () async -> KeyboardFocus?
    var execute: (Command, KeyboardFocus) async throws -> String
}

/// Finding and focusing app windows. Scenarios without one never touch the real desktop.
@MainActor
struct WindowDriver {
    var running: () -> [String]
    var windows: () async -> [WindowDirectory.Window]
    var installed: () async -> [String]
    var focus: (WindowDirectory.Window, _ allowActivation: Bool) async throws -> Void

    static let live = Self(
        // Only apps the launcher can open: a background “Dock” must not become a near match like Clock.
        running: { NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }.compactMap(\.localizedName) },
        windows: { await WindowDirectory.all() },
        installed: { await ActionExecutor.installedApps().map(\.name) },
        focus: { try await WindowDirectory.focusSelected($0, allowActivation: $1) })
}

/// The on-screen command path uses the same routing and confirmation code in
/// desktop scenarios. Only observations, model scores and OS effects vary.
@MainActor
struct ClickDesktop {
    var trusted: () -> Bool
    var snapshot: () async -> ScreenSnapshot?
    var navigate: (String, String) async -> Void
    var press: (ScreenElement, AXHandle, Bool, ControlContext) async throws -> String
    var scoring: () -> (any TargetScorer, S1Service.Mode)?
    var confirmRiskyClicks: () -> Bool
    var context: (ScreenElement, AXHandle) async -> ControlContext? = ControlContext.read
    var now: () -> ContinuousClock.Instant = { .now }
    var waitUntil: (ContinuousClock.Instant) async throws -> Void = { try await Task.sleep(until: $0, clock: .continuous) }
    var calendar: (desktop: CalendarNavigation.Desktop, provider: any ModelProvider)?
    var invitee: InviteeField.Driver?
    var windows: WindowDriver?
    var keyboard: KeyboardDriver?
    var managedTargetAccess: () -> InputInterlock? = { LlamaServerRuntime.shared.targetAccess }
    var managedTargetProvider: () throws -> any ModelProvider = { try LlamaServerRuntime.shared.provider() }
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

/// Keep the control's meaning and the focused draft together for one action.
struct ControlContext: Sendable {
    let focus: KeyboardFocus
    var shortcut: Command?

    func matches(_ live: Self) -> Bool {
        shortcut == live.shortcut && focus.matches(live.focus)
    }

    static func read(_ target: ScreenElement, _ handle: AXHandle) async -> Self? {
        await Task.detached(priority: .userInitiated) { capture(target, handle) }.value
    }

    static func capture(_ target: ScreenElement, _ handle: AXHandle) -> Self? {
        guard let focus = KeyboardFocus.capture(), let owner = handle.window,
              CFEqual(owner, focus.window.element),
              ElementCollector.matchesControl(handle, target: target) else { return nil }
        var shortcut: Command?
        if target.role == "AXMenuItem" {
            let key: String? = Accessibility.attribute(handle.element, kAXMenuItemCmdCharAttribute)
            let modifiers: Int? = Accessibility.attribute(handle.element, kAXMenuItemCmdModifiersAttribute)
            let code: Int? = Accessibility.attribute(handle.element, kAXMenuItemCmdVirtualKeyAttribute)
            // AX omits Command from its modifiers when Command is required.
            switch (key?.lowercased(), modifiers, code) {
            case ("w", 0, _), (_, 0, kVK_ANSI_W): shortcut = .closeTab
            case ("\r", _, _), ("\u{3}", _, _), (_, _, kVK_Return), (_, _, kVK_ANSI_KeypadEnter): shortcut = .pressKey(.enter)
            case ("\u{7f}", _, _), ("\u{8}", _, _), (_, _, kVK_Delete): shortcut = .pressKey(.delete)
            default: break
            }
        }
        return Self(focus: focus, shortcut: shortcut)
    }
}
