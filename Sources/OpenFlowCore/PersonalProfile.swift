import Foundation

/// The user's own speaking and writing profile. Used to bias speech recognition hints and guide AI cleanup.
/// Stored locally in `settings.json`; sent only as part of the prompt to the user's configured cloud provider.
public struct PersonalProfile: Codable, Equatable, Sendable {
    /// Speaker's name (optional), so self-references and sign-offs are spelled right.
    public var displayName: String = ""
    /// Short description of work or topics, e.g. "Software & DevOps engineer working on Keydemand".
    public var roleAndDomain: String = ""
    /// Accent or English variety note, e.g. "Indian English (en_IN)".
    public var accentNote: String = ""
    /// Names of people, products, projects and tools that matter most to this user.
    public var peopleAndProjects: [String] = []
    /// Free-text writing style preferences for AI cleanup, e.g. "Concise, direct, keep technical terms".
    public var preferredStyle: String = ""
    /// Prefer digits ("3 objects", "207") over spelled-out words ("three objects") across apps.
    public var keepNumbersAsDigits: Bool = true

    public init(
        displayName: String = "",
        roleAndDomain: String = "",
        accentNote: String = "",
        peopleAndProjects: [String] = [],
        preferredStyle: String = "",
        keepNumbersAsDigits: Bool = true
    ) {
        self.displayName = displayName
        self.roleAndDomain = roleAndDomain
        self.accentNote = accentNote
        self.peopleAndProjects = peopleAndProjects
        self.preferredStyle = preferredStyle
        self.keepNumbersAsDigits = keepNumbersAsDigits
    }

    public var isEmpty: Bool {
        displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        roleAndDomain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        accentNote.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        cleanedTerms.isEmpty &&
        preferredStyle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Trimmed, deduplicated names/projects/terms (plus `displayName` if set), safe for prompts.
    public var cleanedTerms: [String] {
        var seen = Set<String>()
        var result: [String] = []
        let raw = (displayName.isEmpty ? [] : [displayName]) + peopleAndProjects
        for item in raw {
            let trimmed = item.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed.count <= 60, !trimmed.contains("\n"), seen.insert(trimmed.lowercased()).inserted else { continue }
            result.append(trimmed)
        }
        return result
    }

    /// Short domain phrase for the Whisper prompt lead sentence (kept brief so glossary tokens fit).
    public func whisperDomainHint() -> String? {
        let trimmed = roleAndDomain.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\n", with: " ")
        guard !trimmed.isEmpty else { return nil }
        return trimmed.count > 90 ? String(trimmed.prefix(90)) : trimmed
    }

    /// Guidance block appended to the AI cleanup system prompt.
    public func cleanupGuidance() -> String? {
        var lines: [String] = []
        let name = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        let role = roleAndDomain.trimmingCharacters(in: .whitespacesAndNewlines)
        let accent = accentNote.trimmingCharacters(in: .whitespacesAndNewlines)
        let style = preferredStyle.trimmingCharacters(in: .whitespacesAndNewlines)
        if !name.isEmpty { lines.append("- Speaker: \(String(name.prefix(60))).") }
        if !role.isEmpty { lines.append("- Domain: \(String(role.prefix(160))).") }
        if !accent.isEmpty {
            lines.append("- Speech variety: \(String(accent.prefix(80))). Understand natural phrasing and idioms from this variety without over-rewriting the speaker's intent.")
        }
        if !style.isEmpty { lines.append("- Preferred style: \(String(style.prefix(240))).") }
        if keepNumbersAsDigits {
            lines.append("- Write numbers as digits (for example 3, 207, 4.5) rather than spelling them out as words.")
        }
        guard !lines.isEmpty else { return nil }
        return "Speaker profile:\n" + lines.joined(separator: "\n")
    }

    /// Friendly default accent label derived from a locale identifier like "en_IN".
    public static func defaultAccentNote(for localeIdentifier: String) -> String {
        let normalized = localeIdentifier.replacingOccurrences(of: "_", with: "-")
        if normalized.lowercased() == "en-in" { return "Indian English (en_IN)" }
        if normalized == AppSettings.autoLanguage || normalized.isEmpty { return "" }
        if let name = Locale(identifier: "en").localizedString(forIdentifier: normalized) {
            return "\(name) (\(localeIdentifier))"
        }
        return localeIdentifier
    }
}

/// One short sentence the user can read aloud during optional Voice Setup so OpenFlow can observe what the speech
/// model mishears for their voice and vocabulary.
public struct VoiceSetupSentence: Identifiable, Equatable, Sendable {
    public let id: UUID
    public var text: String
    public var focusTerms: [String]

    public init(id: UUID = UUID(), text: String, focusTerms: [String]) {
        self.id = id
        self.text = text
        self.focusTerms = focusTerms
    }
}

/// Builds 4 short practice sentences from the user's own profile, dictionary and learned words.
public enum VoiceSetupGenerator {
    static let fallbackTerms = ["Keydemand", "OpenFlow", "VS Code", "GitHub", "AWS", "S3", "EC2", "APIs"]

    public static func sentences(
        profile: PersonalProfile,
        dictionary: [DictionaryEntry],
        learned: [LearnedWord]
    ) -> [VoiceSetupSentence] {
        var terms: [String] = []
        var seen = Set<String>()
        func add(_ raw: String) {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.count >= 2, trimmed.count <= 32, !trimmed.contains("\n"),
                  seen.insert(trimmed.lowercased()).inserted else { return }
            terms.append(trimmed)
        }
        profile.peopleAndProjects.forEach(add)
        dictionary.filter(\.isEnabled).map(\.replacement).forEach(add)
        LearnedVocabulary.spellingTerms(learned: learned).forEach(add)
        if terms.count < 8 { fallbackTerms.forEach(add) }

        let t = { (i: Int) -> String in terms[i % terms.count] }
        let s1 = VoiceSetupSentence(
            text: "Check the \(t(0)) update in \(t(1)) and share the status.",
            focusTerms: [t(0), t(1)]
        )
        let s2 = VoiceSetupSentence(
            text: "We need to test \(t(2)) and \(t(3)) before pushing the changes.",
            focusTerms: [t(2), t(3)]
        )
        let s3 = VoiceSetupSentence(
            text: "Review the logs for \(t(4)) and \(t(5)) with \(t(6)).",
            focusTerms: [t(4), t(5), t(6)]
        )
        let s4 = VoiceSetupSentence(
            text: "Deploy \(t(7)) to slot 3 and check buckets 207 and 208.",
            focusTerms: [t(7)]
        )
        return [s1, s2, s3, s4]
    }
}

/// Compares what the user read aloud against what the speech model heard, returning safe candidate corrections.
public enum VoiceSetupAnalyzer {
    public static func extractCorrections(expected: String, heard: String) -> [LearnedCorrection] {
        let trimmedExpected = expected.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedHeard = heard.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedExpected.isEmpty, !trimmedHeard.isEmpty else { return [] }
        return EditDetector.learnableCorrections(inserted: trimmedHeard, edited: trimmedExpected)
    }
}
