import Darwin
import Foundation
import Testing
@testable import MercuryControl

@Suite struct CuaClientTests {
    @Test func refusalsRequireCleanToolExit() {
        let cases: [(String, CuaDriver.Failure)] = [
            ("window_id_not_found", .stale), ("window_owner_pid_mismatch", .stale),
            ("stale_element_token", .expired), ("background_unavailable", .refused),
            ("unknown", .unavailable)
        ]
        for (code, expected) in cases {
            let data = Data("{\"code\":\"\(code)\"}".utf8)
            #expect(throws: expected) { try CuaClient.response(data, status: 256) }
            #expect(throws: CuaDriver.Failure.unavailable) { try CuaClient.response(data, status: SIGKILL) }
        }
    }

    /// Use a real child so waitpid and nonblocking reads behave as in production.
    /// Keeping the parent's writer open simulates a daemon inheriting stdout.
    private func collect(_ arguments: [String], timeout: Duration) async throws -> Data {
        let pipe = Pipe()
        var actions: posix_spawn_file_actions_t?
        try #require(posix_spawn_file_actions_init(&actions) == 0)
        defer { posix_spawn_file_actions_destroy(&actions) }
        try #require(posix_spawn_file_actions_adddup2(&actions, pipe.fileHandleForWriting.fileDescriptor, STDOUT_FILENO) == 0)
        let argv = arguments.map { strdup($0) } + [nil]
        defer { argv.forEach { free($0) } }
        var pid: pid_t = 0
        try #require(posix_spawn(&pid, arguments[0], &actions, nil, argv, nil) == 0)
        var reaped = false
        defer {
            if !reaped {
                kill(pid, SIGKILL)
                while waitpid(pid, nil, 0) < 0 && errno == EINTR {}
            }
            try? pipe.fileHandleForWriting.close()
        }
        return try await CuaClient.collect(pid: pid, handle: pipe.fileHandleForReading, reaped: &reaped, timeout: timeout)
    }

    @Test func inheritedWriterDoesNotDelayExit() async throws {
        let result = try await collect(["/bin/echo", "done"], timeout: .seconds(2))
        #expect(result == Data("done\n".utf8))
    }

    @Test func stalledOrExcessiveOutputStops() async {
        await #expect(throws: CuaDriver.Failure.unavailable) {
            try await collect(["/bin/sleep", "5"], timeout: .milliseconds(80))
        }
        await #expect(throws: CuaDriver.Failure.unavailable) {
            try await collect(["/usr/bin/yes"], timeout: .seconds(2))
        }
    }
}
