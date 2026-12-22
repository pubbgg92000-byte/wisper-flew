import XCTest
@testable import OpenFlowCore

final class PersonalProfileTests: XCTestCase {
    func testProfileFeedsWhisperPromptInsideTokenBudget() throws {
        let profile = PersonalProfile(
            displayName: "Arvind",
            roleAndDomain: "Software & DevOps engineer working on Keydemand",
            accentNote: "Indian English (en_IN)",
            peopleAndProjects: ["Keydemand", "Grok Bot", "Pratik", "Stephen"],
            preferredStyle: "Concise and direct",
            keepNumbersAsDigits: true
        )
        let prompt = try XCTUnwrap(WhisperPromptBuilder.build(style: .code, terms: ["Lambda"], profile: profile))
        XCTAssertLessThanOrEqual(WhisperPromptBuilder.estimateTokens(prompt), WhisperPromptBuilder.tokenBudget)
        XCTAssertTrue(prompt.contains("Keydemand"))
        XCTAssertTrue(prompt.contains("Pratik"))
        XCTAssertTrue(prompt.contains("Topic:"))
        let profileRange = try XCTUnwrap(prompt.range(of: "Keydemand"))
        let builtInRange = try XCTUnwrap(prompt.range(of: "kubectl"))
        XCTAssertLessThan(profileRange.lowerBound, builtInRange.lowerBound)
    }

    func testProfileGuidesCleanupPromptAndNumbersAsDigits() {
        let profile = PersonalProfile(
            displayName: "Arvind",
            roleAndDomain: "DevOps engineer",
            accentNote: "Indian English (en_IN)",
            peopleAndProjects: ["Pratik", "Keydemand"],
            preferredStyle: "Keep it crisp",
            keepNumbersAsDigits: true
        )
        let prompt = PromptBuilder.cleanupSystemPrompt(
            level: .full, style: .neutral, dictionaryTerms: profile.cleanedTerms, languageName: "English", profile: profile
        )
        XCTAssertTrue(prompt.contains("Speaker profile:"))
        XCTAssertTrue(prompt.contains("Indian English (en_IN)"))
        XCTAssertTrue(prompt.contains("Keep it crisp"))
        XCTAssertTrue(prompt.contains("Write numbers as digits"))
        XCTAssertTrue(prompt.contains("Pratik"))
    }

    func testSettingsIncludeProfileTermsInHintsAndSpellingsAndRoundTrip() throws {
        var settings = AppSettings()
        settings.profile = PersonalProfile(
            displayName: "Arvind",
            roleAndDomain: "Engineering",
            accentNote: "Indian English (en_IN)",
            peopleAndProjects: ["Grok Bot", "Pratik"],
            preferredStyle: "Direct",
            keepNumbersAsDigits: true
        )
        XCTAssertTrue(settings.hintTerms.contains("Grok Bot"))
        XCTAssertTrue(settings.spellingTerms.contains("Pratik"))
        let decoded = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings))
        XCTAssertEqual(decoded.profile, settings.profile)
    }

    func testDefaultAccentNoteFormatsEnIN() {
        XCTAssertEqual(PersonalProfile.defaultAccentNote(for: "en_IN"), "Indian English (en_IN)")
        XCTAssertEqual(PersonalProfile.defaultAccentNote(for: "en-IN"), "Indian English (en_IN)")
        XCTAssertEqual(PersonalProfile.defaultAccentNote(for: AppSettings.autoLanguage), "")
    }
}

final class LearningSafetyTests: XCTestCase {
    func testChatPlaceholderTextIsRejectedByEditDetector() {
        let inserted = "Is our skills updated"
        XCTAssertNil(EditDetector.editedText(baseline: inserted, inserted: inserted, current: "Queue another message…"))
        XCTAssertNil(EditDetector.editedText(baseline: inserted, inserted: inserted, current: "Type a message..."))
        // Even without an ellipsis, completely replacing the entire chat field with unrelated text is not a word fix.
        XCTAssertNil(EditDetector.editedText(baseline: "Any ready for PR", inserted: "Any ready for PR", current: "Start a new conversation"))
    }

    func testNumberChangingCorrectionsAreNeverLearnedOrApplied() {
        XCTAssertTrue(CorrectionLearner.changesNumbers(spoken: "207", written: "208"))
        XCTAssertTrue(CorrectionLearner.changesNumbers(spoken: "S3", written: "S4"))
        XCTAssertTrue(CorrectionLearner.changesNumbers(spoken: "Estrange 10N", written: "S3"))
        XCTAssertTrue(CorrectionLearner.changesNumbers(spoken: "three", written: "four"))
        XCTAssertFalse(CorrectionLearner.changesNumbers(spoken: "Kiedemann", written: "Keydemand"))
        XCTAssertFalse(CorrectionLearner.changesNumbers(spoken: "grogbot", written: "Grok Bot"))
        XCTAssertFalse(CorrectionLearner.changesNumbers(spoken: "APSes", written: "APIs"))

        XCTAssertFalse(EditDetector.isLearnable(LearnedCorrection(spoken: "207", written: "208")))
        XCTAssertFalse(EditDetector.isLearnable(LearnedCorrection(spoken: "S3", written: "S4")))
        XCTAssertFalse(EditDetector.isLearnable(LearnedCorrection(spoken: "Is our skills updated", written: "Queue another message…")))

        // Defense in depth: even if a bad rule exists in settings, effectiveDictionary will not apply it.
        let bad = [
            LearnedWord(term: "208", spoken: "207", source: .correction, status: .active),
            LearnedWord(term: "Queue another message…", spoken: "hello", source: .correction, status: .active),
            LearnedWord(term: "Keydemand", spoken: "Kiedemann", source: .correction, status: .active)
        ]
        let dict = LearnedVocabulary.effectiveDictionary(base: [], learned: bad)
        XCTAssertEqual(dict.map(\.replacement), ["Keydemand"])
    }

    func testHistoryTrainIgnoresNumberChanges() {
        let entry = TranscriptEntry(rawText: "Check bucket 207 for Kiedemann", cleanedText: "Check bucket 207 for Kiedemann")
        let result = CorrectionLearner.learn(from: entry, corrected: "Check bucket 208 for Keydemand", into: [])
        XCTAssertEqual(result.learned, [LearnedCorrection(spoken: "Kiedemann", written: "Keydemand")])
    }

    func testMigrationV4PrunesPlaceholderCorrectionsAndSeedsProfileOnce() throws {
        var settings = AppSettings()
        settings.settingsVersion = 3
        settings.localeIdentifier = "en_IN"
        settings.learnedWords = [
            LearnedWord(term: "Queue another message…", spoken: "Is our skills updated", source: .correction, status: .pending, reviewed: false),
            LearnedWord(term: "dev", spoken: "DAU", source: .correction, status: .pending, reviewed: false)
        ]
        let seed = PersonalProfile(displayName: "Arvind", peopleAndProjects: ["Keydemand", "Pratik"])
        XCTAssertTrue(SettingsMigration.apply(to: &settings, seedProfile: seed))
        XCTAssertEqual(settings.settingsVersion, AppSettings.currentVersion)
        XCTAssertEqual(settings.learnedWords.map(\.term), ["dev"])
        XCTAssertEqual(settings.profile.peopleAndProjects, ["Keydemand", "Pratik"])
        // Running migration again does not overwrite edits.
        settings.profile.displayName = "Custom"
        XCTAssertFalse(SettingsMigration.apply(to: &settings, seedProfile: seed))
        XCTAssertEqual(settings.profile.displayName, "Custom")
    }
}

final class VoiceSetupTests: XCTestCase {
    func testGeneratorBuildsFourSentencesUsingUserTerms() {
        let profile = PersonalProfile(peopleAndProjects: ["Keydemand", "Grok Bot", "Pratik", "Stephen"])
        let sentences = VoiceSetupGenerator.sentences(profile: profile, dictionary: [], learned: [])
        XCTAssertEqual(sentences.count, 4)
        let combined = sentences.map(\.text).joined(separator: " ")
        XCTAssertTrue(combined.contains("Keydemand"))
        XCTAssertTrue(combined.contains("Grok Bot"))
        XCTAssertTrue(combined.contains("Pratik"))
    }

    func testAnalyzerExtractsSafeMishearingsFromVoiceSetup() {
        let expected = "Check the Keydemand update in Grok Bot with Pratik and check the APIs."
        let heard = "Check the Kiedemann update in grogbot with Patrick and check the APSes."
        let fixes = VoiceSetupAnalyzer.extractCorrections(expected: expected, heard: heard)
        XCTAssertEqual(Set(fixes), [
            LearnedCorrection(spoken: "Kiedemann", written: "Keydemand"),
            LearnedCorrection(spoken: "grogbot", written: "Grok Bot"),
            LearnedCorrection(spoken: "Patrick", written: "Pratik"),
            LearnedCorrection(spoken: "APSes", written: "APIs")
        ])
    }

    func testAnalyzerIgnoresNumberDifferencesInVoiceSetup() {
        let expected = "Deploy to slot 3 and check buckets 207 and 208."
        let heard = "Deploy to slot 4 and check buckets 207 and 209."
        XCTAssertTrue(VoiceSetupAnalyzer.extractCorrections(expected: expected, heard: heard).isEmpty)
    }
}
