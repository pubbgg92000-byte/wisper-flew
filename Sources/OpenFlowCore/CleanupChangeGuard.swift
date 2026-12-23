import Foundation

/// Spoken number words and their values, shared by self-correction and the cleanup guard.
enum NumberWords {
    static let values: [String: Int] = {
        var map: [String: Int] = [
            "zero": 0, "oh": 0, "one": 1, "two": 2, "three": 3, "four": 4, "five": 5, "six": 6, "seven": 7, "eight": 8,
            "nine": 9, "ten": 10, "eleven": 11, "twelve": 12, "thirteen": 13, "fourteen": 14, "fifteen": 15,
            "sixteen": 16, "seventeen": 17, "eighteen": 18, "nineteen": 19, "twenty": 20, "thirty": 30, "forty": 40,
            "fifty": 50, "sixty": 60, "seventy": 70, "eighty": 80, "ninety": 90,
            "first": 1, "second": 2, "third": 3, "fourth": 4, "fifth": 5, "sixth": 6, "seventh": 7, "eighth": 8,
            "ninth": 9, "tenth": 10, "eleventh": 11, "twelfth": 12, "twentieth": 20, "thirtieth": 30
        ]
        map["hundred"] = 100
        map["thousand"] = 1_000
        map["million"] = 1_000_000
        return map
    }()

    static let multipliers: Set<String> = ["hundred", "thousand", "million"]

    /// Every integer a transcript can be said to support: digit groups, spelled-out numbers, and
    /// run-together readings such as "twenty twenty six" → 2026 or "five thirty" → 530.
    static func supportedIntegers(in text: String) -> Set<Int> {
        var found = digitIntegers(in: text)
        let words = text.lowercased()
            .components(separatedBy: CharacterSet.letters.inverted)
            .filter { !$0.isEmpty }
        var run: [Int] = []

        func flushRun() {
            guard !run.isEmpty else { return }
            if run.count > 1, let joined = Int(run.map(String.init).joined()) { found.insert(joined) }
            run = []
        }

        var index = 0
        while index < words.count {
            guard NumberWords.values[words[index]] != nil else {
                flushRun()
                index += 1
                continue
            }
            var total = 0
            var current = 0
            var consumedAny = false
            while index < words.count {
                let word = words[index]
                // "a hundred and five": "and" joins number words when it sits between them.
                if word == "and", consumedAny, index + 1 < words.count, NumberWords.values[words[index + 1]] != nil,
                   total > 0 || current > 0, current % 100 == 0 {
                    index += 1
                    continue
                }
                guard let value = NumberWords.values[word] else { break }
                if multipliers.contains(word) {
                    if word == "hundred" {
                        current = max(current, 1) * 100
                    } else {
                        total += max(current, 1) * value
                        current = 0
                    }
                } else if current == 0 && !consumedAny {
                    current = value
                } else if current % 100 >= 20, current % 10 == 0, value < 10, value > 0 {
                    current += value
                } else if current > 0, current % 100 == 0, value < 100, value > 0 {
                    current += value
                } else if total > 0, current == 0, value > 0 {
                    current = value
                } else {
                    break
                }
                consumedAny = true
                index += 1
            }
            if !consumedAny { index += 1; continue }
            let number = total + current
            found.insert(number)
            run.append(number)
        }
        flushRun()
        return found
    }

    static func digitIntegers(in text: String) -> Set<Int> {
        var found: Set<Int> = []
        guard let regex = try? NSRegularExpression(pattern: "\\d+(?:,\\d{3})+|\\d+") else { return found }
        let source = text as NSString
        for match in regex.matches(in: text, range: NSRange(location: 0, length: source.length)) {
            let token = source.substring(with: match.range).replacingOccurrences(of: ",", with: "")
            if let value = Int(token) { found.insert(value) }
        }
        return found
    }
}

/// Rejects model rewrites that introduce a number, weekday or dictionary term the speaker never said.
public enum CleanupChangeGuard {
    static let weekdays = ["monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday"]

    /// Returns a short reason when `output` states something `raw` does not support, otherwise nil.
    public static func unsupportedChange(raw: String, output: String, dictionary: [DictionaryEntry]) -> String? {
        // Placeholder tokens and list markers are formatting, not claims.
        var checked = output.replacingOccurrences(of: "\\[\\[S\\d+\\]\\]", with: " ", options: .regularExpression)
        checked = checked.replacingOccurrences(of: "(?m)^\\s*\\d+[.)]\\s", with: "", options: .regularExpression)

        let supportedNumbers = NumberWords.supportedIntegers(in: raw)
        let unsupportedNumbers = NumberWords.digitIntegers(in: checked).subtracting(supportedNumbers)
        if let number = unsupportedNumbers.sorted().first {
            return "Model output added the number \(number)"
        }

        let rawLower = raw.lowercased()
        let outputLower = checked.lowercased()
        for day in weekdays where containsWord(outputLower, day) && !containsWord(rawLower, day) {
            return "Model output added the weekday \(day.capitalized)"
        }

        for entry in dictionary where entry.isEnabled {
            let written = entry.replacement.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard written.count >= 3, containsWord(outputLower, written) else { continue }
            let spoken = entry.spoken.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let supported = containsWord(rawLower, written) || (!spoken.isEmpty && containsWord(rawLower, spoken))
            if !supported { return "Model output added the dictionary term “\(entry.replacement)”" }
        }
        return nil
    }

    /// True when the model copied the text next to the cursor into its answer, which would insert it twice.
    public static func repeatsSurroundingText(raw: String, output: String, surrounding: SurroundingText) -> Bool {
        func flat(_ text: String) -> String {
            text.lowercased().components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
        }
        let said = flat(raw), written = flat(output)
        return [String(flat(surrounding.before).suffix(24)), String(flat(surrounding.after).prefix(24))].contains { piece in
            piece.count >= 12 && written.contains(piece) && !said.contains(piece)
        }
    }

    private static func containsWord(_ haystack: String, _ needle: String) -> Bool {
        let pattern = "(?<![\\p{L}\\p{N}_])\(NSRegularExpression.escapedPattern(for: needle))(?![\\p{L}\\p{N}_])"
        return haystack.range(of: pattern, options: .regularExpression) != nil
    }
}
