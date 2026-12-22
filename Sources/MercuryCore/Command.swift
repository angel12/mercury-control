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
    /// "Go to youtube.com": open HTTPS in the default browser.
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
        let coreVerbs = ["move", "scroll", "switch", "close", "quit", "click", "press", "focus", "tell"]
        let verbs = coreVerbs + extraVerbs.filter { !coreVerbs.contains($0) }
        let directionSlips = ["laughed": "left", "lift": "left", "loft": "left", "write": "right", "rite": "right", "doubt": "down"]
        guard let first = words.first, !verbs.contains(first) else { return nil }
        let matches = Set(verbs.filter { FuzzyMatcher.soundex($0) == FuzzyMatcher.soundex(first) })
        guard matches.count == 1, let verb = matches.first, !["close", "quit"].contains(verb) else { return nil }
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
        if let command = parseOtherWindow(normalizedWords(transcript)) { return command }
        if let command = parseQuit(words) { return command }
        if let command = parseDeictic(normalizedWords(transcript)) { return command }
        if let command = parseAgent(transcript, words: words) { return command }
        if let command = parseTyping(transcript, words: words) { return command }
        if let command = parseKey(words) { return command }
        if let command = parseURL(transcript, words: words) { return command }
        if let command = parseTab(words) { return command }
        if let command = parseScroll(words) { return command }
        if let command = parsePlugins(transcript, words: words, plugins: plugins, onConflict: onConflict) { return command }
        // Workspace plugins get first refusal. Unqualified focus requests can
        // still refer to a visible control, such as the address bar.
        if focusLeads.contains(where: { words.starts(with: $0) }) { return .other(transcript) }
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
            if ch == "’" { return "'" }
            return ch.isLetter || ch.isNumber || ch == "'" ? ch : " "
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
        add(.undo, "undo")
        add(.closeWindow, "close window")
        add(.minimizeWindow, "minimize window", "minimize", "minimise window", "minimise")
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

    /// After fixed, dictation, window, quit, gaze, agent, typing, key, URL, tab and scroll commands: every plugin whose trigger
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

    // MARK: - Quitting apps

    public static func matchesQuitTarget(_ target: String, appName: String) -> Bool {
        let spoken = appNameWords(target).joined()
        return !spoken.isEmpty && spoken == appNameWords(appName).joined()
    }

    private static func parseQuit(_ words: [String]) -> Command? {
        guard let verb = words.first, ["quit", "close", "exit"].contains(verb), words.count >= 2 else { return nil }
        var target = Array(words.dropFirst())
        while let last = target.last, ["app", "application"].contains(last), target.count > 1 { target.removeLast() }
        // "close tab" / "close window" / "close this tab" are their own commands.
        if ["tab", "window", "this", "that", "it", "app", "application"].contains(target.last) { return nil }
        return .quitApp(target.joined(separator: " "))
    }

    // MARK: - Other / next window

    /// Raw words: "the other", "another" and "next" carry the meaning here.
    private static func parseOtherWindow(_ raw: [String]) -> Command? {
        var words = Array(raw.drop { leadingFillers.contains($0) })
        while let last = words.last, trailingFillers.contains(last) { words.removeLast() }
        var explicitSwitch = false
        // “Select/move focus to the next field” is about the screen unless it says “window”.
        let onScreen = words.first == "select" || words.first == "choose" || focusLeads.contains { words.starts(with: $0) }
        for lead in focusLeads + [["switch", "to"], ["go", "to"], ["focus"], ["show"], ["switch"], ["jump", "to"], ["select"], ["choose"]] where words.starts(with: lead) {
            explicitSwitch = true
            words.removeFirst(lead.count)
            break
        }
        if words.first == "the" { words.removeFirst() }
        guard let first = words.first, ["other", "another", "next"].contains(first) else { return nil }
        var rest = Array(words.dropFirst())
        let namesWindow = rest.last == "window" || rest.last == "windows"
        guard namesWindow || (explicitSwitch && !onScreen) else { return nil }
        if namesWindow { rest.removeLast() }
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

    private static let focusLeads = [["move", "focus", "to"], ["focus", "on"], ["focus", "to"]]

    public static func appNameWords(_ name: String) -> [String] {
        normalizedWords(name).filter { !articles.contains($0) }
    }

    /// Only use a bare “select” as navigation if a running app matches exactly.
    public static func windowAppQuery(_ command: Command) -> String? {
        switch command {
        case .focusWindow(let name), .switchToApp(let name): return name
        case .other(let text):
            let words = coreWords(text)
            for lead in navigationLeads + [["select"], ["choose"]] where words.starts(with: lead) && words.count > lead.count {
                return words.dropFirst(lead.count).joined(separator: " ")
            }
            return nil
        default: return nil
        }
    }

    /// Phrases that may open an app that has no window, unlike “select”.
    public static func asksForApp(_ text: String) -> Bool {
        let words = coreWords(text)
        return navigationLeads.contains { words.starts(with: $0) }
    }

    /// `.other` only carries the last two for names like “Window Tidy”; the rest are app switches.
    private static let navigationLeads = focusLeads + [["switch", "to"], ["focus"]]

    /// “Select New Window” can name a control as well as a window.
    public static func windowControlLabel(_ text: String) -> String? {
        let words = coreWords(text)
        guard let verb = words.first, ["select", "choose"].contains(verb), words.count > 2, words.last == "window" else { return nil }
        return words.dropFirst().joined(separator: " ")
    }

    private static func parseAgent(_ transcript: String, words: [String]) -> Command? {
        guard let first = words.first else { return nil }

        if ["tell", "ask", "message"].contains(first), let command = parseTell(transcript) { return command }
        // "talk to <agent>" / "chat with <agent>"
        for lead in [["talk", "to"], ["speak", "to"], ["chat", "with"], ["open", "chat", "with"]] where words.starts(with: lead) {
            let target = cleanTarget(Array(words.dropFirst(lead.count)))
            if !target.isEmpty { return .talkTo(target) }
        }
        let leads = focusLeads + [["switch", "to"], ["go", "to"], ["bring", "up"],
                                 ["show"], ["open"], ["focus"], ["select"], ["choose"]]
        guard let lead = leads.first(where: { words.starts(with: $0) }) else { return nil }
        var target = words.dropFirst(lead.count)
        if target.first == "window", let marker = target.dropFirst().first,
           ["named", "called", "titled"].contains(marker) {
            target = target.dropFirst(2)
        } else if target.last == "window" {
            target = target.dropLast()
            // “Select New Window” names a command, never a window called “new”.
            if target == ["new"], ["select", "choose"].contains(first) { return nil }
        } else {
            return nil
        }
        return target.isEmpty ? nil : .focusWindow(target.joined(separator: " "))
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
            if spec.count == 1, let n = cardinals[spec[0]] ?? Int(spec[0]), n >= 1 { return .selectTab(n) }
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
        if words.starts(with: ["switch", "to", "window"]) || words.starts(with: ["focus", "window"]) { return nil }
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
