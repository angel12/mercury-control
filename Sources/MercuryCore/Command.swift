import Foundation
import MercuryPluginKit

/// A spoken instruction, parsed from a transcript.
public enum Command: Equatable, Sendable {
    case scroll(ScrollDirection, ScrollAmount)
    case scrollToTop
    case scrollToBottom
    case goBack
    case goForward
    case closeTab
    case newTab
    case nextTab
    case previousTab
    case reload
    /// 1-based from the left; negative counts from the right (-1 is the last tab).
    case selectTab(Int)
    /// A browser tab chosen by its title, e.g. "switch to the YouTube tab".
    case switchToTab(String)
    /// "Go to youtube.com": focus the address bar, type, Return.
    case openURL(String)
    /// "Type hello world and press enter".
    case type(String, pressEnter: Bool)
    case pressKey(Key)
    /// ⌘Z.
    case undo
    /// ⌘`: the front app's next window.
    case nextAppWindow
    /// Bring an app to the front (launching it if needed). The name is as spoken, e.g. "terminal".
    case switchToApp(String)
    /// "Click this / that / here": the element under the user's gaze.
    case clickGaze
    /// "Focus this window", "switch here": bring forward the window under the gaze.
    case focusGazeWindow
    /// "Quit Discord" / "close Discord": quit that app, if it's running (else an on-screen "close").
    case quitApp(String)
    case closeWindow
    case minimizeWindow
    /// AeroSpace: put the focused window and its neighbour in that direction under one container.
    case joinWith(String)
    /// AeroSpace `layout` targets; several toggle (the first that differs from the current applies).
    case layout([String])
    /// AeroSpace: move the focused window in a direction — out of its container at the edge,
    /// which is how a joined window is separated again.
    case moveWindow(String)
    /// AeroSpace: move the focused window to the next/previous monitor.
    case moveToMonitor(next: Bool)
    /// AeroSpace: focus a workspace by name ("3", "C").
    case workspace(String)
    case nextWorkspace
    case previousWorkspace
    /// The workspace you were on before this one.
    case lastWorkspace
    /// Move the focused window to a workspace, optionally following it there.
    case moveToWorkspace(String, follow: Bool)
    /// "Another Safari", "the other Safari window", "next window": the next window (of that app, or
    /// any) on the current workspace.
    case otherWindow(app: String?)
    /// "Switch to the mercury-control window": a window chosen by its title.
    case focusWindow(String)
    /// "Talk to the frontend agent": open that agent (window or session) and focus its input.
    case talkTo(String)
    /// "Tell the frontend agent to run the tests": talk to it, type the message, send.
    case tell(String, message: String)
    case startDictation
    case stopDictation
    /// "Start dictation, <text> [stop dictation]" in one breath: type the text, and stay in
    /// dictation unless it ended with a stop phrase.
    case dictate(String, thenStop: Bool)
    /// "Stop listening" and friends.
    case mute
    /// "Stop", "cancel", "never mind": drop whatever is pending (a confirmation, a draft,
    /// typing mode). With nothing pending, "stop"/"cancel" may be an on-screen button.
    case cancel
    /// A plugin's command, performed by the plugin with that id.
    case plugin(id: String, PluginCommand)
    /// Anything else — handled by on-screen element matching in Phase 3. Carries the transcript.
    case other(String)
}

public enum ScrollDirection: Equatable, Sendable {
    case up, down, left, right
}

public enum ScrollAmount: Equatable, Sendable {
    case little, normal, lot, page
}

public enum Key: Equatable, Sendable {
    case enter, escape, tab, space, delete
}

public enum CommandParser {
    /// Parses a transcript into a command. Only fixed phrasings are recognised here; everything
    /// else becomes `.other` so the element matcher can try it. `plugins` are in priority order;
    /// `onConflict` hears when more than one claimed the phrase (the first wins).
    public static func parse(_ transcript: String, plugins: [any MercuryPlugin],
                             onConflict: (_ phrase: String, _ pluginIDs: [String]) -> Void = { _, _ in }) -> Command {
        let command = parseExactly(transcript, plugins: plugins, onConflict: onConflict)
        guard case .other = command,
              let corrected = correctedMishearing(transcript, extraVerbs: plugins.flatMap { $0.verbs })
        else { return command }
        let retry = parseExactly(corrected, plugins: plugins, onConflict: onConflict)
        if case .other = retry { return command }
        return retry
    }

    /// Short commands Parakeet has misheard in real use ("Joan laughed" for "join left",
    /// "Presenter" for "press enter"): whole-phrase fixes, then a sound-alike first word.
    /// Only used when the original isn't a command and the fix is one.
    static func correctedMishearing(_ transcript: String, extraVerbs: [String] = []) -> String? {
        let words = normalizedWords(transcript)
        guard (1...4).contains(words.count) else { return nil }
        let phrase = words.joined(separator: " ")
        let wholePhrases = ["presenter": "press enter", "press center": "press enter", "press inter": "press enter",
                            "scrolled down": "scroll down", "scrolled up": "scroll up"]
        if let fixed = wholePhrases[phrase] { return fixed }
        let coreVerbs = ["join", "move", "scroll", "switch", "close", "quit", "click", "press", "focus", "float", "tile"]
        let verbs = coreVerbs + extraVerbs.filter { !coreVerbs.contains($0) }
        let directionSlips = ["laughed": "left", "lift": "left", "loft": "left", "write": "right", "rite": "right", "doubt": "down"]
        guard let first = words.first, !verbs.contains(first),
              let verb = verbs.first(where: { FuzzyMatcher.soundex($0) == FuzzyMatcher.soundex(first) })
        else { return nil }
        let rest = words.dropFirst().map { directionSlips[$0] ?? $0 }
        return ([verb] + rest).joined(separator: " ")
    }

    static func parseExactly(_ transcript: String, plugins: [any MercuryPlugin],
                             onConflict: (_ phrase: String, _ pluginIDs: [String]) -> Void) -> Command {
        let words = coreWords(transcript)
        guard !words.isEmpty else { return .other(transcript) }
        let phrase = words.joined(separator: " ")

        if let command = exactPhrases[phrase] { return command }
        if let (body, stop) = dictationRequest(transcript) { return .dictate(body, thenStop: stop) }
        if let command = parsePlugins(transcript, words: words, plugins: plugins, onConflict: onConflict) { return command }
        if let command = parseWorkspace(normalizedWords(transcript)) { return command }
        if let command = parseOtherWindow(normalizedWords(transcript)) { return command }
        if let command = parseQuit(words) { return command }
        if let command = parseJoin(words) { return command }
        if let command = parseMoveWindow(words) { return command }
        if let command = parseLayout(normalizedWords(transcript)) { return command }
        if let command = parseDeictic(normalizedWords(transcript)) { return command }
        if let command = parseAgent(transcript, words: words) { return command }
        if let command = parseTyping(transcript, words: words) { return command }
        if let command = parseKey(words) { return command }
        if let command = parseURL(transcript, words: words) { return command }
        if let command = parseTab(words) { return command }
        if let command = parseScroll(words) { return command }
        if let command = parseSwitch(words) { return command }
        return .other(transcript)
    }

    // MARK: - Normalisation

    /// Lowercased words with punctuation removed, leading/trailing filler stripped, and
    /// articles dropped so "close this tab" and "close the tab" both become "close tab".
    static func coreWords(_ text: String) -> [String] {
        var words = normalizedWords(text)
        while let first = words.first, leadingFillers.contains(first) { words.removeFirst() }
        // Two-word lead-ins like "can you" / "could you".
        while words.count >= 2, ["can", "could", "would", "will"].contains(words[0]), words[1] == "you" {
            words.removeFirst(2)
            while let first = words.first, leadingFillers.contains(first) { words.removeFirst() }
        }
        while let last = words.last, trailingFillers.contains(last) { words.removeLast() }
        return words.filter { !articles.contains($0) }
    }

    public static func normalizedWords(_ text: String) -> [String] {
        let cleaned = text.lowercased().map { ch -> Character in
            ch.isLetter || ch.isNumber || ch == "'" ? ch : " "
        }
        return String(cleaned).split(separator: " ").map(String.init)
    }

    private static let leadingFillers: Set<String> = [
        "please", "uh", "um", "uhm", "er", "okay", "ok", "hey", "mercury", "now", "and", "so", "just", "then",
    ]
    private static let trailingFillers: Set<String> = ["please", "now", "thanks", "thank", "you"]
    private static let articles: Set<String> = ["the", "this", "that", "a", "an", "current", "my"]

    // MARK: - Phrase tables

    private static let exactPhrases: [String: Command] = {
        var table: [String: Command] = [:]
        func add(_ command: Command, _ phrases: String...) {
            for phrase in phrases { table[phrase] = command }
        }
        add(.goBack, "back", "go back", "go back page", "previous page", "back page")
        add(.goForward, "forward", "go forward", "next page")
        add(.otherWindow(app: nil), "switch windows", "switch window", "next window", "other window", "cycle windows")
        add(.closeTab, "close tab", "close tab page", "kill tab")
        add(.newTab, "new tab", "open new tab", "open tab")
        add(.nextTab, "next tab", "switch to next tab", "go to next tab", "tab right")
        add(.previousTab, "previous tab", "prior tab", "switch to previous tab", "go to previous tab", "tab left")
        add(.reload, "reload", "refresh", "reload page", "refresh page")
        add(.undo, "undo", "undo that")
        add(.lastWorkspace, "back and forth", "go back and forth")
        add(.closeWindow, "close window", "close this window", "close that window")
        add(.minimizeWindow, "minimize window", "minimize", "minimise window", "minimise", "minimize this window", "minimise this window")
        add(.scrollToTop, "scroll to top", "go to top", "back to top", "scroll up to top", "top of page", "go to top of page")
        add(.scrollToBottom, "scroll to bottom", "go to bottom", "scroll down to bottom", "bottom of page", "go to bottom of page")
        add(.cancel, "stop", "cancel", "cancel that", "never mind", "nevermind", "forget it", "abort", "stop that", "stop it")
        add(.mute, "mute", "stop listening", "go to sleep", "be quiet", "pause listening")
        add(.startDictation, "start typing", "begin typing", "typing mode",
            "start dictation", "start dictating", "dictate", "dictation mode", "take dictation", "begin dictation")
        add(.stopDictation, "stop typing", "done typing", "end typing", "finish typing",
            "stop dictation", "stop dictating", "end dictation", "dictation off", "done dictating")
        return table
    }()

    // MARK: - Plugins

    /// After core exact phrases and dictation, before the catch-alls: every plugin whose trigger
    /// words appear is asked; the first claim in priority order wins.
    private static func parsePlugins(_ transcript: String, words: [String], plugins: [any MercuryPlugin],
                                     onConflict: (_ phrase: String, _ pluginIDs: [String]) -> Void) -> Command? {
        guard !plugins.isEmpty else { return nil }
        let raw = Array(normalizedWords(transcript).drop { leadingFillers.contains($0) })
        let spoken = Set(raw).union(words)
        let utterance = Utterance(transcript: transcript, rawWords: raw, words: words)
        var claims: [(id: String, command: PluginCommand)] = []
        for plugin in plugins where !plugin.triggerWords.isDisjoint(with: spoken) {
            if let command = plugin.parse(utterance) { claims.append((plugin.id, command)) }
        }
        guard let first = claims.first else { return nil }
        if claims.count > 1 { onConflict(words.joined(separator: " "), claims.map(\.id)) }
        return .plugin(id: first.id, first.command)
    }

    private static func parseScroll(_ words: [String]) -> Command? {
        guard let verb = words.first, ["scroll", "page", "move"].contains(verb), words.count >= 2 else { return nil }
        let directions: [String: ScrollDirection] = ["down": .down, "up": .up, "left": .left, "right": .right]
        // The direction can come anywhere: "scroll down a bit", "scroll all the way up".
        guard let index = words.dropFirst().firstIndex(where: { directions[$0] != nil }),
              let direction = directions[words[index]]
        else { return nil }
        var rest = words.dropFirst()
        rest.remove(at: index)
        let restSet = Set(rest)

        let allowed: Set<String> = [
            "all", "way", "to", "very", "little", "bit", "tad", "slightly", "lot", "lots", "much", "more",
            "again", "some", "further", "page", "one", "1", "top", "bottom",
        ]
        guard restSet.isSubset(of: allowed) else { return nil } // "scroll the sidebar down"

        if restSet.isSuperset(of: ["all", "way"]) || restSet.contains("top") || restSet.contains("bottom") {
            switch direction {
            case .up: return .scrollToTop
            case .down: return .scrollToBottom
            case .left, .right: return .scroll(direction, .lot)
            }
        }
        let amount: ScrollAmount
        if verb == "page" || restSet.contains("page") {
            amount = .page
        } else if !restSet.isDisjoint(with: ["little", "bit", "tad", "slightly"]) {
            amount = .little
        } else if !restSet.isDisjoint(with: ["lot", "lots", "way", "much", "further"]) {
            amount = .lot
        } else {
            amount = .normal
        }
        return .scroll(direction, amount)
    }

    // MARK: - Gaze ("this", "that", "here")

    /// Runs on words *with* articles: here "this" and "that" are the whole point.
    private static func parseDeictic(_ raw: [String]) -> Command? {
        var words = raw.drop { leadingFillers.contains($0) }
        while let last = words.last, trailingFillers.contains(last) { words = words.dropLast() }
        let deictic: Set<String> = ["this", "that", "here", "there", "it"]
        let phrase = Array(words)
        guard let last = phrase.last else { return nil }

        let clickVerbs: [[String]] = [["click"], ["click", "on"], ["tap"], ["tap", "on"], ["press"], ["open"], ["select"], ["hit"]]
        if deictic.contains(last) || (last == "one" && phrase.count >= 2 && deictic.contains(phrase[phrase.count - 2])) {
            let verb = Array(phrase.dropLast(last == "one" ? 2 : 1))
            if clickVerbs.contains(verb) { return .clickGaze }
        }
        let focusPhrases: Set<[String]> = [
            ["focus", "this", "window"], ["focus", "that", "window"], ["focus", "this"], ["focus", "here"],
            ["switch", "to", "this", "window"], ["switch", "to", "that", "window"], ["switch", "here"],
            ["this", "window"], ["that", "window"], ["go", "here"], ["focus", "there"],
        ]
        if focusPhrases.contains(phrase) { return .focusGazeWindow }
        return nil
    }

    // MARK: - AeroSpace workspaces

    /// Runs on raw words: "workspace a" needs its "a", which the article filter would drop.
    private static func parseWorkspace(_ raw: [String]) -> Command? {
        var words = Array(raw.drop { leadingFillers.contains($0) })
        // Not the general trailing fillers: "you" ends "double you" (W).
        while let last = words.last, ["please", "now", "thanks"].contains(last) { words.removeLast() }
        for tail in [["in", "aerospace"], ["using", "aerospace"], ["with", "aerospace"], ["on", "aerospace"]]
            where words.count > tail.count && Array(words.suffix(tail.count)) == tail { words.removeLast(tail.count) }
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

    // MARK: - AeroSpace join-with

    /// "join with left", "join with the window on the right", "join the window above", "join down".
    private static func parseJoin(_ words: [String]) -> Command? {
        guard words.first == "join", words.count >= 2 else { return nil }
        let directions: [String: String] = [
            "left": "left", "right": "right", "up": "up", "down": "down", "above": "up", "below": "down",
            "top": "up", "bottom": "down",
        ]
        let rest = words.dropFirst().filter { !["with", "on", "to", "window", "one", "next"].contains($0) }
        guard rest.count == 1, let direction = directions[rest[0]] else { return nil }
        return .joinWith(direction)
    }

    /// "move window left", "move this window right", "move left", "unjoin right", "separate up".
    /// Only a bare direction: "move window to the next screen" and "scroll left" are elsewhere.
    private static func parseMoveWindow(_ words: [String]) -> Command? {
        guard let verb = words.first, ["move", "unjoin", "separate", "detach"].contains(verb), words.count >= 2 else { return nil }
        let directions: [String: String] = [
            "left": "left", "right": "right", "up": "up", "down": "down", "above": "up", "below": "down",
        ]
        let rest = words.dropFirst().filter { !["window", "it", "out", "to", "the", "over"].contains($0) }
        guard rest.count == 1, let direction = directions[rest[0]] else { return nil }
        return .moveWindow(direction)
    }

    // MARK: - AeroSpace layouts

    /// "tiles", "switch to accordion layout", "make this window float", "toggle floating",
    /// "vertical layout", "rotate layout". Every word must belong to a layout phrase, so
    /// "scroll horizontal" or "open the accordion" don't qualify.
    private static func parseLayout(_ raw: [String]) -> Command? {
        var words = Array(raw.drop { leadingFillers.contains($0) })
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

    // MARK: - Quitting apps

    private static func parseQuit(_ words: [String]) -> Command? {
        guard let verb = words.first, ["quit", "close", "exit"].contains(verb), words.count >= 2 else { return nil }
        var target = Array(words.dropFirst())
        while let last = target.last, ["app", "application"].contains(last), target.count > 1 { target.removeLast() }
        // "close tab" / "close window" / "close this tab" are their own commands.
        if ["tab", "window", "this", "that", "it"].contains(target.last) { return nil }
        return .quitApp(target.joined(separator: " "))
    }

    // MARK: - Other / next window

    /// Raw words: "the other", "another" and "next" carry the meaning here.
    private static func parseOtherWindow(_ raw: [String]) -> Command? {
        var words = Array(raw.drop { leadingFillers.contains($0) })
        while let last = words.last, trailingFillers.contains(last) { words.removeLast() }
        for lead in [["switch", "to"], ["go", "to"], ["focus"], ["show"], ["switch"], ["jump", "to"]] where words.starts(with: lead) {
            words.removeFirst(lead.count)
            break
        }
        if words.first == "the" { words.removeFirst() }
        guard let first = words.first, ["other", "another", "next"].contains(first) else { return nil }
        var rest = Array(words.dropFirst())
        if rest.last == "window" || rest.last == "windows" { rest.removeLast() }
        if rest.isEmpty {
            // "other window" / "next window"; bare "next" / "another" mean something else.
            return words.count >= 2 ? .otherWindow(app: nil) : nil
        }
        // "next tab", "next workspace", "next page" belong to other commands.
        if ["tab", "workspace", "page", "desktop", "one"].contains(rest.last) { return nil }
        return .otherWindow(app: rest.joined(separator: " "))
    }

    // MARK: - Dictation in one breath

    private static let dictationStarts: [[String]] = [
        ["start", "typing"], ["begin", "typing"],
        ["start", "dictation"], ["start", "dictating"], ["begin", "dictation"], ["take", "dictation"], ["dictate"],
    ]
    private static let dictationStops: [[String]] = [
        ["stop", "typing"], ["done", "typing"], ["end", "typing"], ["finish", "typing"],
        ["stop", "dictation"], ["stop", "dictating"], ["end", "dictation"], ["done", "dictating"], ["dictation", "off"],
    ]

    /// "Start dictation. Can you check this? Stop dictation." → ("Can you check this?", stop).
    static func dictationRequest(_ transcript: String) -> (String, Bool)? {
        var tokens = wordRanges(transcript)
        while let first = tokens.first, leadingFillers.contains(first.word) { tokens.removeFirst() }
        guard let start = dictationStarts.first(where: { tokens.map(\.word).starts(with: $0) }), tokens.count > start.count else { return nil }
        let bodyStart = tokens[start.count - 1].range.upperBound
        let (body, stops) = trailingDictationStop(String(transcript[bodyStart...]))
        guard !body.isEmpty else { return nil }
        return (body, stops)
    }

    /// Splits a trailing "stop dictation" off dictated text, keeping the text's own punctuation.
    public static func trailingDictationStop(_ text: String) -> (body: String, stops: Bool) {
        let tokens = wordRanges(text)
        var body = text
        var stops = false
        for stop in dictationStops where tokens.count >= stop.count && Array(tokens.suffix(stop.count).map(\.word)) == stop {
            body = String(text[..<tokens[tokens.count - stop.count].range.lowerBound])
            stops = true
            break
        }
        // Leading: the "." or "," after "Start dictation". Trailing: whitespace and separators
        // only, so "…has fixed it? Stop dictation." keeps its "?".
        var trimmed = Substring(body.trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: ",:;"))))
        while let first = trimmed.first, ".,:;!-—".contains(first) || first.isWhitespace { trimmed = trimmed.dropFirst() }
        return (String(trimmed), stops)
    }

    // MARK: - Agents and windows

    private static func parseAgent(_ transcript: String, words: [String]) -> Command? {
        guard let first = words.first else { return nil }

        if ["tell", "ask", "message"].contains(first), let command = parseTell(transcript) { return command }
        // "talk to <agent>" / "chat with <agent>"
        for lead in [["talk", "to"], ["speak", "to"], ["chat", "with"], ["open", "chat", "with"]] where words.starts(with: lead) {
            let target = cleanTarget(Array(words.dropFirst(lead.count)))
            if !target.isEmpty { return .talkTo(target) }
        }
        // "switch to the <name> window"
        if words.last == "window", words.count >= 3 {
            for lead in [["switch", "to"], ["go", "to"], ["show"], ["open"], ["focus"], ["bring", "up"]] where words.starts(with: lead) {
                let target = Array(words.dropFirst(lead.count).dropLast())
                if !target.isEmpty { return .focusWindow(target.joined(separator: " ")) }
            }
        }
        return nil
    }

    /// "tell <agent> to <message>", "ask <agent> to …", "tell <agent> that …", "ask <agent>, …".
    /// Split on the first "to"/"that" after the agent's name, working on the original text so
    /// the message keeps the speaker's casing and punctuation (it's going to be typed).
    private static func parseTell(_ transcript: String) -> Command? {
        var tokens = wordRanges(transcript)
        while let firstToken = tokens.first, leadingFillers.contains(firstToken.word) { tokens.removeFirst() }
        guard tokens.count >= 3 else { return nil }

        var split: (targetEnd: Int, messageStart: String.Index)?
        for i in 2..<tokens.count where ["to", "that"].contains(tokens[i].word) {
            split = (i, tokens[i].range.upperBound)
            break
        }
        if split == nil, tokens[0].word == "ask", let comma = transcript.firstIndex(of: ","),
           let end = tokens.firstIndex(where: { $0.range.lowerBound > comma }), end >= 2 {
            split = (end, transcript.index(after: comma))
        }
        guard let split else { return nil }
        let target = cleanTarget(tokens[1..<split.targetEnd].map(\.word))
        var message = transcript[split.messageStart...]
            .trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: ":,")))
        if message.hasSuffix(".") && !message.hasSuffix("..") { message.removeLast() }
        guard !target.isEmpty, !message.isEmpty else { return nil }
        return .tell(target, message: message.prefix(1).uppercased() + message.dropFirst())
    }

    /// Lowercased words with their ranges in the original string (same word rule as `normalizedWords`).
    static func wordRanges(_ text: String) -> [(word: String, range: Range<String.Index>)] {
        var result: [(String, Range<String.Index>)] = []
        var start: String.Index?
        var index = text.startIndex
        while index < text.endIndex {
            let ch = text[index]
            if ch.isLetter || ch.isNumber || ch == "'" {
                if start == nil { start = index }
            } else if let s = start {
                result.append((text[s..<index].lowercased(), s..<index))
                start = nil
            }
            index = text.index(after: index)
        }
        if let s = start { result.append((text[s...].lowercased(), s..<text.endIndex)) }
        return result
    }

    /// "the frontend agent" → "frontend": the kind-of-thing words aren't in window titles.
    private static func cleanTarget(_ words: [String]) -> String {
        var target = words.filter { !articles.contains($0) }
        while let last = target.last, ["agent", "session", "chat", "conversation", "thread", "bot"].contains(last), target.count > 1 {
            target.removeLast()
        }
        return target.joined(separator: " ")
    }

    // MARK: - Tabs

    private static let ordinals: [String: Int] = [
        "first": 1, "second": 2, "third": 3, "fourth": 4, "fifth": 5, "sixth": 6, "seventh": 7,
        "eighth": 8, "ninth": 9, "tenth": 10, "1st": 1, "2nd": 2, "3rd": 3, "4th": 4, "5th": 5,
    ]
    private static let cardinals: [String: Int] = [
        "one": 1, "two": 2, "three": 3, "four": 4, "five": 5, "six": 6, "seven": 7, "eight": 8, "nine": 9, "ten": 10,
    ]
    private static let tabVerbs: [[String]] = [
        ["switch", "to"], ["go", "to"], ["jump", "to"], ["change", "to"], ["open"], ["select"], ["show"],
    ]

    private static func parseTab(_ words: [String]) -> Command? {
        var rest = words[...]
        for verb in tabVerbs where rest.starts(with: verb) {
            rest = rest.dropFirst(verb.count)
            break
        }
        guard let tabIndex = rest.firstIndex(of: "tab") else { return nil }
        let before = Array(rest[..<tabIndex])
        let after = Array(rest[rest.index(after: tabIndex)...])
        let fromRight = after.contains("right")

        // "third tab (from the left)", "last tab", "second to last tab"
        if before.count == 1, let n = ordinals[before[0]] {
            return .selectTab(fromRight ? -n : n)
        }
        if before == ["last"] { return .selectTab(-1) }
        // "tab three", "tab number three", "tab 3"
        if before.isEmpty {
            let spec = after.filter { $0 != "number" }
            if spec.count == 1, let n = cardinals[spec[0]] ?? Int(spec[0]) { return .selectTab(n) }
            return nil
        }
        // "the YouTube tab": only when the words before "tab" name it and nothing follows.
        // Needs a lead verb, so "click on the settings tab" stays an element click.
        guard rest.startIndex != words.startIndex, after.isEmpty else { return nil }
        let name = before.joined(separator: " ")
        if ["next", "previous", "new", "close", "this"].contains(name) { return nil }
        return .switchToTab(name)
    }

    // MARK: - Typing, keys and URLs

    private static func parseTyping(_ transcript: String, words: [String]) -> Command? {
        guard let first = words.first, first == "type" || (first == "write" && words.count > 1) else { return nil }
        var text = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let range = text.range(of: first, options: [.caseInsensitive]) else { return nil }
        text = String(text[range.upperBound...]).trimmingCharacters(in: .whitespaces)
        while let c = text.first, [":", ",", "-", "—"].contains(c) {
            text = String(text.dropFirst()).trimmingCharacters(in: .whitespaces)
        }
        for lead in ["in ", "out "] where text.lowercased().hasPrefix(lead) {
            text = String(text.dropFirst(lead.count))
        }
        var pressEnter = false
        let lowered = text.lowercased()
        for suffix in [
            " and press enter", " and hit enter", " and press return", " and hit return", " then press enter",
            " and submit", " and send", " and enter",
        ] {
            if let r = lowered.range(of: suffix, options: [.backwards]) {
                let tail = lowered[r.upperBound...].trimmingCharacters(in: .punctuationCharacters.union(.whitespaces))
                if tail.isEmpty {
                    text = String(text[..<text.index(text.startIndex, offsetBy: lowered.distance(from: lowered.startIndex, to: r.lowerBound))])
                    pressEnter = true
                    break
                }
            }
        }
        // Parakeet ends sentences with a full stop the user didn't dictate.
        if text.hasSuffix(".") && !text.hasSuffix("..") { text.removeLast() }
        text = text.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return nil }
        return .type(text, pressEnter: pressEnter)
    }

    private static func parseKey(_ words: [String]) -> Command? {
        guard words.count == 2, ["press", "hit", "push"].contains(words[0]) else { return nil }
        switch words[1] {
        case "enter", "return", "submit": return .pressKey(.enter)
        case "escape", "esc": return .pressKey(.escape)
        case "tab": return .pressKey(.tab)
        case "space", "spacebar": return .pressKey(.space)
        case "delete", "backspace": return .pressKey(.delete)
        default: return nil
        }
    }

    private static let topLevelDomains = "com|org|net|io|ai|dev|app|co|gov|edu|tv|me|uk|de|ca|us|gg|so|xyz|info|news|fm|ly|sh"

    private static func parseURL(_ transcript: String, words: [String]) -> Command? {
        let leads: [[String]] = [["go", "to"], ["open"], ["visit"], ["navigate", "to"], ["load"], ["browse", "to"]]
        guard let lead = leads.first(where: { words.starts(with: $0) }), words.count > lead.count else { return nil }
        let rest = Array(words.dropFirst(lead.count))

        // Written form: Parakeet usually transcribes "youtube.com".
        let pattern = #"(?i)\b((?:[a-z0-9-]+\.)+(?:\#(topLevelDomains)))\b(/[^\s]*)?"#
        if let match = transcript.range(of: pattern, options: .regularExpression) {
            var url = String(transcript[match]).lowercased()
            if url.hasSuffix(".") { url.removeLast() }
            return .openURL(url)
        }
        // Spoken form: "youtube dot com".
        if let dot = rest.firstIndex(of: "dot"), dot > 0, dot + 1 < rest.count,
           topLevelDomains.split(separator: "|").contains(Substring(rest[dot + 1])), dot + 2 == rest.count {
            return .openURL(rest[..<dot].joined() + "." + rest[dot + 1])
        }
        return nil
    }

    private static func parseSwitch(_ words: [String]) -> Command? {
        var target: ArraySlice<String>
        if words.count >= 3, ["switch", "swap", "change", "jump", "flip"].contains(words[0]), words[1] == "to" {
            target = words.dropFirst(2)
        } else if words.count >= 2, ["focus", "activate"].contains(words[0]) {
            target = words.dropFirst(1)
        } else if words.count >= 3, words[0] == "bring", words[1] == "up" {
            target = words.dropFirst(2)
        } else {
            return nil
        }
        while let last = target.last, ["app", "application", "window"].contains(last), target.count > 1 {
            target = target.dropLast()
        }
        return .switchToApp(target.joined(separator: " "))
    }
}
