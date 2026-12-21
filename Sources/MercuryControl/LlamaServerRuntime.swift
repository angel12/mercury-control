import Foundation
import MercuryCore
import Observation

@MainActor @Observable
final class LlamaServerRuntime {
    static let shared = LlamaServerRuntime()
    enum State: Equatable {
        case stopped, starting, ready, stopping, failed(String)
    }

    private(set) var state = State.stopped
    @ObservationIgnored var visualAccessChanged: (@MainActor () -> Void)?
    @ObservationIgnored private(set) var targetAccess: InputInterlock?
    private(set) var endpoint: ModelEndpoint? {
        didSet {
            guard endpoint != oldValue else { return }
            targetAccess?.interrupt()
            targetAccess = endpoint.map { _ in InputInterlock() }
            visualAccessChanged?()
        }
    }
    private(set) var message = ""
    private(set) var managedSelected = false {
        didSet { if managedSelected != oldValue { visualAccessChanged?() } }
    }
    private let executable: URL
    private let weights: (@Sendable () async throws -> ModelInstaller.Weights)?
    private let startup: Duration
    private let idle: Duration
    private var process: LlamaProcess?
    private var lease: FileHandle?
    private var supervisor: Task<Void, Never>?
    private var lastUse = ContinuousClock.now
    private var requests = 0
    private var usedVision = false
    private var pressure: DispatchSourceMemoryPressure?
    var serverPID: pid_t? { process?.serverPID }
    var running: Bool { process != nil || state == .starting || state == .ready || state == .stopping }
    var available: Bool { FileManager.default.isExecutableFile(atPath: executable.path) }

    init(executable: URL = LlamaProcess.executable, startup: Duration = .seconds(180),
         idle: Duration = .seconds(300),
         weights: (@Sendable () async throws -> ModelInstaller.Weights)? = nil) {
        self.executable = executable
        self.startup = startup
        self.idle = idle
        self.weights = weights
    }

    func start(model: LocalModel = .standard) {
        guard !running else { return }
        managedSelected = true
        guard available else { state = .failed("The bundled Apple silicon runtime is unavailable."); return }
        state = .starting
        message = ""
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self, let pressure = self.pressure else { return }
                self.memoryPressure(critical: pressure.data.contains(.critical))
            }
        }
        source.resume()
        pressure = source
        supervisor = Task {
            do {
                try Task.checkCancellation()
                let files: ModelInstaller.Weights
                if let weights { files = try await weights() }
                else { files = try await model.installer.acquireWeights() }
                lease = files.lease
                try await supervise(files)
            } catch {
                if !Task.isCancelled {
                    finish(.failed("Couldn’t start or keep the local model running. " + error.localizedDescription))
                }
            }
        }
    }

    func memoryPressure(critical: Bool = true) {
        guard running, critical || (state == .ready && requests == 0) else { return }
        stop(reason: "Stopped to free memory.")
    }

    func stop(reason: String = "") {
        guard state != .stopping else { return }
        message = reason
        finish(.stopped)
    }

    // Revoke access immediately. Keep file operations and the next launch disabled
    // until both the supervisor and the child have finished shutting down.
    private func finish(_ final: State) {
        let previous = supervisor
        previous?.cancel()
        supervisor = nil
        pressure?.cancel()
        pressure = nil
        let child = process
        _ = child?.trackServer()
        child?.stop()
        process = nil
        endpoint = nil
        requests = 0
        guard previous != nil || child != nil else { state = final; return }
        state = .stopping
        Task {
            let exited = await child?.shutDown() ?? true
            await previous?.value
            guard exited else {
                process = child
                state = .failed("Could not confirm server shutdown. Stop the local model again.")
                return
            }
            if let lease { ModelInstaller.unlock(lease) }
            lease = nil
            state = final
        }
    }

    func useConfiguredServer() {
        stop()
        managedSelected = false
        usedVision = false
    }

    // A managed launch never changes the saved server or silently falls back to it.
    var visualEndpoint: ModelEndpoint? {
        guard managedSelected else { return ModelEndpoint.load() }
        guard state == .ready, process?.ownsListener() == true else { return nil }
        return endpoint
    }

    private func supervise(_ files: ModelInstaller.Weights) async throws {
        for attempt in 0...1 {
            try Task.checkCancellation()
            state = .starting
            if executable == LlamaProcess.executable {
                try await Task.detached { try LlamaProcess.validateBundle(Bundle.main.bundleURL) }.value
                try Task.checkCancellation()
            }
            let child = try LlamaProcess(executable: executable, weights: files)
            process = child
            defer { child.stop() }
            try await child.authorizeLaunch()
            var server = ModelEndpoint(address: "http://127.0.0.1:\(child.port)", model: files.alias,
                                       timeout: 2, structured: true, vision: files.projector != nil)
            server.managedSession = child.session
            let deadline = ContinuousClock.now + startup
            let probe = try OpenAICompatibleProvider(server, checkListener: child.ownsListener)
            while child.guardProcess.isRunning {
                try Task.checkCancellation()
                if state == .starting {
                    guard ContinuousClock.now < deadline else { throw ModelError.timeout }
                    if child.ownsListener(),
                       try await ready(probe: probe, server: server, child: child) {
                        guard ContinuousClock.now < deadline else { throw ModelError.timeout }
                        try Task.checkCancellation()
                        server.timeout = 60
                        endpoint = server
                        lastUse = .now
                        state = .ready
                        message = ""
                    }
                } else if requests == 0, lastUse.duration(to: .now) >= idle {
                    stop(reason: "Stopped after inactivity.")
                    return
                }
                try await Task.sleep(for: .milliseconds(250))
            }
            try Task.checkCancellation()
            endpoint = nil
            requests = 0
            guard child.guardProcess.terminationReason == .exit, child.guardProcess.terminationStatus == 2
            else { throw ModelError.unavailable }
            if attempt == 0 { message = "Server exited. Restarting once…" }
        }
        throw ModelError.unavailable
    }

    private func ready(probe: OpenAICompatibleProvider, server: ModelEndpoint,
                       child: LlamaProcess) async throws -> Bool {
        do {
            guard try await probe.health() else { return false }
            do {
                _ = try await probe.models()
                throw ModelError.denied
            } catch ModelError.unauthorized {}
            let authorized = try OpenAICompatibleProvider(server, key: child.key, checkListener: child.ownsListener)
            guard try await authorized.models().contains(server.model) else { throw ModelError.malformed }
            return true
        } catch let error as ModelError where [.timeout, .unavailable, .serverError, .busy].contains(error) {
            return false
        }
    }

    var visualReminder: String? {
        guard managedSelected, usedVision else { return nil }
        switch state {
        case .starting: return "Local model is loading. Test visual coordinates again when ready."
        case .ready:
            return endpoint?.allowsCapture == true ? nil : "Local vision is off. Enable it again in Settings → Models."
        default: return "Local model stopped. Restart it in Settings → Models to use vision."
        }
    }

    func setVisualMode(_ mode: ModelEndpoint.VisualMode?) {
        guard endpoint?.pixelTestPassed == true else { return }
        endpoint?.visualMode = mode
        usedVision = mode != nil
    }

    func calibrate() async throws {
        guard let session = endpoint?.managedSession, endpoint?.vision == true else { throw ModelError.unsupported }
        endpoint?.pixelTestPassed = nil
        endpoint?.visualMode = nil
        let probe = try provider(calibration: true)
        try await VisualCalibration.check(probe)
        try Task.checkCancellation()
        guard endpoint?.managedSession == session else { throw ModelError.unavailable }
        endpoint?.pixelTestPassed = true
    }

    func provider(validate: VisualTarget.Current? = nil) throws -> any ModelProvider {
        try provider(calibration: false, validate: validate)
    }

    private func provider(calibration: Bool, validate: VisualTarget.Current? = nil) throws -> ManagedProvider {
        guard let endpoint, let session = endpoint.managedSession, state == .ready else { throw ModelError.unavailable }
        return ManagedProvider(id: endpoint.model, capabilities: endpoint.vision ? [.text, .structuredOutput, .vision] :
                                [.text, .structuredOutput], runtime: self, session: session,
                               calibration: calibration, validate: validate)
    }

    private struct ManagedProvider: ModelProvider {
        let id: String
        let capabilities: Set<ModelCapability>
        let locality = ModelLocality.managedLocal
        var usesSquareCanvas: Bool { id == ModelInstaller.Weights.compactAlias }
        let runtime: LlamaServerRuntime
        let session: UUID
        let calibration: Bool
        let validate: VisualTarget.Current?

        func complete(_ request: ModelRequest) async throws -> String {
            try await runtime.complete(request, via: self)
        }
    }

    private func complete(_ request: ModelRequest, via provider: ManagedProvider) async throws -> String {
        guard let endpoint, let process, process.session == provider.session, state == .ready else {
            throw ModelError.unavailable
        }
        requests += 1
        defer {
            if self.process === process { requests -= 1; lastUse = .now }
        }
        let transport = try OpenAICompatibleProvider(endpoint, key: process.key,
            imageConsent: provider.calibration || (endpoint.allowsCapture && provider.validate != nil),
            validateImage: provider.validate, checkListener: process.ownsListener)
        let result = try await transport.complete(request)
        guard self.process === process, state == .ready else { throw ModelError.unavailable }
        return result
    }
}
