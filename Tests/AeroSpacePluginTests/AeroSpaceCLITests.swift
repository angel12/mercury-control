import Foundation
import Testing
@testable import AeroSpacePlugin

@Suite struct AeroSpaceCLITests {
    /// A shell stands in for the aerospace binary: `sh -c <script>`.
    private let shell = ProcessAeroSpaceCLI(executable: URL(fileURLWithPath: "/bin/sh"))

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
