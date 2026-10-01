import AppKit
import SwiftUI

/// Owns one transparent, click-through panel per display and rebuilds them when the display
/// arrangement changes.
@MainActor
final class OverlayController {
    private let model: AppModel
    private var panels: [NSPanel] = []
    private var screenObserver: NSObjectProtocol?

    init(model: AppModel) {
        self.model = model
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.rebuild() }
        }
        rebuild()
    }

    private func rebuild() {
        panels.forEach { $0.orderOut(nil) }
        panels = NSScreen.screens.map { screen in
            makePanel(for: screen, showsMascot: screen == NSScreen.main)
        }
    }

    private func makePanel(for screen: NSScreen, showsMascot: Bool) -> NSPanel {
        let panel = NSPanel(
            contentRect: screen.frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        // Above normal windows and the Dock, below system alerts.
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]

        let primaryHeight = NSScreen.screens.first?.frame.height ?? screen.frame.height
        let host = NSHostingView(rootView: OverlayView(
            model: model, showsMascot: showsMascot, screenFrame: screen.frame, primaryScreenHeight: primaryHeight
        ))
        // Keep the panel at screen size whatever the SwiftUI content measures.
        host.sizingOptions = []
        host.frame = CGRect(origin: .zero, size: screen.frame.size)
        host.autoresizingMask = [.width, .height]
        panel.contentView = host
        panel.setFrame(screen.frame, display: true)
        panel.orderFrontRegardless()
        return panel
    }
}
