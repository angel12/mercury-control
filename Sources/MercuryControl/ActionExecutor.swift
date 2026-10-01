import AppKit
import ApplicationServices
import Carbon.HIToolbox
import MercuryCore

/// Turns fixed `Command`s into synthetic input. Posting events requires Accessibility.
@MainActor
struct ActionExecutor {
    enum Failure: LocalizedError {
        case needsAccessibility
        case noSuchApp(String)
        case notHandled

        var errorDescription: String? {
            switch self {
            case .needsAccessibility: "Needs Accessibility permission"
            case .noSuchApp(let name): "No app called “\(name)”"
            case .notHandled: "Not a command I know yet"
            }
        }
    }

    /// Performs the command and returns a short description of what was done.
    func execute(_ command: Command) async throws -> String {
        if case .switchToApp(let name) = command {
            return try await switchToApp(named: name)
        }
        guard AXIsProcessTrusted() else { throw Failure.needsAccessibility }

        switch command {
        case .scroll(let direction, let amount):
            await scroll(direction, amount)
            return "Scrolled \(direction)"
        case .scrollToTop:
            key(kVK_UpArrow, .maskCommand)
            return "Scrolled to top"
        case .scrollToBottom:
            key(kVK_DownArrow, .maskCommand)
            return "Scrolled to bottom"
        case .goBack:
            key(kVK_ANSI_LeftBracket, .maskCommand)
            return "Went back"
        case .goForward:
            key(kVK_ANSI_RightBracket, .maskCommand)
            return "Went forward"
        case .closeTab:
            key(kVK_ANSI_W, .maskCommand)
            return "Closed tab"
        case .newTab:
            key(kVK_ANSI_T, .maskCommand)
            return "Opened a new tab"
        case .nextTab:
            key(kVK_Tab, .maskControl)
            return "Next tab"
        case .previousTab:
            key(kVK_Tab, [.maskControl, .maskShift])
            return "Previous tab"
        case .reload:
            key(kVK_ANSI_R, .maskCommand)
            return "Reloaded"
        case .switchToApp, .mute, .other:
            throw Failure.notHandled
        }
    }

    // MARK: - Keyboard

    private func key(_ code: Int, _ flags: CGEventFlags) {
        let source = CGEventSource(stateID: .hidSystemState)
        for down in [true, false] {
            let event = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(code), keyDown: down)
            event?.flags = flags
            event?.post(tap: .cghidEventTap)
        }
    }

    // MARK: - Scrolling

    private func scroll(_ direction: ScrollDirection, _ amount: ScrollAmount) async {
        // Scroll events go to the window under the pointer, so park it over the focused window.
        let window = Accessibility.focusedWindowFrame()
        if let window, let pointer = CGEvent(source: nil)?.location, !window.contains(pointer) {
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
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            DispatchQueue.global(qos: .userInteractive).async {
                let source = CGEventSource(stateID: .hidSystemState)
                for _ in 0..<steps {
                    CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2, wheel1: dy, wheel2: dx, wheel3: 0)?
                        .post(tap: .cghidEventTap)
                    usleep(12_000)
                }
                done.resume()
            }
        }
    }

    // MARK: - Elements

    /// Activates an on-screen element: `AXPress` for buttons and links (no pointer movement),
    /// otherwise — or if the press is refused — a real click at its centre.
    func press(_ element: ScreenElement, handle: AXHandle?) async throws -> String {
        guard AXIsProcessTrusted() else { throw Failure.needsAccessibility }
        let pressable: Set<String> = ["AXButton", "AXLink", "AXMenuItem", "AXMenuButton", "AXTab", "AXRadioButton", "AXCheckBox", "AXPopUpButton"]
        if let handle, pressable.contains(element.role), await Self.performPress(handle) {
            return "Pressed “\(element.label)”"
        }
        await Self.click(at: CGPoint(x: element.frame.midX, y: element.frame.midY))
        return "Clicked “\(element.label)”"
    }

    nonisolated private static func performPress(_ handle: AXHandle) async -> Bool {
        await withCheckedContinuation { done in
            DispatchQueue.global(qos: .userInteractive).async {
                done.resume(returning: AXUIElementPerformAction(handle.element, kAXPressAction as CFString) == .success)
            }
        }
    }

    nonisolated private static func click(at point: CGPoint) async {
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            DispatchQueue.global(qos: .userInteractive).async {
                let source = CGEventSource(stateID: .hidSystemState)
                CGWarpMouseCursorPosition(point)
                for type in [CGEventType.leftMouseDown, .leftMouseUp] {
                    CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: .left)?
                        .post(tap: .cghidEventTap)
                    usleep(20_000)
                }
                done.resume()
            }
        }
    }

    // MARK: - Apps

    private func switchToApp(named name: String) async throws -> String {
        let running = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }
        let candidates: [(name: String, url: URL)] =
            running.compactMap { app in app.bundleURL.map { (app.localizedName ?? $0.deletingPathExtension().lastPathComponent, $0) } }
            + Self.installedApps()

        // Running apps come first, so on a tie the running one wins.
        guard let match = FuzzyMatcher.bestMatch(for: name, in: candidates, label: \.name) else {
            throw Failure.noSuchApp(name)
        }
        // `openApplication` also brings an already-running app forward, and unlike
        // `NSRunningApplication.activate` it works from a background (menu-bar) app.
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        _ = try await NSWorkspace.shared.openApplication(at: match.item.url, configuration: configuration)
        return "Switched to \(match.item.name)"
    }

    private static func installedApps() -> [(name: String, url: URL)] {
        let fm = FileManager.default
        let dirs = [
            "/Applications", "/Applications/Utilities", "/System/Applications", "/System/Applications/Utilities",
            fm.homeDirectoryForCurrentUser.appendingPathComponent("Applications").path,
        ]
        return dirs.flatMap { dir -> [(name: String, url: URL)] in
            let urls = (try? fm.contentsOfDirectory(at: URL(fileURLWithPath: dir), includingPropertiesForKeys: nil)) ?? []
            return urls.filter { $0.pathExtension == "app" }.map { ($0.deletingPathExtension().lastPathComponent, $0) }
        }
    }
}
