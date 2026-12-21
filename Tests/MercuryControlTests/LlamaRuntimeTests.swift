import Foundation
import MercuryCore
import Testing
@testable import MercuryControl

@MainActor @Suite(.serialized) struct LlamaRuntimeTests {
    private func wait(seconds: Int = 6, until ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while !ready() && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(50)) }
        try #require(ready())
    }

    private final class BundleMarker: NSObject {}
    private let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
    private func fixture(_ mode: String, idle: Duration = .seconds(30),
                         startup: Duration = .seconds(4), lease: FileHandle? = nil) throws -> LlamaServerRuntime {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let binary = Bundle(for: BundleMarker.self).bundleURL.deletingLastPathComponent()
            .appending(path: "MercuryLlamaGuard")
        let executable = folder.appending(path: "MercuryLlamaGuard")
        try FileManager.default.copyItem(at: binary, to: executable)
        let server = folder.appending(path: "llama-server")
        let script = #"""
        #!/usr/bin/python3
        import sys, os, time, http.server, json
        def arg(key): return sys.argv[sys.argv.index(key)+1]
        mode = arg('--model').split('/')[-1]
        key = sys.stdin.readline().strip()
        assert key and key not in sys.argv and key not in os.environ.values()
        assert arg('--api-key-file') == '/dev/stdin' and arg('--host') == '127.0.0.1'
        assert '--offline' in sys.argv and '--no-webui' in sys.argv and '--no-agent' in sys.argv
        with open('launches','a') as f: print(os.getpid(),file=f)
        if mode == 'exit': sys.exit(1)
        if mode == 'delay': time.sleep(.4)
        class Handler(http.server.BaseHTTPRequestHandler):
            def respond(self, status, body):
                self.send_response(status)
                self.end_headers()
                self.wfile.write(json.dumps(body).encode())
            def do_GET(self):
                if self.path == '/health':
                    if self.headers.get('Authorization'): return self.respond(401,{})
                    return self.respond(200,{'status':'loading' if mode == 'loading' else 'ok'})
                if mode == 'retry' and not os.path.exists('retried'):
                    open('retried','w').close()
                    return self.respond(503,{})
                if mode == 'wrong' or (mode != 'open' and self.headers.get('Authorization') != 'Bearer '+key):
                    return self.respond(401,{})
                self.respond(200,{'data':[{'id':arg('--alias')}]})
            def do_POST(self):
                if self.headers.get('Authorization') != 'Bearer '+key: return self.respond(401,{})
                text = 'OK'
                if mode == 'vision':
                    prompt = json.loads(self.rfile.read(int(self.headers['Content-Length'])))['messages'][0]['content'][0]['text']
                    x,y = (460,120) if '639' in prompt else (1090,670)
                    text = json.dumps({'matches':[{'x':x,'y':y}]})
                self.respond(200,{'choices':[{'message':{'content':text}}]})
        http.server.HTTPServer(('127.0.0.1',int(arg('--port'))), Handler).serve_forever()
        """#
        try script.write(to: server, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: server.path)
        let file = folder.appending(path: mode)
        return LlamaServerRuntime(executable: executable, startup: startup, idle: idle) {
            .init(model: file, projector: mode == "vision" ? file : nil, lease: lease)
        }
    }

    private var launches: [pid_t] {
        let text = try? String(contentsOf: folder.appending(path: "launches"), encoding: .utf8)
        return text?.split(separator: "\n").compactMap { pid_t($0) } ?? []
    }

    @Test func visionConsentBelongsToOneLaunch() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let runtime = try fixture("vision")
        defer { runtime.stop() }
        runtime.start()
        try await wait { runtime.state == .ready }
        runtime.setVisualMode(.confirm)
        #expect(runtime.visualEndpoint?.allowsCapture == false)
        try await runtime.calibrate()
        runtime.setVisualMode(.preview)
        let approved = try #require(runtime.visualEndpoint)
        #expect(approved.allowsCapture)
        #expect(runtime.visualReminder == nil)
        let first = try #require(launches.first)
        try #require(kill(first, SIGKILL) == 0)
        try await wait { runtime.state == .ready && runtime.endpoint?.managedSession != approved.managedSession }
        #expect(runtime.visualEndpoint?.allowsCapture == false)
        #expect(runtime.visualEndpoint != approved)
        #expect(runtime.visualReminder != nil)
        runtime.stop()
        #expect(runtime.visualReminder?.contains("Restart") == true)
    }

    @Test func guardDeathBeforeAuthorizationNeverLaunchesServer() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        _ = try fixture("ready")
        let process = try LlamaProcess(executable: folder.appending(path: "MercuryLlamaGuard"),
                                       weights: .init(model: folder.appending(path: "ready"), projector: nil, lease: nil))
        defer { process.stop() }
        try await wait { process.serverPID != nil }
        let pid = try #require(process.serverPID)
        try #require(kill(process.guardProcess.processIdentifier, SIGKILL) == 0)
        try await wait { !process.guardProcess.isRunning && kill(pid, 0) != 0 }
        #expect(launches.isEmpty)
    }

    @Test(arguments: [SIGTERM, SIGKILL, SIGSTOP])
    func terminatingGuardReapsServerWithoutRestart(_ signal: Int32) async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let root = folder.appending(path: "weights")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let installer = ModelInstaller(root: root, fetch: { _,_,_ in
            Issue.record("Unexpected model download")
            throw ModelError.denied
        })
        let fd = open(root.appending(path: ".lock").path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        try #require(fd >= 0)
        let lease = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try #require(flock(fd, LOCK_EX | LOCK_NB) == 0)
        let runtime = try fixture("ready", lease: lease)
        defer { runtime.stop() }
        runtime.start()
        try await wait { runtime.state == .ready }
        let pid = try #require(runtime.serverPID)
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        try #require(proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size)
        let guardPID = pid_t(info.pbi_ppid)
        try #require(guardPID > 1 && guardPID != getpid())
        try #require(kill(guardPID, signal) == 0)
        if signal == SIGSTOP {
            runtime.stop()
            #expect(runtime.state == .stopping)
            await #expect(throws: ModelInstaller.Failure.busy) { try await installer.remove() }
            await #expect(throws: ModelInstaller.Failure.busy) { try await installer.install(.text) { _,_,_ in } }
        }
        try await wait { !runtime.running }
        try await installer.remove()
        #expect(kill(pid, 0) != 0)
        #expect(launches.count == 1)
    }

    @Test func quickStopPreventsAnOverlappingLaunch() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let runtime = try fixture("ready")
        defer { runtime.stop() }
        runtime.start()
        runtime.stop()
        runtime.start()
        try await wait { runtime.state == .stopped }
        #expect(launches.isEmpty)
        runtime.start()
        try await wait { runtime.state == .ready }
        let pid = try #require(runtime.serverPID)
        runtime.stop()
        #expect(runtime.visualEndpoint == nil)
        #expect(throws: ModelError.unavailable) { try runtime.provider() }
        try await wait { runtime.state == .stopped }
        #expect(kill(pid, 0) != 0)
        #expect(launches.count == 1)
    }

    @Test func transientErrorsAndStartupWarning() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let runtime = try fixture("retry")
        defer { runtime.stop() }
        runtime.start()
        runtime.memoryPressure(critical: false)
        #expect(runtime.state == .starting)
        try await wait { runtime.state == .ready }
        #expect(launches.count == 1)
        runtime.memoryPressure(critical: false)
        try await wait { runtime.state == .stopped }
    }

    @Test func missingRuntimeDoesNotSelectSavedServer() {
        let runtime = LlamaServerRuntime(executable: folder.appending(path: "missing"))
        runtime.start()
        #expect(runtime.managedSelected)
        #expect(runtime.visualEndpoint == nil)
    }

    @Test func delayedStartAndIdleShutdown() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let runtime = try fixture("delay", idle: .milliseconds(500))
        defer { runtime.stop() }
        runtime.start()
        #expect(throws: ModelError.unavailable) { try runtime.provider() }
        try await wait { runtime.state == .ready }
        let provider = try runtime.provider()
        #expect(try await provider.complete(.init(prompt: "test")) == "OK")
        await #expect(throws: ModelError.denied) {
            try await provider.complete(.init(prompt: "test", imagePNG: Data([1])))
        }
        let pid = try #require(launches.first)
        try await wait { runtime.state == .stopped && kill(pid, 0) != 0 }
        #expect(runtime.managedSelected && runtime.visualEndpoint == nil)
        await #expect(throws: ModelError.unavailable) { try await provider.complete(.init(prompt: "test")) }
        runtime.useConfiguredServer()
        #expect(runtime.visualEndpoint == ModelEndpoint.load())
    }

    @Test(arguments: ["wrong", "open", "exit", "loading"])
    func failsClosed(_ mode: String) async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let runtime = try fixture(mode, startup: .seconds(4))
        defer { runtime.stop() }
        runtime.start()
        try await wait(seconds: 10) { !runtime.running }
        guard case .failed = runtime.state else { Issue.record("Expected startup failure"); return }
        #expect(launches.count == (mode == "exit" ? 2 : 1))
        #expect(runtime.visualEndpoint == nil)
        #expect(throws: ModelError.unavailable) { try runtime.provider() }
    }

    @Test func crashRestartsOnlyOnceAndInvalidatesProvider() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let runtime = try fixture("ready")
        defer { runtime.stop() }
        runtime.start()
        try await wait { runtime.state == .ready }
        let old = try runtime.provider()
        let launch = runtime.endpoint?.managedSession
        let first = try #require(launches.first)
        try #require(kill(first, SIGKILL) == 0)
        try await wait { runtime.state == .ready && runtime.endpoint?.managedSession != launch }
        await #expect(throws: ModelError.unavailable) { try await old.complete(.init(prompt: "test")) }
        let second = try #require(launches.last)
        try #require(second != first && kill(second, SIGKILL) == 0)
        try await wait { !runtime.running }
        #expect(launches.count == 2)
    }

    @Test(arguments: [false, true]) func stopDuringStartup(_ pressure: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let runtime = try fixture("loading")
        defer { runtime.stop() }
        runtime.start()
        try await wait { !launches.isEmpty }
        let pid = try #require(launches.first)
        if pressure { runtime.memoryPressure() } else { runtime.stop() }
        #expect(runtime.state == .stopping)
        runtime.start()
        try await wait { kill(pid, 0) != 0 && runtime.state == .stopped }
        #expect(runtime.state == .stopped)
        #expect(launches.count == 1)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["MERCURY_TEST_LLAMA_MODEL"] != nil ||
                       ProcessInfo.processInfo.environment["MERCURY_TEST_MANAGED_QWEN"] == "1"))
    func bundledServer() async throws {
        let env = ProcessInfo.processInfo.environment
        let executable = URL(fileURLWithPath: env["MERCURY_TEST_LLAMA_GUARD"] ??
                             "build/MercuryControl.app/Contents/Helpers/MercuryLlamaGuard")
        if env["MERCURY_TEST_LLAMA_GUARD"] == nil {
            try LlamaProcess.validateBundle(executable.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent())
        }
        let managed = env["MERCURY_TEST_MANAGED_QWEN"] == "1"
        let testVision = managed && env["MERCURY_TEST_TEXT_ONLY"] != "1"
        let choice = try #require(LocalModel(rawValue: env["MERCURY_TEST_VARIANT"] ?? LocalModel.standard.rawValue))
        let runtime: LlamaServerRuntime
        if managed {
            // Exercise the production installation lease, shard receipts and projector.
            try #require(env["MERCURY_TEST_LLAMA_GUARD"] == nil && env["MERCURY_TEST_LLAMA_MODEL"] == nil)
            runtime = LlamaServerRuntime(executable: executable)
        } else {
            let file = URL(fileURLWithPath: try #require(env["MERCURY_TEST_LLAMA_MODEL"]))
            runtime = LlamaServerRuntime(executable: executable) {
                .init(model: file, projector: nil, lease: nil)
            }
        }
        defer { runtime.stop() }
        let start = ContinuousClock.now
        runtime.start(model: choice)
        try await wait(seconds: 185) { runtime.state != .starting }
        try #require(runtime.state == .ready)
        let load = start.duration(to: .now)
        let pid = try #require(runtime.serverPID)
        let provider = try runtime.provider()
        #expect(provider.locality == .managedLocal)
        let schema = Data(#"{"type":"object","properties":{"ok":{"type":"boolean"}},"required":["ok"],"additionalProperties":false}"#.utf8)
        let request = ModelRequest(prompt: "Return JSON", jsonSchema: schema)
        _ = try await provider.complete(request)
        var samples: [Duration] = []
        for _ in 0..<3 {
            let sent = ContinuousClock.now
            let answer = try await provider.complete(request)
            samples.append(sent.duration(to: .now))
            #expect(try JSONDecoder().decode([String: Bool].self, from: Data(answer.utf8))["ok"] != nil)
        }
        if managed {
            print("Managed \(choice.rawValue) revision \(choice.catalog.revision), physical memory \(ProcessInfo.processInfo.physicalMemory) bytes")
            let score: ComparisonScore
            if env["MERCURY_COMPARE_S1"] == "1" {
                score = try await ComparisonTests.compareWithS1(provider).configured
                // Use the real provider through the voice router, with all desktop effects simulated.
                let scene = DesktopScene()
                scene.window(1, ["Settings red", "Settings blue"])
                scene.targetAccess = try #require(runtime.targetAccess)
                scene.targetProvider = provider
                let app = scene.model()
                app.useManagedTargets = true
                await scene.say("click blue settings", to: app)
                #expect(scene.requests.isEmpty && scene.delivered == [2])
            } else {
                let report = try await ModelComparison.run(provider: provider, scorer: nil)
                print(report.summary)
                score = report.configured
            }
            #expect(!ModelComparison.scenes.isEmpty)
            #expect(score.hits + score.wrong + score.correctSkips + score.missed == ModelComparison.scenes.count)
            #expect(runtime.endpoint?.allowsCapture == false)
        }
        if managed && env["MERCURY_TEST_CALENDAR"] == "1" {
            let simulation = CalendarSimulation()
            defer { simulation.stop() }
            simulation.start(provider)
            try await wait(seconds: 90) { simulation.stage == .recipient || !simulation.active }
            try #require(simulation.stage == .recipient)
            simulation.choose("Sam Lee")
            try await wait(seconds: 90) { simulation.stage == .approval("Sam Lee") || !simulation.active }
            try #require(simulation.stage == .approval("Sam Lee"))
            let initialApproval = simulation.generation
            simulation.changeTime()
            simulation.chooseTime(.afternoon)
            try await wait(seconds: 90) { simulation.stage == .approval("Sam Lee") || !simulation.active }
            try #require(simulation.stage == .approval("Sam Lee") && simulation.generation != initialApproval)
            #expect(simulation.voicePrompt.contains("1 PM with Sam Lee"))
            print("Calendar simulation:", simulation.progress)
            simulation.answer(false, id: simulation.generation)
            #expect(simulation.stage == .finished("Invitation declined."))
            for mode in CalendarToolbar.ViewMode.allCases {
                let toolbar = NavigationFixture()
                let navigation = CalendarNavigation(token: InputInterlock())
                let desktop = await toolbar.pausingBeforeFirstPress(navigation, changeTo: mode)
                try await navigation.navigate(provider: provider, desktop: desktop) { _ in }
                #expect(await toolbar.pressed == [.view(mode), .today])
                print("Calendar toolbar fixture: paused, resumed, \(mode.rawValue) then Today")
            }
        }
        if testVision {
            try #require(provider.capabilities.contains(.vision))
            let calibration = ContinuousClock.now
            try await runtime.calibrate()
            #expect(runtime.endpoint?.pixelTestPassed == true)
            #expect(runtime.endpoint?.allowsCapture == false)
            print("Two generated visual probes passed in \(calibration.duration(to: .now))")
            // Only this test runtime sees the temporary preview grant.
            let (frame, expected) = try VisualToolbar.fixture()
            runtime.setVisualMode(.preview)
            defer { runtime.setVisualMode(nil) }
            let vision = try runtime.provider(validate: { true })
            let target = try await VisualTarget.propose("click the gear icon", provider: vision,
                                                        consent: true, capture: { frame }, current: { true })
            #expect(expected.contains(target.point))
            print("Generated toolbar target \(target.point), expected \(expected)")
        }
        var info = rusage_info_v4()
        let code = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
        }
        try #require(code == 0)
        print("llama.cpp load \(load), median warm request \(samples.sorted()[1]), peak footprint (\(testVision ? "text and vision" : "text only")) \(info.ri_lifetime_max_phys_footprint) bytes")
        runtime.stop()
        try await wait { kill(pid, 0) != 0 }
        await #expect(throws: ModelError.unavailable) { try await provider.complete(.init(prompt: "unused")) }
    }
}
