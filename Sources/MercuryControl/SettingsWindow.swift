import AppKit
import MercuryCore
import ServiceManagement
import SwiftUI

/// The settings window (General, Eyes, Recent Actions). A plain NSWindow rather than a SwiftUI
/// `Settings` scene: a menu-bar-only app has to activate itself for the window to come forward.
@MainActor
final class SettingsWindowController {
    enum Tab: Hashable { case general, eyes, history }

    @Observable final class Selection {
        var tab: Tab = .general
    }

    private let model: AppModel
    private let mascot: MascotState
    private let gazeDot: GazeDot
    private let calibrate: () -> Void
    private let showPermissions: () -> Void
    private let selection = Selection()
    private var window: NSWindow?

    init(model: AppModel, mascot: MascotState, gazeDot: GazeDot, calibrate: @escaping () -> Void,
         showPermissions: @escaping () -> Void) {
        self.model = model
        self.mascot = mascot
        self.gazeDot = gazeDot
        self.calibrate = calibrate
        self.showPermissions = showPermissions
    }

    func show(_ tab: Tab = .general) {
        selection.tab = tab
        if window == nil {
            let view = SettingsView(model: model, mascot: mascot, gazeDot: gazeDot, selection: selection,
                                    calibrate: calibrate, showPermissions: showPermissions)
            let window = NSWindow(contentViewController: NSHostingController(rootView: view))
            window.title = "Mercury Control"
            window.styleMask = [.titled, .closable, .resizable]
            window.isReleasedWhenClosed = false
            window.setContentSize(NSSize(width: 560, height: 640))
            window.center()
            self.window = window
        }
        NSApp.activate()
        window?.makeKeyAndOrderFront(nil)
    }
}

private struct SettingsView: View {
    let model: AppModel
    let mascot: MascotState
    let gazeDot: GazeDot
    @Bindable var selection: SettingsWindowController.Selection
    let calibrate: () -> Void
    let showPermissions: () -> Void

    var body: some View {
        TabView(selection: $selection.tab) {
            GeneralSettings(model: model, mascot: mascot, showPermissions: showPermissions)
                .tabItem { Label("General", systemImage: "gearshape") }
                .tag(SettingsWindowController.Tab.general)
            EyeSettings(model: model, gazeDot: gazeDot, calibrate: calibrate)
                .tabItem { Label("Eyes", systemImage: "eye") }
                .tag(SettingsWindowController.Tab.eyes)
            HistoryList(model: model)
                .tabItem { Label("Recent Actions", systemImage: "clock") }
                .tag(SettingsWindowController.Tab.history)
        }
        .frame(minWidth: 520, minHeight: 440)
    }
}

private struct GeneralSettings: View {
    let model: AppModel
    @Bindable var mascot: MascotState
    let showPermissions: () -> Void
    @State private var openAtLogin = SMAppService.mainApp.status == .enabled
    @State private var loginError: String?

    var body: some View {
        Form {
            Section("Listening") {
                Picker("Mode", selection: Binding(get: { model.listeningMode }, set: { model.listeningMode = $0 })) {
                    Text("Always on").tag(ListeningMode.alwaysOn)
                    Text("Hold Right Option ⌥ to talk").tag(ListeningMode.holdToTalk)
                }
                Picker("Microphone", selection: Binding(get: { model.microphoneUID }, set: { model.microphoneUID = $0 })) {
                    Text("System Default").tag(String?.none)
                    ForEach(AudioDevices.inputs(), id: \.uid) { device in
                        Text(device.name).tag(Optional(device.uid))
                    }
                }
                Toggle(isOn: Binding(get: { model.requireWakeWord }, set: { model.requireWakeWord = $0 })) {
                    Text("Require “Mercury” before commands")
                    Text("“Mercury, scroll down.” Other speech is ignored. Always-on mode only.")
                }
                .disabled(model.listeningMode != .alwaysOn)
                LabeledContent("Mute / unmute", value: "⌃⌥M")
            }
            Section("Safety") {
                Toggle(isOn: Binding(get: { model.confirmRiskyClicks }, set: { model.confirmRiskyClicks = $0 })) {
                    Text("Ask before risky clicks")
                    Text("Delete, send, post, buy, sign out… Say “yes” to click, “no” or “stop” to cancel.")
                }
            }
            Section {
                Picker("When clicked", selection: $mascot.clickAction) {
                    ForEach(MascotState.ClickAction.allCases) { action in
                        Text(action.title).tag(action)
                    }
                }
                if mascot.clickAction == .runCommand {
                    TextField("Command", text: $mascot.clickCommand, prompt: Text("scroll down"))
                }
                LabeledContent("Position") {
                    Button("Reset to Corner") { mascot.resetPosition() }
                }
            } header: {
                Text("Mascot")
            } footer: {
                Text("Drag the turtle to move it; right-click it for more. While “Mute / unmute” is assigned, it stays on screen (grey) when muted.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if model.s1.isInstalled {
                Section("Cua S1") {
                    Picker("Tie-breaker", selection: Binding(get: { model.s1.mode }, set: { model.s1.mode = $0 })) {
                        Text("Off").tag(S1Service.Mode.off)
                        Text("Shadow (log only)").tag(S1Service.Mode.shadow)
                        Text("Decide (+~0.3 s)").tag(S1Service.Mode.decide)
                    }
                }
            }
            Section("App") {
                Toggle("Open at login", isOn: $openAtLogin)
                    .onChange(of: openAtLogin) { _, enabled in setOpenAtLogin(enabled) }
                if let loginError {
                    Text(loginError).font(.caption).foregroundStyle(.red)
                }
                LabeledContent("Permissions") {
                    Button("Review…", action: showPermissions)
                }
                LabeledContent("Log") {
                    Button("Show in Finder") {
                        let log = FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Logs/MercuryControl.log")
                        NSWorkspace.shared.activateFileViewerSelecting([log])
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    private func setOpenAtLogin(_ enabled: Bool) {
        do {
            if enabled { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            loginError = nil
        } catch {
            loginError = error.localizedDescription
            openAtLogin = SMAppService.mainApp.status == .enabled
        }
    }
}

private struct EyeSettings: View {
    let model: AppModel
    let gazeDot: GazeDot
    let calibrate: () -> Void

    var body: some View {
        Form {
            Section {
                Toggle(isOn: Binding(get: { model.gaze.enabled }, set: { model.gaze.enabled = $0 })) {
                    Text("Eye tracking")
                    Text("Uses the camera to break ties and to resolve “click this” and “scroll here”.")
                }
                if model.gaze.enabled {
                    LabeledContent("Status", value: gazeStatus)
                    Toggle("Show gaze dot", isOn: Binding(get: { gazeDot.visible }, set: { gazeDot.visible = $0 }))
                }
            }
            if model.gaze.enabled {
                Section("Calibration") {
                    HStack {
                        Button(model.gaze.model == nil ? "Calibrate…" : "Recalibrate…", action: calibrate)
                        if model.gaze.model != nil {
                            Button("Clear Calibration") { model.gaze.clearCalibration() }
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    private var gazeStatus: String {
        switch model.gaze.state {
        case .off: "Off"
        case .needsCalibration: "Needs calibration"
        case .calibrating: "Calibrating…"
        case .failed(let message): message
        case .tracking:
            model.gaze.model?.validationError.map { "Tracking (±\(Int($0)) pt)" } ?? "Tracking"
        }
    }
}

private struct HistoryList: View {
    let model: AppModel

    var body: some View {
        VStack(spacing: 0) {
            if model.history.isEmpty {
                ContentUnavailableView("Nothing yet", systemImage: "waveform",
                                       description: Text("Commands you speak, and what Mercury did, appear here."))
            } else {
                List(model.history) { entry in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Image(systemName: entry.succeeded ? "checkmark.circle.fill" : "questionmark.circle")
                            .foregroundStyle(entry.succeeded ? .green : .secondary)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("“\(entry.heard)”").fontWeight(.medium)
                            Text(entry.result).font(.callout).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Text(entry.date, format: .dateTime.hour().minute().second())
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    .textSelection(.enabled)
                }
            }
            Divider()
            HStack {
                Text("This session only; not saved.").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Clear") { model.clearHistory() }.disabled(model.history.isEmpty)
            }
            .padding(10)
        }
    }
}
