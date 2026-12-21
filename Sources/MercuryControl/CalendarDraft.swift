import AppKit
import Foundation
import UniformTypeIdentifiers

/// A local event, never a meeting request. No contacts, accounts or model lookups.
struct CalendarDraft {
    let id = UUID()
    let startedAt: ContinuousClock.Instant
    var deadline: ContinuousClock.Instant { startedAt + .seconds(90) }
    private(set) var revision = UUID()
    private(set) var paused = false
    private(set) var changedAt: ContinuousClock.Instant
    private(set) var title: String
    var inviteeName: String? {
        let prefix = "Lunch with "
        return title.hasPrefix(prefix) ? String(title.dropFirst(prefix.count)) : nil
    }
    private let day: Date
    private let calendar: Calendar
    private(set) var start: Date?
    private(set) var minutes: Int

    private static func namedLunch(_ names: ArraySlice<String>) -> String? {
        // Keep SUMMARY within one line and exclude iCalendar delimiters.
        guard (1...3).contains(names.count),
              names.allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isLetter) }) else { return nil }
        let title = "Lunch with " + names.joined(separator: " ").capitalized
        return title.utf8.count <= 65 ? title : nil
    }

    init?(words: [String], now: Date = Date(), zone: TimeZone = .current,
          instant: ContinuousClock.Instant = .now) {
        guard words.starts(with: ["task", "draft", "lunch"]),
              let tomorrow = words.firstIndex(of: "tomorrow"), tomorrow >= 3 else { return nil }
        let details = words[3..<tomorrow]
        if details.isEmpty { title = "Lunch" }
        else {
            guard details.first == "with", let named = Self.namedLunch(details.dropFirst()) else { return nil }
            title = named
        }
        let rest = words.dropFirst(tomorrow + 1)
        let schedule = rest.prefix { $0 != "for" }
        let duration = rest.dropFirst(schedule.count).joined(separator: " ")
        switch duration {
        case "", "for an hour", "for one hour", "for 1 hour", "for 60 minutes": minutes = 60
        case "for 30 minutes", "for thirty minutes", "for half an hour": minutes = 30
        default: return nil
        }
        var local = Calendar(identifier: .gregorian)
        local.timeZone = zone
        guard let day = local.date(byAdding: .day, value: 1, to: local.startOfDay(for: now)) else { return nil }
        self.day = day
        if !schedule.isEmpty {
            guard schedule.first == "at",
                  let choice = CalendarSimulation.LunchTime(phrase: schedule.dropFirst().joined(separator: " ")),
                  let start = Self.resolve(choice, on: day, calendar: local) else { return nil }
            self.start = start
        }
        calendar = local
        startedAt = instant
        changedAt = instant
    }

    private static func resolve(_ time: CalendarSimulation.LunchTime, on day: Date, calendar: Calendar) -> Date? {
        guard let date = calendar.date(bySettingHour: time == .noon ? 12 : 13, minute: 0, second: 0,
                                       of: day, matchingPolicy: .strict),
              calendar.isDate(date, inSameDayAs: day) else { return nil }
        return date
    }

    enum Correction {
        case duration(Int), time(CalendarSimulation.LunchTime), title(String)

        init?(_ phrase: String) {
            switch phrase {
            case "make it 30 minutes", "make it thirty minutes": self = .duration(30)
            case "make it an hour", "make it one hour", "make it 1 hour": self = .duration(60)
            case "remove name": self = .title("Lunch")
            case _ where phrase.hasPrefix("change name to "):
                let names = phrase.components(separatedBy: " ").dropFirst(3)
                guard let title = CalendarDraft.namedLunch(names) else { return nil }
                self = .title(title)
            default:
                guard let prefix = ["set time to ", "change time to "].first(where: { phrase.hasPrefix($0) }),
                      let time = CalendarSimulation.LunchTime(phrase: String(phrase.dropFirst(prefix.count))) else { return nil }
                self = .time(time)
            }
        }
    }

    mutating func setPaused(_ value: Bool, at instant: ContinuousClock.Instant) {
        guard paused != value, instant > changedAt, instant < deadline else { return }
        paused = value
        changedAt = instant
        // A save requested before a pause must stay invalid after resume.
        revision = UUID()
    }

    mutating func correct(_ phrase: String, spokenAt: ContinuousClock.Instant) {
        guard !paused, spokenAt > changedAt, spokenAt < deadline, let correction = Correction(phrase) else { return }
        changedAt = spokenAt
        switch correction {
        case .title(let value):
            guard title != value else { return }
            title = value
        case .duration(let value):
            guard value != minutes else { return }
            minutes = value
        case .time(let time):
            guard let date = Self.resolve(time, on: day, calendar: calendar), date != start else { return }
            start = date
        }
        revision = UUID()
    }

    var summary: String {
        let formatter = DateFormatter()
        formatter.timeZone = calendar.timeZone
        guard let start else {
            formatter.setLocalizedDateFormatFromTemplate("EEE MMM d y")
            return "\(title) · \(formatter.string(from: day)) · \(minutes) min · Choose a time"
        }
        formatter.setLocalizedDateFormatFromTemplate("EEE MMM d y jmm z")
        return "\(title) · \(formatter.string(from: start)) · \(minutes) min"
    }

    func iCalendar(stamp: Date = Date()) -> Data? {
        guard !paused, let start else { return nil }
        let end = start.addingTimeInterval(Double(minutes * 60))
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        let lines = [
            "BEGIN:VCALENDAR", "VERSION:2.0", "PRODID:-//Mercury Control//Calendar Draft//EN",
            "BEGIN:VEVENT", "UID:\(id.uuidString)@mercury.local", "DTSTAMP:" + formatter.string(from: stamp),
            "DTSTART:" + formatter.string(from: start), "DTEND:" + formatter.string(from: end),
            "SUMMARY:" + title, "END:VEVENT", "END:VCALENDAR", ""
        ]
        return Data(lines.joined(separator: "\r\n").utf8)
    }
}

@MainActor @Observable
final class PendingSpeech {
    private var ids: Set<UUID> = []
    var isEmpty: Bool { ids.isEmpty }
    func hasOtherSpeech(than id: UUID?) -> Bool { ids.contains { $0 != id } }

    private(set) var latest: UUID?

    func begin(_ id: UUID) {
        ids.insert(id)
        latest = id
    }

    func resolve(_ id: UUID) {
        ids.remove(id)
        if ids.isEmpty { latest = nil }
    }

    func reset() {
        ids.removeAll()
        latest = nil
    }
}

@MainActor @Observable
final class CalendarDraftReview {
    private let speech: PendingSpeech
    private(set) var draft: CalendarDraft
    private(set) var error: String?
    private(set) var inviteeStatus: String?
    private var panel: NSSavePanel?
    private var timer: Task<Void, Never>?
    enum Outcome { case handedOff, unverified, discarded, exported, added, uncertain, activationFailed, needsAccessibility }
    private var launch: Task<Void, Never>?
    private var monitors: [Any] = []
    var openingCalendar: Bool { launch != nil }
    enum CalendarStep: Equatable { case idle, verifying(UUID), requesting(UUID), confirming(UUID), editor(UUID, CalendarEditor), saving }
    private(set) var calendarStep: CalendarStep = .idle
    private var writer: CalendarEventWriter?
    private var finish: ((Outcome) -> Void)?

    init(_ draft: CalendarDraft, speech: PendingSpeech, finish: @escaping (Outcome) -> Void) {
        self.speech = speech
        self.draft = draft
        self.finish = finish
        timer = Task { [weak self, deadline = draft.deadline] in
            do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            self?.stop()
        }
    }

    // Only the explicit combined task activates Calendar. Once activation finishes,
    // release the takeover monitors so the user can interact with the review window.
    func openCalendar(initialToken: InputInterlock,
                      fixture: (@MainActor (InputInterlock, ContinuousClock.Instant) async throws -> CuaDriver.Window)?) {
        guard finish != nil, launch == nil else { return }
        let token = InputInterlock(checkConsole: fixture == nil)
        if fixture == nil {
            do {
                monitors = try token.installCalendarMonitors { [weak self] in
                    Task { @MainActor in
                        if self?.openingCalendar == true { self?.stop() }
                    }
                }
            } catch ActionExecutor.Failure.needsAccessibility {
                complete(.needsAccessibility)
                return
            } catch {
                complete(.activationFailed)
                return
            }
        }
        let open = fixture ?? ActionExecutor.openCalendar
        launch = Task { [weak self] in
            guard let self, !Task.isCancelled else { return }
            do {
                while draft.paused {
                    try await Task.sleep(for: .milliseconds(100))
                }
                try initialToken.check()
                try token.check()
                try Task.checkCancellation()
                guard ContinuousClock.now < draft.deadline else { stop(); return }
                _ = try await open(token, draft.deadline)
                try Task.checkCancellation()
                try token.check()
                guard ContinuousClock.now < draft.deadline else { stop(); return }
                endLaunch()
            } catch ActionExecutor.Failure.interrupted {
                stop()
            } catch ActionExecutor.Failure.needsAccessibility {
                complete(.needsAccessibility)
            } catch {
                complete(Task.isCancelled || token.stopped || initialToken.stopped ? .discarded : .activationFailed)
            }
        }
    }

    private func endLaunch() {
        for monitor in monitors { NSEvent.removeMonitor(monitor) }
        monitors.removeAll()
        launch = nil
    }

    private(set) var destination: CalendarEditor? { didSet { publishAccess?(access) } }
    private var recipient: CalendarEditor.Recipient? { didSet { publishAccess?(access) } }
    var publishAccess: ((InviteeField.Access) -> Void)? { didSet { publishAccess?(access) } }
    var access: InviteeField.Access {
        guard finish != nil, !draft.paused, draft.inviteeName != nil else { return .disabled }
        guard let destination else { return .eitherEditor }
        guard let recipient else { return .disabled }
        return .verified(destination, recipient)
    }
    var canSearchInvitees: Bool {
        if case .disabled = access { return false }
        return recipient?.stillRunning() ?? true
    }

    var canExport: Bool { destination == nil && calendarStep == .idle && ready }

    @discardableResult
    func prepareEditor(_ editor: CalendarEditor, revision: UUID,
                       installed: @escaping @Sendable (CalendarEditor) -> Bool = { $0.installed() }) -> Task<Void, Never>? {
        guard canExport, draft.revision == revision else { return nil }
        return verifyEditor(editor, installed: installed) { review in
            review.calendarStep = .editor(UUID(), editor)
        }
    }

    private func verifyEditor(_ editor: CalendarEditor, installed: @escaping @Sendable (CalendarEditor) -> Bool,
                              then proceed: @escaping @MainActor (CalendarDraftReview) -> Void) -> Task<Void, Never> {
        let id = UUID()
        let revision = draft.revision
        calendarStep = .verifying(id)
        error = nil
        return Task { [weak self] in
            let available = await Task.detached { installed(editor) }.value
            guard let self, calendarStep == .verifying(id) else { return }
            guard available, ready, draft.revision == revision else {
                cancelCalendar()
                error = available ? "Review the draft again." : "Couldn’t verify \(editor.rawValue) in Applications."
                return
            }
            proceed(self)
        }
    }

    typealias OpenEditor = @MainActor (CalendarEditor, Data, ContinuousClock.Instant,
                                        @escaping @MainActor @Sendable (CalendarEditor.Recipient?) -> Void) throws -> Void

    @discardableResult
    func confirmEditor(_ id: UUID, installed: @escaping @Sendable (CalendarEditor) -> Bool = { $0.installed() },
                       open: @escaping OpenEditor = { try $0.open($1, deadline: $2, completion: $3) }) -> Task<Void, Never>? {
        guard case .editor(id, let editor) = calendarStep, ready, destination == nil else { return nil }
        return verifyEditor(editor, installed: installed) { review in
            review.submit(editor, open: open)
        }
    }

    private func submit(_ editor: CalendarEditor, open: OpenEditor) {
        guard let data = draft.iCalendar() else { cancelCalendar(); return }
        // Once submitted, only invitee search in the chosen app and task controls remain.
        destination = editor
        calendarStep = .idle
        target = nil
        inviteeStatus = nil
        do {
            try open(editor, data, draft.deadline) { [weak self] accepted in
                guard let self, finish != nil else { return }
                recipient = accepted
                guard accepted == nil else { return }
                error = "Couldn’t verify opening the draft. Check \(editor.rawValue) for the event. Invitee search is off."
            }
        } catch ActionExecutor.Failure.interrupted {
            destination = nil
            stop()
        } catch CocoaError.executableNotLoadable {
            destination = nil
            self.error = "Couldn’t verify \(editor.rawValue) in Applications."
        } catch {
            destination = nil
            self.error = "Couldn’t prepare the event file."
        }
    }

    private var ready: Bool {
        finish != nil && !openingCalendar && !draft.paused && draft.start != nil && panel == nil && speech.isEmpty && ContinuousClock.now < draft.deadline
    }

    func stop() {
        if destination == nil { complete(.discarded) }
        else { complete(recipient == nil ? .unverified : .handedOff) }
    }

    private func complete(_ outcome: Outcome) {
        guard let finish else { return }
        self.finish = nil
        publishAccess?(.disabled)
        timer?.cancel()
        launch?.cancel()
        endLaunch()
        panel?.cancel(nil)
        panel = nil
        cancelCalendar()
        finish(outcome)
    }

    func handle(_ phrase: String, spokenAt: ContinuousClock.Instant) {
        switch phrase {
        case "pause", "pause task": setPaused(true, at: spokenAt)
        case "resume", "resume task": setPaused(false, at: spokenAt)
        default:
            if let destination {
                if !draft.paused, spokenAt > draft.changedAt, CalendarDraft.Correction(phrase) != nil {
                    inviteeStatus = "Make changes in \(destination.rawValue)."
                }
            } else {
                update { $0.correct(phrase, spokenAt: spokenAt) }
            }
        }
    }

    func setPaused(_ value: Bool, at instant: ContinuousClock.Instant = .now) {
        update { $0.setPaused(value, at: instant) }
    }

    private func update(_ edit: (inout CalendarDraft) -> Void) {
        guard finish != nil, calendarStep != .saving, ContinuousClock.now < draft.deadline else { return }
        let old = draft.revision
        edit(&draft)
        guard old != draft.revision else { return }
        publishAccess?(access)
        inviteeStatus = nil
        cancelCalendar()
        let obsolete = panel
        panel = nil
        obsolete?.cancel(nil)
        error = nil
    }

    // Only the latest utterance can own a target. Never acquire a replacement after recognition.
    private var target: (id: UUID, field: InviteeField)?

    private func permits(_ field: InviteeField) -> Bool {
        access.allows(field.focus.app, pid: field.focus.pid)
    }

    func captureInvitee(_ id: UUID, field: InviteeField?) {
        target = nil
        guard speech.latest == id, canSearchInvitees, !draft.paused, !openingCalendar,
              panel == nil, calendarStep == .idle, let field, finish != nil,
              permits(field) else { return }
        target = (id, field)
    }

    func retireInvitee(_ id: UUID) {
        if target?.id == id { target = nil }
    }

    var inviteeHint: String {
        switch destination {
        case .calendar: "Focus the empty Invitees field in Calendar."
        case .outlook: "Focus the empty Attendees field in Outlook."
        case nil: "Focus an empty Invitees field in Calendar or Attendees field in Outlook."
        }
    }

    func fillInvitee(spokenAt: ContinuousClock.Instant, utterance: UUID?, driver: InviteeField.Driver) async {
        let revision = draft.revision
        func current() -> Bool {
            finish != nil && !draft.paused && !openingCalendar && panel == nil && calendarStep == .idle &&
                draft.revision == revision && spokenAt > draft.changedAt && ContinuousClock.now < draft.deadline &&
                !speech.hasOtherSpeech(than: utterance) && !Task.isCancelled && InputInterlock.current?.stopped == false
        }
        guard current(), let name = draft.inviteeName else { return }
        defer {
            if let destination, let recipient, !recipient.stillRunning(), finish != nil {
                inviteeStatus = "Invitee search ended when \(destination.rawValue) closed."
            }
        }
        guard canSearchInvitees else { return }
        inviteeStatus = inviteeHint
        guard let initial = target, initial.id == utterance, speech.latest == utterance,
              let live = await driver.read(access), current(), initial.field.matches(live), permits(live) else { return }
        do {
            try driver.insert(live, name, draft.deadline)
            inviteeStatus = "Check the suggestions and choose the guest in the event editor."
        } catch {
            inviteeStatus = "Couldn’t verify the edit. Check the invitee field."
        }
    }

    func cancelCalendar() {
        calendarStep = .idle
        writer = nil
    }

    // Permission and authorization to create this particular event are separate.
    @discardableResult
    func prepareCalendar(revision: UUID, using writer: CalendarEventWriter) -> Task<Void, Never>? {
        guard canExport, draft.revision == revision else { return nil }
        let id = UUID()
        calendarStep = .requesting(id)
        error = nil
        return Task { [weak self] in
            guard self?.calendarStep == .requesting(id) else { return }
            let granted = (try? await writer.requestAccess()) == true
            guard let self, self.calendarStep == .requesting(id) else { return }
            guard ready, draft.revision == revision, granted else {
                cancelCalendar()
                error = granted ? "Review the draft again before adding it." :
                    "Calendar access unavailable. Check System Settings or export an .ics file."
                return
            }
            self.writer = writer
            calendarStep = .confirming(id)
        }
    }

    func confirmCalendar(_ id: UUID) {
        guard calendarStep == .confirming(id), let writer, ready, let start = draft.start else { return }
        calendarStep = .saving
        self.writer = nil
        let event = CalendarEventWriter.Event(title: draft.title, start: start,
                                               end: start.addingTimeInterval(Double(draft.minutes * 60)))
        switch writer.save(event) {
        case .saved: complete(.added)
        case .uncertain: complete(.uncertain)
        case .unavailable:
            calendarStep = .idle
            error = "No calendar available. Check your default calendar or export an .ics file."
        }
    }

    var canConfirmCalendar: Bool {
        switch calendarStep {
        case .confirming, .editor: return ready
        default: return false
        }
    }

    func export(revision: UUID) {
        guard canExport, revision == draft.revision else { return }
        error = nil
        let sheet = NSSavePanel()
        sheet.allowedContentTypes = [UTType(filenameExtension: "ics") ?? .data]
        sheet.nameFieldStringValue = "Lunch.ics"
        sheet.message = draft.summary
        panel = sheet
        sheet.begin { [weak self, weak sheet] response in
            guard let self, let sheet, self.panel === sheet else { return }
            self.panel = nil
            guard response == .OK, let url = sheet.url else { return }
            do {
                try self.commit(revision: revision) { data in
                    guard DesktopSession.consoleAvailable() else { throw ActionExecutor.Failure.interrupted }
                    try data.write(to: url, options: .atomic)
                }
            } catch ActionExecutor.Failure.interrupted {
                self.stop()
            } catch {
                self.error = "Couldn’t export the draft. Choose another location."
            }
        }
    }

    func commit(revision: UUID, now: ContinuousClock.Instant = .now, write: (Data) throws -> Void) rethrows {
        guard finish != nil, destination == nil, !openingCalendar, calendarStep == .idle, draft.revision == revision else { return }
        guard now < draft.deadline else { stop(); return }
        guard speech.isEmpty else {
            error = "Speech was still being processed. Review the draft and export again."
            return
        }
        guard let data = draft.iCalendar() else { return }
        try write(data)
        complete(.exported)
    }
}
