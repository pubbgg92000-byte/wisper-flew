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
                ("new paragraph", "\n\n"), ("new line", "\n"), ("question mark", "?"),
                ("exclamation mark", "!"), ("exclamation point", "!"), ("comma", ","),
                ("full stop", "."), ("period", "."), ("colon", ":"), ("semicolon", ";")
            ]
            for (phrase, symbol) in replacements {
                let escaped = NSRegularExpression.escapedPattern(for: phrase)
                value = value.replacingOccurrences(
                    of: "\\b\(escaped)\\b",
                    with: NSRegularExpression.escapedTemplate(for: symbol),
                    options: [.regularExpression, .caseInsensitive]
                )
            }
        }

        if options.removeFillers {
            value = value.replacingOccurrences(
                of: "(?i)(^|[\\s,])(um+|uh+|erm+|ah+)(?=[\\s,.!?]|$)",
                with: "$1",
                options: .regularExpression
            )
        }

        value = Self.normalizeWhitespaceAndPunctuation(value)

        if options.capitalizeSentences {
            value = Self.capitalizeLeadingLetter(value)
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
        value = Self.applyShortSpanSelfCorrections(value)
        value = Self.normalizeWhitespaceAndPunctuation(value)
        if options.capitalizeSentences {
            value = Self.capitalizeLeadingLetter(value)
        }
        return applyReplacements(value, dictionary: dictionary, snippets: snippets)
    }

    /// Applies snippet expansions and dictionary replacements via a single longest-first, escaped path.
    public func applyReplacements(_ input: String, dictionary: [DictionaryEntry], snippets: [Snippet]) -> String {
        guard !input.isEmpty else { return input }
        var protector = SnippetProtector(snippets: snippets)
        var value = protector.protect(input)
        value = applyDictionary(value, dictionary: dictionary)
        value = protector.restore(value)
        return value
    }

    /// Replaces spoken forms with their preferred written forms (longer spoken forms first, escaped replacements).
    public func applyDictionary(_ input: String, dictionary: [DictionaryEntry]) -> String {
        let pairs: [(spoken: String, replacement: String)] = dictionary
            .filter { $0.isEnabled }
            .compactMap { entry in
                let spoken = entry.spoken.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !spoken.isEmpty else { return nil }
                return (spoken, entry.replacement)
            }
        return Self.replaceLongestFirst(in: input, pairs: pairs)
    }

    // MARK: - Shared longest-first escaped replacement engine

    public static func replaceLongestFirst(in input: String, pairs: [(spoken: String, replacement: String)]) -> String {
        guard !input.isEmpty, !pairs.isEmpty else { return input }
        var ordered: [(spoken: String, replacement: String)] = []
        var seen = Set<String>()
        let sorted = pairs.enumerated().sorted { lhs, rhs in
            if lhs.element.spoken.count != rhs.element.spoken.count {
                return lhs.element.spoken.count > rhs.element.spoken.count
            }
            return lhs.offset < rhs.offset
        }
        for (_, pair) in sorted {
            let key = pair.spoken.lowercased()
            if seen.insert(key).inserted {
                ordered.append(pair)
            }
        }
        guard !ordered.isEmpty else { return input }

        var value = input
        var placeholders: [(token: String, replacement: String)] = []
        for (index, pair) in ordered.enumerated() {
            let pattern = boundaryPattern(for: pair.spoken)
            guard value.range(of: pattern, options: .regularExpression) != nil else { continue }
            let token = "\u{001E}OFREP\(index)\u{001F}"
            value = value.replacingOccurrences(
                of: pattern,
                with: NSRegularExpression.escapedTemplate(for: token),
                options: .regularExpression
            )
            placeholders.append((token, pair.replacement))
        }
        for item in placeholders {
            value = value.replacingOccurrences(of: item.token, with: item.replacement)
        }
        return value
    }

    public static func boundaryPattern(for phrase: String) -> String {
        let escaped = NSRegularExpression.escapedPattern(for: phrase)
        let startsWord = phrase.first.map { $0.isLetter || $0.isNumber || $0 == "_" } ?? false
        let endsWord = phrase.last.map { $0.isLetter || $0.isNumber || $0 == "_" } ?? false
        let prefix = startsWord ? "\\b" : "(?<=^|\\s)"
        let suffix = endsWord ? "\\b" : "(?=$|\\s|[,.!?;:)\\]}\"'])"
        return "(?i)\(prefix)\(escaped)\(suffix)"
    }

    // MARK: - Conservative short-span self-correction

    private static let apologeticPreceding: Set<String> = [
        "am", "i'm", "im", "is", "are", "was", "were", "be", "been",
        "feel", "felt", "feeling", "say", "said", "saying",
        "so", "very", "really", "truly", "deeply", "awfully", "terribly"
    ]
    private static let apologeticFollowing: Set<String> = [
        "about", "for", "to", "that", "if", "but"
    ]
    private static let discourseClausePronouns: Set<String> = [
        "i", "we", "you", "they", "it", "it's", "its", "there", "there's", "that's"
    ]
    private static let numberWords: Set<String> = [
        "zero", "oh", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine",
        "ten", "eleven", "twelve", "thirteen", "fourteen", "fifteen", "sixteen", "seventeen",
        "eighteen", "nineteen", "twenty", "thirty", "forty", "fifty", "sixty", "seventy",
        "eighty", "ninety", "hundred", "thousand"
    ]

    /// Applies short-span spoken corrections (such as "meet on Tuesday sorry Wednesday" → "meet on Wednesday")
    /// without dropping earlier clause context or stripping discourse "actually" / "rather" / apologetic "sorry".
    static func applyShortSpanSelfCorrections(_ input: String) -> String {
        let segments = splitPreservingHardDelimiters(input)
        return segments.map { segment in
            guard !segment.isDelimiter else { return segment.text }
            return rewriteClauseSelfCorrections(segment.text)
        }.joined()
    }

    private struct ClauseSegment {
        var text: String
        var isDelimiter: Bool
    }

    private static func splitPreservingHardDelimiters(_ text: String) -> [ClauseSegment] {
        let hardDelimiters = CharacterSet(charactersIn: ".!?;:\n")
        var result: [ClauseSegment] = []
        var buffer = ""
        var currentIsDelimiter: Bool?

        for scalar in text.unicodeScalars {
            let isDelim = hardDelimiters.contains(scalar)
            if let current = currentIsDelimiter, current != isDelim {
                result.append(ClauseSegment(text: buffer, isDelimiter: current))
                buffer = ""
            }
            currentIsDelimiter = isDelim
            buffer.unicodeScalars.append(scalar)
        }
        if let current = currentIsDelimiter, !buffer.isEmpty {
            result.append(ClauseSegment(text: buffer, isDelimiter: current))
        }
        return result
    }

    /// Explicit correction cues only. Discourse "actually" and "rather" are intentionally excluded.
    private static let cueRegex = try! NSRegularExpression(
        pattern: "(?i)(?:[\\s,]+|[\\s]*[—–-]+[\\s]*)(no[,\\s]+wait|scratch\\s+that|make\\s+that|i\\s+mean|sorry)(?:[\\s,]+|[\\s]*[—–-]+[\\s]*)",
        options: []
    )

    private static func rewriteClauseSelfCorrections(_ clause: String) -> String {
        var current = clause
        var safety = 0
        while safety < 8 {
            safety += 1
            let ns = current as NSString
            let matches = cueRegex.matches(in: current, options: [], range: NSRange(location: 0, length: ns.length))
            var edited = false
            for match in matches {
                guard let fullRange = Range(match.range, in: current),
                      let cueWordRange = Range(match.range(at: 1), in: current) else { continue }
                let cue = current[cueWordRange].lowercased().replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
                let beforeText = String(current[..<fullRange.lowerBound])
                let afterText = String(current[fullRange.upperBound...])
                let beforeTokens = tokenizeWithRanges(beforeText)
                let afterTokens = tokenizeWithRanges(afterText)
                guard !beforeTokens.isEmpty, !afterTokens.isEmpty else { continue }

                let prevNorm = normalizeToken(beforeTokens.last!.word)
                let nextNorm = normalizeToken(afterTokens.first!.word)
                guard !prevNorm.isEmpty, !nextNorm.isEmpty else { continue }

                if cue == "sorry" {
                    if apologeticPreceding.contains(prevNorm) { continue }
                    if beforeTokens.count >= 2,
                       apologeticPreceding.contains(normalizeToken(beforeTokens[beforeTokens.count - 2].word)),
                       apologeticPreceding.contains(prevNorm) {
                        continue
                    }
                    // Apologetic "sorry about/for/to/..." unless the exact same preposition started a short span before the cue.
                    if apologeticFollowing.contains(nextNorm) {
                        let hasMatchingAnchor = beforeTokens.suffix(3).dropLast().contains { normalizeToken($0.word) == nextNorm }
                        if !hasMatchingAnchor { continue }
                    }
                }

                if cue == "i mean" {
                    let hadCommaBefore = current[fullRange].contains(",")
                    if hadCommaBefore, beforeTokens.count >= 3, afterTokens.count >= 3,
                       discourseClausePronouns.contains(nextNorm),
                       !discourseClausePronouns.contains(prevNorm) {
                        continue
                    }
                }

                let dropCount = abandonedTokenCount(before: beforeTokens, after: afterTokens)
                guard dropCount > 0, dropCount <= beforeTokens.count else { continue }
                let dropStartInBefore = beforeTokens[beforeTokens.count - dropCount].range.lowerBound
                let prefix = String(beforeText[..<dropStartInBefore]).trimmingCharacters(in: .whitespaces)
                let suffix = afterText.trimmingCharacters(in: .whitespaces)
                if prefix.isEmpty {
                    current = suffix
                } else {
                    let needsSpace = !(prefix.hasSuffix("\n") || suffix.hasPrefix(","))
                    current = prefix + (needsSpace ? " " : "") + suffix
                }
                edited = true
                break
            }
            if !edited { break }
        }
        return current
    }

    /// Determines how many tokens immediately preceding the correction cue were abandoned (bounded to 1...4).
    private static func abandonedTokenCount(before: [TokenSpan], after: [TokenSpan]) -> Int {
        let maxSpan = min(4, before.count)
        let firstAfter = normalizeToken(after[0].word)

        // 1. Repeated leading anchor word (e.g. "on Tuesday, sorry, on Wednesday" or "the red one I mean the blue one").
        if maxSpan >= 2 {
            for k in 2...maxSpan {
                let candidate = normalizeToken(before[before.count - k].word)
                if !candidate.isEmpty, candidate == firstAfter {
                    return k
                }
            }
        }

        // 2. Repeated trailing unit/noun after a 1-word modifier (e.g. "3 pm sorry 4 pm", "5 apples no wait 10 apples").
        if before.count >= 2, after.count >= 2 {
            let lastBefore = normalizeToken(before[before.count - 1].word)
            let secondAfter = normalizeToken(after[1].word)
            if !lastBefore.isEmpty, lastBefore == secondAfter {
                return 2
            }
        }

        // 3. Two-word compound number replaced by a number (e.g. "twenty five sorry twenty six" or "twenty five sorry 30").
        if before.count >= 2,
           isNumberToken(normalizeToken(before[before.count - 2].word)),
           isNumberToken(normalizeToken(before[before.count - 1].word)),
           isNumberToken(firstAfter) {
            return 2
        }

        // Default: replace only the single immediately preceding word, preserving all earlier context.
        return 1
    }

    private static func isNumberToken(_ token: String) -> Bool {
        guard !token.isEmpty else { return false }
        if token.allSatisfy(\.isNumber) { return true }
        return numberWords.contains(token)
    }

    private struct TokenSpan {
        var word: String
        var range: Range<String.Index>
    }

    private static func tokenizeWithRanges(_ text: String) -> [TokenSpan] {
        var spans: [TokenSpan] = []
        var index = text.startIndex
        while index < text.endIndex {
            while index < text.endIndex, text[index].isWhitespace {
                index = text.index(after: index)
            }
            guard index < text.endIndex else { break }
            let start = index
            while index < text.endIndex, !text[index].isWhitespace {
                index = text.index(after: index)
            }
            spans.append(TokenSpan(word: String(text[start..<index]), range: start..<index))
        }
        return spans
    }

    private static func normalizeToken(_ token: String) -> String {
        token.trimmingCharacters(in: CharacterSet.punctuationCharacters.union(.symbols)).lowercased()
    }

    private static func normalizeWhitespaceAndPunctuation(_ input: String) -> String {
        var value = input
        value = value.replacingOccurrences(of: "[ \\t]+([,.!?;:])", with: "$1", options: .regularExpression)
        value = value.replacingOccurrences(of: "([,.!?;:])(?=[A-Za-z])", with: "$1 ", options: .regularExpression)
        value = value.replacingOccurrences(of: "[ \\t]{2,}", with: " ", options: .regularExpression)
        value = value.replacingOccurrences(of: " *\\n *", with: "\n", options: .regularExpression)
        return value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func capitalizeLeadingLetter(_ input: String) -> String {
        guard let first = input.first, first.isLetter else { return input }
        var value = input
        value.replaceSubrange(value.startIndex...value.startIndex, with: String(first).uppercased())
        return value
    }
}
