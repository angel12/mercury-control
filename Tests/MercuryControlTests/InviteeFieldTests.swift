import ApplicationServices
import Foundation
import Testing
import Synchronization
@testable import MercuryControl

@MainActor @Suite struct InviteeFieldTests {
    @Test func onlyEmptyNativeGuestFields() {
        func accepts(_ app: String, _ label: String, value: String? = "", role: String = "AXTextField") -> Bool {
            InviteeField.accepts(app: app, role: role, label: label, value: value)
        }
        let outlook = "com.microsoft.Outlook"
        #expect(accepts(outlook, "Attendees"))
        #expect(accepts(outlook, "Add required people"))
        #expect(accepts("com.apple.iCal", "Add Invitees", role: "AXComboBox"))
        #expect(!accepts(outlook, "To"))
        #expect(!accepts(outlook, "Attendees", value: "Sam"))
        #expect(!accepts(outlook, "Attendees", value: nil))
        #expect(!accepts(outlook, "Attendees", role: "AXSecureTextField"))
        #expect(!accepts("com.example.other", "Attendees"))
        #expect(SpeechEngine.rescoredTranscript(raw: "fill in", candidate: "fill invitee") == "fill in")
    }

    enum Change: CaseIterable { case none, focus, rename, takeover, stop, uncertain, handoff, wrongApp, wrongPID, exited }

    @Test(arguments: Change.allCases)
    func onlyFreshAddressedSpeechFillsTheOriginalField(_ change: Change) async throws {
        let scene = DesktopScene()
        var reads = 0
        var inserted: [String] = []
        var review: CalendarDraftReview?
        let token = InputInterlock()
        let window = AXHandle(element: AXUIElementCreateApplication(5010))
        let running = Mutex(true)
        var input = window
        scene.invitee = .init(read: { access in
            guard access.allows("com.microsoft.Outlook", pid: 5010) else { return nil }
            reads += 1
            if reads == 2 {
                switch change {
                case .none, .uncertain, .focus, .handoff, .wrongApp, .wrongPID: break
                case .exited: running.withLock { $0 = false }
                case .rename: review?.handle("change name to Alex", spokenAt: .now)
                case .takeover: token.interrupt()
                case .stop: review?.stop()
                }
            }
            let focus = KeyboardFocus(window: window, input: input, pid: 5010, app: "com.microsoft.Outlook",
                                      role: "AXTextField", secure: false, button: nil, title: nil, document: nil,
                                      value: "", inputDescription: "Attendees", defaultControl: nil, selection: nil)
            return InviteeField(focus: focus, label: "Attendees")
        }, insert: { _, name, _ in
            inserted.append(name)
            if change == .uncertain { throw ActionExecutor.Failure.focusLost }
        })
        let app = scene.model(listeningDefaults: try #require(UserDefaults(suiteName: UUID().uuidString)))
        app.calendarDraftEnabled = true
        await app.dispatchAcceptedTranscript("Mercury, task draft lunch with Sam Lee tomorrow at noon",
                                             addressedVoice: true, spokenAt: .now)
        let draft = try #require(app.calendarDraft)
        review = draft
        defer { draft.stop() }
        if [.handoff, .wrongApp, .wrongPID, .exited].contains(change) {
            let editor: CalendarEditor = change == .wrongApp ? .calendar : .outlook
            await draft.prepareEditor(editor, revision: draft.draft.revision, installed: { _ in true })?.value
            guard case .editor(let id, _) = draft.calendarStep else { throw CancellationError() }
            await draft.confirmEditor(id, installed: { _ in true }) { _, _, _, done in
                done(.init(pid: change == .wrongPID ? 5020 : 5010, stillRunning: { running.withLock { $0 } }))
            }?.value
        }
        await InputInterlock.$current.withValue(token) {
            let id = UUID()
            app.pendingSpeech.begin(id)
            let queued = SpeechEngine.Event.speechEnded(id, await scene.invitee?.read(draft.access))
            if change == .focus { input = AXHandle(element: AXUIElementCreateApplication(5020)) }
            await app.handle(queued)
            if change == .none {
                func attempt(_ text: String, addressed: Bool = true, at: ContinuousClock.Instant = .now, for speech: UUID) async {
                    await app.dispatchAcceptedTranscript(text, addressedVoice: addressed, spokenAt: at, utterance: speech)
                }
                await attempt("fill invitee", addressed: false, for: id)
                await attempt("Mercury, fill invitee and send", for: id)
                await attempt("Mercury, fill invitee", at: draft.draft.startedAt, for: id)
                await attempt("Mercury, fill invitee", for: UUID())
                #expect(reads == 1)
            }
            await app.dispatchAcceptedTranscript("Mercury, fill invitee", addressedVoice: true, spokenAt: .now, utterance: id)
        }
        #expect(reads == (change == .wrongApp || change == .wrongPID ? 0 : 2))
        #expect(inserted == ([.none, .handoff, .uncertain].contains(change) ? ["Sam Lee"] : []))
        if change == .exited {
            #expect(!draft.canSearchInvitees && draft.inviteeStatus?.contains("closed") == true)
        }
        if change == .uncertain { #expect(draft.inviteeStatus?.contains("verify") == true) }
    }
}
