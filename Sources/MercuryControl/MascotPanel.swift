import AppKit
import MercuryCore
import Observation
import SwiftUI

/// Where the mascot sits and what clicking it does. Shared by the mascot's own panel (which
/// moves it) and the overlay (which hangs the caption and speech bubbles off it).
@MainActor
@Observable
final class MascotState {
    enum ClickAction: String, CaseIterable, Identifiable {
        case none, toggleMute, openSettings, recentActions, runCommand

        var id: Self { self }

        var title: String {
            switch self {
            case .none: "Do nothing"
            case .toggleMute: "Mute / unmute"
            case .openSettings: "Open Settings"
            case .recentActions: "Show Recent Actions"
            case .runCommand: "Run a command"
            }
        }
    }

    static let size = CGSize(width: 88, height: 88)

    /// The mascot's frame in Cocoa global coordinates (bottom-left origin of the primary display).
    private(set) var frame: CGRect

    var clickAction: ClickAction = ClickAction(rawValue: UserDefaults.standard.string(forKey: "mascotClickAction") ?? "") ?? .toggleMute {
        didSet { UserDefaults.standard.set(clickAction.rawValue, forKey: "mascotClickAction") }
    }
    /// What "Run a command" runs, as if spoken: "scroll down", "switch to Safari"…
    var clickCommand: String = UserDefaults.standard.string(forKey: "mascotClickCommand") ?? "" {
        didSet { UserDefaults.standard.set(clickCommand, forKey: "mascotClickCommand") }
    }

    init() {
        let saved = UserDefaults.standard.array(forKey: "mascotOrigin") as? [Double]
        let origin = saved.flatMap { $0.count == 2 ? CGPoint(x: $0[0], y: $0[1]) : nil }
        frame = CGRect(origin: origin ?? Self.defaultOrigin, size: Self.size)
        fitToScreens()
    }

    /// Muted normally hides the mascot, but not when clicking it is the way back.
    func isVisible(for status: AssistantStatus) -> Bool {
        status.showsMascot || clickAction == .toggleMute
    }

    /// Moves the mascot, kept fully on the display nearest its centre.
    func move(to origin: CGPoint, save: Bool) {
        frame.origin = Self.clamped(origin)
        if save { self.save() }
    }

    func resetPosition() {
        UserDefaults.standard.removeObject(forKey: "mascotOrigin")
        frame.origin = Self.defaultOrigin
    }

    /// After a display change: keep the spot if its display is still there, else go home.
    func fitToScreens() {
        let center = CGPoint(x: frame.midX, y: frame.midY)
        if NSScreen.screens.contains(where: { $0.frame.contains(center) }) {
            frame.origin = Self.clamped(frame.origin)
        } else {
            frame.origin = Self.defaultOrigin
        }
    }

    private func save() {
        UserDefaults.standard.set([Double(frame.minX), Double(frame.minY)], forKey: "mascotOrigin")
    }

    /// Bottom-right of the main display, where the mascot has always lived.
    private static var defaultOrigin: CGPoint {
        let screen = (NSScreen.main ?? NSScreen.screens.first)?.frame ?? .zero
        return CGPoint(x: screen.maxX - 36 - size.width, y: screen.minY + 28)
    }

    private static func clamped(_ origin: CGPoint) -> CGPoint {
        let center = CGPoint(x: origin.x + size.width / 2, y: origin.y + size.height / 2)
        let nearest = NSScreen.screens.min { distance(center, $0.frame) < distance(center, $1.frame) }
        guard let bounds = nearest?.frame else { return origin }
        return CGPoint(x: min(max(origin.x, bounds.minX), bounds.maxX - size.width),
                       y: min(max(origin.y, bounds.minY), bounds.maxY - size.height))
    }

    private static func distance(_ point: CGPoint, _ rect: CGRect) -> CGFloat {
        let dx = max(rect.minX - point.x, 0, point.x - rect.maxX)
        let dy = max(rect.minY - point.y, 0, point.y - rect.maxY)
        return hypot(dx, dy)
    }
}

/// The mascot's own small panel. Unlike the full-screen overlay it takes mouse events: drag to
/// move, click for the assigned action, right-click for a menu. It never activates the app, so
/// the front window stays front (and "Run a command" acts on it).
@MainActor
final class MascotController {
    private let model: AppModel
    private let mascot: MascotState
    private let showSettings: (SettingsWindowController.Tab) -> Void
    private let panel: NSPanel
    private var screenObserver: NSObjectProtocol?

    init(model: AppModel, mascot: MascotState, showSettings: @escaping (SettingsWindowController.Tab) -> Void) {
        self.model = model
        self.mascot = mascot
        self.showSettings = showSettings

        panel = NSPanel(contentRect: mascot.frame, styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        // Just above the overlay, so it's never drawn underneath a bubble.
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]

        let content = MascotMouseView(frame: CGRect(origin: .zero, size: MascotState.size))
        let host = NSHostingView(rootView: MascotPanelContent(model: model))
        host.sizingOptions = []
        host.frame = content.bounds
        host.autoresizingMask = [.width, .height]
        content.addSubview(host)
        panel.contentView = content

        content.onDrag = { [mascot] origin in mascot.move(to: origin, save: false) }
        content.onDragEnd = { [mascot] in mascot.move(to: mascot.frame.origin, save: true) }
        content.onClick = { [weak self] in self?.performClick() }
        content.makeMenu = { [weak self] in self?.makeMenu() }

        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [mascot] _ in
            MainActor.assumeIsolated { mascot.fitToScreens() }
        }
        observe()
    }

    /// Re-applies position and visibility whenever the mascot moves or the status changes.
    private func observe() {
        withObservationTracking {
            apply()
        } onChange: { [weak self] in
            Task { @MainActor in self?.observe() }
        }
    }

    private func apply() {
        if panel.frame != mascot.frame { panel.setFrame(mascot.frame, display: true) }
        // This separate panel sits above both the marker and its prompt.
        if model.visualMarker {
            if panel.isVisible { panel.orderOut(nil) }
            return
        }
        let visible = mascot.isVisible(for: model.status)
        if visible, !panel.isVisible || panel.alphaValue < 1 {
            if !panel.isVisible { panel.alphaValue = 0 }
            panel.orderFrontRegardless()
            NSAnimationContext.runAnimationGroup { $0.duration = 0.2; panel.animator().alphaValue = 1 }
        } else if !visible, panel.isVisible {
            NSAnimationContext.runAnimationGroup { $0.duration = 0.2; panel.animator().alphaValue = 0 } completionHandler: {
                MainActor.assumeIsolated { [self] in
                    if !mascot.isVisible(for: model.status) { panel.orderOut(nil) }
                }
            }
        }
    }

    private func performClick() {
        switch mascot.clickAction {
        case .none: break
        case .toggleMute: model.send(.toggleMute)
        case .openSettings: showSettings(.general)
        case .recentActions: showSettings(.history)
        case .runCommand:
            let command = mascot.clickCommand.trimmingCharacters(in: .whitespacesAndNewlines)
            if command.isEmpty { showSettings(.general) } else { model.simulateTranscript(command) }
        }
    }

    private func makeMenu() -> NSMenu {
        let menu = NSMenu()
        menu.addItem(ClosureMenuItem(model.status.isMuted ? "Unmute" : "Mute") { [model] in model.send(.toggleMute) })

        let whenClicked = NSMenu()
        for action in MascotState.ClickAction.allCases {
            let item = ClosureMenuItem(action.title) { [weak self] in
                guard let self else { return }
                mascot.clickAction = action
                if action == .runCommand, mascot.clickCommand.trimmingCharacters(in: .whitespaces).isEmpty {
                    showSettings(.general)
                }
            }
            item.state = mascot.clickAction == action ? .on : .off
            whenClicked.addItem(item)
        }
        let whenClickedItem = NSMenuItem(title: "When Clicked", action: nil, keyEquivalent: "")
        whenClickedItem.submenu = whenClicked
        menu.addItem(whenClickedItem)

        menu.addItem(ClosureMenuItem("Reset Position") { [mascot] in mascot.resetPosition() })
        menu.addItem(.separator())
        menu.addItem(ClosureMenuItem("Settings…") { [weak self] in self?.showSettings(.general) })
        return menu
    }
}

private struct MascotPanelContent: View {
    let model: AppModel

    var body: some View {
        MascotView(status: model.status)
    }
}

/// Turns presses on the mascot into a click or a drag. Takes every hit itself so the SwiftUI
/// view inside never sees the mouse.
private final class MascotMouseView: NSView {
    var onClick: () -> Void = {}
    var onDrag: (CGPoint) -> Void = { _ in }
    var onDragEnd: () -> Void = {}
    var makeMenu: () -> NSMenu? = { nil }

    /// Movement under this many points is still a click.
    private let dragThreshold: CGFloat = 4
    private var press: (mouse: CGPoint, origin: CGPoint)?
    private var dragging = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func hitTest(_ point: NSPoint) -> NSView? {
        super.hitTest(point) == nil ? nil : self
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseEntered(with event: NSEvent) { NSCursor.openHand.set() }

    override func mouseExited(with event: NSEvent) {
        if !dragging { NSCursor.arrow.set() }
    }

    override func mouseDown(with event: NSEvent) {
        // ⌃-click is a right-click on the Mac; it opens the menu rather than running the action.
        if event.modifierFlags.contains(.control) {
            if let menu = makeMenu() { NSMenu.popUpContextMenu(menu, with: event, for: self) }
            return
        }
        guard let window else { return }
        press = (NSEvent.mouseLocation, window.frame.origin)
        dragging = false
    }

    override func mouseDragged(with event: NSEvent) {
        guard let press else { return }
        let mouse = NSEvent.mouseLocation
        let dx = mouse.x - press.mouse.x, dy = mouse.y - press.mouse.y
        if !dragging {
            guard hypot(dx, dy) >= dragThreshold else { return }
            dragging = true
            NSCursor.closedHand.set()
        }
        onDrag(CGPoint(x: press.origin.x + dx, y: press.origin.y + dy))
    }

    override func mouseUp(with event: NSEvent) {
        defer {
            press = nil
            dragging = false
        }
        guard press != nil else { return }
        if dragging {
            onDragEnd()
            NSCursor.openHand.set()
        } else {
            onClick()
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? { makeMenu() }
}

/// An NSMenuItem that runs a closure, so menus don't need an @objc target.
private final class ClosureMenuItem: NSMenuItem {
    private let handler: () -> Void

    init(_ title: String, handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(run), keyEquivalent: "")
        target = self
    }

    required init(coder: NSCoder) { fatalError("init(coder:) is not used") }

    @objc private func run() { handler() }
}
