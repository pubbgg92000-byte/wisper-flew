import Foundation

/// A wording fix learned from one correction: what was heard, and what should be written.
public struct LearnedCorrection: Equatable, Sendable {
    public var spoken: String
    public var written: String

    public init(spoken: String, written: String) {
        self.spoken = spoken
        self.written = written
    }
}

public struct HistoryTrainingOutcome: Equatable, Sendable {
    public var learned: [LearnedCorrection]
    public var dictionary: [DictionaryEntry]
    public var updatedEntry: TranscriptEntry

    public init(learned: [LearnedCorrection], dictionary: [DictionaryEntry], updatedEntry: TranscriptEntry) {
        self.learned = learned
        self.dictionary = dictionary
        self.updatedEntry = updatedEntry
    }
}

/// Finds short word substitutions between a raw transcript and the text the user saves in History.
/// Full rewrites and capitalization/punctuation-only edits are ignored, so only real wording fixes are learned.
public enum CorrectionLearner {
    private static let fillerWords: Set<String> = ["um", "umm", "uh", "uhh", "erm", "ah", "ahh"]

    public static func corrections(heard: String, corrected: String) -> [LearnedCorrection] {
        let normalizedHeard = stripSpokenFormattingCues(heard)
        let heardWords = words(normalizedHeard).filter { word in
            guard let form = spokenForm(word)?.lowercased() else { return false }
            return !fillerWords.contains(form)
        }
        let correctedWords = words(corrected)
        guard !heardWords.isEmpty, !correctedWords.isEmpty else { return [] }
        let script = align(heardWords, correctedWords)
        var equalCount = 0
        var heardBuffer: [String] = []
        var writtenBuffer: [String] = []
        var learned: [LearnedCorrection] = []

        func flush() {
            defer { heardBuffer = []; writtenBuffer = [] }
            guard !heardBuffer.isEmpty, !writtenBuffer.isEmpty else { return }
            guard heardBuffer.count <= 4, writtenBuffer.count <= 4 else { return }
            let spoken = heardBuffer.joined(separator: " ")
            let cleanedWritten = cleanWrittenTokens(writtenBuffer)
            guard !cleanedWritten.isEmpty else { return }
            let written = cleanedWritten.joined(separator: " ")
            guard spoken.caseInsensitiveCompare(written) != .orderedSame else { return }
            guard spoken.count <= 80, written.count <= 120 else { return }
            learned.append(LearnedCorrection(spoken: spoken, written: written))
        }

        for step in script {
            switch step {
            case .equal:
                equalCount += 1
                flush()
            case .delete(let word):
                if let spoken = spokenForm(word) { heardBuffer.append(spoken) }
            case .insert(let word):
                writtenBuffer.append(word)
            }
        }
        flush()

        let rewroteEverything = equalCount == 0 && max(heardWords.count, correctedWords.count) > 8
        return rewroteEverything ? [] : learned
    }

    /// Trains dictionary entries explicitly from a History save, comparing ONLY against `entry.rawText`.
    public static func train(
        entry: TranscriptEntry,
        corrected: String,
        into dictionary: [DictionaryEntry]
    ) -> HistoryTrainingOutcome? {
        let written = corrected.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !written.isEmpty else { return nil }
        let rawLearned = corrections(heard: entry.rawText, corrected: written)
        var unique: [LearnedCorrection] = []
        for item in rawLearned where !unique.contains(where: { $0.spoken.caseInsensitiveCompare(item.spoken) == .orderedSame }) {
            unique.append(item)
        }
        let merged = unique.isEmpty ? dictionary : merge(unique, into: dictionary)
        let updatedEntry = TranscriptEntry(
            id: entry.id,
            createdAt: entry.createdAt,
            rawText: entry.rawText,
            cleanedText: written,
            appName: entry.appName,
            mode: entry.mode,
            engine: entry.engine
        )
        return HistoryTrainingOutcome(learned: unique, dictionary: merged, updatedEntry: updatedEntry)
    }

    /// Adds new fixes and updates an existing row when the same spoken form is corrected again.
    public static func merge(_ learned: [LearnedCorrection], into dictionary: [DictionaryEntry]) -> [DictionaryEntry] {
        var result = dictionary
        for correction in learned {
            if let index = result.firstIndex(where: { $0.spoken.caseInsensitiveCompare(correction.spoken) == .orderedSame }) {
                result[index].replacement = correction.written
                result[index].isEnabled = true
            } else {
                result.append(DictionaryEntry(spoken: correction.spoken, replacement: correction.written))
            }
        }
        return result
    }

    private enum Step {
        case equal
        case delete(String)
        case insert(String)
    }

    private static func stripSpokenFormattingCues(_ text: String) -> String {
        var value = text
        let phrases = [
            "new paragraph", "new line", "question mark",
            "exclamation mark", "exclamation point", "comma",
            "full stop", "period", "colon", "semicolon"
        ]
        for phrase in phrases {
            let escaped = NSRegularExpression.escapedPattern(for: phrase)
            value = value.replacingOccurrences(of: "(?i)\\b\(escaped)\\b", with: " ", options: .regularExpression)
        }
        return value
    }

    private static func words(_ text: String) -> [String] {
        text.split(whereSeparator: \.isWhitespace).map(String.init)
    }

    private static func spokenForm(_ word: String) -> String? {
        let stripped = word.trimmingCharacters(in: CharacterSet.punctuationCharacters.union(.symbols))
        return stripped.isEmpty ? nil : stripped
    }

    private static let outerClausePunctuation = CharacterSet(charactersIn: ",.!?;:()[]{}\"'“”‘’")

    private static func cleanWrittenTokens(_ tokens: [String]) -> [String] {
        tokens.enumerated().compactMap { index, token in
            var result = token
            if index == 0 {
                while let first = result.unicodeScalars.first, outerClausePunctuation.contains(first) {
                    result.unicodeScalars.removeFirst()
                }
            }
            if index == tokens.count - 1 {
                while let last = result.unicodeScalars.last, outerClausePunctuation.contains(last) {
                    result.unicodeScalars.removeLast()
                }
            }
            return result.isEmpty ? nil : result
        }
    }

    private static func identity(_ word: String) -> String {
        spokenForm(word)?.lowercased() ?? ""
    }

    private static func align(_ heard: [String], _ corrected: [String]) -> [Step] {
        let n = heard.count
        let m = corrected.count
        var cost = Array(repeating: Array(repeating: 0, count: m + 1), count: n + 1)
        if n > 0 {
            for i in 1...n { cost[i][0] = i }
        }
        if m > 0 {
            for j in 1...m { cost[0][j] = j }
        }
        if n > 0 && m > 0 {
            for i in 1...n {
                for j in 1...m {
                    let h = identity(heard[i - 1])
                    let c = identity(corrected[j - 1])
                    if !h.isEmpty, h == c {
                        cost[i][j] = cost[i - 1][j - 1]
                    } else {
                        cost[i][j] = min(cost[i - 1][j - 1], cost[i - 1][j], cost[i][j - 1]) + 1
                    }
                }
            }
        }

        var steps: [Step] = []
        var i = n
        var j = m
        while i > 0 || j > 0 {
            if i > 0, j > 0, !identity(heard[i - 1]).isEmpty, identity(heard[i - 1]) == identity(corrected[j - 1]), cost[i][j] == cost[i - 1][j - 1] {
                steps.append(.equal)
                i -= 1
                j -= 1
            } else if i > 0, j > 0, cost[i][j] == cost[i - 1][j - 1] + 1 {
                steps.append(.insert(corrected[j - 1]))
                steps.append(.delete(heard[i - 1]))
                i -= 1
                j -= 1
            } else if j > 0, cost[i][j] == cost[i][j - 1] + 1 {
                steps.append(.insert(corrected[j - 1]))
                j -= 1
            } else if i > 0 {
                steps.append(.delete(heard[i - 1]))
                i -= 1
            } else {
                break
            }
        }
        return steps.reversed()
    }
}
