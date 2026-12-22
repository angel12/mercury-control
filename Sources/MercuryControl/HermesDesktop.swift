import AVFoundation
import CryptoKit
import Network
import SwiftUI

/// One ephemeral, mutually authenticated connection to the Desktop plugin.
/// Chat IDs stay in Desktop. Reply text is requested only for explicit playback.
@MainActor @Observable
final class HermesDesktop {
    struct Chat: Decodable, Equatable {
        let key: UUID
        let name: String
        var progress: Progress?
    }
    enum Progress: String, Decodable { case running, completed, failed, interrupted, unknown }
    private struct Directory: Decodable {
        let chats: [Chat]
        let machine: String
        let profile: String
        let writes: Bool?
    }
    enum Operation: String, Encodable { case start, send, read, cancel }
    private struct Request: Encodable {
        let kind: Operation
        let id: UUID
        let key: String?
        let text: String?
    }
    private struct Response: Decodable {
        let id: UUID
        let result: String
        let reply: String?
    }

    private var pending: Request?
    var onOutcome: (String, Bool) -> Void = { _, _ in }
    private var deadline: Task<Void, Never>?
    private var playback: Task<Void, Never>?
    private let speech = AVSpeechSynthesizer()
    private var panel: NSPanel?
    var permitted: () -> Bool = { false }
    var onPlayback: (Bool) -> Void = { _ in }
    private let playbackOverride: ((String) -> Void)?

    init(playbackOverride: ((String) -> Void)? = nil) {
        self.playbackOverride = playbackOverride
    }
    var playing: Bool { playback != nil }
    var reviewing: Bool { pending != nil }
    private(set) var writes = false
    private var owner: [String] = []
    var destination: String { owner.joined(separator: " · ") }

    private func clearPending() {
        deadline?.cancel()
        deadline = nil
        pending = nil
    }

    func cancel() {
        if pending != nil {
            clearPending()
            sendRequest(.cancel, nil, nil)
            status = "Cancellation requested. Check Desktop if already approved."
        }
        stopPlayback()
    }

    func stopPlayback() {
        guard playing else { return }
        playback?.cancel()
        playback = nil
        speech.stopSpeaking(at: .immediate)
        panel?.orderOut(nil)
        panel = nil
        onPlayback(false)
    }

    private func play(_ text: String) {
        let window = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 300, height: 100),
                             styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false)
        window.title = "Mercury · Hermes Desktop"
        window.level = .floating
        window.hidesOnDeactivate = false
        window.contentView = NSHostingView(rootView: Button("Stop reading") { [weak self] in self?.stopPlayback() })
        window.center()
        window.orderFrontRegardless()
        panel = window
        playback = Task { [weak self] in
            repeat { try? await Task.sleep(for: .milliseconds(250)) }
            while !Task.isCancelled && self?.speech.isSpeaking == true && self?.permitted() == true
            if !Task.isCancelled { self?.stopPlayback() }
        }
        // The microphone gate reads playing synchronously in this callback.
        onPlayback(true)
        if playing { speech.speak(AVSpeechUtterance(string: text)) }
    }

    @discardableResult
    func sendRequest(_ kind: Operation, _ chat: Chat?, _ text: String?) -> Bool {
        guard paired, pending == nil, !playing,
              kind == .cancel || kind == .read || writes,
              kind == .start || kind == .cancel || chat.map(chats.contains) == true,
              (text?.utf8.count ?? 0) <= 2000 else { return false }
        let request = Request(kind: kind, id: UUID(), key: chat?.key.uuidString.lowercased(), text: text)
        guard let data = try? JSONEncoder().encode(request) else { return false }
        send(String(decoding: data, as: UTF8.self))
        if kind == .cancel { return true }
        pending = Request(kind: kind, id: request.id, key: request.key, text: nil)
        deadline = Task { [weak self] in
            try? await Task.sleep(for: .seconds(kind == .read ? 8 : 50))
            guard !Task.isCancelled, let self, pending?.id == request.id else { return }
            cancel()
            status = "No response. Check Hermes before trying again."
            onOutcome(status, false)
        }
        return true
    }

    private func outcome(_ response: Response) {
        guard let request = pending, request.id == response.id else { return }
        var succeeded = false
        defer { if permitted() && !playing { onOutcome(status, succeeded) } }
        if response.result == "review" {
            succeeded = true
            status = "Review in Hermes Desktop within 45 seconds."
            return
        }
        clearPending()
        switch response.result {
        case "reply":
            guard request.kind == .read, permitted(), let text = response.reply, !text.isEmpty,
                  chats.contains(where: { $0.key.uuidString.lowercased() == request.key && $0.progress == .completed }) else {
                status = "Reply unavailable. Check the current turn in Hermes."
                return
            }
            if let playbackOverride { playbackOverride(text) } else { play(text) }
            succeeded = true
            status = "Paired"
        case "submitted":
            succeeded = true
            status = "Dispatched to Desktop. Delivery unconfirmed. Check the chat and queue."
        case "blocked": status = "Not sent. Check focus, draft, permissions and live turn state."
        case "expired", "cancelled": status = "Review ended without sending."
        case "unavailable": status = "No live reply available since sharing."
        default: status = "Delivery uncertain. Check Desktop before repeating."
        }
    }


    private var listener: NWListener?
    private var socket: NWConnection?
    private var timeout: Task<Void, Never>?
    private var expected: Data?
    private var secret = ""
    private(set) var code = ""
    private(set) var paired = false
    private(set) var changed: ContinuousClock.Instant?
    private(set) var chats: [Chat] = []
    private(set) var status = "Disconnected"
    var active: Bool { listener != nil || socket != nil }

    func disconnect(_ message: String = "Disconnected") {
        let uncertain = pending?.kind == .start || pending?.kind == .send
        clearPending()
        writes = false
        owner = []
        stopPlayback()
        timeout?.cancel()
        listener?.cancel()
        socket?.cancel()
        listener = nil
        socket = nil
        expected = nil
        secret = ""
        code = ""
        paired = false
        chats = []
        changed = nil
        status = uncertain ? "Disconnected during a request. Verify delivery in Hermes before repeating." : message
    }

    func start() {
        disconnect()
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let options = NWProtocolWebSocket.Options()
        options.maximumMessageSize = 65536
        parameters.defaultProtocolStack.applicationProtocols.insert(options, at: 0)
        guard let server = try? NWListener(using: parameters) else {
            status = "Could not start local pairing."
            return
        }
        listener = server
        status = "Starting pairing…"
        secret = UUID().uuidString.replacingOccurrences(of: "-", with: "")
        server.stateUpdateHandler = { [weak self, weak server] state in
            Task { @MainActor in
                guard let self, let server, self.listener === server else { return }
                switch state {
                case .ready:
                    guard let port = server.port else { return self.disconnect() }
                    self.code = String(port.rawValue) + "-" + self.secret
                    self.status = "Enter this code in Hermes Desktop within two minutes."
                case .failed: self.disconnect("Local pairing failed.")
                default: break
                }
            }
        }
        server.newConnectionHandler = { [weak self, weak server] connection in
            Task { @MainActor in
                guard let self, let server, self.listener === server, self.socket == nil else {
                    connection.cancel()
                    return
                }
                self.socket = connection
                connection.start(queue: .main)
                self.receive(connection)
                try? await Task.sleep(for: .seconds(10))
                if self.socket === connection && !self.paired { self.dropCandidate() }
            }
        }
        server.start(queue: .main)
        timeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(120))
            if !Task.isCancelled { self?.disconnect("Pairing expired.") }
        }
    }

    private func dropCandidate() {
        expected = nil
        socket?.cancel()
        socket = nil
    }

    private func receive(_ connection: NWConnection) {
        connection.receiveMessage { [weak self] data, _, _, error in
            Task { @MainActor in
                guard let self, self.socket === connection else { return }
                guard error == nil, let data, data.count <= 65536,
                      let text = String(data: data, encoding: .utf8), self.accept(text) else {
                    if self.paired { self.disconnect("Connection ended. Pair again.") }
                    else { self.dropCandidate() }
                    return
                }
                self.receive(connection)
            }
        }
    }

    private func send(_ text: String) {
        guard let connection = socket else { return }
        let frame = NWProtocolWebSocket.Metadata(opcode: .text)
        let context = NWConnection.ContentContext(identifier: "mercury", metadata: [frame])
        connection.send(content: Data(text.utf8), contentContext: context, isComplete: true,
                        completion: .contentProcessed { [weak self] error in
            guard error != nil else { return }
            Task { @MainActor in
                guard let self, self.socket === connection else { return }
                if self.paired { self.disconnect("Delivery uncertain. Check Hermes.") }
                else { self.dropCandidate() }
            }
        })
    }

    private func accept(_ text: String) -> Bool {
        if paired {
            if let response = try? JSONDecoder().decode(Response.self, from: Data(text.utf8)) {
                outcome(response)
                return true
            }
            guard let directory = try? JSONDecoder().decode(Directory.self, from: Data(text.utf8)),
                  directory.chats.count <= 20,
                  Set(directory.chats.map(\.key)).count == directory.chats.count,
                  directory.chats.allSatisfy({ $0.name.wholeMatch(of: /[a-zA-Z0-9][a-zA-Z0-9 ]{0,39}/) != nil })
            else { return false }
            let source = [directory.machine, directory.profile]
            guard source.allSatisfy({ !$0.isEmpty && $0.count <= 256 }),
                  owner.isEmpty || owner == source else { return false }
            if owner.isEmpty { changed = .now }
            owner = source
            if chats.map(\.key) != directory.chats.map(\.key) || writes != (directory.writes == true) {
                cancel()
                changed = .now
            }
            if chats != directory.chats { changed = .now }
            writes = directory.writes == true
            chats = directory.chats
        } else if let expected {
            guard let signature = Data(base64Encoded: text),
                  HMAC<SHA256>.isValidAuthenticationCode(signature, authenticating: expected,
                                                          using: SymmetricKey(data: Data(secret.utf8))) else { return false }
            timeout?.cancel()
            listener?.cancel()
            listener = nil
            self.expected = nil
            secret = ""
            code = ""
            paired = true
            status = "Paired · shared chats only"
            send("paired")
        } else {
            guard UUID(uuidString: text) != nil else { return false }
            let nonce = UUID().uuidString
            let challenge = text + ":" + nonce
            expected = Data(("hermes:" + challenge).utf8)
            let signature = HMAC<SHA256>.authenticationCode(for: Data(("mercury:" + challenge).utf8),
                                                             using: SymmetricKey(data: Data(secret.utf8)))
            send(nonce + ":" + Data(signature).base64EncodedString())
        }
        return true
    }

    @discardableResult
    func open(_ chat: Chat) -> Bool {
        guard paired, !reviewing, chats.contains(chat) else { return false }
        send(chat.key.uuidString.lowercased())
        return true
    }
}

struct HermesSettings: View {
    let connection: HermesDesktop
    @State private var installStatus = ""

    private func install() {
        let files = FileManager.default
        let home = files.homeDirectoryForCurrentUser.appending(path: ".hermes")
        let plugins = home.appending(path: "desktop-plugins")
        guard let source = Bundle.main.resourceURL?.appending(path: "HermesDesktop"),
              files.fileExists(atPath: source.appending(path: "plugin.js").path),
              files.fileExists(atPath: home.path) else {
            installStatus = "Use the bundled Mercury app and a default Hermes installation, or install manually."
            return
        }
        do {
            try files.createDirectory(at: plugins, withIntermediateDirectories: true)
            // Copy the directory as a unit. Never replace an existing plugin.
            try files.copyItem(at: source, to: plugins.appending(path: "mercury"))
            installStatus = "Installed. Find Mercury beside the Hermes chat input."
        } catch {
            installStatus = "Could not install. Check permissions or an existing mercury folder."
        }
    }

    var body: some View {
        Section("Hermes Desktop") {
            Text("Pair in the active Hermes Desktop window. Live status and aliases are shared. Reading a reply brings its text to Mercury. Reviewed sends may use a network provider.")
            if !connection.active {
                Button("Install plugin in ~/.hermes/desktop-plugins") { install() }
                if !installStatus.isEmpty { Text(installStatus) }
            }
            Text(connection.status).font(.headline)
            if !connection.code.isEmpty {
                Text(connection.code).monospaced().textSelection(.enabled).privacySensitive()
            }
            if connection.active {
                Button("Disconnect Hermes") { connection.disconnect() }
            } else {
                Button("Pair with Hermes Desktop") { connection.start() }
            }
            if connection.paired {
                Text(verbatim: connection.destination)
                Text(connection.writes ? "Reviewed sends enabled · confirm in Desktop" : "Read only")
                if connection.reviewing { Button("Cancel request") { connection.cancel() } }
                if connection.playing { Button("Stop reading") { connection.stopPlayback() } }
            }
            ForEach(connection.chats, id: \.key) { chat in
                Button("Focus " + chat.name + " · " + (chat.progress ?? .unknown).rawValue) { connection.open(chat) }
                    .disabled(connection.reviewing)
            }
        }
    }
}
