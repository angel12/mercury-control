import AppKit
import Carbon.HIToolbox
import Synchronization

/// One interrupt flag per utterance. No key values, cursor locations or event history retained.
final class InputInterlock: Sendable {
    @TaskLocal static var current: InputInterlock?
    private enum State { case active, interrupted, unavailable }
    private let state = Mutex(State.active)
    private let checkConsole: Bool
    private let dependencies: [InputInterlock]
    init(checkConsole: Bool = false, dependencies: [InputInterlock] = []) {
        self.checkConsole = checkConsole
        self.dependencies = dependencies
    }

    // Detached AX workers must carry the utterance token explicitly.
    func check() throws {
        for dependency in dependencies { try dependency.check() }
        if state.withLock({ $0 == .unavailable }) { throw ActionExecutor.Failure.needsAccessibility }
        if (checkConsole && !DesktopSession.consoleAvailable()) || stopped {
            throw ActionExecutor.Failure.interrupted
        }
    }
    var stopped: Bool { state.withLock { $0 != .active } || dependencies.contains(where: \.stopped) }
    func interrupt() { state.withLock { if $0 == .active { $0 = .interrupted } } }

    static func deliberate(own: Bool, hotkey: Bool, movement: CGFloat?) -> Bool {
        !own && !hotkey && (movement.map { $0 >= 4 } ?? true)
    }

    @MainActor static func watch(onInterrupt: @escaping @Sendable () -> Void = {}, _ work: @MainActor () async -> Void) async {
        let token = InputInterlock(checkConsole: true)
        // Keep voice-only controls (including stop) available even if setup fails.
        let monitors = (try? token.installMonitors(onInterrupt: onInterrupt)) ?? []
        defer { for monitor in monitors { NSEvent.removeMonitor(monitor) } }
        await $current.withValue(token) { await work() }
    }

    /// Global monitors miss Mercury windows. Require both before allowing input.
    @MainActor func installMonitors(trusted: Bool = AXIsProcessTrusted(),
                                    onInterrupt: @escaping @Sendable () -> Void) throws -> [Any] {
        var monitors: [Any] = []
        if trusted {
            monitors = [install(onInterrupt: onInterrupt), install(local: true, onInterrupt: onInterrupt)].compactMap { $0 }
        }
        guard monitors.count == 2, AXIsProcessTrusted(), !stopped else {
            for monitor in monitors { NSEvent.removeMonitor(monitor) }
            if stopped { throw ActionExecutor.Failure.interrupted }
            state.withLock { $0 = .unavailable }
            throw ActionExecutor.Failure.needsAccessibility
        }
        return monitors
    }

    /// Install synchronously when handing off to a longer-lived task.
    @MainActor private func install(local: Bool = false, onInterrupt: @escaping @Sendable () -> Void) -> Any? {
        let token = self
        let mask: NSEvent.EventTypeMask = [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown,
                                          .scrollWheel, .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged]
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
        return monitor
    }
}
