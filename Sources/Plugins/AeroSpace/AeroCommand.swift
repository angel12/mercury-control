import MercuryPluginKit

/// AeroSpace's commands, typed. Crosses the plugin boundary as a `PluginCommand`.
enum AeroCommand: Equatable, Sendable {
    /// Focus a workspace by name ("3", "C").
    case workspace(String)
    case nextWorkspace
    case previousWorkspace
    /// The workspace you were on before this one.
    case lastWorkspace
    /// Move the focused window to a workspace ("next"/"prev" are AeroSpace's own), optionally following it.
    case moveToWorkspace(String, follow: Bool)
    /// Move the focused window to the next/previous monitor.
    case moveToMonitor(next: Bool)
    /// Put the focused window and its neighbour in that direction under one container.
    case joinWith(String)
    /// Move the focused window in a direction — out of its container at the edge, which is how
    /// a joined window is separated again.
    case moveWindow(String)
    /// `layout` targets; several toggle (the first that differs from the current applies).
    case layout([String])
    /// Turn AeroSpace's window management on or off; nil toggles.
    case enable(Bool?)

    var pluginCommand: PluginCommand {
        switch self {
        case .workspace(let name): PluginCommand(action: "workspace", arguments: [name])
        case .nextWorkspace: PluginCommand(action: "next-workspace")
        case .previousWorkspace: PluginCommand(action: "previous-workspace")
        case .lastWorkspace: PluginCommand(action: "last-workspace")
        case .moveToWorkspace(let name, let follow): PluginCommand(action: "move-to-workspace", arguments: follow ? [name, "follow"] : [name])
        case .moveToMonitor(let next): PluginCommand(action: "move-to-monitor", arguments: [next ? "next" : "prev"])
        case .joinWith(let direction): PluginCommand(action: "join", arguments: [direction])
        case .moveWindow(let direction): PluginCommand(action: "move", arguments: [direction])
        case .layout(let targets): PluginCommand(action: "layout", arguments: targets)
        case .enable(let on): PluginCommand(action: "enable", arguments: [on.map { $0 ? "on" : "off" } ?? "toggle"])
        }
    }

    init?(_ command: PluginCommand) {
        let args = command.arguments
        switch (command.action, args.count) {
        case ("workspace", 1): self = .workspace(args[0])
        case ("next-workspace", 0): self = .nextWorkspace
        case ("previous-workspace", 0): self = .previousWorkspace
        case ("last-workspace", 0): self = .lastWorkspace
        case ("move-to-workspace", 1): self = .moveToWorkspace(args[0], follow: false)
        case ("move-to-workspace", 2) where args[1] == "follow": self = .moveToWorkspace(args[0], follow: true)
        case ("move-to-monitor", 1) where ["next", "prev"].contains(args[0]): self = .moveToMonitor(next: args[0] == "next")
        case ("join", 1): self = .joinWith(args[0])
        case ("move", 1): self = .moveWindow(args[0])
        case ("layout", 1...): self = .layout(args)
        case ("enable", 1) where ["on", "off", "toggle"].contains(args[0]):
            self = .enable(args[0] == "toggle" ? nil : args[0] == "on")
        default: return nil
        }
    }
}
