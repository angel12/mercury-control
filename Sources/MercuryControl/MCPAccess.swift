import AppKit
import MercuryMCPKit
import SwiftUI

@MainActor @Observable
final class MCPAccess {
    struct Approval {
        let id: UUID
        let deadline: ContinuousClock.Instant
    }

    private(set) var status = "Disconnected"
    private(set) var active = false
    private(set) var approval: Approval?
    private var grant: (at: ContinuousClock.Instant, queued: Bool)?
    var connected: Bool { grant != nil }
    fileprivate let now: @MainActor () -> ContinuousClock.Instant
    private let connect: @Sendable (String) throws -> MCPChannel

    // Fixtures supply a synthetic keyboard and voice engine. Pairing, command
    // grants, throttling, socket checks and receipts stay on the real worker.
    typealias KeyRequest = @MainActor (AppModel, MCPKey, UUID, @escaping @MainActor () -> Bool) async -> MCPReply
    private let requestKey: KeyRequest
    typealias VoiceState = @MainActor (AppModel) -> (engine: AppModel.EngineState, microphoneFailure: String?)
    private let voiceState: VoiceState

    init(now: @escaping @MainActor () -> ContinuousClock.Instant = { .now },
         connect: @escaping @Sendable (String) throws -> MCPChannel = MCPChannel.connect,
         voiceState: @escaping VoiceState = { ($0.engineState, $0.microphoneFailure) },
         requestKey: @escaping KeyRequest = { model, key, session, current in
             return await model.requestMCP(key, owner: session, current: current)
         }) {
        self.voiceState = voiceState
        self.requestKey = requestKey
        self.now = now
        self.connect = connect
    }

    private(set) var launcher: String?
    private(set) var lastRead: Date?
    private(set) var commands = false
    private weak var pairedModel: AppModel?
    private var receiving = false
    private var channel: MCPChannel?
    private var worker: Task<Void, Never>?
    private var generation = UUID()

    func disconnect() {
        pairedModel?.disconnectMCP(owner: generation)
        pairedModel = nil
        commands = false
        receiving = false
        generation = UUID()
        worker?.cancel()
        worker = nil
        channel?.disconnect()
        channel = nil
        launcher = nil
        lastRead = nil
        active = false
        grant = nil
        approval = nil
        status = "Disconnected"
    }

    private func expireApproval() {
        disconnect()
        status = "Approval expired. Request a new pairing code."
    }

    // A button from an earlier Settings render must not authorize a new bridge.
    func approve(_ id: UUID, commands: Bool = false) {
        guard let approval, approval.id == id, generation == id, let channel else { return }
        guard pairedModel?.desktopSession.available == true else {
            disconnect()
            status = "Unlock this Mac before pairing."
            return
        }
        guard let queued = try? channel.hasQueuedInput() else {
            disconnect()
            status = "Client disconnected before approval. Request a new code."
            return
        }
        let instant = now()
        guard instant < approval.deadline else { expireApproval(); return }
        self.approval = nil
        self.commands = commands
        grant = (instant, queued)
        status = commands ? "Observation and confirmed key requests allowed." : "Read-only access allowed. Retry observe in the client."
    }

    // The launcher is a hint only. It can be a wrapper or exit after launching.
    private func launcherHint(_ socket: MCPChannel) -> String {
        var pid: pid_t = 0
        var size = socklen_t(MemoryLayout<pid_t>.size)
        var info = proc_bsdinfo()
        let length = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard getsockopt(socket.fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &size) == 0,
              proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, length) == length,
              info.pbi_ppid > 1 else { return "Unknown launcher" }
        let parent = pid_t(info.pbi_ppid)
        let name = NSRunningApplication(processIdentifier: parent)?.localizedName ?? "Process"
        return "\(name) (PID \(parent))"
    }

    func pair(_ code: String, model: AppModel) {
        guard !active else { return }
        guard model.desktopSession.available else { status = "Unlock this Mac before pairing."; return }
        active = true
        status = "Verifying the local bridge…"
        let session = UUID()
        generation = session
        pairedModel = model
        worker = Task { [weak model] in
            do {
                let socket = try await Task.detached { [connect] in try connect(code) }.value
                guard generation == session else { socket.disconnect(); return }
                channel = socket
                launcher = launcherHint(socket)
                status = "Bridge verified. Check the launcher before allowing access."
                let deadline = now() + .seconds(60)
                approval = Approval(id: session, deadline: deadline)
                var buffer = Data()
                while !connected {
                    guard generation == session else { return }
                    guard now() < deadline else { expireApproval(); return }
                    if try socket.request(buffer: &buffer) != nil {
                        try await socket.writeReply(.awaitingApproval)
                    }
                    try await Task.sleep(for: .milliseconds(100))
                }
                guard generation == session, let grant, grant.at < deadline else { return }
                let approvedAt = grant.at
                let hardEnd = approvedAt + .seconds(3600)
                var nextPrompt = approvedAt
                var expiry = approvedAt + .seconds(900)
                // A request started before consent stays unapproved even if its
                // final bytes arrive after the user clicks Allow.
                var beforeApproval = grant.queued || !buffer.isEmpty
                while generation == session, now() < min(expiry, hardEnd) {
                    let incoming = try socket.request(buffer: &buffer)
                    receiving = !buffer.isEmpty
                    guard let request = incoming else {
                        try await Task.sleep(for: .milliseconds(100))
                        continue
                    }
                    guard let model, model.desktopSession.available else { break }
                    if beforeApproval {
                        beforeApproval = false
                        try await socket.writeReply(.beforeApproval, until: hardEnd, now: { self.now() })
                        continue
                    }
                    expiry = now() + .seconds(900)
                    let reply: MCPReply
                    switch request {
                    case .observe:
                        reply = await model.observeForMCP()
                    case .execute(let key):
                        let voice = voiceState(model)
                        if !commands { reply = .denied }
                        else if model.status.isMuted || voice.engine != .ready || voice.microphoneFailure != nil {
                            reply = .voiceOff
                        } else if now() < nextPrompt { reply = .cooldown }
                        else {
                            reply = await requestKey(model, key, session, { [weak self = self, desktop = model.desktopSession] in
                                guard let self else { return false }
                                return self.generation == session && self.commands && self.connected && !self.receiving &&
                                    self.now() < hardEnd && desktop.available && socket.quiet
                            })
                            if case .accepted = reply { nextPrompt = now() + .seconds(15) }
                        }
                    case .status(let id):
                        if !commands { reply = .denied }
                        else if let state = model.mcpStatus(owner: session, id: id) { reply = .status(id, state) }
                        else { reply = .noRequest }
                    case .stop(let id):
                        reply = commands ? model.stopMCP(owner: session, id: id) : .denied
                    }
                    guard generation == session, !Task.isCancelled else { return }
                    guard now() < hardEnd, model.desktopSession.available else { break }
                    try await socket.writeReply(reply, until: hardEnd, now: { self.now() })
                    guard generation == session else { return }
                    if case .observation = reply { lastRead = Date() }
                }
                if generation == session {
                    disconnect()
                    status = "Session ended. Request a new code to reconnect."
                }
            } catch {
                guard generation == session else { return }
                let verified = launcher != nil
                let wasConnected = connected
                disconnect()
                if case MCPChannel.Failure.timeout = error { status = "Session expired. Request a new code to reconnect." }
                else if wasConnected { status = "Client disconnected. Request a new code to reconnect." }
                else if verified { status = "Client disconnected before approval. Request a new code." }
                else if case MCPChannel.Failure.untrusted = error { status = "Could not verify the signed bridge." }
                else { status = "Pairing failed. Check the code and retry observe for a fresh code." }
            }
        }
    }
}

struct MCPSettings: View {
    let model: AppModel
    @State private var code = ""
    private var bridge: URL { Bundle.main.bundleURL.appending(path: "Contents/Helpers/MercuryMCP") }
    private var normalized: String { code.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() }

    var body: some View {
        Form {
            T3Settings(connection: model.t3)
            HermesSettings(connection: model.hermes)
            Section("MCP access") {
                Text("A paired client can repeatedly read control roles and labels in the front window, including after you switch apps. Labels can reveal private information and the client may forward them. Only pair a client you trust.")
                Text("Mercury excludes text fields, secure subtrees and known password managers. It sends no field values, screenshots, audio or transcripts. Each key requires spoken approval. Clients with command access can check the outcomes of their last 16 requests, including declines. Always-on approvals must include “Mercury”. Nearby voices or audio played through speakers can approve a request. Tab can move focus or insert text.").font(.callout)
                Text(model.mcp.status).font(.headline)
                if let launcher = model.mcp.launcher {
                    Text("Reported launcher: \(launcher). This may be a wrapper. Mercury verifies only the bridge.").font(.caption)
                    if let approval = model.mcp.approval {
                        TimelineView(.periodic(from: .now, by: 1)) { _ in
                            let remaining = model.mcp.now().duration(to: approval.deadline).components
                            let seconds = max(0, remaining.seconds + (remaining.attoseconds > 0 ? 1 : 0))
                            Text("Approval expires in \(seconds)s").monospacedDigit()
                        }
                        Button("Allow observation for this session") { model.mcp.approve(approval.id) }
                        Button("Allow observation and requests for Tab or Escape") { model.mcp.approve(approval.id, commands: true) }
                    }
                }
                if let lastRead = model.mcp.lastRead {
                    Text("Last observation: \(lastRead, style: .time)")
                }
                if model.mcp.active {
                    Button(model.mcp.connected ? "Disconnect client" : "Cancel pairing") { model.mcp.disconnect() }
                } else {
                    TextField("12-character pairing code", text: $code)
                    Button("Verify bridge") {
                        model.mcp.pair(normalized, model: model)
                        code = ""
                    }.disabled(normalized.utf8.count != 12)
                }
                Text("Access ends on disconnect, quitting Mercury, after 15 minutes of inactivity or after one hour total. Muting speech does not disconnect MCP.").font(.caption)
            }
            Section("Connect a client") {
                Text("Configure your MCP client to launch this executable over stdio. Call observe to get a pairing code, then enter it above within two minutes. No command-line arguments are needed.")
                Text(bridge.path).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                Button("Copy executable path") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(bridge.path, forType: .string)
                }
                Text("Requires the signed app and its matching bridge. Ad-hoc development builds cannot pair.").font(.caption)
            }
        }
        .formStyle(.grouped)
    }
}
