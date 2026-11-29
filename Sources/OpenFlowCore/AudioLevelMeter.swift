import Foundation

/// Capture limits shared by the recorder and tests.
public enum AudioCaptureLimits {
    /// Default maximum dictation length. Hitting this stops capture and transcribes what was kept.
    public static let maxDuration: TimeInterval = 20 * 60
    public static let sampleRate = 16_000
    /// Audio kept in memory before the user starts, so the words spoken as they click are included.
    public static let prerollDuration: TimeInterval = 0.4

    public static var maxSampleCount: Int { Int(maxDuration) * sampleRate }
    public static var prerollSampleCount: Int { Int(prerollDuration * Double(sampleRate)) }
}

public enum CapturePreroll {
    public static func push(_ incoming: UnsafeBufferPointer<Int16>, into buffer: inout [Int16], maxCount: Int) {
        guard maxCount > 0, !incoming.isEmpty else { return }
        buffer.append(contentsOf: incoming)
        if buffer.count > maxCount {
            buffer.removeFirst(buffer.count - maxCount)
        }
    }
}

/// Peak and meter values from PCM of any common sample type.
public enum AudioLevelMeter {
    public static func metrics(floats: UnsafePointer<Float>, count: Int) -> (peak: Float, level: Float) {
        accumulate(count: count) { Float(floats[$0]) }
    }

    public static func metrics(int16: UnsafePointer<Int16>, count: Int) -> (peak: Float, level: Float) {
        accumulate(count: count) { Float(int16[$0]) / 32768 }
    }

    public static func metrics(int32: UnsafePointer<Int32>, count: Int) -> (peak: Float, level: Float) {
        accumulate(count: count) { Float(int32[$0]) / Float(Int32.max) }
    }

    public static func metrics(floats: [Float]) -> (peak: Float, level: Float) {
        floats.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress, !buffer.isEmpty else { return (0, 0) }
            return metrics(floats: base, count: buffer.count)
        }
    }

    public static func metrics(int16: [Int16]) -> (peak: Float, level: Float) {
        int16.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress, !buffer.isEmpty else { return (0, 0) }
            return metrics(int16: base, count: buffer.count)
        }
    }

    public static func normalizedLevel(rms: Float) -> Float {
        let db = 20 * log10(max(rms, 0.000_01))
        return min(1, max(0, (db + 55) / 45))
    }

    private static func accumulate(count: Int, sample: (Int) -> Float) -> (peak: Float, level: Float) {
        guard count > 0 else { return (0, 0) }
        var sum: Float = 0
        var peak: Float = 0
        for i in 0..<count {
            let value = sample(i)
            sum += value * value
            peak = max(peak, abs(value))
        }
        let rms = sqrt(sum / Float(count))
        return (peak, normalizedLevel(rms: rms))
    }
}

/// Elapsed-time display for the overlay. Frozen once recording stops.
public enum OverlayClock {
    public static func format(_ interval: TimeInterval) -> String {
        let total = max(0, Int(interval.rounded(.down)))
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}
