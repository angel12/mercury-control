import Foundation
import MercuryCore
import Observation

/// Runs the optional Cua S1 tie-breaker (helpers/s1/server.py, installed by
/// scripts/install-s1.sh) as a child process and talks to it over localhost.
@MainActor
@Observable
final class S1Service {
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

    var mode: Mode = Mode(rawValue: UserDefaults.standard.string(forKey: "s1Mode") ?? "") ?? .shadow {
        didSet { UserDefaults.standard.set(mode.rawValue, forKey: "s1Mode") }
    }
    private var process: Process?
    private let port = 47811
    private let log = Log("s1")

    static let root = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/MercuryControl/s1")

    private var python: URL { Self.root.appendingPathComponent("venv/bin/python") }
    private var server: URL { Self.root.appendingPathComponent("server.py") }
    private var adapter: URL { Self.root.appendingPathComponent("models/cua-s1-4b-0.2") }

    var isInstalled: Bool {
        [python, server, adapter].allSatisfy { FileManager.default.fileExists(atPath: $0.path) }
    }

    func start() {
        guard !CommandLine.arguments.contains("--no-s1") else { state = .disabled; return }
        guard isInstalled else { state = .notInstalled; return }
        state = .starting
        Task {
            // A server left over from a previous run (e.g. after a crash) is reused.
            if await health()?.ready == true {
                log.info("Reusing running S1 server")
                state = .ready
                return
            }
            if await health() == nil { launch() }
            await waitUntilReady()
        }
    }

    func stop() {
        process?.terminate()
        process = nil
    }

    private func launch() {
        let logURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/MercuryControl-s1.log")
        FileManager.default.createFile(atPath: logURL.path, contents: nil)
        let output = try? FileHandle(forWritingTo: logURL)

        let process = Process()
        process.executableURL = python
        process.arguments = [server.path, "--port", String(port)]
        process.currentDirectoryURL = Self.root
        var environment = ProcessInfo.processInfo.environment
        environment["PYTORCH_ENABLE_MPS_FALLBACK"] = "1" // ops MPS lacks fall back to CPU
        environment["TOKENIZERS_PARALLELISM"] = "false"
        process.environment = environment
        process.standardOutput = output
        process.standardError = output
        process.terminationHandler = { [weak self] proc in
            Task { @MainActor in
                guard let self, self.process === proc else { return }
                self.process = nil
                self.state = .failed("S1 server exited (\(proc.terminationStatus))")
                self.log.error("S1 server exited with status \(proc.terminationStatus); see ~/Library/Logs/MercuryControl-s1.log")
            }
        }
        do {
            try process.run()
            self.process = process
            log.info("Started S1 server (pid \(process.processIdentifier))")
        } catch {
            state = .failed(error.localizedDescription)
            log.error("Couldn't start S1 server: \(error)")
        }
    }

    private func waitUntilReady() async {
        let started = Date()
        while Date().timeIntervalSince(started) < 180 {
            if case .failed = state { return }
            if let health = await health() {
                if health.ready {
                    state = .ready
                    log.info("S1 ready after \(Int(Date().timeIntervalSince(started)))s")
                    return
                }
                if let error = health.error {
                    state = .failed(error)
                    log.error("S1 failed to load: \(error)")
                    return
                }
            }
            try? await Task.sleep(for: .seconds(1))
        }
        state = .failed("Timed out loading S1")
    }

    // MARK: - HTTP

    private struct Health: Decodable {
        let ready: Bool
        let error: String?
    }

    private struct ChooseResponse: Decodable {
        let probabilities: [String: Double]
        let ms: Int
    }

    private func health() async -> Health? {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/health")!)
        request.timeoutInterval = 0.5
        guard let (data, _) = try? await URLSession.shared.data(for: request) else { return nil }
        return try? JSONDecoder().decode(Health.self, from: data)
    }

    /// Scores the options. Throws on timeout so a slow model never holds up a command for long.
    func choose(_ body: Arbiter.Request, timeout: TimeInterval = 3) async throws -> (probabilities: [String: Double], ms: Int) {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/choose")!)
        request.httpMethod = "POST"
        request.timeoutInterval = timeout
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(body)
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw URLError(.badServerResponse, userInfo: [NSLocalizedDescriptionKey: String(decoding: data, as: UTF8.self)])
        }
        let decoded = try JSONDecoder().decode(ChooseResponse.self, from: data)
        return (decoded.probabilities, decoded.ms)
    }
}
