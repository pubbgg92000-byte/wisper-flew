import Foundation

/// Whether dictation can start, based only on how many input devices are connected.
/// The app counts devices; tests pass the count and never need a microphone.
public enum DictationMicrophoneGate {
    /// Short enough for the one-line overlay.
    public static let missingOverlayMessage = "No microphone connected. Plug in or select one."
    /// Home, menu bar, and the Sound settings hint.
    public static let missingStatusMessage = "Microphone is not connected. Plug in a microphone or select one in System Settings → Sound → Input."
    /// Shown when the input disappears during a take that cannot be transcribed.
    public static let disconnectedOverlayMessage = "Microphone disconnected"
    public static let disconnectedStatusMessage = "Microphone disconnected. Plug it back in or select another mic."

    public struct Decision: Equatable, Sendable {
        public var canRecord: Bool
        public var overlayMessage: String?
        public var statusMessage: String?
        /// Open System Settings → Sound so the user can plug in or choose an input.
        public var opensSoundInputSettings: Bool
    }

    /// `connectedInputCount` is the number of CoreAudio devices that have an input stream.
    /// One or more means dictation can start, including when a saved device is missing and the system default is used.
    public static func evaluate(connectedInputCount: Int) -> Decision {
        guard connectedInputCount > 0 else {
            return Decision(
                canRecord: false,
                overlayMessage: missingOverlayMessage,
                statusMessage: missingStatusMessage,
                opensSoundInputSettings: true
            )
        }
        return Decision(canRecord: true, overlayMessage: nil, statusMessage: nil, opensSoundInputSettings: false)
    }
}
