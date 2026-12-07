import Testing
@testable import MercuryControl

@MainActor @Test func muteBetweenRecoveryAttempts() {
    let state = CaptureLifecycle()
    var removals = 0
    state.startInstalledTap(start: {}, remove: { removals += 1 })
    state.suspend { removals += 1 }
    #expect(state.shouldRetry)
    state.stop { removals += 1 }
    #expect(!state.shouldRetry && !state.hasTap && !state.wantsInput)
    #expect(removals == 1)
}

@MainActor @Test func failedStartCanRetryOnSameCapture() {
    enum Failure: Error { case unavailable }
    let state = CaptureLifecycle()
    var removals = 0
    #expect(throws: Failure.unavailable) {
        try state.startInstalledTap(start: { throw Failure.unavailable }, remove: { removals += 1 })
    }
    #expect(removals == 1 && !state.hasTap && !state.wantsInput)
    state.startInstalledTap(start: {}, remove: { removals += 1 })
    #expect(state.wantsInput && state.hasTap && !state.shouldRetry)
}
