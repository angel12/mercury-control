import AppKit
import MercuryCore
import SwiftUI

@main
struct MercuryControlApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    private static let menuBarIcon: Image = {
        guard let icon = Bundle.main.image(forResource: "MercuryMenuBar.svg") else {
            return Image(systemName: "waveform")
        }
        icon.isTemplate = true
        return Image(nsImage: icon)
    }()

    var body: some Scene {
        MenuBarExtra {
            MenuContent(model: appDelegate.model, gazeDot: appDelegate.gazeDot,
                        showOnboarding: appDelegate.showOnboarding, calibrate: appDelegate.calibrate,
                        showSettings: appDelegate.showSettings)
        } label: {
            if appDelegate.model.mcp.connected {
                Image(systemName: "eye.fill").accessibilityLabel("Mercury Control, MCP observation active")
            } else {
                Self.menuBarIcon.accessibilityLabel("Mercury Control, \(appDelegate.model.status.title)")
            }
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = AppModel()
    private let mascot = MascotState()
    lazy var gazeDot = GazeDot(tracker: model.gaze)
    private lazy var calibration = CalibrationController(tracker: model.gaze)
    private lazy var settings = SettingsWindowController(
        model: model, mascot: mascot, gazeDot: gazeDot,
        calibrate: { [weak self] in self?.calibrate() },
        showPermissions: { [weak self] in self?.showOnboarding() }
    )
    private var overlay: OverlayController?
    private var mascotController: MascotController?
    private var hotkey: GlobalHotkey?
    private var onboardingWindow: NSWindow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        Log.prepareForLaunch()
        if CommandLine.arguments.contains("--list-plugins") {
            // Diagnostic: report every bundled plugin's state and quit, touching no settings.
            print(PluginRegistry.diagnose(pluginsURL: Bundle.main.builtInPlugInsURL), terminator: "")
            exit(0)
        }
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 0.5)
        overlay = OverlayController(model: model, mascot: mascot)
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--resolve"), i + 1 < args.count {
            // A diagnostic launch must not listen for or execute unrelated speech.
            model.s1.start()
            let phrase = args[i + 1]
            Task { [model] in
                try? await Task.sleep(for: .seconds(1))
                await model.dryRunResolve(phrase)
            }
            return
        }
        for name in Self.distributedEvents.keys {
            DistributedNotificationCenter.default().addObserver(
                self, selector: #selector(sessionChanged(_:)), name: name, object: nil, suspensionBehavior: .deliverImmediately)
        }
        for name in Self.workspaceEvents.keys {
            NSWorkspace.shared.notificationCenter.addObserver(
                self, selector: #selector(sessionChanged(_:)), name: name, object: nil)
        }
        if NSWorkspace.shared.frontmostApplication?.bundleIdentifier?.lowercased() == "com.apple.screensaver.engine" {
            model.desktopChanged(.screenSaver, active: true)
        }
        PluginRegistry.shared.start()
        mascotController = MascotController(model: model, mascot: mascot) { [weak self] tab in self?.showSettings(tab) }
        hotkey = GlobalHotkey { [model] in model.send(.toggleMute) }
        model.start()
        let found = PluginRegistry.shared.turnedOnAutomatically
        if !found.isEmpty {
            let names = ListFormatter.localizedString(byJoining: found)
            model.announce(found.count == 1
                ? "\(names) found — its plugin is on. Turn it off in Settings → Plugins."
                : "\(names) found — their plugins are on. Turn them off in Settings → Plugins.")
        }
        _ = gazeDot
        if let i = args.firstIndex(of: "--locate"), i + 1 < args.count {
            let names = args[i + 1].split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            Task { [model] in await model.dryRunLocate(names) }
        } else if args.contains("--list-windows") {
            Task {
                let log = Log("windows")
                let windows = await WindowDirectory.all()
                log.info("\(windows.count) windows")
                for w in windows {
                    log.info("  \(w.app) | “\(w.title)”\(w.minimized ? " (minimised)" : "") \(NSStringFromRect(w.frame))")
                }
            }
        } else if let i = args.firstIndex(of: "--refit-gaze"), i + 1 < args.count {
            let url = URL(fileURLWithPath: args[i + 1])
            Task { [model] in await model.gaze.refit(from: url) }
        } else if args.contains("--gaze-probe") {
            Task { [model] in await model.gaze.probe() }
        } else if let i = args.firstIndex(of: "--say"), i + 1 < args.count {
            // Dev aid: run phrases ("a|b|c", 3 s apart) through the command path as if spoken.
            let phrases = args[i + 1].split(separator: "|").map(String.init)
            Task { [model] in
                for phrase in phrases {
                    try? await Task.sleep(for: .seconds(phrases.count > 1 ? 3 : 1))
                    model.simulateTranscript(phrase)
                }
            }
        } else if args.contains("--simulate") {
            // Dev aid: preview every overlay state without opening the menu.
            Task { [model] in
                for _ in 0..<5 {
                    model.simulateCommand()
                    try? await Task.sleep(for: .seconds(4))
                }
            }
        } else if args.contains("--settings") {
            showSettings(.general)
        } else if !model.permissions.allGranted {
            showOnboarding()
        }
    }

    func calibrate() {
        calibration.run()
    }

    func showSettings(_ tab: SettingsWindowController.Tab) {
        settings.show(tab)
    }

    private static let distributedEvents: [Notification.Name: (DesktopSession.Interruption, Bool)] = [
        .init("com.apple.screenIsLocked"): (.lock, true),
        .init("com.apple.screenIsUnlocked"): (.lock, false),
        .init("com.apple.screensaver.didstart"): (.screenSaver, true),
        .init("com.apple.screensaver.didstop"): (.screenSaver, false)
    ]
    private static let workspaceEvents: [Notification.Name: (DesktopSession.Interruption, Bool)] = [
        NSWorkspace.sessionDidResignActiveNotification: (.userSwitch, true),
        NSWorkspace.sessionDidBecomeActiveNotification: (.userSwitch, false),
        NSWorkspace.screensDidSleepNotification: (.display, true),
        NSWorkspace.screensDidWakeNotification: (.display, false),
        NSWorkspace.willSleepNotification: (.sleep, true),
        NSWorkspace.didWakeNotification: (.sleep, false)
    ]

    @objc private func sessionChanged(_ notification: Notification) {
        guard let (reason, active) = Self.workspaceEvents[notification.name] ?? Self.distributedEvents[notification.name] else { return }
        model.desktopChanged(reason, active: active)
    }

    func applicationWillTerminate(_ notification: Notification) {
        CalendarEditor.cleanUp()
        model.cancelEnrollment()
        model.mcp.disconnect()
        LlamaServerRuntime.shared.stop()
        model.s1.stop()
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
    let gazeDot: GazeDot
    let showOnboarding: () -> Void
    let calibrate: () -> Void
    let showSettings: (SettingsWindowController.Tab) -> Void

    var body: some View {
        Label(model.status.title, systemImage: model.status.symbolName)
        if model.mcp.connected {
            Button("Disconnect MCP observation") { model.mcp.disconnect() }
        }
        switch model.engineState {
        case .loading: Text("Loading speech models…")
        case .ready: EmptyView()
        case .failed(let message):
            Button("Retry loading models", action: model.retryLoadingModels)
            Text("Speech models failed: \(message)")
        }
        switch model.s1.state {
        case .notInstalled: Text("Cua S1: not installed (scripts/install-s1.sh)")
        case .disabled: Text("Cua S1: off")
        case .starting: Text("Cua S1: loading…")
        case .ready: Text("Cua S1: ready (\(model.s1.mode.rawValue))")
        case .failed(let message): Text("Cua S1: \(message)")
        }
        if let latency = model.lastLatency {
            Text("Last command: \(Int(latency * 1000)) ms after you stopped talking")
        }
        Picker("Listening", selection: Binding(get: { model.listeningMode }, set: { model.listeningMode = $0 })) {
            Text("Always On").tag(ListeningMode.alwaysOn)
            Text("Hold Right Option ⌥").tag(ListeningMode.holdToTalk)
        }
        if let reason = model.microphoneFailure {
            Text(reason)
            Button("Retry microphone", action: model.retryMicrophone)
        }
        Picker("Microphone", selection: Binding(get: { model.microphoneUID }, set: { model.microphoneUID = $0 })) {
            Text("System Default").tag(String?.none)
            ForEach(AudioDevices.inputs(), id: \.uid) { device in
                Text(device.name).tag(Optional(device.uid))
            }
        }
        Button(model.status.isMuted ? "Unmute" : "Mute") { model.send(.toggleMute) }
            .keyboardShortcut("m", modifiers: [.control, .option])
        Divider()
        Toggle("Eye Tracking", isOn: Binding(get: { model.gaze.enabled }, set: { model.gaze.enabled = $0 }))
        if model.gaze.enabled {
            Text(gazeStatus)
            Button(model.gaze.model == nil ? "Calibrate Eyes…" : "Recalibrate Eyes…", action: calibrate)
            if model.gaze.model != nil {
                Button("Clear Eye Calibration") { model.gaze.clearCalibration() }
            }
            Toggle("Show Gaze Dot", isOn: Binding(get: { gazeDot.visible }, set: { gazeDot.visible = $0 }))
        }
        Divider()
        if model.calendarDraft != nil {
            Button("Review Calendar draft…") { showSettings(.models) }
        }
        Button("Recent Actions…") { showSettings(.history) }
        Button("Settings…") { showSettings(.general) }
            .keyboardShortcut(",")
        Button("Permissions…", action: showOnboarding)
        if model.useManagedTargets {
            Button("Managed click settings…") { showSettings(.models) }
        }
        if model.s1.isInstalled {
            Picker(model.useManagedTargets ? "Cua S1 (overridden)" : "Cua S1 tie-breaker", selection: Binding(get: { model.s1.mode }, set: { model.s1.mode = $0 })) {
                Text("Off").tag(S1Service.Mode.off)
                Text("Shadow (log only)").tag(S1Service.Mode.shadow)
                Text("Decide (+~0.3 s)").tag(S1Service.Mode.decide)
            }
        }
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

    private var gazeStatus: String {
        switch model.gaze.state {
        case .off: return "Eye tracking: off"
        case .needsCalibration: return "Eye tracking: needs calibration"
        case .calibrating: return "Eye tracking: calibrating…"
        case .failed(let message): return "Eye tracking: \(message)"
        case .tracking:
            guard let error = model.gaze.model?.validationError else { return "Eye tracking: on" }
            return "Eye tracking: on (±\(Int(error)) pt)"
        }
    }
}
