import ApplicationServices
import Foundation
import Testing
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

    enum Change: CaseIterable { case none, focus, rename, takeover, stop }

    @Test(arguments: Change.allCases)
    func onlyFreshAddressedSpeechFillsTheOriginalField(_ change: Change) async throws {
        let scene = DesktopScene()
        var reads = 0
        var inserted: [String] = []
        var review: CalendarDraftReview?
        let token = InputInterlock()
        let window = AXHandle(element: AXUIElementCreateApplication(5010))
        scene.invitee = .init(read: {
            reads += 1
            var input = window
            if reads == 2 {
                switch change {
                case .none: break
                case .focus: input = AXHandle(element: AXUIElementCreateApplication(5020))
                case .rename: review?.handle("change name to Alex", spokenAt: .now)
                case .takeover: token.interrupt()
                case .stop: review?.stop()
                }
            }
            let focus = KeyboardFocus(window: window, input: input, pid: 5010, app: "com.microsoft.Outlook",
                                      role: "AXTextField", secure: false, button: nil, title: nil, document: nil,
                                      value: "", inputDescription: "Attendees", defaultControl: nil, selection: nil)
            return InviteeField(focus: focus, label: "Attendees")
        }, insert: { _, name, _ in inserted.append(name) })
        let app = scene.model(listeningDefaults: try #require(UserDefaults(suiteName: UUID().uuidString)))
        app.calendarDraftEnabled = true
        await app.dispatchAcceptedTranscript("Mercury, task draft lunch with Sam Lee tomorrow at noon",
                                             addressedVoice: true, spokenAt: .now)
        let draft = try #require(app.calendarDraft)
        review = draft
        defer { draft.stop() }
        await InputInterlock.$current.withValue(token) {
            await app.dispatchAcceptedTranscript("fill invitee", addressedVoice: false, spokenAt: .now)
            await app.dispatchAcceptedTranscript("Mercury, fill invitee and send", addressedVoice: true, spokenAt: .now)
            await app.dispatchAcceptedTranscript("Mercury, fill invitee", addressedVoice: true, spokenAt: draft.draft.startedAt)
            #expect(reads == 0)
            let id = UUID()
            app.pendingSpeech.begin(id)
            await app.dispatchAcceptedTranscript("Mercury, fill invitee", addressedVoice: true, spokenAt: .now, utterance: id)
        }
        #expect(reads == 2)
        #expect(inserted == (change == .none ? ["Sam Lee"] : []))
        #expect(scene.events.isEmpty)
    }
}
