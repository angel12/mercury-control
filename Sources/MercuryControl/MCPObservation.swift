import AppKit
import ApplicationServices
import MercuryMCPKit

/// Deliberately separate from the voice matcher. Never read AXValue, placeholder,
/// selected text, document URLs or aggregate labels from descendants.
enum MCPReader {
    struct Node: Equatable {
        let role: String
        let subrole: String
        let frame: CGRect?
        var hidden = false
    }

    static let controls: Set<String> = [
        "AXButton", "AXCheckBox", "AXRadioButton", "AXLink",
        "AXDisclosureTriangle", "AXTab", "AXSwitch"
    ]
    static let containers: Set<String> = [
        "AXWindow", "AXGroup", "AXToolbar", "AXScrollArea", "AXSplitGroup", "AXTabGroup",
        "AXWebArea", "AXList", "AXRow", "AXCell", "AXTable", "AXOutline", "AXSheet", "AXLayoutArea"
    ]

    static func walk<T>(_ root: T, visible: CGRect, displays: [CGRect]? = nil, inspect: (T) -> Node?,
                        children: (T) -> [T], label: (T, Node) -> String?) -> MCPObservation {
        var result: [MCPObservation.Control] = []
        var visited = 0
        var truncated = false
        let deadline = ContinuousClock.now + .seconds(2)
        func visit(_ element: T, depth: Int, clip: CGRect) {
            guard !truncated else { return }
            guard !Task.isCancelled, visited < 512, depth < 32, result.count < 64, ContinuousClock.now < deadline
            else { truncated = true; return }
            visited += 1
            guard let node = inspect(element), !node.hidden,
                  !node.subrole.localizedCaseInsensitiveContains("secure"),
                  !node.subrole.localizedCaseInsensitiveContains("password") else { return }
            var area = clip
            if let frame = node.frame {
                guard !frame.isEmpty, !frame.isInfinite, frame.origin.x.isFinite, frame.origin.y.isFinite,
                      frame.width.isFinite, frame.height.isFinite else { return }
                area = clip.intersection(frame)
                guard !area.isEmpty, displays?.contains(where: { $0.intersects(area) }) ?? true else { return }
            }
            if controls.contains(node.role) {
                guard let frame = node.frame, !frame.isEmpty, let text = label(element, node) else { return }
                let filtered = text.unicodeScalars.prefix(160).map {
                    CharacterSet.controlCharacters.contains($0) || CharacterSet.illegalCharacters.contains($0) ? " " : String($0)
                }.joined().split(whereSeparator: \.isWhitespace).joined(separator: " ")
                // Limit UTF-8 bytes as well as characters, including combining marks.
                let clean = String(filtered.prefix(96))
                guard !clean.isEmpty, clean.utf8.count <= 192 else { return }
                result.append(.init(role: node.role, label: clean))
                return
            }
            guard containers.contains(node.role) else { return }
            let nodes = children(element)
            for child in nodes.prefix(128) {
                visit(child, depth: depth + 1, clip: area)
                if truncated { break }
            }
            if nodes.count > 128 { truncated = true }
        }
        visit(root, depth: 0, clip: visible)
        return MCPObservation(controls: result, truncated: truncated)
    }

    private static func inspect(_ element: AXUIElement) -> Node? {
        // AX timeouts apply only to this exact object, never to its descendants.
        guard AXUIElementSetMessagingTimeout(element, 0.15) == .success else { return nil }
        let names = [kAXRoleAttribute, kAXSubroleAttribute, kAXPositionAttribute, kAXSizeAttribute, "AXHidden"] as CFArray
        var values: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(element, names, [], &values) == .success,
              let fields = values as? [Any], fields.count == 5, let role = fields[0] as? String else { return nil }
        func optional(_ field: Any) -> Bool {
            guard CFGetTypeID(field as CFTypeRef) == AXValueGetTypeID() else { return false }
            var error = AXError.success
            return AXValueGetValue(field as! AXValue, .axError, &error) &&
                (error == .attributeUnsupported || error == .noValue)
        }
        guard fields[1] is String || optional(fields[1]),
              fields[4] is Bool || optional(fields[4]) else { return nil }
        var origin = CGPoint.zero, size = CGSize.zero
        var frame: CGRect?
        if CFGetTypeID(fields[2] as CFTypeRef) == AXValueGetTypeID(),
           CFGetTypeID(fields[3] as CFTypeRef) == AXValueGetTypeID(),
           AXValueGetValue(fields[2] as! AXValue, .cgPoint, &origin),
           AXValueGetValue(fields[3] as! AXValue, .cgSize, &size) {
            frame = CGRect(origin: origin, size: size)
        }
        return Node(role: role, subrole: fields[1] as? String ?? "", frame: frame, hidden: fields[4] as? Bool ?? false)
    }

    private static func children(_ element: AXUIElement) -> [AXUIElement] {
        var result: CFArray?
        var status = AXUIElementCopyAttributeValues(element, kAXVisibleChildrenAttribute as CFString, 0, 129, &result)
        if status == .attributeUnsupported {
            status = AXUIElementCopyAttributeValues(element, kAXChildrenAttribute as CFString, 0, 129, &result)
        }
        return status == .success ? (result as? [AXUIElement] ?? []) : []
    }

    @MainActor static func observe() async -> MCPReply {
        guard DesktopSession.consoleAvailable(), AXIsProcessTrusted(), let app = NSWorkspace.shared.frontmostApplication,
              VisualWindow.permitsApp(app.bundleIdentifier, pid: app.processIdentifier) else { return .unavailable }
        let pid = app.processIdentifier
        let screens = NSScreen.screens
        guard let top = screens.first?.frame.maxY else { return .unavailable }
        let displays = screens.map { CGRect(x: $0.frame.minX, y: top - $0.frame.maxY,
                                            width: $0.frame.width, height: $0.frame.height) }
        let response = await collect(pid: pid, displays: displays)
        guard DesktopSession.consoleAvailable(), NSWorkspace.shared.frontmostApplication == app else { return .changed }
        return response
    }

    private static func collect(pid: pid_t, displays: [CGRect]) async -> MCPReply {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.15)
        guard let window: AXUIElement = Accessibility.attribute(app, kAXFocusedWindowAttribute),
              belongsTo(window, pid: pid),
              let bounds = inspect(window)?.frame, !bounds.isEmpty, displays.contains(where: { $0.intersects(bounds) })
        else { return .unavailable }
        let snapshot = controls(in: window, bounds: bounds, displays: displays)
        guard let focused: AXUIElement = Accessibility.attribute(app, kAXFocusedWindowAttribute),
              CFEqual(focused, window), inspect(window)?.frame == bounds else { return .changed }
        return .observation(snapshot)
    }

    private static func belongsTo(_ element: AXUIElement, pid: pid_t) -> Bool {
        var owner: pid_t = 0
        return AXUIElementGetPid(element, &owner) == .success && owner == pid
    }

    static func controls(in window: AXUIElement, bounds: CGRect, displays: [CGRect]) -> MCPObservation {
        var pid: pid_t = 0
        guard AXUIElementGetPid(window, &pid) == .success else { return .init(controls: [], truncated: true) }
        return walk(window, visible: bounds, displays: displays, inspect: {
            belongsTo($0, pid: pid) ? inspect($0) : nil
        }, children: children) { element, node in
            guard let owner: AXUIElement = Accessibility.attribute(element, kAXWindowAttribute),
                  CFEqual(owner, window) else { return nil }
            let title: String? = Accessibility.attribute(element, kAXTitleAttribute)
            let label: String? = title?.isEmpty == false ? title : Accessibility.attribute(element, kAXDescriptionAttribute)
            return inspect(element) == node ? label : nil
        }
    }
}
