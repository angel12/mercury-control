import Foundation
import Security
import MercuryPluginKit
import os

/// Runs `aerospace <arguments>`; the output on success, nil on failure. A protocol so tests
/// can script AeroSpace's answers.
protocol AeroSpaceCLI: Sendable {
    func run(_ arguments: [String]) async -> String?
}

/// The real CLI, if installed.
struct ProcessAeroSpaceCLI: AeroSpaceCLI {
    let executable: URL

    var validatesSignature = false
    var host: (any PluginHost)?
    var timeout: Duration = .seconds(2)

    static func find() -> ProcessAeroSpaceCLI? {
        ["/opt/homebrew/bin/aerospace", "/usr/local/bin/aerospace"]
            .map(URL.init(fileURLWithPath:))
            .first { FileManager.default.isExecutableFile(atPath: $0.path) }
            .map { ProcessAeroSpaceCLI(executable: $0, validatesSignature: true) }
    }

    func run(_ arguments: [String]) async -> String? {
        guard !Task.isCancelled else { return nil }
        let output = Pipe()
        guard let pid = spawnSuspended(arguments, output: output.fileHandleForWriting.fileDescriptor) else { return nil }
        try? output.fileHandleForWriting.close()
        let deadline = ContinuousClock.now.advanced(by: timeout)
        // A suspended child has the executable mapped but has not run its entry point.
        if validatesSignature && !Self.isAeroSpace(pid) {
            let reason = "AeroSpace CLI signature didn't match"
            if let host { host.logError(reason) } else { Logger(subsystem: "com.mercurycontrol", category: "aerospace").error("\(reason)") }
            Self.killAndWait(pid)
            return nil
        }
        guard !Task.isCancelled, kill(pid, SIGCONT) == 0 else { Self.killAndWait(pid); return nil }
        let reader = Task.detached { output.fileHandleForReading.readDataToEndOfFile() }
        var status: Int32 = 0
        while true {
            let waited = waitpid(pid, &status, WNOHANG)
            if waited == pid { break }
            if waited < 0 && errno != EINTR { return nil }
            if Task.isCancelled || ContinuousClock.now >= deadline { Self.killAndWait(pid); return nil }
            try? await Task.sleep(for: .milliseconds(10))
        }
        guard status == 0 else { return nil }
        return String(decoding: await reader.value, as: UTF8.self)
    }

    private static func killAndWait(_ pid: pid_t) {
        kill(pid, SIGKILL)
        while waitpid(pid, nil, 0) < 0 && errno == EINTR {}
    }

    private func spawnSuspended(_ arguments: [String], output: Int32) -> pid_t? {
        var attributes: posix_spawnattr_t?
        var actions: posix_spawn_file_actions_t?
        guard posix_spawnattr_init(&attributes) == 0 else { return nil }
        defer { posix_spawnattr_destroy(&attributes) }
        guard posix_spawn_file_actions_init(&actions) == 0 else { return nil }
        defer { posix_spawn_file_actions_destroy(&actions) }
        guard posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_START_SUSPENDED | POSIX_SPAWN_CLOEXEC_DEFAULT)) == 0,
              posix_spawn_file_actions_adddup2(&actions, output, STDOUT_FILENO) == 0,
              posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0) == 0,
              posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0) == 0 else { return nil }
        let path = executable.resolvingSymlinksInPath().path
        let argv = ([path] + arguments).map { strdup($0) } + [nil]
        let env = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("DYLD_") }
            .map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { argv.forEach { free($0) }; env.forEach { free($0) } }
        var pid: pid_t = 0
        return posix_spawn(&pid, path, &actions, &attributes, argv, env) == 0 ? pid : nil
    }

    /// AeroSpace distributes its CLI with this self-signed designated requirement.
    private static func isAeroSpace(_ pid: pid_t) -> Bool {
        let rule = #"identifier "aerospace" and certificate leaf = H"b96b5ec2fc3e837f58e476e16a93b362654909fd""#
        var requirement: SecRequirement?
        var code: SecCode?
        guard SecRequirementCreateWithString(rule as CFString, [], &requirement) == errSecSuccess,
              let requirement, SecCodeCopyGuestWithAttributes(nil, [kSecGuestAttributePid: pid] as CFDictionary, [], &code) == errSecSuccess,
              let code else { return false }
        return SecCodeCheckValidity(code, [], requirement) == errSecSuccess
    }
}
