import Foundation
import MercuryPluginKit

/// Runs a plugin's command with a time limit, so a plugin that hangs can't stall voice control.
public enum PluginRunner {
    public static func perform(_ plugin: any MercuryPlugin, _ command: PluginCommand, host: any PluginHost,
                               timeout: Duration) async -> PluginResult {
        // Unstructured tasks: a task group would wait for a perform that ignores cancellation.
        let result: PluginResult? = await withCheckedContinuation { done in
            let once = Once()
            let work = Task {
                let result = await plugin.perform(command, host: host)
                if once.claim() { done.resume(returning: result) }
            }
            Task {
                try? await Task.sleep(for: timeout)
                if once.claim() {
                    work.cancel()
                    done.resume(returning: nil)
                }
            }
        }
        if let result { return result }
        host.logError("\(plugin.displayName) didn't respond to \(command.action) within \(timeout)")
        return .failed("\(plugin.displayName) didn't respond")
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
