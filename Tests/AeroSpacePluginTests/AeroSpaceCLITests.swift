import Foundation
import Testing
@testable import AeroSpacePlugin

@Suite struct AeroSpaceCLITests {
    /// A shell stands in for the aerospace binary: `sh -c <script>`.
    private let shell = ProcessAeroSpaceCLI(executable: URL(fileURLWithPath: "/bin/sh"))

    @Test func rejectsDifferentSignedExecutable() async {
        let cli = ProcessAeroSpaceCLI(executable: URL(fileURLWithPath: "/bin/echo"), validatesSignature: true)
        #expect(await cli.run(["unexpected"]) == nil)
    }

    @Test func deadlineStopsChild() async {
        var cli = shell
        cli.timeout = .milliseconds(200)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        #expect(await cli.run(["-c", "echo $$ > \"$1\"; exec sleep 30", "sh", file.path]) == nil)
        let pid = try? String(contentsOf: file, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(pid.flatMap(Int32.init).map { kill($0, 0) } == -1)
    }

    @Test func returnsStdoutOnSuccess() async {
        #expect(await shell.run(["-c", "echo ok"]) == "ok\n")
        #expect(await shell.run(["-c", "exit 1"]) == nil)
    }

    @Test(.timeLimit(.minutes(1)))
    func lotsOfStderrDoesNotHang() async {
        // More than a pipe buffer (64 KB) of stderr: an unread stderr pipe would block the child.
        #expect(await shell.run(["-c", "head -c 200000 /dev/zero >&2; echo ok"]) == "ok\n")
    }
}
