import AppKit
import ApplicationServices
import MercuryCore

/// A snapshot of the frontmost window's visible, labelled elements, with the live AX handles
/// needed to act on them.
struct ScreenSnapshot: Sendable {
    let elements: [ScreenElement]
    let handles: [Int: AXHandle]
    let navigationIDs: Set<Int>
    let appName: String
    let windowFrame: CGRect
    let takenAt: Date
    let duration: TimeInterval
    var sourceWindow: AXHandle? = nil
}

/// Walks the frontmost window's accessibility tree. AX calls are synchronous IPC into the
/// target app, so this runs off the main thread with a per-call timeout and an element cap.
enum ElementCollector {
    /// The frontmost app's focused window, or — with `pid` — that app's focused (else main)
    /// window, which works for apps in the background too.
    static func snapshot(pid requested: pid_t? = nil, excludingBundleID: String? = nil) async -> ScreenSnapshot? {
        let app = await MainActor.run { () -> NSRunningApplication? in
            if let requested { return NSRunningApplication(processIdentifier: requested) }
            return NSWorkspace.shared.frontmostApplication
        }
        guard let app else { return nil }
        if let excludingBundleID, app.bundleIdentifier == excludingBundleID { return nil }
        let pid = app.processIdentifier
        let name = app.localizedName ?? "app"
        return await withCheckedContinuation { done in
            DispatchQueue.global(qos: .userInteractive).async {
                var result = collect(pid: pid, appName: name)
                // Chromium/Electron build their tree asynchronously the first time
                // AXManualAccessibility is set, so an almost-empty first read gets one retry.
                if (result?.elements.count ?? 0) < 5 {
                    usleep(300_000)
                    result = collect(pid: pid, appName: name) ?? result
                }
                done.resume(returning: result)
            }
        }
    }

    /// The text box to type into in an app's window — a chat composer, a terminal, a search
    /// field: the one already focused if any, else the lowest wide one (composers sit at the
    /// bottom). Labels don't matter here, so this is its own walk.
    static func textInput(pid: pid_t) async -> (handle: AXHandle, frame: CGRect, focused: Bool)? {
        await withCheckedContinuation { done in
            DispatchQueue.global(qos: .userInteractive).async {
                let appElement = AXUIElementCreateApplication(pid)
                AXUIElementSetMessagingTimeout(appElement, 0.25)
                guard let window: AXUIElement = Accessibility.attribute(appElement, kAXFocusedWindowAttribute)
                        ?? Accessibility.attribute(appElement, kAXMainWindowAttribute)
                else { return done.resume(returning: nil) }
                var found: [(AXUIElement, CGRect, Bool)] = []
                var visited = 0
                func walk(_ element: AXUIElement, _ depth: Int) {
                    guard visited < maxElements, depth < maxDepth else { return }
                    visited += 1
                    let role: String = Accessibility.attribute(element, kAXRoleAttribute) ?? ""
                    if ["AXTextArea", "AXTextField", "AXComboBox"].contains(role), let f = frame(of: element), f.width > 120 {
                        let focused: Bool = Accessibility.attribute(element, kAXFocusedAttribute) ?? false
                        found.append((element, f, focused))
                    }
                    for child in (Accessibility.attribute(element, kAXChildrenAttribute) as [AXUIElement]?) ?? [] {
                        walk(child, depth + 1)
                    }
                }
                walk(window, 0)
                let pick = found.first { $0.2 } ?? found.max { $0.1.maxY < $1.1.maxY }
                done.resume(returning: pick.map { (AXHandle(element: $0.0, snapshotFrame: $0.1, window: window), $0.1, $0.2) })
            }
        }
    }

    private static let maxElements = 4000
    private static let maxDepth = 80
    private static let maxLabelLength = 160

    private static func collect(pid: pid_t, appName: String) -> ScreenSnapshot? {
        let started = Date()
        let appElement = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appElement, 0.25)
        // Chromium and Electron only build their web accessibility tree when asked to.
        AXUIElementSetAttributeValue(appElement, "AXManualAccessibility" as CFString, kCFBooleanTrue)

        guard let window: AXUIElement = Accessibility.attribute(appElement, kAXFocusedWindowAttribute)
                ?? Accessibility.attribute(appElement, kAXMainWindowAttribute),
              let windowFrame = frame(of: window)
        else { return nil }

        var walker = Walker(visible: windowFrame, window: window)
        walker.visit(window, depth: 0)
        return ScreenSnapshot(
            elements: walker.elements,
            handles: walker.handles,
            navigationIDs: walker.navigationIDs,
            appName: appName,
            windowFrame: windowFrame,
            takenAt: Date(),
            duration: Date().timeIntervalSince(started),
            sourceWindow: AXHandle(element: window)
        )
    }

    private struct Walker {
        let visible: CGRect
        let window: AXUIElement
        var navigationIDs: Set<Int> = []
        var elements: [ScreenElement] = []
        var handles: [Int: AXHandle] = [:]
        var visited = 0
        /// Safari reaches some table cells through more than one parent.
        var seen: Set<String> = []

        /// Returns the subtree's text, so a link with no label of its own can be named by the
        /// text inside it ("What Manuel Neuer did in 2014…"), and the frame that text occupies.
        @discardableResult
        mutating func visit(_ element: AXUIElement, depth: Int, inNavigation: Bool = false) -> (text: String, textFrame: CGRect?) {
            guard visited < ElementCollector.maxElements, depth < ElementCollector.maxDepth else { return ("", nil) }
            visited += 1

            let attrs = ElementCollector.attributes(element)
            let role = attrs.role
            let navigation = inNavigation || ["AXSidebar", "AXLandmarkNavigation", "AXSourceList"].contains(attrs.subrole)
                || role == "AXOutline"
            // Prune subtrees that are scrolled out of view. Zero-size groups are often just
            // wrappers, so only prune on a real frame.
            if let frame = attrs.frame, frame.width > 0, frame.height > 0, !frame.intersects(visible) { return ("", nil) }

            var childText: [String] = []
            var textFrame: CGRect?
            for child in attrs.children {
                let result = visit(child, depth: depth + 1, inNavigation: navigation)
                if !result.text.isEmpty { childText.append(result.text) }
                if let f = result.textFrame { textFrame = textFrame.map { $0.union(f) } ?? f }
            }
            let descendantText = childText.joined(separator: " ")

            let own = attrs.label
            let isActionable = ScreenElement(id: 0, role: role, label: "", frame: .zero).isActionable
            let label = ElementCollector.clip(own.isEmpty && isActionable ? descendantText : own)

            var frame = attrs.frame
            if role == "AXStaticText", let f = frame { textFrame = textFrame.map { $0.union(f) } ?? f }
            // Some sites (X) report link frames hundreds of points taller than what's drawn;
            // the text inside is the honest extent for highlighting, clicking and proximity.
            if isActionable, let f = frame, let t = textFrame, f.height > max(80, t.height * 3) {
                frame = t
            }

            // A link 79 pt wide and 1000 pt tall isn't what's drawn; it would only mislead.
            let implausible = frame.map { isActionable && $0.height > 300 && $0.height > $0.width * 6 } ?? false
            if let frame, frame.width > 1, frame.height > 1, !label.isEmpty, role != "AXWindow", !implausible,
               isActionable || role == "AXStaticText" || role == "AXHeading",
               seen.insert("\(role)|\(label)|\(frame)").inserted {
                let id = elements.count + 1
                elements.append(ScreenElement(id: id, role: role, label: label, frame: frame.intersection(visible)))
                if navigation { navigationIDs.insert(id) }
                handles[id] = AXHandle(element: element, snapshotFrame: attrs.frame, window: window)
            }

            // Text bubbles up to the nearest labelled ancestor; actionable nodes consume it.
            if isActionable { return (label, frame) }
            return (own.isEmpty ? descendantText : ElementCollector.clip(own + " " + descendantText), textFrame)
        }
    }

    private struct Attributes {
        var role = ""
        var subrole = ""
        var label = ""
        var frame: CGRect?
        var children: [AXUIElement] = []
    }

    static func matchesControl(_ handle: AXHandle, target: ScreenElement) -> Bool {
        let live = attributes(handle.element)
        guard live.role == target.role, live.frame == handle.snapshotFrame, let owner = handle.window else { return false }
        if !live.label.isEmpty { return clip(live.label) == target.label }
        // Links can derive their accessible name from child text.
        guard let visible = frame(of: owner) else { return false }
        var walker = Walker(visible: visible, window: owner)
        return walker.visit(handle.element, depth: 0).text == target.label
    }

    /// One round trip for everything we need from an element.
    private static func attributes(_ element: AXUIElement) -> Attributes {
        let names = [
            kAXRoleAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute,
            kAXPositionAttribute, kAXSizeAttribute, kAXChildrenAttribute, kAXPlaceholderValueAttribute, kAXSubroleAttribute,
        ] as CFArray
        var values: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(element, names, AXCopyMultipleAttributeOptions(), &values) == .success,
              let array = values as? [Any], array.count == CFArrayGetCount(names)
        else { return Attributes() }

        func string(_ i: Int) -> String {
            (array[i] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        }
        var attrs = Attributes()
        attrs.role = string(0)
        attrs.subrole = string(8)
        // Text fields' values are what the user typed — not a name for the field.
        let isField = ["AXTextField", "AXTextArea", "AXSearchField", "AXComboBox"].contains(attrs.role)
        let candidates = [string(1), string(2), isField ? "" : string(3), string(7)]
        attrs.label = candidates.first(where: { !$0.isEmpty }) ?? ""
        let position = array[4], size = array[5]
        if CFGetTypeID(position as CFTypeRef) == AXValueGetTypeID(), CFGetTypeID(size as CFTypeRef) == AXValueGetTypeID() {
            var p = CGPoint.zero, s = CGSize.zero
            AXValueGetValue(position as! AXValue, .cgPoint, &p)
            AXValueGetValue(size as! AXValue, .cgSize, &s)
            attrs.frame = CGRect(origin: p, size: s)
        }
        attrs.children = (array[6] as? [AXUIElement]) ?? []
        return attrs
    }

    static func frame(of element: AXUIElement) -> CGRect? {
        attributes(element).frame
    }

    private static func clip(_ text: String) -> String {
        let collapsed = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return collapsed.count > maxLabelLength ? String(collapsed.prefix(maxLabelLength)) : collapsed
    }
}
