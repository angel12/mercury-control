import Foundation

/// Picks "the other window": next among the candidates on the current workspace (cycling, so
/// repeating the command walks through them), and only then a window on another workspace.
public enum WindowCycle {
    public struct Candidate: Equatable, Sendable {
        /// The window provider's id.
        public let id: String
        public let workspace: String?

        public init(id: String, workspace: String?) {
            self.id = id
            self.workspace = workspace
        }
    }

    public static func next(after focusedID: String?, among candidates: [Candidate], focusedWorkspace: String?) -> String? {
        let here = ordered(candidates.filter { focusedWorkspace == nil || $0.workspace == focusedWorkspace }.map(\.id))
        if let focusedID, let index = here.firstIndex(of: focusedID) {
            // Cycle on this workspace: the one after the focused window, wrapping round.
            if here.count > 1 { return here[(index + 1) % here.count] }
        } else if let first = here.first {
            // Focus is elsewhere (another app): the first matching window on this workspace.
            return first
        }
        // Nothing else here: another workspace's window, if any.
        let all = ordered(candidates.map(\.id))
        if let focusedID, let index = all.firstIndex(of: focusedID) {
            return all.count > 1 ? all[(index + 1) % all.count] : nil
        }
        return all.first
    }

    /// Numeric ids in number order ("604" before "13465"), so cycling is stable.
    private static func ordered(_ ids: [String]) -> [String] {
        ids.sorted { $0.compare($1, options: .numeric) == .orderedAscending }
    }
}
