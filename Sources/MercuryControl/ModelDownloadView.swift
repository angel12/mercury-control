import SwiftUI

@MainActor @Observable
final class ModelDownload {
    static let shared = ModelDownload()
    var status: ModelInstaller.Status?
    var task: Task<Void, Never>?
    var removing = false
    var message = ""
    var fraction = 0.0

    func run(_ selection: ModelInstaller.Selection?) {
        guard task == nil else { return }
        fraction = 0
        let remove = selection == nil
        removing = remove
        message = remove ? "Removing files…" : "Checking storage…"
        task = Task {
            do {
                if let selection {
                    try await ModelInstaller.shared.install(selection) { [self] done, total, verifying in
                        await update(done, total, verifying)
                    }
                    message = "Download verified."
                } else {
                    try await ModelInstaller.shared.remove()
                    message = "Removed local model files."
                }
            } catch {
                message = Task.isCancelled ? "Stopped. Resume to continue." : error.localizedDescription
            }
            status = await ModelInstaller.shared.status()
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
        Text("Downloads stay on this Mac. Starting the local model leaves your saved server settings unchanged.").font(.caption)
            .task { download.status = await ModelInstaller.shared.status() }
        if let state = download.status {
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
                    Toggle("Include F16 vision projector (899 MB)", isOn: $vision)
                }
                HStack {
                    if !state.damaged && !state.vision {
                        Button(state.partial ? "Resume…" : state.installed ? "Download vision projector…" : "Download…") {
                            selection = state.installed ? .projector : vision ? .textAndVision : .text
                            approving = true
                        }
                        .alert("Download Qwen4 files?", isPresented: $approving) {
                            Button("Download") { download.run(selection) }
                            Button("Cancel", role: .cancel) {}
                        } message: {
                            let size = ByteCountFormatter.string(fromByteCount: Int64(selection.bytes), countStyle: .decimal)
                            Text("Approximately \(size) from huggingface.co/unsloth/Qwen4-35B-A3B-GGUF (Apache 2.0). Revision \(ModelCatalog.qwen.revision). Files stay on this Mac until removed.")
                        }
                    }
                    if state.installed || state.partial || state.damaged {
                        Button("Remove files…", role: .destructive) { removing = true }
                            .alert("Remove all managed Qwen4 files, including partial downloads?", isPresented: $removing) {
                                Button("Remove", role: .destructive) { download.run(nil) }
                                Button("Cancel", role: .cancel) {}
                            }
                    }
                }
            }
        }
        if !download.message.isEmpty { Text(download.message).font(.callout) }
        if download.status?.installed != true {
            Link("Model and license", destination: ModelCatalog.qwen.source.appending(path: "tree/\(ModelCatalog.qwen.revision)"))
        }
    }
}
