import Foundation

/// Runs `aerospace <arguments>`; the output on success, nil on failure. A protocol so tests
/// can script AeroSpace's answers.
protocol AeroSpaceCLI: Sendable {
    func run(_ arguments: [String]) async -> String?
}

/// The real CLI, if installed.
struct ProcessAeroSpaceCLI: AeroSpaceCLI {
    let executable: URL

    static func find() -> ProcessAeroSpaceCLI? {
        ["/opt/homebrew/bin/aerospace", "/usr/local/bin/aerospace"]
            .map(URL.init(fileURLWithPath:))
            .first { FileManager.default.isExecutableFile(atPath: $0.path) }
            .map(ProcessAeroSpaceCLI.init(executable:))
    }

    func run(_ arguments: [String]) async -> String? {
        let executable = executable
        return await withCheckedContinuation { done in
            DispatchQueue.global(qos: .userInteractive).async {
                let process = Process()
                process.executableURL = executable
                process.arguments = arguments
                let pipe = Pipe()
                process.standardOutput = pipe
                // Not an unread Pipe: a full stderr buffer would block the child, and us with it.
                process.standardError = FileHandle.nullDevice
                do {
                    try process.run()
                    let data = pipe.fileHandleForReading.readDataToEndOfFile()
                    process.waitUntilExit()
                    done.resume(returning: process.terminationStatus == 0 ? String(decoding: data, as: UTF8.self) : nil)
                } catch {
                    done.resume(returning: nil)
                }
            }
        }
    }
}
