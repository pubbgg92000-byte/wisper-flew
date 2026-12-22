import Foundation

public enum LearnedWordSource: String, Codable, CaseIterable, Sendable {
    /// Noticed from the user editing inserted text.
    case correction
    /// A technical term or name that keeps appearing in the user's dictations.
    case frequency
    /// Typed in by the user.
    case manual
    /// Proposed by the cleanup model when the user pressed "Improve with AI".
    case ai

    public var label: String {
        switch self {
        case .correction: "Correction"
        case .frequency: "Used often"
        case .manual: "Added by you"
        case .ai: "AI suggestion"
        }
    }
}

public enum LearnedWordStatus: String, Codable, Sendable {
    /// Waiting for the user to approve it; not used yet.
    case suggested
    /// A correction seen fewer times than the threshold: it only helps the speech model, no replacement yet.
    case pending
    /// Used for speech hints, cleanup spelling and (when it has a spoken form) automatic replacement.
    case active
    /// The user removed it. Kept so it is never learned again.
    case blocked
}

/// One word or name OpenFlow knows about beyond the manual Dictionary.
public struct LearnedWord: Codable, Identifiable, Hashable, Sendable {
    public var id: UUID
    /// The correct written form, e.g. "Keydemand" or "S3".
    public var term: String
    /// What the speech model tends to hear instead, when this came from a correction.
    public var spoken: String?
    public var source: LearnedWordSource
    public var status: LearnedWordStatus
    /// How many times it was seen (corrections made, or dictations containing it).
    public var count: Int
    public var addedAt: Date
    public var lastSeen: Date
    /// False until the user has looked at an automatically learned entry and approved it.
    public var reviewed: Bool

    public init(
        id: UUID = UUID(), term: String, spoken: String? = nil, source: LearnedWordSource, status: LearnedWordStatus = .active,
        count: Int = 1, addedAt: Date = Date(), lastSeen: Date = Date(), reviewed: Bool? = nil
    ) {
        self.id = id
        self.term = term
        self.spoken = spoken
        self.source = source
        self.status = status
        self.count = count
        self.addedAt = addedAt
        self.lastSeen = lastSeen
        self.reviewed = reviewed ?? (source == .manual)
    }

    var key: String { Self.key(term: term, spoken: spoken) }

    static func key(term: String, spoken: String?) -> String {
        term.lowercased() + "\u{1F}" + (spoken?.lowercased() ?? "")
    }
}

/// Pure operations on the learned-word list. The app stores the result in `AppSettings.learnedWords`.
public enum LearnedVocabulary {
    public static let maxWords = 400

    /// Records one observed correction ("heard" → "written"). Below `threshold` sightings it is `pending`, which only
    /// helps the speech model; at the threshold it becomes an active automatic replacement.
    @discardableResult
    public static func recordCorrection(
        _ correction: LearnedCorrection, threshold: Int, into words: inout [LearnedWord], now: Date = Date()
    ) -> LearnedWord? {
        let key = LearnedWord.key(term: correction.written, spoken: correction.spoken)
        let threshold = max(1, threshold)
        if let index = words.firstIndex(where: { $0.key == key }) {
            if words[index].status == .blocked { return nil }
            words[index].count += 1
            words[index].lastSeen = now
            if words[index].status == .pending && words[index].count >= threshold { words[index].status = .active }
            return words[index]
        }
        // The user already removed this word as a bare term: do not bring it back through a correction.
        if words.contains(where: { $0.status == .blocked && $0.term.caseInsensitiveCompare(correction.written) == .orderedSame }) { return nil }
        let word = LearnedWord(
            term: correction.written, spoken: correction.spoken, source: .correction,
            status: threshold <= 1 ? .active : .pending, count: 1, addedAt: now, lastSeen: now
        )
        words.append(word)
        prune(&words)
        return word
    }

    /// Adds terms that keep showing up in dictations. Existing entries only get their count refreshed.
    @discardableResult
    public static func recordFrequency(_ candidates: [FrequencyLearner.Candidate], into words: inout [LearnedWord], now: Date = Date()) -> [LearnedWord] {
        var added: [LearnedWord] = []
        for candidate in candidates {
            let lower = candidate.term.lowercased()
            if let index = words.firstIndex(where: { $0.term.lowercased() == lower && $0.spoken == nil }) {
                if words[index].status != .blocked { words[index].count = max(words[index].count, candidate.count) }
                continue
            }
            if words.contains(where: { $0.term.lowercased() == lower && $0.status == .blocked }) { continue }
            let word = LearnedWord(term: candidate.term, source: .frequency, status: .active, count: candidate.count, addedAt: now, lastSeen: now)
            words.append(word)
            added.append(word)
        }
        prune(&words)
        return added
    }

    /// Adds a word the user typed in. Re-adding something previously removed brings it back.
    @discardableResult
    public static func addManual(_ term: String, into words: inout [LearnedWord], now: Date = Date()) -> Bool {
        let trimmed = term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 60, !trimmed.contains("\n") else { return false }
        if let index = words.firstIndex(where: { $0.term.caseInsensitiveCompare(trimmed) == .orderedSame && $0.spoken == nil }) {
            words[index].status = .active
            words[index].reviewed = true
            words[index].term = trimmed
            return true
        }
        words.append(LearnedWord(term: trimmed, source: .manual, status: .active, count: 1, addedAt: now, lastSeen: now, reviewed: true))
        return true
    }

    /// Adds model suggestions; they stay `suggested` (unused) until the user approves them.
    @discardableResult
    public static func addSuggestions(_ terms: [String], into words: inout [LearnedWord], now: Date = Date()) -> Int {
        var added = 0
        for term in terms {
            let trimmed = term.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed.count <= 60, !trimmed.contains("\n") else { continue }
            if words.contains(where: { $0.term.caseInsensitiveCompare(trimmed) == .orderedSame && $0.spoken == nil }) { continue }
            if words.contains(where: { $0.term.caseInsensitiveCompare(trimmed) == .orderedSame && $0.status == .blocked }) { continue }
            words.append(LearnedWord(term: trimmed, source: .ai, status: .suggested, count: 0, addedAt: now, lastSeen: now, reviewed: false))
            added += 1
        }
        prune(&words)
        return added
    }

    public static func approve(_ id: UUID, in words: inout [LearnedWord]) {
        guard let index = words.firstIndex(where: { $0.id == id }) else { return }
        words[index].reviewed = true
        if words[index].status == .suggested || words[index].status == .pending { words[index].status = .active }
    }

    /// Removing keeps a blocked marker so automatic learning never re-adds the same word.
    public static func remove(_ id: UUID, from words: inout [LearnedWord]) {
        guard let index = words.firstIndex(where: { $0.id == id }) else { return }
        if words[index].source == .manual {
            words.remove(at: index)
        } else {
            words[index].status = .blocked
        }
    }

    /// Words shown in the Learned list.
    public static func visible(_ words: [LearnedWord]) -> [LearnedWord] {
        words.filter { $0.status != .blocked }.sorted {
            if $0.reviewed != $1.reviewed { return !$0.reviewed }
            return $0.lastSeen > $1.lastSeen
        }
    }

    /// Replacement rules from active corrections, after the user's own Dictionary entries (which win on conflict).
    public static func effectiveDictionary(base: [DictionaryEntry], learned: [LearnedWord]) -> [DictionaryEntry] {
        var result = base
        var taken = Set(base.filter(\.isEnabled).map { $0.spoken.lowercased() })
        for word in learned where word.status == .active {
            if let spoken = word.spoken, !spoken.isEmpty {
                guard spoken.caseInsensitiveCompare(word.term) != .orderedSame else { continue }
                guard !word.term.contains("…"), !spoken.contains("…"),
                      !CorrectionLearner.changesNumbers(spoken: spoken, written: word.term) else { continue }
                guard taken.insert(spoken.lowercased()).inserted else { continue }
                result.append(DictionaryEntry(id: word.id, spoken: spoken, replacement: word.term))
            } else if hasSignificantCasing(word.term), taken.insert(word.term.lowercased()).inserted {
                // "s3" → "S3", "github" → "GitHub": the casing is the point of the word.
                result.append(DictionaryEntry(id: word.id, spoken: word.term.lowercased(), replacement: word.term))
            }
        }
        return result
    }

    /// Codes, acronyms and CamelCase names whose capitalization is never optional. Plain capitalized words ("Warp",
    /// "Cursor") are left alone because they are also ordinary lowercase words.
    static func hasSignificantCasing(_ term: String) -> Bool {
        let scalars = Array(term.unicodeScalars)
        guard scalars.count >= 2 else { return false }
        let hasDigit = scalars.contains { CharacterSet.decimalDigits.contains($0) }
        let innerCapital = scalars.dropFirst().contains { CharacterSet.uppercaseLetters.contains($0) }
        return hasDigit || innerCapital
    }

    /// Terms for the cleanup model's "preferred spellings" list: active words only.
    public static func spellingTerms(learned: [LearnedWord]) -> [String] {
        ordered(learned.filter { $0.status == .active }).map(\.term)
    }

    /// Terms for the speech model's hint. Pending corrections are included so the model starts listening for them at once.
    public static func hintTerms(learned: [LearnedWord]) -> [String] {
        ordered(learned.filter { $0.status == .active || $0.status == .pending }).map(\.term)
    }

    /// Most useful first: words the user typed or corrected, then frequent ones, most recently seen before older.
    static func ordered(_ words: [LearnedWord]) -> [LearnedWord] {
        func rank(_ word: LearnedWord) -> Int {
            switch word.source {
            case .manual: 0
            case .correction: 1
            case .ai: 2
            case .frequency: 3
            }
        }
        var seen = Set<String>()
        return words.sorted {
            if rank($0) != rank($1) { return rank($0) < rank($1) }
            if $0.count != $1.count { return $0.count > $1.count }
            return $0.lastSeen > $1.lastSeen
        }.filter { seen.insert($0.term.lowercased()).inserted }
    }

    /// Removes unreviewed/pending automatic corrections that came from placeholders (e.g. "Queue another message…")
    /// or violate safety rules (e.g. number changes).
    @discardableResult
    public static func pruneInvalidCorrections(in words: inout [LearnedWord]) -> Int {
        let before = words.count
        words.removeAll { word in
            guard word.source == .correction, !word.reviewed, let spoken = word.spoken else { return false }
            return !EditDetector.isLearnable(LearnedCorrection(spoken: spoken, written: word.term))
        }
        return before - words.count
    }

    /// Keeps the list bounded by dropping the oldest unreviewed automatic entries first.
    static func prune(_ words: inout [LearnedWord]) {
        guard words.count > maxWords else { return }
        let removable = words
            .filter { $0.source != .manual && $0.status != .blocked }
            .sorted { ($0.reviewed ? 1 : 0, $0.lastSeen) < ($1.reviewed ? 1 : 0, $1.lastSeen) }
        let excess = words.count - maxWords
        let drop = Set(removable.prefix(excess).map(\.id))
        words.removeAll { drop.contains($0.id) }
    }
}
