import AppKit
import ApplicationServices
import AVFoundation

/// What macOS has to allow before Friday can hear, type, and own the Fn key.
struct SystemSetup: Equatable {
    var microphone = false
    var accessibility = false
    /// macOS leaves the Fn (Globe) key alone when pressed.
    var fnKeyFree = false

    static func current() -> SystemSetup {
        CFPreferencesAppSynchronize("com.apple.HIToolbox" as CFString)
        let fnUsage = CFPreferencesCopyAppValue("AppleFnUsageType" as CFString, "com.apple.HIToolbox" as CFString) as? Int
        return SystemSetup(
            microphone: AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
            accessibility: AXIsProcessTrusted(), fnKeyFree: fnUsage == 0)
    }

    enum Pane: String {
        case microphone = "com.apple.preference.security?Privacy_Microphone"
        case accessibility = "com.apple.preference.security?Privacy_Accessibility"
        case keyboard = "com.apple.Keyboard-Settings.extension"
    }

    @MainActor
    static func open(_ pane: Pane) {
        if pane == .accessibility {
            // Asking adds Friday to the list, so there is a switch to turn on.
            _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
        }
        if let url = URL(string: "x-apple.systempreferences:" + pane.rawValue) { NSWorkspace.shared.open(url) }
    }
}
