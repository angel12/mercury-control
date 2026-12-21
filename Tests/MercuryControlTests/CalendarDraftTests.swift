import Foundation
import MercuryCore
import Testing
@testable import MercuryControl

@MainActor @Suite struct CalendarDraftTests {
    private let request = "task draft lunch with Sam tomorrow at noon"

    @Test func localTomorrowAcrossDaylightSaving() throws {
        let now = try #require(ISO8601DateFormatter().date(from: "2026-03-08T06:30:00Z"))
        let zone = try #require(TimeZone(identifier: "America/Denver"))
        let words = CommandParser.normalizedWords("task draft lunch with Sam tomorrow")
        var draft = try #require(CalendarDraft(words: words, now: now, zone: zone))
        let day = DateFormatter()
        day.timeZone = zone
        day.setLocalizedDateFormatFromTemplate("EEE MMM d y")
        #expect(draft.summary.contains(day.string(from: now.addingTimeInterval(12 * 3600))))
        draft.correct("set time to noon", spokenAt: draft.startedAt + .seconds(1))
        let data = try #require(draft.iCalendar(stamp: now))
        let file = try #require(String(data: data, encoding: .utf8))
        #expect(file.contains("DTSTART:20260308T180000Z\r\nDTEND:20260308T190000Z\r\n"))
        #expect(file.contains("SUMMARY:Lunch with Sam\r\n"))
        #expect(file.hasSuffix("END:VEVENT\r\nEND:VCALENDAR\r\n"))
        #expect(!file.contains("ATTENDEE") && !file.contains("ORGANIZER") && !file.contains("METHOD:"))
        let name = String(repeating: "é", count: 27)
        let longest = try #require(CalendarDraft(words: CommandParser.normalizedWords("task draft lunch with " + name + " tomorrow at noon")))
        let longestData = try #require(longest.iCalendar())
        let multibyte = try #require(String(data: longestData, encoding: .utf8))
        #expect(multibyte.contains("SUMMARY:" + longest.title + "\r\n"))
        for output in [file, multibyte] {
            #expect(output.components(separatedBy: "\r\n").allSatisfy { $0.utf8.count <= 75 })
        }
    }

    @Test func draftRequiresBoundedRequest() {
        for text in ["task draft lunch tomorrow at", "task draft lunch tomorrow and send it", request + " and send it", request + " for 3 hours", "task draft lunch tomorrow at midnight",
                     "task draft lunch with tomorrow at 1 pm", "task draft lunch with " + String(repeating: "é", count: 32) + " tomorrow at noon"] {
            #expect(CalendarDraft(words: CommandParser.normalizedWords(text)) == nil)
        }
        #expect(SpeechEngine.rescoredTranscript(raw: "click lunch", candidate: request) == "click lunch")
        #expect(SpeechEngine.rescoredTranscript(raw: request, candidate: "click lunch") == request)
        for correction in ["Mercury, change time to one PM", "Mercury, set time to noon",
                           "Mercury, change name to Alex Chen", "Mercury, remove name"] {
            #expect(SpeechEngine.rescoredTranscript(raw: correction, candidate: "click lunch") == correction)
            #expect(SpeechEngine.rescoredTranscript(raw: "click lunch", candidate: correction) == "click lunch")
        }
    }

    @Test func voiceDraftNeedsLocalExportOfCurrentRevision() async throws {
        let scene = DesktopScene()
        scene.window(1, ["Send", "Mail"])
        let app = scene.model(listeningDefaults: try #require(UserDefaults(suiteName: UUID().uuidString)))
        func speak(_ text: String, at instant: ContinuousClock.Instant = .now) async {
            await app.dispatchAcceptedTranscript("Mercury, " + text, addressedVoice: true, spokenAt: instant)
        }
        await speak(request)
        #expect(app.calendarDraft == nil)
        app.calendarDraftEnabled = true
        await app.dispatchAcceptedTranscript(request, addressedVoice: true, spokenAt: .now)
        #expect(app.calendarDraft == nil)
        await speak(request + " for 30 minutes")
        let review = try #require(app.calendarDraft)
        let original = review.draft
        #expect(original.minutes == 30)
        await speak("change time to one PM")
        await speak("make it an hour")
        await speak("change time to noon", at: original.startedAt)
        #expect(review.draft.start == original.start?.addingTimeInterval(3600))
        #expect(review.draft.minutes == 60 && review.draft.deadline == original.deadline)
        await speak("click Mail")
        await speak("approve simulation")
        await speak("send it")
        #expect(app.calendarDraft === review && scene.events.isEmpty)
        let mcp = await app.observeForMCP { Issue.record("Unexpected observation"); return .unavailable }
        guard case .busy = mcp else { Issue.record("MCP should be busy"); return }
        var exports: [Data] = []
        review.commit(revision: original.revision) { exports.append($0) }
        #expect(exports.isEmpty)
        let revision = review.draft.revision
        #expect(throws: CocoaError.self) {
            try review.commit(revision: revision) { _ in throw CocoaError(.fileWriteNoPermission) }
        }
        #expect(app.calendarDraft === review)
        review.commit(revision: revision) { exports.append($0) }
        review.commit(revision: revision) { exports.append($0) }
        #expect(exports.count == 1 && app.calendarDraft == nil)
        #expect(app.history.allSatisfy { !$0.heard.contains("Sam") && !$0.result.contains("Sam") })
    }

    @Test func missingTimeRequiresAddressedClarificationBeforeExport() async throws {
        let scene = DesktopScene()
        scene.window(1, ["Noon", "Send"])
        let app = scene.model(listeningDefaults: try #require(UserDefaults(suiteName: UUID().uuidString)))
        app.calendarDraftEnabled = true
        await app.dispatchAcceptedTranscript("Mercury, task draft lunch tomorrow for 30 minutes",
                                             addressedVoice: true, spokenAt: .now)
        let review = try #require(app.calendarDraft)
        defer { review.stop() }
        let initial = review.draft
        func reply(_ body: String, at offset: Int, addressed: Bool = true) async {
            await app.dispatchAcceptedTranscript("Mercury, " + body, addressedVoice: addressed,
                                                 spokenAt: initial.startedAt + .seconds(offset))
        }
        await reply("set time to noon", at: -1)
        await reply("set time to noon", at: 1, addressed: false)
        await reply("set time to noon and send it", at: 2)
        #expect(!review.canExport && review.draft.iCalendar() == nil)
        review.commit(revision: initial.revision) { _ in Issue.record("Missing time") }
        await reply("set time to one PM", at: 3)
        #expect(review.canExport && review.draft.minutes == 30)
        let timed = review.draft
        let start = try #require(timed.start)
        #expect(Calendar.current.component(.hour, from: start) == 13)
        await reply("change name to Alex Chen", at: 4)
        await reply("remove name", at: 3)
        await reply("change name to " + String(repeating: "é", count: 28), at: 5)
        #expect(review.draft.title == "Lunch with Alex Chen")
        #expect(review.draft.start == timed.start && review.draft.deadline == initial.deadline)
        review.commit(revision: timed.revision) { _ in Issue.record("Superseded title") }
        await reply("remove name", at: 6)
        let data = try #require(review.draft.iCalendar())
        let file = String(decoding: data, as: UTF8.self)
        #expect(file.contains("SUMMARY:Lunch\r\n") && !file.contains("Alex"))
        #expect(scene.events.isEmpty && app.history.allSatisfy { !$0.heard.contains("Alex") })
    }

    @Test func pauseRequiresFreshEditsAndExportAfterResume() async throws {
        let scene = DesktopScene()
        scene.window(1, ["Mail"])
        let app = scene.model(listeningDefaults: try #require(UserDefaults(suiteName: UUID().uuidString)))
        app.calendarDraftEnabled = true
        await app.dispatchAcceptedTranscript("Mercury, " + request, addressedVoice: true, spokenAt: .now)
        let review = try #require(app.calendarDraft)
        defer { review.stop() }
        let original = review.draft
        func say(_ phrase: String, _ offset: Int, addressed: Bool = true) async {
            await app.dispatchAcceptedTranscript("Mercury, " + phrase, addressedVoice: addressed,
                                                 spokenAt: original.startedAt + .seconds(offset))
        }
        await say("pause task", 1, addressed: false)
        #expect(review.canExport)
        await say("pause task", 2)
        await say("resume task", 1)
        await say("change name to Alex", 3)
        await say("click Mail", 4)
        #expect(review.draft.paused && !review.canExport && scene.events.isEmpty)
        #expect(review.draft.title == original.title)
        review.commit(revision: review.draft.revision) { _ in Issue.record("Exported while paused") }

        await say("resume task", 6)
        await say("make it 30 minutes", 5)
        await say("pause task", 2)
        #expect(review.canExport && review.draft.minutes == original.minutes)
        #expect(review.draft.deadline == original.deadline)
        review.commit(revision: original.revision) { _ in Issue.record("Reused pre-pause export") }
        await say("make it 30 minutes", 7)
        #expect(review.draft.minutes == 30)
        var writes = 0
        review.commit(revision: review.draft.revision) { _ in writes += 1 }
        #expect(writes == 1 && app.calendarDraft == nil)
    }

    @Test func draftInheritsOverlappingSpeechBeforeReview() async throws {
        let app = DesktopScene().model(listeningDefaults: try #require(UserDefaults(suiteName: UUID().uuidString)))
        app.calendarDraftEnabled = true
        let first = UUID(), second = UUID()
        app.pendingSpeech.begin(first)
        app.pendingSpeech.begin(second)
        await app.dispatchAcceptedTranscript("Mercury, " + request, addressedVoice: true, spokenAt: .now, utterance: first)
        let review = try #require(app.calendarDraft)
        defer { review.stop() }
        // Direct dispatch above bypasses the engine's terminal event.
        app.pendingSpeech.resolve(first)
        let revision = review.draft.revision
        #expect(!review.canExport)
        await app.handle(.transcript("", seconds: 0, speechEndedAt: Date(), utterance: second,
                                     spokenAt: .now, speaker: .unchecked))
        #expect(review.canExport)
        // Speech starts after the panel opened but before the write.
        let third = UUID()
        app.pendingSpeech.begin(third)
        var writes = 0
        review.commit(revision: revision) { _ in writes += 1 }
        app.pendingSpeech.resolve(third)
        #expect(writes == 0 && review.canExport)
        review.commit(revision: revision) { _ in writes += 1 }
        #expect(writes == 1 && !review.canExport)
    }

    @Test(arguments: [true, false])
    func discardedCaptureRetiresQueuedStart(reset: Bool) async throws {
        let app = DesktopScene().model(listeningDefaults: try #require(UserDefaults(suiteName: UUID().uuidString)))
        app.calendarDraftEnabled = true
        await app.dispatchAcceptedTranscript("Mercury, " + request, addressedVoice: true, spokenAt: .now)
        let review = try #require(app.calendarDraft)
        defer { review.stop() }
        let engine = SpeechEngine()
        let old = UUID(), current = UUID()
        await engine.setHoldMode(true)
        await engine.beginHold(current)
        if reset { await engine.reset(stoppedHold: current) }
        else { await engine.setHoldMode(false) }
        await engine.enqueueSimulation("end")
        // The start is handled after the reset. An older failure must not stop
        // the draft, even though active drafts skip snapshot prefetch.
        app.pendingSpeech.begin(old)
        await app.handle(.speechStarted(current))
        await app.handle(.failed("Earlier recognition failed", utterance: old))
        #expect(app.calendarDraft === review && !review.canExport)
        for await event in engine.events {
            if case .simulated = event { break }
            await app.handle(event)
        }
        #expect(review.canExport && app.status == .listening)
    }

    @Test func droppedResultsRetireOnlyTheirOwnSpeech() async throws {
        let app = DesktopScene().model(listeningDefaults: try #require(UserDefaults(suiteName: UUID().uuidString)))
        let first = UUID(), second = UUID()
        app.pendingSpeech.begin(first)
        app.pendingSpeech.begin(second)
        // Simulate loss of console access before desktopChanged resets the voice context.
        _ = app.desktopSession.update(.lock, active: true)
        await app.handle(.transcript("", seconds: 0, speechEndedAt: Date(), utterance: first,
                                     spokenAt: .now, speaker: .unchecked))
        #expect(!app.pendingSpeech.isEmpty)
        await app.handle(.failed("Recognition failed", utterance: second))
        #expect(app.pendingSpeech.isEmpty)
    }

    @Test func unchangedCorrectionsKeepRevisionAndRetireEarlierSpeech() throws {
        var draft = try #require(CalendarDraft(words: CommandParser.normalizedWords(request)))
        let original = draft.revision
        draft.correct("make it an hour", spokenAt: draft.startedAt + .seconds(1))
        draft.correct("change time to noon", spokenAt: draft.startedAt + .seconds(3))
        draft.correct("change time to one PM", spokenAt: draft.startedAt + .seconds(2))
        #expect(draft.revision == original)
    }

    @Test(arguments: ["stop", "lock", "mute", "disable", "timeout"])
    func retiredExportIsIgnored(_ action: String) async throws {
        let app = DesktopScene().model(listeningDefaults: try #require(UserDefaults(suiteName: UUID().uuidString)))
        app.calendarDraftEnabled = true
        await app.dispatchAcceptedTranscript("Mercury, " + request, addressedVoice: true, spokenAt: .now)
        let review = try #require(app.calendarDraft)
        defer { review.stop() }
        if action == "stop" || action == "timeout" {
            review.setPaused(true, at: review.draft.startedAt + .seconds(1))
            #expect(review.draft.paused)
        }
        let revision = review.draft.revision
        switch action {
        case "lock": app.desktopChanged(.lock, active: true)
        case "mute": app.send(.toggleMute)
        case "disable": app.calendarDraftEnabled = false
        case "stop": await app.dispatchAcceptedTranscript("Mercury, stop task", addressedVoice: true, spokenAt: .now)
        default: break
        }
        review.commit(revision: revision, now: action == "timeout" ? review.draft.deadline : .now) { _ in
            Issue.record("Retired draft exported")
        }
        #expect(app.calendarDraft == nil)
    }
}
