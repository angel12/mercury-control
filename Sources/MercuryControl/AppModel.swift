import Foundation
import MercuryCore
import Observation

/// Single source of truth for the assistant's status. Every subsystem (audio, router, actions)
/// reports through `send(_:)`; every view observes `status`.
@MainActor
@Observable
final class AppModel {
    private(set) var status: AssistantStatus = .listening
    let permissions = PermissionsModel()

    private var recoveryTask: Task<Void, Never>?

    func send(_ event: AssistantEvent) {
        status = status.applying(event)

        recoveryTask?.cancel()
        if case .error = status {
            recoveryTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(3))
                guard !Task.isCancelled else { return }
                self?.send(.recovered)
            }
        }
    }

    /// Debug helper until Phase 2 wires real audio: runs one fake command cycle.
    func simulateCommand() {
        Task {
            send(.speechStarted)
            try? await Task.sleep(for: .seconds(1.2))
            send(.speechEnded)
            try? await Task.sleep(for: .seconds(0.8))
            send(.actionStarted)
            try? await Task.sleep(for: .seconds(0.6))
            send(.actionFinished)
        }
    }
}
