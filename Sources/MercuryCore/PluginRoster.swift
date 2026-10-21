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
        /// The priority order to save: usable plugin IDs only.
        public let order: [String]
    }

    /// `entries` in the order found (bundle path order). A saved choice wins; otherwise a detected
    /// plugin is switched on and that is saved, so it happens once; otherwise it's off.
    public static func resolve(_ entries: [Entry], hostSDKVersion: Int, savedEnabled: [String: Bool], savedOrder: [String]) -> Resolution {
        var seen: Set<String> = []
        var usable: [Entry] = []
        var refused: [Decision] = []
        for entry in entries {
            let id = entry.manifest.id
            guard seen.insert(id).inserted else {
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

        var order: [String] = []
        for id in savedOrder where decided[id] != nil && !order.contains(id) { order.append(id) }
        let new = usable.filter { !order.contains($0.manifest.id) }.sorted(by: byName)
        order += new.map(\.manifest.id)
        return Resolution(decisions: order.compactMap { decided[$0] } + refused, enabled: enabled, order: order)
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
