import AppKit
import MercuryCore
import MercuryPluginKit
import Observation

/// The plugins in Contents/PlugIns: which exist, which are on, and the loaded ones in priority
/// order. Replaces a compiled-in plugin list; everything that asks plugins goes through `active`.
@MainActor @Observable
final class PluginRegistry {
    static let shared = PluginRegistry()

    struct Row: Identifiable, Equatable {
        enum Status: Equatable {
            /// `automatically`: switched on at this launch because its app was found.
            case on(automatically: Bool, detected: Bool)
            case off(detected: Bool)
            case failed(String)
            case needsUpdate(pluginSDK: Int)
            case broken(String)
            case duplicate
        }

        /// The bundle's file name: unique even when two bundles claim one plugin ID.
        let id: String
        let pluginID: String
        let name: String
        let version: String
        let summary: String
        var status: Status

        /// What the switch shows: on, or on but failed to load.
        var isOn: Bool {
            switch status {
            case .on, .failed: true
            default: false
            }
        }

        /// The switch works: on, off, or failed (off stops it, on retries the load).
        var canToggle: Bool {
            switch status {
            case .on, .off, .failed: true
            default: false
            }
        }

        /// Worth flagging: failed to load, or refused (outdated, broken, duplicate).
        var hasProblem: Bool {
            switch status {
            case .failed, .needsUpdate, .broken, .duplicate: true
            default: false
            }
        }

        var statusText: String {
            switch status {
            case .on(let automatically, let detected):
                automatically ? "Turned on automatically (\(name) found)" : detected ? "On · \(name) found" : "On"
            case .off(let detected): detected ? "Off" : "Not detected on this Mac"
            case .failed(let reason): "Failed to load: \(reason)"
            case .needsUpdate(let sdk): "Needs an update (built for plugin SDK \(sdk), this app has \(PluginSDK.version))"
            case .broken(let reason): "Broken: \(reason)"
            case .duplicate: "Duplicate ID: another plugin already uses “\(pluginID)”"
            }
        }
    }

    private(set) var rows: [Row] = []
    /// Switched-on, loaded plugins, highest priority first: what the parser asks.
    private(set) var active: [any MercuryPlugin] = []
    /// Names of plugins switched on automatically at this launch, for the one-time note.
    private(set) var turnedOnAutomatically: [String] = []

    /// Usable plugins in priority order (these can be reordered).
    var orderedRows: [Row] { order.compactMap { id in rows.first { $0.pluginID == id && !$0.isRefused } } }
    /// Broken, outdated or duplicate bundles.
    var problemRows: [Row] { rows.filter(\.isRefused) }

    /// The first active plugin with a window provider.
    var windowProvider: (any WindowProvider)? { active.lazy.compactMap { $0.windowProvider }.first }

    func plugin(id: String) -> (any MercuryPlugin)? { active.first { $0.id == id } }

    private var manifests: [String: PluginManifest] = [:]
    private var loaded: [String: any MercuryPlugin] = [:]
    /// Usable plugin IDs, highest priority first.
    private var order: [String] = []
    /// What's saved: `order` plus the places of plugins that aren't usable right now.
    private var savedOrder: [String] = []
    private var enabled: [String: Bool] = [:]
    private var detected: Set<String> = []
    private var defaults: UserDefaults = .standard
    private let loader: any PluginLoader
    private let log: Log

    /// Tests pass a fake loader and a log that skips the log file.
    init(loader: any PluginLoader = InProcessPluginLoader(), log: Log = Log("plugins")) {
        self.loader = loader
        self.log = log
    }

    private static let enabledKey = "plugins.enabled"
    private static let orderKey = "plugins.order"

    /// Scans, applies saved choices and detection, and loads what's on. Call once at launch.
    func start(pluginsURL: URL? = Bundle.main.builtInPlugInsURL, defaults: UserDefaults = .standard) {
        self.defaults = defaults
        var entries: [PluginRoster.Entry] = []
        var broken: [Row] = []
        for item in Self.scan(pluginsURL) {
            switch item.manifest {
            case .success(let manifest):
                entries.append(PluginRoster.Entry(manifest: manifest, detected: Self.isDetected(manifest)))
            case .failure(let error):
                log.error("Broken plugin \(item.url.lastPathComponent): \(error)")
                broken.append(Row(id: item.url.lastPathComponent, pluginID: "", name: item.url.deletingPathExtension().lastPathComponent,
                                  version: "", summary: "", status: .broken("\(error)")))
            }
        }
        let resolution = PluginRoster.resolve(entries, hostSDKVersion: Int(PluginSDK.version),
                                              savedEnabled: defaults.dictionary(forKey: Self.enabledKey) as? [String: Bool] ?? [:],
                                              savedOrder: defaults.stringArray(forKey: Self.orderKey) ?? [])
        enabled = resolution.enabled
        order = resolution.order
        savedOrder = resolution.savedOrder
        save()

        var rows: [Row] = []
        for decision in resolution.decisions {
            let manifest = decision.entry.manifest
            let found = decision.entry.detected
            let status: Row.Status
            switch decision.state {
            case .needsUpdate:
                status = .needsUpdate(pluginSDK: manifest.sdkVersion)
            case .duplicate:
                status = .duplicate
            case .off:
                manifests[manifest.id] = manifest
                status = .off(detected: found)
            case .on(let automatically):
                manifests[manifest.id] = manifest
                status = ensureLoaded(manifest).map { .failed($0) } ?? .on(automatically: automatically, detected: found)
                // Announce only what actually came on.
                if automatically, case .on = status { turnedOnAutomatically.append(manifest.name) }
            }
            if found { detected.insert(manifest.id) }
            rows.append(Row(id: manifest.bundleURL.lastPathComponent, pluginID: manifest.id, name: manifest.name,
                            version: manifest.version, summary: manifest.summary, status: status))
        }
        self.rows = rows + broken
        refreshActive()
        log.info("Plugins: \(self.rows.map { "\($0.name) (\($0.statusText))" }.joined(separator: ", "))")
    }

    /// Switches a plugin on (loading it now if needed) or off (it stops being asked at once).
    func setEnabled(_ pluginID: String, _ on: Bool) {
        guard let index = rows.firstIndex(where: { $0.pluginID == pluginID && $0.canToggle }),
              let manifest = manifests[pluginID] else { return }
        enabled[pluginID] = on
        save()
        let found = detected.contains(pluginID)
        if on, let reason = ensureLoaded(manifest) {
            rows[index].status = .failed(reason)
        } else {
            rows[index].status = on ? .on(automatically: false, detected: found) : .off(detected: found)
        }
        log.info("\(manifest.name) turned \(on ? "on" : "off")")
        refreshActive()
    }

    /// Reorders the usable plugins (offsets into `orderedRows`).
    func move(fromOffsets source: IndexSet, toOffset destination: Int) {
        var ids = orderedRows.map(\.pluginID)
        ids.move(fromOffsets: source, toOffset: destination)
        order = ids
        savedOrder = PluginRoster.placing(ids, into: savedOrder)
        save()
        refreshActive()
    }

    /// For `--list-plugins`: tries to load every valid plugin, ignoring (and never touching)
    /// saved choices. One line per bundle: "<id> <version> <status>".
    static func diagnose(pluginsURL: URL?) -> String {
        let scanned = scan(pluginsURL)
        guard !scanned.isEmpty else { return "no plugins\n" }
        let loader = InProcessPluginLoader()
        let byID = Dictionary(grouping: scanned.compactMap { try? $0.manifest.get() }) { $0.id }
        return scanned.map { item in
            switch item.manifest {
            case .failure(let error):
                return "\(item.url.lastPathComponent) - broken: \(error)"
            case .success(let manifest):
                let head = "\(manifest.id) \(manifest.version)"
                guard byID[manifest.id]?.count == 1 else { return "\(head) duplicate id" }
                guard manifest.sdkVersion == Int(PluginSDK.version) else {
                    return "\(head) needs an update (plugin SDK \(manifest.sdkVersion), app \(PluginSDK.version))"
                }
                do {
                    _ = try loader.load(manifest)
                    return "\(head) loaded"
                } catch {
                    return "\(head) failed to load: \(error)"
                }
            }
        }.joined(separator: "\n") + "\n"
    }

    // MARK: - Private

    /// Loads the plugin if it isn't yet: nil once loaded, else the reason it failed.
    private func ensureLoaded(_ manifest: PluginManifest) -> String? {
        if loaded[manifest.id] != nil { return nil }
        do {
            loaded[manifest.id] = TimedPlugin(base: try loader.load(manifest), log: log)
            log.info("Loaded \(manifest.name) \(manifest.version)")
            return nil
        } catch {
            log.error("Couldn't load \(manifest.name): \(error)")
            return "\(error)"
        }
    }

    private func refreshActive() {
        active = order.compactMap { id in
            guard rows.contains(where: { $0.pluginID == id && $0.status.isLoadedOn }) else { return nil }
            return loaded[id]
        }
    }

    private func save() {
        defaults.set(enabled, forKey: Self.enabledKey)
        defaults.set(savedOrder, forKey: Self.orderKey)
    }

    private struct Scanned {
        let url: URL
        let manifest: Result<PluginManifest, any Error>
    }

    private static func scan(_ folder: URL?) -> [Scanned] {
        guard let folder,
              let items = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        else { return [] }
        return items.filter { $0.pathExtension == "mercuryplugin" }.sorted { $0.path < $1.path }.map { url in
            let plist = NSDictionary(contentsOf: url.appending(path: "Contents/Info.plist")) as? [String: Any] ?? [:]
            return Scanned(url: url, manifest: Result { try PluginManifest(infoPlist: plist, bundleURL: url) })
        }
    }

    private static func isDetected(_ manifest: PluginManifest) -> Bool {
        PluginDetector.isDetected(manifest,
                                  fileExists: { FileManager.default.isExecutableFile(atPath: $0) },
                                  appInstalled: { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) != nil })
    }
}

private extension PluginRegistry.Row {
    /// Not loadable at all: broken, outdated or a duplicate.
    var isRefused: Bool {
        switch status {
        case .needsUpdate, .broken, .duplicate: true
        default: false
        }
    }
}

private extension PluginRegistry.Row.Status {
    var isLoadedOn: Bool {
        if case .on = self { true } else { false }
    }
}
