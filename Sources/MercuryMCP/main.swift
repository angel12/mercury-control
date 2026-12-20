import Darwin
import Foundation
import MercuryMCPKit

// No AX, microphone, settings or command handling lives in this executable.
private struct Bridge {
    var waiting: (code: String, listener: MCPChannel, expires: ContinuousClock.Instant)?
    var app: MCPChannel?

    // Accept the app even while the client waits for the user to finish pairing.
    mutating func waitForInput() throws {
        while true {
            if let waiting, waiting.expires <= .now { self.waiting = nil }
            let peer = waiting?.listener ?? app
            var events = [pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0),
                          pollfd(fd: peer?.fd ?? -1, events: Int16(POLLIN), revents: 0)]
            let count = poll(&events, 2, waiting == nil ? -1 : 250)
            if count < 0 && errno == EINTR { continue }
            guard count >= 0 else { throw MCPChannel.Failure.disconnected }
            if events[1].revents != 0 {
                if let waiting, waiting.expires > .now {
                    if let connection = try? waiting.listener.acceptApp() {
                        app = connection
                        self.waiting = nil
                    }
                } else {
                    // Unsolicited app data and disconnect both invalidate the session.
                    app = nil
                }
            }
            if events[0].revents != 0 { return }
        }
    }

    mutating func dispatch(_ request: MCPRequest) throws -> MCPReply {
        guard let app else {
            if let waiting, waiting.expires > .now { throw MCPProtocol.PairingNeeded(waiting.code) }
            let code = String(UUID().uuidString.suffix(12))
            waiting = (code, try MCPChannel.listener(code: code), .now + .seconds(120))
            throw MCPProtocol.PairingNeeded(code)
        }
        do {
            try app.write(request.frame)
            var reply = Data()
            let deadline = ContinuousClock.now + .seconds(5)
            while ContinuousClock.now < deadline, reply.count < MCPChannel.limit {
                if let bytes = try app.read(maximum: 4096) {
                    reply.append(bytes)
                    guard reply.count <= MCPChannel.limit else { throw MCPChannel.Failure.invalid }
                    if reply.last == 10 { return try JSONDecoder().decode(MCPReply.self, from: reply) }
                } else { usleep(10_000) }
            }
            guard reply.count < MCPChannel.limit else { throw MCPChannel.Failure.invalid }
            throw MCPChannel.Failure.timeout
        } catch {
            self.app = nil
            throw error
        }
    }
}

private func serve() throws {
    var bridge = Bridge()
    var server = MCPProtocol()
    var line = Data()
    var oversized = false
    var buffer = [UInt8](repeating: 0, count: 8192)
    while true {
        try bridge.waitForInput()
        let count = Darwin.read(STDIN_FILENO, &buffer, buffer.count)
        if count < 0 && errno == EINTR { continue }
        guard count > 0 else { return }
        for byte in buffer.prefix(count) {
            if byte == 10 {
                if let response = server.handle(oversized ? Data() : line, dispatch: { try bridge.dispatch($0) }) {
                    try FileHandle.standardOutput.write(contentsOf: response + Data([10]))
                }
                line.removeAll(keepingCapacity: true)
                oversized = false
            } else if line.count < MCPChannel.limit {
                line.append(byte)
            } else { oversized = true }
        }
    }
}

do { try serve() } catch { exit(1) }
