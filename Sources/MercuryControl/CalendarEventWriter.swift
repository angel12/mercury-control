import EventKit
import Foundation

/// A new event only. No contact, attendee, or existing event queries.
@MainActor
struct CalendarEventWriter {
    struct Event: Equatable {
        let title: String
        let start: Date
        let end: Date
    }

    enum Result { case saved, unavailable, uncertain }
    let requestAccess: () async throws -> Bool
    let save: (Event) -> Result

    static func live(deadline: ContinuousClock.Instant) -> Self {
        let store = EKEventStore()
        return Self(requestAccess: {
            // An unpackaged SwiftPM executable has no privacy usage description.
            guard Bundle.main.object(forInfoDictionaryKey: "NSCalendarsWriteOnlyAccessUsageDescription") != nil,
                  DesktopSession.consoleAvailable(), ContinuousClock.now < deadline else { return false }
            return try await store.requestWriteOnlyAccessToEvents()
        }, save: { input in
            guard let calendar = store.defaultCalendarForNewEvents else { return .unavailable }
            let event = EKEvent(eventStore: store)
            event.calendar = calendar
            event.title = input.title
            event.startDate = input.start
            event.endDate = input.end
            guard DesktopSession.consoleAvailable(), ContinuousClock.now < deadline else { return .unavailable }
            do {
                try store.save(event, span: .thisEvent, commit: true)
                return .saved
            } catch {
                // Never automatically replay a write whose outcome we can't verify.
                return .uncertain
            }
        })
    }
}
