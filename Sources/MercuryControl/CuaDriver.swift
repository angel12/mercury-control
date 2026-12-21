import AppKit
import MercuryCore
import Security

/// A closed set of local actions. Only type_text receives the requested insertion.
struct CuaDriver: Sendable {
    static let preference = "useCuaScrolling"
    static let clicks = "useCuaClicks"
    static let focus = "useCuaFocus"
    static let typing = "useCuaTyping"
    enum Failure: String, LocalizedError {
        case unavailable = "Install and start the signed Cua Driver app or disable the selected Cua action."
        case stale = "Cua Driver could not verify the original target."
        case cancelled = "Cancelled before Cua input was sent."
        case expired = "Cua target expired. Another client may have refreshed this window."
        case refused = "Cua Driver refused background input for this control."
        case tooLong = "Text is too long for one Cua insertion. Use a shorter phrase."
        case uncertain = "Cua delivery unknown. Check the window before trying again."
        var errorDescription: String? { rawValue }
    }

    struct Window: Equatable, Sendable {
        let pid: pid_t
        let id: CGWindowID
        let frame: CGRect
    }

    enum Tool: String { case read = "get_window_state", scroll, click, type = "type_text", focus = "bring_to_front", end = "end_session" }
    typealias Validation = @Sendable () async -> Bool
    typealias Call = @Sendable (Tool, Data, Validation?) async throws -> Data
    var call: Call = CuaClient.call

    private struct Snapshot: Decodable {
        struct Element: Decodable {
            struct Frame: Decodable {
                let x, y, w, h: CGFloat
                var rect: CGRect { CGRect(x: x, y: y, width: w, height: h) }
            }
            let role: String
            let label, subrole: String?
            let enabled: Bool?
            let actions: [String]?
            let element_token: String?
            let frame: Frame?
        }
        let pid: pid_t
        let window_id: CGWindowID
        let snapshot_id: String
        let elements: [Element]
        let degraded_reason: String?
        let truncated: Bool?
        let returned_element_count, total_element_count, filtered_element_count: Int?

        func exact(_ target: Window, role: String, frame: CGRect, label: String?) throws -> String {
            // Filtered reads omit ancestors on 0.44. Bind the snapshot to the
            // native window and independently recheck its bounds before dispatch.
            guard pid == target.pid, window_id == target.id, degraded_reason == nil,
                  !snapshot_id.isEmpty else { throw Failure.stale }
            if let root = elements.first(where: { $0.role == "AXWindow" }) {
                guard root.frame?.rect == target.frame else { throw Failure.stale }
            }
            let matches = elements.filter { $0.role == role && $0.frame?.rect == frame }
            // 0.44 reports elements_complete=false even for an untruncated
            // elements-only response. Require the advertised counts to agree.
            guard target.frame.intersects(frame), truncated == false,
                  returned_element_count == elements.count,
                  (filtered_element_count ?? total_element_count) == elements.count,
                  matches.count == 1, let match = matches.first,
                  match.enabled != false, match.subrole != "AXSecureTextField",
                  let token = match.element_token, token.hasPrefix(snapshot_id + ":"),
                  elements.filter({ $0.element_token == token }).count == 1 else { throw Failure.stale }
            if let label {
                guard !label.isEmpty, match.label == label, match.actions?.contains("AXPress") == true
                else { throw Failure.stale }
            } else {
                guard ["AXTextArea", "AXTextField", "AXSearchField", "AXComboBox"].contains(role)
                else { throw Failure.stale }
            }
            return token
        }

        func token(for target: Window, near point: CGPoint?) throws -> String {
            guard pid == target.pid, window_id == target.id, degraded_reason == nil,
                  let root = elements.first, root.role == "AXWindow",
                  let frame = root.frame?.rect, frame == target.frame,
                  let first = root.element_token, first.hasPrefix(snapshot_id + ":")
            else { throw Failure.stale }
            guard let point else { return first }
            guard frame.contains(point) else { throw Failure.stale }
            // Driver wheel events land at the element's center. Avoid offscreen
            // centers (e.g. long text views extending past their viewport).
            let hits = elements.compactMap { element -> (String, CGFloat)? in
                guard let bounds = element.frame?.rect, bounds.contains(point),
                      frame.contains(CGPoint(x: bounds.midX, y: bounds.midY)),
                      let token = element.element_token, token.hasPrefix(snapshot_id + ":") else { return nil }
                return (token, hypot(bounds.midX - point.x, bounds.midY - point.y))
            }
            return hits.min { $0.1 < $1.1 }?.0 ?? first
        }
    }

    private struct Reply: Decodable {
        struct Delivery: Decodable { let mode: String }
        let delivery: Delivery
        let effect: String
    }

    private struct FocusReply: Decodable {
        struct Effect: Decodable { let verified: Bool }
        let status: String
        let activated: Bool
        let pid: pid_t
        let window_id: CGWindowID
        let exact_window_effect: Effect
    }

    /// Retry observations only. A changed destination must abort immediately.
    static func observe(_ check: @Sendable () async throws -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(500))
        repeat {
            try Task.checkCancellation()
            if try await check() { return }
            try await Task.sleep(for: .milliseconds(40))
        } while ContinuousClock.now < deadline
        throw Failure.uncertain
    }

    func scroll(_ direction: ScrollDirection, amount: ScrollAmount, window: Window, point: CGPoint?,
                current: @escaping Validation) async throws -> String {
        try await perform(.scroll(direction, amount, point), window: window, current: current)
    }

    enum Action: Sendable {
        case scroll(ScrollDirection, ScrollAmount, CGPoint?)
        case click(String, CGRect, String)
        case type(String, CGRect, String)
        case focus(verify: Validation)
    }

    func perform(_ action: Action, window: Window, current: @escaping Validation) async throws -> String {
        try await ActionExecutor.checkInput()
        let session = "mercury-" + UUID().uuidString.lowercased()
        let close = try JSONEncoder().encode(["session": session])
        do {
            let result = try await deliver(action, window, session, current)
            _ = await Task.detached { [call] in try? await call(.end, close, nil) }.value
            return result
        } catch {
            // Session cleanup must also run after cancellation.
            _ = await Task.detached { [call] in try? await call(.end, close, nil) }.value
            throw error
        }
    }

    private func deliver(_ request: Action, _ window: Window, _ session: String,
                         _ current: @escaping Validation) async throws -> String {
        let base: [String: Any] = ["pid": window.pid, "window_id": window.id, "session": session]
        var read = base
        read["include_screenshot"] = false
        read["tree_format"] = "elements"
        switch request {
        case .scroll(_, _, nil), .focus:
            read["max_depth"] = 1
            read["max_elements"] = 16
        case .scroll:
            read["max_depth"] = 10
            read["max_elements"] = 160
        case let .click(role, _, _), let .type(role, _, _):
            // A role query omits unrelated controls without putting the
            // spoken phrase or a field value in the read request.
            read["query"] = role
            read["max_depth"] = 24
            read["max_elements"] = 1000
        }
        try await ActionExecutor.checkInput()
        let bytes = try await call(.read, JSONSerialization.data(withJSONObject: read), nil)
        guard let state = try? JSONDecoder().decode(Snapshot.self, from: bytes) else { throw Failure.stale }
        var action = base
        let tool: Tool
        switch request {
        case .focus:
            _ = try state.token(for: window, near: nil)
            tool = .focus
        case let .click(role, frame, label):
            action["element_token"] = try state.exact(window, role: role, frame: frame, label: label)
            tool = .click
        case let .type(role, frame, text):
            action["element_token"] = try state.exact(window, role: role, frame: frame, label: nil)
            action["text"] = text
            tool = .type
        case let .scroll(direction, amount, point):
            tool = .scroll
            action["element_token"] = try state.token(for: window, near: point)
            action["direction"] = String(describing: direction)
            let notches: Int = switch amount {
            case .little: 3
            case .normal: 9
            case .lot: 24
            case .page: min(50, max(1, Int(window.frame.height * 0.85 / 50)))
            }
            action["amount"] = notches
        }
        if tool != .focus {
            action["delivery_mode"] = "background"
            action["post_action_wait"] = "none"
        }
        let payload = try JSONSerialization.data(withJSONObject: action)
        guard payload.count <= 4096 else { throw Failure.tooLong }
        guard await current() else { throw Failure.stale }
        try await ActionExecutor.checkInput()
        // A timeout or malformed reply can happen after delivery. Never retry.
        let data: Data
        do { data = try await call(tool, payload, current) }
        catch Failure.cancelled { throw CancellationError() }
        catch let error as Failure where [.stale, .expired, .refused].contains(error) { throw error }
        catch ActionExecutor.Failure.interrupted { throw ActionExecutor.Failure.interrupted }
        catch { throw Failure.uncertain }
        // The caller checks both frontmost PID and the actual focused window.
        if case let .focus(verify) = request {
            guard let reply = try? JSONDecoder().decode(FocusReply.self, from: data),
                  reply.pid == window.pid, reply.window_id == window.id, reply.status == "activated",
                  reply.activated, reply.exact_window_effect.verified else { throw Failure.uncertain }
            try await Self.observe(verify)
            return "Focused window"
        }
        guard let reply = try? JSONDecoder().decode(Reply.self, from: data),
              reply.delivery.mode == "background" else { throw Failure.uncertain }
        let verified = ["verified", "confirmed"].contains(reply.effect)
        guard verified || reply.effect == "unverifiable" else { throw Failure.uncertain }
        switch request {
        case let .scroll(direction, _, _):
            return verified ? "Scrolled \(direction)" : "Sent scroll \(direction) — movement unverified"
        case let .click(_, _, label):
            return verified ? "Pressed “\(label)”" : "Sent click to “\(label)” — effect unverified"
        case .type, .focus: return ""
        }
    }
}

/// Follow the AeroSpace CLI's suspended-launch pattern. Check the actual
/// mapped executable before allowing it to connect to the user's daemon.
enum CuaClient {
    static func response(_ output: Data, status: Int32) throws -> Data {
        guard status != 0 else { return output }
        struct Refusal: Decodable { let code: String }
        // Only a clean tool-error exit plus a known pre-delivery refusal
        // proves nothing was sent. Never surface raw server text.
        guard status == 1 << 8, let error = try? JSONDecoder().decode(Refusal.self, from: output)
        else { throw CuaDriver.Failure.unavailable }
        switch error.code {
        case "window_id_not_found", "window_owner_pid_mismatch", "element_token_scope_mismatch":
            throw CuaDriver.Failure.stale
        case "stale_element_token", "stale_snapshot":
            throw CuaDriver.Failure.expired
        case "background_unavailable", "select_menu_would_raise_window", "background_delivery_refused":
            throw CuaDriver.Failure.refused
        default: throw CuaDriver.Failure.unavailable
        }
    }

    static func call(_ tool: CuaDriver.Tool, _ data: Data, _ validate: CuaDriver.Validation?) async throws -> Data {
        let pipe = Pipe()
        // Keep dictation out of argv. Bound writes to fit an empty macOS pipe
        // while the signed client is suspended.
        let input = Pipe()
        let args = ["call", tool.rawValue]
        guard let pid = spawnSuspended(args, input: input.fileHandleForReading.fileDescriptor, output: pipe.fileHandleForWriting.fileDescriptor) else {
            throw CuaDriver.Failure.unavailable
        }
        try? pipe.fileHandleForWriting.close()
        var reaped = false
        defer { if !reaped { killAndWait(pid) } }
        guard trusted(pid) else { throw CuaDriver.Failure.unavailable }
        try input.fileHandleForReading.close()
        guard data.count <= 4096, fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else {
            throw CuaDriver.Failure.unavailable
        }
        try input.fileHandleForWriting.write(contentsOf: data)
        try input.fileHandleForWriting.close()
        // Recheck after signature verification, while the child is still suspended.
        if let validate, !(await validate()) { throw CuaDriver.Failure.stale }
        if tool != .end {
            do {
                try await ActionExecutor.checkInput()
                try Task.checkCancellation()
            } catch is CancellationError {
                // After SIGCONT the same cancellation is an uncertain delivery.
                throw CuaDriver.Failure.cancelled
            }
        }
        guard tool == .end || ActionExecutor.current(ActionExecutor.approvalDeadline) else { throw CuaDriver.Failure.expired }
        guard kill(pid, SIGCONT) == 0 else { throw CuaDriver.Failure.unavailable }
        return try await collect(pid: pid, handle: pipe.fileHandleForReading, reaped: &reaped,
                                 timeout: .seconds(tool == .end ? 1 : tool == .read ? 6 : 3))
    }

    static func collect(pid: pid_t, handle: FileHandle, reaped: inout Bool, timeout: Duration) async throws -> Data {
        defer { try? handle.close() }
        let fd = handle.fileDescriptor
        guard fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { throw CuaDriver.Failure.unavailable }
        let deadline = ContinuousClock.now.advanced(by: timeout)
        var output = Data()
        var buffer = [UInt8](repeating: 0, count: 16384)
        var status: Int32 = 0
        while ContinuousClock.now < deadline {
            try Task.checkCancellation()
            let count = read(fd, &buffer, buffer.count)
            if count > 0 {
                guard output.count + count <= 2_097_152 else { throw CuaDriver.Failure.unavailable }
                output.append(contentsOf: buffer.prefix(count))
                continue
            }
            if count < 0 {
                if errno == EINTR { continue }
                guard errno == EAGAIN else { throw CuaDriver.Failure.unavailable }
            }
            // A daemon may inherit stdout. Once the direct child exits,
            // drain any bytes written between read and waitpid, then finish
            // even if a descendant still holds the pipe open.
            if reaped { return try response(output, status: status) }
            let result = waitpid(pid, &status, WNOHANG)
            if result == pid {
                reaped = true
                continue
            }
            if result < 0 && errno != EINTR {
                reaped = true
                throw CuaDriver.Failure.unavailable
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        throw CuaDriver.Failure.unavailable
    }

    private static func killAndWait(_ pid: pid_t) {
        kill(pid, SIGKILL)
        while waitpid(pid, nil, 0) < 0 && errno == EINTR {}
    }

    private static func spawnSuspended(_ arguments: [String], input: Int32, output: Int32) -> pid_t? {
        var attributes: posix_spawnattr_t?
        var actions: posix_spawn_file_actions_t?
        guard posix_spawnattr_init(&attributes) == 0 else { return nil }
        defer { posix_spawnattr_destroy(&attributes) }
        guard posix_spawn_file_actions_init(&actions) == 0 else { return nil }
        defer { posix_spawn_file_actions_destroy(&actions) }
        guard posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_START_SUSPENDED | POSIX_SPAWN_CLOEXEC_DEFAULT)) == 0,
              posix_spawn_file_actions_adddup2(&actions, output, STDOUT_FILENO) == 0,
              posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0) == 0,
              posix_spawn_file_actions_adddup2(&actions, input, STDIN_FILENO) == 0 else { return nil }
        let path = "/Applications/CuaDriver.app/Contents/MacOS/cua-driver"
        let argv = ([path] + arguments).map { strdup($0) } + [nil]
        let env = ProcessInfo.processInfo.environment.filter { ["HOME", "USER", "TMPDIR", "LANG"].contains($0.key) }
            .map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { argv.forEach { free($0) }; env.forEach { free($0) } }
        var pid: pid_t = 0
        return posix_spawn(&pid, path, &actions, &attributes, argv, env) == 0 ? pid : nil
    }

    private static func trusted(_ pid: pid_t) -> Bool {
        let rule = #"identifier "com.trycua.driver" and anchor apple generic and certificate leaf[subject.OU] = "YCK386LBJ7""#
        var requirement: SecRequirement?
        var code: SecCode?
        guard SecRequirementCreateWithString(rule as CFString, [], &requirement) == errSecSuccess,
              let requirement, SecCodeCopyGuestWithAttributes(nil, [kSecGuestAttributePid: pid] as CFDictionary, [], &code) == errSecSuccess,
              let code else { return false }
        return SecCodeCheckValidity(code, [], requirement) == errSecSuccess
    }
}
