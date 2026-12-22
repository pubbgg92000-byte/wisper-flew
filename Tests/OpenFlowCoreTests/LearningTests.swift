import XCTest
@testable import OpenFlowCore

final class EditDetectorTests: XCTestCase {
    func testFindsTheEditedSentenceInsideAFieldWithSurroundingText() throws {
        let inserted = "Deploy it to Kiedemann tonight."
        let baseline = "Notes:\nDeploy it to Kiedemann tonight.\nNext item"
        let current = "Notes:\nDeploy it to Keydemand tonight.\nNext item"
        let edited = try XCTUnwrap(EditDetector.editedText(baseline: baseline, inserted: inserted, current: current))
        XCTAssertEqual(edited, "Deploy it to Keydemand tonight.")
        let corrections = EditDetector.learnableCorrections(inserted: inserted, edited: edited)
        XCTAssertEqual(corrections, [LearnedCorrection(spoken: "Kiedemann", written: "Keydemand")])
    }

    func testTextTypedAfterTheInsertionDoesNotBecomeACorrection() throws {
        let inserted = "Check the Kidman listing"
        let baseline = "Check the Kidman listing"
        let current = "Check the Keydemand listing and then ping Sam about the invoice tomorrow morning please"
        let edited = try XCTUnwrap(EditDetector.editedText(baseline: baseline, inserted: inserted, current: current))
        let corrections = EditDetector.learnableCorrections(inserted: inserted, edited: edited)
        XCTAssertEqual(corrections, [LearnedCorrection(spoken: "Kidman", written: "Keydemand")])
    }

    func testUnchangedOrMissingTextYieldsNothing() {
        XCTAssertNil(EditDetector.editedText(baseline: "Hello world", inserted: "Hello world", current: "Hello world"))
        XCTAssertNil(EditDetector.editedText(baseline: "abc", inserted: "not there", current: "abd"))
        XCTAssertNil(EditDetector.editedText(baseline: "Say hello", inserted: "hello", current: ""))
    }

    func testCommonWordSwapsAreNotLearned() {
        XCTAssertTrue(EditDetector.learnableCorrections(inserted: "this is good", edited: "this was good").isEmpty)
        XCTAssertTrue(EditDetector.learnableCorrections(inserted: "Send it now", edited: "send it now").isEmpty, "case-only edits are ignored")
        XCTAssertFalse(EditDetector.learnableCorrections(inserted: "run cube control", edited: "run kubectl").isEmpty)
    }

    func testRewritingTheWholeSentenceLearnsNothing() throws {
        let inserted = "we should probably move the launch to the following week"
        let edited = try XCTUnwrap(EditDetector.editedText(baseline: inserted, inserted: inserted, current: "Let us postpone the release by seven days, honestly"))
        XCTAssertTrue(EditDetector.learnableCorrections(inserted: inserted, edited: edited).isEmpty)
    }
}

final class LearnedVocabularyTests: XCTestCase {
    private let fix = LearnedCorrection(spoken: "Kidman", written: "Keydemand")

    func testCorrectionBecomesAReplacementAfterTheThreshold() {
        var words: [LearnedWord] = []
        let first = LearnedVocabulary.recordCorrection(fix, threshold: 2, into: &words)
        XCTAssertEqual(first?.status, .pending)
        XCTAssertTrue(LearnedVocabulary.effectiveDictionary(base: [], learned: words).isEmpty)
        XCTAssertEqual(LearnedVocabulary.hintTerms(learned: words), ["Keydemand"])
        let second = LearnedVocabulary.recordCorrection(fix, threshold: 2, into: &words)
        XCTAssertEqual(second?.status, .active)
        XCTAssertEqual(second?.count, 2)
        let dictionary = LearnedVocabulary.effectiveDictionary(base: [], learned: words)
        XCTAssertEqual(dictionary.map(\.spoken), ["Kidman"])
        XCTAssertEqual(TextCleaner().applyDictionary("Check the kidman listing", dictionary: dictionary), "Check the Keydemand listing")
    }

    func testThresholdOneActivatesImmediately() {
        var words: [LearnedWord] = []
        XCTAssertEqual(LearnedVocabulary.recordCorrection(fix, threshold: 1, into: &words)?.status, .active)
    }

    func testUsersOwnDictionaryWinsOverLearnedReplacement() {
        var words = [LearnedWord(term: "Keydemand", spoken: "Kidman", source: .correction, status: .active)]
        words.append(LearnedWord(term: "Other", spoken: "kidman", source: .correction, status: .active))
        let base = [DictionaryEntry(spoken: "kidman", replacement: "KeyDemand")]
        let effective = LearnedVocabulary.effectiveDictionary(base: base, learned: words)
        XCTAssertEqual(effective.count, 1)
        XCTAssertEqual(effective.first?.replacement, "KeyDemand")
    }

    func testRemovedWordsAreNeverLearnedAgain() {
        var words: [LearnedWord] = []
        LearnedVocabulary.recordFrequency([.init(term: "Muse", count: 4)], into: &words)
        let id = words[0].id
        LearnedVocabulary.remove(id, from: &words)
        XCTAssertTrue(LearnedVocabulary.visible(words).isEmpty)
        XCTAssertTrue(LearnedVocabulary.recordFrequency([.init(term: "muse", count: 9)], into: &words).isEmpty)
        XCTAssertNil(LearnedVocabulary.recordCorrection(LearnedCorrection(spoken: "moose", written: "Muse"), threshold: 1, into: &words))
        XCTAssertTrue(LearnedVocabulary.hintTerms(learned: words).isEmpty)
    }

    func testManualWordsAreRemovedForRealAndCanBeAddedBack() {
        var words: [LearnedWord] = []
        XCTAssertTrue(LearnedVocabulary.addManual("Warp", into: &words))
        XCTAssertFalse(LearnedVocabulary.addManual("   ", into: &words))
        LearnedVocabulary.remove(words[0].id, from: &words)
        XCTAssertTrue(words.isEmpty)
    }

    func testSuggestionsStayUnusedUntilApproved() {
        var words: [LearnedWord] = []
        XCTAssertEqual(LearnedVocabulary.addSuggestions(["Terraform", "terraform", ""], into: &words), 1)
        XCTAssertTrue(LearnedVocabulary.hintTerms(learned: words).isEmpty)
        LearnedVocabulary.approve(words[0].id, in: &words)
        XCTAssertEqual(LearnedVocabulary.hintTerms(learned: words), ["Terraform"])
        XCTAssertTrue(words[0].reviewed)
    }

    func testListIsBounded() {
        var words: [LearnedWord] = (0..<(LearnedVocabulary.maxWords + 20)).map {
            LearnedWord(term: "w\($0)", source: .frequency, lastSeen: Date(timeIntervalSince1970: Double($0)))
        }
        words.append(LearnedWord(term: "Mine", source: .manual))
        LearnedVocabulary.prune(&words)
        XCTAssertLessThanOrEqual(words.count, LearnedVocabulary.maxWords)
        XCTAssertTrue(words.contains { $0.term == "Mine" }, "words the user typed are never pruned")
    }
}

final class FrequencyLearnerTests: XCTestCase {
    func testRepeatedTechnicalTermsAndNamesAreFound() {
        let texts = [
            "Deploy to EC2 and check S3 for Keydemand.",
            "The S3 bucket is ready, restart the kubeCtl pod.",
            "Ping the Keydemand team about the listing.",
            "Check S3 again and tell Keydemand.",
            "Nothing interesting here at all."
        ]
        let found = FrequencyLearner.candidates(in: texts, known: [])
        let terms = found.map(\.term)
        XCTAssertTrue(terms.contains("S3"))
        XCTAssertTrue(terms.contains("Keydemand"))
        XCTAssertFalse(terms.contains("EC2"), "only seen once")
        XCTAssertEqual(found.first(where: { $0.term == "S3" })?.count, 3)
    }

    func testSentenceStartCapitalsDatesAndCommonWordsAreNotLearned() {
        let texts = Array(repeating: "Monday we ship. Okay, the 3rd of May at 5pm. Thanks. I think so.", count: 5)
        XCTAssertTrue(FrequencyLearner.candidates(in: texts, known: []).isEmpty)
    }

    func testKnownTermsAreSkippedAndIdentifiersFound() {
        let texts = Array(repeating: "Use us_east_1 and my_bucket_name with GitHub.", count: 4)
        let found = FrequencyLearner.candidates(in: texts, known: ["github"]).map(\.term)
        XCTAssertTrue(found.contains("us_east_1"))
        XCTAssertFalse(found.contains("GitHub"))
    }

    func testATermIsCountedOncePerDictation() {
        let texts = ["S3 S3 S3 S3 S3", "nothing", "nothing else"]
        XCTAssertTrue(FrequencyLearner.candidates(in: texts, known: []).isEmpty)
    }
}

final class SettingsMigrationTests: XCTestCase {
    func testOldSettingsMoveToWhisperV3AndGetSeededVocabularyOnce() throws {
        let old = Data(#"{"provider":"groq","groqTranscriptionModel":"whisper-large-v3-turbo","localeIdentifier":"en_IN","dictionary":[{"id":"6F0C1E64-6B2B-4B66-9D3A-0F5E8E5E2B11","spoken":"a","replacement":"b","isEnabled":true}]}"#.utf8)
        var settings = try JSONDecoder().decode(AppSettings.self, from: old)
        XCTAssertEqual(settings.settingsVersion, 1)
        XCTAssertTrue(SettingsMigration.apply(to: &settings, seedTerms: ["Keydemand", "Muse"]))
        XCTAssertEqual(settings.groqTranscriptionModel, "whisper-large-v3")
        XCTAssertEqual(settings.settingsVersion, AppSettings.currentVersion)
        XCTAssertEqual(settings.learnedWords.map(\.term), ["Keydemand", "Muse"])
        XCTAssertEqual(settings.dictionary.count, 1, "the user's Dictionary is untouched")
        XCTAssertEqual(settings.localeIdentifier, "en_IN")
        // Second run does nothing.
        XCTAssertFalse(SettingsMigration.apply(to: &settings, seedTerms: ["Keydemand", "Another"]))
        XCTAssertEqual(settings.learnedWords.count, 2)
    }

    func testAChosenNonTurboModelIsNotOverwritten() throws {
        var settings = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"groqTranscriptionModel":"some-custom-model"}"#.utf8))
        SettingsMigration.apply(to: &settings)
        XCTAssertEqual(settings.groqTranscriptionModel, "some-custom-model")
    }

    func testNewSettingsRoundTripWithLearningFields() throws {
        var settings = AppSettings()
        settings.autoLearn = false
        settings.learnThreshold = 1
        settings.learnedWords = [LearnedWord(term: "Keydemand", spoken: "Kidman", source: .correction, status: .pending, count: 1)]
        let decoded = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings))
        XCTAssertEqual(decoded, settings)
        XCTAssertFalse(SettingsMigration.apply(to: &settings), "fresh settings are already current")
    }

    func testLearnedCorrectionsReachTheCleanupAndGuardThroughEffectiveSettings() {
        var settings = AppSettings()
        settings.learnedWords = [LearnedWord(term: "Keydemand", spoken: "Kidman", source: .correction, status: .active, count: 2)]
        let effective = settings.withLearnedVocabulary()
        XCTAssertEqual(effective.dictionary.map(\.replacement), ["Keydemand"])
        XCTAssertEqual(CleanupEngine.localCleanup("check the kidman listing", settings: effective).contains("Keydemand"), true)
        XCTAssertTrue(effective.spellingTerms.contains("Keydemand"))
        XCTAssertTrue(settings.dictionary.isEmpty, "the stored Dictionary is not modified")
    }
}

final class VocabularyCasingTests: XCTestCase {
    func testCodesAndCamelCaseNamesGetTheirCasingFixedButPlainWordsDoNot() {
        let words = ["S3", "GitHub", "VS Code", "Keydemand", "Warp"].map { LearnedWord(term: $0, source: .manual, status: .active) }
        let dictionary = LearnedVocabulary.effectiveDictionary(base: [], learned: words)
        XCTAssertEqual(Set(dictionary.map(\.replacement)), ["S3", "GitHub", "VS Code"])
        let fixed = TextCleaner().applyDictionary("push it to github and check s3 in vs code, warp keydemand", dictionary: dictionary)
        XCTAssertEqual(fixed, "push it to GitHub and check S3 in VS Code, warp keydemand")
    }
}
