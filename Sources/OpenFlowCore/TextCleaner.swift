import Foundation

public struct CleanupOptions: Sendable {
    public var removeFillers: Bool
    public var spokenPunctuation: Bool
    public var capitalizeSentences: Bool

    public init(removeFillers: Bool = true, spokenPunctuation: Bool = true, capitalizeSentences: Bool = true) {
        self.removeFillers = removeFillers
        self.spokenPunctuation = spokenPunctuation
        self.capitalizeSentences = capitalizeSentences
    }
}

public struct TextCleaner: Sendable {
    public init() {}

    public func clean(_ input: String, options: CleanupOptions = .init()) -> String {
        var value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return value }

        if options.spokenPunctuation {
            let replacements = [
                "new paragraph": "\n\n", "new line": "\n", "question mark": "?",
                "exclamation mark": "!", "exclamation point": "!", "comma": ",",
                "full stop": ".", "period": ".", "colon": ":", "semicolon": ";"
            ]
            for (phrase, symbol) in replacements {
                let escaped = NSRegularExpression.escapedPattern(for: phrase)
                value = value.replacingOccurrences(of: "\\b\(escaped)\\b", with: symbol, options: [.regularExpression, .caseInsensitive])
            }
        }

        if options.removeFillers {
            value = value.replacingOccurrences(
                of: "(?i)(^|[\\s,])(um+|uh+|erm+|ah+)(?=[\\s,.!?]|$)",
                with: "$1",
                options: .regularExpression
            )
        }

        value = value.replacingOccurrences(of: "[ \\t]+([,.!?;:])", with: "$1", options: .regularExpression)
        value = value.replacingOccurrences(of: "([,.!?;:])(?=[A-Za-z])", with: "$1 ", options: .regularExpression)
        value = value.replacingOccurrences(of: "[ \\t]{2,}", with: " ", options: .regularExpression)
        value = value.replacingOccurrences(of: " *\\n *", with: "\n", options: .regularExpression)
        value = value.trimmingCharacters(in: .whitespacesAndNewlines)

        if options.capitalizeSentences, let first = value.first, first.isLetter {
            value.replaceSubrange(value.startIndex...value.startIndex, with: String(first).uppercased())
        }
        return value
    }

    public func clean(
        _ input: String,
        options: CleanupOptions = .init(),
        dictionary: [DictionaryEntry],
        snippets: [Snippet]
    ) -> String {
        var value = clean(input, options: options)
        value = applySelfCorrections(value)
        return applyReplacements(value, dictionary: dictionary, snippets: snippets)
    }

    /// Replaces only the word immediately before "sorry", "I mean", or a corrective "rather".
    /// Discourse "actually", "I'd rather", and "rather than" are left alone.
    public func applySelfCorrections(_ input: String) -> String {
        let pattern = #"(?i)\b([A-Za-z0-9][A-Za-z0-9'’:-]*)\s+(sorry(?:\s+i\s+mean)?|i\s+mean|rather)\s+([A-Za-z0-9][A-Za-z0-9'’:-]*)\b"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return input }
        let original = input as NSString
        let matches = regex.matches(in: input, range: NSRange(location: 0, length: original.length))
        var output = input
        for match in matches.reversed() where match.numberOfRanges >= 4 {
            let before = original.substring(with: match.range(at: 1))
            let cue = original.substring(with: match.range(at: 2)).lowercased()
            let after = original.substring(with: match.range(at: 3))
            guard shouldApplyCorrection(before: before, cue: cue, after: after) else { continue }
            guard let full = Range(match.range, in: output) else { continue }
            output.replaceSubrange(full, with: after)
        }
        return output
    }

    /// Applies snippet expansions and dictionary replacements only, without other cleanup.
    /// Longer spoken forms win. `$` and `\` in replacements stay literal.
    public func applyReplacements(_ input: String, dictionary: [DictionaryEntry], snippets: [Snippet]) -> String {
        var rules: [(spoken: String, replacement: String)] = []
        for snippet in snippets where snippet.isEnabled && !snippet.trigger.isEmpty {
            rules.append((snippet.trigger, snippet.expansion))
        }
        for entry in dictionary where entry.isEnabled && !entry.spoken.isEmpty {
            rules.append((entry.spoken, entry.replacement))
        }
        rules.sort { $0.spoken.count > $1.spoken.count }
        var value = input
        for rule in rules {
            let pattern = "(?i)\\b\(NSRegularExpression.escapedPattern(for: rule.spoken))\\b"
            value = value.replacingOccurrences(
                of: pattern,
                with: NSRegularExpression.escapedTemplate(for: rule.replacement),
                options: .regularExpression
            )
        }
        return value
    }

    /// Replaces spoken forms with their preferred written forms (case-insensitive, whole words).
    public func applyDictionary(_ input: String, dictionary: [DictionaryEntry]) -> String {
        applyReplacements(input, dictionary: dictionary, snippets: [])
    }

    private static let functionWords: Set<String> = [
        "a", "an", "the", "to", "for", "about", "that", "this", "it", "its", "it's", "i", "i'm", "im",
        "but", "and", "or", "so", "if", "of", "in", "on", "at", "my", "your", "our", "we", "you",
        "he", "she", "they", "is", "was", "be", "am", "are", "just", "very", "really", "please",
        "not", "no", "yes", "than", "then", "with", "from", "as", "by", "been", "being",
        "would", "should", "could", "i'd", "id", "have", "has", "had", "do", "did", "does",
        "me", "us", "them", "him", "her", "well", "oh"
    ]

    private func shouldApplyCorrection(before: String, cue: String, after: String) -> Bool {
        let left = normalizedToken(before)
        let right = normalizedToken(after)
        if left == "i" || left == "i'm" || left == "im" { return false }
        if cue == "rather" {
            if ["i'd", "id", "would", "should", "could", "or", "and", "but"].contains(left) { return false }
            if right == "than" { return false }
        }
        if Self.functionWords.contains(left) || Self.functionWords.contains(right) { return false }
        return true
    }

    private func normalizedToken(_ word: String) -> String {
        word.trimmingCharacters(in: .punctuationCharacters)
            .folding(options: .caseInsensitive, locale: .current)
            .replacingOccurrences(of: "’", with: "'")
    }
}

