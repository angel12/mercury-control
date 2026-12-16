import Foundation
import Testing
@testable import MercuryControl

@MainActor @Test func s1ModeControlsHelperLifetime() async throws {
    let files = FileManager.default
    let id = UUID().uuidString
    let root = files.temporaryDirectory.appendingPathComponent(id)
    let defaults = try #require(UserDefaults(suiteName: id))
    defer {
        defaults.removePersistentDomain(forName: id)
        try? files.removeItem(at: root)
    }
    for path in ["venv/bin", "models/cua-s1-4b-0.2"] {
        try files.createDirectory(at: root.appendingPathComponent(path), withIntermediateDirectories: true)
    }
    // Stand in for Python with a tiny helper that waits for stdin to close.
    try files.createSymbolicLink(atPath: root.appendingPathComponent("venv/bin/python").path, withDestinationPath: "/bin/sh")
    try """
    echo '{"ready":true}'
    read -r line
    """.write(to: root.appendingPathComponent("server.py"), atomically: true, encoding: .utf8)
    let log = root.appendingPathComponent("stderr")
    defaults.set("off", forKey: "s1Mode")
    let service = S1Service(defaults: defaults, root: root, logURL: log, disabledByFlag: false)
    defer { service.stop() }
    service.start()
    #expect(service.state == .disabled)
    #expect(!files.fileExists(atPath: log.path))
    service.mode = .shadow
    let child = try #require(service.process)
    for _ in 0..<200 where service.state == .starting { try await Task.sleep(for: .milliseconds(10)) }
    #expect(service.state == .ready)
    service.mode = .decide
    #expect(service.process === child)
    service.mode = .off
    for _ in 0..<200 where child.isRunning { try await Task.sleep(for: .milliseconds(10)) }
    #expect(!child.isRunning)
    #expect(service.process == nil)
    #expect(service.state == .disabled)
    service.mode = .decide
    #expect(service.process != nil && service.process !== child)
    service.stop()

    let disabled = S1Service(defaults: defaults, root: root, logURL: log, disabledByFlag: true)
    disabled.start()
    disabled.mode = .shadow
    #expect(disabled.state == .disabled)
    #expect(disabled.process == nil)
}
