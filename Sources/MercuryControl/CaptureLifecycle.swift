/// Main-actor ownership of the input tap across startup and device recovery.
@MainActor final class CaptureLifecycle {
    private(set) var wantsInput = false
    private(set) var hasTap = false
    var shouldRetry: Bool { wantsInput && !hasTap }

    func startInstalledTap(start: () throws -> Void, remove: () -> Void) rethrows {
        precondition(!hasTap)
        hasTap = true
        do {
            try start()
            wantsInput = true
        } catch {
            suspend(remove: remove)
            throw error
        }
    }

    func suspend(remove: () -> Void) {
        guard hasTap else { return }
        remove()
        hasTap = false
    }

    func stop(remove: () -> Void) {
        wantsInput = false
        suspend(remove: remove)
    }
}
