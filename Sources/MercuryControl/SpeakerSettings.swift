import SwiftUI

struct SpeakerSettings: View {
    nonisolated static let passage = "This morning I opened the window and watched the sun rise above the hills. Later I walked to the market to buy apples and some bread. On the way home I stopped by the library to return a book. Tomorrow I will meet a friend for coffee and take a walk along the river before heading back to work."
    let model: AppModel
    @State private var confirmDelete = false

    var body: some View {
        Section("Voice profile · experimental") {
            Toggle("Match my voice for wake-free commands", isOn: Binding(
                get: { model.requireSpeaker }, set: { model.requireSpeaker = $0 }
            ))
            .disabled(model.enrolling || model.speaker.busy || (!model.requireSpeaker && !model.speaker.enrolled))
            Text("Applies after “Mercury” alone and during follow-ups. A failed match ends the window. Anyone can still use a fresh wake phrase. Voice matching never approves actions.")
                .font(.caption)
            if !model.speaker.ready {
                Button("Prepare voice models") { Task { await model.speaker.prepare(download: true) } }
                    .disabled(model.speaker.busy)
                Text("Downloads missing models from Hugging Face. No microphone audio is sent.").font(.caption)
            } else if !model.enrolling {
                Text("Use Always on, require “Mercury” and enable follow-ups. In a quiet room, read the passage aloud at a steady pace for 15 seconds. Recording pauses commands, replaces your profile and enables matching. Only a voice template is saved in Keychain.")
                    .font(.caption)
                Button("Record my voice for 15 seconds") { model.recordSpeaker() }
                    .disabled(!model.canEnroll)
            }
            if model.speaker.ready {
                Text(Self.passage)
                    .italic()
            }
            if !model.enrollmentMessage.isEmpty { Text(model.enrollmentMessage).bold() }
            if model.enrolling && !model.speaker.busy {
                Button("Cancel recording") { model.cancelEnrollment() }
            }
            if model.speaker.usesSimilarityFloor {
                Text("Short phrases may be missed. Say “Mercury” with your command or record again in a quiet room.")
            }
            if !model.speaker.message.isEmpty && model.enrollmentMessage.isEmpty { Text(model.speaker.message) }
            Button("Delete voice profile…", role: .destructive) { confirmDelete = true }
                .disabled(model.enrolling || model.speaker.busy)
                .confirmationDialog("Delete the voice template from Keychain?", isPresented: $confirmDelete) {
                    Button("Delete profile", role: .destructive) { Task { await model.deleteSpeaker() } }
                }
        }
        .task {
            if !model.speaker.ready { await model.speaker.prepare(download: false) }
        }
        .onDisappear { model.cancelEnrollment() }
    }
}
