import AppKit
import MercuryCore
import ServiceManagement
import SwiftUI

/// The settings window (General, Eyes, Models, MCP, Recent Actions, Plugins). A plain NSWindow rather than a SwiftUI
/// `Settings` scene: a menu-bar-only app has to activate itself for the window to come forward.
@MainActor
final class SettingsWindowController: NSObject, NSWindowDelegate {
    enum Tab: Hashable { case general, eyes, history, plugins, models, mcp }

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

    func windowWillClose(_ notification: Notification) {
        model.cancelEnrollment()
    }

    func show(_ tab: Tab = .general) {
        selection.tab = tab
        if window == nil {
            let view = SettingsView(model: model, mascot: mascot, gazeDot: gazeDot, selection: selection,
                                    calibrate: calibrate, showPermissions: showPermissions)
            let window = NSWindow(contentViewController: NSHostingController(rootView: view))
            window.delegate = self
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
            ModelSettings(s1: model.s1, permissions: model.permissions, model: model)
                .tabItem { Label("Models", systemImage: "cpu") }
                .tag(SettingsWindowController.Tab.models)
            MCPSettings(model: model)
                .tabItem { Label("MCP", systemImage: "cable.connector") }
                .tag(SettingsWindowController.Tab.mcp)
            HistoryList(model: model)
                .tabItem { Label("Recent Actions", systemImage: "clock") }
                .tag(SettingsWindowController.Tab.history)
            PluginSettings(registry: .shared)
                .tabItem { Label("Plugins", systemImage: "puzzlepiece.extension") }
                .tag(SettingsWindowController.Tab.plugins)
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
    @AppStorage(CuaDriver.clicks) private var cuaClicks = false
    @AppStorage(CuaDriver.focus) private var cuaFocus = false
    @AppStorage(CuaDriver.typing) private var cuaTyping = false
    @AppStorage(CuaDriver.preference) private var cuaScrolling = false

    var body: some View {
        Form {
            Section("Listening") {
                Picker("Mode", selection: Binding(get: { model.listeningMode }, set: { model.listeningMode = $0 })) {
                    Text("Always on").tag(ListeningMode.alwaysOn)
                    Text("Hold Right Option ⌥ to talk").tag(ListeningMode.holdToTalk)
                }
                if case .failed(let reason) = model.engineState {
                    Text(reason)
                    Button("Retry loading models", action: model.retryLoadingModels)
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
                Toggle(isOn: Binding(get: { model.requireWakeWord }, set: { model.requireWakeWord = $0 })) {
                    Text("Require “Mercury” before commands")
                    Text("“Mercury, scroll down.” Other speech is ignored. Always-on mode only.")
                }
                .disabled(model.listeningMode != .alwaysOn)
                Toggle(isOn: Binding(get: { model.allowFollowUps }, set: { model.allowFollowUps = $0 })) {
                    Text("Allow follow-up commands for 10 seconds")
                    Text(model.requireSpeaker ? "Wake-free commands require a voice match. Confirmations still need “Mercury”." : "Anyone nearby can give commands during the countdown. Say “never mind” to end it. Confirmations still need “Mercury”.")
                }
                .disabled(!model.requireWakeWord || model.listeningMode != .alwaysOn)
                LabeledContent("Mute / unmute", value: "⌃⌥M")
            }
            SpeakerSettings(model: model)
            Section("Cua Driver") {
                Toggle("Use Cua Driver for background scrolling", isOn: $cuaScrolling)
                Toggle("Targeted clicks", isOn: $cuaClicks)
                Toggle("Focus running apps and windows", isOn: $cuaFocus)
                Toggle("Insert text in focused fields", isOn: $cuaTyping)
                Text("Cua reads window contents and receives typed text when insertion is enabled. Its telemetry defaults to on. Its history and recording settings apply. Other Cua clients can invalidate targets. Focus brings windows forward. Mercury never retries input.")
                    .font(.caption)
            }
            Section("Safety") {
                Toggle(isOn: Binding(get: { model.confirmRiskyClicks }, set: { model.confirmRiskyClicks = $0 })) {
                    Text("Ask before risky clicks")
                    Text("Check labels such as Delete, Buy and Sign Out. Default buttons, known send actions and uncertain confirmations still require approval when this is off.")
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
            if model.useManagedTargets {
                Text("Ambiguous clicks use the managed local model. Change this in Settings → Models.")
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
                if CommandLine.arguments.contains("--log-to-file") {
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
                            if !entry.heard.isEmpty {
                                Text("“\(entry.heard)”").fontWeight(.medium)
                            }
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

/// Settings → Plugins: switch plugins on or off, and drag to set which wins a shared phrase.
private struct PluginSettings: View {
    let registry: PluginRegistry

    var body: some View {
        // A List, not a Form: drag-to-reorder (onMove) needs one.
        List {
            Section {
                ForEach(registry.orderedRows) { row in
                    PluginRow(row: row, showsHandle: registry.orderedRows.count > 1, registry: registry)
                }
                .onMove { registry.move(fromOffsets: $0, toOffset: $1) }
            } header: {
                Text("Plugins add voice commands for other apps. Higher in the list wins when two plugins understand the same phrase.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .textCase(nil)
            }
            if !registry.problemRows.isEmpty {
                Section("Problems") {
                    ForEach(registry.problemRows) { row in
                        PluginRow(row: row, showsHandle: false, registry: registry)
                    }
                }
            }
        }
        .overlay {
            if registry.rows.isEmpty {
                ContentUnavailableView("No plugins", systemImage: "puzzlepiece.extension",
                                       description: Text("This copy of Mercury Control has no plugins."))
            }
        }
    }
}

private struct PluginRow: View {
    let row: PluginRegistry.Row
    let showsHandle: Bool
    let registry: PluginRegistry

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            if showsHandle {
                Image(systemName: "line.3.horizontal").foregroundStyle(.tertiary)
            }
            Toggle("", isOn: Binding(get: { row.isOn }, set: { registry.setEnabled(row.pluginID, $0) }))
                .labelsHidden()
                .toggleStyle(.switch)
                .disabled(!row.canToggle)
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline) {
                    if row.hasProblem {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.yellow)
                    }
                    Text(row.name).fontWeight(.medium)
                    Spacer()
                    Text(row.version).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
                if !row.summary.isEmpty {
                    Text(row.summary).font(.callout).foregroundStyle(.secondary)
                }
                Text(row.statusText).font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
    }
}
