import MercuryCore
import Security
import SwiftUI

protocol SecretStore: Sendable {
    func read(_ account: String) throws -> String?
    func store(_ value: String?, for account: String) throws
}

struct ModelKeychain: SecretStore {
    var service = "MercuryControl.ModelEndpoint"
    private func query(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }

    func read(_ account: String) throws -> String? {
        var lookup = query(account)
        lookup[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(lookup as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data,
              let value = String(data: data, encoding: .utf8) else { throw ModelError.credentials }
        return value
    }

    func store(_ value: String?, for account: String) throws {
        var item = query(account)
        guard let value else {
            let status = SecItemDelete(item as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else { throw ModelError.credentials }
            return
        }
        let update = [kSecValueData as String: Data(value.utf8)]
        let status = SecItemUpdate(item as CFDictionary, update as CFDictionary)
        if status == errSecItemNotFound {
            item[kSecValueData as String] = Data(value.utf8)
            guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else { throw ModelError.credentials }
        } else if status != errSecSuccess { throw ModelError.credentials }
    }
}

extension ModelEndpoint {
    static let defaultsKey = "modelEndpoint.v1"
    static func load(from defaults: UserDefaults = .standard) -> Self {
        guard let data = defaults.data(forKey: defaultsKey),
              let saved = try? JSONDecoder().decode(Self.self, from: data) else { return Self() }
        return saved
    }

    func provider(key: String = "", secrets: any SecretStore = ModelKeychain(),
                  validateImage: VisualTarget.Current? = nil) async throws -> OpenAICompatibleProvider {
        let token = try await resolvedKey(key, secrets: secrets)
        return try OpenAICompatibleProvider(self, key: token, imageConsent: allowsCapture && validateImage != nil,
                                             validateImage: validateImage)
    }

    /// This capability only exists inside the generated-image test. No
    /// screenshot provider is created until the user saves a passing result.
    func testCoordinates() async throws {
        guard try resolve().locality == .loopback, vision, !model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw ModelError.endpoint }
        let token = try await resolvedKey("", secrets: ModelKeychain())
        let probe = try OpenAICompatibleProvider(self, key: token, imageConsent: true)
        try await VisualCalibration.check(probe)
    }

    private func resolvedKey(_ key: String, secrets: any SecretStore) async throws -> String? {
        let (base, locality) = try resolve()
        if case .network = locality, !networkConsent { throw ModelError.networkDisabled }
        try Task.checkCancellation()
        let token: String?
        if key.isEmpty {
            token = try await Task.detached { try secrets.read(base.absoluteString) }.value
            try Task.checkCancellation()
        } else {
            token = key
        }
        return token
    }
}

extension LlamaServerRuntime {
    func saveConfiguredEndpoint(_ endpoint: ModelEndpoint, defaults: UserDefaults = .standard) throws {
        guard endpoint != ModelEndpoint.load(from: defaults) else { return }
        defaults.set(try JSONEncoder().encode(endpoint), forKey: ModelEndpoint.defaultsKey)
        if !managedSelected { visualAccessChanged?() }
    }

    // Credentials may select a different backend even at the same loopback URL.
    // Revoke before the Keychain hop, including if the write ultimately fails.
    func revokeConfiguredVision(for account: String, defaults: UserDefaults = .standard) throws {
        var saved = ModelEndpoint.load(from: defaults)
        guard (try? saved.resolve().base.absoluteString) == account else { return }
        saved.pixelTestPassed = nil
        saved.visualMode = nil
        try saveConfiguredEndpoint(saved, defaults: defaults)
    }
}

struct ModelSettings: View {
    let s1: S1Service
    let permissions: PermissionsModel
    @Bindable var model: AppModel
    private let runtime = LlamaServerRuntime.shared
    @State private var report = ""
    @State private var advice = ""

    private static func memoryHeadroom() -> UInt64 {
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: stats) / MemoryLayout<integer_t>.stride)
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }
        let result = withUnsafeMutablePointer(to: &stats) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(host, HOST_VM_INFO64, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return 0 }
        return (UInt64(stats.free_count) + UInt64(stats.inactive_count)) * UInt64(getpagesize())
    }

    private func refreshCapacity() async {
        let choice = ModelDownload.shared.model
        let state = await choice.installer.status()
        guard !Task.isCancelled, choice == ModelDownload.shared.model else { return }
        #if arch(arm64)
        let supported = true
        #else
        let supported = false
        #endif
        let disk = try? ModelInstaller.freeSpace(.applicationSupportDirectory)
        let result = ModelCapacity.recommend(appleSilicon: supported, physical: ProcessInfo.processInfo.physicalMemory,
                                             available: Self.memoryHeadroom(), disk: UInt64(max(0, disk ?? 0)),
                                             textBytesOnDisk: UInt64(state.textBytesOnDisk),
                                             textBytes: choice.textBytes, residentBytes: choice.residentBytes)
        advice = switch result {
        case .fits: "Estimated memory includes vision. Disk estimate covers text weights only. Mapped files can increase memory use."
        case .busy: "Free up memory before running this model locally."
        case .lowDisk: "Insufficient disk space or disk capacity unavailable."
        case .lowMemory: "This model exceeds the recommended memory budget."
        case .unsupported: "Local inference requires Apple silicon."
        }
    }

    @State private var endpoint = ModelEndpoint.load()
    @State private var key = ""
    @State private var models: [String] = []
    @State private var status = ""
    @State private var canCancel = false
    @State private var operation: Task<Void, Never>?

    @ViewBuilder
    private func calendarActions(_ review: CalendarDraftReview, revision: UUID) -> some View {
        switch review.calendarStep {
        case .idle:
            Text("Choose an app to open the event details, save directly without guests, or export a file.").font(.caption)
            HStack {
                Menu("Open in…") {
                    ForEach(CalendarEditor.allCases, id: \.self) { editor in
                        Button(editor.rawValue) { review.prepareEditor(editor, revision: revision) }
                    }
                }
                Button("Add to Calendar…") {
                    review.prepareCalendar(revision: revision, using: .live(deadline: review.draft.deadline))
                }
                Button("Export .ics…") { review.export(revision: revision) }
            }
            .disabled(!review.canExport)
        case .requesting, .verifying:
            HStack {
                if case .verifying = review.calendarStep { Text("Verifying app…") }
                else { Text("Checking calendar access…") }
                Button("Cancel") { review.cancelCalendar() }
            }
        case .editor(let id, let editor):
            Text("Open a temporary .ics file in \(editor.rawValue)? The app may import or sync the event. It includes the title and schedule but no attendees. Check the destination calendar before saving.")
            HStack {
                Button("Cancel") { review.cancelCalendar() }
                Button("Open in \(editor.rawValue)") { review.confirmEditor(id) }
                    .disabled(!review.canConfirmCalendar)
            }
        case .confirming(let id):
            Text("Create this event in your default calendar? It may sync or be visible to others if shared. No invitations will be sent.")
            HStack {
                Button("Cancel") { review.cancelCalendar() }
                Button("Create Event") { review.confirmCalendar(id) }
                    .disabled(!review.canConfirmCalendar)
            }
        case .saving:
            Text("Adding event…")
        }
    }

    var body: some View {
        Form {
            if let review = model.calendarDraft {
                Section("Review Calendar draft") {
                    let revision = review.draft.revision
                    Text(review.draft.summary).font(.headline)
                    let paused = review.draft.paused
                    if paused {
                        Text("Draft paused. The original 90-second deadline still applies.")
                    } else if review.openingCalendar {
                        Text("Opening Apple Calendar…")
                    } else if review.draft.start == nil {
                        Text("Say “Mercury, set time to noon” or “Mercury, set time to one PM”.")
                    }
                    if !paused, review.destination == nil {
                        Text("To revise, say “Mercury, change name to Alex”, “Mercury, remove name”, “Mercury, change time to one PM” or “Mercury, make it 30 minutes”.").font(.caption)
                    }
                    if !paused, review.canSearchInvitees {
                        Text("\(review.inviteeHint) Say “Mercury, fill invitee”. Choose the matching contact and send in the editor. Mercury never selects a contact or sends an invitation.").font(.caption)
                    }
                    if let editor = review.destination {
                        Text("Check \(editor.rawValue) for the event or import prompt. Make changes there. Ending this task won’t undo an import.")
                    } else {
                        calendarActions(review, revision: revision)
                    }
                    HStack {
                        Button(paused ? "Resume" : "Pause") {
                            guard review.draft.revision == revision else { return }
                            review.setPaused(!paused)
                        }
                        Button(review.destination == nil ? "Discard" : "Finish") { review.stop() }
                    }
                    if let error = review.error { Text(error).foregroundStyle(.red) }
                }
            }
            Section("OpenAI-compatible server") {
                Text("Test an optional model server. Visual targeting requires separate opt-in on a loopback server.")
                    .font(.callout)
                TextField("Server URL", text: Binding(get: { endpoint.address }, set: { address in
                    guard address != endpoint.address else { return }
                    endpoint.address = address
                    models = []
                    if !key.isEmpty { status = "Cleared the unsaved key because the server changed." }
                    else if !status.hasPrefix("Cleared the unsaved key") { status = "" }
                    key = ""
                }))
                TextField("Model ID", text: $endpoint.model)
                SecureField("API key", text: Binding(get: { key }, set: { value in
                    if value != key {
                        endpoint.pixelTestPassed = nil
                        endpoint.visualMode = nil
                        key = value
                    }
                }), prompt: Text("Blank uses saved key"))
                Stepper("Timeout: \(endpoint.timeout) seconds", value: $endpoint.timeout, in: 1...120)
                Toggle("Supports JSON schema", isOn: $endpoint.structured)
                Toggle("Supports vision", isOn: $endpoint.vision)
                if let destination = try? endpoint.resolve(), case .network(let host) = destination.locality {
                    Toggle("Allow network requests to \(host)", isOn: $endpoint.networkConsent)
                    Text("Discovery and tests send the API key if set. Tests also send the model ID and a fixed prompt. No audio, transcripts or screen content are sent.")
                        .font(.caption)
                    if destination.base.scheme?.lowercased() == "http" {
                        Text("HTTP sends credentials in clear text. Use HTTPS for network servers.").foregroundStyle(.orange)
                    }
                }
            }
            .disabled(operation != nil)
            if !runtime.managedSelected, endpoint.vision, (try? endpoint.resolve().locality) == .loopback {
                Section("Visual targeting") {
                    Text("For unmatched “click …” commands, send the spoken request and focused window image to this local server. Windows may contain sensitive information. A loopback proxy can forward images. Only use a trusted server with forwarding disabled. Mercury keeps captures in memory.").font(.caption)
                    Button("Test visual coordinates") { run(.calibrate) }
                        .disabled(!key.isEmpty)
                    if !key.isEmpty { Text("Save the API key before testing visual coordinates.").font(.caption) }
                    Text("Sends two generated images of red circles, without capturing the screen. A passing pixel test is required to enable screenshots.").font(.caption)
                    Picker("Window screenshots", selection: $endpoint.visualMode) {
                        Text("Off").tag(ModelEndpoint.VisualMode?.none)
                        Text("Preview only").tag(ModelEndpoint.VisualMode?.some(.preview))
                        Text("Ask before every click").tag(ModelEndpoint.VisualMode?.some(.confirm))
                    }
                    .disabled(endpoint.pixelTestPassed != true)
                    Text("Save to apply. Changing the URL, model or key resets screenshot access. Screen Recording permission lets Mercury capture the window. Relaunch Mercury after granting it if needed.").font(.caption)
                    if endpoint.visualMode != nil {
                        screenRecordingAccess
                    }
                }
                .disabled(operation != nil)
            }
            Section("Local capacity") {
                let download = ModelDownload.shared
                Picker("Local model", selection: Binding(get: { download.model }, set: { download.select($0) })) {
                    ForEach(LocalModel.allCases, id: \.self) { model in
                        Text(model.rawValue).tag(model)
                    }
                }
                .disabled(runtime.running || download.task != nil || operation != nil)
                if ProcessInfo.processInfo.physicalMemory >= 16 << 30 {
                    Text("Suggested for this Mac: \(ModelDownload.suggested.rawValue)").font(.caption)
                }
                Text("\(ByteCountFormatter.string(fromByteCount: Int64(download.model.textBytes), countStyle: .decimal)) of text weights")
                Text(advice).font(.callout)
                Button("Check again") { Task { await refreshCapacity() } }
                ModelDownloadView().id(download.model)
            }
            Section("Managed local model") {
                if !runtime.available {
                    Text("Requires the Apple silicon app build with llama.cpp bundled.")
                } else {
                    switch runtime.state {
                    case .starting: ProgressView("Loading local weights…")
                    case .ready: Text("Ready on this Mac")
                    case .failed(let error): Text(error).font(.callout)
                    case .stopped: Text("Stopped")
                    case .stopping: ProgressView("Unloading local weights…")
                    }
                    if !runtime.message.isEmpty { Text(runtime.message).font(.callout) }
                    HStack {
                        if runtime.running && runtime.state != .stopping {
                            Button("Stop local model") { operation?.cancel(); runtime.stop() }
                        } else if !runtime.running {
                            Button("Start local model") { report = ""; status = ""; runtime.start(model: ModelDownload.shared.model) }
                                .disabled(operation != nil || ModelDownload.shared.task != nil ||
                                          ModelDownload.shared.status?.installed != true)
                        }
                        if runtime.managedSelected {
                            Button("Use configured server") {
                                report = ""
                                status = ""
                                runtime.useConfiguredServer()
                            }.disabled(operation != nil)
                        }
                    }
                    Text("Starting selects the local model for tests, comparisons and optional visual targeting. Stops after five idle minutes, on an idle memory warning or under critical memory pressure. No automatic switch to your configured server during this session.").font(.caption)
                    Toggle("Use managed model for ambiguous clicks", isOn: $model.useManagedTargets)
                        .disabled(!model.useManagedTargets && runtime.state != .ready)
                    Text("Experimental for this app session. Replaces S1 only for ambiguous clicks. The local model receives the command, app name and nearby Accessibility labels. If it stops or cannot choose, Mercury asks you to clarify.").font(.caption)
                    if runtime.endpoint?.vision == true {
                        Button("Test local visual coordinates") { run(.localCalibration) }
                            .disabled(operation != nil)
                        Picker("Local window screenshots", selection: Binding(
                            get: { runtime.endpoint?.visualMode }, set: { runtime.setVisualMode($0) })) {
                            Text("Off").tag(ModelEndpoint.VisualMode?.none)
                            Text("Preview only").tag(ModelEndpoint.VisualMode?.some(.preview))
                            Text("Ask before every click").tag(ModelEndpoint.VisualMode?.some(.confirm))
                        }.disabled(runtime.endpoint?.pixelTestPassed != true)
                        Text("The test uses generated images. Enabling screenshots sends the focused window and command to the local model for unmatched clicks. Windows may contain sensitive data. Screen Recording permission is required. Relaunch Mercury after granting it if needed. Every server restart requires a new coordinate test and screenshot choice.").font(.caption)
                        if runtime.endpoint?.visualMode != nil {
                            screenRecordingAccess
                        }
                    }
                }
            }
            Section("Calendar drafts") {
                Toggle("Allow local Calendar drafts by voice", isOn: $model.calendarDraftEnabled)
                Text("Say “Mercury, task draft lunch with Sam tomorrow at noon”. Use noon or 1 PM, optionally followed by “for 30 minutes”. Review within 90 seconds from the Mercury menu. Only adding an event requests write-only Calendar access.").font(.caption)
            }
            Section("Calendar navigation · Experimental") {
                Text("With drafts and navigation enabled, say “Mercury, task open Calendar and schedule lunch with Sam tomorrow at noon”. Review the draft before creating the event. This command needs Accessibility but no model.").font(.caption)
                Toggle("Allow voice navigation in Apple Calendar", isOn: $model.calendarNavigationEnabled)
                Text("With a local model running, say “Mercury, task open Calendar and show today in month view”. To use only the frontmost Calendar window, say “Mercury, task show today in month view”. Both commands support day, week or month view and press Today in Calendar (English only). To switch before Today, say “Mercury, change to week view”. Say “Mercury, pause task”, “Mercury, resume task” or “Mercury, stop task”. No events are edited.").font(.caption)
                if let navigation = model.calendarNavigation {
                    Button("Stop navigation") { navigation.stop() }
                }
            }
            Section("Task simulation") {
                Toggle("Allow voice simulation with a running local model", isOn: $model.voiceSimulationEnabled)
                Text("Say “Mercury, task simulate lunch with Sam”. Lunch defaults to noon. Say “change time” at review to choose noon or 1 PM. Start each reply with “Mercury” in always-on mode. Say “stop task” to exit.").font(.caption)
                if let run = model.voiceSimulation {
                    Button("Stop voice simulation") { run.stop() }
                }
                Text("Send fictional Calendar controls to the selected model. No screen access, real clicks or invitations.").font(.caption)
                Button("Simulate lunch with Sam…") {
                    if model.calendarDraft == nil && model.voiceSimulation == nil && model.calendarNavigation == nil { model.simulationSheetPresented = true }
                }
                    .disabled(model.calendarDraft != nil || model.voiceSimulation != nil || model.calendarNavigation != nil || operation != nil || (runtime.managedSelected && runtime.state != .ready))
            }
            Section("Synthetic comparison") {
                Text("Send fictional targets to the selected server and compare with the matcher and local S1 if ready. No real screen data or clicks.").font(.caption)
                Button(runtime.managedSelected ? "Compare local model" : "Compare models") { run(.compare) }
                    .disabled(runtime.managedSelected && runtime.state != .ready)
                if !report.isEmpty { Text(report).font(.caption).textSelection(.enabled) }
            }
            .disabled(operation != nil)
            Section {
                HStack {
                    Button("Discover models") { run(.discover) }.disabled(runtime.managedSelected)
                    if !models.isEmpty {
                        Menu("Choose model") {
                            ForEach(models, id: \.self) { name in Button(name) { endpoint.model = name } }
                        }
                    }
                    Button(runtime.managedSelected ? "Test local model" : "Test connection") { run(.test) }
                        .disabled(runtime.managedSelected && runtime.state != .ready)
                }
                HStack {
                    Button("Save") { run(.save) }
                    Button("Forget saved key") { run(.forget) }
                }
                Text("Keys are saved in Keychain per server URL. Changing the URL resets network permission.")
                    .font(.caption)
            }
            .disabled(operation != nil)
        }
        .formStyle(.grouped)
        .sheet(isPresented: $model.simulationSheetPresented) {
            CalendarSimulationView {
                if runtime.managedSelected { return try runtime.provider() }
                return try await endpoint.provider(key: key)
            }
        }
        .safeAreaInset(edge: .bottom) {
            HStack {
                Text(status).font(.callout)
                if canCancel { Button("Cancel") { operation?.cancel() } }
            }.padding(8)
        }
        .onChange(of: ModelDownload.shared.model) {
            report = ""
            status = ""
        }
        .task(id: ModelDownload.shared.status) { await refreshCapacity() }
        .onDisappear {
            model.calendarDraft?.cancelCalendar()
            model.simulationSheetPresented = false
            if canCancel { operation?.cancel() }
            if !key.isEmpty {
                endpoint.pixelTestPassed = nil
                endpoint.visualMode = nil
                key = ""
            }
        }
    }

    private enum Action { case discover, test, compare, save, forget, calibrate, localCalibration }

    private var screenRecordingAccess: some View {
        Button(permissions.screenRecording ? "Screen Recording allowed" : "Allow Screen Recording") {
            permissions.requestScreenRecording()
        }
        .disabled(permissions.screenRecording)
        .onAppear { permissions.refreshScreenRecording() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            permissions.refreshScreenRecording()
        }
    }

    private func run(_ action: Action) {
        guard operation == nil else { return }
        status = "Working…"
        canCancel = action == .localCalibration || action == .calibrate || action == .discover || action == .test || action == .compare
        let local = runtime.managedSelected
        operation = Task { [endpoint, key] in
            defer { operation = nil; canCancel = false }
            do {
                switch action {
                case .localCalibration:
                    try await runtime.calibrate()
                    status = "Local pixel test passed. Choose a screenshot mode for this launch."
                case .save, .forget:
                    let account = try endpoint.resolve().base.absoluteString
                    if action == .save && endpoint.model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        throw ModelError.endpoint
                    }
                    var saved = endpoint
                    if action == .forget || !key.isEmpty {
                        saved.pixelTestPassed = nil
                        saved.visualMode = nil
                        self.endpoint = saved
                        try runtime.revokeConfiguredVision(for: account)
                        try await Task.detached {
                            try ModelKeychain().store(action == .forget ? nil : key, for: account)
                        }.value
                    }
                    self.key = ""
                    if action == .save {
                        try runtime.saveConfiguredEndpoint(saved)
                        status = "Settings saved."
                    } else { status = "Key removed." }
                case .calibrate:
                    self.endpoint.pixelTestPassed = nil
                    self.endpoint.visualMode = nil
                    try await endpoint.testCoordinates()
                    try Task.checkCancellation()
                    self.endpoint.pixelTestPassed = true
                    status = "Pixel test passed. Choose a screenshot mode and save."
                case .compare, .test:
                    let provider: any ModelProvider
                    if local { provider = try runtime.provider() }
                    else { provider = try await endpoint.provider(key: key) }
                    if action == .test {
                        _ = try await provider.complete(ModelRequest(prompt: "Reply with OK.", maxTokens: 256))
                        status = "Received a model response."
                        return
                    }
                    report = ""
                    guard !provider.id.isEmpty else { throw ModelError.endpoint }
                    let result = try await ModelComparison.run(provider: provider, scorer: s1.state == .ready ? s1 : nil)
                    try Task.checkCancellation()
                    report = provider.id + "\n" + result.summary
                    status = "Comparison complete."
                case .discover:
                    models = try await endpoint.provider(key: key).models()
                    status = models.isEmpty ? "Enter a model ID manually." : "Found \(models.count) models."
                }
            } catch {
                status = Task.isCancelled ? "Cancelled." : (error as? ModelError)?.rawValue ?? (error as? VisualFailure)?.rawValue ?? "Operation failed."
            }
        }
    }
}
