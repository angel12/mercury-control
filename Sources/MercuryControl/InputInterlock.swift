import AppKit
import Carbon.HIToolbox
import Synchronization

/// One interrupt flag per utterance. No key values, cursor locations or event history retained.
final class InputInterlock: Sendable {
    @TaskLocal static var current: InputInterlock?
    private let interrupted = Mutex(false)
    private let checkConsole: Bool
    init(checkConsole: Bool = false) { self.checkConsole = checkConsole }

    // Detached AX workers must carry the utterance token explicitly.
    func check() throws {
        if (checkConsole && !DesktopSession.consoleAvailable()) || stopped {
            throw ActionExecutor.Failure.interrupted
        }
    }
    var stopped: Bool { interrupted.withLock { $0 } }
    func interrupt() { interrupted.withLock { $0 = true } }

    static func deliberate(own: Bool, hotkey: Bool, movement: CGFloat?) -> Bool {
        !own && !hotkey && (movement.map { $0 >= 4 } ?? true)
    }

    @MainActor static func watch(onInterrupt: @escaping @Sendable () -> Void = {}, _ work: @MainActor () async -> Void) async {
        let token = InputInterlock(checkConsole: true)
        let monitor = token.install(onInterrupt: onInterrupt)
        defer { if let monitor { NSEvent.removeMonitor(monitor) } }
        await $current.withValue(token) { await work() }
    }

    /// Calendar work continues after the utterance monitor is removed. Watch
    /// both Mercury and other apps, and tear down both monitors on setup failure.
    @MainActor func installCalendarMonitors(onInterrupt: @escaping @Sendable () -> Void) throws -> [Any] {
        guard AXIsProcessTrusted() else { throw ActionExecutor.Failure.needsAccessibility }
        let monitors = [install(onInterrupt: onInterrupt), install(local: true, onInterrupt: onInterrupt)].compactMap { $0 }
        guard !stopped else {
            for monitor in monitors { NSEvent.removeMonitor(monitor) }
            if !AXIsProcessTrusted() { throw ActionExecutor.Failure.needsAccessibility }
            throw ActionExecutor.Failure.interrupted
        }
        return monitors
    }

    /// Install synchronously when handing off to a longer-lived task.
    @MainActor func install(local: Bool = false, onInterrupt: @escaping @Sendable () -> Void) -> Any? {
        let token = self
        let mask: NSEvent.EventTypeMask = [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown,
                                          .scrollWheel, .mouseMoved, .leftMouseDragged, .rightMouseDragged]
        let observe: (NSEvent) -> Void = { event in
            let own = event.cgEvent?.getIntegerValueField(.eventSourceUnixProcessID) == Int64(getpid())
            let hotkey = event.type == .keyDown && event.keyCode == kVK_ANSI_M &&
                event.modifierFlags.contains([.control, .option])
            let motion = event.type == .mouseMoved ? hypot(event.deltaX, event.deltaY) : nil
            if Self.deliberate(own: own, hotkey: hotkey, movement: motion) {
                token.interrupt()
                onInterrupt()
            }
        }
        let monitor: Any?
        if local {
            // Global monitors exclude Mercury windows. Observe without consuming input.
            monitor = NSEvent.addLocalMonitorForEvents(matching: mask) { event in
                observe(event)
                return event
            }
        } else {
            monitor = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: observe)
        }
        if monitor == nil || !AXIsProcessTrusted() { token.interrupt() }
        return monitor
    }
}
