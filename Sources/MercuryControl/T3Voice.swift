import AVFoundation
import SwiftUI

/// Separate from the generic click confirmation and recent-action history. A write
/// consumes its review before doing any I/O, including the final state check.
@MainActor @Observable
final class T3Voice {
    private var dispatching = false
    private var request: Task<Void, Never>?
    private var dismissal: Task<Void, Never>?
    private var review: T3Review?
    private var panel: NSPanel?
    private let speech = AVSpeechSynthesizer()
    private var playback: Task<Void, Never>?
    var permitted: @MainActor () -> Bool = { false }
    var onPlayback: ((Bool) -> Void)?
    var active: Bool { request != nil || review != nil || playback != nil }
    var reviewID: String? { review?.requestID }
    var reviewing: Bool { review != nil }
    private(set) var result = ""
    var presentPanel = true

    func cancel() {
        // Once submitted, let the reply or launch reconciliation finish. Losing
        // this receipt can cause a user to repeat a write that already succeeded.
        guard !dispatching else { return }
        request?.cancel()
        request = nil
        review = nil
        dismissal?.cancel()
        panel?.orderOut(nil)
        panel = nil
        result = ""
        if playback != nil {
            playback?.cancel()
            playback = nil
            speech.stopSpeaking(at: .immediate)
            onPlayback?(false)
        }
    }

    func interruptRequest() {
        guard request != nil, !dispatching else { return }
        interruptBeforeDispatch()
    }

    func interruptBeforeDispatch() {
        guard !dispatching else { return }
        cancel()
        show("T3 request interrupted before dispatch. Nothing was sent.")
    }

    private func show(_ text: String, review: T3Review? = nil) {
        guard !Task.isCancelled else { return }
        self.review = review
        result = text
        if presentPanel {
            let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 490, height: review == nil ? 240 : 430),
                                styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false)
            panel.title = review == nil ? "Mercury · T3 Code" : "Mercury · Review T3 request"
            panel.level = .floating
            panel.isReleasedWhenClosed = false
            panel.hidesOnDeactivate = false
            panel.contentView = NSHostingView(rootView: VStack(alignment: .leading, spacing: 14) {
                ScrollView {
                    Text(verbatim: text).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                }
                Divider()
                if review != nil {
                    Text("Say “Mercury, T3 confirm” within 45 seconds or “Mercury, cancel” before giving another command.").bold()
                }
                Button(review == nil ? "Dismiss" : "Cancel") { [weak self] in self?.cancel() }
            }.padding(20))
            panel.center()
            panel.orderFrontRegardless()
            self.panel = panel
        }
        dismissal = Task { [weak self] in
            try? await Task.sleep(until: review?.deadline ?? .now + .seconds(20), clock: .continuous)
            guard !Task.isCancelled else { return }
            self?.review = nil
            self?.panel?.orderOut(nil)
            self?.panel = nil
            self?.result = ""
        }
    }

    private func speak(_ message: String) {
        dismissal?.cancel()
        onPlayback?(true)
        speech.speak(AVSpeechUtterance(string: message))
        playback = Task { [weak self] in
            repeat { try? await Task.sleep(for: .milliseconds(250)) }
            while !Task.isCancelled && self?.speech.isSpeaking == true
            guard !Task.isCancelled else { return }
            self?.cancel()
        }
    }

    func handle(_ command: T3Command, connection: T3Connection, spokenAt: ContinuousClock.Instant) {
        guard !dispatching else { return }
        let pending = review
        cancel()
        if command == .cancel { return }
        if command == .confirm && pending == nil { show(T3Failure.changed.rawValue); return }
        if command == .invalid { show(T3Failure.invalid.rawValue); return }
        request = Task { [weak connection] in
            defer { if !Task.isCancelled { dispatching = false; request = nil } }
            guard let connection else { return }
            do {
                let session = try await connection.connectSession()
                defer { session.close() }
                guard permitted() else { return }
                if command == .confirm, let pending {
                    let outcome = try await session.confirm(pending, options: connection.options,
                                                            spokenAt: spokenAt, permitted: permitted,
                                                            willDispatch: { self.dispatching = true })
                    show(permitted() ? outcome.message : "T3 processed the confirmed request.")
                } else if command.writes {
                    let proposal = try await session.prepare(command, options: connection.options)
                    show(proposal.preview, review: T3Review(proposal: proposal))
                } else {
                    let directory = try await session.directory(projectsOnly: command == .projects)
                    try Task.checkCancellation()
                    switch command {
                    case .projects:
                        let titles = directory.projects.map(\.title)
                        show(titles.isEmpty ? "No active projects." : titles.joined(separator: "\n"))
                    case .threads(let name):
                        let project = try directory.project(name)
                        let rows = directory.threads.filter { $0.projectId == project.id }.map { "\($0.title) · \($0.progress)" }
                        show(rows.isEmpty ? "No active threads." : rows.joined(separator: "\n"))
                    case .attention: show(directory.summary)
                    case .status(let name):
                        let thread = try directory.thread(name)
                        show("\(thread.title) · \(thread.progress) · \(thread.providerInstanceId) · \(thread.model)")
                    case .read(let name):
                        let detail = try await session.detail(directory.thread(name), messages: true)
                        try Task.checkCancellation()
                        guard let text = detail.items.first(where: { $0.type == "assistant_message" })?.text,
                              !text.isEmpty else { show("No recent assistant message."); return }
                        show(text)
                        speak(text)
                    case .open(let name):
                        let project = try directory.parent(directory.thread(name))
                        let root = project.workspaceRoot
                        var folder: ObjCBool = false
                        guard root.hasPrefix("/"), !root.hasPrefix("//"),
                              FileManager.default.fileExists(atPath: root, isDirectory: &folder), folder.boolValue,
                              NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: root) else {
                            show("Thread selection unavailable. Couldn’t open the local project folder.")
                            return
                        }
                        show("Opened the project folder in Finder. T3 desktop thread selection is unavailable.")
                    default: throw T3Failure.invalid
                    }
                }
            } catch {
                guard !Task.isCancelled else { return }
                show((error as? T3Ambiguous)?.prompt ?? (error as? T3Failure)?.rawValue ??
                     (error as? T3Error)?.rawValue ?? "Couldn’t verify T3 Code access or state.")
            }
        }
    }
}
