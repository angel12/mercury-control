import Foundation
import Testing
@testable import MercuryCore

private let bundleURL = URL(fileURLWithPath: "/Applications/Mercury Control.app/Contents/PlugIns/AeroSpace.mercuryplugin")

private func validPlist() -> [String: Any] {
    [
        "CFBundleExecutable": "AeroSpace",
        "CFBundleShortVersionString": "1.0.0",
        "MercuryPlugin": [
            "ID": "aerospace", "Name": "AeroSpace", "Summary": "Workspaces and layouts", "SDKVersion": 1,
            "Detect": ["Executables": ["/opt/homebrew/bin/aerospace"], "BundleIdentifiers": ["bobko.aerospace"]],
        ] as [String: Any],
    ]
}

private func withPlugin(_ change: (inout [String: Any]) -> Void) -> [String: Any] {
    var plist = validPlist()
    var plugin = plist["MercuryPlugin"] as! [String: Any]
    change(&plugin)
    plist["MercuryPlugin"] = plugin
    return plist
}

@Suite struct PluginManifestTests {
    @Test func parsesAValidManifest() throws {
        let m = try PluginManifest(infoPlist: validPlist(), bundleURL: bundleURL)
        #expect(m.id == "aerospace")
        #expect(m.name == "AeroSpace")
        #expect(m.summary == "Workspaces and layouts")
        #expect(m.version == "1.0.0")
        #expect(m.sdkVersion == 1)
        #expect(m.detectExecutables == ["/opt/homebrew/bin/aerospace"])
        #expect(m.detectBundleIdentifiers == ["bobko.aerospace"])
        #expect(m.executableURL.path == bundleURL.path + "/Contents/MacOS/AeroSpace")
    }

    @Test func detectIsOptional() throws {
        let m = try PluginManifest(infoPlist: withPlugin { $0["Detect"] = nil }, bundleURL: bundleURL)
        #expect(m.detectExecutables.isEmpty && m.detectBundleIdentifiers.isEmpty)
    }

    @Test func namesTheMissingKey() {
        var noExecutable = validPlist()
        noExecutable["CFBundleExecutable"] = nil
        #expect(throws: PluginManifestError.missing("CFBundleExecutable")) { try PluginManifest(infoPlist: noExecutable, bundleURL: bundleURL) }
        var noPlugin = validPlist()
        noPlugin["MercuryPlugin"] = nil
        #expect(throws: PluginManifestError.missing("MercuryPlugin")) { try PluginManifest(infoPlist: noPlugin, bundleURL: bundleURL) }
        #expect(throws: PluginManifestError.missing("MercuryPlugin.ID")) {
            try PluginManifest(infoPlist: withPlugin { $0["ID"] = nil }, bundleURL: bundleURL)
        }
    }

    @Test func namesTheWrongType() {
        #expect(throws: PluginManifestError.wrongType("MercuryPlugin.SDKVersion")) {
            try PluginManifest(infoPlist: withPlugin { $0["SDKVersion"] = "1" }, bundleURL: bundleURL)
        }
        #expect(throws: PluginManifestError.wrongType("MercuryPlugin.Detect.Executables")) {
            try PluginManifest(infoPlist: withPlugin { $0["Detect"] = ["Executables": "/opt/homebrew/bin/aerospace"] }, bundleURL: bundleURL)
        }
    }

    @Test func rejectsUnsafeExecutableNames() {
        for bad in ["", "a/b", "../x", ".", ".."] {
            var plist = validPlist()
            plist["CFBundleExecutable"] = bad
            #expect(throws: PluginManifestError.invalid("CFBundleExecutable")) { try PluginManifest(infoPlist: plist, bundleURL: bundleURL) }
        }
    }

    @Test func rejectsEmptyIDAndName() {
        #expect(throws: PluginManifestError.invalid("MercuryPlugin.ID")) {
            try PluginManifest(infoPlist: withPlugin { $0["ID"] = "" }, bundleURL: bundleURL)
        }
        #expect(throws: PluginManifestError.invalid("MercuryPlugin.Name")) {
            try PluginManifest(infoPlist: withPlugin { $0["Name"] = "" }, bundleURL: bundleURL)
        }
    }

    @Test func describesInvalid() {
        #expect(PluginManifestError.invalid("MercuryPlugin.ID").description == "MercuryPlugin.ID is invalid")
    }

    @Test func describesErrors() {
        #expect(PluginManifestError.missing("MercuryPlugin.ID").description == "missing MercuryPlugin.ID")
        #expect(PluginManifestError.wrongType("MercuryPlugin.SDKVersion").description == "MercuryPlugin.SDKVersion has the wrong type")
    }
}

@Suite struct PluginDetectorTests {
    private let manifest = try! PluginManifest(infoPlist: validPlist(), bundleURL: bundleURL)

    @Test func byExecutable() {
        #expect(PluginDetector.isDetected(manifest, fileExists: { $0 == "/opt/homebrew/bin/aerospace" }, appInstalled: { _ in false }))
    }

    @Test func byBundleIdentifier() {
        #expect(PluginDetector.isDetected(manifest, fileExists: { _ in false }, appInstalled: { $0 == "bobko.aerospace" }))
    }

    @Test func notDetected() {
        #expect(!PluginDetector.isDetected(manifest, fileExists: { _ in false }, appInstalled: { _ in false }))
    }
}

@Suite struct PluginRosterTests {
    private func entry(_ id: String, name: String? = nil, sdk: Int = 1, detected: Bool = false, file: String? = nil) -> PluginRoster.Entry {
        let plist = withPlugin {
            $0["ID"] = id
            $0["Name"] = name ?? id.capitalized
            $0["SDKVersion"] = sdk
        }
        let url = URL(fileURLWithPath: "/P/\(file ?? id).mercuryplugin")
        return PluginRoster.Entry(manifest: try! PluginManifest(infoPlist: plist, bundleURL: url), detected: detected)
    }

    private func states(_ r: PluginRoster.Resolution) -> [String] {
        r.decisions.map { d in
            switch d.state {
            case .on(let automatically): "\(d.entry.manifest.id):on\(automatically ? "(auto)" : "")"
            case .off: "\(d.entry.manifest.id):off"
            case .needsUpdate: "\(d.entry.manifest.id):needsUpdate"
            case .duplicate: "\(d.entry.manifest.id):duplicate"
            }
        }
    }

    @Test func aSavedChoiceWins() {
        let r = PluginRoster.resolve([entry("a", detected: true), entry("b")], hostSDKVersion: 1,
                                     savedEnabled: ["a": false, "b": true], savedOrder: ["a", "b"])
        #expect(states(r) == ["a:off", "b:on"])
        #expect(r.enabled == ["a": false, "b": true])
    }

    @Test func detectionTurnsAPluginOnOnceAndSavesIt() {
        let r = PluginRoster.resolve([entry("a", detected: true)], hostSDKVersion: 1, savedEnabled: [:], savedOrder: [])
        #expect(states(r) == ["a:on(auto)"])
        #expect(r.enabled == ["a": true])
        // Next launch: the saved choice, not detection.
        let again = PluginRoster.resolve([entry("a", detected: true)], hostSDKVersion: 1, savedEnabled: r.enabled, savedOrder: r.order)
        #expect(states(again) == ["a:on"])
    }

    @Test func undetectedStaysOffAndUnsaved() {
        let r = PluginRoster.resolve([entry("a")], hostSDKVersion: 1, savedEnabled: [:], savedOrder: [])
        #expect(states(r) == ["a:off"])
        #expect(r.enabled.isEmpty)
    }

    @Test func refusesAnotherSDKVersionAndDuplicates() {
        let r = PluginRoster.resolve([entry("a", file: "a1"), entry("a", file: "a2"), entry("b", sdk: 2)], hostSDKVersion: 1,
                                     savedEnabled: ["a": true, "b": true], savedOrder: [])
        #expect(states(r) == ["a:duplicate", "a:duplicate", "b:needsUpdate"])
        #expect(r.order.isEmpty)
        #expect(r.decisions[1].entry.manifest.bundleURL.lastPathComponent == "a2.mercuryplugin")
    }

    @Test func orderKeepsSavedDropsMissingAppendsNewByName() {
        let r = PluginRoster.resolve([entry("a", name: "Zulu"), entry("x", name: "Alpha"), entry("c", name: "Charlie"), entry("z", name: "Bravo")],
                                     hostSDKVersion: 1, savedEnabled: [:], savedOrder: ["z", "gone", "c"])
        #expect(r.order == ["z", "c", "x", "a"])
        #expect(r.decisions.map(\.entry.manifest.id) == ["z", "c", "x", "a"])
    }

    @Test func firstFoundWrongSDKThenDuplicateCorrectSDK() {
        let r = PluginRoster.resolve([entry("a", sdk: 2, file: "a1"), entry("a", sdk: 1, file: "a2")], hostSDKVersion: 1,
                                     savedEnabled: [:], savedOrder: [])
        #expect(states(r) == ["a:duplicate", "a:duplicate"])
    }

    @Test func newPluginsSortByNameIgnoringCase() {
        let r = PluginRoster.resolve([entry("z", name: "Zed"), entry("b", name: "bravo"), entry("a", name: "Alpha")],
                                     hostSDKVersion: 1, savedEnabled: [:], savedOrder: [])
        #expect(r.order == ["a", "b", "z"])
    }

    @Test func savedOrderRemembersPluginsThatAreNotUsableNow() {
        // "x" needs an update and "gone" isn't installed: both keep their saved places.
        let r = PluginRoster.resolve([entry("a"), entry("x", sdk: 2), entry("c")], hostSDKVersion: 1,
                                     savedEnabled: [:], savedOrder: ["gone", "x", "a"])
        #expect(r.order == ["a", "c"])
        #expect(r.savedOrder == ["gone", "x", "a", "c"])
    }

    @Test func reorderingKeepsOtherPluginsInTheirSlots() {
        #expect(PluginRoster.placing(["a", "b"], into: ["b", "x", "a"]) == ["a", "x", "b"])
        #expect(PluginRoster.placing(["c", "a"], into: ["gone", "a", "c"]) == ["gone", "c", "a"])
    }
}

@Suite struct PluginLoadErrorTests {
    @Test func describesErrors() {
        #expect(PluginLoadError.missingEntryPoint.description == "it has no mercury_plugin_entry function")
        #expect(PluginLoadError.refused.description == "it doesn't support this version of Mercury Control")
        #expect(PluginLoadError.idMismatch(manifest: "a", plugin: "b").description == "its manifest says \u{201C}a\u{201D} but its code says \u{201C}b\u{201D}")
        #expect(PluginLoadError.openFailed("bad").description == "bad")
    }
}
