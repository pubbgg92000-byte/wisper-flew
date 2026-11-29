import Foundation

/// Rejects a model rewrite that invents a number, weekday, or dictionary term the raw transcript does not support.
public enum MeaningGuard {
    private static let weekdays = ["monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday"]
    private static let numberWords: [String: String] = [
        "zero": "0", "oh": "0", "one": "1", "two": "2", "three": "3", "four": "4",
        "five": "5", "six": "6", "seven": "7", "eight": "8", "nine": "9", "ten": "10",
        "eleven": "11", "twelve": "12", "thirteen": "13", "fourteen": "14", "fifteen": "15",
        "sixteen": "16", "seventeen": "17", "eighteen": "18", "nineteen": "19",
        "twenty": "20", "thirty": "30", "forty": "40", "fifty": "50",
        "sixty": "60", "seventy": "70", "eighty": "80", "ninety": "90"
    ]

    public static func preservesFacts(_ output: String, raw: String, dictionary: [DictionaryEntry]) -> Bool {
        unsupportedReason(output, raw: raw, dictionary: dictionary) == nil
    }

    public static func unsupportedReason(_ output: String, raw: String, dictionary: [DictionaryEntry]) -> String? {
        let output = output.replacingOccurrences(of: #"\[\[[^\]]+\]\]"#, with: " ", options: .regularExpression)
        let rawTokens = tokens(raw)
        let outTokens = tokens(output)
        if let day = introducedWeekday(outputTokens: outTokens, rawTokens: rawTokens) {
            return "weekday \(day)"
        }
        if let number = introducedNumber(output: output, raw: raw, outputTokens: outTokens, rawTokens: rawTokens) {
            return "number \(number)"
        }
        if let term = introducedDictionaryTerm(output: output, raw: raw, dictionary: dictionary) {
            return "dictionary term \(term)"
        }
        if let term = droppedDictionaryTerm(output: output, raw: raw, dictionary: dictionary) {
            return "dictionary term \(term)"
        }
        return nil
    }

    private static func introducedWeekday(outputTokens: Set<String>, rawTokens: Set<String>) -> String? {
        let rawDays = Set(weekdays.filter { rawTokens.contains($0) })
        let outDays = weekdays.filter { outputTokens.contains($0) }
        return outDays.first { !rawDays.contains($0) }
    }

    private static func introducedNumber(output: String, raw: String, outputTokens: Set<String>, rawTokens: Set<String>) -> String? {
        let supported = supportedNumbers(text: raw, tokens: rawTokens)
        let outDigits = digitRuns(in: output)
        if let novel = outDigits.first(where: { !supported.contains($0) }) { return novel }
        for token in outputTokens {
            if let mapped = numberWords[token], !supported.contains(mapped) { return token }
        }
        return nil
    }

    private static func introducedDictionaryTerm(output: String, raw: String, dictionary: [DictionaryEntry]) -> String? {
        let rawFolded = raw.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
        for entry in dictionary where entry.isEnabled {
            let spoken = entry.spoken.trimmingCharacters(in: .whitespacesAndNewlines)
            let replacement = entry.replacement.trimmingCharacters(in: .whitespacesAndNewlines)
            guard spoken.count >= 3, replacement.count >= 3 else { continue }
            guard containsWholePhrase(replacement, in: output) else { continue }
            if containsWholePhrase(spoken, in: raw) || containsWholePhrase(replacement, in: raw) { continue }
            if rawFolded.contains(spoken.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)) { continue }
            return replacement
        }
        return nil
    }

    /// The spoken form was in the transcript, but the rewrite kept neither that form nor its written form.
    private static func droppedDictionaryTerm(output: String, raw: String, dictionary: [DictionaryEntry]) -> String? {
        for entry in dictionary where entry.isEnabled {
            let spoken = entry.spoken.trimmingCharacters(in: .whitespacesAndNewlines)
            let replacement = entry.replacement.trimmingCharacters(in: .whitespacesAndNewlines)
            guard spoken.count >= 3 else { continue }
            guard containsWholePhrase(spoken, in: raw) else { continue }
            if containsWholePhrase(spoken, in: output) || (!replacement.isEmpty && containsWholePhrase(replacement, in: output)) {
                continue
            }
            return spoken
        }
        return nil
    }

    private static func supportedNumbers(text: String, tokens: Set<String>) -> Set<String> {
        var values = Set(digitRuns(in: text))
        for token in tokens {
            if let mapped = numberWords[token] { values.insert(mapped) }
        }
        return values
    }

    private static func digitRuns(in text: String) -> [String] {
        let pattern = #"\d+(?:\.\d+)?"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let ns = text as NSString
        return regex.matches(in: text, range: NSRange(location: 0, length: ns.length)).map { ns.substring(with: $0.range) }
    }

    private static func tokens(_ text: String) -> Set<String> {
        let folded = text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
        let stripped = folded.replacingOccurrences(of: "[^a-z0-9]+", with: " ", options: .regularExpression)
        return Set(stripped.split(whereSeparator: \.isWhitespace).map(String.init).filter { !$0.isEmpty })
    }

    private static func containsWholePhrase(_ phrase: String, in text: String) -> Bool {
        let trimmed = phrase.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let pattern = "(?i)\\b\(NSRegularExpression.escapedPattern(for: trimmed))\\b"
        return text.range(of: pattern, options: .regularExpression) != nil
    }
}
