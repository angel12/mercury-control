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

@Suite struct VisualSafetyTests {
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
