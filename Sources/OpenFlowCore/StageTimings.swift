import Foundation

/// Where the time goes between releasing the shortcut and the text appearing. Milliseconds and sizes only.
public struct StageTimings: Sendable, Equatable {
    /// Extra recording after the release, so the last word is not cut off.
    public var tailMs: Double = 0
    /// Stop the recorder and build the audio payload.
    public var finalizeMs: Double = 0
    /// Waiting for the app/cursor context. Normally 0: it is read while the user speaks.
    public var contextMs: Double = 0
    public var asrMs: Double = 0
    public var payloadBytes = 0
    public var audioSeconds: Double = 0
    /// 0 when AI cleanup is off.
    public var cleanupMs: Double = 0
    public var insertMs: Double = 0
    /// Release to text inserted. Nil for a retried recording, which has no release.
    public var releaseToPasteMs: Double?

    public init() {}

    public var logLine: String {
        func ms(_ v: Double) -> String { String(format: "%.0f", v) }
        return "stages tailMs=\(ms(tailMs)) finalizeMs=\(ms(finalizeMs)) contextMs=\(ms(contextMs)) asrMs=\(ms(asrMs)) payloadBytes=\(payloadBytes) audioSeconds=\(String(format: "%.1f", audioSeconds)) cleanupMs=\(ms(cleanupMs)) insertMs=\(ms(insertMs)) releaseToPasteMs=\(releaseToPasteMs.map(ms) ?? "n/a")"
    }
}

/// Waits for `task`, but no longer than `seconds`. The task keeps running if it is late; its value is then ignored.
public func firstValue<T: Sendable>(of task: Task<T, Never>, within seconds: TimeInterval) async -> T? {
    await withCheckedContinuation { continuation in
        let once = ResumeOnce(continuation)
        Task { once.resume(await task.value) }
        Task {
            try? await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
            once.resume(nil)
        }
    }
}

private final class ResumeOnce<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T?, Never>?
    init(_ continuation: CheckedContinuation<T?, Never>) { self.continuation = continuation }
    func resume(_ value: T?) {
        let waiting = lock.withLock { () -> CheckedContinuation<T?, Never>? in
            defer { continuation = nil }
            return continuation
        }
        waiting?.resume(returning: value)
    }
}
