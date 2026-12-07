import Darwin
import Foundation
import Security
import MercuryCore
import MercuryPluginKit

/// Loads a plugin bundle's library into this process and calls its entry point. Libraries are
/// never closed: Swift code can't be safely unloaded, so a switched-off plugin stays in memory
/// until relaunch.
struct InProcessPluginLoader: PluginLoader {
    func load(_ manifest: PluginManifest) throws -> any MercuryPlugin {
        try Self.validate(manifest)
        guard let handle = dlopen(manifest.executableURL.path, RTLD_NOW | RTLD_LOCAL) else {
            throw PluginLoadError.openFailed(Self.reason(dlerror().map { String(cString: $0) } ?? "unknown error"))
        }
        guard let symbol = dlsym(handle, PluginEntry.symbol) else { throw PluginLoadError.missingEntryPoint }
        typealias Entry = @convention(c) (Int32) -> UnsafeMutableRawPointer?
        let entry = unsafeBitCast(symbol, to: Entry.self)
        guard let pointer = entry(PluginSDK.version), let plugin = PluginEntry.unwrap(pointer) else {
            throw PluginLoadError.refused
        }
        guard plugin.id == manifest.id else { throw PluginLoadError.idMismatch(manifest: manifest.id, plugin: plugin.id) }
        return plugin
    }

    private static func validate(_ manifest: PluginManifest) throws {
        let refused = PluginLoadError.openFailed("it isn't signed by the same developer as Mercury Control")
        var host: SecCode?
        var hostFile: SecStaticCode?
        var info: CFDictionary?
        guard SecCodeCopySelf([], &host) == errSecSuccess, let host,
              SecCodeCopyStaticCode(host, [], &hostFile) == errSecSuccess, let hostFile,
              SecCodeCopySigningInformation(hostFile, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let fields = info as? [String: Any] else { throw refused }
        if let flags = fields[kSecCodeInfoFlags as String] as? UInt32, flags & 0x0002 != 0 {
            Log("plugins").info("Ad-hoc host: plugin signature validation disabled")
            return
        }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-_")
        guard let team = fields[kSecCodeInfoTeamIdentifier as String] as? String,
              team.unicodeScalars.allSatisfy(allowed.contains), manifest.id.unicodeScalars.allSatisfy(allowed.contains)
        else { throw refused }
        let rule = "anchor apple generic and certificate leaf[subject.OU] = \"\(team)\" and identifier \"com.mercurycontrol.plugin.\(manifest.id)\""
        var requirement: SecRequirement?
        var code: SecStaticCode?
        let flags = SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckAllArchitectures)
        guard SecRequirementCreateWithString(rule as CFString, [], &requirement) == errSecSuccess, let requirement,
              SecStaticCodeCreateWithPath(manifest.bundleURL as CFURL, [], &code) == errSecSuccess, let code,
              SecStaticCodeCheckValidity(code, flags, requirement) == errSecSuccess else { throw refused }
        let expectedExecutable = manifest.bundleURL.resolvingSymlinksInPath().appendingPathComponent("Contents/MacOS").appendingPathComponent(manifest.executableName)
        let bundleName = manifest.bundleURL.deletingPathExtension().lastPathComponent
        guard manifest.executableURL.resolvingSymlinksInPath().path == expectedExecutable.path,
              let expected = Bundle.main.url(forResource: bundleName, withExtension: "plist", subdirectory: "PluginManifests"),
              let data = try? Data(contentsOf: manifest.bundleURL.appendingPathComponent("Contents/Info.plist")),
              data == (try? Data(contentsOf: expected)),
              let plist = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              try PluginManifest(infoPlist: plist, bundleURL: manifest.bundleURL) == manifest
        else { throw PluginLoadError.openFailed("its manifest differs from the bundled version") }
    }

    /// dlerror's text, made readable: Library Validation refusals become one plain sentence.
    static func reason(_ dlerror: String) -> String {
        if dlerror.contains("Team ID") || dlerror.contains("code signature") {
            return "it isn't signed by the same developer as Mercury Control"
        }
        return dlerror
    }
}
