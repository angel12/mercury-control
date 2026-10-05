import Foundation
import MercuryPluginKit

/// Runs plugin code with a time limit, so a plugin that hangs can't stall voice control.
public enum PluginRunner {
    public static func perform(_ plugin: any MercuryPlugin, _ command: PluginCommand, host: any PluginHost,
                               timeout: Duration) async -> PluginResult {
        if let result = await withTimeout(timeout, { await plugin.perform(command, host: host) }) { return result }
        host.logError("\(plugin.displayName) didn't respond to \(command.action) within \(timeout)")
        return .failed("\(plugin.displayName) didn't respond")
    }

    /// The work's result, or nil if it takes longer than `timeout`. The work is cancelled then,
    /// but not waited for.
    public static func withTimeout<T: Sendable>(_ timeout: Duration, _ work: @escaping @Sendable () async -> T) async -> T? {
        // Unstructured tasks: a task group would wait for work that ignores cancellation.
        await withCheckedContinuation { done in
            let once = Once()
            let task = Task {
                let result = await work()
                if once.claim() { done.resume(returning: result) }
            }
            Task {
                try? await Task.sleep(for: timeout)
                if once.claim() {
                    task.cancel()
                    done.resume(returning: nil)
                }
            }
        }
    }
}

/// True for the first caller only.
private final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var claimed = false

    func claim() -> Bool {
        lock.withLock {
            defer { claimed = true }
            return !claimed
        }
    }
}
