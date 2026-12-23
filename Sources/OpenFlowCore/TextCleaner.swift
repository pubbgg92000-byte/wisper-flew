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

    /// Replaces only the word immediately before "sorry" / "I mean" with the word after it.
    /// Discourse "actually" and "rather" are left alone; "I'm sorry" is not treated as a correction.
    public func applySelfCorrections(_ input: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: #"(?i)\b(\S+)\s+(sorry|i\s+mean)\s+(\S+)"#) else { return input }
        let ns = input as NSString
        let matches = regex.matches(in: input, range: NSRange(location: 0, length: ns.length))
        var output = input
        for match in matches.reversed() {
            guard match.numberOfRanges >= 4,
                  let full = Range(match.range(at: 0), in: output),
                  let left = Range(match.range(at: 1), in: output),
                  let right = Range(match.range(at: 3), in: output) else { continue }
            if isApologyLeft(String(output[left])) { continue }
            output.replaceSubrange(full, with: String(output[right]))
        }
        return output
    }

    /// Applies snippet expansions and dictionary replacements only, without other cleanup.
    /// Longer spoken forms win; `$` and `\` in replacements are treated as literal text.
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

    private func isApologyLeft(_ word: String) -> Bool {
        let folded = word.trimmingCharacters(in: .punctuationCharacters)
            .folding(options: .caseInsensitive, locale: .current)
            .replacingOccurrences(of: "’", with: "'")
        return folded == "i" || folded == "i'm" || folded == "im"
    }
}

