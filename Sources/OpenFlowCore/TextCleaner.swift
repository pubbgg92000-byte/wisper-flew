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

        // Handle the most common spoken correction pattern conservatively.
        value = value.replacingOccurrences(
            of: "(?i)\\b([^,.!?]+?)\\s+(?:sorry|I mean|rather)\\s+([^,.!?]+)(?=([,.!?]|$))",
            with: "$2",
            options: .regularExpression
        )

        for snippet in snippets where snippet.isEnabled {
            let escaped = NSRegularExpression.escapedPattern(for: snippet.trigger)
            value = value.replacingOccurrences(
                of: "(?i)\\b\(escaped)\\b",
                with: snippet.expansion,
                options: .regularExpression
            )
        }

        for entry in dictionary where entry.isEnabled {
            let escaped = NSRegularExpression.escapedPattern(for: entry.spoken)
            value = value.replacingOccurrences(
                of: "(?i)\\b\(escaped)\\b",
                with: entry.replacement,
                options: .regularExpression
            )
        }
        return value
    }

    /// Applies snippet expansions and dictionary replacements only, without other cleanup.
    public func applyReplacements(_ input: String, dictionary: [DictionaryEntry], snippets: [Snippet]) -> String {
        var value = input
        for snippet in snippets where snippet.isEnabled && !snippet.trigger.isEmpty {
            let escaped = NSRegularExpression.escapedPattern(for: snippet.trigger)
            value = value.replacingOccurrences(of: "(?i)\\b\(escaped)\\b", with: NSRegularExpression.escapedTemplate(for: snippet.expansion), options: .regularExpression)
        }
        value = applyDictionary(value, dictionary: dictionary)
        return value
    }

    /// Replaces spoken forms with their preferred written forms (case-insensitive, whole words).
    public func applyDictionary(_ input: String, dictionary: [DictionaryEntry]) -> String {
        var value = input
        let entries = dictionary
            .filter { $0.isEnabled && !$0.spoken.isEmpty }
            .sorted { $0.spoken.count > $1.spoken.count }
        for entry in entries {
            let escaped = NSRegularExpression.escapedPattern(for: entry.spoken)
            value = value.replacingOccurrences(of: "(?i)\\b\(escaped)\\b", with: NSRegularExpression.escapedTemplate(for: entry.replacement), options: .regularExpression)
        }
        return value
    }
}

