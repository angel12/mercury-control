import AppKit
import MercuryCore
import Testing
import Synchronization
@testable import MercuryControl

/// Exercise the actual signed CLI and daemon, targeting only a window owned
/// by this test's disposable child. Verify content motion independently of delivery.
@Test(.enabled(if: ProcessInfo.processInfo.environment["MERCURY_TEST_CUA"] == "1"))
func liveCuaInput() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    let state = directory.appendingPathComponent("offset")
    let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("scripts/CuaScrollFixture.swift")
    let child = Process()
    child.executableURL = URL(fileURLWithPath: "/usr/bin/swift")
    child.arguments = [script.path, state.path]
    try child.run()
    defer { if child.isRunning { child.terminate() } }
    for _ in 0..<200 where child.isRunning && !FileManager.default.fileExists(atPath: state.path) {
        try await Task.sleep(for: .milliseconds(50))
    }
    let pid = child.processIdentifier
    func read() throws -> (CGWindowID, Double) {
        let fields = try String(contentsOf: state, encoding: .utf8).split(separator: " ")
        try #require(fields.count >= 4 && pid_t(fields[0]) == pid)
        return (try #require(CGWindowID(fields[1])), try #require(Double(fields[2])))
    }
    let (id, start) = try read()
    @Sendable func fixture() -> CuaDriver.Window? {
        guard child.isRunning,
              let items = CGWindowListCopyWindowInfo(.optionIncludingWindow, id) as? [[String: Any]],
              let row = items.first, row[kCGWindowOwnerPID as String] as? pid_t == pid,
              let bounds = row[kCGWindowBounds as String] as? [String: CGFloat],
              let rect = CGRect(dictionaryRepresentation: bounds as CFDictionary) else { return nil }
        return .init(pid: pid, id: id, frame: rect)
    }
    let window = try #require(fixture())
    _ = try await CuaDriver().scroll(.down, amount: .normal, window: window, point: nil) {
        fixture() == window
    }
    for _ in 0..<30 {
        let (current, offset) = try read()
        try #require(current == id)
        if offset > start { break }
        try await Task.sleep(for: .milliseconds(50))
    }
    #expect(try read().1 > start)
    func controlFrame(_ role: String) throws -> CGRect {
        let app = AXUIElementCreateApplication(pid)
        let windows: [AXUIElement] = try #require(Accessibility.attribute(app, kAXWindowsAttribute))
        let root = try #require(windows.first)
        let children: [AXUIElement] = try #require(Accessibility.attribute(root, kAXChildrenAttribute))
        let control = try #require(children.first { (Accessibility.attribute($0, kAXRoleAttribute) as String?) == role })
        return try #require(ElementCollector.frame(of: control))
    }
    // The MCP reader must expose the labelled control without the text area's value.
    let roots: [AXUIElement] = try #require(Accessibility.attribute(AXUIElementCreateApplication(pid), kAXWindowsAttribute))
    let observation = MCPReader.controls(in: try #require(roots.first), bounds: window.frame, displays: [window.frame])
    #expect(observation.controls.contains { $0.role == "AXCheckBox" && $0.label == "Test switch" })
    #expect(!observation.controls.contains { $0.label.contains("Hello") || $0.label.contains("Row ") })
    let button = try controlFrame("AXCheckBox")
    let field = try controlFrame("AXTextArea")
    // Refuse the last validation inside the real, suspended client. The
    // checkbox must remain untouched before the subsequent successful click.
    let checks = Mutex(0)
    let driver = CuaDriver()
    await #expect(throws: CuaDriver.Failure.stale) {
        try await driver.perform(.click("AXCheckBox", button, "Test switch"), window: window) {
            guard fixture() == window else { return false }
            return checks.withLock { count in
                count += 1
                return count == 1
            }
        }
    }
    #expect(checks.withLock { $0 } == 2)
    #expect(try String(contentsOf: state, encoding: .utf8).hasSuffix(" 0 Hello old friend"))
    _ = try await driver.perform(.click("AXCheckBox", button, "Test switch"), window: window) { fixture() == window }
    let phrase = "Mercury 🌎"
    _ = try await driver.perform(.type("AXTextArea", field, phrase), window: window) { fixture() == window }
    for _ in 0..<30 {
        let value = try String(contentsOf: state, encoding: .utf8)
        if value.hasSuffix(" 1 Hello " + phrase + " friend") {
            #expect(child.isRunning)
            #expect(NSWorkspace.shared.frontmostApplication?.processIdentifier != pid)
            return
        }
        try await Task.sleep(for: .milliseconds(50))
    }
    Issue.record("Expected one checked box and one exact Unicode insertion")
}
