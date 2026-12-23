import Foundation

/// Checks that a model rewrite did not change facts the speaker stated.
///
/// A rewrite fails the check when it contains a number, a weekday or a dictionary term that the raw
/// transcript does not support, or when it loses a dictionary term that was said. Dropping a number or
/// a weekday is allowed, because that is what a spoken correction does.
///
/// Number words and weekday names are understood in English. For other languages only digit-to-digit
/// changes can be judged.
public enum MeaningGuard {
    /// A short reason when `output` is not supported by `raw`, otherwise nil.
    /// - Parameter languageCode: ISO-639-1 code of the dictation language, or nil when it is unknown.
    public static func violation(raw: String, output: String, dictionary: [DictionaryEntry], languageCode: String? = nil) -> String? {
        let rules = dictionaryRules(dictionary)
        if let reason = dictionaryViolation(raw: raw, output: output, rules: rules) { return reason }
        // Dictionary terms and snippet placeholders were judged above; do not read them as numbers or days.
        let maskedOutput = mask(output, rules: rules)
        let maskedRaw = removingSnippetTokens(raw)
        if let reason = weekdayViolation(raw: maskedRaw, output: maskedOutput) { return reason }
        return numberViolation(raw: maskedRaw, output: maskedOutput, strict: languageCode == "en")
    }

    // MARK: Dictionary terms

    static func dictionaryRules(_ dictionary: [DictionaryEntry]) -> [PhraseReplacer.Rule] {
        dictionary.compactMap { entry in
            let spoken = entry.spoken.trimmingCharacters(in: .whitespacesAndNewlines)
            let written = entry.replacement.trimmingCharacters(in: .whitespacesAndNewlines)
            guard entry.isEnabled, !spoken.isEmpty, written.contains(where: { $0.isLetter || $0.isNumber }) else { return nil }
            return PhraseReplacer.Rule(spoken: spoken, written: written)
        }
    }

    static func dictionaryViolation(raw: String, output: String, rules: [PhraseReplacer.Rule]) -> String? {
        guard !rules.isEmpty else { return nil }
        let said = Set(PhraseReplacer.matches(rules, in: raw).map { $0.written.lowercased() })
        var checked = Set<String>()
        for rule in rules where checked.insert(rule.written.lowercased()).inserted {
            let written = rule.written
            let inOutput = PhraseReplacer.contains(written, in: output)
            let wasSaid = said.contains(written.lowercased())
            if !inOutput {
                if wasSaid { return "changed or dropped the dictionary term “\(written)”" }
                continue
            }
            if wasSaid || PhraseReplacer.contains(written, in: raw) { continue }
            let candidates = [written] + rules.filter { $0.written.lowercased() == written.lowercased() }.map(\.spoken)
            if !candidates.contains(where: { soundsLike($0, in: raw) }) {
                return "added the dictionary term “\(written)”, which was not said"
            }
        }
        return nil
    }

    /// True when some run of up to four raw words is within a small edit distance of `phrase`.
    static func soundsLike(_ phrase: String, in raw: String) -> Bool {
        let target = Array(letters(phrase))
        let tolerance = target.count / 4
        guard tolerance > 0 else { return false }
        let words = raw.lowercased().split(whereSeparator: { !($0.isLetter || $0.isNumber) }).map(Array.init)
        for start in words.indices {
            var joined: [Character] = []
            for end in start..<min(words.count, start + 4) {
                joined += words[end]
                if joined.count > target.count + tolerance { break }
                if target.count - joined.count <= tolerance, editDistance(joined, target, limit: tolerance) <= tolerance { return true }
            }
        }
        return false
    }

    private static func letters(_ text: String) -> String {
        String(text.lowercased().filter { $0.isLetter || $0.isNumber })
    }

    static func editDistance(_ a: [Character], _ b: [Character], limit: Int) -> Int {
        if abs(a.count - b.count) > limit { return limit + 1 }
        if a.isEmpty { return b.count }
        if b.isEmpty { return a.count }
        var previous = Array(0...b.count)
        for i in 1...a.count {
            var current = [i] + Array(repeating: 0, count: b.count)
            for j in 1...b.count {
                current[j] = min(previous[j] + 1, current[j - 1] + 1, previous[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1))
            }
            previous = current
        }
        return previous[b.count]
    }

    static func removingSnippetTokens(_ text: String) -> String {
        text.replacingOccurrences(of: "\\[\\[S\\d+\\]\\]", with: " ", options: .regularExpression)
    }

    static func mask(_ output: String, rules: [PhraseReplacer.Rule]) -> String {
        let terms = rules.map { PhraseReplacer.Rule(spoken: $0.written, written: " ") }
        return PhraseReplacer.apply(terms, to: removingSnippetTokens(output))
    }

    // MARK: Weekdays

    static let weekdayAbbreviations: [String: String] = [
        "mon": "monday", "tue": "tuesday", "tues": "tuesday", "wed": "wednesday", "thu": "thursday",
        "thur": "thursday", "thurs": "thursday", "fri": "friday", "sat": "saturday", "sun": "sunday"
    ]

    static func weekday(_ word: String) -> String? {
        var base = word
        if base.hasSuffix("'s") { base.removeLast(2) }
        if SelfCorrection.weekdays.contains(base) { return base }
        if base.hasSuffix("s"), SelfCorrection.weekdays.contains(String(base.dropLast())) { return String(base.dropLast()) }
        return nil
    }

    static func weekdayViolation(raw: String, output: String) -> String? {
        let said = Set(SelfCorrection.tokens(raw).compactMap { weekday($0.lower) ?? weekdayAbbreviations[$0.lower] })
        for token in SelfCorrection.tokens(output) {
            if let day = weekday(token.lower), !said.contains(day) {
                return "changed a weekday (\(day.capitalized) was not said)"
            }
        }
        return nil
    }

    // MARK: Numbers

    /// Words that stand for a number in common phrases ("half past ten" → 10:30, "two and a half" → 2.5, "a dozen" → 12).
    static let looseNumbers: [String: [String]] = [
        "quarter": ["15", "25"], "half": ["30", "5"], "noon": ["12"], "midnight": ["12"], "dozen": ["12"]
    ]

    static func numberViolation(raw: String, output: String, strict: Bool) -> String? {
        let rawRuns = numberWordRuns(raw, readOhAsZero: true)
        let rawDigits = digitGroups(raw)
        var supported = Set(rawDigits)
        var saidWords = Set<String>()
        for run in rawRuns {
            saidWords.formUnion(run)
            addSupport(from: run, to: &supported)
        }
        for token in SelfCorrection.tokens(raw) {
            if let values = looseNumbers[token.lower] { supported.formUnion(values) }
        }

        let outputDigits = digitGroups(removingListMarkers(output))
        // Without English number words in the raw text, numbers that appear as new digits were probably
        // spoken in a language this check cannot read, so only a digit-for-digit change is judged.
        let canJudge = strict || !rawRuns.isEmpty || rawDigits.count >= outputDigits.count
        if canJudge {
            for group in outputDigits where group != "0" && !supported.contains(group) {
                return "changed a number (\(group) was not said)"
            }
        }

        for run in numberWordRuns(output, readOhAsZero: false) {
            if let value = NumberWords.parseSingleNumeral(run), supported.contains(String(value)) { continue }
            if let digits = greedyDigits(run), supported.contains(normalize(digits)) { continue }
            for word in run where word != "and" && !saidWords.contains(word) {
                guard let value = NumberWords.value(of: word), supported.contains(String(value)) else {
                    return "changed a number (“\(word)” was not said)"
                }
            }
        }
        return nil
    }

    /// Runs of consecutive number words, e.g. "two hundred and five" or "twenty-six".
    static func numberWordRuns(_ text: String, readOhAsZero: Bool) -> [[String]] {
        let source = text as NSString
        var runs: [[String]] = []
        var current: [String] = []
        var previousEnd: Int?
        func flush() {
            while current.last == "and" { current.removeLast() }
            if !current.isEmpty { runs.append(current) }
            current = []
        }
        for token in SelfCorrection.tokens(text) {
            var word = token.lower
            if word.hasSuffix("'s") { word.removeLast(2) }
            if readOhAsZero, word == "oh" || word == "o" { word = "zero" }
            let joins = previousEnd.map { end in
                let gap = source.substring(with: NSRange(location: end, length: token.range.location - end))
                return gap == "-" || (!gap.isEmpty && gap.allSatisfy { $0 == " " || $0 == "\t" })
            } ?? false
            previousEnd = token.range.location + token.range.length
            let isNumber = NumberWords.isNumberWord(word)
            if !current.isEmpty, joins, isNumber || word == "and" {
                current.append(word)
            } else {
                flush()
                if isNumber { current = [word] }
            }
        }
        flush()
        return runs
    }

    /// Every number a run of number words can reasonably be written as:
    /// "twenty five" → 20, 5, 25; "twenty twenty six" → 2026; "five five five" → 555.
    static func addSupport(from run: [String], to supported: inout Set<String>) {
        for start in run.indices where run[start] != "and" {
            for end in start..<min(run.count, start + 12) where run[end] != "and" {
                let span = Array(run[start...end])
                if let value = NumberWords.parseSingleNumeral(span) { supported.insert(String(value)) }
                if let digits = greedyDigits(span) { supported.insert(normalize(digits)) }
            }
        }
    }

    /// Reads the words as a sequence of numerals and joins their digits ("nineteen ninety nine" → "1999").
    static func greedyDigits(_ words: [String]) -> String? {
        var result = ""
        var index = 0
        while index < words.count {
            if words[index] == "and" { index += 1; continue }
            var end = words.count
            var matched = false
            while end > index {
                if words[end - 1] != "and", let value = NumberWords.parseSingleNumeral(Array(words[index..<end])) {
                    result += String(value)
                    index = end
                    matched = true
                    break
                }
                end -= 1
            }
            if !matched { return nil }
        }
        return result.isEmpty ? nil : result
    }

    static func digitGroups(_ text: String) -> [String] {
        let joined = text.replacingOccurrences(of: "(?<=\\d),(?=\\d{3}(?!\\d))", with: "", options: .regularExpression)
        let source = joined as NSString
        guard let regex = try? NSRegularExpression(pattern: "\\d+") else { return [] }
        return regex.matches(in: joined, range: NSRange(location: 0, length: source.length)).map { normalize(source.substring(with: $0.range)) }
    }

    /// "05" → "5", "00" → "0".
    static func normalize(_ digits: String) -> String {
        let trimmed = digits.drop { $0 == "0" }
        return trimmed.isEmpty ? "0" : String(trimmed)
    }

    /// Drops "1." "2." "3." list numbering, which is formatting rather than something the speaker said.
    static func removingListMarkers(_ text: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: "^[ \\t]*(\\d{1,2})[.)][ \\t]+", options: [.anchorsMatchLines]) else { return text }
        let source = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: source.length))
        let numbers = matches.compactMap { Int(source.substring(with: $0.range(at: 1))) }
        guard matches.count >= 2, numbers == Array(1...matches.count) else { return text }
        let result = NSMutableString(string: text)
        for match in matches.reversed() { result.deleteCharacters(in: match.range) }
        return result as String
    }
}
