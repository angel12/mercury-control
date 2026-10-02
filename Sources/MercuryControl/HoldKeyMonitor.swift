import AppKit
import MercuryCore

/// Watches the hold-to-talk key (Right Option) everywhere, plus any other key press so typing
/// an Option-character (©, é) cancels instead of sending half a word to the recogniser.
@MainActor
final class HoldKeyMonitor {
    var onEvent: ((HoldToTalkTracker.Event) -> Void)?
    private var tracker = HoldToTalkTracker()
    private var monitors: [Any] = []

    /// Right Option's key code, and its bit in the device-dependent modifier flags
    /// (NX_DEVICERALTKEYMASK) — the only way to tell it from Left Option.
    private static let rightOptionKeyCode: UInt16 = 61
    private static let rightOptionDeviceMask: UInt = 0x40

    var isRunning: Bool { !monitors.isEmpty }

    func start() {
        guard monitors.isEmpty else { return }
        let mask: NSEvent.EventTypeMask = [.flagsChanged, .keyDown]
        // Global monitors see other apps' events (needs Accessibility); the local one sees ours.
        if let global = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: { [weak self] event in
            MainActor.assumeIsolated { self?.handle(event) }
        }) { monitors.append(global) }
        if let local = NSEvent.addLocalMonitorForEvents(matching: mask, handler: { [weak self] event in
            MainActor.assumeIsolated { self?.handle(event) }
            return event
        }) { monitors.append(local) }
    }

    func stop() {
        monitors.forEach(NSEvent.removeMonitor)
        monitors = []
        tracker = HoldToTalkTracker()
    }

    private func handle(_ event: NSEvent) {
        let result: HoldToTalkTracker.Event?
        switch event.type {
        case .flagsChanged where event.keyCode == Self.rightOptionKeyCode:
            let down = event.modifierFlags.rawValue & Self.rightOptionDeviceMask != 0
            result = tracker.holdKey(isDown: down, at: ProcessInfo.processInfo.systemUptime)
        case .keyDown:
            result = tracker.otherKeyPressed()
        default:
            result = nil
        }
        if let result { onEvent?(result) }
    }
}
