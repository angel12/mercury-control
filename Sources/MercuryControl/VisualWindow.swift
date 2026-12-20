import AppKit
import MercuryCore
import ScreenCaptureKit
import UniformTypeIdentifiers

/// The selected server, native window and original AX window must all remain
/// the same from the initial Accessibility observation through confirmation.
struct VisualWindow: Sendable {
    let endpoint: ModelEndpoint
    let window: CuaDriver.Window
    let source: AXHandle
    let session: DesktopSession
    let generation: UUID
    let layout: DisplayLayout

    @MainActor static func bind(_ snapshot: ScreenSnapshot, endpoint: ModelEndpoint, session: DesktopSession,
                                layout: DisplayLayout) async throws -> Self {
        guard session.available, !layout.displays.isEmpty, layout == .current else { throw VisualFailure.stale }
        guard layout.canShowWindow(snapshot.windowFrame) else { throw VisualFailure.offscreen }
        let generation = session.generation
        guard endpoint.allowsCapture else { throw VisualFailure.unavailable }
        guard CGPreflightScreenCaptureAccess() else { throw VisualFailure.permission }
        guard let source = snapshot.sourceWindow, let window = await ActionExecutor.driverWindow(at: nil),
              window.frame == snapshot.windowFrame else { throw VisualFailure.stale }
        let context = Self(endpoint: endpoint, window: window, source: source, session: session, generation: generation, layout: layout)
        guard await context.current() else { throw VisualFailure.stale }
        return context
    }

    static func permitsApp(_ bundle: String?, pid: pid_t) -> Bool {
        guard pid != getpid(), let id = bundle?.lowercased(), !id.isEmpty else { return false }
        let restricted = ["com.apple.loginwindow", "com.apple.screensaver.engine", "com.apple.passwords", "com.apple.keychainaccess", "com.apple.securityagent",
                          "com.apple.localauthentication", "com.1password", "com.agilebits", "com.bitwarden",
                          "com.lastpass", "com.dashlane", "org.keepassxc", "me.proton.pass"]
        return !restricted.contains { id == $0 || id.hasPrefix($0 + ".") }
    }

    func current() async -> Bool {
        guard !Task.isCancelled, InputInterlock.current?.stopped != true, await session.permits(generation),
              Self.permitsApp(NSRunningApplication(processIdentifier: window.pid)?.bundleIdentifier, pid: window.pid),
              await LlamaServerRuntime.shared.visualEndpoint == endpoint, CGPreflightScreenCaptureAccess(),
              await ActionExecutor.driverWindow(at: nil) == window else { return false }
        let app = AXUIElementCreateApplication(window.pid)
        guard let focused: AXUIElement = Accessibility.attribute(app, kAXFocusedWindowAttribute),
              CFEqual(focused, source.element),
              let input: AXUIElement = Accessibility.attribute(app, kAXFocusedUIElementAttribute),
              let role: String = Accessibility.attribute(input, kAXRoleAttribute),
              role != "AXSecureTextField",
              (Accessibility.attribute(input, kAXSubroleAttribute) as String?) != "AXSecureTextField"
        else { return false }
        return await MainActor.run { session.permits(generation) && layout == .current }
    }

    func capture() async throws -> VisualFrame {
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
            guard let target = content.windows.first(where: { $0.windowID == window.id }),
                  target.owningApplication?.processID == window.pid, target.frame == window.frame,
                  await current() else { throw VisualFailure.stale }
            let filter = SCContentFilter(desktopIndependentWindow: target)
            let config = SCStreamConfiguration()
            let scale = min(CGFloat(filter.pointPixelScale), 1600 / max(window.frame.width, window.frame.height))
            config.width = max(1, Int((window.frame.width * scale).rounded()))
            config.height = max(1, Int((window.frame.height * scale).rounded()))
            config.scalesToFit = true
            config.showsCursor = false
            config.ignoreShadowsSingleWindow = true
            let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
            guard image.width == config.width, image.height == config.height,
                  abs(CGFloat(image.width) - window.frame.width * scale) <= 1,
                  abs(CGFloat(image.height) - window.frame.height * scale) <= 1 else { throw VisualFailure.capture }
            let bytes = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(bytes, UTType.png.identifier as CFString, 1, nil)
            else { throw VisualFailure.capture }
            CGImageDestinationAddImage(destination, image, nil)
            guard CGImageDestinationFinalize(destination) else { throw VisualFailure.capture }
            return VisualFrame(bounds: window.frame, width: image.width, height: image.height, png: bytes as Data)
        } catch let failure as VisualFailure { throw failure }
        catch { throw VisualFailure.capture }
    }

    struct Control: Sendable, Equatable {
        let handle: AXHandle
        let role: String
        let labels: [String]
        static func == (lhs: Self, rhs: Self) -> Bool {
            CFEqual(lhs.handle.element, rhs.handle.element) && lhs.role == rhs.role &&
            lhs.handle.snapshotFrame == rhs.handle.snapshotFrame && lhs.labels == rhs.labels
        }
    }

    struct Hit: Sendable {
        let handle: AXHandle
        let role: String
        let title: String?
        let description: String?
        var control: Control?

        var effect: String {
            // Only display recognized risk words. Raw screen text is not
            // trusted prompt content and should not enter confirmation logs.
            let labels = (control?.labels ?? []) + [title, description].compactMap { $0 }
            let words = CommandParser.normalizedWords(labels.joined(separator: " "))
            return RiskPolicy.actionRisk(words: words).map { "may \($0)" } ?? "effect unknown"
        }

        func matches(_ other: Hit) -> Bool {
            guard let window = handle.window, let liveWindow = other.handle.window else { return false }
            return CFEqual(window, liveWindow) && CFEqual(handle.element, other.handle.element)
                && handle.snapshotFrame == other.handle.snapshotFrame && role == other.role
                && title == other.title && description == other.description && control == other.control
        }
    }

    /// The hit can be an image inside a button. Bind approval to both.
    private func enclosingControl(_ element: AXUIElement, at point: CGPoint) throws -> Control? {
        var node = element
        for _ in 0..<8 {
            if CFEqual(node, source.element) { break }
            guard let owner: AXUIElement = Accessibility.attribute(node, kAXWindowAttribute),
                  CFEqual(owner, source.element),
                  let role: String = Accessibility.attribute(node, kAXRoleAttribute),
                  role != "AXSecureTextField",
                  (Accessibility.attribute(node, kAXSubroleAttribute) as String?) != "AXSecureTextField"
            else { throw VisualFailure.stale }
            var actions: CFArray?
            if AXUIElementCopyActionNames(node, &actions) == .success,
               (actions as? [String])?.contains(kAXPressAction as String) == true {
                guard let frame = ElementCollector.frame(of: node), frame.contains(point) else { throw VisualFailure.stale }
                let names = [kAXTitleAttribute, kAXDescriptionAttribute, kAXHelpAttribute]
                let labels: [String] = names.compactMap { Accessibility.attribute(node, $0) }
                return Control(handle: AXHandle(element: node, snapshotFrame: frame, window: owner),
                               role: role, labels: labels)
            }
            guard let parent: AXUIElement = Accessibility.attribute(node, kAXParentAttribute) else { break }
            node = parent
        }
        return nil
    }

    func hit(at point: CGPoint) async throws -> Hit {
        guard await current(), let owner = await ActionExecutor.windowOwner(at: point),
              owner.pid == window.pid, owner.id == window.id, owner.frame == window.frame else { throw VisualFailure.stale }
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(point.x), Float(point.y), &hit) == .success,
              let hit, let parent: AXUIElement = Accessibility.attribute(hit, kAXWindowAttribute),
              CFEqual(source.element, parent),
              let role: String = Accessibility.attribute(hit, kAXRoleAttribute),
              role != "AXSecureTextField", (Accessibility.attribute(hit, kAXSubroleAttribute) as String?) != "AXSecureTextField",
              let frame = ElementCollector.frame(of: hit), frame.contains(point) else { throw VisualFailure.stale }
        return Hit(handle: AXHandle(element: hit, snapshotFrame: frame, window: parent),
                   role: role, title: Accessibility.attribute(hit, kAXTitleAttribute),
                   description: Accessibility.attribute(hit, kAXDescriptionAttribute),
                   control: try enclosingControl(hit, at: point))
    }
}
