import Darwin
import Foundation
import MercuryCore
import Observation

/// Runs the optional Cua S1 tie-breaker (helpers/s1/server.py, installed by
/// scripts/install-s1.sh) as a child process and talks to it over inherited pipes.
@MainActor
@Observable
final class S1Service: TargetScorer {
    enum State: Equatable {
        case notInstalled
        case disabled
        case starting
        case ready
        case failed(String)
    }

    private(set) var state: State = .notInstalled

    enum Mode: String, CaseIterable {
        /// Never asked.
        case off
        /// Asked in the background after acting on the matcher's pick; disagreements are logged.
        /// Costs nothing per command, and builds the evidence for whether S1 is worth its latency.
        case shadow
        /// Asked before acting on ambiguous commands (+~0.3 s on an M4 Max with MLX, ~1.3 s on
        /// the PyTorch fallback).
        case decide
    }

    private let defaults: UserDefaults
    private let root: URL
    private let logURL: URL
    private let disabledByFlag: Bool

    init(defaults: UserDefaults = .standard, root: URL = S1Service.defaultRoot,
         logURL: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/MercuryControl-s1.log"),
         disabledByFlag: Bool = CommandLine.arguments.contains("--no-s1")) {
        self.defaults = defaults
        self.root = root
        self.logURL = logURL
        self.disabledByFlag = disabledByFlag
        mode = Mode(rawValue: defaults.string(forKey: "s1Mode") ?? "") ?? .shadow
    }

    @ObservationIgnored private(set) var targetAccess = InputInterlock()
    var mode: Mode {
        didSet {
            defaults.set(mode.rawValue, forKey: "s1Mode")
            if mode != oldValue {
                targetAccess.interrupt()
                targetAccess = InputInterlock()
                start()
            }
        }
    }
    private(set) var process: Process?
    private var input: FileHandle?
    private let writer = DispatchQueue(label: "com.mercurycontrol.s1.requests")
    private var pending: [UUID: CheckedContinuation<Reply, Error>] = [:]
    private let log = Log("s1")

    static let defaultRoot = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/MercuryControl/s1")

    private var python: URL { root.appendingPathComponent("venv/bin/python") }
    private var server: URL { root.appendingPathComponent("server.py") }
    private var adapter: URL { root.appendingPathComponent("models/cua-s1-4b-0.2") }

    var isInstalled: Bool {
        [python, server, adapter].allSatisfy { FileManager.default.fileExists(atPath: $0.path) }
    }

    func start() {
        guard !disabledByFlag, mode != .off else {
            stop()
            return
        }
        guard process == nil else { return }
        guard isInstalled else { state = .notInstalled; return }
        state = .starting
        launch()
    }

    func stop() {
        state = .disabled
        let child = process
        process = nil
        input = nil
        if let child, child.isRunning { child.terminate() }
        failPending()
    }

    private func failPending() {
        for reply in pending.values { reply.resume(throwing: URLError(.networkConnectionLost)) }
        pending.removeAll()
    }

    private func launch() {
        FileManager.default.createFile(atPath: logURL.path, contents: nil)
        let output = try? FileHandle(forWritingTo: logURL)

        let process = Process()
        process.executableURL = python
        process.arguments = [server.path, "--stdio"]
        process.currentDirectoryURL = root
        var environment = ProcessInfo.processInfo.environment
        environment["PYTORCH_ENABLE_MPS_FALLBACK"] = "1" // ops MPS lacks fall back to CPU
        environment["TOKENIZERS_PARALLELISM"] = "false"
        environment["MERCURY_PARENT_PID"] = String(ProcessInfo.processInfo.processIdentifier)
        process.environment = environment
        let requests = Pipe(), replies = Pipe()
        process.standardInput = requests
        process.standardOutput = replies
        process.standardError = output
        do {
            guard fcntl(requests.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            try process.run()
            self.process = process
            self.input = requests.fileHandleForWriting
            Task { [weak self] in
                do {
                    for try await line in replies.fileHandleForReading.bytes.lines {
                        guard let self, self.process === process else { return }
                        let reply = try JSONDecoder().decode(Reply.self, from: Data(line.utf8))
                        if let id = reply.id {
                            self.pending.removeValue(forKey: id)?.resume(returning: reply)
                        } else if reply.ready == true {
                            self.state = .ready
                        } else {
                            let reason = reply.error ?? "Failed to load S1"
                            self.state = .failed(reason)
                            self.log.error("S1 model load failed: \(reason)")
                        }
                    }
                    // Drain the final ready/error response before reporting EOF.
                    guard let self, self.process === process else { return }
                    let previous = self.state
                    self.stop()
                    if case .failed = previous { self.state = previous; return }
                    self.state = .failed("S1 helper disconnected")
                    self.log.error("S1 helper disconnected; see ~/Library/Logs/MercuryControl-s1.log")
                } catch {
                    guard let self, self.process === process else { return }
                    self.stop()
                    self.state = .failed("Invalid helper response. Reinstall S1.")
                }
            }
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(180))
                guard let self, self.process === process, self.state == .starting else { return }
                self.stop()
                self.state = .failed("Timed out loading S1. Reinstall the helper.")
            }
            log.info("Started S1 server (pid \(process.processIdentifier))")
        } catch {
            state = .failed(error.localizedDescription)
            log.error("Couldn't start S1 server: \(error)")
        }
    }

    private struct Reply: Decodable {
        let id: UUID?
        let ready: Bool?
        let error: String?
        let probabilities: [String: Double]?
        let ms: Int?
    }

    private struct Envelope: Encodable {
        let id: UUID
        let request: Arbiter.Request
    }

    func choose(_ body: Arbiter.Request, timeout: TimeInterval = 3) async throws -> (probabilities: [String: Double], ms: Int) {
        guard state == .ready, let input else { throw URLError(.notConnectedToInternet) }
        let id = UUID()
        var data = try JSONEncoder().encode(Envelope(id: id, request: body))
        data.append(10)
        guard data.count <= 65536 else { throw URLError(.dataLengthExceedsMaximum) }
        let packet = data
        let deadline = Task {
            try await Task.sleep(for: .seconds(timeout))
            pending.removeValue(forKey: id)?.resume(throwing: URLError(.timedOut))
        }
        defer { deadline.cancel() }
        let reply: Reply = try await withCheckedThrowingContinuation { done in
            pending[id] = done
            writer.async {
                do { try input.write(contentsOf: packet) }
                catch { Task { @MainActor in self.pending.removeValue(forKey: id)?.resume(throwing: error) } }
            }
        }
        guard let probabilities = reply.probabilities, let ms = reply.ms else { throw URLError(.cannotParseResponse) }
        return (probabilities, ms)
    }
}
