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
        value = Self.applyShortSelfCorrections(value)
        return applyReplacements(value, dictionary: dictionary, snippets: snippets)
    }

    /// Applies snippet expansions and dictionary replacements in one pass, without other cleanup.
    public func applyReplacements(_ input: String, dictionary: [DictionaryEntry], snippets: [Snippet]) -> String {
        let snippetRules = snippets.filter(\.isEnabled).map { SpokenRule(spoken: $0.trigger, written: $0.expansion) }
        let dictionaryRules = dictionary.filter(\.isEnabled).map { SpokenRule(spoken: $0.spoken, written: $0.replacement) }
        return Self.replace(in: input, rules: snippetRules + dictionaryRules)
    }

    /// Replaces spoken forms with their preferred written forms (case-insensitive, whole words).
    public func applyDictionary(_ input: String, dictionary: [DictionaryEntry]) -> String {
        applyReplacements(input, dictionary: dictionary, snippets: [])
    }

    // MARK: Replacement engine

    private struct SpokenRule {
        let spoken: String
        let written: String
    }

    /// One left-to-right pass: longer spoken forms win, replacement text is literal (no `$1`/`\` templates),
    /// and text that was just inserted is never rewritten again. Earlier rules win ties (snippets before dictionary).
    private static func replace(in input: String, rules: [SpokenRule]) -> String {
        var lookup: [String: String] = [:]
        var ordered: [SpokenRule] = []
        for rule in rules {
            let spoken = rule.spoken.trimmingCharacters(in: .whitespacesAndNewlines)
            let key = spoken.lowercased()
            guard !spoken.isEmpty, lookup[key] == nil else { continue }
            lookup[key] = rule.written
            ordered.append(SpokenRule(spoken: spoken, written: rule.written))
        }
        guard !ordered.isEmpty else { return input }
        let longestFirst = ordered.enumerated().sorted {
            $0.element.spoken.count != $1.element.spoken.count
                ? $0.element.spoken.count > $1.element.spoken.count
                : $0.offset < $1.offset
        }.map(\.element)
        let alternatives = longestFirst.map { NSRegularExpression.escapedPattern(for: $0.spoken) }.joined(separator: "|")
        let pattern = "(?<![\\p{L}\\p{N}_])(?:\(alternatives))(?![\\p{L}\\p{N}_])"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return input }
        let source = input as NSString
        var output = ""
        var cursor = 0
        for match in regex.matches(in: input, range: NSRange(location: 0, length: source.length)) {
            output += source.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
            let matched = source.substring(with: match.range)
            output += lookup[matched.lowercased()] ?? matched
            cursor = match.range.location + match.range.length
        }
        output += source.substring(from: cursor)
        return output
    }

    // MARK: Self-correction

    /// Repairs only a short, unambiguous slip: one word, a marker ("sorry", "I mean", "no wait"), then one word of
    /// the same kind (weekday, month or number). "meet on Tuesday sorry Wednesday" becomes "meet on Wednesday".
    /// Anything else is left alone, so "I'm sorry Dave", "I actually enjoyed it" and "I would rather walk" survive.
    static func applyShortSelfCorrections(_ input: String) -> String {
        let word = "[\\p{L}\\p{N}][\\p{L}\\p{N}:'’]*"
        let pattern = "(?<![\\p{L}\\p{N}:'’])(\(word)),?\\s+(?:sorry|i mean|no wait),?\\s+(\(word))(?![\\p{L}\\p{N}:'’])"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return input }
        let source = input as NSString
        var result = input as NSString
        for match in regex.matches(in: input, range: NSRange(location: 0, length: source.length)).reversed() {
            let before = source.substring(with: match.range(at: 1))
            let after = source.substring(with: match.range(at: 2))
            guard let kind = WordKind.of(before), kind == WordKind.of(after) else { continue }
            result = result.replacingCharacters(in: match.range, with: after) as NSString
        }
        return result as String
    }

    private enum WordKind {
        case weekday, month, number

        static func of(_ word: String) -> WordKind? {
            let lower = word.lowercased()
            if weekdays.contains(lower) { return .weekday }
            if months.contains(lower) { return .month }
            if lower.contains(where: \.isNumber) || NumberWords.values[lower] != nil { return .number }
            return nil
        }

        static let weekdays: Set<String> = ["monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday"]
        static let months: Set<String> = [
            "january", "february", "march", "april", "may", "june", "july",
            "august", "september", "october", "november", "december"
        ]
    }
}
