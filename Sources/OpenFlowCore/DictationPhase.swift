import Foundation

/// The single dictation phase shown by Home, the menu bar and the overlay.
public enum DictationPhase: String, Sendable, Equatable, CaseIterable {
    case idle
    /// The microphone is open.
    case listening
    /// Recorded audio is being turned into text.
    case transcribing
    /// A model is cleaning up the transcript or applying a spoken command.
    case refining
    /// The text is being put into the target app.
    case inserting

    public var isListening: Bool { self == .listening }

    /// Recording has stopped and the take is still being worked on.
    public var isProcessing: Bool {
        switch self {
        case .transcribing, .refining, .inserting: true
        case .idle, .listening: false
        }
    }

    /// Short name of the stage. Only `idle` reads as ready.
    public var title: String {
        switch self {
        case .idle: "Ready"
        case .listening: "Listening"
        case .transcribing: "Transcribing"
        case .refining: "Refining"
        case .inserting: "Inserting"
        }
    }
}

/// Hands out a token per dictation so work from a cancelled or replaced take can be recognized and dropped.
public struct GenerationGate: Sendable, Equatable {
    public private(set) var current = 0

    public init() {}

    /// Starts a new generation. Every older token stops being current.
    public mutating func begin() -> Int {
        current += 1
        return current
    }

    /// Cancels the running generation without starting a new one.
    public mutating func invalidate() { current += 1 }

    public func isCurrent(_ token: Int) -> Bool { token == current }
}

public enum ElapsedTime {
    /// "0:07", "12:34", "1:02:03". Negative and non-finite values read as zero.
    public static func string(_ seconds: TimeInterval) -> String {
        let total = seconds.isFinite ? max(0, Int(seconds)) : 0
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        let padded = secs < 10 ? "0\(secs)" : "\(secs)"
        if hours > 0 { return "\(hours):\(minutes < 10 ? "0\(minutes)" : "\(minutes)"):\(padded)" }
        return "\(minutes):\(padded)"
    }
}
