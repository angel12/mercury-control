/// A window as a plugin sees it: plain values only (no Accessibility handles), so it can cross
/// a plugin boundary. The core still raises and un-minimises through Accessibility.
public struct PluginWindow: Equatable, Sendable {
    /// Opaque to the core; the provider's own handle (AeroSpace: its window-id).
    public let id: String
    /// WindowServer identity for synchronous focus verification during message delivery.
    /// Providers without a native ID can still list and focus windows.
    public let nativeWindowID: UInt32?
    public let app: String
    public let pid: Int32
    public let title: String
    /// Workspace or space name, if the provider has them.
    public let space: String?

    public init(id: String, app: String, pid: Int32, title: String, space: String?) {
        self.init(id: id, app: app, pid: pid, title: title, space: space, nativeWindowID: nil)
    }

    public init(id: String, app: String, pid: Int32, title: String, space: String?, nativeWindowID: UInt32?) {
        self.nativeWindowID = nativeWindowID
        self.id = id
        self.app = app
        self.pid = pid
        self.title = title
        self.space = space
    }
}

/// Reach beyond the current workspace, which Accessibility alone can't see.
public protocol WindowProvider: Sendable {
    /// Every window, including other workspaces. nil = unusable right now (Accessibility fallback).
    func windows() async -> [PluginWindow]?
    /// Focuses the window, switching workspace if needed. false = couldn't (Accessibility fallback).
    func focus(windowID: String) async -> Bool
    func focusedWindowID() async -> String?
    func focusedSpace() async -> String?
}
