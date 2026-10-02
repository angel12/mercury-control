import AppKit
import ApplicationServices
import MercuryCore

/// Every window of every regular app, read through Accessibility (titles included, which
/// CGWindowList only gives with Screen Recording permission).
enum WindowDirectory {
    struct Window: @unchecked Sendable {
        let app: String
        let pid: pid_t
        let bundleURL: URL?
        let title: String
        let frame: CGRect
        let minimized: Bool
        let element: AXUIElement?
        /// Set when the window came from AeroSpace, which can focus it on any workspace.
        var aerospaceID: Int?
        var workspace: String?

        /// What a spoken name is matched against: "Claude Code — mercury-control" etc.
        var label: String { title.isEmpty ? app : "\(title) \(app)" }
    }

    /// AeroSpace's CLI, if installed: it sees windows on every workspace (it parks the others
    /// off-screen) and switches workspace when focusing, which plain app activation doesn't.
    static let aerospace: URL? = ["/opt/homebrew/bin/aerospace", "/usr/local/bin/aerospace"]
        .map(URL.init(fileURLWithPath:))
        .first { FileManager.default.isExecutableFile(atPath: $0.path) }

    static func all() async -> [Window] {
        if aerospace != nil, let windows = await aerospaceWindows(), !windows.isEmpty { return windows }
        return await axWindows()
    }

    static func focusedWorkspace() async -> String? {
        guard aerospace != nil, let output = await runAerospace(["list-workspaces", "--focused"]) else { return nil }
        let name = output.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? nil : name
    }

    static func focusedWindowID() async -> Int? {
        guard aerospace != nil, let output = await runAerospace(["list-windows", "--focused", "--format", "%{window-id}"]) else { return nil }
        return Int(output.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private static func aerospaceWindows() async -> [Window]? {
        guard let output = await runAerospace(["list-windows", "--all", "--format", "%{window-id}\t%{app-name}\t%{app-pid}\t%{workspace}\t%{window-title}"])
        else { return nil }
        let urls = await MainActor.run {
            Dictionary(NSWorkspace.shared.runningApplications.map { ($0.processIdentifier, $0.bundleURL) }, uniquingKeysWith: { a, _ in a })
        }
        return output.split(separator: "\n").compactMap { line in
            let parts = line.split(separator: "\t", maxSplits: 4, omittingEmptySubsequences: false).map(String.init)
            guard parts.count == 5, let id = Int(parts[0]), let pid = pid_t(parts[2]) else { return nil }
            return Window(app: parts[1], pid: pid, bundleURL: urls[pid] ?? nil, title: parts[4], frame: .zero,
                          minimized: false, element: nil, aerospaceID: id, workspace: parts[3])
        }
    }

    static func runAerospace(_ arguments: [String]) async -> String? {
        guard let aerospace else { return nil }
        return await withCheckedContinuation { done in
            DispatchQueue.global(qos: .userInteractive).async {
                let process = Process()
                process.executableURL = aerospace
                process.arguments = arguments
                let pipe = Pipe()
                process.standardOutput = pipe
                process.standardError = Pipe()
                do {
                    try process.run()
                    let data = pipe.fileHandleForReading.readDataToEndOfFile()
                    process.waitUntilExit()
                    done.resume(returning: process.terminationStatus == 0 ? String(decoding: data, as: UTF8.self) : nil)
                } catch {
                    done.resume(returning: nil)
                }
            }
        }
    }

    private static func axWindows() async -> [Window] {
        let apps = await MainActor.run {
            NSWorkspace.shared.runningApplications
                .filter { $0.activationPolicy == .regular && $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }
                .map { ($0.processIdentifier, $0.localizedName ?? "App", $0.bundleURL) }
        }
        return await withCheckedContinuation { done in
            DispatchQueue.global(qos: .userInteractive).async {
                done.resume(returning: apps.flatMap { windows(pid: $0.0, app: $0.1, bundleURL: $0.2) })
            }
        }
    }

    private static func windows(pid: pid_t, app: String, bundleURL: URL?) -> [Window] {
        let appElement = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appElement, 0.2) // a hung app mustn't stall the lookup
        guard let elements: [AXUIElement] = Accessibility.attribute(appElement, kAXWindowsAttribute) else { return [] }
        return elements.compactMap { element in
            let role: String? = Accessibility.attribute(element, kAXRoleAttribute)
            let subrole: String? = Accessibility.attribute(element, kAXSubroleAttribute)
            guard role == kAXWindowRole as String, subrole != "AXSystemDialog" else { return nil }
            let title: String = Accessibility.attribute(element, kAXTitleAttribute) ?? ""
            let minimized: Bool = Accessibility.attribute(element, kAXMinimizedAttribute) ?? false
            var frame = CGRect.zero
            if let p: AXValue = Accessibility.attribute(element, kAXPositionAttribute),
               let s: AXValue = Accessibility.attribute(element, kAXSizeAttribute) {
                AXValueGetValue(p, .cgPoint, &frame.origin)
                AXValueGetValue(s, .cgSize, &frame.size)
            }
            guard frame.width > 80, frame.height > 60 || minimized else { return nil } // skip palettes, tooltips
            return Window(app: app, pid: pid, bundleURL: bundleURL, title: title, frame: frame, minimized: minimized, element: element, aerospaceID: nil, workspace: nil)
        }
    }

    /// Activates the window's app and brings that exact window to the front (un-minimising it).
    @MainActor
    static func focus(_ window: Window) async throws {
        if let id = window.aerospaceID, await runAerospace(["focus", "--window-id", String(id)]) != nil {
            return
        }
        guard let element = window.element else { return }
        if window.minimized {
            AXUIElementSetAttributeValue(element, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
        }
        if let url = window.bundleURL {
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = true
            _ = try await NSWorkspace.shared.openApplication(at: url, configuration: configuration)
        }
        AXUIElementPerformAction(element, kAXRaiseAction as CFString)
        AXUIElementSetAttributeValue(element, kAXMainAttribute as CFString, kCFBooleanTrue)
        AXUIElementSetAttributeValue(element, kAXFocusedAttribute as CFString, kCFBooleanTrue)
    }
}
