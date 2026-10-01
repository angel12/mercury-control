import AppKit
import ApplicationServices
import MercuryCore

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
        let element: AXUIElement

        /// What a spoken name is matched against: "Claude Code — mercury-control" etc.
        var label: String { title.isEmpty ? app : "\(title) \(app)" }
    }

    static func all() async -> [Window] {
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
            return Window(app: app, pid: pid, bundleURL: bundleURL, title: title, frame: frame, minimized: minimized, element: element)
        }
    }

    /// Activates the window's app and brings that exact window to the front (un-minimising it).
    @MainActor
    static func focus(_ window: Window) async throws {
        if window.minimized {
            AXUIElementSetAttributeValue(window.element, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
        }
        if let url = window.bundleURL {
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = true
            _ = try await NSWorkspace.shared.openApplication(at: url, configuration: configuration)
        }
        AXUIElementPerformAction(window.element, kAXRaiseAction as CFString)
        AXUIElementSetAttributeValue(window.element, kAXMainAttribute as CFString, kCFBooleanTrue)
        AXUIElementSetAttributeValue(window.element, kAXFocusedAttribute as CFString, kCFBooleanTrue)
    }
}
