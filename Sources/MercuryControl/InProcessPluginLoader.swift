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
        let identity = try FileIdentity(path: manifest.executableURL.path)
        try Self.validate(manifest)
        guard let handle = dlopen(manifest.executableURL.path, RTLD_NOW | RTLD_LOCAL) else {
            throw PluginLoadError.openFailed(Self.reason(dlerror().map { String(cString: $0) } ?? "unknown error"))
        }
        guard let symbol = dlsym(handle, PluginEntry.symbol) else { throw PluginLoadError.missingEntryPoint }
        var image = Dl_info()
        guard dladdr(symbol, &image) != 0, let path = image.dli_fname,
              try FileIdentity(path: String(cString: path)) == identity else {
            throw PluginLoadError.openFailed("the plugin executable changed while loading")
        }
        typealias Entry = @convention(c) (Int32) -> UnsafeMutableRawPointer?
        let entry = unsafeBitCast(symbol, to: Entry.self)
        guard let pointer = entry(PluginSDK.version), let plugin = PluginEntry.unwrap(pointer) else {
            throw PluginLoadError.refused
        }
        guard plugin.id == manifest.id else { throw PluginLoadError.idMismatch(manifest: manifest.id, plugin: plugin.id) }
        return plugin
    }

    private struct FileIdentity: Equatable {
        let device: dev_t
        let inode: ino_t
        let size: off_t
        let seconds: Int
        let nanoseconds: Int

        init(path: String) throws {
            var file = stat()
            guard lstat(path, &file) == 0, file.st_mode & S_IFMT == S_IFREG else {
                throw PluginLoadError.openFailed("the plugin executable must be a regular file")
            }
            (device, inode, size) = (file.st_dev, file.st_ino, file.st_size)
            (seconds, nanoseconds) = (file.st_mtimespec.tv_sec, file.st_mtimespec.tv_nsec)
        }
    }

    private static func validate(_ manifest: PluginManifest) throws {
        let refused = PluginLoadError.openFailed("it isn't signed by the same developer as Mercury Control")
        var host: SecCode?
        var hostFile: SecStaticCode?
        var info: CFDictionary?
        guard SecCodeCopySelf([], &host) == errSecSuccess, let host,
              SecCodeCopyStaticCode(host, [], &hostFile) == errSecSuccess, let hostFile,
              SecCodeCopySigningInformation(hostFile, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let fields = info as? [String: Any] else { throw PluginLoadError.openFailed("could not read the host signature") }
        if let flags = fields[kSecCodeInfoFlags as String] as? UInt32, flags & 0x0002 != 0 {
            Log("plugins").info("Ad-hoc host: plugin signature validation disabled")
            return
        }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-_")
        guard let team = fields[kSecCodeInfoTeamIdentifier as String] as? String,
              !team.isEmpty, team.unicodeScalars.allSatisfy(allowed.contains) else {
            throw PluginLoadError.openFailed("the host signature has no valid team identifier")
        }
        let identifier = "com.mercurycontrol.plugin.\(manifest.id)"
        let rule = "anchor apple generic and certificate leaf[subject.OU] = \"\(team)\""
        var requirement: SecRequirement?
        var code: SecStaticCode?
        let flags = SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckAllArchitectures)
        guard SecRequirementCreateWithString(rule as CFString, [], &requirement) == errSecSuccess, let requirement,
              SecStaticCodeCreateWithPath(manifest.bundleURL as CFURL, [], &code) == errSecSuccess, let code
        else { throw PluginLoadError.openFailed("could not read the plugin signature") }
        let validity = SecStaticCodeCheckValidity(code, flags, requirement)
        if validity == errSecCSReqFailed || validity == errSecCSUnsigned { throw refused }
        guard validity == errSecSuccess else { throw PluginLoadError.openFailed("the plugin signature or resource seal is broken") }
        var pluginInfo: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &pluginInfo) == errSecSuccess,
              (pluginInfo as? [String: Any])?[kSecCodeInfoIdentifier as String] as? String == identifier
        else { throw PluginLoadError.openFailed("the signed plugin identifier differs from its manifest") }
        guard SecStaticCodeCheckValidity(hostFile, flags, nil) == errSecSuccess else {
            throw PluginLoadError.openFailed("the host signature or resource seal is broken")
        }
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
