import Foundation
import ImageIO
import MercuryCore
import Testing
@testable import MercuryControl

private struct MarkerModel: ModelProvider {
    let id = "fixture"
    let locality = ModelLocality.loopback
    let capabilities: Set<ModelCapability> = [.vision]
    let normalized: Bool

    func complete(_ request: ModelRequest) async throws -> String {
        let png = try #require(request.imagePNG)
        let source = try #require(CGImageSourceCreateWithData(png as CFData, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let (x, y) = image.width == 640 ? (460, 120) : (1090, 670)
        if normalized { return #"{"matches":[{"x":719,"y":300}]}"# }
        return "```json\n{\"matches\":[{\"x\":\(x),\"y\":\(y)}]}\n```"
    }
}

private struct CanvasFixture: ModelProvider {
    let id = "square"
    let locality = ModelLocality.managedLocal
    let capabilities: Set<ModelCapability> = [.vision, .structuredOutput]
    let usesSquareCanvas = true
    let y: Int

    func complete(_ request: ModelRequest) async throws -> String {
        #expect(request.jsonSchema != nil)
        let data = try #require(request.imagePNG)
        let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        #expect(image.width == 1000 && image.height == 1000)
        return #"{"matches":[{"x":700,"y":\#(y)}]}"#
    }
}

@Suite struct VisualSafetyTests {
    @Test @MainActor func compactVisionMapsBackToOriginalAndRejectsPadding() async throws {
        let (frame, expected) = try VisualToolbar.fixture()
        let target = try await VisualTarget.propose("click gear", provider: CanvasFixture(y: 269), consent: true,
                                                    capture: { frame }, current: { true })
        #expect(expected.contains(target.point))
        try await target.revalidate(capture: { frame }, current: { true })
        for y in [0, 218, 781, 999] {
            await #expect(throws: VisualFailure.invalid) {
                try await VisualTarget.propose("click gear", provider: CanvasFixture(y: y), consent: true,
                                               capture: { frame }, current: { true })
            }
        }
    }

    @Test func coordinatesMustBeImagePixels() async throws {
        try await VisualCalibration.check(MarkerModel(normalized: false))
        await #expect(throws: VisualFailure.self) {
            try await VisualCalibration.check(MarkerModel(normalized: true))
        }
    }

    @Test func sensitiveAppsAndUnknownOwnersAreExcluded() {
        for bundle in ["com.apple.loginwindow", "com.apple.ScreenSaver.Engine", "com.apple.Passwords", "com.apple.keychainaccess", "com.1password.1password",
                       "com.agilebits.onepassword7", "com.bitwarden.desktop", "com.apple.SecurityAgent", nil] {
            #expect(!VisualWindow.permitsApp(bundle, pid: 1))
        }
        #expect(VisualWindow.permitsApp("com.apple.TextEdit", pid: 1))
        #expect(!VisualWindow.permitsApp("MercuryControl", pid: getpid()))
    }

    @Test @MainActor func interruptVisualInference() async {
        enum Interruption: CaseIterable { case speech, mute, providerChange, sleep }
        for event in Interruption.allCases {
            let model = AppModel()
            let (started, start) = AsyncStream<Void>.makeStream()
            let (cancelled, finish) = AsyncStream<Void>.makeStream()
            model.send(.speechStarted)
            model.send(.speechEnded)
            model.startVisualWork {
                start.finish()
                do {
                    try await Task.sleep(for: .seconds(2))
                    Issue.record("A superseded visual request was allowed to finish")
                } catch { #expect(Task.isCancelled) }
                finish.finish()
            }
            for await _ in started {}
            switch event {
            case .speech: model.send(.speechStarted)
            case .mute: model.send(.toggleMute)
            case .sleep: model.desktopChanged(.sleep, active: true)
            case .providerChange:
                let runtime = LlamaServerRuntime(executable: URL(fileURLWithPath: "/nonexistent"))
                runtime.visualAccessChanged = { model.invalidateVisualAccess() }
                runtime.start()
                runtime.useConfiguredServer()
            }
            for await _ in cancelled {}
            #expect(model.confirmationPrompt == nil)
            #expect(model.highlight == nil)
            let expected: AssistantStatus = event == .mute ? .muted : (event == .speech ? .hearing : .listening)
            #expect(model.status == expected)
        }
    }
}

extension VisualSafetyTests {
    @Test func mixedScaleDisplaysUseGlobalPointsAndRejectGaps() throws {
        let main = DisplayLayout.Display(id: 1, frame: CGRect(x: 0, y: 0, width: 1440, height: 900), scale: 2)
        let left = DisplayLayout.Display(id: 2, frame: CGRect(x: -1920, y: 200, width: 1920, height: 1080), scale: 1)
        let above = DisplayLayout.Display(id: 3, frame: CGRect(x: 200, y: 900, width: 800, height: 600), scale: 2)
        let layout = DisplayLayout(displays: [main, left, above])
        #expect(layout.globalFrame(of: left).origin == CGPoint(x: -1920, y: -380))
        #expect(layout.globalFrame(of: above).origin == CGPoint(x: 200, y: -600))
        // A single captured window crosses from a 1x display to a 2x display.
        let frame = VisualFrame(bounds: CGRect(x: -100, y: 600, width: 300, height: 200),
                                width: 600, height: 400, png: Data())
        #expect(layout.canShowWindow(frame.bounds))
        #expect(!layout.canShowWindow(CGRect(x: -100, y: 700, width: 100, height: 100)))
        #expect(try layout.supportsPreview(at: frame.point(x: 199, y: 100)))
        #expect(try layout.supportsPreview(at: frame.point(x: 200, y: 300)))
        #expect(try !layout.supportsPreview(at: frame.point(x: 199, y: 300)))
        #expect(layout.supportsPreview(at: CGPoint(x: 200, y: -600)))
        #expect(!layout.supportsPreview(at: CGPoint(x: 199, y: -600)))
        #expect(!layout.supportsPreview(at: CGPoint(x: 1440, y: 899)))
        #expect(!DisplayLayout(displays: []).supportsPreview(at: .zero))
    }

    @Test @MainActor func displayChangesRetirePendingVisualApproval() async {
        let model = AppModel()
        let frame = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let original = DisplayLayout(displays: [.init(id: 1, frame: frame, scale: 2)])
        model.updateOverlayLayout(original)
        for replacement in [
            DisplayLayout.Display(id: 2, frame: frame, scale: 2),
            .init(id: 1, frame: frame, scale: 1),
            .init(id: 1, frame: frame, scale: 2, rotation: 180),
            .init(id: 1, frame: frame.offsetBy(dx: 50, dy: 0), scale: 2)
        ] {
            model.confirmVisualPoint(CGRect(x: 50, y: 50, width: 28, height: 28),
                                     effect: "unknown", heard: "click gear") {
                Issue.record("An approval survived a display change")
            }
            model.updateOverlayLayout(original)
            #expect(model.visualMarker && model.confirmationPrompt != nil)
            model.updateOverlayLayout(.init(displays: [replacement]))
            model.updateOverlayLayout(original)
            #expect(!model.visualMarker && model.highlight == nil && model.confirmationPrompt == nil)
            await model.dispatchAcceptedTranscript("yes", addressedVoice: true)
        }
    }
}
