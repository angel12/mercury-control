import Foundation

/// The launch rules: which plugins are on, which are refused, and the priority order.
public enum PluginRoster {
    public struct Entry: Equatable, Sendable {
        public let manifest: PluginManifest
        /// Whether the plugin's app is on this Mac (`PluginDetector`).
        public let detected: Bool

        public init(manifest: PluginManifest, detected: Bool) {
            self.manifest = manifest
            self.detected = detected
        }
    }

    public enum State: Equatable, Sendable {
        /// `automatically`: switched on this launch because its app was detected.
        case on(automatically: Bool)
        case off
        /// Built for another SDK major version; not loaded.
        case needsUpdate
        /// Another plugin found earlier has the same ID; not loaded.
        case duplicate
    }

    public struct Decision: Equatable, Sendable {
        public let entry: Entry
        public let state: State
    }

    public struct Resolution: Equatable, Sendable {
        /// Usable plugins in priority order, then refused ones in the order found.
        public let decisions: [Decision]
        /// The choices to save: the saved ones plus any made automatically now.
        public let enabled: [String: Bool]
        /// The priority order of the usable plugins: what the app asks, highest first.
        public let order: [String]
        /// The priority order to save: every ID ever placed, so a plugin that is outdated or
        /// uninstalled for now gets its old place back when it returns.
        public let savedOrder: [String]
    }

    /// `entries` in the order found (bundle path order). A saved choice wins; otherwise a detected
    /// plugin is switched on and that is saved, so it happens once; otherwise it's off.
    public static func resolve(_ entries: [Entry], hostSDKVersion: Int, savedEnabled: [String: Bool], savedOrder: [String]) -> Resolution {
        let byID = Dictionary(grouping: entries) { $0.manifest.id }
        var usable: [Entry] = []
        var refused: [Decision] = []
        for entry in entries {
            let id = entry.manifest.id
            guard byID[id]?.count == 1 else {
                refused.append(Decision(entry: entry, state: .duplicate))
                continue
            }
            guard entry.manifest.sdkVersion == hostSDKVersion else {
                refused.append(Decision(entry: entry, state: .needsUpdate))
                continue
            }
            usable.append(entry)
        }

        var enabled = savedEnabled
        var decided: [String: Decision] = [:]
        for entry in usable {
            let id = entry.manifest.id
            let state: State
            if let choice = savedEnabled[id] {
                state = choice ? .on(automatically: false) : .off
            } else if entry.detected {
                state = .on(automatically: true)
                enabled[id] = true
            } else {
                state = .off
            }
            decided[id] = Decision(entry: entry, state: state)
        }

        var saved: [String] = []
        for id in savedOrder where !saved.contains(id) { saved.append(id) }
        let new = usable.filter { !saved.contains($0.manifest.id) }.sorted(by: byName).map(\.manifest.id)
        saved += new
        let order = saved.filter { decided[$0] != nil }
        return Resolution(decisions: order.compactMap { decided[$0] } + refused, enabled: enabled, order: order,
                          savedOrder: saved)
    }

    /// The saved order after the user reorders the usable plugins: their slots are refilled in
    /// `usableOrder`, and every other ID keeps its slot.
    public static func placing(_ usableOrder: [String], into savedOrder: [String]) -> [String] {
        let usable = Set(usableOrder)
        var next = usableOrder.makeIterator()
        return savedOrder.compactMap { usable.contains($0) ? next.next() : $0 }
    }

    /// Name order as Finder sorts ("alpha" before "Zed", "Plugin 2" before "Plugin 10"), then ID.
    private static func byName(_ a: Entry, _ b: Entry) -> Bool {
        switch a.manifest.name.localizedStandardCompare(b.manifest.name) {
        case .orderedAscending: true
        case .orderedDescending: false
        case .orderedSame: a.manifest.id < b.manifest.id
        }
    }
}
