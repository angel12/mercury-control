import MercuryPluginKit

/// Voice control for the AeroSpace tiling window manager: workspaces, join/move, layouts,
/// monitors, and turning AeroSpace itself on and off. Without the `aerospace` CLI its phrases are still recognised and refused, rather
/// than falling through to an on-screen click.
public struct AeroSpacePlugin: MercuryPlugin {
    public let id = "aerospace"
    public let displayName = "AeroSpace"
    /// Every word one of `AeroSpaceParser`'s phrasings needs. "forth", not "back": "back" would
    /// wake the plugin on every "go back".
    public let triggerWords: Set<String> = [
        "workspace", "desktop", "screen", "monitor", "display", "forth",
        "join", "move", "unjoin", "separate", "detach",
        "layout", "toggle", "rotate", "flip", "orientation", "accordion", "tiles",
        "float", "floating", "floaty", "unfloat", "tiling", "tile", "tiled", "tyling", "tilling", "tyle",
        "horizontal", "horizontally", "vertical", "vertically",
        "aerospace", "aero",
    ]
    public let verbs = ["join", "move", "float", "tile"]

    private let cli: (any AeroSpaceCLI)?

    public init() { self.init(cli: ProcessAeroSpaceCLI.find()) }

    init(cli: (any AeroSpaceCLI)?) { self.cli = cli }

    public func parse(_ utterance: Utterance) -> PluginCommand? {
        AeroSpaceParser.parse(utterance)?.pluginCommand
    }

    public func perform(_ command: PluginCommand, host: any PluginHost) async -> PluginResult {
        guard let command = AeroCommand(command) else { return .failed("AeroSpace didn't understand “\(command.action)”") }
        if var process = cli as? ProcessAeroSpaceCLI {
            process.host = host
            return await AeroSpaceActions(cli: process).perform(command, host: host)
        }
        return await AeroSpaceActions(cli: cli).perform(command, host: host)
    }

    public var windowProvider: (any WindowProvider)? {
        cli.map { AeroSpaceWindowProvider(cli: $0) }
    }
}
