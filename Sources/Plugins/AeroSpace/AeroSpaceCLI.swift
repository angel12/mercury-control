import Foundation
import Security

/// Runs `aerospace <arguments>`; the output on success, nil on failure. A protocol so tests
/// can script AeroSpace's answers.
protocol AeroSpaceCLI: Sendable {
    func run(_ arguments: [String]) async -> String?
}

/// The real CLI, if installed.
struct ProcessAeroSpaceCLI: AeroSpaceCLI {
    let executable: URL

    var validatesSignature = false
    var timeout: Duration = .seconds(2)

    static func find() -> ProcessAeroSpaceCLI? {
        ["/opt/homebrew/bin/aerospace", "/usr/local/bin/aerospace"]
            .map(URL.init(fileURLWithPath:))
            .first { FileManager.default.isExecutableFile(atPath: $0.path) }
            .map { ProcessAeroSpaceCLI(executable: $0.resolvingSymlinksInPath(), validatesSignature: true) }
    }

    func run(_ arguments: [String]) async -> String? {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        guard !Task.isCancelled, !validatesSignature || Self.isAeroSpace(executable) else { return nil }
        do { try process.run() } catch { return nil }
        let timer = Task {
            try await Task.sleep(for: timeout)
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        }
        defer { timer.cancel() }
        return await withTaskCancellationHandler {
            await Task.detached {
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                guard process.terminationReason == .exit, process.terminationStatus == 0 else { return nil as String? }
                return String(decoding: data, as: UTF8.self)
            }.value
        } onCancel: {
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        }
    }

    /// AeroSpace distributes its CLI with this self-signed designated requirement.
    private static func isAeroSpace(_ url: URL) -> Bool {
        let rule = #"identifier "aerospace" and certificate leaf = H"b96b5ec2fc3e837f58e476e16a93b362654909fd""#
        var requirement: SecRequirement?
        var code: SecStaticCode?
        guard SecRequirementCreateWithString(rule as CFString, [], &requirement) == errSecSuccess,
              let requirement, SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess,
              let code else { return false }
        return SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSCheckAllArchitectures), requirement) == errSecSuccess
    }
}
