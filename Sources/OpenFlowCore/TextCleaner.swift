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

        return options.capitalizeSentences ? Self.capitalizingFirstLetter(value) : value
    }

    public func clean(
        _ input: String,
        options: CleanupOptions = .init(),
        dictionary: [DictionaryEntry],
        snippets: [Snippet]
    ) -> String {
        var value = SelfCorrection.apply(clean(input, options: options))
        if options.capitalizeSentences { value = Self.capitalizingFirstLetter(value) }
        return applyReplacements(value, dictionary: dictionary, snippets: snippets)
    }

    /// Applies snippet expansions and dictionary replacements only, without other cleanup.
    public func applyReplacements(_ input: String, dictionary: [DictionaryEntry], snippets: [Snippet]) -> String {
        PhraseReplacer.apply(Self.rules(dictionary: dictionary, snippets: snippets), to: input)
    }

    /// Replaces spoken forms with their preferred written forms (case-insensitive, whole words).
    public func applyDictionary(_ input: String, dictionary: [DictionaryEntry]) -> String {
        PhraseReplacer.apply(Self.rules(dictionary: dictionary, snippets: []), to: input)
    }

    /// Snippets come first so a snippet wins over a dictionary row with the same spoken form.
    static func rules(dictionary: [DictionaryEntry], snippets: [Snippet]) -> [PhraseReplacer.Rule] {
        snippets.filter(\.isEnabled).map { PhraseReplacer.Rule(spoken: $0.trigger, written: $0.expansion) }
            + dictionary.filter(\.isEnabled).map { PhraseReplacer.Rule(spoken: $0.spoken, written: $0.replacement) }
    }

    static func capitalizingFirstLetter(_ text: String) -> String {
        guard let first = text.first, first.isLetter, first.isLowercase else { return text }
        return String(first).uppercased() + text.dropFirst()
    }
}

/// The one replacement path for dictionary rows and snippets.
/// A single pass over the text: longer spoken forms win, matches are whole phrases and ignore case,
/// and the written form is inserted literally (so "$1" or "\" in it mean nothing special).
/// Because it is one pass, a replacement is never replaced again by another rule.
public enum PhraseReplacer {
    public struct Rule: Sendable, Equatable {
        public var spoken: String
        public var written: String

        public init(spoken: String, written: String) {
            self.spoken = spoken
            self.written = written
        }
    }

    static let leadingBoundary = "(?<![\\p{L}\\p{N}_])"
    static let trailingBoundary = "(?![\\p{L}\\p{N}_])"

    public static func apply(_ rules: [Rule], to input: String) -> String {
        guard let prepared = prepare(rules), !input.isEmpty else { return input }
        let text = input as NSString
        var result = ""
        var cursor = 0
        for match in prepared.regex.matches(in: input, range: NSRange(location: 0, length: text.length)) {
            let heard = text.substring(with: match.range)
            guard let rule = prepared.rule(for: heard) else { continue }
            result += text.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
            result += rule.written
            cursor = match.range.location + match.range.length
        }
        result += text.substring(from: cursor)
        return result
    }

    /// The rules whose spoken form occurs in `input`, in order of appearance (same matching as `apply`).
    public static func matches(_ rules: [Rule], in input: String) -> [Rule] {
        guard let prepared = prepare(rules), !input.isEmpty else { return [] }
        let text = input as NSString
        return prepared.regex.matches(in: input, range: NSRange(location: 0, length: text.length))
            .compactMap { prepared.rule(for: text.substring(with: $0.range)) }
    }

    /// True when `phrase` occurs in `text` as a whole phrase, ignoring case.
    public static func contains(_ phrase: String, in text: String) -> Bool {
        !matches([Rule(spoken: phrase, written: "")], in: text).isEmpty
    }

    private struct Prepared {
        let regex: NSRegularExpression
        let rules: [(key: String, rule: Rule)]

        func rule(for heard: String) -> Rule? {
            let key = PhraseReplacer.key(heard)
            if let exact = rules.first(where: { $0.key == key }) { return exact.rule }
            return rules.first { $0.key.compare(key, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame }?.rule
        }
    }

    private static func key(_ phrase: String) -> String {
        phrase.split(whereSeparator: \.isWhitespace).joined(separator: " ").lowercased()
    }

    private static func prepare(_ rules: [Rule]) -> Prepared? {
        var seen = Set<String>()
        var unique: [(key: String, rule: Rule)] = []
        for rule in rules {
            let key = key(rule.spoken)
            guard !key.isEmpty, seen.insert(key).inserted else { continue }
            unique.append((key, rule))
        }
        guard !unique.isEmpty else { return nil }
        // Stable sort: longer spoken forms first, earlier rules first among equals.
        let ordered = unique.enumerated()
            .sorted { $0.element.key.count != $1.element.key.count ? $0.element.key.count > $1.element.key.count : $0.offset < $1.offset }
            .map(\.element)
        let alternatives = ordered.map { item in
            item.key.split(separator: " ").map { NSRegularExpression.escapedPattern(for: String($0)) }.joined(separator: "\\s+")
        }
        let pattern = leadingBoundary + "(?:" + alternatives.joined(separator: "|") + ")" + trailingBoundary
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return nil }
        return Prepared(regex: regex, rules: ordered)
    }
}

/// Number words shared by self-correction and the cleanup meaning check.
enum NumberWords {
    static let units: [String: Int] = [
        "zero": 0, "one": 1, "two": 2, "three": 3, "four": 4, "five": 5, "six": 6, "seven": 7, "eight": 8, "nine": 9,
        "ten": 10, "eleven": 11, "twelve": 12, "thirteen": 13, "fourteen": 14, "fifteen": 15, "sixteen": 16,
        "seventeen": 17, "eighteen": 18, "nineteen": 19
    ]
    static let tens: [String: Int] = [
        "twenty": 20, "thirty": 30, "forty": 40, "fifty": 50, "sixty": 60, "seventy": 70, "eighty": 80, "ninety": 90
    ]
    static let scales: [String: Int] = ["hundred": 100, "thousand": 1_000, "million": 1_000_000, "billion": 1_000_000_000]
    static let ordinalUnits: [String: Int] = [
        "first": 1, "second": 2, "third": 3, "fourth": 4, "fifth": 5, "sixth": 6, "seventh": 7, "eighth": 8, "ninth": 9,
        "tenth": 10, "eleventh": 11, "twelfth": 12, "thirteenth": 13, "fourteenth": 14, "fifteenth": 15, "sixteenth": 16,
        "seventeenth": 17, "eighteenth": 18, "nineteenth": 19
    ]
    static let ordinalTens: [String: Int] = [
        "twentieth": 20, "thirtieth": 30, "fortieth": 40, "fiftieth": 50, "sixtieth": 60, "seventieth": 70,
        "eightieth": 80, "ninetieth": 90
    ]
    static let ordinalScales: [String: Int] = ["hundredth": 100, "thousandth": 1_000, "millionth": 1_000_000]

    static func isNumberWord(_ word: String) -> Bool { value(of: word) != nil }

    /// Value of a single number word ("seven" → 7, "thirtieth" → 30, "hundred" → 100).
    static func value(of word: String) -> Int? {
        units[word] ?? tens[word] ?? scales[word] ?? ordinalUnits[word] ?? ordinalTens[word] ?? ordinalScales[word]
    }

    /// Reads `words` as exactly one numeral ("two hundred and five" → 205, "twenty first" → 21).
    /// Returns nil when they are not one numeral ("five thirty", "twenty twenty").
    static func parseSingleNumeral(_ words: [String]) -> Int? {
        guard !words.isEmpty else { return nil }
        var total = 0
        var current = 0
        var sawWord = false
        var lastScale = Int.max
        for (index, word) in words.enumerated() {
            let isLast = index == words.count - 1
            if word == "and" {
                // "one hundred and five": only between a scale and what follows.
                guard sawWord, !isLast, current % 100 == 0 || current == 0 else { return nil }
                continue
            }
            if let unit = units[word] ?? (isLast ? ordinalUnits[word] : nil) {
                if current % 100 == 0 {
                    guard !sawWord || current > 0 || total > 0 else { return nil }
                    current += unit
                } else if current % 10 == 0, current % 100 >= 20, (1...9).contains(unit) {
                    current += unit
                } else {
                    return nil
                }
                if !sawWord, unit == 0, !isLast { return nil }
            } else if let ten = tens[word] ?? (isLast ? ordinalTens[word] : nil) {
                guard current % 100 == 0 else { return nil }
                current += ten
            } else if let scale = scales[word] ?? (isLast ? ordinalScales[word] : nil) {
                if scale == 100 {
                    // "two hundred", "twelve hundred", "twenty five hundred".
                    guard current < 100 else { return nil }
                    current = max(current, 1) * 100
                } else {
                    guard scale < lastScale, current < 1_000 else { return nil }
                    total += max(current, 1) * scale
                    current = 0
                    lastScale = scale
                }
            } else {
                return nil
            }
            sawWord = true
        }
        return sawWord ? total + current : nil
    }
}

/// Conservative, rule-based handling of spoken repairs such as "Tuesday sorry Wednesday".
///
/// Only a short span is touched: the day, month or number right before the cue is dropped, and only
/// when what follows the cue is the same kind of thing. Everything else in the sentence is kept, and a
/// cue word used as ordinary speech ("I actually enjoyed it", "I would rather walk", "sorry I'm late")
/// is left exactly as it was said.
public enum SelfCorrection {
    static let cues: [[String]] = [
        ["no", "wait"], ["wait", "no"], ["i", "mean"], ["or", "rather"], ["make", "that"], ["scratch", "that"],
        ["sorry"], ["actually"], ["rather"]
    ]
    /// Cues that are far more often ordinary speech than a repair.
    static let weakCues: Set<String> = ["actually", "rather"]
    static let ambiguousNumberWords: Set<String> = ["one", "second"]
    static let weekdays: Set<String> = ["monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday"]
    static let relativeDays: Set<String> = ["today", "tomorrow", "yesterday", "tonight"]
    static let months: Set<String> = [
        "january", "february", "march", "april", "may", "june", "july", "august", "september", "october", "november", "december"
    ]

    enum Kind: Equatable { case day, month, number }

    struct Token {
        let range: NSRange
        let lower: String
    }

    private static let wordRegex = try! NSRegularExpression(pattern: "[$£€]?[\\p{L}\\p{N}]+(?:[.,:'’/][\\p{L}\\p{N}]+)*%?")
    private static let digitRegex = try! NSRegularExpression(pattern: "^[$£€]?\\d[\\d.,:/]*(?:am|pm|st|nd|rd|th|k)?%?$")

    static func tokens(_ text: String) -> [Token] {
        let source = text as NSString
        return wordRegex.matches(in: text, range: NSRange(location: 0, length: source.length)).map {
            Token(range: $0.range, lower: source.substring(with: $0.range).lowercased().replacingOccurrences(of: "’", with: "'"))
        }
    }

    static func kind(_ word: String) -> Kind? {
        var base = word
        if base.hasSuffix("'s") { base.removeLast(2) }
        if weekdays.contains(base) || relativeDays.contains(base) { return .day }
        if base.hasSuffix("s"), weekdays.contains(String(base.dropLast())) { return .day }
        if months.contains(base) { return .month }
        if isNumber(base) { return .number }
        return nil
    }

    static func isNumber(_ word: String) -> Bool {
        if NumberWords.isNumberWord(word) { return true }
        return digitRegex.firstMatch(in: word, range: NSRange(location: 0, length: (word as NSString).length)) != nil
    }

    public static func apply(_ text: String) -> String {
        let source = text as NSString
        let tokens = tokens(text)
        guard tokens.count >= 3 else { return text }

        func gap(_ left: Int, _ right: Int) -> String {
            let start = tokens[left].range.location + tokens[left].range.length
            return source.substring(with: NSRange(location: start, length: tokens[right].range.location - start))
        }
        func isSpace(_ gap: String) -> Bool { !gap.isEmpty && gap.allSatisfy { $0 == " " || $0 == "\t" } }
        func isCueGap(_ gap: String) -> Bool {
            !gap.isEmpty && gap.allSatisfy { $0.isWhitespace || ",.;:—–-…".contains($0) }
        }
        func joinsNumber(_ gap: String) -> Bool { isSpace(gap) || gap == "-" }
        func cueLength(at index: Int) -> Int? {
            for cue in cues where index + cue.count <= tokens.count {
                guard (0..<cue.count).allSatisfy({ tokens[index + $0].lower == cue[$0] }) else { continue }
                guard (1..<cue.count).allSatisfy({ isSpace(gap(index + $0 - 1, index + $0)) }) else { continue }
                return cue.count
            }
            return nil
        }

        var removals: [NSRange] = []
        var capitalize: [Int] = []
        /// Tokens before this index already belong to an earlier repair and are not dropped again.
        var floor = 0
        var index = 1
        while index < tokens.count {
            guard let length = cueLength(at: index), index + length < tokens.count else { index += 1; continue }
            let before = index - 1
            let after = index + length
            guard before >= floor,
                  isCueGap(gap(before, index)), isCueGap(gap(after - 1, after)),
                  let kind = kind(tokens[before].lower), kind == Self.kind(tokens[after].lower) else {
                index += 1
                continue
            }
            var start = before
            if kind == .number {
                // "this one actually two of them": after a cue that is also ordinary speech, a word that
                // is not always a number is left alone.
                let weakCue = length == 1 && weakCues.contains(tokens[index].lower)
                if weakCue, ambiguousNumberWords.contains(tokens[before].lower) {
                    index += 1
                    continue
                }
                guard let first = reparandumStart(tokens: tokens, before: before, after: after, floor: floor, joins: { joinsNumber(gap($0, $1)) }) else {
                    index += 1
                    continue
                }
                start = first
            }
            removals.append(NSRange(location: tokens[start].range.location, length: tokens[after].range.location - tokens[start].range.location))
            if startsUppercase(source, at: tokens[start].range.location), startsSentence(source, at: tokens[start].range.location) {
                capitalize.append(tokens[after].range.location)
            }
            floor = after
            index = after
        }
        guard !removals.isEmpty else { return text }

        let result = NSMutableString(string: text)
        for location in capitalize {
            let range = source.rangeOfComposedCharacterSequence(at: location)
            let upper = source.substring(with: range).uppercased()
            // Same length only, so the ranges collected above stay valid.
            if (upper as NSString).length == range.length { result.replaceCharacters(in: range, with: upper) }
        }
        for range in removals.reversed() { result.deleteCharacters(in: range) }
        return result as String
    }

    /// Index of the first number token to drop, or nil when it is unclear how much the speaker took back.
    private static func reparandumStart(tokens: [Token], before: Int, after: Int, floor: Int, joins: (Int, Int) -> Bool) -> Int? {
        var runStart = before
        while runStart > floor, isNumber(tokens[runStart - 1].lower), joins(runStart - 1, runStart) { runStart -= 1 }
        let run = (runStart...before).map { tokens[$0].lower }
        // "twenty five sorry thirty": the words before the cue are one number, so all of it is replaced.
        if run.count == 1 || NumberWords.parseSingleNumeral(run) != nil { return runStart }
        // "five thirty sorry six thirty": several numbers, replaced only by the same count of numbers.
        var afterEnd = after
        while afterEnd + 1 < tokens.count, isNumber(tokens[afterEnd + 1].lower), joins(afterEnd, afterEnd + 1) { afterEnd += 1 }
        return afterEnd - after + 1 == run.count ? runStart : nil
    }

    private static func startsUppercase(_ source: NSString, at location: Int) -> Bool {
        let first = source.substring(with: source.rangeOfComposedCharacterSequence(at: location))
        return first != first.lowercased()
    }

    private static func startsSentence(_ source: NSString, at location: Int) -> Bool {
        var cursor = location
        while cursor > 0 {
            let character = source.character(at: cursor - 1)
            guard let scalar = UnicodeScalar(character) else { return false }
            if scalar == "\n" { return true }
            if CharacterSet.whitespaces.contains(scalar) { cursor -= 1; continue }
            return scalar == "." || scalar == "!" || scalar == "?"
        }
        return true
    }
}
