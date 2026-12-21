import AppKit
import Security

/// Only explicit native destinations. Never use the user's default file handler.
enum CalendarEditor: String, CaseIterable, Sendable {
    case calendar = "Calendar"
    case outlook = "Outlook"

    var bundleID: String {
        self == .calendar ? "com.apple.iCal" : "com.microsoft.Outlook"
    }

    var application: URL {
        URL(fileURLWithPath: self == .calendar ? "/System/Applications/Calendar.app" :
            "/Applications/Microsoft Outlook.app")
    }

    private var requirement: SecRequirement? {
        // Outlook can be signed by the Mac App Store or by Microsoft directly.
        let signer = self == .calendar ? "anchor apple" :
            "anchor apple generic and (certificate leaf[field.1.2.840.113635.100.6.1.9] exists or certificate leaf[subject.OU] = \"UBF8T346G9\")"
        let rule = "identifier \"\(bundleID)\" and \(signer)"
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(rule as CFString, [], &requirement) == errSecSuccess else { return nil }
        return requirement
    }

    func installed(identityOnly: Bool = false) -> Bool {
        var code: SecStaticCode?
        guard application.resolvingSymlinksInPath().path == application.path,
              let requirement, SecStaticCodeCreateWithPath(application as CFURL, [], &code) == errSecSuccess,
              let code else { return false }
        let flags: SecCSFlags = identityOnly ? SecCSFlags(rawValue: kSecCSBasicValidateOnly) : []
        return SecStaticCodeCheckValidity(code, flags, requirement) == errSecSuccess
    }

    struct Recipient: Sendable {
        let pid: pid_t
        let stillRunning: @Sendable () -> Bool
    }

    @MainActor private func recipient(_ app: NSRunningApplication) -> Recipient? {
        let pid = app.processIdentifier
        var code: SecCode?
        guard pid > 0, app.bundleIdentifier == bundleID, app.bundleURL?.resolvingSymlinksInPath().path == application.path,
              let requirement,
              SecCodeCopyGuestWithAttributes(nil, [kSecGuestAttributePid: pid] as CFDictionary, [], &code) == errSecSuccess,
              let code, SecCodeCheckValidity(code, [], requirement) == errSecSuccess,
              !app.isTerminated else { return nil }
        // Retain the launch instance so a restarted app cannot inherit approval via PID reuse.
        return Recipient(pid: pid) { !app.isTerminated && NSRunningApplication(processIdentifier: pid) == app }
    }

    @MainActor private static var temporaryDirectories: Set<URL> = []

    @MainActor static func cleanUp() {
        for directory in temporaryDirectories { remove(directory) }
    }

    @MainActor private static func remove(_ directory: URL) {
        guard temporaryDirectories.contains(directory) else { return }
        do {
            try FileManager.default.removeItem(at: directory)
            temporaryDirectories.remove(directory)
        } catch { /* Retry at normal termination. */ }
    }

    // The editor may consume its open-document event after Launch Services replies.
    // Give it a short lease. A late failure cannot authorize a second import.
    @MainActor func open(_ data: Data, deadline: ContinuousClock.Instant,
                         completion: @escaping @MainActor @Sendable (Recipient?) -> Void) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        Self.temporaryDirectories.insert(directory)
        let file = directory.appendingPathComponent("Lunch.ics")
        do {
            try data.write(to: file, options: .withoutOverwriting)
            // Full validation finished off the main actor. Recheck identity at submission.
            guard installed(identityOnly: true) else { throw CocoaError(.executableNotLoadable) }
            guard DesktopSession.consoleAvailable(), ContinuousClock.now < deadline else {
                throw ActionExecutor.Failure.interrupted
            }
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.addsToRecentItems = false
            NSWorkspace.shared.open([file], withApplicationAt: application, configuration: configuration) { app, error in
                Task { @MainActor in
                    guard error == nil, let app else { completion(nil); return }
                    completion(self.recipient(app))
                }
            }
        } catch {
            Self.remove(directory)
            throw error
        }
        Task {
            try? await Task.sleep(for: .seconds(90))
            Self.remove(directory)
        }
    }
}
