import Foundation

/// Decides when the kept-ready microphone may be open. No audio code lives here, so every rule is unit-tested.
///
/// The microphone stays open for `idleMinutes` after the last dictation (the "warm window") and is then released.
/// Once released it stays closed: the watchdog, a device change and waking the Mac may not reopen it. Only a new
/// dictation, "Warm Up Mic", or turning the setting on starts a new warm window.
public struct MicrophoneKeepReady: Sendable, Equatable {
    public static let defaultIdleMinutes = 15
    /// Choices offered in Settings. 0 means "never while the Mac is in use".
    public static let idleMinuteOptions = [2, 5, 10, 15, 30, 60, 0]
    /// Wait before each retry when the microphone cannot be opened.
    public static let retryDelays: [TimeInterval] = [5, 15, 30, 60]

    public private(set) var enabled = false
    public private(set) var idleMinutes = MicrophoneKeepReady.defaultIdleMinutes
    /// The warm window ended, "Release Mic Now" was chosen, or nothing has been dictated since launch.
    public private(set) var closedByIdleTimeout = true
    /// End of the warm window. Nil when released, or when there is no time limit.
    public private(set) var warmUntil: Date?
    public private(set) var failures = 0
    private var nextAttempt = Date.distantPast
    private var configured = false

    public init() {}

    /// Applies the user's settings. The first call is the launch: with a time limit nothing opens until the first
    /// dictation; without one the microphone opens straight away.
    public mutating func configure(enabled newEnabled: Bool, idleMinutes minutes: Int, now: Date) {
        let minutes = max(0, minutes)
        let turnedOn = configured && newEnabled && !enabled
        let minutesChanged = minutes != idleMinutes
        enabled = newEnabled
        idleMinutes = minutes
        configured = true
        guard enabled else { release(); return }
        if turnedOn || minutes == 0 || (minutesChanged && !closedByIdleTimeout) { arm(now: now) }
    }

    /// Starts (or restarts) the warm window.
    public mutating func arm(now: Date) {
        closedByIdleTimeout = false
        warmUntil = idleMinutes > 0 ? now.addingTimeInterval(Double(idleMinutes) * 60) : nil
        resetBackoff()
    }

    public mutating func release() {
        closedByIdleTimeout = true
        warmUntil = nil
        resetBackoff()
    }

    /// A dictation begins: it always clears the released state. The window is measured from its end.
    public mutating func dictationStarted(now: Date) { arm(now: now) }
    public mutating func dictationEnded(now: Date) { arm(now: now) }

    /// Moves to "released" when the warm window is over. True only for the call that did it.
    public mutating func expireIfDue(now: Date) -> Bool {
        guard enabled, !closedByIdleTimeout, let warmUntil, now >= warmUntil else { return false }
        release()
        return true
    }

    /// May the microphone be open while nobody is dictating?
    public func mayOpen(now: Date) -> Bool {
        guard enabled, !closedByIdleTimeout else { return false }
        return warmUntil.map { now < $0 } ?? true
    }

    /// Same, for automatic retries, which also have to wait out the backoff.
    public func mayRetry(now: Date) -> Bool { mayOpen(now: now) && now >= nextAttempt }

    /// The microphone could not be opened, or opened and delivered nothing. Returns the wait before the next try.
    @discardableResult
    public mutating func openFailed(now: Date) -> TimeInterval {
        let delay = Self.retryDelays[min(failures, Self.retryDelays.count - 1)]
        failures += 1
        // Half a second early, so a 5-second timer that fires a touch early still counts.
        nextAttempt = now.addingTimeInterval(delay - 0.5)
        return delay
    }

    /// Audio is really arriving, or the set of microphones changed: start the backoff again from 5 seconds.
    public mutating func resetBackoff() {
        failures = 0
        nextAttempt = .distantPast
    }
}

/// What the microphone is doing, for the menu bar and Settings.
public enum MicrophoneStatus: Equatable, Sendable {
    case off
    /// A wired or USB microphone: it opens in a moment, so it is never kept open.
    case startsQuickly
    case released
    /// Open and waiting. Nil means no time limit.
    case warm(until: Date?)
    case recording
    case unreachable
    case phonePaused

    public func title(time: (Date) -> String) -> String {
        switch self {
        case .off: "Mic: Off"
        case .startsQuickly: "Mic: Off (this one starts instantly)"
        case .released: "Mic: Idle (released)"
        case .warm(let until?): "Mic: Warm (until \(time(until)))"
        case .warm(nil): "Mic: Warm (until the Mac locks)"
        case .recording: "Mic: On (dictating)"
        case .unreachable: "Mic: Not reachable (will retry)"
        case .phonePaused: "Mic: iPhone microphone is paused"
        }
    }

    public var canRelease: Bool {
        switch self {
        case .warm, .unreachable, .phonePaused: true
        default: false
        }
    }
    public var canWarmUp: Bool { self == .released }
}

/// Explains a recording that contains nothing to transcribe.
public enum SilenceDiagnosis: Equatable, Sendable {
    case phonePaused, notReady, phoneQuiet, noSpeech

    /// Below this the microphone sent (almost) exact zeros. A live microphone in a quiet room is always above it.
    public static let digitalSilencePeak: Float = 0.001
    /// A cold iPhone microphone sends zeros for up to about 1.8 s, so shorter clips prove nothing.
    public static let phoneStartup: TimeInterval = 2.0

    public static func diagnose(peak: Float, duration: TimeInterval, isContinuity: Bool, releasedBeforeReady: Bool) -> SilenceDiagnosis {
        if isContinuity, peak < digitalSilencePeak, !releasedBeforeReady || duration >= phoneStartup { return .phonePaused }
        if releasedBeforeReady { return .notReady }
        return isContinuity ? .phoneQuiet : .noSpeech
    }

    public static let phonePausedText = "iPhone microphone is paused — resume it on your iPhone"

    public var overlayText: String {
        switch self {
        case .phonePaused: Self.phonePausedText
        case .notReady: "Microphone wasn't ready — wait for the red dot"
        case .phoneQuiet, .noSpeech: "No speech detected"
        }
    }

    public var statusText: String {
        switch self {
        case .phonePaused: Self.phonePausedText + ". Tap Resume on its Continuity screen, or unplug and reconnect it."
        case .notReady: "The microphone wasn't ready yet. A Bluetooth or iPhone microphone needs a second or two to wake: wait for the red dot before speaking, or turn on Settings → Keep microphone ready."
        case .phoneQuiet: "No speech detected — check that your iPhone microphone is not paused or covered"
        case .noSpeech: "No speech detected — check your microphone input"
        }
    }
}

/// How long to keep recording after the shortcut is released. The last word can still be on its way (a Bluetooth
/// microphone lags by about 0.2 s), so recording always continues for `minimum`, and up to `maximum` while there is sound.
public enum ReleaseTail {
    public static let minimum: TimeInterval = 0.28
    public static let maximum: TimeInterval = 0.45
    public static let step: TimeInterval = 0.04
    /// The stretch at the end of the recording that has to be quiet.
    public static let quietWindow: TimeInterval = 0.24

    public static func isFinished(elapsed: TimeInterval, recentPeak: Float?, overallPeak: Float) -> Bool {
        if elapsed >= maximum { return true }
        guard elapsed >= minimum, let recentPeak else { return false }
        return recentPeak < min(0.03, max(0.006, overallPeak * 0.04))
    }
}
