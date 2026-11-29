import AppKit
import ApplicationServices
import AVFoundation
import Speech

/// Permission checks and shortcuts to the right System Settings panes.
enum SystemPermission {
    static let bundleIdentifier = Bundle.main.bundleIdentifier ?? "dev.openflow.mac"

    /// Accessibility: needed to read the frontmost window/selection and, on most releases, to post Cmd+V.
    static var accessibilityTrusted: Bool { AXIsProcessTrusted() }

    /// Posting synthetic key events (Cmd+V / Cmd+C).
    static var canPostEvents: Bool { AXIsProcessTrusted() || CGPreflightPostEventAccess() }

    /// Input Monitoring: needed for the global shortcut (keyboard event tap).
    static var inputMonitoringGranted: Bool { CGPreflightListenEventAccess() }

    static var microphoneGranted: Bool { AVCaptureDevice.authorizationStatus(for: .audio) == .authorized }
    static var microphoneUndetermined: Bool { AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined }
    static var speechGranted: Bool { SFSpeechRecognizer.authorizationStatus() == .authorized }

    /// Kept for older call sites.
    static var canInsertText: Bool { canPostEvents }

    static func requestAccessibility() {
        let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
        _ = CGRequestPostEventAccess()
    }

    static func requestInputMonitoring() {
        _ = CGRequestListenEventAccess()
    }

    static func requestMicrophone(_ completion: @escaping @Sendable (Bool) -> Void) {
        AVCaptureDevice.requestAccess(for: .audio, completionHandler: completion)
    }

    static func requestSpeech(_ completion: @escaping @Sendable () -> Void) {
        SFSpeechRecognizer.requestAuthorization { _ in completion() }
    }

    /// True when System Settings → Keyboard → "Press 🌐 key to" is "Do Nothing", so holding Fn
    /// doesn't also trigger emoji, input switching or Apple Dictation.
    static var globeKeyDoesNothing: Bool {
        let value = CFPreferencesCopyAppValue("AppleFnUsageType" as CFString, "com.apple.HIToolbox" as CFString)
        return (value as? Int) == 0
    }

    static func openKeyboardSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.Keyboard-Settings.extension") {
            NSWorkspace.shared.open(url)
        }
    }

    static func openAccessibilitySettings() { open("Privacy_Accessibility") }
    static func openInputMonitoringSettings() { open("Privacy_ListenEvent") }
    static func openMicrophoneSettings() { open("Privacy_Microphone") }

    /// Sound settings, where a missing microphone is plugged in or chosen. Does not touch privacy grants.
    static func openSoundInputSettings() {
        let candidates = [
            "x-apple.systempreferences:com.apple.Sound-Settings.extension",
            "x-apple.systempreferences:com.apple.preference.sound"
        ]
        for string in candidates {
            guard let url = URL(string: string) else { continue }
            if NSWorkspace.shared.open(url) { return }
        }
    }
    static func openSpeechSettings() { open("Privacy_SpeechRecognition") }

    private static func open(_ anchor: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)") {
            NSWorkspace.shared.open(url)
        }
    }

    /// Clears stale Accessibility / Input Monitoring grants left by a previous build so macOS asks again.
    /// Only touches OpenFlow's own bundle identifier.
    @discardableResult
    static func resetStaleGrants() -> Bool {
        var ok = true
        for service in ["Accessibility", "ListenEvent", "PostEvent"] {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil")
            process.arguments = ["reset", service, bundleIdentifier]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            do {
                try process.run()
                process.waitUntilExit()
                if process.terminationStatus != 0 && service != "PostEvent" { ok = false }
            } catch {
                ok = false
            }
        }
        return ok
    }

    /// "Developer ID"/"Apple Development"/self-signed, or ad-hoc — ad-hoc builds lose grants on every rebuild.
    static var signingSummary: (isAdHoc: Bool, description: String) {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(Bundle.main.bundleURL as CFURL, [], &code) == errSecSuccess, let code else {
            return (true, "Unknown signature")
        }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let dict = info as? [String: Any] else { return (true, "Unsigned") }
        if let certificates = dict[kSecCodeInfoCertificates as String] as? [SecCertificate], let leaf = certificates.first {
            let name = (SecCertificateCopySubjectSummary(leaf) as String?) ?? "certificate"
            return (false, name)
        }
        return (true, "Ad-hoc signature")
    }
}
