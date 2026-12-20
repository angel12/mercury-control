import SwiftUI

@MainActor @Observable
final class ModelDownload {
    static let shared = ModelDownload()
    static let suggested = LocalModel.suggested(physical: ProcessInfo.processInfo.physicalMemory)
    private(set) var model = UserDefaults.standard.string(forKey: "managedModel")
        .flatMap(LocalModel.init(rawValue:)) ?? ModelDownload.suggested

    func select(_ choice: LocalModel) {
        guard task == nil, !LlamaServerRuntime.shared.running, choice != model else { return }
        status = nil
        message = ""
        model = choice
        UserDefaults.standard.set(choice.rawValue, forKey: "managedModel")
    }

    var status: ModelInstaller.Status?
    var task: Task<Void, Never>?
    var removing = false
    var message = ""
    var fraction = 0.0

    func run(_ selection: ModelInstaller.Selection?, for approved: LocalModel) {
        guard task == nil, model == approved, !LlamaServerRuntime.shared.running else { return }
        let installer = model.installer
        fraction = 0
        let remove = selection == nil
        removing = remove
        message = remove ? "Removing files…" : "Checking storage…"
        task = Task {
            do {
                if let selection {
                    try await installer.install(selection) { [self] done, total, verifying in
                        await update(done, total, verifying)
                    }
                    message = "Download verified."
                } else {
                    try await installer.remove()
                    message = "Removed local model files."
                }
            } catch {
                message = Task.isCancelled ? "Stopped. Resume to continue." : error.localizedDescription
            }
            status = await installer.status()
            task = nil
        }
    }

    private func update(_ done: Int, _ total: Int, _ verifying: Bool) {
        fraction = Double(done) / Double(total)
        message = verifying ? "Checking SHA-256…" : "Downloading \(fraction.formatted(.percent.precision(.fractionLength(1))))"
    }
}

struct ModelDownloadView: View {
    @State private var download = ModelDownload.shared
    @State private var vision = false
    @State private var approving = false
    @State private var selection: ModelInstaller.Selection = .text
    @State private var removing = false

    var body: some View {
        let model = download.model
        let catalog = model.catalog
        Text("Downloads stay on this Mac. Starting the local model leaves your saved server settings unchanged.").font(.caption)
            .task(id: download.model) {
                let choice = download.model
                let state = await choice.installer.status()
                guard !Task.isCancelled, download.model == choice, download.task == nil else { return }
                download.status = state
            }
        if let state = download.status {
            if model == .compact {
                Text("Recommended for text. This model missed the visual calibration target in testing. Screenshots stay disabled unless both probes pass.").font(.caption)
            }
            if state.damaged {
                Text("Text files are incomplete or changed. Remove them before downloading again.")
            } else if state.installed {
                Text(state.vision ? "Text and vision files installed" : "Text files installed")
            }
            if let task = download.task {
                if !download.removing {
                    ProgressView(value: download.fraction)
                    Button("Cancel download") { task.cancel() }
                }
            } else if !LlamaServerRuntime.shared.running {
                if !state.installed && !state.damaged {
                    Toggle("Include F16 vision projector (\(catalog.projector.bytes / 1_000_000) MB)", isOn: $vision)
                }
                HStack {
                    if !state.damaged && !state.vision {
                        Button(state.partial ? "Resume…" : state.installed ? "Download vision projector…" : "Download…") {
                            selection = state.installed ? .projector : vision ? .textAndVision : .text
                            approving = true
                        }
                        .alert("Download \(model.rawValue)?", isPresented: $approving) {
                            Button("Download") { download.run(selection, for: model) }
                            Button("Cancel", role: .cancel) {}
                        } message: {
                            let size = ByteCountFormatter.string(fromByteCount: Int64(selection.bytes(in: catalog)), countStyle: .decimal)
                            Text("Approximately \(size) from \(catalog.source.absoluteString) (Apache 2.0). Revision \(catalog.revision). Files stay on this Mac until removed.")
                        }
                    }
                    if state.installed || state.partial || state.damaged {
                        Button("Remove files…", role: .destructive) { removing = true }
                            .alert("Remove \(model.rawValue) files, including partial downloads?", isPresented: $removing) {
                                Button("Remove", role: .destructive) { download.run(nil, for: model) }
                                Button("Cancel", role: .cancel) {}
                            }
                    }
                }
            }
        }
        if !download.message.isEmpty { Text(download.message).font(.callout) }
        if download.status?.installed != true {
            Link("Model and license", destination: catalog.source.appending(path: "tree/\(catalog.revision)"))
        }
    }
}
