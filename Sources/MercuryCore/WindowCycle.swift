/// Picks "the other window": next among the candidates on the current workspace (cycling, so
/// repeating the command walks through them), and only then a window on another workspace.
public enum WindowCycle {
    public struct Candidate: Equatable, Sendable {
        public let id: Int
        public let workspace: String?

        public init(id: Int, workspace: String?) {
            self.id = id
            self.workspace = workspace
        }
    }

    public static func next(after focusedID: Int?, among candidates: [Candidate], focusedWorkspace: String?) -> Int? {
        let here = candidates.filter { focusedWorkspace == nil || $0.workspace == focusedWorkspace }.map(\.id).sorted()
        if let focusedID, let index = here.firstIndex(of: focusedID) {
            // Cycle on this workspace: the one after the focused window, wrapping round.
            if here.count > 1 { return here[(index + 1) % here.count] }
        } else if let first = here.first {
            // Focus is elsewhere (another app): the first matching window on this workspace.
            return first
        }
        // Nothing else here: another workspace's window, if any.
        return candidates.map(\.id).sorted().first { $0 != focusedID }
    }
}
