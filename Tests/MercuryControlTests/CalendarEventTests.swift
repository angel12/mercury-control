import Foundation
import Testing
@testable import MercuryControl

@MainActor @Suite struct CalendarEventTests {
    private func draft() throws -> CalendarDraft {
        try #require(CalendarDraft(words: ["task", "draft", "lunch", "with", "sam", "tomorrow", "at", "noon"]))
    }

    @Test func onlyCurrentLocalConfirmationCreatesOneEvent() async throws {
        let app = DesktopScene().model(listeningDefaults: try #require(UserDefaults(suiteName: UUID().uuidString)))
        app.calendarDraftEnabled = true
        await app.dispatchAcceptedTranscript("Mercury, task draft lunch with Sam tomorrow at noon for 30 minutes",
                                             addressedVoice: true, spokenAt: .now)
        let review = try #require(app.calendarDraft)
        defer { review.stop() }
        var events: [CalendarEventWriter.Event] = []
        let writer = CalendarEventWriter(requestAccess: { true }, save: { events.append($0); return .saved })
        func prepare() async throws -> UUID {
            await review.prepareCalendar(revision: review.draft.revision, using: writer)?.value
            guard case .confirming(let id) = review.calendarStep else { throw CancellationError() }
            return id
        }
        let initial = try await prepare()
        await app.dispatchAcceptedTranscript("Mercury, create event", addressedVoice: true, spokenAt: .now)
        #expect(events.isEmpty && !review.canExport)
        review.commit(revision: review.draft.revision) { _ in Issue.record("Competing export") }
        review.handle("change name to Alex", spokenAt: review.draft.startedAt + .seconds(1))
        let revised = try await prepare()
        review.confirmCalendar(initial)
        review.setPaused(true, at: review.draft.startedAt + .seconds(2))
        review.setPaused(false, at: review.draft.startedAt + .seconds(3))
        let current = try await prepare()
        review.confirmCalendar(revised)
        let speech = UUID()
        app.pendingSpeech.begin(speech)
        review.confirmCalendar(current)
        #expect(events.isEmpty && !review.canConfirmCalendar)
        app.pendingSpeech.resolve(speech)
        review.confirmCalendar(current)
        review.confirmCalendar(current)
        let start = try #require(review.draft.start)
        #expect(events == [.init(title: "Lunch with Alex", start: start, end: start.addingTimeInterval(1800))])
        #expect(app.calendarDraft == nil && app.feedback?.succeeded == true)
    }

    @Test(arguments: CalendarEditor.allCases)
    func handoffRequiresCurrentApprovalAndCannotReplay(_ editor: CalendarEditor) async throws {
        let speech = PendingSpeech()
        var outcome: CalendarDraftReview.Outcome?
        let review = CalendarDraftReview(try draft(), speech: speech) { outcome = $0 }
        defer { review.stop() }
        func prepare() async throws -> UUID {
            await review.prepareEditor(editor, revision: review.draft.revision, installed: { _ in true })?.value
            guard case .editor(let id, editor) = review.calendarStep else { throw CancellationError() }
            return id
        }
        let old = try await prepare()
        review.handle("make it 30 minutes", spokenAt: review.draft.startedAt + .seconds(1))
        let current = try await prepare()
        var submissions = 0
        func confirm(_ id: UUID) async {
            await review.confirmEditor(id, installed: { _ in true }) { app, data, deadline, done in
                submissions += 1
                #expect(app == editor && deadline == review.draft.deadline)
                let file = String(decoding: data, as: UTF8.self)
                #expect(file.contains("SUMMARY:Lunch with Sam\r\n"))
                #expect(!file.contains("ATTENDEE") && !file.contains("METHOD:"))
                done(nil) // Launch Services failure may arrive after the editor imported it.
            }?.value
        }
        await confirm(old)
        let pending = UUID()
        speech.begin(pending)
        await confirm(current)
        #expect(submissions == 0)
        speech.resolve(pending)
        await confirm(current)
        await confirm(current)
        #expect(submissions == 1 && review.destination == editor && review.error != nil)
        #expect(!review.canExport && !review.canSearchInvitees)
        review.commit(revision: review.draft.revision) { _ in Issue.record("Duplicate export") }
        review.handle("change name to Alex", spokenAt: review.draft.startedAt + .seconds(2))
        #expect(review.draft.inviteeName == "Sam")
        review.stop()
        #expect(outcome == .unverified)
    }

    @Test func cancellationDuringFinalValidationBlocksOpen() async throws {
        let review = CalendarDraftReview(try draft(), speech: PendingSpeech()) { _ in }
        defer { review.stop() }
        await review.prepareEditor(.outlook, revision: review.draft.revision, installed: { _ in true })?.value
        guard case .editor(let id, _) = review.calendarStep else { throw CancellationError() }
        let check = review.confirmEditor(id, installed: { _ in true }) { _, _, _, _ in
            Issue.record("Cancelled handoff opened the file")
        }
        review.cancelCalendar()
        await check?.value
        #expect(check != nil && review.canExport)
    }

    @Test func latePermissionCannotRestoreConfirmation() async throws {
        let review = CalendarDraftReview(try draft(), speech: PendingSpeech()) { _ in }
        defer { review.stop() }
        let writer = CalendarEventWriter(requestAccess: {
            review.cancelCalendar()
            return true
        }, save: { _ in Issue.record("Cancelled request saved"); return .saved })
        let task = try #require(review.prepareCalendar(revision: review.draft.revision, using: writer))
        await task.value
        #expect(review.canExport && !review.canConfirmCalendar)
    }

    enum Failure: CaseIterable { case denied, unavailable, uncertain }

    @Test(arguments: Failure.allCases)
    func failedCreation(_ failure: Failure) async throws {
        var outcomes: [CalendarDraftReview.Outcome] = []
        let review = CalendarDraftReview(try draft(), speech: PendingSpeech()) { outcomes.append($0) }
        defer { review.stop() }
        var attempts = 0
        let writer = CalendarEventWriter(requestAccess: { failure != .denied }, save: { _ in
            attempts += 1
            return failure == .unavailable ? .unavailable : .uncertain
        })
        await review.prepareCalendar(revision: review.draft.revision, using: writer)?.value
        if case .confirming(let id) = review.calendarStep {
            review.confirmCalendar(id)
            review.confirmCalendar(id)
        }
        #expect(attempts == (failure == .denied ? 0 : 1))
        if failure == .uncertain {
            #expect(outcomes == [.uncertain] && !review.canExport)
        } else {
            #expect(outcomes.isEmpty && review.canExport && review.error != nil)
        }
    }
}
