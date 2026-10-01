import AppKit
import MercuryCore
import Observation
import SwiftUI

/// Full-screen gaze calibration on the main display: 9 targets to fit, then 4 to measure the
/// error. Esc cancels.
@MainActor
final class CalibrationController {
    @MainActor @Observable
    final class Progress {
        var target: CGPoint?
        var collecting = false
        var phase = "Look at each dot until it disappears. Keep your head still."
        var result: String?
    }

    private let tracker: GazeTracker
    private var window: NSWindow?
    private let progress = Progress()
    private var task: Task<Void, Never>?
    private var keyMonitor: Any?

    init(tracker: GazeTracker) {
        self.tracker = tracker
    }

    func run() {
        guard window == nil, tracker.beginCalibration(), let screen = NSScreen.screens.first else { return }
        let window = KeyableWindow(contentRect: screen.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.level = .screenSaver
        window.backgroundColor = .black
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: CalibrationView(progress: progress, size: screen.frame.size))
        window.setFrame(screen.frame, display: true)
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
        self.window = window
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == 53 { self?.cancel(); return nil } // Esc
            return event
        }
        task = Task { await sequence() }
    }

    private func sequence() async {
        let screen = GazeTracker.calibrationScreen()
        try? await Task.sleep(for: .seconds(1.5)) // read the instructions
        var samples: [(CGPoint, [[Double]])] = []
        for target in CalibrationLayout.calibrationPoints(in: screen) {
            guard let frames = await show(target, settle: 0.8, collect: 1.2) else { return }
            samples.append((target, frames))
        }
        progress.phase = "Checking accuracy…"
        var validation: [(CGPoint, [[Double]])] = []
        for target in CalibrationLayout.validationPoints(in: screen) {
            guard let frames = await show(target, settle: 0.8, collect: 1.0) else { return }
            validation.append((target, frames))
        }
        progress.target = nil
        progress.phase = "Fitting…"
        if let error = await tracker.finishCalibration(samples: samples, validation: validation) {
            let percent = 100 * error / hypot(screen.width, screen.height)
            progress.result = String(format: "Done — about %.0f pt off on average (%.1f%% of the screen).", error, percent)
        } else {
            progress.result = "Calibration failed: the camera couldn't see your eyes clearly. Try more light."
        }
        try? await Task.sleep(for: .seconds(2.5))
        close()
    }

    /// Shows a target and returns the frames collected while the user looked at it (nil if cancelled).
    private func show(_ target: CGPoint, settle: Double, collect: Double) async -> [[Double]]? {
        progress.target = target
        progress.collecting = false
        try? await Task.sleep(for: .seconds(settle)) // the eyes need ~200 ms to land, plus a margin
        guard !Task.isCancelled else { return nil }
        progress.collecting = true
        let frames = await tracker.collect(for: collect)
        return Task.isCancelled ? nil : frames
    }

    private func cancel() {
        task?.cancel()
        tracker.cancelCalibration()
        close()
    }

    private func close() {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        window?.orderOut(nil)
        window = nil
    }
}

/// Borderless windows can't become key by default, and we need Esc.
private final class KeyableWindow: NSWindow {
    override var canBecomeKey: Bool { true }
}

private struct CalibrationView: View {
    let progress: CalibrationController.Progress
    let size: CGSize

    var body: some View {
        ZStack {
            Color.black
            if let target = progress.target {
                ZStack {
                    Circle().fill(.white.opacity(0.25)).frame(width: progress.collecting ? 18 : 60)
                    Circle().fill(.white).frame(width: 10)
                }
                .position(target)
                .animation(.easeInOut(duration: 0.6), value: progress.collecting)
                .animation(.spring(duration: 0.35), value: target)
            }
            VStack(spacing: 8) {
                Text(progress.result ?? progress.phase)
                    .font(.title3)
                    .foregroundStyle(.white.opacity(0.85))
                Text("Esc to cancel").font(.callout).foregroundStyle(.white.opacity(0.4))
            }
            .position(x: size.width / 2, y: size.height / 2 + 120)
        }
        .frame(width: size.width, height: size.height)
        .ignoresSafeArea()
    }
}
