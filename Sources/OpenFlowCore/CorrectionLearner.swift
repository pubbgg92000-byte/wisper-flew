import Foundation

/// A wording fix learned from one correction: what was heard, and what should be written.
public struct LearnedCorrection: Equatable, Hashable, Sendable {
    public var spoken: String
    public var written: String

    public init(spoken: String, written: String) {
        self.spoken = spoken
        self.written = written
    }
}

/// Finds short word substitutions between a transcript and the text the user says is correct.
/// Full rewrites and capitalization-only edits are ignored, so only real wording fixes are learned.
public enum CorrectionLearner {
    public static func corrections(heard: String, corrected: String) -> [LearnedCorrection] {
        let heardWords = words(heard)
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
            let written = writtenBuffer.joined(separator: " ")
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

    /// Learns from an explicit History "Train / Save correction" action. Only the raw transcript side is compared,
    /// because the cleaned text already contains OpenFlow's own edits. Command-mode entries are skipped: their raw
    /// text is a spoken instruction, not a transcript of the text the user wanted.
    public static func learn(from entry: TranscriptEntry, corrected: String, into dictionary: [DictionaryEntry]) -> (dictionary: [DictionaryEntry], learned: [LearnedCorrection]) {
        guard entry.mode != "command" else { return (dictionary, []) }
        let written = corrected.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !written.isEmpty else { return (dictionary, []) }
        var unique: [LearnedCorrection] = []
        for item in corrections(heard: entry.rawText, corrected: written)
        where !changesNumbers(spoken: item.spoken, written: item.written) &&
              !unique.contains(where: { $0.spoken.caseInsensitiveCompare(item.spoken) == .orderedSame }) {
            unique.append(item)
        }
        return (merge(unique, into: dictionary), unique)
    }

    /// True when applying `spoken → written` would alter numbers (e.g. "207" → "208", "S3" → "S4", "3" → "4").
    /// Learned rules must never rewrite numbers.
    public static func changesNumbers(spoken: String, written: String) -> Bool {
        let spokenDigits = digitTokens(in: spoken)
        let writtenDigits = digitTokens(in: written)
        let spokenNumbers = NumberWords.supportedIntegers(in: spoken)
        let writtenNumbers = NumberWords.supportedIntegers(in: written)
        // Pure number spoken forms ("207", "three") must never become global replacement rules.
        let spokenWords = spoken.lowercased().split(whereSeparator: \.isWhitespace).map {
            $0.trimmingCharacters(in: CharacterSet.punctuationCharacters.union(.symbols))
        }.filter { !$0.isEmpty }
        if !spokenWords.isEmpty, spokenWords.allSatisfy({ !$0.isEmpty && ($0.allSatisfy(\.isNumber) || NumberWords.values[$0] != nil) }) {
            return true
        }
        // If both sides contain digits and the digit sequences differ, reject.
        if !spokenDigits.isEmpty, !writtenDigits.isEmpty, spokenDigits != writtenDigits {
            return true
        }
        // If spoken contains digits that disappear in written, or written introduces different numbers than spoken.
        if !spokenDigits.isEmpty, writtenDigits.isEmpty { return true }
        if !spokenNumbers.isEmpty, !writtenNumbers.isEmpty, spokenNumbers != writtenNumbers { return true }
        return false
    }

    private static func digitTokens(in text: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: "\\d+") else { return [] }
        let ns = text as NSString
        return regex.matches(in: text, range: NSRange(location: 0, length: ns.length)).map { ns.substring(with: $0.range) }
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

    private static func words(_ text: String) -> [String] {
        text.split(whereSeparator: \.isWhitespace).map(String.init)
    }

    private static func spokenForm(_ word: String) -> String? {
        let stripped = word.trimmingCharacters(in: CharacterSet.punctuationCharacters.union(.symbols))
        return stripped.isEmpty ? nil : stripped
    }

    private static func identity(_ word: String) -> String {
        spokenForm(word) ?? ""
    }

    private static func align(_ heard: [String], _ corrected: [String]) -> [Step] {
        let n = heard.count
        let m = corrected.count
        var cost = Array(repeating: Array(repeating: 0, count: m + 1), count: n + 1)
        for i in 1...n { cost[i][0] = i }
        if m > 0 {
            for j in 1...m { cost[0][j] = j }
        }
        if n > 0 && m > 0 {
            for i in 1...n {
                for j in 1...m {
                    if identity(heard[i - 1]) == identity(corrected[j - 1]) {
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
            if i > 0, j > 0, identity(heard[i - 1]) == identity(corrected[j - 1]), cost[i][j] == cost[i - 1][j - 1] {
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
