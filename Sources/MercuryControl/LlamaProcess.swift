import Darwin
import Foundation
import Security

/// The guard has exactly one child. Verify that child's listening socket before
/// sending the launch credential or any prompt to the ephemeral port.
final class LlamaProcess: Sendable {
    let guardProcess: Process
    let control: FileHandle
    let port: UInt16
    let key = UUID().uuidString
    let session = UUID()

    static var executable: URL {
        Bundle.main.bundleURL.appending(path: "Contents/Helpers/MercuryLlamaGuard")
    }

    // Verify the app seal, including the helper executables and their libraries,
    // before passing a launch key to the guard. Do this off the main actor.
    static func validateBundle(_ bundle: URL) throws {
        var code: SecStaticCode?
        let flags = SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckNestedCode)
        guard SecStaticCodeCreateWithPath(bundle as CFURL, [], &code) == errSecSuccess, let code,
              SecStaticCodeCheckValidity(code, flags, nil) == errSecSuccess else {
            throw CocoaError(.executableLoad)
        }
    }

    init(executable: URL, weights: ModelInstaller.Weights) throws {
        port = try Self.freePort()
        let process = Process()
        let pipe = Pipe()
        guardProcess = process
        control = pipe.fileHandleForWriting
        guard fcntl(control.fileDescriptor, F_SETFD, FD_CLOEXEC) != -1,
              fcntl(control.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else { throw ModelError.unavailable }
        process.executableURL = executable
        process.currentDirectoryURL = executable.deletingLastPathComponent()
        process.environment = ["PATH": "/usr/bin:/bin"]
        process.standardInput = pipe
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.arguments = ["--host", "127.0.0.1", "--port", String(port), "--api-key-file", "/dev/stdin",
                             "--offline", "--no-webui", "--no-agent", "--log-disable", "--reasoning", "off",
                             "--alias", weights.alias, "--ctx-size", "8192", "--parallel", "1",
                             "--model", weights.model.path] +
            (weights.projector.map { ["--mmproj", $0.path] } ?? ["--no-mmproj"])
        if weights.projector != nil, weights.alias == ModelInstaller.Weights.compactAlias {
            process.arguments?.append(contentsOf: ["--image-min-tokens", "1024"])
        }
        try control.write(contentsOf: Data((key + "\n").utf8))
        try process.run()
    }

    func stop() { try? control.close() }
    deinit { stop() }

    // Only signal the same process observed as the guard's direct child, even
    // after reparenting. Never use a bare cached PID or signal the app's group.
    private struct Identity: Equatable {
        let pid: pid_t
        let seconds: UInt64
        let micros: UInt64

        init?(_ pid: pid_t, parent: pid_t? = nil) {
            var info = proc_bsdinfo()
            let size = Int32(MemoryLayout<proc_bsdinfo>.size)
            guard pid > 1, proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size,
                  info.pbi_status != SZOMB else { return nil }
            if let parent, info.pbi_ppid != parent { return nil }
            self.pid = pid
            seconds = info.pbi_start_tvsec
            micros = info.pbi_start_tvusec
        }

        var alive: Bool { Identity(pid) == self }
        func signal(_ code: Int32) { if alive { kill(pid, code) } }
    }

    @MainActor private var observedServer: Identity?

    @MainActor func trackServer() -> Bool {
        if let observedServer { return observedServer.alive }
        guard let pid = serverPID, let identity = Identity(pid, parent: guardProcess.processIdentifier) else {
            return false
        }
        observedServer = identity
        return true
    }

    @MainActor func authorizeLaunch() async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while guardProcess.isRunning && ContinuousClock.now < deadline {
            try Task.checkCancellation()
            if trackServer() {
                try control.write(contentsOf: Data([0x31]))
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw ModelError.unavailable
    }

    // Called from a fresh cleanup task. Avoid blocking the main actor or a
    // cooperative worker when a suspended guard cannot read EOF.
    @MainActor func shutDown() async -> Bool {
        let guardID = Identity(guardProcess.processIdentifier, parent: getpid())
        _ = trackServer()
        stop()
        for step in 0..<80 {
            if !guardProcess.isRunning {
                guard let server = observedServer, server.alive else { return true }
                server.signal(SIGKILL)
            } else if step == 40 {
                guardID?.signal(SIGTERM)
            } else if step == 60 {
                guardID?.signal(SIGKILL)
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return !guardProcess.isRunning && observedServer?.alive != true
    }

    private static func freePort() throws -> UInt16 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw ModelError.unavailable }
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(addr.sin_len)
        let success = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, length) == 0 && getsockname(fd, $0, &length) == 0
            }
        }
        guard success else { throw ModelError.unavailable }
        return UInt16(bigEndian: addr.sin_port)
    }

    var serverPID: pid_t? {
        guard guardProcess.isRunning else { return nil }
        var children = [pid_t](repeating: 0, count: 2)
        let count = proc_listchildpids(guardProcess.processIdentifier, &children, Int32(2 * MemoryLayout<pid_t>.stride))
        return count == 1 && children[0] > 0 ? children[0] : nil
    }

    func ownsListener() -> Bool {
        guard let pid = serverPID else { return false }
        var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: 1024)
        let stride = MemoryLayout<proc_fdinfo>.stride
        let bytes = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &fds, Int32(fds.count * stride))
        guard bytes > 0 else { return false }
        for fd in fds.prefix(Int(bytes) / stride) where fd.proc_fdtype == PROX_FDTYPE_SOCKET {
            var info = socket_fdinfo()
            let size = Int32(MemoryLayout<socket_fdinfo>.size)
            guard proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDSOCKETINFO, &info, size) == size,
                  info.psi.soi_kind == SOCKINFO_TCP, info.psi.soi_family == AF_INET else { continue }
            let tcp = info.psi.soi_proto.pri_tcp
            if tcp.tcpsi_state == TCPS_LISTEN, tcp.tcpsi_ini.insi_lport == Int32(port.bigEndian),
               tcp.tcpsi_ini.insi_laddr.ina_46.i46a_addr4.s_addr == inet_addr("127.0.0.1") { return true }
        }
        return false
    }
}
