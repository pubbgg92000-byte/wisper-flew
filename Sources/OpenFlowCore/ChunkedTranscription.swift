import Foundation

/// Cloud transcription endpoints cap uploads at 25 MB (OpenAI, Groq free tier). A 16 kHz 16-bit mono WAV
/// passes that at about 13 minutes, but recordings may run 20, so long takes are split and sent in parts.
public enum ChunkedTranscription {
    /// 10 minutes ≈ 19.2 MB per part, comfortably under 25 MB with multipart overhead.
    public static let maxChunkSeconds: TimeInterval = 600
    /// Look this far back from each limit for the quietest moment to cut, so words are not split.
    public static let searchSeconds: TimeInterval = 15

    /// Sample ranges covering all samples, each at most `maxChunkSeconds` long, cut at the quietest
    /// 100 ms window inside the last `searchSeconds` before each limit.
    public static func ranges(samples: [Int16], sampleRate: Int,
                              maxChunkSeconds: TimeInterval = maxChunkSeconds,
                              searchSeconds: TimeInterval = searchSeconds) -> [Range<Int>] {
        let limit = max(1, Int(maxChunkSeconds * Double(sampleRate)))
        guard samples.count > limit else { return samples.isEmpty ? [] : [0..<samples.count] }
        let window = max(1, sampleRate / 10)
        let search = min(limit - window, max(0, Int(searchSeconds * Double(sampleRate))))
        var result: [Range<Int>] = []
        var start = 0
        while samples.count - start > limit {
            let hardEnd = start + limit
            var bestCut = hardEnd
            var bestEnergy = Double.greatestFiniteMagnitude
            var cut = hardEnd - window
            while cut >= hardEnd - search, cut > start {
                var energy = 0.0
                for i in cut..<(cut + window) { let v = Double(samples[i]); energy += v * v }
                if energy < bestEnergy { bestEnergy = energy; bestCut = cut + window / 2 }
                cut -= window
            }
            result.append(start..<bestCut)
            start = bestCut
        }
        result.append(start..<samples.count)
        return result
    }

    /// Samples from a WAV written by `WAVEncoder` (16-bit PCM, 44-byte header). nil for anything else.
    public static func samples(fromWAV wav: Data) -> [Int16]? {
        guard wav.count >= 44,
              wav.prefix(4) == Data("RIFF".utf8),
              wav[8..<12] == Data("WAVE".utf8),
              wav[36..<40] == Data("data".utf8) else { return nil }
        let payload = wav.dropFirst(44)
        var samples = [Int16](repeating: 0, count: payload.count / 2)
        _ = samples.withUnsafeMutableBytes { payload.copyBytes(to: $0) }
        return samples.map { Int16(littleEndian: $0) }
    }

    /// Transcribes `wav` in one request when it is short enough, otherwise part by part, joining the text.
    /// `transcribe` gets each part's WAV, its duration, its 1-based index and the part count.
    public static func transcribe(
        wav: Data, sampleRate: Int, maxChunkSeconds: TimeInterval = maxChunkSeconds,
        transcribe: (_ wav: Data, _ duration: TimeInterval, _ part: Int, _ of: Int) async throws -> String
    ) async throws -> String {
        let limitBytes = 44 + Int(maxChunkSeconds * Double(sampleRate)) * 2
        guard wav.count > limitBytes, let samples = samples(fromWAV: wav) else {
            let duration = TimeInterval(max(0, wav.count - 44) / 2) / TimeInterval(max(1, sampleRate))
            return try await transcribe(wav, duration, 1, 1)
        }
        let parts = ranges(samples: samples, sampleRate: sampleRate, maxChunkSeconds: maxChunkSeconds)
        var texts: [String] = []
        for (index, range) in parts.enumerated() {
            try Task.checkCancellation()
            let chunk = WAVEncoder.encode(samples: Array(samples[range]), sampleRate: sampleRate)
            let text = try await transcribe(chunk, WAVEncoder.duration(sampleCount: range.count, sampleRate: sampleRate), index + 1, parts.count)
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { texts.append(trimmed) }
        }
        return texts.joined(separator: " ")
    }
}
