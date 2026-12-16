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
        case noTabs
        case noSuchTab(String)
        case targetChanged
        case pressFailed(AXError)
        case windowAction(AXError)
        case focusLost
        case notHandled

        var errorDescription: String? {
            switch self {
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

    /// Performs the command and returns a short description of what was done.
    func execute(_ command: Command, gaze: GazePoint? = nil) async throws -> String {
        if case .switchToApp(let name) = command {
            return try await switchToApp(named: name)
        }
        guard AXIsProcessTrusted() else { throw Failure.needsAccessibility }

        switch command {
        case .scroll(let direction, let amount):
            await scroll(direction, amount, at: gaze?.point)
            return gaze == nil ? "Scrolled \(direction)" : "Scrolled \(direction) where you're looking"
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
        case .undo:
            key(kVK_ANSI_Z, .maskCommand)
            return "Undone"
        case .nextAppWindow:
            key(kVK_ANSI_Grave, .maskCommand)
            return "Next window"
        case .closeWindow, .minimizeWindow:
            let close = command == .closeWindow
            let result = await Task.detached {
                guard let window = Self.focusedWindow() else { return AXError.attributeUnsupported }
                if close {
                    guard let button: AXUIElement = Accessibility.attribute(window, kAXCloseButtonAttribute) else { return .attributeUnsupported }
                    return AXUIElementPerformAction(button, kAXPressAction as CFString)
                }
                return AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, kCFBooleanTrue)
            }.value
            switch result {
            case .success: break
            case .actionUnsupported, .attributeUnsupported, .notImplemented:
                key(close ? kVK_ANSI_W : kVK_ANSI_M, .maskCommand)
            default: throw Failure.windowAction(result)
            }
            return close ? "Closed window" : "Minimised window"
        case .selectTab(let position):
            return try await selectTab(at: position)
        case .switchToTab(let name):
            return try await switchToTab(named: name)
        case .openURL(let url):
            key(kVK_ANSI_L, .maskCommand) // address bar in Safari, Chrome, Arc, Firefox
            try? await Task.sleep(for: .milliseconds(120))
            await Self.typeText(url)
            key(kVK_Return, [])
            return "Opened \(url)"
        case .type(let text, let pressEnter):
            await Self.typeText(text)
            if pressEnter { key(kVK_Return, []) }
            return pressEnter ? "Typed and sent" : "Typed “\(text)”"
        case .pressKey(let k):
            let (code, name): (Int, String) = switch k {
            case .enter: (kVK_Return, "Enter")
            case .escape: (kVK_Escape, "Escape")
            case .tab: (kVK_Tab, "Tab")
            case .space: (kVK_Space, "Space")
            case .delete: (kVK_Delete, "Delete")
            }
            key(code, [])
            return "Pressed \(name)"
        case .switchToApp, .mute, .cancel, .other, .clickGaze, .focusGazeWindow, .focusWindow, .talkTo, .tell, .startDictation, .stopDictation, .dictate, .otherWindow, .quitApp, .plugin:
            throw Failure.notHandled
        }
    }

    // MARK: - Keyboard

    /// Keep a late application switch from redirecting a verified Return to another process.
    nonisolated static func postDraftReturn(pid: pid_t) -> Bool {
        guard AXIsProcessTrusted(), let source = CGEventSource(stateID: .hidSystemState),
              let down = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_Return), keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_Return), keyDown: false) else { return false }
        down.flags = []
        up.flags = []
        down.postToPid(pid)
        up.postToPid(pid)
        return true
    }

    private func key(_ code: Int, _ flags: CGEventFlags) {
        let source = CGEventSource(stateID: .hidSystemState)
        for down in [true, false] {
            let event = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(code), keyDown: down)
            event?.flags = flags
            event?.post(tap: .cghidEventTap)
        }
    }

    /// Types arbitrary text (any script, emoji) as unicode keyboard events, a few characters
    /// per event, from a background thread.
    nonisolated private static func typeText(_ text: String) async {
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            DispatchQueue.global(qos: .userInteractive).async {
                let source = CGEventSource(stateID: .hidSystemState)
                let units = Array(text.utf16)
                var i = 0
                while i < units.count {
                    // Don't split a surrogate pair across events.
                    var end = min(i + 16, units.count)
                    if end < units.count, UTF16.isLeadSurrogate(units[end - 1]) { end -= 1 }
                    var chunk = Array(units[i..<end])
                    for down in [true, false] {
                        let event = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: down)
                        event?.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: &chunk)
                        event?.post(tap: .cghidEventTap)
                    }
                    usleep(8_000)
                    i = end
                }
                done.resume()
            }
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
            key(position == -1 ? kVK_ANSI_9 : codes[position - 1], .maskCommand)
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

    private func scroll(_ direction: ScrollDirection, _ amount: ScrollAmount, at gazePoint: CGPoint?) async {
        // Scroll events go to the window under the pointer, so park it where the user is looking
        // (macOS scrolls background windows too), or else over the focused window.
        let window = await Task.detached { Accessibility.focusedWindowFrame() }.value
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
    func press(_ element: ScreenElement, handle: AXHandle?, confirmed: Bool = false) async throws -> String {
        guard AXIsProcessTrusted() else { throw Failure.needsAccessibility }
        let pressable: Set<String> = ["AXButton", "AXLink", "AXMenuItem", "AXMenuButton", "AXTab", "AXRadioButton", "AXCheckBox", "AXPopUpButton"]
        if confirmed {
            guard let handle, let original = handle.snapshotFrame, let frame = await Task.detached(operation: { ElementCollector.frame(of: handle.element) }).value,
                  hypot(frame.minX - original.minX, frame.minY - original.minY) <= 10,
                  hypot(frame.maxX - original.maxX, frame.maxY - original.maxY) <= 10 else { throw Failure.targetChanged }
        }
        if let handle, pressable.contains(element.role) {
            switch try await Self.performPress(handle) {
            case .success: return "Pressed “\(element.label)”"
            case .actionUnsupported, .attributeUnsupported: break
            case let error: throw Failure.pressFailed(error)
            }
        }
        let point = CGPoint(x: element.frame.midX, y: element.frame.midY)
        guard let handle, await Self.click(at: point, handle: handle) else { throw Failure.targetChanged }
        return "Clicked “\(element.label)”"
    }

    /// Validate on the same queue as AXPress, after any highlight or confirmation delay.
    nonisolated static func checkedPress(_ handle: AXHandle, focused: AXUIElement?, owner: AXUIElement?,
                                         press: () -> AXError) throws -> AXError {
        guard let expected = handle.window, let focused, let owner,
              CFEqual(expected, focused), CFEqual(expected, owner) else { throw Failure.targetChanged }
        return press()
    }

    nonisolated private static func performPress(_ handle: AXHandle) async throws -> AXError {
        try await Task.detached(priority: .userInitiated) {
            let owner: AXUIElement? = Accessibility.attribute(handle.element, kAXWindowAttribute)
            return try checkedPress(handle, focused: focusedWindow(), owner: owner) {
                AXUIElementPerformAction(handle.element, kAXPressAction as CFString)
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

    nonisolated static func postClickIfFocused(_ handle: AXHandle, focused: AXUIElement?, post: () -> Void) -> Bool {
        guard let window = handle.window, let focused, CFEqual(window, focused) else { return false }
        post()
        return true
    }

    nonisolated private static func click(at point: CGPoint, handle: AXHandle) async -> Bool {
        await withCheckedContinuation { (done: CheckedContinuation<Bool, Never>) in
            DispatchQueue.global(qos: .userInteractive).async {
                let frame = ElementCollector.frame(of: handle.element)
                let window = focusedWindow()
                var hit: AXUIElement?
                guard AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(point.x), Float(point.y), &hit) == .success,
                      matchesHit(handle, point: point, frame: frame, focusedWindow: window, hit: hit, passiveParent: { child in
                          var actions: CFArray?
                          guard let role: String = Accessibility.attribute(child, kAXRoleAttribute),
                                AXUIElementCopyActionNames(child, &actions) == .success,
                                isPassiveChild(role: role, actions: actions as? [String]) else { return nil }
                          return Accessibility.attribute(child, kAXParentAttribute)
                      }) else { return done.resume(returning: false) }
                let source = CGEventSource(stateID: .hidSystemState)
                guard let down = CGEvent(mouseEventSource: source, mouseType: .leftMouseDown, mouseCursorPosition: point, mouseButton: .left),
                      let up = CGEvent(mouseEventSource: source, mouseType: .leftMouseUp, mouseCursorPosition: point, mouseButton: .left)
                else { return done.resume(returning: false) }
                CGWarpMouseCursorPosition(point)
                let posted = postClickIfFocused(handle, focused: focusedWindow()) {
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
    static func windowOwner(at point: CGPoint) -> (pid: pid_t, frame: CGRect, owner: String)? {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
        else { return nil }
        let me = ProcessInfo.processInfo.processIdentifier
        for info in list { // front to back
            guard (info[kCGWindowLayer as String] as? Int) == 0,
                  let pid = info[kCGWindowOwnerPID as String] as? pid_t, pid != me,
                  let bounds = info[kCGWindowBounds as String] as? [String: CGFloat],
                  let frame = CGRect(dictionaryRepresentation: bounds as CFDictionary),
                  frame.contains(point), frame.width > 50, frame.height > 50
            else { continue }
            return (pid, frame, info[kCGWindowOwnerName as String] as? String ?? "app")
        }
        return nil
    }

    /// Brings forward the window being looked at: activates its app, then raises that window.
    func focusWindow(at point: CGPoint) async throws -> String {
        guard let target = Self.windowOwner(at: point),
              let app = NSRunningApplication(processIdentifier: target.pid), let url = app.bundleURL
        else { throw Failure.notHandled }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        _ = try await NSWorkspace.shared.openApplication(at: url, configuration: configuration)
        // Raise the specific window: an app's other window may have been in front.
        let matched = try await Task.detached {
            let appElement = AXUIElementCreateApplication(target.pid)
            if let windows: [AXUIElement] = Accessibility.attribute(appElement, kAXWindowsAttribute) {
                for window in windows {
                    guard let p: AXValue = Accessibility.attribute(window, kAXPositionAttribute),
                          let s: AXValue = Accessibility.attribute(window, kAXSizeAttribute) else { continue }
                    var origin = CGPoint.zero, size = CGSize.zero
                    AXValueGetValue(p, .cgPoint, &origin)
                    AXValueGetValue(s, .cgSize, &size)
                    if abs(origin.x - target.frame.minX) < 2, abs(origin.y - target.frame.minY) < 2, abs(size.width - target.frame.width) < 2 {
                        try Accessibility.raiseWindow(window, pid: target.pid)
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
        if words.last == "beta" { return nil }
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
