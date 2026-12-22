import Foundation

/// Finds names and technical tokens (S3, EC2, GitHub, us-east-1, Keydemand) that keep appearing in past dictations.
public enum FrequencyLearner {
    public struct Candidate: Equatable, Sendable {
        public var term: String
        public var count: Int
    }

    static let commonCapitalized: Set<String> = [
        "i", "i'm", "i'll", "i've", "i'd", "monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday",
        "january", "february", "march", "april", "may", "june", "july", "august", "september", "october", "november", "december",
        "ok", "am", "pm", "yes", "no", "hi", "hello", "thanks", "thank", "please", "okay", "english", "hindi"
    ]

    /// - Parameters:
    ///   - texts: past cleaned dictations, one per entry. A term is counted once per entry.
    ///   - known: lowercased terms that are already known (dictionary, learned, blocked), which are skipped.
    public static func candidates(in texts: [String], known: Set<String>, minOccurrences: Int = 3) -> [Candidate] {
        var counts: [String: Int] = [:]
        var surfaces: [String: [String: Int]] = [:]
        for text in texts {
            var inThisText = Set<String>()
            for token in tokens(in: text) {
                let key = token.lowercased()
                guard !known.contains(key), inThisText.insert(key).inserted else { continue }
                counts[key, default: 0] += 1
                surfaces[key, default: [:]][token, default: 0] += 1
            }
        }
        return counts
            .filter { $0.value >= max(2, minOccurrences) }
            .compactMap { key, count -> Candidate? in
                guard let surface = surfaces[key]?.max(by: { $0.value < $1.value })?.key else { return nil }
                return Candidate(term: surface, count: count)
            }
            .sorted { $0.count != $1.count ? $0.count > $1.count : $0.term < $1.term }
    }

    /// Tokens in `text` that look like names or technical terms.
    static func tokens(in text: String) -> [String] {
        var result: [String] = []
        let sentences = text.components(separatedBy: CharacterSet(charactersIn: ".!?\n"))
        for sentence in sentences {
            let words = rawWords(sentence)
            for (index, word) in words.enumerated() where isInteresting(word, atSentenceStart: index == 0) {
                result.append(word)
            }
        }
        return result
    }

    private static func rawWords(_ sentence: String) -> [String] {
        let separators = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ",;:()[]{}\"“”<>!?"))
        return sentence.components(separatedBy: separators).compactMap { piece in
            let trimmed = piece.trimmingCharacters(in: CharacterSet(charactersIn: ".-'’/_"))
            return trimmed.isEmpty ? nil : trimmed
        }
    }

    private static let ordinalOrUnit = try! NSRegularExpression(pattern: "^\\d+(st|nd|rd|th|am|pm|k|s|x|ms|gb|mb|kb|tb|px|pt|hz|min|sec|hr|hrs|d|h|m)$", options: .caseInsensitive)

    static func isInteresting(_ word: String, atSentenceStart: Bool) -> Bool {
        let scalars = Array(word.unicodeScalars)
        guard scalars.count >= 2, scalars.count <= 40 else { return false }
        let letters = scalars.filter { CharacterSet.letters.contains($0) }
        let digits = scalars.filter { CharacterSet.decimalDigits.contains($0) }
        guard !letters.isEmpty else { return false }
        let lower = word.lowercased()
        if commonCapitalized.contains(lower) { return false }
        let range = NSRange(location: 0, length: (word as NSString).length)
        if ordinalOrUnit.firstMatch(in: word, range: range) != nil { return false }

        // Letters mixed with digits: S3, EC2, v2ray, 10N.
        if !digits.isEmpty {
            // Must start with a letter or look like a code with at least two letters ("10N" excluded: speech glitches).
            return CharacterSet.letters.contains(scalars[0]) && letters.count <= 12
        }
        // Underscored identifiers.
        if word.contains("_") { return true }
        // camelCase / PascalCase with an inner capital: GitHub, OpenFlow, kubeCtl. Not "McDonald"-style at sentence start only.
        let hasInnerCapital = word.dropFirst().unicodeScalars.contains { CharacterSet.uppercaseLetters.contains($0) }
        if hasInnerCapital && word.unicodeScalars.contains(where: { CharacterSet.lowercaseLetters.contains($0) }) { return true }
        // ALL CAPS acronyms: AWS, API, SQL.
        if letters.count >= 2, letters.allSatisfy({ CharacterSet.uppercaseLetters.contains($0) }), word.unicodeScalars.allSatisfy({ CharacterSet.letters.contains($0) }) {
            return true
        }
        // A capitalized word in the middle of a sentence is a name (Keydemand, Muse).
        if !atSentenceStart, letters.count >= 3, CharacterSet.uppercaseLetters.contains(scalars[0]),
           word.unicodeScalars.dropFirst().allSatisfy({ CharacterSet.lowercaseLetters.contains($0) }) {
            return true
        }
        return false
    }
}

/// Works out what the user changed in text OpenFlow inserted, from before/after snapshots of the text field.
public enum EditDetector {
    /// - Parameters:
    ///   - baseline: the field's text just after insertion.
    ///   - inserted: the text OpenFlow inserted (a substring of `baseline`).
    ///   - current: the field's text now.
    /// - Returns: what the inserted text became, or nil when it cannot be located or did not change.
    public static func editedText(baseline: String, inserted: String, current: String) -> String? {
        guard !inserted.isEmpty, current != baseline, let range = baseline.range(of: inserted, options: .backwards) else { return nil }
        let before = String(baseline[..<range.lowerBound].suffix(24))
        let after = String(baseline[range.upperBound...].prefix(24))

        var start = current.startIndex
        if !before.isEmpty {
            guard let found = current.range(of: before, options: .backwards) else { return nil }
            start = found.upperBound
        }
        var end = current.endIndex
        if !after.isEmpty {
            guard let found = current.range(of: after, range: start..<current.endIndex) else { return nil }
            end = found.lowerBound
        } else {
            // Inserted at the end: ignore anything typed afterwards beyond a modest margin.
            let limit = inserted.count + 60
            if let capped = current.index(start, offsetBy: limit, limitedBy: current.endIndex) { end = capped }
        }
        guard start <= end else { return nil }
        let edited = String(current[start..<end]).trimmingCharacters(in: .whitespacesAndNewlines)
        let original = inserted.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !edited.isEmpty, edited != original else { return nil }
        // Reject placeholder text that appears when a chat box is submitted and cleared (e.g. "Queue another message…").
        if (edited.hasSuffix("…") || edited.hasSuffix("...")), !(original.hasSuffix("…") || original.hasSuffix("...")) {
            return nil
        }
        // A region far larger than what was inserted means the surroundings changed, not our text.
        guard edited.count <= original.count * 2 + 80 else { return nil }
        // If our text was the entire field (typical for chat inputs) and zero words remain in common, the user
        // submitted the message and typed something new (or a placeholder appeared), rather than editing our text.
        if before.isEmpty && after.isEmpty {
            let origWords = wordList(original)
            if origWords.count >= 2, commonWordCount(origWords, wordList(edited)) == 0 {
                return nil
            }
        }
        return edited
    }

    static let stopwords: Set<String> = [
        "a", "an", "the", "is", "are", "was", "were", "be", "to", "of", "in", "on", "at", "for", "and", "or", "but", "it", "its",
        "this", "that", "i", "we", "you", "he", "she", "they", "my", "me", "do", "so", "if", "as", "by", "with", "not", "no", "yes",
        "have", "has", "had", "will", "can", "could", "would", "should", "from", "up", "out", "all", "just", "then", "than"
    ]

    /// Corrections worth remembering from one edit: whole-word substitutions that are not rewrites of common grammar.
    public static func learnableCorrections(inserted: String, edited: String) -> [LearnedCorrection] {
        let found = CorrectionLearner.corrections(heard: inserted, corrected: edited)
        guard found.count <= 4 else { return [] }
        // Rewording a large part of the sentence is editing, not fixing a misheard word.
        let before = wordList(inserted)
        let kept = commonWordCount(before, wordList(edited))
        if before.count >= 6, (before.count - kept) * 2 > before.count { return [] }
        let trimmed = found.map { item -> LearnedCorrection in
            let cleanWritten = item.written.trimmingCharacters(in: CharacterSet(charactersIn: ".,!?;:\"“”()[]"))
            return LearnedCorrection(spoken: item.spoken, written: cleanWritten.isEmpty ? item.written : cleanWritten)
        }
        return trimmed.filter { isLearnable($0) }
    }

    private static func wordList(_ text: String) -> [String] {
        text.lowercased().split(whereSeparator: \.isWhitespace).map {
            $0.trimmingCharacters(in: CharacterSet.punctuationCharacters.union(.symbols))
        }.filter { !$0.isEmpty }
    }

    /// Length of the longest common word subsequence.
    private static func commonWordCount(_ a: [String], _ b: [String]) -> Int {
        guard !a.isEmpty, !b.isEmpty else { return 0 }
        var previous = [Int](repeating: 0, count: b.count + 1)
        for x in a {
            var current = [Int](repeating: 0, count: b.count + 1)
            for (j, y) in b.enumerated() {
                current[j + 1] = x == y ? previous[j] + 1 : max(previous[j + 1], current[j])
            }
            previous = current
        }
        return previous[b.count]
    }

    public static func isLearnable(_ correction: LearnedCorrection) -> Bool {
        let spoken = correction.spoken.trimmingCharacters(in: .whitespacesAndNewlines)
        let written = correction.written.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !spoken.isEmpty, !written.isEmpty, spoken.lowercased() != written.lowercased() else { return false }
        guard spoken.count <= 60, written.count <= 60 else { return false }
        // Placeholders and ellipses are never real word corrections.
        if spoken.contains("…") || written.contains("…") || spoken.contains("...") || written.contains("...") { return false }
        // Never learn rules that alter numbers ("207" → "208", "S3" → "S4").
        if CorrectionLearner.changesNumbers(spoken: spoken, written: written) { return false }
        // Replacing a plain common word everywhere would do more harm than good ("is" → "was").
        let spokenWords = spoken.lowercased().split(separator: " ").map(String.init)
        if spokenWords.allSatisfy({ stopwords.contains($0) }) { return false }
        // Single-letter or pure-punctuation spoken forms are too ambiguous.
        if spoken.count < 2 { return false }
        // The written form must contain a letter or digit.
        guard written.unicodeScalars.contains(where: { CharacterSet.alphanumerics.contains($0) }) else { return false }
        return true
    }
}
