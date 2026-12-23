import Foundation

/// Encodes 16-bit little-endian PCM samples as a RIFF/WAVE file in memory.
public enum WAVEncoder {
    public static let headerByteCount = 44

    public static func encode(samples: [Int16], sampleRate: Int, channels: Int = 1) -> Data {
        let bytesPerSample = 2
        let dataSize = samples.count * bytesPerSample
        var data = Data(capacity: headerByteCount + dataSize)
        func u32(_ v: UInt32) { var le = v.littleEndian; withUnsafeBytes(of: &le) { data.append(contentsOf: $0) } }
        func u16(_ v: UInt16) { var le = v.littleEndian; withUnsafeBytes(of: &le) { data.append(contentsOf: $0) } }
        data.append(contentsOf: Array("RIFF".utf8)); u32(UInt32(36 + dataSize))
        data.append(contentsOf: Array("WAVE".utf8))
        data.append(contentsOf: Array("fmt ".utf8)); u32(16); u16(1); u16(UInt16(channels))
        u32(UInt32(sampleRate)); u32(UInt32(sampleRate * channels * bytesPerSample))
        u16(UInt16(channels * bytesPerSample)); u16(16)
        data.append(contentsOf: Array("data".utf8)); u32(UInt32(dataSize))
        samples.withUnsafeBufferPointer { buffer in
            for sample in buffer { var le = sample.littleEndian; withUnsafeBytes(of: &le) { data.append(contentsOf: $0) } }
        }
        return data
    }

    public static func duration(sampleCount: Int, sampleRate: Int) -> TimeInterval {
        sampleRate > 0 ? TimeInterval(sampleCount) / TimeInterval(sampleRate) : 0
    }

    public static func isNonEmptyWAV(_ data: Data) -> Bool {
        data.count > headerByteCount && data.starts(with: Array("RIFF".utf8))
    }

    /// Approximate duration in seconds read from a 16-bit PCM WAV byte buffer.
    public static func duration(wavData: Data, fallbackSampleRate: Int = 16_000) -> TimeInterval {
        guard wavData.count > headerByteCount else { return 0 }
        let byteRate: Int = {
            guard wavData.count >= 32 else { return fallbackSampleRate * 2 }
            let raw = wavData[28..<32].enumerated().reduce(0) { $0 | (Int($1.element) << (8 * $1.offset)) }
            return raw > 0 ? raw : fallbackSampleRate * 2
        }()
        return TimeInterval(wavData.count - headerByteCount) / TimeInterval(byteRate)
    }
}

// MARK: - Format-neutral PCM level & peak meter

public struct AudioLevelReading: Equatable, Sendable {
    /// Peak absolute amplitude in 0...1.
    public var peak: Float
    /// Display-normalized meter level in 0...1.
    public var normalizedLevel: Float

    public init(peak: Float, normalizedLevel: Float) {
        self.peak = peak
        self.normalizedLevel = normalizedLevel
    }
}

public enum AudioLevelMeter {
    public static func measureFloat(_ samples: UnsafeBufferPointer<Float>) -> AudioLevelReading? {
        guard !samples.isEmpty else { return nil }
        var sumSquares: Float = 0
        var localPeak: Float = 0
        var validCount = 0
        for sample in samples where sample.isFinite {
            let clamped = min(1, max(-1, sample))
            sumSquares += clamped * clamped
            localPeak = max(localPeak, abs(clamped))
            validCount += 1
        }
        guard validCount > 0 else { return AudioLevelReading(peak: 0, normalizedLevel: 0) }
        return finish(sumSquares: sumSquares, count: validCount, peak: localPeak)
    }

    public static func measureInt16(_ samples: UnsafeBufferPointer<Int16>) -> AudioLevelReading? {
        guard !samples.isEmpty else { return nil }
        let scale: Float = 1.0 / 32_768.0
        var sumSquares: Float = 0
        var localPeak: Float = 0
        for sample in samples {
            let unit = min(1, abs(Float(Int32(sample)) * scale))
            sumSquares += unit * unit
            localPeak = max(localPeak, unit)
        }
        return finish(sumSquares: sumSquares, count: samples.count, peak: localPeak)
    }

    public static func measureInt32(_ samples: UnsafeBufferPointer<Int32>) -> AudioLevelReading? {
        guard !samples.isEmpty else { return nil }
        let scale: Double = 1.0 / 2_147_483_648.0
        var sumSquares: Float = 0
        var localPeak: Float = 0
        for sample in samples {
            let unit = Float(min(1.0, abs(Double(Int64(sample)) * scale)))
            sumSquares += unit * unit
            localPeak = max(localPeak, unit)
        }
        return finish(sumSquares: sumSquares, count: samples.count, peak: localPeak)
    }

    public static func combine(_ readings: [AudioLevelReading]) -> AudioLevelReading? {
        guard !readings.isEmpty else { return nil }
        var maxPeak: Float = 0
        var maxNormalized: Float = 0
        for reading in readings {
            maxPeak = max(maxPeak, reading.peak)
            maxNormalized = max(maxNormalized, reading.normalizedLevel)
        }
        return AudioLevelReading(peak: maxPeak, normalizedLevel: maxNormalized)
    }

    private static func finish(sumSquares: Float, count: Int, peak: Float) -> AudioLevelReading {
        let rms = sqrt(sumSquares / Float(count))
        let db = 20 * log10(max(rms, 0.000_01))
        let normalized = min(1, max(0, (db + 55) / 45))
        return AudioLevelReading(peak: min(1, max(0, peak)), normalizedLevel: normalized)
    }
}

// MARK: - 20-minute bounded sample accumulator

public struct SampleAccumulator: Sendable {
    public static let defaultSampleRate = 16_000
    public static let defaultMaxDuration: TimeInterval = 20 * 60

    public let sampleRate: Int
    public let maxSamples: Int
    public private(set) var samples: [Int16] = []
    public private(set) var peak: Float = 0
    public private(set) var didReachCap = false
    private var notifiedCap = false

    public init(sampleRate: Int = SampleAccumulator.defaultSampleRate, maxDuration: TimeInterval = SampleAccumulator.defaultMaxDuration) {
        self.sampleRate = max(1, sampleRate)
        self.maxSamples = max(1, Int((maxDuration * Double(self.sampleRate)).rounded()))
    }

    public mutating func reset(reserveSeconds: Int = 30) {
        samples.removeAll(keepingCapacity: false)
        samples.reserveCapacity(min(maxSamples, sampleRate * reserveSeconds))
        peak = 0
        didReachCap = false
        notifiedCap = false
    }

    /// Records a level reading while below the cap. Returns true if live waveform updates are still allowed.
    public mutating func recordReading(_ reading: AudioLevelReading) -> Bool {
        guard !didReachCap else { return false }
        peak = max(peak, reading.peak)
        return true
    }

    /// Appends up to `maxSamples`. Returns true once on the exact transition where the cap is hit.
    @discardableResult
    public mutating func append(_ chunk: UnsafeBufferPointer<Int16>) -> Bool {
        guard !didReachCap else { return false }
        let remaining = maxSamples - samples.count
        if remaining > 0, !chunk.isEmpty {
            let take = min(remaining, chunk.count)
            samples.append(contentsOf: UnsafeBufferPointer(start: chunk.baseAddress, count: take))
        }
        if samples.count >= maxSamples {
            didReachCap = true
            if !notifiedCap {
                notifiedCap = true
                return true
            }
        }
        return false
    }

    @discardableResult
    public mutating func append(_ array: [Int16]) -> Bool {
        array.withUnsafeBufferPointer { append($0) }
    }
}

// MARK: - Single-slot failed audio recovery store

/// Keeps at most one recoverable WAV under Application Support when transcription fails on non-empty audio.
public struct FailedAudioStore: Sendable {
    public let fileURL: URL

    public init(appSupportURL: URL, filename: String = "recoverable-dictation.wav") {
        self.fileURL = appSupportURL.appendingPathComponent(filename)
    }

    public var hasAudio: Bool {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path),
              let size = attrs[.size] as? Int else { return false }
        return size > WAVEncoder.headerByteCount
    }

    /// Saves non-empty WAV data atomically with owner-only permissions, overwriting any older WAV.
    @discardableResult
    public func save(wav: Data) -> Bool {
        guard WAVEncoder.isNonEmptyWAV(wav) else { return false }
        do {
            let dir = fileURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try wav.write(to: fileURL, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
            return true
        } catch {
            return false
        }
    }

    public func load() -> Data? {
        guard let data = try? Data(contentsOf: fileURL), WAVEncoder.isNonEmptyWAV(data) else { return nil }
        return data
    }

    public func clear() {
        if FileManager.default.fileExists(atPath: fileURL.path) {
            try? FileManager.default.removeItem(at: fileURL)
        }
    }
}

// MARK: - Elapsed timer formatting

public enum ElapsedTimeFormatter {
    public static func format(_ elapsed: TimeInterval) -> String {
        let totalSeconds = max(0, Int(elapsed.rounded(.down)))
        let minutes = totalSeconds / 60
        let seconds = totalSeconds % 60
        return String(format: "%d:%02d", minutes, seconds)
    }
}
