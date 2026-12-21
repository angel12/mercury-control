import AppKit
import MercuryCore

/// Only the requested view and Today can cross the model boundary. Never read
/// Calendar's event list, calendar names, or text field values.
struct CalendarToolbar: Sendable {
    enum ViewMode: String, CaseIterable, Sendable {
        case day = "Day", week = "Week", month = "Month"

        static func correction(_ phrase: String) -> Self? {
            allCases.first { phrase == "change to " + $0.rawValue.lowercased() + " view" }
        }

        var controls: [Control] { [.view(self), .today] }
    }

    enum Control: Hashable, Sendable {
        case view(ViewMode), today

        var label: String {
            switch self {
            case .view(let mode): mode.rawValue
            case .today: "Today"
            }
        }
    }
    struct Button: Sendable {
        let handle: AXHandle
        let container: AXHandle
        let role: String
        let frame: CGRect
        let selected: Bool
    }
    let mode: ViewMode
    let window: CuaDriver.Window
    let owner: AXHandle
    let buttons: [Control: Button]

    func sameWindow(as other: Self) -> Bool {
        window == other.window && CFEqual(owner.element, other.owner.element)
    }

    func matches(_ other: Self) -> Bool {
        mode == other.mode && sameWindow(as: other) && mode.controls.allSatisfy { key in
            guard let a = buttons[key], let b = other.buttons[key] else { return false }
            return a.role == b.role && a.frame == b.frame && a.selected == b.selected &&
                CFEqual(a.handle.element, b.handle.element) && CFEqual(a.container.element, b.container.element)
        }
    }

    static func read(expected: CuaDriver.Window?, mode: ViewMode) async throws -> Self {
        try Task.checkCancellation()
        guard AXIsProcessTrusted(), let app = NSWorkspace.shared.frontmostApplication,
              app.bundleIdentifier == "com.apple.iCal", app.bundleURL?.path == "/System/Applications/Calendar.app",
              let window = await ActionExecutor.driverWindow(at: nil), window.pid == app.processIdentifier,
              expected == nil || window == expected,
              let focused: AXUIElement = Accessibility.attribute(AXUIElementCreateApplication(window.pid), kAXFocusedWindowAttribute),
              await ActionExecutor.driverWindow(at: nil) == window else { throw AgentSession.Stop.stale }
        try Task.checkCancellation()
        let snapshot = try scan(window: window, focused: focused, mode: mode)
        guard await ActionExecutor.driverWindow(at: nil) == window else { throw AgentSession.Stop.stale }
        return snapshot
    }

    static func scan(window: CuaDriver.Window, focused: AXUIElement, mode: ViewMode) throws -> Self {
        guard let children: [AXUIElement] = Accessibility.attribute(focused, kAXChildrenAttribute),
              ElementCollector.frame(of: focused) == window.frame else { throw AgentSession.Stop.stale }

        // A failed read can hide another matching control. Only optional
        // labels and identifiers may be absent, never roles or child lists.
        func roleOf(_ node: AXUIElement) throws -> String {
            guard let role: String = Accessibility.attribute(node, kAXRoleAttribute), !role.isEmpty else {
                throw AgentSession.Stop.stale
            }
            return role
        }
        func descendants(_ node: AXUIElement) throws -> [AXUIElement] {
            guard let nodes: [AXUIElement] = Accessibility.attribute(node, kAXChildrenAttribute) else {
                throw AgentSession.Stop.stale
            }
            return nodes
        }
        func text(_ node: AXUIElement, _ name: String) throws -> String {
            var value: CFTypeRef?
            switch AXUIElementCopyAttributeValue(node, name as CFString, &value) {
            case .noValue, .attributeUnsupported: return ""
            case .success:
                guard let string = value as? String else { throw AgentSession.Stop.stale }
                return string.trimmingCharacters(in: .whitespacesAndNewlines)
            default: throw AgentSession.Stop.stale
            }
        }
        let toolbars = try children.filter { try roleOf($0) == "AXToolbar" }
        guard toolbars.count == 1, let toolbar = toolbars.first else { throw AgentSession.Stop.stale }
        var controls: [Control: Button] = [:]
        var budget = 128
        func visit(_ node: AXUIElement, depth: Int, navigationGroup: AXUIElement? = nil) throws {
            try Task.checkCancellation()
            budget -= 1
            guard depth <= 8, budget >= 0 else { throw AgentSession.Stop.stale }
            AXUIElementSetMessagingTimeout(node, 0.2)
            let role = try roleOf(node)
            if navigationGroup == nil, ["AXToolbar", "AXGroup", "AXRadioGroup", "AXSegmentedControl"].contains(role) {
                let children = try descendants(node)
                for child in children { try visit(child, depth: depth + 1) }
                return
            }
            guard ["AXRadioButton", "AXButton"].contains(role) else { return }
            if navigationGroup != nil {
                guard role == "AXButton", try text(node, kAXIdentifierAttribute) == "today-button" else { return }
            }
            let title = try text(node, kAXTitleAttribute)
            let label = title.isEmpty ? try text(node, kAXDescriptionAttribute) : title
            guard let key = mode.controls.first(where: { $0.label == label }),
                  navigationGroup == nil || key == .today else { return }
            guard controls[key] == nil, (Accessibility.attribute(node, kAXEnabledAttribute) as Bool?) == true,
                  let frame = ElementCollector.frame(of: node),
                  !frame.isEmpty, window.frame.contains(frame),
                  let owner: AXUIElement = Accessibility.attribute(node, kAXWindowAttribute), CFEqual(owner, focused) else { throw AgentSession.Stop.stale }
            let selected = key == .view(mode) && ((Accessibility.attribute(node, kAXSelectedAttribute) as Bool?) == true ||
                (Accessibility.attribute(node, kAXValueAttribute) as NSNumber?)?.boolValue == true)
            controls[key] = Button(handle: AXHandle(element: node, snapshotFrame: frame, window: owner),
                                   container: AXHandle(element: navigationGroup ?? toolbar), role: role, frame: frame, selected: selected)
        }
        try visit(toolbar, depth: 0)
        // Calendar also places Today alongside the grid. Only examine direct
        // buttons of the navigation group. Never descend into the grid.
        for split in children where try roleOf(split) == "AXSplitGroup" {
            let siblings = try descendants(split)
            for group in siblings where try roleOf(group) == "AXGroup" {
                let items = try descendants(group)
                for item in items { try visit(item, depth: 0, navigationGroup: group) }
            }
        }
        guard controls.count == mode.controls.count else {
            throw AgentSession.Stop.stale
        }
        return Self(mode: mode, window: window, owner: AXHandle(element: focused), buttons: controls)
    }
}

@MainActor @Observable
final class CalendarNavigation {
    typealias Control = CalendarToolbar.Control
    struct Desktop {
        var pauseTick: @MainActor () async throws -> ContinuousClock.Instant = {
            try await Task.sleep(for: .milliseconds(100))
            return .now
        }
        var open: (@MainActor (InputInterlock, ContinuousClock.Instant) async throws -> CuaDriver.Window)?
        var read: @Sendable (CuaDriver.Window?, CalendarToolbar.ViewMode) async throws -> CalendarToolbar
        var press: @Sendable (CalendarToolbar, Control, InputInterlock, ContinuousClock.Instant) async throws -> Void
    }

    private(set) var progress = "Checking Calendar controls…"
    let startedAt: ContinuousClock.Instant
    private(set) var mode: CalendarToolbar.ViewMode
    private(set) var sendingToday = false
    private let token: InputInterlock

    init(mode: CalendarToolbar.ViewMode = .month, token: InputInterlock = InputInterlock(checkConsole: true), start: ContinuousClock.Instant = .now) {
        self.mode = mode
        self.token = token
        startedAt = start
    }

    private(set) var paused = false
    private var transition: ContinuousClock.Instant?
    private var needsRefresh = false
    private var delivery: Task<Void, Error>?
    private var inference: Task<TargetProposal, Error>?

    func setPaused(_ value: Bool, spokenAt: ContinuousClock.Instant) {
        guard !token.stopped, paused != value, spokenAt >= startedAt else { return }
        if let transition, spokenAt <= transition { return }
        transition = spokenAt
        paused = value
        if value {
            needsRefresh = true
            inference?.cancel()
            delivery?.cancel()
        }
        progress = value ? "Calendar navigation paused." : "Rechecking Calendar controls…"
    }

    func changeView(_ requested: CalendarToolbar.ViewMode, spokenAt: ContinuousClock.Instant) {
        guard !token.stopped, !sendingToday, spokenAt >= startedAt else { return }
        if let transition, spokenAt <= transition { return }
        guard requested != mode else { return }
        transition = spokenAt
        mode = requested
        needsRefresh = true
        inference?.cancel()
        delivery?.cancel()
        progress = paused ? "Calendar navigation paused." : "Checking Calendar controls…"
    }

    private var monitors: [Any] = []
    private(set) var worker: Task<Void, Never>?
    private var timer: Task<Void, Never>?
    private var finish: ((String, Bool) -> Void)?

    func stop(_ message: String = "Calendar navigation stopped.", success: Bool = false) {
        token.interrupt()
        for monitor in monitors { NSEvent.removeMonitor(monitor) }
        monitors.removeAll()
        inference?.cancel()
        delivery?.cancel()
        worker?.cancel()
        timer?.cancel()
        let completion = finish
        finish = nil
        completion?(message, success)
    }

    private struct ActivationFailed: Error {}

    func start(provider: any ModelProvider, initialToken: InputInterlock, openCalendar: Bool,
               fixture: Desktop?,
               completion: @escaping (String, Bool) -> Void) {
        guard worker == nil else { return }
        finish = completion
        let deadline = startedAt + .seconds(90)
        timer = Task { [weak self] in
            do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            self?.stop("Calendar navigation timed out.")
        }
        if fixture == nil {
            do {
                monitors = try token.installCalendarMonitors { [weak self] in
                    Task { @MainActor in self?.stop() }
                }
            } catch ActionExecutor.Failure.needsAccessibility {
                stop("Allow Mercury Control in System Settings → Privacy & Security → Accessibility.")
                return
            } catch {
                stop("Couldn’t monitor input. Calendar navigation stopped.")
                return
            }
        }
        let desktop = fixture ?? Desktop(
            open: ActionExecutor.openCalendar,
            read: CalendarToolbar.read,
            press: ActionExecutor.pressCalendar
        )
        worker = Task { [weak self] in
            guard let self, !Task.isCancelled else { return }
            do {
                try initialToken.check()
                try await navigate(provider: provider, desktop: desktop, openCalendar: openCalendar) {
                    self.progress = $0
                }
                stop("Calendar accepted the navigation commands.", success: true)
            } catch is ActivationFailed {
                stop("Couldn’t bring Apple Calendar forward. Open it and try again.")
            } catch AgentSession.Stop.stalled {
                stop("Stopped. The model couldn’t identify the requested Calendar control.")
            } catch AgentSession.Stop.stepLimit {
                stop("Calendar navigation reached the step limit.")
            } catch AgentSession.Stop.expired {
                stop("Calendar navigation timed out.")
            } catch {
                stop("Stopped. Check Calendar’s \(mode.rawValue) and Today controls.")
            }
        }
    }

    func navigate(provider: any ModelProvider, desktop: Desktop, openCalendar: Bool = false,
                  progress: (String) -> Void) async throws {
        guard provider.locality == .managedLocal else { throw AgentSession.Stop.failed }
        var session = AgentSession(start: startedAt)
        try await waitUntilResumed(desktop, session: &session)
        var launched: CuaDriver.Window?
        if openCalendar {
            guard let open = desktop.open else { throw AgentSession.Stop.failed }
            progress("Opening Apple Calendar…")
            // Activation may finish after a pause or stop. Do not scan the
            // resulting toolbar until the same task is allowed to continue.
            do { launched = try await open(token, session.deadline) }
            catch {
                try Task.checkCancellation()
                try token.check()
                try session.check(at: .now)
                throw ActivationFailed()
            }
            try await waitUntilResumed(desktop, session: &session)
        }
        let initialMode = mode
        let initial = try await desktop.read(launched, initialMode)
        guard initial.mode == initialMode, launched == nil || initial.window == launched else {
            throw AgentSession.Stop.stale
        }
        var current = initial
        while true {
            try await waitUntilResumed(desktop, session: &session)
            let revision = transition
            let requested = mode
            if needsRefresh {
                let resumed = try await desktop.read(initial.window, requested)
                guard initial.sameWindow(as: resumed), resumed.mode == requested else {
                    throw AgentSession.Stop.stale
                }
                guard revision == transition else { continue }
                // A paused, unchanged goal must still have the same controls.
                // A new view gets its own controls in the original window.
                if current.mode == requested, !current.matches(resumed) { throw AgentSession.Stop.stale }
                current = resumed
                needsRefresh = false
                session.correct()
            }
            guard current.mode == requested, let view = current.buttons[.view(requested)],
                  current.buttons[.today] != nil else { throw AgentSession.Stop.stale }
            let action: Control = view.selected ? .today : .view(requested)
            guard let fresh = try await confirmChoice(action, current: current, session: &session,
                                                       provider: provider, desktop: desktop, progress: progress) else { continue }
            try Task.checkCancellation()
            try token.check()
            try session.check(at: .now)
            guard revision == transition else { continue }
            sendingToday = action == .today
            let press = Task { [token, deadline = session.deadline] in
                try token.check()
                if Task.isCancelled { throw ActionExecutor.CalendarPressSkipped() }
                try await desktop.press(fresh, action, token, deadline)
            }
            delivery = press
            let outcome = await withTaskCancellationHandler { await press.result } onCancel: { press.cancel() }
            delivery = nil
            // Only confirmed non-delivery allows replanning after interruption.
            do { try outcome.get() }
            catch is ActionExecutor.CalendarPressSkipped {
                try token.check()
                try Task.checkCancellation()
                guard revision != transition else { throw CancellationError() }
                sendingToday = false
                continue
            }
            // Verify the press that actually went out, even if the goal changed.
            let settleBy = min(session.deadline, ContinuousClock.now + .seconds(1))
            repeat {
                try await Task.sleep(for: .milliseconds(100))
                try token.check()
                try session.check(at: .now)
                current = try await desktop.read(initial.window, requested)
                guard current.mode == requested, initial.sameWindow(as: current) else { throw AgentSession.Stop.stale }
                if current.buttons[.view(requested)]?.selected == true { break }
                guard ContinuousClock.now < settleBy else { throw AgentSession.Stop.stale }
            } while true
            if action == .today { break }
        }
        try token.check()
        try session.check(at: .now)
    }

    private func waitUntilResumed(_ desktop: Desktop, session: inout AgentSession) async throws {
        while paused {
            try token.check()
            let now = try await desktop.pauseTick()
            try session.check(at: now)
        }
        try Task.checkCancellation()
        try token.check()
        try session.check(at: .now)
    }

    private func confirmChoice(_ action: Control, current: CalendarToolbar, session: inout AgentSession,
                               provider: any ModelProvider, desktop: Desktop,
                               progress: (String) -> Void) async throws -> CalendarToolbar? {
        let revision = transition
        try Task.checkCancellation()
        try token.check()
        let observation = try session.observe(goal: "Press " + action.label, app: "Calendar",
                                               buttons: current.mode.controls.map(\.label), at: .now)
        progress("Step \(session.steps) of \(AgentSession.stepLimit) · Choosing “\(action.label)”…")
        try token.check()
        let task = Task { [token] in
            try await TargetProposal.ask(provider, request: observation.request) { !token.stopped }
        }
        inference = task
        let result = await withTaskCancellationHandler { await task.result } onCancel: { task.cancel() }
        inference = nil
        try Task.checkCancellation()
        try token.check()
        guard revision == transition else { return nil }
        // Only malformed replies can be retried. A refusal, a conflicting
        // choice, or a transport failure ends navigation before any press.
        let proposal: TargetProposal?
        do { proposal = try result.get() }
        catch TargetProposal.Failure.invalid { proposal = nil }
        let choice = try session.consume(proposal, from: observation, at: .now)
        if let choice {
            guard current.mode.controls[choice] == action else { throw AgentSession.Stop.stalled }
        } else {
            guard proposal == nil else { throw AgentSession.Stop.stalled }
            progress("Invalid model reply. Rechecking Calendar controls…")
        }
        let fresh = try await desktop.read(current.window, current.mode)
        guard revision == transition else { return nil }
        guard current.matches(fresh) else { throw AgentSession.Stop.stale }
        // Returning nil makes the loop issue new IDs without resetting the
        // session failure counter. The toolbar must match even for this retry.
        return choice == nil ? nil : fresh
    }
}
