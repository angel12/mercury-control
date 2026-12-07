import Foundation
import os

/// Logs to the unified log and to ~/Library/Logs/MercuryControl.log, so a dev session can
/// `tail -f` what Mercury heard and did without Console.app.
struct Log: Sendable {
    private let logger: Logger
    private let category: String
    private let toFile: Bool

    /// `toFile: false` keeps to the unified log; tests use it, as the log file is emptied at
    /// first write and would lose the running app's log.
    init(_ category: String, toFile: Bool = CommandLine.arguments.contains("--log-to-file")) {
        self.category = category
        self.toFile = toFile
        logger = Logger(subsystem: "com.mercurycontrol", category: category)
    }

    private static let printDiagnostics = !Set(CommandLine.arguments).isDisjoint(with: [
        "--say", "--list-windows", "--resolve", "--locate", "--transcribe", "--gaze-probe", "--refit-gaze",
    ])

    static func prepareForLaunch() {
        guard !CommandLine.arguments.contains("--log-to-file") else { return }
        do { try FileManager.default.removeItem(at: LogFile.url) }
        catch let error as CocoaError where error.code == .fileNoSuchFile { }
        catch { Log("log", toFile: false).error("Could not remove previous diagnostic log") }
    }

    func info(_ message: String) {
        logger.info("\(message, privacy: .private)")
        if Self.printDiagnostics { print("[\(category)] \(message)") }
        if toFile { LogFile.shared.write("[\(category)] \(message)") }
    }

    func error(_ message: String) {
        logger.error("\(message, privacy: .private)")
        if Self.printDiagnostics { print("[\(category)] \(message)") }
        if toFile { LogFile.shared.write("[\(category)] ERROR \(message)") }
    }
}

private final class LogFile: Sendable {
    static let shared = LogFile()

    private let queue = DispatchQueue(label: "com.mercurycontrol.logfile")
    static let url = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/MercuryControl.log")

    private init() {
        FileManager.default.createFile(atPath: Self.url.path, contents: nil) // truncate per launch
    }

    func write(_ line: String) {
        let stamped = "\(Date().formatted(.iso8601.time(includingFractionalSeconds: true))) \(line)\n"
        queue.async { [url = Self.url] in
            guard let handle = try? FileHandle(forWritingTo: url) else { return }
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: Data(stamped.utf8))
        }
    }
}
