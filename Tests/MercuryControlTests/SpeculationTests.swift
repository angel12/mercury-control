import ApplicationServices
import FluidAudio
import Foundation
import MercuryCore
import Testing
@testable import MercuryControl

@Suite @MainActor struct SpeculationTests {
    @Test func oneLocalPartialPerHold() async {
        let engine = SpeechEngine(speculation: true) { "\($0.count)" }
        let id = UUID()
        await engine.setHoldMode(true)
        await engine.beginHold(id)
        await engine.process(Array(repeating: 0, count: 20480))
        await engine.partialTask?.value
        await engine.process(Array(repeating: 0, count: 4096))
        await engine.partialTask?.value
        await engine.endHold(id)
        await engine.enqueueSimulation("done")
        var results = [String]()
        for await event in engine.events {
            switch event {
            case .partial(let text, let owner), .transcript(let text, _, _, let owner, _, _):
                #expect(owner == id)
                results.append(text)
            case .simulated:
                #expect(results == ["20480", "24576"])
                return
            default: break
            }
        }
    }

    @Test func cancelledDecoderCannotPublishLatePartial() async {
        let (started, signal) = AsyncStream<Void>.makeStream()
        let (release, gate) = AsyncStream<Void>.makeStream()
        let engine = SpeechEngine(speculation: true) { _ in
            signal.yield()
            for await _ in release { break }
            return "click Delete"
        }
        await engine.setHoldMode(true)
        let id = UUID()
        await engine.beginHold(id)
        await engine.process(Array(repeating: 0, count: 20480))
        for await _ in started { break }
        await engine.cancelHold(id)
        gate.finish()
        await engine.partialTask?.value
        await engine.enqueueSimulation("done")
        for await event in engine.events {
            if case .simulated = event { return }
            Issue.record("Cancelled hold published speech")
        }
    }

    enum Change: CaseIterable { case none, id, literal, window, controls, handle, mode, pressure, mute, cancel }

    @Test(arguments: Change.allCases)
    func adoption(_ change: Change) async throws {
        let scene = DesktopScene()
        scene.window(1, ["Project Alpha", "Project Bravo"])
        let app = scene.model(earlyMatching: true)
        let spec = app.speculation
        let id = UUID()
        let original = try #require(scene.snapshot())
        spec.begin(id, snapshot: Task { original })
        spec.prepare("click Project", id: id, mode: .decide)
        await spec.preparation?.value
        #expect(scene.events.isEmpty && app.confirmationPrompt == nil)
        var live = try #require(scene.snapshot())
        switch change {
        case .window: live.sourceWindow = AXHandle(element: AXUIElementCreateApplication(9000))
        case .controls:
            scene.window(1, ["Project Bravo", "Project Alpha"])
            live = try #require(scene.snapshot())
        case .handle:
            var handles = live.handles
            handles[1] = AXHandle(element: AXUIElementCreateApplication(9001))
            live = ScreenSnapshot(elements: live.elements, handles: handles, navigationIDs: live.navigationIDs,
                                  appName: live.appName, windowFrame: live.windowFrame, takenAt: Date(),
                                  duration: 0, sourceWindow: live.sourceWindow)
        case .pressure: spec.pressure(true); spec.pressure(false)
        case .mute: app.send(.toggleMute)
        case .cancel: spec.discard()
        default: break
        }
        let result = spec.consume(change == .literal ? "click project" : "click Project",
                                  id: change == .id ? UUID() : id, live: live,
                                  mode: change == .mode ? .shadow : .decide)
        if change == .none {
            #expect(result?.request != nil)
            #expect(spec.consume("click Project", id: id, live: live, mode: .decide) == nil)
        } else { #expect(result == nil) }
    }

    @Test func finalRechecksLiveControls() async throws {
        let scene = DesktopScene()
        scene.window(1, ["Settings", "Delete"])
        let app = scene.model(earlyMatching: true)
        let id = UUID()
        let snapshot = try #require(scene.snapshot())
        app.speculation.begin(id, snapshot: Task { snapshot })
        app.speculation.prepare("click Settings", id: id, mode: .decide)
        await app.speculation.preparation?.value
        #expect(scene.events.isEmpty && app.confirmationPrompt == nil)
        scene.window(1, ["Delete", "Settings"])
        await app.dispatchAcceptedTranscript("click Settings", utterance: id)
        #expect(scene.delivered == [2])
        #expect(app.confirmationPrompt == nil)
    }

    // Use separate processes for the two high-water marks. No microphone or live input.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["MERCURY_TEST_SPECULATION"] != nil))
    func benchmarkEarlyMatching() async throws {
        let enabled = ProcessInfo.processInfo.environment["MERCURY_TEST_SPECULATION"] == "on"
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".aiff")
        defer { try? FileManager.default.removeItem(at: file) }
        let say = Process()
        say.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        say.arguments = ["-v", "Samantha", "-r", "195", "-o", file.path, "Click Settings"]
        try say.run()
        say.waitUntilExit()
        try #require(say.terminationStatus == 0)
        var clip = try AudioConverter().resampleAudioFile(file)
        try #require(clip.count <= 20480)
        clip += Array(repeating: 0, count: 20480 - clip.count)
        let asr = AsrManager(config: .default)
        try await asr.loadModels(AsrModels.loadFromCache(version: .ultra))
        let engine = SpeechEngine(speculation: enabled) { samples in
            var state = TdtDecoderState.make(decoderLayers: await asr.decoderLayerCount)
            let result = try await asr.transcribe(samples, decoderState: &state)
            return result.text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        await engine.setHoldMode(true)
        let scene = DesktopScene()
        scene.window(1, ["Settings"] + (1...64).map { "Option \($0)" })
        let app = scene.model(earlyMatching: enabled)
        var times = [Double]()
        var iterator = engine.events.makeAsyncIterator()
        var baseline = 0
        for iteration in 0...30 {
            let id = UUID()
            app.speculation.begin(id, snapshot: Task { scene.snapshot() })
            await engine.beginHold(id)
            await engine.process(clip)
            // Release independently of the ASR queue. Include any outstanding
            // decoder wait and processing of the final chunk in the measurement.
            let release = Task {
                try await Task.sleep(for: .milliseconds(256))
                let start = ContinuousClock.now
                await engine.process(Array(repeating: 0, count: 4096))
                await engine.endHold(id)
                await engine.enqueueSimulation("done")
                return start
            }
            if iteration == 1 { baseline = app.speculation.adoptions }
            while let event = await iterator.next() {
                if case .simulated = event { break }
                if case .partial(let text, let owner) = event {
                    app.speculation.prepare(text, id: owner, mode: .decide)
                }
                if case .transcript(let text, _, _, let owner, _, _) = event {
                    await app.dispatchAcceptedTranscript(text, utterance: owner)
                    let delivered = ContinuousClock.now
                    let elapsed = try await release.value.duration(to: delivered)
                    if iteration > 0 {
                        times.append(Double(elapsed.components.seconds) * 1000 + Double(elapsed.components.attoseconds) / 1e15)
                    }
                }
            }
            try #require(scene.delivered.count == iteration + 1 && scene.delivered.last == 1)
        }
        #expect(enabled ? app.speculation.adoptions > baseline : app.speculation.adoptions == 0)
        times.sort()
        try #require(times.count == 30)
        var info = rusage_info_v4()
        let code = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0) }
        }
        try #require(code == 0)
        print("Speculation enabled=\(enabled) adoptions=\(app.speculation.adoptions - baseline) median_ms=\((times[14]+times[15])/2) p95_ms=\(times[28]) peak_bytes=\(info.ri_lifetime_max_phys_footprint)")
    }
}
