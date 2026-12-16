import Foundation
import MercuryPluginKit

/// AeroSpace sees windows on every workspace (it parks the others off-screen) and switches
/// workspace when focusing, which plain app activation doesn't.
struct AeroSpaceWindowProvider: WindowProvider {
    let cli: any AeroSpaceCLI

    func windows() async -> [PluginWindow]? {
        guard let output = await cli.run(["list-windows", "--all", "--format", "%{window-id}\t%{app-name}\t%{app-pid}\t%{workspace}\t%{window-title}"])
        else { return nil }
        return Self.parseWindows(output)
    }

    func focus(windowID: String) async -> Bool {
        await cli.run(["focus", "--window-id", windowID]) != nil
    }

    func focusedWindowID() async -> String? {
        trimmed(await cli.run(["list-windows", "--focused", "--format", "%{window-id}"]))
    }

    func focusedSpace() async -> String? {
        trimmed(await cli.run(["list-workspaces", "--focused"]))
    }

    /// One window per line: id, app, pid, workspace, title (the title may itself contain tabs).
    static func parseWindows(_ output: String) -> [PluginWindow] {
        output.split(separator: "\n").compactMap { line in
            let parts = line.split(separator: "\t", maxSplits: 4, omittingEmptySubsequences: false).map(String.init)
            guard parts.count == 5, let nativeID = UInt32(parts[0]), nativeID != 0, let pid = Int32(parts[2]) else { return nil }
            return PluginWindow(id: parts[0], app: parts[1], pid: pid, title: parts[4], space: parts[3], nativeWindowID: nativeID)
        }
    }

    private func trimmed(_ output: String?) -> String? {
        guard let value = output?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
        return value
    }
}
