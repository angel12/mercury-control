import AppKit
import SwiftUI

/// Owns one transparent, click-through panel per display and rebuilds them when the display
/// arrangement changes.
@MainActor
final class OverlayController {
    private let model: AppModel
    private let mascot: MascotState
    private var panels: [NSPanel] = []
    private var screenObserver: NSObjectProtocol?

    init(model: AppModel, mascot: MascotState) {
        self.model = model
        self.mascot = mascot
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
        let layout = DisplayLayout.current
        model.updateOverlayLayout(layout)
        panels.forEach { $0.orderOut(nil) }
        panels = layout.displays.map { makePanel(for: $0, globalFrame: layout.globalFrame(of: $0)) }
    }

    private func makePanel(for screen: DisplayLayout.Display, globalFrame: CGRect) -> NSPanel {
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

        let host = NSHostingView(rootView: OverlayView(
            model: model, mascot: mascot, screenFrame: screen.frame, globalFrame: globalFrame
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
