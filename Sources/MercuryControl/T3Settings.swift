import SwiftUI
import UserNotifications

@MainActor @Observable
final class T3Connection {
    private let store: any SecretStore
    private let configuration: @Sendable () -> URLSessionConfiguration
    private let open: @MainActor @Sendable (URL) -> Bool
    private let account = "connection"
    private var grant: T3Grant?
    private var task: Task<Void, Never>?
    private(set) var tools: [String] = []
    private(set) var status = ""
    private(set) var disconnecting = false
    var busy: Bool { task != nil }
    var saved: Bool { grant != nil }
    var address = ""
    var options = T3LaunchOptions()
    let voice = T3Voice()
    var canOperate: Bool { grant?.operate == true }
    private(set) var events = false
    private var monitor: Task<Void, Never>?
    var monitoring: Bool { monitor != nil }
    private(set) var monitorStatus = ""

    func connectSession() async throws -> T3Session {
        restore()
        guard let grant, !busy else { throw T3Failure.unavailable }
        let client = T3Client(try T3Discovery(grant.address), configuration: configuration())
        let session = T3Session(client: client, grant: grant)
        do {
            _ = try await session.discover()
            try Task.checkCancellation()
            return session
        } catch {
            session.close()
            throw error
        }
    }

    func notifications(_ enabled: Bool) {
        monitor?.cancel()
        monitor = nil
        monitorStatus = ""
        guard enabled, saved else { return }
        monitor = Task { [weak self] in
            let center = UNUserNotificationCenter.current()
            guard (try? await center.requestAuthorization(options: [.alert])) == true else {
                if !Task.isCancelled {
                    self?.monitorStatus = "Allow notifications in System Settings."
                    self?.monitor = nil
                }
                return
            }
            var progress = T3Progress()
            while !Task.isCancelled {
                do {
                    guard let session = try await self?.connectSession() else { return }
                    defer { session.close() }
                    let directory = try await session.directory()
                    try Task.checkCancellation()
                    if let message = progress.update(directory) {
                        let content = UNMutableNotificationContent()
                        content.title = "T3 Code"
                        content.body = message
                        try Task.checkCancellation()
                        try await center.add(UNNotificationRequest(identifier: "mercury.t3.progress",
                                                                  content: content, trigger: nil))
                    }
                    self?.monitorStatus = "Checking progress every 30 seconds."
                } catch {
                    guard !Task.isCancelled else { return }
                    progress = T3Progress()
                    if error as? T3Error == .expired {
                        self?.monitorStatus = T3Error.expired.rawValue
                        self?.monitor = nil
                        return
                    }
                    self?.monitorStatus = "Connection interrupted. Retrying in 30 seconds."
                }
                try? await Task.sleep(for: .seconds(30))
            }
        }
    }

    init(store: any SecretStore = ModelKeychain(service: "MercuryControl.T3Code"),
         configuration: @escaping @Sendable () -> URLSessionConfiguration = { .ephemeral },
         open: @escaping @MainActor @Sendable (URL) -> Bool = { NSWorkspace.shared.open($0) }) {
        self.configuration = configuration
        self.open = open
        self.store = store
    }

    func restore() {
        guard !busy, grant == nil else { return }
        do {
            guard let value = try store.read(account) else { return }
            let saved = try JSONDecoder().decode(T3Grant.self, from: Data(value.utf8))
            _ = try T3Discovery(saved.address)
            grant = saved
            address = saved.address
            status = saved.expiration > Date() ? "Saved sign-in. Refresh tools to verify access." : T3Error.expired.rawValue
        } catch { status = T3Error.storage.rawValue }
    }

    func cancel() {
        guard !disconnecting else { return }
        task?.cancel()
        task = nil
        status = ""
    }

    func start(checkOnly: Bool = false, upgrade: Bool = false) {
        guard !busy else { return }
        voice.cancel()
        tools = []
        status = upgrade ? "Choose Supervised in your browser." : checkOnly ? "Checking server…" : saved ? "Checking access…" : "Choose Read only in your browser."
        task = Task { [address, grant] in
            defer { if !Task.isCancelled { task = nil } }
            do {
                let server = try T3Discovery(address)
                let client = T3Client(server, configuration: configuration())
                var discovered: T3Session?
                defer { if let discovered { discovered.close() } else { client.close() } }
                let endpoints = try await server.discover(configuration: configuration())
                try Task.checkCancellation()
                if checkOnly {
                    status = "Server advertises read-only sign-in with PKCE."
                    return
                }
                let active: T3Grant
                if let grant, !upgrade { active = grant }
                else { active = try await T3Browser.signIn(client, endpoints: endpoints, operate: upgrade, open: open) }
                do {
                    let session = T3Session(client: client, grant: active)
                    discovered = session
                    let names = try await session.discover()
                    try Task.checkCancellation()
                    if grant == nil || upgrade {
                        let value = String(decoding: try JSONEncoder().encode(active), as: UTF8.self)
                        do { try store.store(value, for: account) }
                        catch { throw T3Error.storage }
                        self.grant = active
                        if let old = grant, old.token != active.token {
                            let cleanup = T3Client(server, configuration: configuration())
                            Task {
                                defer { cleanup.close() }
                                try? await cleanup.revoke(old.token)
                            }
                        }
                    }
                    tools = names
                    events = session.events
                    status = "\(canOperate ? "Operate" : "Read-only") access verified. Server advertised \(names.count) tools."
                } catch {
                    if grant == nil || upgrade {
                        // Cleanup must outlive cancellation of the sign-in task.
                        let cleanup = Task {
                            let cleanupClient = T3Client(server, configuration: configuration())
                            defer { cleanupClient.close() }
                            try await cleanupClient.revoke(active.token)
                        }
                        _ = await cleanup.result
                    }
                    throw error
                }
            } catch {
                guard !Task.isCancelled else { return }
                status = (error as? T3Discovery.Failure)?.rawValue ?? (error as? T3Error)?.rawValue
                    ?? "Couldn’t connect to T3 Code. Check the server and try again."
            }
        }
    }

    func disconnect() {
        guard let grant, !disconnecting else { return }
        voice.cancel()
        notifications(false)
        cancel()
        tools = []
        do { try store.store(nil, for: account) }
        catch { status = T3Error.storage.rawValue; return }
        self.grant = nil
        disconnecting = true
        status = "Revoking access…"
        task = Task {
            defer { task = nil; disconnecting = false }
            do {
                let client = T3Client(try T3Discovery(grant.address), configuration: configuration())
                defer { client.close() }
                try await client.revoke(grant.token)
                status = "Disconnected."
            } catch {
                status = "Removed from Keychain. Revoke access in T3 Code → Sharing & access."
            }
        }
    }
}

struct T3Settings: View {
    @Bindable var connection: T3Connection

    var body: some View {
        Section("T3 Code") {
            Text("Paste the MCP URL from Sharing & access. HTTPS T3 Connect URLs send requests through the relay. Start with Read only.")
            TextField("MCP URL", text: $connection.address, prompt: Text("http://localhost:PORT/mcp"))
                .disabled(connection.saved || connection.busy)
            HStack {
                if connection.busy {
                    if !connection.disconnecting { Button("Cancel") { connection.cancel() } }
                } else if connection.saved {
                    Button("Refresh tools") { connection.start() }
                } else {
                    Button("Check server") { connection.start(checkOnly: true) }
                    Button("Connect read-only") { connection.start() }
                }
                if connection.saved { Button("Disconnect T3 Code") { connection.disconnect() } }
            }.disabled(connection.address.isEmpty)
            if connection.saved {
                Text(connection.canOperate ? "Operations enabled · every write requires voice confirmation" : "Read only")
                if !connection.canOperate {
                    Button("Upgrade to supervised operations…") { connection.start(upgrade: true) }
                        .disabled(connection.busy)
                } else {
                    DisclosureGroup("Launch settings") {
                        TextField("Provider instance", text: $connection.options.provider)
                        TextField("Model", text: $connection.options.model)
                        Text("Leave both blank for the project default.").font(.caption)
                        Toggle("New worktree", isOn: $connection.options.worktree)
                        if connection.options.worktree { TextField("Base branch", text: $connection.options.base) }
                    }
                }
                Toggle("Notify when blocked or completed", isOn: Binding(get: { connection.monitoring },
                    set: { connection.notifications($0) }))
                if !connection.tools.isEmpty {
                    Text(connection.events ? "Events advertised. Alerts use polling." : "Events not advertised. Alerts use polling.")
                        .font(.caption)
                }
                if !connection.monitorStatus.isEmpty { Text(connection.monitorStatus).font(.caption) }
            }
            if !connection.status.isEmpty { Text(connection.status).font(.callout) }
            if !connection.tools.isEmpty {
                DisclosureGroup("Advertised tools") {
                    Text(connection.tools.joined(separator: "\n")).font(.caption.monospaced()).textSelection(.enabled)
                }
            }
        }
        .onAppear { connection.restore() }
    }
}
