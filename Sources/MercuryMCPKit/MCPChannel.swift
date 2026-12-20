import Darwin
import Foundation
import Security

/// One private Unix stream per pairing. No TCP listener or persisted capability.
/// The code locates the socket. The kernel's peer audit token authenticates it.
package final class MCPChannel: Sendable {
    package enum Failure: Error { case unavailable, untrusted, disconnected, invalid, timeout }
    package enum Peer: String {
        case app = "com.mercurycontrol.MercuryControl"
        case bridge = "com.mercurycontrol.MercuryMCP"
    }
    package static let limit = 65536
    package static let paired = Data([2])
    // The bridge sends one bounded request and waits for its reply before sending another.
    package func request(buffer: inout Data) throws -> MCPRequest? {
        guard let bytes = try read(maximum: 256) else { return nil }
        buffer.append(bytes)
        guard buffer.count <= 256 else { throw Failure.invalid }
        guard buffer.last == 10 else { return nil }
        defer { buffer.removeAll(keepingCapacity: true) }
        return try JSONDecoder().decode(MCPRequest.self, from: buffer)
    }

    /// Sample the nonblocking stream at the consent boundary without consuming
    /// a frame. EOF is a disconnect, not an empty request queue.
    package func hasQueuedInput() throws -> Bool {
        var byte: UInt8 = 0
        var count: Int
        repeat { count = recv(fd, &byte, 1, MSG_PEEK) } while count < 0 && errno == EINTR
        if count < 0 && errno == EAGAIN { return false }
        guard count == 1 else { throw Failure.disconnected }
        return true
    }

    package var quiet: Bool {
        var event = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        return poll(&event, 1, 0) == 0
    }
    package let fd: Int32
    private let path: String?

    // Internal for socket-pair fixtures. Package clients use the authenticated factories.
    convenience init(connectedSocket fd: Int32) throws { try self.init(fd) }

    private init(_ fd: Int32, path: String? = nil) throws {
        guard fd >= 0 else { throw Failure.unavailable }
        self.fd = fd
        self.path = path
        var yes: Int32 = 1
        guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0,
              setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout.size(ofValue: yes))) == 0,
              fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { throw Failure.unavailable }
    }

    deinit {
        close(fd)
        if let path { unlink(path) }
    }

    private static func address(_ code: String) throws -> (String, sockaddr_un) {
        guard code.utf8.count == 12, code.utf8.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) })
        else { throw Failure.invalid }
        var buffer = [CChar](repeating: 0, count: 1024)
        let length = confstr(_CS_DARWIN_USER_TEMP_DIR, &buffer, buffer.count)
        guard length > 1, length <= buffer.count else { throw Failure.unavailable }
        let path = String(decoding: buffer.prefix(length - 1).map { UInt8(bitPattern: $0) }, as: UTF8.self)
            + "mercury-mcp-" + code
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        guard path.utf8.count < MemoryLayout.size(ofValue: address.sun_path) else { throw Failure.invalid }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8) }
        return (path, address)
    }

    private static func open(_ code: String, listenMode: Bool) throws -> MCPChannel {
        var (path, address) = try address(code)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw Failure.unavailable }
        let size = socklen_t(address.sun_len)
        if !listenMode {
            var timeout = timeval(tv_sec: 1, tv_usec: 0)
            setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        }
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                listenMode ? bind(fd, $0, size) : Darwin.connect(fd, $0, size)
            }
        }
        guard result == 0 else { close(fd); throw Failure.unavailable }
        let channel = try MCPChannel(fd, path: listenMode ? path : nil)
        if listenMode {
            guard chmod(path, 0o600) == 0, listen(fd, 2) == 0 else { throw Failure.unavailable }
        }
        return channel
    }

    package static func listener(code: String) throws -> MCPChannel { try open(code, listenMode: true) }

    package static func connect(code: String) throws -> MCPChannel {
        let channel = try open(code, listenMode: false)
        try channel.authenticate(.bridge)
        // Do not show a successful pairing until both peers have authenticated.
        var event = pollfd(fd: channel.fd, events: Int16(POLLIN), revents: 0)
        guard poll(&event, 1, 3000) == 1, try channel.read(maximum: 1) == paired else { throw Failure.untrusted }
        return channel
    }

    package func acceptApp() throws -> MCPChannel? {
        let client = accept(fd, nil, nil)
        if client < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) { return nil }
        let channel = try MCPChannel(client)
        try channel.authenticate(.app)
        try channel.write(Self.paired)
        return channel
    }

    private func authenticate(_ peer: Peer) throws {
        var token = audit_token_t()
        var length = socklen_t(MemoryLayout<audit_token_t>.size)
        var uid: uid_t = 0, gid: gid_t = 0
        var own: SecCode?
        var ownFile: SecStaticCode?
        var info: CFDictionary?
        guard getpeereid(fd, &uid, &gid) == 0, uid == geteuid(),
              getsockopt(fd, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &length) == 0,
              length == MemoryLayout<audit_token_t>.size,
              SecCodeCopySelf([], &own) == errSecSuccess, let own,
              SecCodeCopyStaticCode(own, [], &ownFile) == errSecSuccess, let ownFile,
              SecCodeCopySigningInformation(ownFile, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let team = (info as? [String: Any])?[kSecCodeInfoTeamIdentifier as String] as? String,
              !team.isEmpty, team.utf8.allSatisfy({ (65...90).contains($0) || (48...57).contains($0) })
        else { throw Failure.untrusted }
        let rule = "anchor apple generic and identifier \"\(peer.rawValue)\" and certificate leaf[subject.OU] = \"\(team)\""
        var requirement: SecRequirement?
        var guest: SecCode?
        let audit = withUnsafeBytes(of: token) { Data($0) }
        guard SecRequirementCreateWithString(rule as CFString, [], &requirement) == errSecSuccess, let requirement,
              SecCodeCopyGuestWithAttributes(nil, [kSecGuestAttributeAudit: audit] as CFDictionary, [], &guest) == errSecSuccess,
              let guest, SecCodeCheckValidity(guest, [], requirement) == errSecSuccess else { throw Failure.untrusted }
    }

    package func disconnect() { shutdown(fd, SHUT_RDWR) }

    package func read(maximum: Int) throws -> Data? {
        var bytes = [UInt8](repeating: 0, count: maximum)
        let count = recv(fd, &bytes, maximum, 0)
        if count < 0 && (errno == EAGAIN || errno == EINTR) { return nil }
        guard count > 0 else { throw Failure.disconnected }
        return Data(bytes.prefix(count))
    }

    // A full observation may exceed Darwin's 8 KiB Unix stream buffer.
    // Yield under backpressure so disconnect remains responsive on the main actor.
    package func writeReply(_ reply: MCPReply, until sessionEnd: ContinuousClock.Instant? = nil,
                            now: () -> ContinuousClock.Instant = { .now },
                            isolation: isolated (any Actor)? = #isolation) async throws {
        let data = try JSONEncoder().encode(reply) + Data([10])
        guard data.count <= Self.limit else { throw Failure.invalid }
        var offset = 0
        let deadline = ContinuousClock.now + .seconds(1)
        while offset < data.count {
            try Task.checkCancellation()
            // A retry must still be inside the session even when the transport
            // has time left. An unfinished frame is discarded by the bridge.
            if let sessionEnd, now() >= sessionEnd { throw Failure.timeout }
            guard ContinuousClock.now < deadline else { throw Failure.disconnected }
            let sent = data.withUnsafeBytes {
                send(fd, $0.baseAddress!.advanced(by: offset), data.count - offset, 0)
            }
            if sent > 0 { offset += sent }
            else if sent < 0 && (errno == EAGAIN || errno == EINTR) {
                try await Task.sleep(for: .milliseconds(5))
            } else { throw Failure.disconnected }
        }
    }

    package func write(_ data: Data) throws {
        guard data.count <= Self.limit, data.withUnsafeBytes({ send(fd, $0.baseAddress, $0.count, 0) }) == data.count
        else { throw Failure.disconnected }
    }
}
