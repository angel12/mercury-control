import MercuryPluginKit

/// AeroSpace phrasings. Each parser returns nil for anything that isn't clearly its own, so
/// the phrase falls through to the core's catch-alls.
enum AeroSpaceParser {
    static func parse(_ utterance: Utterance) -> AeroCommand? {
        let phrase = utterance.words.joined(separator: " ")
        if phrase == "back and forth" || phrase == "go back and forth" { return .lastWorkspace }
        return parseEnable(utterance.words)
            ?? parseWorkspace(utterance.rawWords)
            ?? parseJoin(utterance.words)
            ?? parseMoveWindow(utterance.words)
            ?? parseLayout(utterance.rawWords)
    }

    /// The core's trailing fillers, for parsers that work on raw words.
    private static let trailingFillers: Set<String> = ["please", "now", "thanks", "thank", "you"]

    // MARK: - Enable

    /// "enable aerospace", "turn aerospace off", "turn off aero space", "toggle aerospace",
    /// "aerospace on". The name is required: a bare "disable" or "turn off" isn't ours.
    private static func parseEnable(_ words: [String]) -> AeroCommand? {
        var rest: [String] = []
        var named = false
        var index = words.startIndex
        while index < words.endIndex {
            if words[index] == "aerospace" {
                named = true
            } else if words[index] == "aero", index + 1 < words.endIndex, words[index + 1] == "space" {
                named = true
                index += 1
            } else {
                rest.append(words[index])
            }
            index += 1
        }
        guard named else { return nil }
        switch rest {
        case ["enable"], ["turn", "on"], ["switch", "on"], ["on"], ["resume"], ["start"]: return .enable(true)
        case ["disable"], ["turn", "off"], ["switch", "off"], ["off"], ["pause"], ["stop"]: return .enable(false)
        case ["toggle"]: return .enable(nil)
        default: return nil
        }
    }

    // MARK: - Workspaces

    /// Runs on raw words: "workspace a" needs its "a", which the article filter would drop.
    private static func parseWorkspace(_ raw: [String]) -> AeroCommand? {
        var words = raw
        // Not the general trailing fillers: "you" ends "double you" (W).
        while let last = words.last, ["please", "now", "thanks"].contains(last) { words.removeLast() }
        for tail in [["in", "aerospace"], ["using", "aerospace"], ["with", "aerospace"], ["on", "aerospace"]]
            where words.count > tail.count && Array(words.suffix(tail.count)) == tail { words.removeLast(tail.count) }
        // "move focus to workspace 3" / "focus on workspace 3" go there without taking the window along.
        for lead in [["move", "focus"], ["focus", "on"], ["focus", "to"]] where words.starts(with: lead) {
            words.removeFirst(2)
            if let verb = words.first, ["move", "send", "put", "throw"].contains(verb) { return nil }
            break
        }
        // "move (this) window to the next screen/monitor/display"
        if let verb = words.first, ["move", "send", "put", "throw"].contains(verb),
           let last = words.last, ["screen", "monitor", "display"].contains(last), words.count >= 3 {
            let direction = words[words.count - 2]
            if ["next", "other", "second"].contains(direction) { return .moveToMonitor(next: true) }
            if ["previous", "prior", "first", "last"].contains(direction) { return .moveToMonitor(next: false) }
        }
        guard let index = words.firstIndex(where: { $0 == "workspace" || $0 == "desktop" }) else { return nil }
        let before = Array(words[..<index]).filter { !["the", "to", "my"].contains($0) }
        var after = Array(words[(index + 1)...])

        // "move this window to workspace 3 (and follow it)" / "send this to workspace C"
        if let verb = before.first, ["move", "send", "put", "throw"].contains(verb) {
            var follow = false
            for tail in [["and", "follow", "it"], ["and", "follow"], ["and", "go", "there"], ["and", "follow", "me"]]
                where after.count >= tail.count && Array(after.suffix(tail.count)) == tail {
                follow = true
                after.removeLast(tail.count)
                break
            }
            // "… to the next/previous workspace": AeroSpace's own next/prev.
            if after.isEmpty, let direction = before.last, ["next", "previous", "prior"].contains(direction) {
                return .moveToWorkspace(direction == "next" ? "next" : "prev", follow: follow)
            }
            guard let name = WorkspaceName.parse(after) else { return nil }
            return .moveToWorkspace(name, follow: follow)
        }

        if after.isEmpty {
            switch before {
            case ["next"], ["go", "next"], ["switch", "next"]: return .nextWorkspace
            case ["previous"], ["go", "previous"], ["switch", "previous"], ["prior"]: return .previousWorkspace
            case ["last"], ["go", "back"], ["back"], ["go", "last"], ["switch", "last"], ["go", "back", "last"]: return .lastWorkspace
            default: return nil
            }
        }

        // "switch to workspace 3", "go to workspace C", "workspace two", "show workspace B"
        let leads: Set<[String]> = [[], ["switch"], ["go"], ["show"], ["open"], ["jump"], ["focus"], ["change"]]
        guard leads.contains(before), let name = WorkspaceName.parse(after) else { return nil }
        return .workspace(name)
    }

    // MARK: - Join and move

    /// "join with left", "join with the window on the right", "join the window above", "join down".
    private static func parseJoin(_ words: [String]) -> AeroCommand? {
        guard words.first == "join", words.count >= 2 else { return nil }
        let directions: [String: String] = [
            "left": "left", "right": "right", "up": "up", "down": "down", "above": "up", "below": "down",
            "top": "up", "bottom": "down",
        ]
        let rest = words.dropFirst().filter { !["with", "on", "to", "window", "one", "next"].contains($0) }
        guard rest.count == 1, let direction = directions[rest[0]] else { return nil }
        return .joinWith(direction)
    }

    /// "move window left", "move this window right", "unjoin right", "separate up".
    /// Only a bare direction: "move window to the next screen" and "scroll left" are elsewhere.
    private static func parseMoveWindow(_ words: [String]) -> AeroCommand? {
        guard let verb = words.first, ["move", "unjoin", "separate", "detach"].contains(verb), words.count >= 2 else { return nil }
        let directions: [String: String] = [
            "left": "left", "right": "right", "up": "up", "down": "down", "above": "up", "below": "down",
        ]
        let rest = words.dropFirst().filter { !["window", "it", "out", "to", "the", "over"].contains($0) }
        guard rest.count == 1, let direction = directions[rest[0]] else { return nil }
        return .moveWindow(direction)
    }

    // MARK: - Layouts

    /// "tiles", "switch to accordion layout", "make this window float", "toggle floating",
    /// "vertical layout", "rotate layout". Every word must belong to a layout phrase, so
    /// "scroll horizontal" or "open the accordion" don't qualify.
    private static func parseLayout(_ raw: [String]) -> AeroCommand? {
        var words = raw
        while let last = words.last, trailingFillers.contains(last) { words.removeLast() }
        let toggle = words.contains("toggle") || words.contains("flip") || words.contains("rotate")
        let glue: Set<String> = [
            "layout", "mode", "the", "a", "this", "that", "window", "it", "make", "set", "use", "switch", "change",
            "go", "to", "toggle", "flip", "rotate", "put", "in", "into", "back", "stop", "unfloat", "between",
        ]
        let opposite: [String: String] = [
            "tiles": "accordion", "accordion": "tiles", "floating": "tiling", "tiling": "floating",
            "horizontal": "vertical", "vertical": "horizontal",
        ]
        var targets: [String] = []
        for word in words {
            switch word {
            case "tiles": targets.append("tiles")
            // "Vertical files": only with an orientation, so "files" alone stays an on-screen target.
            case "files" where words.contains(where: { ["horizontal", "vertical", "horizontally", "vertically"].contains($0) }):
                targets.append("tiles")
            case "accordion": targets.append("accordion")
            case "float", "floating", "floaty": targets.append("floating")
            case "tiling", "tile", "tiled", "tyling", "tilling", "tyle": targets.append("tiling")
            case "horizontal", "horizontally": targets.append("horizontal")
            case "vertical", "vertically": targets.append("vertical")
            case "orientation": targets.append("horizontal")
            default: if !glue.contains(word) { return nil }
            }
        }
        // "stop floating" / "unfloat" mean tiling.
        if words.contains("unfloat") || (words.contains("stop") && targets == ["floating"]) { targets = ["tiling"] }
        if targets.isEmpty {
            // "rotate/flip layout": orientation. "toggle/switch layout": tiles ↔ accordion.
            if words.contains("rotate") || words.contains("flip") { return .layout(["horizontal", "vertical"]) }
            guard toggle || (words.contains("layout") && words.contains("switch")) else { return nil }
            return .layout(["tiles", "accordion"])
        }
        // "Horizontal tiling", "vertical accordion": AeroSpace's combined h_/v_ layouts.
        if targets.count == 2, let axis = targets.first(where: { $0 == "horizontal" || $0 == "vertical" }),
           let kind = targets.first(where: { ["tiles", "tiling", "accordion"].contains($0) }) {
            return .layout(["\(axis == "horizontal" ? "h" : "v")_\(kind == "accordion" ? "accordion" : "tiles")"])
        }
        guard targets.count == 1, let target = targets.first else { return nil }
        // A layout word alone or with layout glue, but not one-word glue like "it" or "go".
        guard words.count == 1 || words.contains(where: { ["layout", "mode", "make", "set", "use", "switch", "change", "toggle", "flip", "rotate", "put", "stop", "unfloat"].contains($0) }) || words.contains("window")
        else { return nil }
        return .layout(toggle ? [target, opposite[target] ?? target] : [target])
    }
}
