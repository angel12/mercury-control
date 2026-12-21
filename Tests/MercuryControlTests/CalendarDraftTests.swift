import Foundation
import MercuryCore
import Testing
@testable import MercuryControl

@MainActor @Suite struct CalendarDraftTests {
    private let request = "task draft lunch with Sam tomorrow at noon"

    @Test func localTomorrowAcrossDaylightSaving() throws {
        let now = try #require(ISO8601DateFormatter().date(from: "2026-03-08T06:30:00Z"))
        let zone = try #require(TimeZone(identifier: "America/Denver"))
        let draft = try #require(CalendarDraft(words: CommandParser.normalizedWords(request), now: now, zone: zone))
        let data = draft.iCalendar(stamp: now)
        let file = String(decoding: data, as: UTF8.self)
        #expect(file.contains("DTSTART:20260308T180000Z\r\nDTEND:20260308T190000Z\r\n"))
        #expect(file.contains("SUMMARY:Lunch with Sam\r\n"))
        #expect(file.hasSuffix("END:VEVENT\r\nEND:VCALENDAR\r\n"))
        #expect(!file.contains("ATTENDEE") && !file.contains("ORGANIZER") && !file.contains("METHOD:"))
        let name = String(repeating: "é", count: 27)
        let longest = try #require(CalendarDraft(words: CommandParser.normalizedWords("task draft lunch with " + name + " tomorrow at noon")))
        let lines = String(decoding: longest.iCalendar(), as: UTF8.self).components(separatedBy: "\r\n")
        #expect(lines.map { $0.utf8.count }.max() == 73)
    }

    @Test func draftRequiresBoundedRequest() {
        for text in [request + " and send it", request + " for 3 hours", "task draft lunch tomorrow at midnight",
                     "task draft lunch with tomorrow at 1 pm", "task draft lunch with " + String(repeating: "é", count: 32) + " tomorrow at noon"] {
            #expect(CalendarDraft(words: CommandParser.normalizedWords(text)) == nil)
        }
        #expect(SpeechEngine.rescoredTranscript(raw: "click lunch", candidate: request) == "click lunch")
        #expect(SpeechEngine.rescoredTranscript(raw: request, candidate: "click lunch") == request)
        let correction = "Mercury, change time to one PM"
        #expect(SpeechEngine.rescoredTranscript(raw: correction, candidate: "click lunch") == correction)
        #expect(SpeechEngine.rescoredTranscript(raw: "click lunch", candidate: correction) == "click lunch")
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
        #expect(review.draft.start == original.start.addingTimeInterval(3600))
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

    @Test func exportWaitsForAllSpeechAndRequiresAnotherClick() throws {
        let draft = try #require(CalendarDraft(words: CommandParser.normalizedWords(request)))
        let review = CalendarDraftReview(draft) { _ in }
        defer { review.stop() }
        let first = UUID(), second = UUID()
        review.speechStarted(first)
        review.speechStarted(second)
        review.speechResolved(first)
        var writes = 0
        review.commit(revision: draft.revision) { _ in writes += 1 }
        #expect(writes == 0 && review.resolvingSpeech)
        review.correct("make it an hour", spokenAt: draft.startedAt + .seconds(1))
        review.correct("change time to noon", spokenAt: draft.startedAt + .seconds(2))
        review.speechResolved(second)
        #expect(writes == 0 && review.draft.revision == draft.revision)
        review.commit(revision: draft.revision) { _ in writes += 1 }
        #expect(writes == 1)
    }

    @Test(arguments: ["stop", "lock", "mute", "disable", "timeout"])
    func retiredExportIsIgnored(_ action: String) async throws {
        let app = DesktopScene().model(listeningDefaults: try #require(UserDefaults(suiteName: UUID().uuidString)))
        app.calendarDraftEnabled = true
        await app.dispatchAcceptedTranscript("Mercury, " + request, addressedVoice: true, spokenAt: .now)
        let review = try #require(app.calendarDraft)
        defer { review.stop() }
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
