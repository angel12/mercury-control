import Foundation

/// A plugin bundle's manifest: its `Info.plist`, read without loading any of its code.
public struct PluginManifest: Equatable, Sendable {
    public let id: String
    public let name: String
    public let summary: String
    public let version: String
    /// The SDK major version the plugin was built against.
    public let sdkVersion: Int
    public let executableName: String
    /// Absolute paths; any that exists means the plugin's app is here.
    public let detectExecutables: [String]
    /// Any of these apps installed means the plugin's app is here.
    public let detectBundleIdentifiers: [String]
    public let bundleURL: URL

    /// The plugin's library inside the bundle.
    public var executableURL: URL { bundleURL.appending(path: "Contents/MacOS/\(executableName)") }

    public init(infoPlist: [String: Any], bundleURL: URL) throws {
        executableName = try Self.string(infoPlist, "CFBundleExecutable", at: "CFBundleExecutable")
        // The name is joined onto the bundle path: it must be a plain file name.
        if executableName.isEmpty || executableName.contains("/") || executableName == "." || executableName == ".." {
            throw PluginManifestError.invalid("CFBundleExecutable")
        }
        version = try Self.string(infoPlist, "CFBundleShortVersionString", at: "CFBundleShortVersionString")
        guard let pluginValue = infoPlist["MercuryPlugin"] else { throw PluginManifestError.missing("MercuryPlugin") }
        guard let plugin = pluginValue as? [String: Any] else { throw PluginManifestError.wrongType("MercuryPlugin") }
        id = try Self.string(plugin, "ID", at: "MercuryPlugin.ID")
        name = try Self.string(plugin, "Name", at: "MercuryPlugin.Name")
        if id.isEmpty { throw PluginManifestError.invalid("MercuryPlugin.ID") }
        if name.isEmpty { throw PluginManifestError.invalid("MercuryPlugin.Name") }
        summary = try Self.string(plugin, "Summary", at: "MercuryPlugin.Summary")
        guard let sdk = plugin["SDKVersion"] else { throw PluginManifestError.missing("MercuryPlugin.SDKVersion") }
        guard let sdkVersion = sdk as? Int else { throw PluginManifestError.wrongType("MercuryPlugin.SDKVersion") }
        self.sdkVersion = sdkVersion
        var detect: [String: Any] = [:]
        if let value = plugin["Detect"] {
            guard let dictionary = value as? [String: Any] else { throw PluginManifestError.wrongType("MercuryPlugin.Detect") }
            detect = dictionary
        }
        detectExecutables = try Self.strings(detect, "Executables", at: "MercuryPlugin.Detect.Executables")
        detectBundleIdentifiers = try Self.strings(detect, "BundleIdentifiers", at: "MercuryPlugin.Detect.BundleIdentifiers")
        self.bundleURL = bundleURL
    }

    private static func string(_ dictionary: [String: Any], _ key: String, at path: String) throws -> String {
        guard let value = dictionary[key] else { throw PluginManifestError.missing(path) }
        guard let string = value as? String else { throw PluginManifestError.wrongType(path) }
        return string
    }

    /// Optional lists: absent means empty.
    private static func strings(_ dictionary: [String: Any], _ key: String, at path: String) throws -> [String] {
        guard let value = dictionary[key] else { return [] }
        guard let list = value as? [String] else { throw PluginManifestError.wrongType(path) }
        return list
    }
}

/// What's wrong with a manifest, naming the key ("MercuryPlugin.SDKVersion").
public enum PluginManifestError: Error, Equatable, CustomStringConvertible {
    case missing(String)
    case wrongType(String)
    case invalid(String)

    public var description: String {
        switch self {
        case .missing(let key): "missing \(key)"
        case .wrongType(let key): "\(key) has the wrong type"
        case .invalid(let key): "\(key) is invalid"
        }
    }
}

/// Whether a plugin's app is on this Mac, from the manifest alone — no plugin code runs.
public enum PluginDetector {
    public static func isDetected(_ manifest: PluginManifest, fileExists: (String) -> Bool, appInstalled: (String) -> Bool) -> Bool {
        manifest.detectExecutables.contains(where: fileExists) || manifest.detectBundleIdentifiers.contains(where: appInstalled)
    }
}
