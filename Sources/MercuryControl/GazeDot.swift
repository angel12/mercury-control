import AppKit

/// The red "where you're looking" dot. A tiny panel moved directly, rather than a view inside
/// the full-screen overlay, so following the gaze at 30 Hz doesn't redraw the whole screen.
@MainActor
final class GazeDot {
    private let tracker: GazeTracker
    private let panel: NSPanel
    private var timer: Timer?
    private let size: CGFloat = 16

    var visible: Bool = UserDefaults.standard.bool(forKey: "gazeDotVisible") {
        didSet {
            UserDefaults.standard.set(visible, forKey: "gazeDotVisible")
            updateTimer()
        }
    }

    init(tracker: GazeTracker) {
        self.tracker = tracker
        panel = NSPanel(contentRect: CGRect(x: 0, y: 0, width: size, height: size),
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        let dot = NSView(frame: panel.contentLayoutRect)
        dot.wantsLayer = true
        dot.layer?.backgroundColor = NSColor.systemRed.withAlphaComponent(0.75).cgColor
        dot.layer?.cornerRadius = size / 2
        dot.layer?.borderColor = NSColor.white.withAlphaComponent(0.8).cgColor
        dot.layer?.borderWidth = 1.5
        panel.contentView = dot

        observeState()
    }

    private func observeState() {
        withObservationTracking {
            _ = tracker.state
        } onChange: { [weak self] in
            Task { @MainActor in self?.observeState() }
        }
        updateTimer()
    }

    private func updateTimer() {
        timer?.invalidate()
        timer = nil
        update()
        guard visible, tracker.state == .tracking else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.update() }
        }
    }

    private func update() {
        guard visible, let gaze = tracker.current(maxAge: 0.5) else {
            if panel.isVisible { panel.orderOut(nil) }
            return
        }
        // Global top-left → Cocoa bottom-left, relative to the primary display.
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        panel.setFrameOrigin(CGPoint(x: gaze.point.x - size / 2, y: primaryHeight - gaze.point.y - size / 2))
        if !panel.isVisible { panel.orderFrontRegardless() }
    }
}
