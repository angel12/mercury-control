import AppKit
import MercuryCore
import SwiftUI

@main
struct MercuryControlApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        MenuBarExtra {
            MenuContent(model: appDelegate.model, showOnboarding: appDelegate.showOnboarding)
        } label: {
            Image(systemName: appDelegate.model.status.symbolName)
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = AppModel()
    private var overlay: OverlayController?
    private var hotkey: GlobalHotkey?
    private var onboardingWindow: NSWindow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        overlay = OverlayController(model: model)
        hotkey = GlobalHotkey { [model] in model.send(.toggleMute) }
        model.start()
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--resolve"), i + 1 < args.count {
            // Dev aid: show what a phrase would click in the front window, without clicking.
            let phrase = args[i + 1]
            Task { [model] in
                try? await Task.sleep(for: .seconds(1))
                await model.dryRunResolve(phrase)
            }
        } else if let i = args.firstIndex(of: "--say"), i + 1 < args.count {
            // Dev aid: run a phrase through the command path as if it were spoken.
            let phrase = args[i + 1]
            Task { [model] in
                try? await Task.sleep(for: .seconds(1))
                model.simulateTranscript(phrase)
            }
        } else if args.contains("--simulate") {
            // Dev aid: preview every overlay state without opening the menu.
            Task { [model] in
                for _ in 0..<5 {
                    model.simulateCommand()
                    try? await Task.sleep(for: .seconds(4))
                }
            }
        } else if !model.permissions.allGranted {
            showOnboarding()
        }
    }

    func showOnboarding() {
        if onboardingWindow == nil {
            let view = OnboardingView(permissions: model.permissions) { [weak self] in
                self?.onboardingWindow?.close()
            }
            let window = NSWindow(contentViewController: NSHostingController(rootView: view))
            window.title = "Mercury Control"
            window.styleMask = [.titled, .closable]
            window.isReleasedWhenClosed = false
            window.center()
            onboardingWindow = window
        }
        NSApp.activate()
        onboardingWindow?.makeKeyAndOrderFront(nil)
    }
}

private struct MenuContent: View {
    let model: AppModel
    let showOnboarding: () -> Void

    var body: some View {
        Text(model.status.title)
        switch model.engineState {
        case .loading: Text("Loading speech models…")
        case .ready: EmptyView()
        case .failed(let message): Text("Speech models failed: \(message)")
        }
        if let latency = model.lastLatency {
            Text("Last command: \(Int(latency * 1000)) ms after you stopped talking")
        }
        Button(model.status.isMuted ? "Unmute" : "Mute") { model.send(.toggleMute) }
            .keyboardShortcut("m", modifiers: [.control, .option])
        Divider()
        Button("Permissions…", action: showOnboarding)
        Menu("Debug") {
            Button("Simulate a command") { model.simulateCommand() }
            Button("Run “scroll down”") { model.simulateTranscript("scroll down") }
            Button("Run “switch to Safari”") { model.simulateTranscript("switch to Safari") }
            Button("Simulate an error") { model.send(.failed("Test error")) }
        }
        Divider()
        Button("Quit Mercury Control") { NSApp.terminate(nil) }
            .keyboardShortcut("q")
    }
}
