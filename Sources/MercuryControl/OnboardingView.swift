import AVFoundation
import SwiftUI

struct OnboardingView: View {
    let permissions: PermissionsModel
    let onDone: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack(spacing: 14) {
                MascotView(status: .listening)
                    .frame(width: 64, height: 64)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Welcome to Mercury Control").font(.title2.bold())
                    Text("Control your Mac with your voice. Everything runs on this Mac.")
                        .foregroundStyle(.secondary)
                }
            }

            PermissionRow(
                title: "Microphone",
                detail: "Hear your commands. Audio never leaves your Mac.",
                granted: permissions.microphone == .authorized,
                action: permissions.requestMicrophone
            )
            PermissionRow(
                title: "Accessibility",
                detail: "Read what's on screen and click, scroll and type for you.",
                granted: permissions.accessibilityTrusted,
                action: permissions.requestAccessibility
            )

            PermissionRow(
                title: "Camera (optional)",
                detail: "Eye tracking: \"click this\", \"focus this window\". Video never leaves your Mac.",
                granted: permissions.camera == .authorized,
                action: permissions.requestCamera
            )

            HStack {
                Text("Mute anytime with ⌃⌥M.").font(.callout).foregroundStyle(.secondary)
                Spacer()
                Button(permissions.allGranted ? "Done" : "Continue without all permissions", action: onDone)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: 480)
        .task {
            // Accessibility has no change notification; poll while this window is open.
            while !Task.isCancelled {
                permissions.refresh()
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }
}

private struct PermissionRow: View {
    let title: String
    let detail: String
    let granted: Bool
    let action: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: granted ? "checkmark.circle.fill" : "circle")
                .font(.title2)
                .foregroundStyle(granted ? .green : .secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.headline)
                Text(detail).font(.callout).foregroundStyle(.secondary)
            }
            Spacer()
            if !granted {
                Button("Grant…", action: action)
            }
        }
        .padding(12)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10))
    }
}
