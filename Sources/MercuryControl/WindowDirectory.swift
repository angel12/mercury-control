import AppKit
import ApplicationServices
import MercuryCore
import MercuryPluginKit

/// Every window of every regular app, read through Accessibility (titles included, which
/// CGWindowList only gives with Screen Recording permission).
enum WindowDirectory {
    struct Window: @unchecked Sendable {
        let app: String
        let pid: pid_t
        let bundleURL: URL?
        let title: String
        let frame: CGRect
        let minimized: Bool
        let element: AXUIElement?
        /// Set when the window came from a plugin's window provider, which can focus it on any workspace.
        var providerID: String?
        var nativeWindowID: CGWindowID?
        var space: String?

        /// What a spoken name is matched against: "Claude Code — mercury-control" etc.
        var label: String { title.isEmpty ? app : "\(title) \(app)" }
    }

    /// The first switched-on plugin's window provider (it sees windows on every workspace, which
    /// Accessibility alone can't). Read per call, so turning a plugin on or off applies at once.
    @MainActor static var provider: (any WindowProvider)? { PluginRegistry.shared.windowProvider }

    private static func currentProvider() async -> (any WindowProvider)? {
        await MainActor.run { provider }
    }

    /// A verification caller must distinguish provider failure from an AX fallback.
    static func providerInventory() async -> [PluginWindow]? {
        guard let provider = await currentProvider() else { return nil }
        return await ask("windows", { await provider.windows() }) ?? nil
    }

    static func all() async -> [Window] {
        if let windows = await providerInventory(), !windows.isEmpty {
            return await providerWindows(windows)
        }
        return await axWindows()
    }

    /// Speech recognition can split letter-number names, e.g. “T three Code”.
    /// Keep this separate from fuzzy app launching and message destinations.
    static func appKey(_ name: String) -> String {
        var words = CommandParser.appNameWords(name)
        let digits = ["zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine"]
        if words.count >= 2, ["tea", "tee"].contains(words[0]),
           digits.contains(words[1]) || Int(words[1]) != nil { words[0] = "t" }
        for i in words.indices where i > 0 && words[i - 1].count == 1 {
            if let digit = digits.firstIndex(of: words[i]) { words[i] = String(digit) }
        }
        return words.joined()
    }

    static func isBeta(_ name: String) -> Bool { CommandParser.normalizedWords(name).last == "beta" }

    /// An app the whole phrase names, without guessing from part of it: “text field” isn't
    /// TextEdit and “password” isn't Passwords. Stable apps win unless the request says beta.
    static func namedApp(_ name: String, in apps: [String]) -> String? {
        let key = appKey(name)
        guard !key.isEmpty else { return nil }
        if let exact = apps.first(where: { appKey($0) == key }) { return exact }
        let words = CommandParser.normalizedWords(name)
        if words.count > 1, ["app", "application"].contains(words.last) {
            return namedApp(words.dropLast().joined(separator: " "), in: apps)
        }
        let editions = isBeta(name) ? [apps.filter(isBeta)] : [apps.filter { !isBeta($0) }, apps.filter(isBeta)]
        for apps in editions {
            if let match = FuzzyMatcher.bestMatch(for: name, in: apps, label: { $0 }, threshold: 0.9) { return match.item }
        }
        return nil
    }

    /// Compared the way on-screen matching reads labels (“T three” is “T3”), so that
    /// yielding to a control means it can be clicked. Page text doesn't count.
    static func shows(_ label: String, in visible: [ScreenElement]) -> Bool {
        func words(_ text: String) -> [String] {
            ElementResolver.words(CommandParser.appNameWords(text).joined(separator: " "))
        }
        let wanted = words(label)
        return visible.contains { $0.isActionable && words($0.label) == wanted }
    }

    enum Route {
        case standard
        case ambiguous
        case focus(Window, allowActivation: Bool)
    }

    static func route(_ command: Command, query: String, windows: [Window], installed: [String],
                      visible: [ScreenElement] = [], controlLabel: String? = nil) -> Route {
        let spoken = appKey(query)
        guard !spoken.isEmpty else { return .standard }
        if let controlLabel, shows(controlLabel, in: visible) { return .standard }
        if case .focusWindow = command {
            let titles = windows.filter { CommandParser.appNameWords($0.title) == CommandParser.appNameWords(query) }
            if titles.count > 1 { return .ambiguous }
            if let title = titles.first { return .focus(title, allowActivation: false) }
        }
        var matches = windows.filter { appKey($0.app) == spoken }
        // A stable installation takes precedence even if only the beta is open.
        if matches.isEmpty, !isBeta(query),
           !installed.contains(where: { appKey($0) == spoken }) {
            matches = windows.filter {
                isBeta($0.app) && appKey($0.app) == spoken + "beta"
            }
        }
        if matches.count > 1 { return .ambiguous }
        guard let match = matches.first else {
            // Reuse this inventory for titles and partial app names (“Word”).
            // Equal scores must not be decided by the provider's enumeration order.
            guard case .focusWindow = command else { return .standard }
            let stable = (installed + windows.map(\.app)).contains { !isBeta($0) && FuzzyMatcher.score(query, $0) * 0.9 >= 0.75 }
            let scored = windows.map { window in
                let eligible = isBeta(window.app) == isBeta(query) || (isBeta(window.app) && !stable)
                return (window, max(FuzzyMatcher.score(query, window.title),
                                    eligible ? FuzzyMatcher.score(query, window.app) * 0.9 : 0))
            }
            guard let best = scored.map(\.1).max(), best >= 0.75 else { return .standard }
            let winners = scored.filter { $0.1 == best }
            guard winners.count == 1, let winner = winners.first else { return .ambiguous }
            return .focus(winner.0, allowActivation: false)
        }
        if case .other = command, shows(query, in: visible) { return .standard }
        return .focus(match, allowActivation: true)
    }

    /// App activation is safe only for an unambiguous app request. Never
    /// substitute a different window for a specific title or a message target.
    @MainActor
    static func focusSelected(_ window: Window, allowActivation: Bool,
                              focusWindow: (Window) async throws -> Void = focus,
                              activate: (URL) async throws -> Void = { url in
                                  _ = try await NSWorkspace.shared.openApplication(at: url, configuration: .init())
                              }) async throws {
        do { try await focusWindow(window) }
        catch ActionExecutor.Failure.focusLost {
            guard allowActivation, !Task.isCancelled, window.providerID != nil, let url = window.bundleURL else { throw ActionExecutor.Failure.focusLost }
            try ActionExecutor.checkInput()
            try await activate(url)
        }
    }

    /// Resolve the sidebar's owning window, even if another window of the
    /// same process appears first in the provider's list.
    static func sessionWindow(pid: pid_t, handle: AXHandle) async -> Window? {
        guard let inventory = await providerInventory() else { return nil }
        let candidates = await providerWindows(inventory.filter { $0.pid == pid })
        return await Task.detached {
            guard let owner = handle.window,
                  let title: String = Accessibility.attribute(owner, kAXTitleAttribute),
                  let windows: [AXUIElement] = Accessibility.attribute(AXUIElementCreateApplication(pid), kAXWindowsAttribute),
                  windows.contains(where: { CFEqual($0, owner) }) else { return nil }
            let titles: [String?] = windows.map { Accessibility.attribute($0, kAXTitleAttribute) }
            return sessionWindow(pid: pid, title: title, axTitles: titles, candidates: candidates)
        }.value
    }

    static func sessionWindow(pid: pid_t, title: String, axTitles: [String?], candidates: [Window]) -> Window? {
        guard !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !axTitles.contains(nil), axTitles.filter({ $0 == title }).count == 1 else { return nil }
        let matches = candidates.filter { $0.pid == pid && $0.title == title }
        guard matches.count == 1, let match = matches.first, match.providerID != nil else { return nil }
        return match
    }

    /// A provider query can complete before AX catches up. Consult WindowServer
    /// directly after the AX read, without waiting for another CLI round trip.
    static func frontWindowID(pid: pid_t) -> CGWindowID? {
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
              let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                    kCGNullWindowID) as? [[String: Any]] else { return nil }
        return frontWindowID(pid: pid, windows: list)
    }

    static func frontWindowID(pid: pid_t, windows: [[String: Any]]) -> CGWindowID? {
        for window in windows where window[kCGWindowOwnerPID as String] as? pid_t == pid
            && window[kCGWindowLayer as String] as? Int == 0 {
            return window[kCGWindowNumber as String] as? CGWindowID
        }
        return nil
    }

    static func focusedSpace() async -> String? {
        guard let provider = await currentProvider() else { return nil }
        return await ask("focusedSpace", { await provider.focusedSpace() }) ?? nil
    }

    static func focusedWindowID() async -> String? {
        guard let provider = await currentProvider() else { return nil }
        return await ask("focusedWindowID", { await provider.focusedWindowID() }) ?? nil
    }

    /// Provider calls normally take tens of milliseconds and hold up "another X" and "talk to";
    /// past this, the provider counts as unavailable and Accessibility takes over.
    private static let providerTimeout: Duration = .seconds(2)
    private static let log = Log("windows")

    /// The provider's answer, or nil if it doesn't answer in time.
    private static func ask<T: Sendable>(_ call: String, _ work: @escaping @Sendable () async -> T) async -> T? {
        if let answer = await PluginRunner.withTimeout(providerTimeout, work) { return answer }
        log.error("Window provider didn't answer \(call) within \(providerTimeout)")
        return nil
    }

    private static func providerWindows(_ windows: [PluginWindow]) async -> [Window] {
        let urls = await MainActor.run {
            Dictionary(NSWorkspace.shared.runningApplications.map { ($0.processIdentifier, $0.bundleURL) }, uniquingKeysWith: { a, _ in a })
        }
        return windows.map { w in
            Window(app: w.app, pid: w.pid, bundleURL: urls[w.pid] ?? nil, title: w.title, frame: .zero,
                   minimized: false, element: nil, providerID: w.id, nativeWindowID: w.nativeWindowID, space: w.space)
        }
    }

    private static func axWindows() async -> [Window] {
        let apps = await MainActor.run {
            NSWorkspace.shared.runningApplications
                .filter { $0.activationPolicy == .regular && $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }
                .map { ($0.processIdentifier, $0.localizedName ?? "App", $0.bundleURL) }
        }
        return await withCheckedContinuation { done in
            DispatchQueue.global(qos: .userInteractive).async {
                done.resume(returning: apps.flatMap { windows(pid: $0.0, app: $0.1, bundleURL: $0.2) })
            }
        }
    }

    private static func windows(pid: pid_t, app: String, bundleURL: URL?) -> [Window] {
        let appElement = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appElement, 0.2) // a hung app mustn't stall the lookup
        guard let elements: [AXUIElement] = Accessibility.attribute(appElement, kAXWindowsAttribute) else { return [] }
        return elements.compactMap { element in
            let role: String? = Accessibility.attribute(element, kAXRoleAttribute)
            let subrole: String? = Accessibility.attribute(element, kAXSubroleAttribute)
            guard role == kAXWindowRole as String, subrole != "AXSystemDialog" else { return nil }
            let title: String = Accessibility.attribute(element, kAXTitleAttribute) ?? ""
            let minimized: Bool = Accessibility.attribute(element, kAXMinimizedAttribute) ?? false
            var frame = CGRect.zero
            if let p: AXValue = Accessibility.attribute(element, kAXPositionAttribute),
               let s: AXValue = Accessibility.attribute(element, kAXSizeAttribute) {
                AXValueGetValue(p, .cgPoint, &frame.origin)
                AXValueGetValue(s, .cgSize, &frame.size)
            }
            guard frame.width > 80, frame.height > 60 || minimized else { return nil } // skip palettes, tooltips
            return Window(app: app, pid: pid, bundleURL: bundleURL, title: title, frame: frame, minimized: minimized, element: element, providerID: nil, space: nil)
        }
    }

    /// Activates the window's app and brings that exact window to the front (un-minimising it).
    @MainActor
    static func focus(_ window: Window) async throws {
        try ActionExecutor.checkInput()
        let token = InputInterlock.current
        if let id = window.providerID, let provider, await ask("focus", { await provider.focus(windowID: id) }) == true {
            return
        }
        guard let element = window.element else { throw ActionExecutor.Failure.focusLost }
        let handle = AXHandle(element: element)
        let useDriver = UserDefaults.standard.bool(forKey: CuaDriver.focus) && !window.minimized
        let matches = useDriver ? ActionExecutor.visibleWindows(pid: window.pid).filter { $0.frame == window.frame } : []
        if !matches.isEmpty {
            guard matches.count == 1, let target = matches.first else { throw CuaDriver.Failure.stale }
            try await ActionExecutor.focusWithDriver(target) {
                guard ElementCollector.frame(of: handle.element) == window.frame,
                      let title: String = Accessibility.attribute(handle.element, kAXTitleAttribute),
                      title == window.title else { return false }
                return ActionExecutor.visibleWindows(pid: window.pid).filter { $0.frame == window.frame } == [target]
            }
            return
        }
        try ActionExecutor.checkInput()
        if window.minimized {
            let status = try await Task.detached {
                try token?.check()
                return AXUIElementSetAttributeValue(handle.element, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
            }.value
            guard status == .success else { throw ActionExecutor.Failure.focusLost }
        }
        try ActionExecutor.checkInput()
        if let url = window.bundleURL {
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = true
            _ = try await NSWorkspace.shared.openApplication(at: url, configuration: configuration)
        }
        try await Task.detached {
            try Accessibility.raiseWindow(handle.element, pid: window.pid, token: token)
        }.value
    }
}
