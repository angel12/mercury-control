import AppKit
import ApplicationServices
import Carbon.HIToolbox
import MercuryCore
import MercuryMCPKit

/// Turns fixed `Command`s into synthetic input. Posting events requires Accessibility.
@MainActor
struct ActionExecutor {
    enum Failure: LocalizedError {
        case interrupted
        case needsAccessibility
        case noSuchApp(String)
        case noTabs
        case noSuchTab(String)
        case targetChanged
        case pressFailed(AXError)
        case windowAction(AXError)
        case focusLost
        case notHandled

        var errorDescription: String? {
            switch self {
            case .interrupted: "Input interrupted — review any partial text before continuing"
            case .needsAccessibility: "Needs Accessibility permission"
            case .noSuchApp(let name): "No app called “\(name)”"
            case .noTabs: "No tabs in this window"
            case .noSuchTab(let name): "No tab called “\(name)”"
            case .targetChanged: "The control moved or disappeared"
            case .pressFailed(let error): "Accessibility press failed (\(error.rawValue))"
            case .windowAction(let error): "Window action failed (Accessibility error \(error.rawValue))"
            case .focusLost: "The original window or input is no longer focused"
            case .notHandled: "Not a command I know yet"
            }
        }
    }

    // Detached AX workers and dispatch queues must copy this before leaving the task.
    @TaskLocal nonisolated static var approvalDeadline: ContinuousClock.Instant?

    nonisolated static func current(_ deadline: ContinuousClock.Instant?) -> Bool {
        deadline.map { ContinuousClock.now < $0 } ?? true
    }

    static func checkInput() throws {
        try Task.checkCancellation()
        try InputInterlock.current?.check()
    }

    /// Performs the command and returns a short description of what was done.
    func execute(_ command: Command, gaze: GazePoint? = nil, verifiedTarget: KeyboardFocus? = nil) async throws -> String {
        try Self.checkInput()
        if case .switchToApp(let name) = command {
            return try await switchToApp(named: name)
        }
        guard AXIsProcessTrusted() else { throw Failure.needsAccessibility }

        switch command {
        case .pressKey(.enter), .pressKey(.delete), .pressKey(.space), .closeTab, .closeWindow:
            guard let verifiedTarget, let actual = await KeyboardFocus.read(), actual.matches(verifiedTarget, for: command) else {
                throw Failure.focusLost
            }

        default: break
        }
        switch command {
        case .scroll(let direction, let amount):
            if UserDefaults.standard.bool(forKey: CuaDriver.preference) {
                let point = gaze?.point
                guard let window = await Self.driverWindow(at: point) else { throw CuaDriver.Failure.stale }
                return try await CuaDriver().scroll(direction, amount: amount, window: window, point: point) {
                    guard UserDefaults.standard.bool(forKey: CuaDriver.preference) else { return false }
                    return await Self.driverWindow(at: point) == window
                }
            }
            await scroll(direction, amount, at: gaze?.point)
            try Self.checkInput()
            return gaze == nil ? "Scrolled \(direction)" : "Scrolled \(direction) where you're looking"
        case .scrollToTop:
            try key(kVK_UpArrow, .maskCommand)
            return "Scrolled to top"
        case .scrollToBottom:
            try key(kVK_DownArrow, .maskCommand)
            return "Scrolled to bottom"
        case .goBack:
            try key(kVK_ANSI_LeftBracket, .maskCommand)
            return "Went back"
        case .goForward:
            try key(kVK_ANSI_RightBracket, .maskCommand)
            return "Went forward"
        case .closeTab:
            try key(kVK_ANSI_W, .maskCommand, pid: verifiedTarget?.pid)
            return "Closed tab"
        case .newTab:
            try key(kVK_ANSI_T, .maskCommand)
            return "Opened a new tab"
        case .nextTab:
            try key(kVK_Tab, .maskControl)
            return "Next tab"
        case .previousTab:
            try key(kVK_Tab, [.maskControl, .maskShift])
            return "Previous tab"
        case .reload:
            try key(kVK_ANSI_R, .maskCommand)
            return "Reloaded"
        case .undo:
            try key(kVK_ANSI_Z, .maskCommand)
            return "Undone"
        case .nextAppWindow:
            try key(kVK_ANSI_Grave, .maskCommand)
            return "Next window"
        case .closeWindow, .minimizeWindow:
            let close = command == .closeWindow
            let token = InputInterlock.current
            let deadline = Self.approvalDeadline
            let result = await Task.detached {
                guard let window = Self.focusedWindow() else { return close ? AXError.invalidUIElement : AXError.attributeUnsupported }
                if close {
                    guard let verifiedTarget, CFEqual(window, verifiedTarget.window.element),
                          verifiedTarget.stillFocused() else { return .invalidUIElement }
                    guard let button: AXUIElement = Accessibility.attribute(window, kAXCloseButtonAttribute) else { return .attributeUnsupported }
                    guard token?.stopped != true, Self.current(deadline) else { return .cannotComplete }
                    return AXUIElementPerformAction(button, kAXPressAction as CFString)
                }
                guard token?.stopped != true else { return .cannotComplete }
                return AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, kCFBooleanTrue)
            }.value
            try Self.checkInput()
            switch result {
            case .success: break
            case .actionUnsupported, .attributeUnsupported, .notImplemented:
                if close {
                    guard let verifiedTarget, let live = await KeyboardFocus.read(), verifiedTarget.matches(live) else { throw Failure.focusLost }
                }
                try key(close ? kVK_ANSI_W : kVK_ANSI_M, .maskCommand, pid: verifiedTarget?.pid)
            default: throw Failure.windowAction(result)
            }
            return close ? "Closed window" : "Minimised window"
        case .selectTab(let position):
            return try await selectTab(at: position)
        case .switchToTab(let name):
            return try await switchToTab(named: name)
        case .openURL(let url):
            // Cmd-L can leave focus in an unrelated composer. Never send
            // keystrokes or Return to open a web address.
            guard let destination = Self.webAddress(url), NSWorkspace.shared.open(destination) else {
                throw Failure.notHandled
            }
            return "Opened \(url)"
        case .type(let text, let pressEnter):
            // Submit is a separate, freshly classified step in AppModel.
            guard !pressEnter else { throw Failure.notHandled }
            guard let target = await KeyboardFocus.read(), target.decision(command) == .allow,
                  verifiedTarget?.matches(target) != false else { throw Failure.focusLost }
            if UserDefaults.standard.bool(forKey: CuaDriver.typing) {
                try await Self.insertWithDriver(text, target: target)
            } else {
                try await Self.typeText(text, target: target)
                // A verified composer has a separate Return gate. After the last
                // chunk, let it verify the completed edit and pause before Return.
                if verifiedTarget == nil { try Self.checkInput() }
            }
            return "Typed “\(text)”"
        case .pressKey(let k):
            let (code, name): (Int, String) = switch k {
            case .enter: (kVK_Return, "Enter")
            case .escape: (kVK_Escape, "Escape")
            case .tab: (kVK_Tab, "Tab")
            case .space: (kVK_Space, "Space")
            case .delete: (kVK_Delete, "Delete")
            }
            if k == .escape || k == .tab {
                // An overlay can own keyboard focus while the underlying app stays frontmost.
                guard let app = NSWorkspace.shared.frontmostApplication, let bundle = app.bundleIdentifier,
                      !KeyboardPolicy.protectedApp(bundle) else { throw Failure.focusLost }
                let target = try await KeyboardFocus.navigationTarget()
                guard !target.isTerminated, !app.isTerminated,
                      NSWorkspace.shared.frontmostApplication == app else { throw Failure.focusLost }
                try key(code, [], pid: target.processIdentifier)
            } else if k == .enter, let verifiedTarget {
                try Self.postDraftReturn(pid: verifiedTarget.pid)
            } else {
                try key(code, [], pid: verifiedTarget?.pid)
            }
            return "Pressed \(name)"
        case .switchToApp, .mute, .cancel, .other, .clickGaze, .focusGazeWindow, .focusWindow, .talkTo, .tell, .startDictation, .stopDictation, .dictate, .otherWindow, .quitApp, .plugin:
            throw Failure.notHandled
        }
    }

    nonisolated static func webAddress(_ text: String) -> URL? {
        guard !text.contains("://"), !text.contains(where: { $0.isWhitespace }),
              let parts = URLComponents(string: "https://" + text),
              let host = parts.host, host.contains("."), parts.user == nil, parts.password == nil else { return nil }
        return parts.url
    }

    // MARK: - Keyboard

    /// Keep a late application switch from redirecting a verified Return to another process.
    nonisolated static func postDraftReturn(pid: pid_t) throws {
        guard let token = InputInterlock.current, AXIsProcessTrusted(),
              let source = CGEventSource(stateID: .hidSystemState),
              let down = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_Return), keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_Return), keyDown: false) else { throw Failure.focusLost }
        down.flags = []
        up.flags = []
        try token.check()
        guard !Task.isCancelled, current(approvalDeadline) else { throw Failure.focusLost }
        down.postToPid(pid)
        up.postToPid(pid)
    }

    func postMCPKey(_ request: MCPKey, target: KeyboardFocus) throws {
        guard AXIsProcessTrusted(), InputInterlock.current != nil,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == target.pid else { throw Failure.focusLost }
        try key(request == .tab ? kVK_Tab : kVK_Escape, [], pid: target.pid)
    }

    private func key(_ code: Int, _ flags: CGEventFlags, pid: pid_t? = nil) throws {
        try Self.checkInput()
        guard let source = CGEventSource(stateID: .hidSystemState),
              let down = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(code), keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(code), keyDown: false)
        else { throw Failure.focusLost }
        guard Self.current(Self.approvalDeadline) else { throw Failure.targetChanged }
        for event in [down, up] {
            event.flags = flags
            if let pid { event.postToPid(pid) } else { event.post(tap: .cghidEventTap) }
        }
    }

    private static func insertWithDriver(_ text: String, target: KeyboardFocus) async throws {
        guard !target.secure, target.value != nil, let window = await driverWindow(at: nil), window.pid == target.pid,
              let frame = await Task.detached(operation: { ElementCollector.frame(of: target.input.element) }).value
        else { throw Failure.focusLost }
        _ = try await CuaDriver().perform(.type(target.role, frame, text), window: window) {
            guard UserDefaults.standard.bool(forKey: CuaDriver.typing),
                  let live = await KeyboardFocus.read(), target.matches(live),
                  let owner: AXUIElement = Accessibility.attribute(live.input.element, kAXWindowAttribute),
                  CFEqual(owner, live.window.element),
                  ElementCollector.frame(of: live.input.element) == frame else { return false }
            return await driverWindow(at: nil) == window
        }
        try await CuaDriver.observe {
            guard let final = await KeyboardFocus.read(), target.sameDestination(final),
                  await driverWindow(at: nil) == window else { throw CuaDriver.Failure.uncertain }
            // Event-backed editors can expose partial text while applying the
            // insertion. Only an exact edit can authorize the next step.
            return KeyboardFocus.verifiedEdit(before: target.value, selection: target.selection,
                                              inserted: text, after: final.value)
        }
    }

    /// Types arbitrary text (any script, emoji) as unicode keyboard events, a few characters
    /// per event, from a background thread.
    nonisolated private static func typeText(_ text: String, target: KeyboardFocus) async throws {
        let token = InputInterlock.current
        try Task.checkCancellation()
        try await withTaskCancellationHandler {
            try await Task.detached(priority: .userInitiated) {
                let source = CGEventSource(stateID: .hidSystemState)
                try sendChunks(text, token: token, focused: target.stillFocused) { chunk in
                    guard let down = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true),
                          let up = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false)
                    else { throw Failure.focusLost }
                    for event in [down, up] {
                        event.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: chunk)
                        event.postToPid(target.pid)
                    }
                    usleep(8_000)
                }
            }.value
        } onCancel: { token?.interrupt() }
    }

    nonisolated static func sendChunks(_ text: String, token: InputInterlock?,
                                       focused: () -> Bool, send: ([UInt16]) throws -> Void) throws {
        let units = Array(text.utf16)
        var i = 0
        while i < units.count {
            var end = min(i + 16, units.count)
            if end < units.count, UTF16.isLeadSurrogate(units[end - 1]) { end -= 1 }
            guard focused() else { throw Failure.focusLost }
            guard token?.stopped != true else { throw Failure.interrupted }
            try send(Array(units[i..<end]))
            i = end
        }
    }

    // MARK: - Browser tabs

    /// Tab buttons in the front window's tab strip, left to right. Safari and Chrome expose tabs
    /// as radio buttons near the top of the window.
    private func tabs() async throws -> (tabs: [ScreenElement], snapshot: ScreenSnapshot) {
        guard let snapshot = await ElementCollector.snapshot() else { throw Failure.noTabs }
        var seenX: Set<Int> = []
        let tabs = snapshot.elements
            .filter { ["AXRadioButton", "AXTab"].contains($0.role) && $0.frame.minY < snapshot.windowFrame.minY + 180 }
            .sorted { $0.frame.minX < $1.frame.minX }
            .filter { seenX.insert(Int($0.frame.minX)).inserted }
        guard !tabs.isEmpty else { throw Failure.noTabs }
        return (tabs, snapshot)
    }

    private func selectTab(at position: Int) async throws -> String {
        guard let (tabs, snapshot) = try? await tabs() else {
            // No readable tab strip: fall back to ⌘1…⌘8, ⌘9 (= last tab) in most browsers.
            guard position == -1 || (1...8).contains(position) else { throw Failure.noTabs }
            let codes = [kVK_ANSI_1, kVK_ANSI_2, kVK_ANSI_3, kVK_ANSI_4, kVK_ANSI_5, kVK_ANSI_6, kVK_ANSI_7, kVK_ANSI_8]
            try key(position == -1 ? kVK_ANSI_9 : codes[position - 1], .maskCommand)
            return position == -1 ? "Last tab" : "Tab \(position)"
        }
        let index = position > 0 ? position - 1 : tabs.count + position
        guard tabs.indices.contains(index) else { throw Failure.noSuchTab("#\(position)") }
        return try await press(tabs[index], handle: snapshot.handles[tabs[index].id])
    }

    private func switchToTab(named name: String) async throws -> String {
        let (tabs, snapshot) = try await tabs()
        guard let best = ElementResolver.resolve(name, in: tabs).first else { throw Failure.noSuchTab(name) }
        return try await press(best.element, handle: snapshot.handles[best.element.id])
    }

    // MARK: - Scrolling

    nonisolated static func driverWindow(at point: CGPoint?) async -> CuaDriver.Window? {
        if let point {
            guard let owner = await windowOwner(at: point) else { return nil }
            return .init(pid: owner.pid, id: owner.id, frame: owner.frame)
        }
        guard let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier,
              let before = visibleWindows(pid: pid).first,
              let frame = Accessibility.focusedWindowFrame(),
              NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return nil }
        return stableWindow(before, focusedFrame: frame, visible: visibleWindows(pid: pid))
    }

    /// An AX frame alone cannot distinguish stacked windows with identical bounds.
    nonisolated static func stableWindow(_ before: CuaDriver.Window, focusedFrame: CGRect,
                                         visible: [CuaDriver.Window]) -> CuaDriver.Window? {
        guard before.frame == focusedFrame, visible.first == before,
              !visible.dropFirst().contains(where: { $0.frame == focusedFrame }) else { return nil }
        return before
    }

    private func scroll(_ direction: ScrollDirection, _ amount: ScrollAmount, at gazePoint: CGPoint?) async {
        // Scroll events go to the window under the pointer, so park it where the user is looking
        // (macOS scrolls background windows too), or else over the focused window.
        let window = await Task.detached { Accessibility.focusedWindowFrame() }.value
        guard InputInterlock.current?.stopped != true else { return }
        if let gazePoint, Self.windowOwner(at: gazePoint) != nil {
            CGWarpMouseCursorPosition(gazePoint)
        } else if let window, let pointer = CGEvent(source: nil)?.location, !window.contains(pointer) {
            CGWarpMouseCursorPosition(CGPoint(x: window.midX, y: window.midY))
        }

        let distance: Double = switch amount {
        case .little: 150
        case .normal: 450
        case .lot: 1200
        case .page: (window?.height ?? 900) * 0.85
        }
        // Spread over a few frames so it reads as a scroll, not a jump.
        let steps = 12
        // Posted wheel deltas get the "natural scrolling" inversion like a real device does,
        // so flip them back when it's on (the default when the key is absent).
        let natural = UserDefaults.standard.object(forKey: "com.apple.swipescrolldirection") as? Bool ?? true
        let perStep = Int32(distance / Double(steps)) * (natural ? -1 : 1)
        let (dy, dx): (Int32, Int32) = switch direction {
        case .down: (-perStep, 0)
        case .up: (perStep, 0)
        case .left: (0, perStep)
        case .right: (0, -perStep)
        }
        await Self.postScrollSteps(steps, dy: dy, dx: dx)
    }

    /// Posts the steps from a background thread with real sleeps, so pacing doesn't depend on
    /// how busy the main thread is with UI.
    nonisolated private static func postScrollSteps(_ steps: Int, dy: Int32, dx: Int32) async {
        let token = InputInterlock.current
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            DispatchQueue.global(qos: .userInteractive).async {
                let source = CGEventSource(stateID: .hidSystemState)
                for _ in 0..<steps {
                    if token?.stopped == true { break }
                    CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2, wheel1: dy, wheel2: dx, wheel3: 0)?
                        .post(tap: .cghidEventTap)
                    usleep(12_000)
                }
                done.resume()
            }
        }
    }

    // MARK: - Elements

    /// Only standalone clicks use the driver. A compound command must never
    /// continue to type or submit after an unverified click.
    func targetedPress(_ element: ScreenElement, handle: AXHandle, confirmed: Bool, context: ControlContext) async throws -> String {
        guard UserDefaults.standard.bool(forKey: CuaDriver.clicks) else {
            return try await press(element, handle: handle, confirmed: confirmed, context: context)
        }
        guard AXIsProcessTrusted(), let original = handle.snapshotFrame,
              let expected = handle.window, let window = await Self.driverWindow(at: nil)
        else { throw Failure.targetChanged }
        let owner = AXHandle(element: expected)
        return try await CuaDriver().perform(.click(element.role, original, element.label), window: window) {
            var pid: pid_t = 0
            guard UserDefaults.standard.bool(forKey: CuaDriver.clicks),
                  AXUIElementGetPid(owner.element, &pid) == .success, pid == window.pid,
                  let focused = Self.focusedWindow(), CFEqual(owner.element, focused),
                  let actual: AXUIElement = Accessibility.attribute(handle.element, kAXWindowAttribute),
                  CFEqual(actual, focused), ElementCollector.frame(of: handle.element) == original,
                  let live = await ControlContext.read(element, handle), context.matches(live) else { return false }
            return await Self.driverWindow(at: nil) == window
        }
    }

    /// Activates an on-screen element: `AXPress` for buttons and links (no pointer movement),
    /// otherwise — or if the press is refused — a real click at its centre.
    func press(_ element: ScreenElement, handle: AXHandle?, confirmed: Bool = false, context: ControlContext? = nil) async throws -> String {
        guard AXIsProcessTrusted() else { throw Failure.needsAccessibility }
        let pressable: Set<String> = ["AXButton", "AXLink", "AXMenuItem", "AXMenuButton", "AXTab", "AXRadioButton", "AXCheckBox", "AXPopUpButton"]
        if confirmed {
            guard let handle, let original = handle.snapshotFrame, let frame = await Task.detached(operation: { ElementCollector.frame(of: handle.element) }).value,
                  hypot(frame.minX - original.minX, frame.minY - original.minY) <= 10,
                  hypot(frame.maxX - original.maxX, frame.maxY - original.maxY) <= 10 else { throw Failure.targetChanged }
        }
        try Self.checkInput()
        if let handle, pressable.contains(element.role) {
            switch try await Self.performPress(handle, target: element, context: context) {
            case .success: return "Pressed “\(element.label)”"
            case .actionUnsupported, .attributeUnsupported: break
            case let error: throw Failure.pressFailed(error)
            }
        }
        let point = CGPoint(x: element.frame.midX, y: element.frame.midY)
        guard let handle, await Self.click(at: point, handle: handle, target: element, context: context) else {
            // A false result guarantees that no mouse-down was posted.
            try Self.checkInput()
            throw Failure.targetChanged
        }
        return "Clicked “\(element.label)”"
    }

    /// The task can activate only the system Calendar. Never resolve a
    /// model-provided name or reopen the app after a focus change.
    static func openCalendar(token: InputInterlock, deadline: ContinuousClock.Instant) async throws -> CuaDriver.Window {
        let url = URL(fileURLWithPath: "/System/Applications/Calendar.app")
        guard AXIsProcessTrusted() else { throw Failure.needsAccessibility }
        guard Bundle(url: url)?.bundleIdentifier == "com.apple.iCal" else {
            throw Failure.notHandled
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        try Task.checkCancellation()
        try token.check()
        guard ContinuousClock.now < deadline else { throw AgentSession.Stop.expired }
        let app = try await NSWorkspace.shared.openApplication(at: url, configuration: configuration)
        guard app.bundleIdentifier == "com.apple.iCal", app.bundleURL?.path == url.path else {
            throw Failure.targetChanged
        }
        let until = min(deadline, ContinuousClock.now + .seconds(5))
        var sawCalendar = false
        while ContinuousClock.now < until {
            try Task.checkCancellation()
            try token.check()
            guard !app.isTerminated else { throw Failure.targetChanged }
            if NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier {
                sawCalendar = true
                if let window = await driverWindow(at: nil), window.pid == app.processIdentifier {
                    return window
                }
            } else if sawCalendar {
                throw Failure.targetChanged
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw Failure.targetChanged
    }

    /// Only thrown before AXPress. An AX error cannot prove non-delivery.
    struct CalendarPressSkipped: Error {}

    // This task never falls back to a coordinate click or retries an uncertain AXPress.
    nonisolated static func pressCalendar(_ snapshot: CalendarToolbar, _ action: CalendarToolbar.Control,
                                            token: InputInterlock, deadline: ContinuousClock.Instant) async throws {
        guard let button = snapshot.buttons[action],
              RiskPolicy.risk(label: action.label, role: button.role) == nil,
              await driverWindow(at: nil) == snapshot.window else { throw Failure.targetChanged }
        let handle = button.handle
        let live: CalendarToolbar
        do { live = try CalendarToolbar.scan(window: snapshot.window, focused: snapshot.owner.element, mode: snapshot.mode) }
        catch is CancellationError { throw CalendarPressSkipped() }
        guard snapshot.matches(live), live.buttons[.view(snapshot.mode)]?.selected == (action == .today),
              Accessibility.attribute(handle.element, kAXEnabledAttribute) as Bool? == true else {
            throw Failure.targetChanged
        }
        let owner: AXUIElement? = Accessibility.attribute(handle.element, kAXWindowAttribute)
        let result = try checkedPress(handle, focused: focusedWindow(), owner: owner) {
            try token.check()
            guard ContinuousClock.now < deadline else { throw AgentSession.Stop.expired }
            if Task.isCancelled { throw CalendarPressSkipped() }
            return AXUIElementPerformAction(handle.element, kAXPressAction as CFString)
        }
        guard result == .success else { throw Failure.pressFailed(result) }
    }

    /// Validate on the same queue as AXPress, after any highlight or confirmation delay.
    nonisolated static func checkedPress(_ handle: AXHandle, focused: AXUIElement?, owner: AXUIElement?,
                                         press: () throws -> AXError) throws -> AXError {
        guard let expected = handle.window, let focused, let owner,
              CFEqual(expected, focused), CFEqual(expected, owner) else { throw Failure.targetChanged }
        return try press()
    }

    nonisolated private static func performPress(_ handle: AXHandle, target: ScreenElement, context: ControlContext?) async throws -> AXError {
        let deadline = approvalDeadline
        let token = InputInterlock.current
        return try await Task.detached(priority: .userInitiated) {
            let owner: AXUIElement? = Accessibility.attribute(handle.element, kAXWindowAttribute)
            return try checkedPress(handle, focused: focusedWindow(), owner: owner) {
                if let context {
                    guard let live = ControlContext.capture(target, handle), context.matches(live) else { throw Failure.targetChanged }
                }
                try token?.check()
                guard current(deadline) else { throw Failure.targetChanged }
                return AXUIElementPerformAction(handle.element, kAXPressAction as CFString)
            }
        }.value
    }

    /// A group can be a button in its own right. Missing action metadata is
    /// insufficient evidence that a child is just part of the row's label.
    nonisolated static func isPassiveChild(role: String, actions: [String]?) -> Bool {
        guard ["AXStaticText", "AXGroup", "AXHeading"].contains(role), let actions else { return false }
        if actions.contains(kAXShowMenuAction as String) { return false }
        return !actions.contains(kAXPressAction as String)
    }

    /// AX hit testing may return a label inside the target. Never walk past a
    /// different actionable child (for example a delete button inside a row).
    nonisolated static func matchesHit(_ handle: AXHandle, point: CGPoint, frame: CGRect?,
                                       focusedWindow: AXUIElement?, hit: AXUIElement?,
                                       passiveParent: (AXUIElement) -> AXUIElement?) -> Bool {
        guard let original = handle.snapshotFrame, let frame, frame.contains(point),
              hypot(frame.minX - original.minX, frame.minY - original.minY) <= 10,
              hypot(frame.maxX - original.maxX, frame.maxY - original.maxY) <= 10,
              let window = handle.window, let focusedWindow, CFEqual(window, focusedWindow),
              var current = hit else { return false }
        for _ in 0..<12 {
            if CFEqual(current, handle.element) { return true }
            guard let parent = passiveParent(current) else { return false }
            current = parent
        }
        return false
    }

    nonisolated static func postClickIfFocused(_ handle: AXHandle, focused: AXUIElement?, token: InputInterlock? = nil, deadline: ContinuousClock.Instant? = nil, post: () -> Void) -> Bool {
        guard let window = handle.window, let focused, CFEqual(window, focused) else { return false }
        do { try token?.check() } catch { return false }
        guard current(deadline) else { return false }
        post()
        return true
    }

    func confirmedVisualClick(_ target: VisualTarget, context: VisualWindow, original: VisualWindow.Hit,
                              stillApproved: @MainActor () -> Bool) async throws {
        try Self.checkInput()
        guard context.endpoint.visualMode == .confirm, stillApproved() else { throw VisualFailure.stale }
        try await target.revalidate(capture: context.capture, current: context.current)
        let point = target.point
        let source = CGEventSource(stateID: .hidSystemState)
        guard let down = CGEvent(mouseEventSource: source, mouseType: .leftMouseDown, mouseCursorPosition: point, mouseButton: .left),
              let up = CGEvent(mouseEventSource: source, mouseType: .leftMouseUp, mouseCursorPosition: point, mouseButton: .left)
        else { throw VisualFailure.stale }
        for event in [down, up] {
            event.setIntegerValueField(.mouseEventClickState, value: 1)
            event.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: Int64(context.window.id))
            event.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: Int64(context.window.id))
        }
        let live = try await context.hit(at: point)
        guard original.matches(live), let owner = Self.windowOwner(at: point),
              owner.id == context.window.id, owner.pid == context.window.pid, owner.frame == context.window.frame,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == owner.pid,
              context.layout == .current, context.layout.supportsPreview(at: point),
              LlamaServerRuntime.shared.visualEndpoint == context.endpoint, context.session.permits(context.generation), stillApproved() else { throw VisualFailure.stale }
        // A pointer warp can reveal a different control. Send one complete
        // pair directly to the verified process without a global fallback.
        try Self.checkInput()
        down.postToPid(owner.pid)
        up.postToPid(owner.pid)
    }

    nonisolated private static func click(at point: CGPoint, handle: AXHandle, target: ScreenElement, context: ControlContext?) async -> Bool {
        let deadline = approvalDeadline
        let token = InputInterlock.current
        return await withCheckedContinuation { (done: CheckedContinuation<Bool, Never>) in
            DispatchQueue.global(qos: .userInteractive).async {
                func hitsTarget() -> Bool {
                    let frame = ElementCollector.frame(of: handle.element)
                    let window = focusedWindow()
                    var hit: AXUIElement?
                    return AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(point.x), Float(point.y), &hit) == .success &&
                          matchesHit(handle, point: point, frame: frame, focusedWindow: window, hit: hit, passiveParent: { child in
                              var actions: CFArray?
                              guard let role: String = Accessibility.attribute(child, kAXRoleAttribute),
                                    AXUIElementCopyActionNames(child, &actions) == .success,
                                    isPassiveChild(role: role, actions: actions as? [String]) else { return nil }
                              return Accessibility.attribute(child, kAXParentAttribute)
                          })
                }
                guard hitsTarget() else { return done.resume(returning: false) }
                let source = CGEventSource(stateID: .hidSystemState)
                guard let down = CGEvent(mouseEventSource: source, mouseType: .leftMouseDown, mouseCursorPosition: point, mouseButton: .left),
                      let up = CGEvent(mouseEventSource: source, mouseType: .leftMouseUp, mouseCursorPosition: point, mouseButton: .left)
                else { return done.resume(returning: false) }
                do { try token?.check() } catch { return done.resume(returning: false) }
                guard current(deadline), CGWarpMouseCursorPosition(point) == .success else { return done.resume(returning: false) }
                // Hover can change a control or the focused composer.
                if let context {
                    guard let live = ControlContext.capture(target, handle), context.matches(live) else {
                        return done.resume(returning: false)
                    }
                }
                guard hitsTarget() else { return done.resume(returning: false) }
                let posted = postClickIfFocused(handle, focused: focusedWindow(), token: token, deadline: deadline) {
                    down.post(tap: .cghidEventTap)
                    usleep(20_000)
                    up.post(tap: .cghidEventTap)
                }
                done.resume(returning: posted)
            }
        }
    }

    nonisolated private static func focusedWindow() -> AXUIElement? {
        guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
        return Accessibility.attribute(AXUIElementCreateApplication(app.processIdentifier), kAXFocusedWindowAttribute)
    }

    // MARK: - Windows under the gaze

    /// The frontmost normal window containing a point (global top-left coordinates), skipping
    /// our own overlay panels and system chrome.
    static func windowOwner(at point: CGPoint) -> (pid: pid_t, frame: CGRect, owner: String, id: CGWindowID)? {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
        else { return nil }
        let me = ProcessInfo.processInfo.processIdentifier
        for info in list { // front to back
            guard (info[kCGWindowLayer as String] as? Int) == 0,
                  let pid = info[kCGWindowOwnerPID as String] as? pid_t, pid != me,
                  let id = info[kCGWindowNumber as String] as? CGWindowID,
                  let bounds = info[kCGWindowBounds as String] as? [String: CGFloat],
                  let frame = CGRect(dictionaryRepresentation: bounds as CFDictionary),
                  (info[kCGWindowAlpha as String] as? Double ?? 1) > 0,
                  frame.contains(point), frame.width > 50, frame.height > 50
            else { continue }
            return (pid, frame, info[kCGWindowOwnerName as String] as? String ?? "app", id)
        }
        return nil
    }

    /// Resolve the front ordinary window of a running app without activating it.
    nonisolated static func visibleWindows(pid: pid_t) -> [CuaDriver.Window] {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                              kCGNullWindowID) as? [[String: Any]] ?? []
        return list.compactMap { row in
            guard row[kCGWindowOwnerPID as String] as? pid_t == pid,
                  row[kCGWindowLayer as String] as? Int == 0,
                  let id = row[kCGWindowNumber as String] as? CGWindowID,
                  let bounds = row[kCGWindowBounds as String] as? [String: CGFloat],
                  let frame = CGRect(dictionaryRepresentation: bounds as CFDictionary),
                  frame.width > 50, frame.height > 50,
                  (row[kCGWindowAlpha as String] as? Double ?? 1) > 0 else { return nil }
            return .init(pid: pid, id: id, frame: frame)
        }
    }

    static func focusWithDriver(_ window: CuaDriver.Window, current: @escaping CuaDriver.Validation) async throws {
        let action = CuaDriver.Action.focus { await driverWindow(at: nil) == window }
        _ = try await CuaDriver().perform(action, window: window) {
            guard UserDefaults.standard.bool(forKey: CuaDriver.focus) else { return false }
            return await current()
        }
    }

    /// Brings forward the window being looked at: activates its app, then raises that window.
    func focusWindow(at point: CGPoint) async throws -> String {
        try Self.checkInput()
        guard let target = Self.windowOwner(at: point),
              let app = NSRunningApplication(processIdentifier: target.pid), let url = app.bundleURL
        else { throw Failure.notHandled }
        if UserDefaults.standard.bool(forKey: CuaDriver.focus) {
            let window = CuaDriver.Window(pid: target.pid, id: target.id, frame: target.frame)
            try await Self.focusWithDriver(window) { await Self.driverWindow(at: point) == window }
            return "Focused \(target.owner)"
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        _ = try await NSWorkspace.shared.openApplication(at: url, configuration: configuration)
        // Raise the specific window: an app's other window may have been in front.
        try Self.checkInput()
        let matched = try await Task.detached { [token = InputInterlock.current] in
            let appElement = AXUIElementCreateApplication(target.pid)
            if let windows: [AXUIElement] = Accessibility.attribute(appElement, kAXWindowsAttribute) {
                for window in windows {
                    guard let p: AXValue = Accessibility.attribute(window, kAXPositionAttribute),
                          let s: AXValue = Accessibility.attribute(window, kAXSizeAttribute) else { continue }
                    var origin = CGPoint.zero, size = CGSize.zero
                    AXValueGetValue(p, .cgPoint, &origin)
                    AXValueGetValue(s, .cgSize, &size)
                    if abs(origin.x - target.frame.minX) < 2, abs(origin.y - target.frame.minY) < 2, abs(size.width - target.frame.width) < 2 {
                        try Accessibility.raiseWindow(window, pid: target.pid, token: token)
                        return true
                    }
                }
            }
            return false
        }.value
        return matched ? "Focused \(target.owner)" : "Activated \(target.owner)"
    }

    // MARK: - Apps

    private func switchToApp(named name: String) async throws -> String {
        let running = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }
        let candidates: [(name: String, url: URL)] =
            running.compactMap { app in app.bundleURL.map { (app.localizedName ?? $0.deletingPathExtension().lastPathComponent, $0) } }
            + (await Self.installedApps())

        guard let match = Self.bestApp(for: name, in: candidates) else { throw Failure.noSuchApp(name) }
        if UserDefaults.standard.bool(forKey: CuaDriver.focus),
           let app = running.first(where: { $0.bundleURL == match.url }),
           let window = Self.visibleWindows(pid: app.processIdentifier).first {
            let pid = app.processIdentifier
            try await Self.focusWithDriver(window) {
                Self.visibleWindows(pid: pid).first == window
            }
            return "Switched to \(match.name)"
        }
        try Self.checkInput()
        // `openApplication` also brings an already-running app forward, and unlike
        // `NSRunningApplication.activate` it works from a background (menu-bar) app.
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        _ = try await NSWorkspace.shared.openApplication(at: match.url, configuration: configuration)
        return "Switched to \(match.name)"
    }

    /// Spelling first, then sound-alikes ("cloud" → Claude), then the spoken name minus trailing
    /// words ("cloud code" → "cloud"). Running apps are listed first, so they win ties.
    static func bestApp(for name: String, in candidates: [(name: String, url: URL)]) -> (name: String, url: URL)? {
        let key = WindowDirectory.appKey(name)
        if !key.isEmpty, let exact = candidates.first(where: { WindowDirectory.appKey($0.name) == key }) { return exact }
        var words = CommandParser.normalizedWords(name)
        if words.last == "beta" {
            let match = WindowDirectory.namedApp(name, in: candidates.map(\.name))
            return candidates.first { $0.name == match }
        }
        while !words.isEmpty {
            let query = words.joined(separator: " ")
            if let match = FuzzyMatcher.bestMatch(for: query, in: candidates, label: \.name) { return match.item }
            if let match = FuzzyMatcher.bestMatch(
                for: query, in: candidates, label: \.name,
                threshold: 0.75, scoring: FuzzyMatcher.phoneticScore
            ) { return match.item }
            words.removeLast()
        }
        return nil
    }

    private static var installedCache: (apps: [(name: String, url: URL)], at: Date)?

    /// Apps with a user interface in the usual folders. Background helpers (URL handlers,
    /// agents) are skipped — "switch to Claude" shouldn't launch "Claude Code URL Handler".
    static func installedApps() async -> [(name: String, url: URL)] {
        if let cache = installedCache, Date().timeIntervalSince(cache.at) < 300 { return cache.apps }
        let apps = await Task.detached { scanInstalledApps() }.value
        installedCache = (apps, Date())
        return apps
    }

    nonisolated private static func scanInstalledApps() -> [(name: String, url: URL)] {
        let fm = FileManager.default
        let dirs = [
            "/Applications", "/Applications/Utilities", "/System/Applications", "/System/Applications/Utilities",
            fm.homeDirectoryForCurrentUser.appendingPathComponent("Applications").path,
        ]
        return dirs.flatMap { dir -> [(name: String, url: URL)] in
            let urls = (try? fm.contentsOfDirectory(at: URL(fileURLWithPath: dir), includingPropertiesForKeys: nil)) ?? []
            return urls.filter { $0.pathExtension == "app" && !isBackgroundOnly($0) }
                .map { ($0.deletingPathExtension().lastPathComponent, $0) }
        }
    }

    nonisolated private static func isBackgroundOnly(_ app: URL) -> Bool {
        guard let data = try? Data(contentsOf: app.appendingPathComponent("Contents/Info.plist")),
              let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else { return false }
        func flag(_ key: String) -> Bool {
            (info[key] as? Bool) ?? ((info[key] as? String).map { $0 == "1" || $0.lowercased() == "yes" } ?? false)
        }
        return flag("LSUIElement") || flag("LSBackgroundOnly")
    }
}
