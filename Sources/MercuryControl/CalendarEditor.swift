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

    func installed() -> Bool {
        // Outlook can be signed by the Mac App Store or by Microsoft directly.
        let signer = self == .calendar ? "anchor apple" :
            "anchor apple generic and (certificate leaf[field.1.2.840.113635.100.6.1.9] exists or certificate leaf[subject.OU] = \"UBF8T346G9\")"
        let rule = "identifier \"\(bundleID)\" and \(signer)"
        var requirement: SecRequirement?
        var code: SecStaticCode?
        guard SecRequirementCreateWithString(rule as CFString, [], &requirement) == errSecSuccess,
              let requirement, SecStaticCodeCreateWithPath(application as CFURL, [], &code) == errSecSuccess,
              let code else { return false }
        return SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSBasicValidateOnly), requirement) == errSecSuccess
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
                         completion: @escaping @MainActor @Sendable (Bool) -> Void) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        Self.temporaryDirectories.insert(directory)
        let file = directory.appendingPathComponent("Lunch.ics")
        do {
            try data.write(to: file, options: .withoutOverwriting)
            guard DesktopSession.consoleAvailable(), ContinuousClock.now < deadline else {
                throw ActionExecutor.Failure.interrupted
            }
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.addsToRecentItems = false
            NSWorkspace.shared.open([file], withApplicationAt: application, configuration: configuration) { app, error in
                let accepted = error == nil && app?.bundleIdentifier == self.bundleID
                Task { @MainActor in completion(accepted) }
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
