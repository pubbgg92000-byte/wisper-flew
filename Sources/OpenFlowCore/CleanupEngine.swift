import Foundation

public struct CleanupOutcome: Sendable, Equatable {
    public var text: String
    public var usedAI: Bool
    /// Why the AI rewrite was skipped, if it was.
    public var fallbackReason: String?

    public init(text: String, usedAI: Bool, fallbackReason: String? = nil) {
        self.text = text
        self.usedAI = usedAI
        self.fallbackReason = fallbackReason
    }
}

public struct TimeoutError: LocalizedError, Sendable {
    public let seconds: TimeInterval
    public var errorDescription: String? { "Timed out after \(Int(seconds)) s." }
}

/// Runs `operation`, throwing `TimeoutError` if it does not finish in time.
public func withTimeout<T: Sendable>(_ seconds: TimeInterval, _ operation: @escaping @Sendable () async throws -> T) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask { try await operation() }
        group.addTask {
            try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            throw TimeoutError(seconds: seconds)
        }
        defer { group.cancelAll() }
        guard let result = try await group.next() else { throw TimeoutError(seconds: seconds) }
        return result
    }
}

/// Provider-neutral cleanup orchestration: AI rewrite with a strict prompt, local rules as fallback.
public enum CleanupEngine {
    public typealias Chat = @Sendable ([ChatMessage]) async throws -> String

    /// Rule-based cleanup used when no model is available or the model fails.
    public static func localCleanup(_ raw: String, settings: AppSettings) -> String {
        let cleaner = TextCleaner()
        switch settings.cleanupLevel {
        case .none:
            return cleaner.applyReplacements(raw.trimmingCharacters(in: .whitespacesAndNewlines), dictionary: settings.dictionary, snippets: settings.snippets)
        case .light:
            return cleaner.applyReplacements(cleaner.clean(raw), dictionary: settings.dictionary, snippets: settings.snippets)
        case .full:
            return cleaner.clean(raw, dictionary: settings.dictionary, snippets: settings.snippets)
        }
    }

    public static func cleanupMessages(raw: String, settings: AppSettings, context: AppContext?, protector: inout SnippetProtector) -> [ChatMessage] {
        let protected = protector.protect(raw)
        let style = settings.contextAwareness ? (context?.style ?? .neutral) : .neutral
        let system = PromptBuilder.cleanupSystemPrompt(
            level: settings.cleanupLevel,
            style: style,
            dictionaryTerms: PromptBuilder.dictionaryTerms(settings.dictionary),
            languageName: ProviderCatalog.languageName(for: settings.localeIdentifier),
            hasSnippetTokens: !protector.tokens.isEmpty
        )
        let user = PromptBuilder.cleanupUserMessage(
            transcript: protected,
            context: settings.contextAwareness ? context : nil,
            includeSelectedText: settings.useSelectedTextAsContext
        )
        return [ChatMessage(role: "system", content: system), ChatMessage(role: "user", content: user)]
    }

    public static func cleanup(
        raw: String, settings: AppSettings, context: AppContext?, chat: Chat?, timeout: TimeInterval = 8
    ) async -> CleanupOutcome {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return CleanupOutcome(text: "", usedAI: false) }
        guard settings.cleanupLevel != .none else {
            return CleanupOutcome(text: localCleanup(trimmed, settings: settings), usedAI: false)
        }
        guard let chat else {
            return CleanupOutcome(text: localCleanup(trimmed, settings: settings), usedAI: false, fallbackReason: "No AI provider configured")
        }
        var protector = SnippetProtector(snippets: settings.snippets)
        let protectedRaw = computeProtected(trimmed, settings: settings, protector: &protector)
        let messages = buildMessages(protectedRaw: protectedRaw, settings: settings, context: context, hasSnippetTokens: !protector.tokens.isEmpty)
        do {
            let output = try await withTimeout(timeout) { try await chat(messages) }
            if Task.isCancelled {
                return CleanupOutcome(text: "", usedAI: false, fallbackReason: "Cancelled")
            }
            let sanitized = OutputSanitizer.sanitize(output, original: trimmed)
            guard !sanitized.isEmpty else {
                return CleanupOutcome(text: localCleanup(trimmed, settings: settings), usedAI: false, fallbackReason: "Model returned empty text")
            }
            if OutputSanitizer.looksLikeAnAnswer(raw: trimmed, output: sanitized) {
                return CleanupOutcome(text: localCleanup(trimmed, settings: settings), usedAI: false, fallbackReason: "Model output looked like an answer, not a rewrite")
            }
            let cleaner = TextCleaner()
            let sanitizedWithDict = cleaner.applyDictionary(sanitized, dictionary: settings.dictionary)
            if let fidelityFailure = CleanupFidelityGuard.validate(
                protectedRaw: protectedRaw,
                modelOutputAfterDictionary: sanitizedWithDict,
                dictionary: settings.dictionary
            ) {
                return CleanupOutcome(text: localCleanup(trimmed, settings: settings), usedAI: false, fallbackReason: fidelityFailure)
            }
            var text = protector.restore(sanitized)
            text = cleaner.applyDictionary(text, dictionary: settings.dictionary)
            return CleanupOutcome(text: text, usedAI: true)
        } catch {
            if Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled {
                return CleanupOutcome(text: "", usedAI: false, fallbackReason: "Cancelled")
            }
            return CleanupOutcome(text: localCleanup(trimmed, settings: settings), usedAI: false, fallbackReason: error.localizedDescription)
        }
    }

    private static func computeProtected(_ raw: String, settings: AppSettings, protector: inout SnippetProtector) -> String {
        protector.protect(raw)
    }

    private static func buildMessages(protectedRaw: String, settings: AppSettings, context: AppContext?, hasSnippetTokens: Bool) -> [ChatMessage] {
        let style = settings.contextAwareness ? (context?.style ?? .neutral) : .neutral
        let system = PromptBuilder.cleanupSystemPrompt(
            level: settings.cleanupLevel,
            style: style,
            dictionaryTerms: PromptBuilder.dictionaryTerms(settings.dictionary),
            languageName: ProviderCatalog.languageName(for: settings.localeIdentifier),
            hasSnippetTokens: hasSnippetTokens
        )
        let user = PromptBuilder.cleanupUserMessage(
            transcript: protectedRaw,
            context: settings.contextAwareness ? context : nil,
            includeSelectedText: settings.useSelectedTextAsContext
        )
        return [ChatMessage(role: "system", content: system), ChatMessage(role: "user", content: user)]
    }

    public static func commandMessages(instruction: String, selection: String, settings: AppSettings, context: AppContext?) -> [ChatMessage] {
        let style = settings.contextAwareness ? (context?.style ?? .neutral) : .neutral
        return [
            ChatMessage(role: "system", content: PromptBuilder.commandSystemPrompt(style: style, dictionaryTerms: PromptBuilder.dictionaryTerms(settings.dictionary))),
            ChatMessage(role: "user", content: PromptBuilder.commandUserMessage(instruction: instruction, selectedText: selection))
        ]
    }

    /// Applies a spoken instruction to selected text. Throws if the model fails (the selection is then left untouched).
    public static func command(
        instruction: String, selection: String, settings: AppSettings, context: AppContext?, chat: @escaping Chat, timeout: TimeInterval = 20
    ) async throws -> String {
        let messages = commandMessages(instruction: instruction, selection: selection, settings: settings, context: context)
        let output = try await withTimeout(timeout) { try await chat(messages) }
        let text = OutputSanitizer.sanitize(output, original: selection)
        guard !text.isEmpty else { throw ProviderError.emptyResult }
        return text
    }
}

// MARK: - Fidelity guard against unsupported numbers, weekdays, or dictionary terms

public enum CleanupFidelityGuard {
    /// Returns nil when `modelOutputAfterDictionary` is faithful to `protectedRaw`, or a human-readable fallback reason when it violates fidelity.
    public static func validate(
        protectedRaw: String,
        modelOutputAfterDictionary: String,
        dictionary: [DictionaryEntry]
    ) -> String? {
        let rawStripped = stripSnippetPlaceholders(protectedRaw)
        let outStripped = stripSnippetPlaceholders(modelOutputAfterDictionary)
        let hasCorrection = containsSelfCorrectionCue(rawStripped)

        // 1. Dictionary fidelity: no hallucinated dictionary terms, and no clobbered supported dictionary terms.
        if let reason = checkDictionary(raw: rawStripped, output: outStripped, dictionary: dictionary, hasCorrection: hasCorrection) {
            return reason
        }

        // Apply supported dictionary replacements on a copy of raw so dictionary entries containing numbers or weekdays are treated as supported.
        let rawWithDict = TextCleaner().applyDictionary(rawStripped, dictionary: dictionary)

        // 2. Weekday fidelity.
        if let reason = checkWeekdays(raw: rawWithDict, output: outStripped, hasCorrection: hasCorrection) {
            return reason
        }

        // 3. Number fidelity.
        if let reason = checkNumbers(raw: rawWithDict, output: outStripped, hasCorrection: hasCorrection) {
            return reason
        }

        return nil
    }

    private static func stripSnippetPlaceholders(_ text: String) -> String {
        text.replacingOccurrences(of: "\\[\\[S\\d+\\]\\]", with: " ", options: .regularExpression)
    }

    private static func containsSelfCorrectionCue(_ text: String) -> Bool {
        text.range(
            of: "(?i)\\b(?:sorry|i\\s+mean|no[,\\s]+wait|scratch\\s+that|make\\s+that|or\\s+rather)\\b",
            options: .regularExpression
        ) != nil
    }

    // MARK: Dictionary check

    private static func checkDictionary(
        raw: String,
        output: String,
        dictionary: [DictionaryEntry],
        hasCorrection: Bool
    ) -> String? {
        let active = dictionary.compactMap { entry -> (spoken: String, replacement: String)? in
            guard entry.isEnabled else { return nil }
            let spoken = entry.spoken.trimmingCharacters(in: .whitespacesAndNewlines)
            let replacement = entry.replacement.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !spoken.isEmpty, !replacement.isEmpty else { return nil }
            return (spoken, replacement)
        }
        guard !active.isEmpty else { return nil }

        // Group entries by canonical replacement so synonyms mapping to the same preferred term cooperate.
        var groupedByReplacement: [String: (replacement: String, entries: [(spoken: String, replacement: String)])] = [:]
        for item in active {
            let key = item.replacement.lowercased()
            if var existing = groupedByReplacement[key] {
                existing.entries.append(item)
                groupedByReplacement[key] = existing
            } else {
                groupedByReplacement[key] = (item.replacement, [item])
            }
        }

        for (_, group) in groupedByReplacement {
            let rawSupportsReplacement = containsTerm(in: raw, term: group.replacement, caseSensitive: false)
                || containsCollapsedVariant(in: raw, term: group.replacement)
                || group.entries.contains {
                    containsTerm(in: raw, term: $0.spoken, caseSensitive: false)
                        || containsCollapsedVariant(in: raw, term: $0.spoken)
                }

            let outputHasReplacementCaseInsensitive = containsTerm(in: output, term: group.replacement, caseSensitive: false)
            if outputHasReplacementCaseInsensitive && !rawSupportsReplacement {
                return "Model added unsupported dictionary term “\(group.replacement)”"
            }

            if rawSupportsReplacement && !hasCorrection {
                let outputHasExactReplacement = containsTerm(in: output, term: group.replacement, caseSensitive: true)
                if !outputHasExactReplacement {
                    return "Model altered dictionary term “\(group.replacement)”"
                }
            }
        }
        return nil
    }

    private static func containsTerm(in text: String, term: String, caseSensitive: Bool) -> Bool {
        let escaped = NSRegularExpression.escapedPattern(for: term)
        let startsWord = term.first.map { $0.isLetter || $0.isNumber || $0 == "_" } ?? false
        let endsWord = term.last.map { $0.isLetter || $0.isNumber || $0 == "_" } ?? false
        let prefix = startsWord ? "\\b" : "(?<=^|\\s)"
        let suffix = endsWord ? "\\b" : "(?=$|\\s|[,.!?;:)\\]}\"'])"
        let flag = caseSensitive ? "" : "(?i)"
        return text.range(of: "\(flag)\(prefix)\(escaped)\(suffix)", options: .regularExpression) != nil
    }

    private static func containsCollapsedVariant(in text: String, term: String) -> Bool {
        let collapsedTerm = term.lowercased().filter { $0.isLetter || $0.isNumber }
        guard collapsedTerm.count >= 4 else { return false }
        let words = text.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
        if words.contains(collapsedTerm) { return true }
        if words.count >= 2 {
            for i in 0..<(words.count - 1) where words[i] + words[i + 1] == collapsedTerm {
                return true
            }
        }
        return false
    }

    // MARK: Weekday check

    private enum Weekday: String, CaseIterable {
        case monday, tuesday, wednesday, thursday, friday, saturday, sunday
    }

    private static let fullWeekdayRegex: [(Weekday, String)] = [
        (.monday, "(?i)\\bmondays?\\b"),
        (.tuesday, "(?i)\\b(?:tuesdays?|tues|tue\\.)\\b"),
        (.wednesday, "(?i)\\b(?:wednesdays?|weds|wed\\.)\\b"),
        (.thursday, "(?i)\\b(?:thursdays?|thurs|thur|thu\\.)\\b"),
        (.friday, "(?i)\\b(?:fridays?|fri\\.)\\b"),
        (.saturday, "(?i)\\bsaturdays?\\b"),
        (.sunday, "(?i)\\bsundays?\\b")
    ]

    private static let capitalizedAbbrevWeekdays: [(Weekday, String, String)] = [
        (.monday, "\\bMon\\.?\\b", "(?i)\\bmon\\b"),
        (.tuesday, "\\bTue\\.?\\b", "(?i)\\btue\\b"),
        (.wednesday, "\\bWed\\.?\\b", "(?i)\\bwed\\b"),
        (.thursday, "\\bThu\\.?\\b", "(?i)\\bthu\\b"),
        (.friday, "\\bFri\\.?\\b", "(?i)\\bfri\\b"),
        (.saturday, "\\bSat\\.?\\b", "(?i)\\bsat\\b"),
        (.sunday, "\\bSun\\.?\\b", "(?i)\\bsun\\b")
    ]

    private static func extractWeekdays(_ text: String, referenceRaw: String? = nil) -> Set<Weekday> {
        var found = Set<Weekday>()
        for (day, pattern) in fullWeekdayRegex {
            if text.range(of: pattern, options: .regularExpression) != nil {
                found.insert(day)
            }
        }
        for (day, capPattern, rawHomographPattern) in capitalizedAbbrevWeekdays {
            if text.range(of: capPattern, options: .regularExpression) != nil {
                // Avoid flagging sentence-initial "Sun" or "Sat" when the raw transcript literally said "sun" or "sat".
                if let referenceRaw,
                   day == .sunday || day == .saturday || day == .wednesday,
                   referenceRaw.range(of: rawHomographPattern, options: .regularExpression) != nil,
                   !extractFullOnlyWeekdays(referenceRaw).contains(day) {
                    continue
                }
                found.insert(day)
            }
        }
        return found
    }

    private static func extractFullOnlyWeekdays(_ text: String) -> Set<Weekday> {
        var found = Set<Weekday>()
        for (day, pattern) in fullWeekdayRegex where text.range(of: pattern, options: .regularExpression) != nil {
            found.insert(day)
        }
        return found
    }

    private static func checkWeekdays(raw: String, output: String, hasCorrection: Bool) -> String? {
        let rawDays = extractWeekdays(raw)
        let outDays = extractWeekdays(output, referenceRaw: raw)
        let added = outDays.subtracting(rawDays)
        if !added.isEmpty {
            return "Model introduced unsupported weekday"
        }
        if !hasCorrection {
            let missing = rawDays.subtracting(outDays)
            if !missing.isEmpty {
                return "Model changed or dropped weekday"
            }
        } else if !rawDays.isEmpty && outDays.isEmpty {
            return "Model dropped weekday"
        }
        return nil
    }

    // MARK: Number check

    private static let onesAndTeens: [String: Int] = [
        "zero": 0, "oh": 0,
        "one": 1, "first": 1,
        "two": 2, "second": 2,
        "three": 3, "third": 3,
        "four": 4, "fourth": 4,
        "five": 5, "fifth": 5,
        "six": 6, "sixth": 6,
        "seven": 7, "seventh": 7,
        "eight": 8, "eighth": 8,
        "nine": 9, "ninth": 9,
        "ten": 10, "tenth": 10,
        "eleven": 11, "eleventh": 11,
        "twelve": 12, "twelfth": 12,
        "thirteen": 13, "thirteenth": 13,
        "fourteen": 14, "fourteenth": 14,
        "fifteen": 15, "fifteenth": 15,
        "sixteen": 16, "sixteenth": 16,
        "seventeen": 17, "seventeenth": 17,
        "eighteen": 18, "eighteenth": 18,
        "nineteen": 19, "nineteenth": 19
    ]

    private static let tensWords: [String: Int] = [
        "twenty": 20, "twentieth": 20,
        "thirty": 30, "thirtieth": 30,
        "forty": 40, "fortieth": 40,
        "fifty": 50, "fiftieth": 50,
        "sixty": 60, "sixtieth": 60,
        "seventy": 70, "seventieth": 70,
        "eighty": 80, "eightieth": 80,
        "ninety": 90, "ninetieth": 90
    ]

    private static let scaleWords: [String: Int] = [
        "hundred": 100, "hundredth": 100,
        "thousand": 1_000, "thousandth": 1_000,
        "million": 1_000_000,
        "billion": 1_000_000_000
    ]

    private static func checkNumbers(raw: String, output: String, hasCorrection: Bool) -> String? {
        let rawSeq = extractNumbers(from: raw)
        let outSeq = extractNumbers(from: output)
        if rawSeq.isEmpty && outSeq.isEmpty { return nil }

        var supported = Set(rawSeq)
        // Spoken digit-by-digit ("two oh four" → "204", "five five five" → "555") and spoken years ("twenty twenty six" → "2026").
        var combinations: [String: [Int]] = [:]   // combined value → indices in rawSeq that formed it
        if rawSeq.count >= 2 {
            for start in 0..<rawSeq.count {
                // Two-part year / hundred shorthand: [20, 26] -> 2026, [19, 99] -> 1999, [2, 50] -> 250.
                if start + 1 < rawSeq.count,
                   let a = Int(rawSeq[start]), let b = Int(rawSeq[start + 1]) {
                    if (10...99).contains(a), (0...99).contains(b) {
                        let year = String(a * 100 + b)
                        supported.insert(year)
                        combinations[year] = [start, start + 1]
                    } else if (1...9).contains(a), (10...99).contains(b) {
                        let hundred = String(a * 100 + b)
                        supported.insert(hundred)
                        combinations[hundred] = [start, start + 1]
                    }
                    // Decimal "twenty five point five" -> [25, 5] supports "25.5".
                    let decimal = "\(a).\(b)"
                    supported.insert(decimal)
                    combinations[decimal] = [start, start + 1]
                }
                // Consecutive single digits ("5 5 5" -> "555", "2 0 4" -> "204").
                if rawSeq[start].count == 1, rawSeq[start].allSatisfy(\.isNumber) {
                    var digits = rawSeq[start]
                    var idxs = [start]
                    var end = start + 1
                    while end < rawSeq.count, rawSeq[end].count == 1, rawSeq[end].allSatisfy(\.isNumber), idxs.count < 12 {
                        digits += rawSeq[end]
                        idxs.append(end)
                        let canonical = canonicalIntegerString(digits)
                        supported.insert(canonical)
                        combinations[canonical] = idxs
                        end += 1
                    }
                }
            }
        }

        let outSet = Set(outSeq)
        for outNum in outSet {
            if !supported.contains(outNum) {
                return "Model changed or added unsupported number “\(outNum)”"
            }
        }

        if !hasCorrection {
            var coveredIndices = Set<Int>()
            for outNum in outSet {
                if let idxs = combinations[outNum] {
                    coveredIndices.formUnion(idxs)
                }
            }
            let outputContainsZeroDigit = output.contains("0")
            for (index, rawNum) in rawSeq.enumerated() {
                if coveredIndices.contains(index) { continue }
                if outSet.contains(rawNum) { continue }
                if rawNum == "0" && outputContainsZeroDigit { continue }
                return "Model dropped or changed number “\(rawNum)”"
            }
        } else if !rawSeq.isEmpty && outSeq.isEmpty {
            return "Model dropped number"
        }

        return nil
    }

    /// Extracts canonical numeric values (both digit tokens and English number words) in left-to-right order.
    public static func extractNumbers(from text: String) -> [String] {
        // Normalize thousand separators inside numbers ("1,250" → "1250") before tokenizing.
        var normalized = text.replacingOccurrences(
            of: "(?<=\\d),(?=\\d{3}(?:\\D|$))",
            with: "",
            options: .regularExpression
        )
        // Strip ":00" on exact hours ("3:00" → "3") so formatted clock times match spoken hours.
        normalized = normalized.replacingOccurrences(
            of: "\\b(\\d{1,2}):00\\b",
            with: "$1",
            options: .regularExpression
        )
        // Split non-zero clock times ("3:30" → "3 30", "3:05" → "3 05") into their numeric components.
        normalized = normalized.replacingOccurrences(
            of: "\\b(\\d{1,2}):(\\d{2})\\b",
            with: "$1 $2",
            options: .regularExpression
        )
        // Split hyphenated words ("twenty-five" → "twenty five", "GPT-4" → "GPT 4") except negative signs if not needed.
        normalized = normalized.replacingOccurrences(of: "-", with: " ")

        let rawTokens = normalized.split { !$0.isLetter && !$0.isNumber && $0 != "." }.map {
            String($0).trimmingCharacters(in: CharacterSet(charactersIn: "."))
        }.filter { !$0.isEmpty }

        var results: [String] = []
        var i = 0
        while i < rawTokens.count {
            let lower = rawTokens[i].lowercased()

            // 1. Digit token (including ordinals like 1st, 2nd, 3rd, 4th, decimals like 25.00 or 3.5, or embedded digits like v2 / k8s).
            if lower.contains(where: \.isNumber) {
                for numeric in extractDigitValues(from: lower) {
                    results.append(numeric)
                }
                i += 1
                continue
            }

            // 2. Spoken English number phrase.
            if isSpokenNumberStart(lower, next: i + 1 < rawTokens.count ? rawTokens[i + 1].lowercased() : nil) {
                let (values, nextIndex) = parseSpokenNumberRun(tokens: rawTokens, from: i)
                results.append(contentsOf: values)
                i = nextIndex
                continue
            }

            i += 1
        }
        return results
    }

    private static func extractDigitValues(from token: String) -> [String] {
        // Decimal number like "25.00" or "3.5"
        if token.range(of: "^\\d+\\.\\d+$", options: .regularExpression) != nil {
            let parts = token.split(separator: ".", maxSplits: 1).map(String.init)
            let whole = canonicalIntegerString(parts[0])
            let frac = parts[1].replacingOccurrences(of: "0+$", with: "", options: .regularExpression)
            return frac.isEmpty ? [whole] : ["\(whole).\(frac)"]
        }
        // Ordinal like "1st", "2nd", "3rd", "21st"
        if token.range(of: "^\\d+(?:st|nd|rd|th)$", options: .regularExpression) != nil {
            let digits = String(token.prefix(while: \.isNumber))
            return [canonicalIntegerString(digits)]
        }
        // Extract contiguous digit runs inside token (e.g. "402", "v2", "k8s")
        let regex = try! NSRegularExpression(pattern: "\\d+")
        let ns = token as NSString
        return regex.matches(in: token, range: NSRange(location: 0, length: ns.length)).map {
            canonicalIntegerString(ns.substring(with: $0.range))
        }
    }

    private static func canonicalIntegerString(_ digits: String) -> String {
        let stripped = String(digits.drop(while: { $0 == "0" }))
        return stripped.isEmpty ? "0" : stripped
    }

    private static func isSpokenNumberStart(_ word: String, next: String?) -> Bool {
        if onesAndTeens[word] != nil || tensWords[word] != nil { return true }
        if scaleWords[word] != nil { return true }
        if (word == "a" || word == "an"), let next, scaleWords[next] != nil { return true }
        return false
    }

    private static func parseSpokenNumberRun(tokens: [String], from start: Int) -> ([String], Int) {
        var emitted: [String] = []
        var total = 0
        var current = 0
        var hasValue = false
        var lastKind: SpokenKind = .none
        var i = start

        func flushCurrentNumber() {
            guard hasValue else { return }
            emitted.append(String(total + current))
            total = 0
            current = 0
            hasValue = false
            lastKind = .none
        }

        while i < tokens.count {
            let word = tokens[i].lowercased()
            if (word == "a" || word == "an"), i + 1 < tokens.count, let scale = scaleWords[tokens[i + 1].lowercased()] {
                if hasValue && lastKind != .scale {
                    flushCurrentNumber()
                }
                if scale >= 1_000 {
                    total += scale
                } else {
                    current += scale
                }
                hasValue = true
                lastKind = .scale
                i += 2
                continue
            }

            if word == "and", hasValue, lastKind == .scale, i + 1 < tokens.count {
                let peek = tokens[i + 1].lowercased()
                if onesAndTeens[peek] != nil || tensWords[peek] != nil {
                    i += 1
                    continue
                }
            }

            if let val = onesAndTeens[word] {
                if val == 0 {
                    flushCurrentNumber()
                    emitted.append("0")
                } else if lastKind == .tens && val < 10 {
                    current += val
                    lastKind = .onesCompound
                } else if lastKind == .scale {
                    current += val
                    lastKind = val < 10 ? .ones : .teens
                } else if hasValue {
                    // Separate spoken number in sequence (e.g. "five five five", "one two three")
                    flushCurrentNumber()
                    current = val
                    hasValue = true
                    lastKind = val < 10 ? .ones : .teens
                } else {
                    current = val
                    hasValue = true
                    lastKind = val < 10 ? .ones : .teens
                }
                i += 1
                continue
            }

            if let val = tensWords[word] {
                if lastKind == .scale {
                    current += val
                    lastKind = .tens
                } else if hasValue {
                    // E.g. "three thirty" → [3, 30]; "twenty twenty" → [20, 20]
                    flushCurrentNumber()
                    current = val
                    hasValue = true
                    lastKind = .tens
                } else {
                    current = val
                    hasValue = true
                    lastKind = .tens
                }
                i += 1
                continue
            }

            if let scale = scaleWords[word] {
                let base = current == 0 ? 1 : current
                if scale == 100 {
                    current = base * 100
                } else {
                    total += base * scale
                    current = 0
                }
                hasValue = true
                lastKind = .scale
                i += 1
                continue
            }

            break
        }

        flushCurrentNumber()
        return (emitted, max(i, start + 1))
    }

    private enum SpokenKind {
        case none, ones, teens, tens, onesCompound, scale
    }
}
