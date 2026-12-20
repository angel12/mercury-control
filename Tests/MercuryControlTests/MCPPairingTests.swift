import Darwin
import Foundation
import Testing
@testable import MercuryControl
@testable import MercuryMCPKit

/// Replace only the authenticated connection and clock. The signed fixture
/// covers peer verification. These requests never access a real window.
@Suite @MainActor struct MCPPairingTests {
    private func sockets() throws -> (app: MCPChannel, client: MCPChannel) {
        var fds = [Int32](repeating: -1, count: 2)
        try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
        return try (MCPChannel(connectedSocket: fds[0]), MCPChannel(connectedSocket: fds[1]))
    }

    private func waitFor(_ predicate: () -> Bool) async throws {
        let end = ContinuousClock.now + .seconds(3)
        while !predicate() {
            try #require(ContinuousClock.now < end)
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private func reply(_ client: MCPChannel) async throws -> MCPReply {
        var data = Data()
        let end = ContinuousClock.now + .seconds(3)
        while data.last != 10 {
            try #require(ContinuousClock.now < end && data.count < MCPChannel.limit)
            if let bytes = try client.read(maximum: 256) { data.append(bytes) }
            else { try await Task.sleep(for: .milliseconds(10)) }
        }
        return try JSONDecoder().decode(MCPReply.self, from: data)
    }

    @Test func deadlineAndStaleApproval() async throws {
        let first = try sockets(), second = try sockets()
        let model = AppModel()
        var now = ContinuousClock.now
        let access = MCPAccess(now: { now }, connect: { $0 == "first" ? first.app : second.app })
        defer { withExtendedLifetime(model) { access.disconnect() } }
        access.pair("first", model: model)
        try await waitFor { access.approval != nil }
        let old = try #require(access.approval)
        // Advance without yielding so the button runs before the next worker poll.
        now = old.deadline
        access.approve(old.id, commands: true)
        #expect(!access.active && !access.connected && !access.commands)
        #expect(access.status.contains("expired"))

        access.pair("second", model: model)
        try await waitFor { access.approval != nil }
        let fresh = try #require(access.approval)
        access.approve(old.id, commands: true)
        #expect(!access.connected && access.approval?.id == fresh.id)
        now = fresh.deadline - .milliseconds(1)
        access.approve(fresh.id)
        access.approve(fresh.id, commands: true)
        #expect(access.connected && !access.commands)
        try second.client.write(MCPRequest.execute(.tab).frame)
        guard case .denied = try await reply(second.client) else {
            Issue.record("Read-only grant allowed a key request"); return
        }
        now += .seconds(900)
        try await waitFor { !access.active }
        #expect(!access.connected && !access.commands)
    }

    @Test(arguments: [true, false])
    func queuedRequestCannotCrossApproval(fragmented: Bool) async throws {
        let (app, client) = try sockets()
        let model = AppModel()
        let access = MCPAccess(connect: { _ in app })
        defer { withExtendedLifetime(model) { access.disconnect() } }
        access.pair("fixture", model: model)
        try await waitFor { access.approval != nil }
        let approval = try #require(access.approval)
        let frame = try MCPRequest.status(UUID()).frame
        if fragmented {
            try client.write(frame.prefix(4))
            try await waitFor { app.quiet }
        } else {
            try client.write(frame)
        }
        access.approve(approval.id, commands: true)
        if fragmented { try client.write(frame.dropFirst(4)) }
        guard case .beforeApproval = try await reply(client) else {
            Issue.record("Pre-approval request reached dispatch"); return
        }
        try client.write(frame)
        guard case .noRequest = try await reply(client) else {
            Issue.record("Fresh request was not processed"); return
        }
        client.disconnect()
        try await waitFor { !access.active }
        #expect(!access.commands)
    }

    @Test func requestsCannotExtendHardDeadline() async throws {
        let (app, client) = try sockets()
        let model = AppModel()
        var now = ContinuousClock.now
        let access = MCPAccess(now: { now }, connect: { _ in app })
        defer { withExtendedLifetime(model) { access.disconnect() } }
        access.pair("fixture", model: model)
        try await waitFor { access.approval != nil }
        let approval = try #require(access.approval)
        access.approve(approval.id, commands: true)
        let start = now
        for elapsed in [800, 1600, 2400, 3200, 3599] {
            now = start + .seconds(elapsed)
            try client.write(MCPRequest.status(UUID()).frame)
            guard case .noRequest = try await reply(client) else {
                Issue.record("Active session ended early"); return
            }
        }
        now = start + .seconds(3600)
        try await waitFor { !access.active }
        #expect(!access.connected && !access.commands)
    }

    @Test func backpressureCannotExtendObservationPastExpiry() async throws {
        let (app, client) = try sockets()
        var size: Int32 = 4096
        try #require(setsockopt(app.fd, SOL_SOCKET, SO_SNDBUF, &size, socklen_t(MemoryLayout.size(ofValue: size))) == 0)
        let control = MCPObservation.Control(role: "AXButton", label: String(repeating: "x", count: 192))
        let snapshot = MCPObservation(controls: Array(repeating: control, count: 64), truncated: true)
        var now = ContinuousClock.now
        let end = now + .seconds(1)
        let writer = Task { @MainActor in
            try await app.writeReply(.observation(snapshot), until: end, now: { now })
        }
        defer { writer.cancel() }
        try await waitFor { !client.quiet }
        // Free buffer space only once the session has expired.
        now = end
        let prefix = try #require(try client.read(maximum: MCPChannel.limit))
        #expect(!prefix.isEmpty && prefix.last != 10)
        do {
            try await writer.value
            Issue.record("Observation completed after expiry")
        } catch MCPChannel.Failure.timeout {}
        #expect(try client.read(maximum: MCPChannel.limit) == nil)
    }

    @Test func closedPeerCannotBeApproved() async throws {
        let (app, client) = try sockets()
        let model = AppModel()
        let access = MCPAccess(connect: { _ in app })
        defer { withExtendedLifetime(model) { access.disconnect() } }
        access.pair("fixture", model: model)
        try await waitFor { access.approval != nil }
        let approval = try #require(access.approval)
        client.disconnect()
        access.approve(approval.id, commands: true)
        #expect(!access.connected && !access.active && !access.commands)
    }
}
