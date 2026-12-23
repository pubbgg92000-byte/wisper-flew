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

/// Finds short word substitutions between a transcript and the text the user says is correct.
/// Full rewrites and capitalization-only edits are ignored, so only real wording fixes are learned.
public enum CorrectionLearner {
    public static func corrections(heard: String, corrected: String) -> [LearnedCorrection] {
        corrections(heard: heard, corrected: corrected, ignoringCase: false)
    }

    /// With `ignoringCase`, words that differ only in capitalization line up as equal. That is what a
    /// raw transcript needs, because it is usually lowercase while the corrected text is not.
    static func corrections(heard: String, corrected: String, ignoringCase: Bool) -> [LearnedCorrection] {
        let heardWords = words(heard)
        let correctedWords = words(corrected)
        guard !heardWords.isEmpty, !correctedWords.isEmpty else { return [] }
        let script = align(heardWords, correctedWords, ignoringCase: ignoringCase)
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

    /// Fixes to learn from an explicit History correction.
    ///
    /// Only wording the user actually changed (`cleaned` → `corrected`) is considered, and the spoken side
    /// of every row comes from the raw transcript, i.e. what the recognizer really heard. A change whose
    /// original words cannot be found in the raw transcript is skipped rather than learned from model output.
    public static func explicitCorrections(raw: String, cleaned: String, corrected: String) -> [LearnedCorrection] {
        let userEdits = corrections(heard: cleaned, corrected: corrected)
        guard !userEdits.isEmpty else { return [] }
        let rawWords = words(raw).compactMap(spokenForm)
        let rawEdits = corrections(heard: raw, corrected: corrected, ignoringCase: true)
        var learned: [LearnedCorrection] = []
        for edit in userEdits {
            let written = trimmingSentencePunctuation(edit.written)
            let candidate: LearnedCorrection?
            if let heard = occurrence(of: edit.spoken, in: rawWords) {
                candidate = LearnedCorrection(spoken: heard, written: written)
            } else {
                candidate = rawEdits
                    .first { trimmingSentencePunctuation($0.written).caseInsensitiveCompare(written) == .orderedSame }
                    .map { LearnedCorrection(spoken: $0.spoken, written: written) }
            }
            guard let candidate,
                  !learned.contains(where: { $0.spoken.caseInsensitiveCompare(candidate.spoken) == .orderedSame }) else { continue }
            learned.append(candidate)
        }
        return learned
    }

    /// "Arvind." at the end of a sentence is learned as "Arvind"; "e.g." keeps its dots.
    private static func trimmingSentencePunctuation(_ written: String) -> String {
        var value = Substring(written)
        while let last = value.last, ",!?;:".contains(last) { value = value.dropLast() }
        if value.hasSuffix("."), !value.dropLast().contains(".") { value = value.dropLast() }
        return value.isEmpty ? written : String(value)
    }

    /// The raw words matching `phrase` (ignoring case), exactly as they appear in the raw transcript.
    private static func occurrence(of phrase: String, in rawWords: [String]) -> String? {
        let target = phrase.split(separator: " ").map { $0.lowercased() }
        guard !target.isEmpty, rawWords.count >= target.count else { return nil }
        for start in 0...(rawWords.count - target.count) {
            let window = rawWords[start..<(start + target.count)]
            if window.map({ $0.lowercased() }) == target { return window.joined(separator: " ") }
        }
        return nil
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

    private static func identity(_ word: String, ignoringCase: Bool) -> String {
        let form = spokenForm(word) ?? ""
        return ignoringCase ? form.lowercased() : form
    }

    private static func align(_ heard: [String], _ corrected: [String], ignoringCase: Bool) -> [Step] {
        let heardKeys = heard.map { identity($0, ignoringCase: ignoringCase) }
        let correctedKeys = corrected.map { identity($0, ignoringCase: ignoringCase) }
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
                    if heardKeys[i - 1] == correctedKeys[j - 1] {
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
            if i > 0, j > 0, heardKeys[i - 1] == correctedKeys[j - 1], cost[i][j] == cost[i - 1][j - 1] {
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
