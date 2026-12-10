import Foundation

public struct TranscriptionSegment: Equatable, Sendable {
    public var text: String
    public var noSpeechProb: Double?
    public var avgLogprob: Double?
    public var compressionRatio: Double?

    public init(text: String, noSpeechProb: Double? = nil, avgLogprob: Double? = nil, compressionRatio: Double? = nil) {
        self.text = text
        self.noSpeechProb = noSpeechProb
        self.avgLogprob = avgLogprob
        self.compressionRatio = compressionRatio
    }
}

/// A transcript plus the per-segment confidence Whisper-style APIs return with `verbose_json`.
public struct TranscriptionResult: Equatable, Sendable {
    public var text: String
    public var segments: [TranscriptionSegment]

    public init(text: String, segments: [TranscriptionSegment] = []) {
        self.text = text
        self.segments = segments
    }
}

/// Decides whether a transcript is something the speech model invented for silence or noise.
public enum HallucinationFilter {
    public enum Verdict: Equatable, Sendable {
        case keep(TranscriptionResult)
        case discard(reason: String)
    }

    /// Phrases Whisper-family models produce on silence and background noise (training-data artifacts).
    public static let knownPhrases: Set<String> = [
        "thank you", "thanks", "thank you very much", "thank you so much", "thanks for watching", "thank you for watching",
        "thanks for listening", "thank you for listening", "bye", "bye bye", "goodbye", "you", "so", "okay", "oh", "uh", "um",
        "please subscribe", "like and subscribe", "see you next time", "see you in the next video", "i'll see you in the next video",
        "subtitles by the amaraorg community", "subtitles by amaraorg", "transcribed by", "music", "applause", "silence"
    ]

    /// A known phrase is only believed when at least this much speech-like audio backs it up.
    static let phraseNeedsSpeechSeconds: TimeInterval = 0.45

    public static func normalize(_ text: String) -> String {
        let lowered = text.lowercased()
            .replacingOccurrences(of: "’", with: "'")
            .replacingOccurrences(of: "[\\[\\(][^\\]\\)]*[\\]\\)]", with: " ", options: .regularExpression)
        let kept = lowered.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) || $0 == "'" || CharacterSet.whitespaces.contains($0) }
        return String(String.UnicodeScalarView(kept)).split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    public static func evaluate(_ result: TranscriptionResult, analysis: AudioAnalysis?, prompt: String?) -> Verdict {
        var result = result
        let speech = analysis?.speechSeconds
        let normalized = normalize(result.text)
        guard !normalized.isEmpty else { return .discard(reason: "empty transcript") }

        // Whole clip has no speech-like audio at all.
        if let analysis, analysis.isEffectivelySilent { return .discard(reason: "silent audio") }

        // A trailing "Thank you." the model appended after real speech.
        if result.segments.count > 1, let last = result.segments.last, isKnownPhrase(last.text), looksUnsure(last) {
            result.segments.removeLast()
            result.text = result.segments.map(\.text).joined().trimmingCharacters(in: .whitespacesAndNewlines)
        }

        let normalizedNow = normalize(result.text)
        guard !normalizedNow.isEmpty else { return .discard(reason: "empty transcript") }

        // The model is sure there is no speech.
        if !result.segments.isEmpty,
           result.segments.allSatisfy({ ($0.noSpeechProb ?? 0) > 0.6 && ($0.avgLogprob ?? 0) < -0.8 }) {
            return .discard(reason: "model reports no speech")
        }
        // Runaway repetition loops.
        if result.segments.contains(where: { ($0.compressionRatio ?? 0) > 2.4 && ($0.avgLogprob ?? 0) < -1.0 }) {
            return .discard(reason: "repetition loop")
        }

        if knownPhrases.contains(normalizedNow) {
            let weak = (speech ?? 0) < phraseNeedsSpeechSeconds
            let unsure = !result.segments.isEmpty && result.segments.allSatisfy { ($0.noSpeechProb ?? 0) > 0.3 }
            if weak || unsure { return .discard(reason: "known silence phrase") }
        }

        // The model repeated the vocabulary hint back instead of transcribing.
        if let prompt, isPromptEcho(normalizedNow, prompt: normalize(prompt), speechSeconds: speech ?? 0) {
            return .discard(reason: "echoed the vocabulary hint")
        }
        return .keep(result)
    }

    static func isKnownPhrase(_ text: String) -> Bool { knownPhrases.contains(normalize(text)) }

    private static func looksUnsure(_ segment: TranscriptionSegment) -> Bool {
        (segment.noSpeechProb ?? 0) > 0.3 || (segment.avgLogprob ?? 0) < -0.9
    }

    /// A word or two from the hint is only an echo when almost no speech backs it up, so dictating a single
    /// glossary word ("Lambda") still works. Repeating the start of the hint is an echo unless there is real speech.
    private static func isPromptEcho(_ text: String, prompt: String, speechSeconds: TimeInterval) -> Bool {
        guard !prompt.isEmpty else { return false }
        if prompt.contains(text), speechSeconds < 0.3 { return true }
        let promptWords = prompt.split(separator: " ").prefix(5).joined(separator: " ")
        return !promptWords.isEmpty && text.hasPrefix(promptWords) && speechSeconds < 1.0
    }
}
