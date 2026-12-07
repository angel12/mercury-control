import Foundation
import MercuryPluginKit

/// Turns a command into AeroSpace CLI calls and says what happened.
struct AeroSpaceActions {
    let cli: (any AeroSpaceCLI)?

    func perform(_ command: AeroCommand, host: any PluginHost) async -> PluginResult {
        guard let cli else { return .refused("Workspaces need AeroSpace") }
        let arguments: [String]
        let description: String
        switch command {
        case .moveToWorkspace(let direction, let follow) where direction == "next" || direction == "prev":
            arguments = ["move-node-to-workspace", "--wrap-around"] + (follow ? ["--focus-follows-window"] : []) + [direction]
            description = "Moved window to the \(direction == "next" ? "next" : "previous") workspace"
        case .moveToMonitor(let next):
            let monitors = await cli.run(["list-monitors"])?.split(separator: "\n").count ?? 0
            guard monitors > 1 else { return .refused("Only one display is connected") }
            arguments = ["move-node-to-monitor", "--wrap-around", next ? "next" : "prev"]
            description = "Moved window to the \(next ? "next" : "previous") display"
        case .workspace(let name), .moveToWorkspace(let name, _):
            // Workspaces are AeroSpace config; a misheard name shouldn't create a stray one.
            guard let listing = await cli.run(["list-workspaces", "--all"]) else { return .failed("Couldn't list workspaces") }
            let existing = listing.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            guard let matched = existing.first(where: { $0 == name }) ?? existing.first(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) else {
                host.log("No workspace “\(name)” (have \(existing.joined(separator: " ")))")
                return .refused("No workspace \(name)")
            }
            if case .moveToWorkspace(_, let follow) = command {
                arguments = ["move-node-to-workspace"] + (follow ? ["--focus-follows-window"] : []) + ["--", matched]
                description = follow ? "Moved window to workspace \(matched) and followed" : "Moved window to workspace \(matched)"
            } else {
                arguments = ["workspace", "--", matched]
                description = "Workspace \(matched)"
            }
        case .layout(let targets):
            arguments = ["layout"] + targets
            let names = ["tiles": "Tiles", "accordion": "Accordion", "floating": "Floating", "tiling": "Tiling",
                         "horizontal": "Horizontal", "vertical": "Vertical", "h_tiles": "Horizontal tiles",
                         "v_tiles": "Vertical tiles", "h_accordion": "Horizontal accordion", "v_accordion": "Vertical accordion"]
            description = targets.count > 1
                ? "Toggled \(targets.map { names[$0] ?? $0 }.joined(separator: " / "))"
                : "\(names[targets[0]] ?? targets[0]) layout"
        case .moveWindow(let direction):
            arguments = ["move", direction]
            description = "Moved window \(direction)"
        case .joinWith(let direction):
            arguments = ["join-with", direction]
            description = "Joined with the window \(["left": "on the left", "right": "on the right", "up": "above", "down": "below"][direction] ?? direction)"
        case .nextWorkspace:
            arguments = ["workspace", "--wrap-around", "next"]
            description = "Next workspace"
        case .previousWorkspace:
            arguments = ["workspace", "--wrap-around", "prev"]
            description = "Previous workspace"
        case .lastWorkspace:
            arguments = ["workspace-back-and-forth"]
            description = "Back to the last workspace"
        case .enable(let on):
            arguments = ["enable", on.map { $0 ? "on" : "off" } ?? "toggle"]
            description = switch on {
            case true?: "AeroSpace enabled"
            case false?: "AeroSpace disabled"
            case nil: "Toggled AeroSpace"
            }
        }
        if await cli.run(arguments) != nil {
            host.log("AeroSpace: \(arguments.joined(separator: " "))")
            return .done(description)
        }
        host.logError("AeroSpace command failed: \(arguments.joined(separator: " "))")
        let message = switch command {
        case .joinWith: "No window to join with that way"
        case .moveWindow: "Can't move the window that way"
        default: "AeroSpace didn't do that"
        }
        return .failed(message)
    }
}
