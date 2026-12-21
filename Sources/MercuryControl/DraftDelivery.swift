import Foundation
import MercuryPluginKit

/// Serializes the final AX read and Return on a worker, away from the UI actor.
/// Provider queries can suspend, so neither the initial AX read nor the provider
/// focus observed before it can authorize a later send on its own.
actor DraftDelivery {
    enum Result { case sent, awaitingConfirmation, manual, changed }

    private let inventory: @Sendable () async -> [PluginWindow]?
    private let focusedID: @Sendable () async -> String?
    private let frontWindowID: @Sendable (pid_t) -> UInt32?
    private let read: @Sendable (pid_t, WindowDirectory.Window?, String?) -> DraftFocus?
    private let postReturn: @Sendable (pid_t) throws -> Void

    init(inventory: @escaping @Sendable () async -> [PluginWindow]? = WindowDirectory.providerInventory,
         focusedID: @escaping @Sendable () async -> String? = WindowDirectory.focusedWindowID,
         frontWindowID: @escaping @Sendable (pid_t) -> UInt32? = WindowDirectory.frontWindowID(pid:),
         read: @escaping @Sendable (pid_t, WindowDirectory.Window?, String?) -> DraftFocus? = DraftFocus.read,
         postReturn: @escaping @Sendable (pid_t) throws -> Void = ActionExecutor.postDraftReturn) {
        self.inventory = inventory
        self.focusedID = focusedID
        self.frontWindowID = frontWindowID
        self.read = read
        self.postReturn = postReturn
    }

    /// AX can omit off-workspace windows. Require uniqueness in both inventories.
    private func providerMatches(_ target: WindowDirectory.Window) async -> Bool {
        guard let id = target.providerID, !target.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let windows = await inventory() else { return false }
        let matches = windows.filter { $0.pid == target.pid && $0.title == target.title }
        guard matches.count == 1, matches.first?.id == id, let nativeID = target.nativeWindowID,
              nativeID != 0, matches.first?.nativeWindowID == nativeID else { return false }
        return await focusedID() == id
    }

    func capture(pid: pid_t, provider: WindowDirectory.Window?) async -> DraftFocus? {
        guard let provider else {
            // Without a provider, establish the native window identity around the
            // AX read and retain it for both immediate and confirmed sends.
            guard let id = frontWindowID(pid), id != 0, var focus = read(pid, nil, nil),
                  frontWindowID(pid) == id else { return nil }
            focus.nativeWindowID = id
            return focus
        }
        guard await providerMatches(provider), let first = read(pid, provider, nil),
              await providerMatches(provider), let last = read(pid, provider, nil),
              first.sameConversation(as: last), frontWindowID(pid) == provider.nativeWindowID else { return nil }
        return last
    }

    /// A nil deadline is the automatic path immediately after typing.
    func deliver(original: DraftFocus, provider: WindowDirectory.Window?, message: String,
                 confirmedUntil: Date? = nil) async -> Result {
        guard original.providerID == provider?.providerID,
              let expectedID = provider?.nativeWindowID ?? original.nativeWindowID,
              expectedID != 0 else { return .changed }
        if let provider, !(await providerMatches(provider)) { return .changed }
        guard let first = read(original.pid, provider, message), original.sameInput(as: first) else { return .changed }
        guard original.canSend(first) else { return .manual }
        if confirmedUntil == nil && !original.verifiedComposer { return .awaitingConfirmation }

        if let provider, !(await providerMatches(provider)) { return .changed }
        // No suspension between the last read and the targeted key events.
        guard let last = read(original.pid, provider, message), original.canSend(last),
              frontWindowID(original.pid) == expectedID,
              !Task.isCancelled, confirmedUntil.map({ Date() < $0 }) ?? true else { return .changed }
        do {
            try InputInterlock.current?.check()
            try postReturn(original.pid)
            return .sent
        } catch ActionExecutor.Failure.interrupted {
            // The post can throw only before key-down. Never retry a confirmed send.
            return confirmedUntil == nil && InputInterlock.current?.stopped == true && !Task.isCancelled
                ? .awaitingConfirmation : .changed
        } catch {
            return .changed
        }
    }
}
