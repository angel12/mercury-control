import AppKit

/// Lock, screen saver, sleep and user switching can overlap. Resuming one
/// must never restore access while another still holds the desktop.
@MainActor
final class DesktopSession {
    enum Interruption: Hashable { case lock, screenSaver, display, sleep, userSwitch }
    private var interruptions = Set<Interruption>()
    private(set) var generation = UUID()
    var suspended: Bool { !interruptions.isEmpty }

    /// Returns true only when the first interruption begins or the last ends.
    func update(_ reason: Interruption, active: Bool) -> Bool {
        let previous = suspended
        if active { interruptions.insert(reason) } else { interruptions.remove(reason) }
        guard suspended != previous else { return false }
        generation = UUID()
        return true
    }

    // Recheck the console independently of notification delivery, including
    // when Mercury first launches in a background login session.
    nonisolated static func consoleAvailable() -> Bool {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any],
              session[kCGSessionOnConsoleKey as String] as? Bool == true else { return false }
        return session["CGSSessionScreenIsLocked"] as? Bool != true
    }

    var available: Bool { !suspended && Self.consoleAvailable() }
    func matches(_ original: UUID) -> Bool { generation == original && !suspended }
    func permits(_ original: UUID) -> Bool { matches(original) && Self.consoleAvailable() }
}
