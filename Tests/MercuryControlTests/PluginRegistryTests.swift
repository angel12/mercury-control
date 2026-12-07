import Foundation
import MercuryCore
import MercuryPluginKit
import Testing
@testable import MercuryControl

/// A plugin that does nothing; optionally provides windows.
private struct StubPlugin: MercuryPlugin {
    let id: String
    var displayName: String { id }
    let triggerWords: Set<String> = []
    var windowProvider: (any WindowProvider)?

    func parse(_ utterance: Utterance) -> PluginCommand? { nil }
    func perform(_ command: PluginCommand, host: any PluginHost) async -> PluginResult { .done("") }
}

private struct StubWindows: WindowProvider {
    func windows() async -> [PluginWindow]? { [] }
    func focus(windowID: String) async -> Bool { true }
    func focusedWindowID() async -> String? { nil }
    func focusedSpace() async -> String? { nil }
}

/// Hands out stub plugins instead of loading libraries; records what it was asked to load.
private final class FakeLoader: PluginLoader, @unchecked Sendable {
    var failing: Set<String> = []
    var withWindows: Set<String> = []
    private(set) var loads: [String] = []

    func load(_ manifest: PluginManifest) throws -> any MercuryPlugin {
        loads.append(manifest.id)
        if failing.contains(manifest.id) { throw PluginLoadError.openFailed("it won't load") }
        return StubPlugin(id: manifest.id, windowProvider: withWindows.contains(manifest.id) ? StubWindows() : nil)
    }
}

private final class MemoryDefaults: UserDefaults {
    private var values: [String: Any] = [:]
    override func set(_ value: Any?, forKey key: String) { values[key] = value }
    override func dictionary(forKey key: String) -> [String: Any]? { values[key] as? [String: Any] }
    override func stringArray(forKey key: String) -> [String]? { values[key] as? [String] }
}

/// A temporary PlugIns folder with per-test in-memory preferences.
@MainActor private final class Sandbox {
    let folder = FileManager.default.temporaryDirectory.appending(path: "plugins-\(UUID().uuidString)")
    let defaults = MemoryDefaults()

    init() { try! FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }

    func cleanUp() {
        try? FileManager.default.removeItem(at: folder)
    }

    /// A bundle whose app counts as installed when `detected` (via an executable it creates).
    func bundle(_ id: String, name: String? = nil, sdk: Int = 1, detected: Bool = false, file: String? = nil) {
        let contents = folder.appending(path: "\(file ?? id).mercuryplugin/Contents")
        try! FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        var plugin: [String: Any] = ["ID": id, "Name": name ?? id.uppercased(), "Summary": "Test plugin", "SDKVersion": sdk]
        if detected {
            let app = folder.appending(path: "\(id)-app")
            FileManager.default.createFile(atPath: app.path, contents: Data(), attributes: [.posixPermissions: 0o755])
            plugin["Detect"] = ["Executables": [app.path]]
        }
        let plist: [String: Any] = ["CFBundleExecutable": id, "CFBundleShortVersionString": "1.0", "MercuryPlugin": plugin]
        (plist as NSDictionary).write(to: contents.appending(path: "Info.plist"), atomically: true)
    }

    /// A bundle with no manifest at all.
    func brokenBundle(_ file: String) {
        try! FileManager.default.createDirectory(at: folder.appending(path: "\(file).mercuryplugin/Contents"),
                                                 withIntermediateDirectories: true)
    }

    func registry(_ loader: FakeLoader) -> PluginRegistry {
        let registry = PluginRegistry(loader: loader, log: Log("plugins", toFile: false))
        registry.start(pluginsURL: folder, defaults: defaults)
        return registry
    }
}

@MainActor @Suite struct PluginRegistryTests {
    @Test func turnsADetectedPluginOnOnce() {
        let sandbox = Sandbox()
        defer { sandbox.cleanUp() }
        sandbox.bundle("a", detected: true)
        let first = sandbox.registry(FakeLoader())
        #expect(first.rows.map(\.status) == [.on(automatically: true, detected: true)])
        #expect(first.turnedOnAutomatically == ["A"])
        #expect(first.active.map(\.id) == ["a"])

        let next = sandbox.registry(FakeLoader())
        #expect(next.rows.map(\.status) == [.on(automatically: false, detected: true)])
        #expect(next.turnedOnAutomatically.isEmpty)
    }

    @Test func leavesAnUndetectedPluginOffAndUnloaded() {
        let sandbox = Sandbox()
        defer { sandbox.cleanUp() }
        sandbox.bundle("a")
        let loader = FakeLoader()
        let registry = sandbox.registry(loader)
        #expect(registry.rows.map(\.status) == [.off(detected: false)])
        #expect(registry.active.isEmpty)
        #expect(loader.loads.isEmpty)
    }

    @Test func separatesUsableAndProblemRows() {
        let sandbox = Sandbox()
        defer { sandbox.cleanUp() }
        sandbox.bundle("a", file: "a1")
        sandbox.bundle("a", file: "a2")
        sandbox.bundle("b", sdk: 2)
        sandbox.brokenBundle("zz")
        let registry = sandbox.registry(FakeLoader())
        #expect(registry.orderedRows.isEmpty)
        #expect(registry.problemRows.map(\.id) == ["a1.mercuryplugin", "a2.mercuryplugin", "b.mercuryplugin", "zz.mercuryplugin"])
        #expect(registry.problemRows.map(\.status) == [.duplicate, .duplicate, .needsUpdate(pluginSDK: 2), .broken("missing CFBundleExecutable")])
        #expect(registry.problemRows.allSatisfy { !$0.canToggle && $0.hasProblem })
    }

    @Test func switchingOnLoadsAndSwitchingOffStopsAsking() {
        let sandbox = Sandbox()
        defer { sandbox.cleanUp() }
        sandbox.bundle("a")
        let registry = sandbox.registry(FakeLoader())
        registry.setEnabled("a", true)
        #expect(registry.active.map(\.id) == ["a"])
        #expect(registry.rows.map(\.status) == [.on(automatically: false, detected: false)])
        registry.setEnabled("a", false)
        #expect(registry.active.isEmpty)
        #expect(sandbox.defaults.dictionary(forKey: "plugins.enabled") as? [String: Bool] == ["a": false])
    }

    @Test func aPluginThatFailsToLoadCanBeSwitchedOff() {
        let sandbox = Sandbox()
        defer { sandbox.cleanUp() }
        sandbox.bundle("a")
        sandbox.defaults.set(["a": true], forKey: "plugins.enabled")
        let loader = FakeLoader()
        loader.failing = ["a"]
        let registry = sandbox.registry(loader)
        #expect(registry.rows.map(\.status) == [.failed("it won't load")])
        #expect(registry.active.isEmpty)
        #expect(registry.rows[0].canToggle && registry.rows[0].hasProblem)
        registry.setEnabled("a", false)
        #expect(registry.rows.map(\.status) == [.off(detected: false)])
    }

    @Test func reorderingChangesPriorityAndKeepsOtherSlots() {
        let sandbox = Sandbox()
        defer { sandbox.cleanUp() }
        sandbox.bundle("a")
        sandbox.bundle("b")
        sandbox.bundle("x", sdk: 2)
        sandbox.defaults.set(["a": true, "b": true], forKey: "plugins.enabled")
        sandbox.defaults.set(["b", "x", "a"], forKey: "plugins.order")
        let registry = sandbox.registry(FakeLoader())
        #expect(registry.active.map(\.id) == ["b", "a"])
        registry.move(fromOffsets: IndexSet(integer: 1), toOffset: 0)
        #expect(registry.active.map(\.id) == ["a", "b"])
        #expect(sandbox.defaults.stringArray(forKey: "plugins.order") == ["a", "x", "b"])
    }

    @Test func windowsComeFromTheFirstActivePluginThatHasThem() {
        let sandbox = Sandbox()
        defer { sandbox.cleanUp() }
        sandbox.bundle("a")
        sandbox.bundle("b")
        sandbox.defaults.set(["a": true, "b": true], forKey: "plugins.enabled")
        let loader = FakeLoader()
        loader.withWindows = ["b"]
        let registry = sandbox.registry(loader)
        #expect(registry.windowProvider != nil)
        registry.setEnabled("b", false)
        #expect(registry.windowProvider == nil)
    }
}
