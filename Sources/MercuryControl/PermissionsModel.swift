import AppKit
import ApplicationServices
import AVFoundation
import Observation

/// Tracks the TCC permissions Mercury needs. Accessibility has no change callback, so
/// `refresh()` is polled while the onboarding window is open.
@MainActor
@Observable
final class PermissionsModel {
    private(set) var microphone: AVAuthorizationStatus = .notDetermined
    private(set) var accessibilityTrusted = false

    var allGranted: Bool { microphone == .authorized && accessibilityTrusted }

    init() { refresh() }

    func refresh() {
        microphone = AVCaptureDevice.authorizationStatus(for: .audio)
        accessibilityTrusted = AXIsProcessTrusted()
    }

    func requestMicrophone() {
        if microphone == .notDetermined {
            AVCaptureDevice.requestAccess(for: .audio) { _ in
                Task { @MainActor in self.refresh() }
            }
        } else {
            open("x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")
        }
    }

    func requestAccessibility() {
        // Shows the system prompt the first time and adds Mercury to the Accessibility list.
        let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        if !AXIsProcessTrustedWithOptions(options) {
            open("x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
        }
        refresh()
    }

    private func open(_ url: String) {
        if let url = URL(string: url) { NSWorkspace.shared.open(url) }
    }
}
