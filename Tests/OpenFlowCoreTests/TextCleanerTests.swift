import XCTest
@testable import OpenFlowCore

final class TextCleanerTests: XCTestCase {
    func testSmartShortcutIsDefault() {
        XCTAssertEqual(AppSettings().shortcutMode, .smart)
        XCTAssertEqual(AppSettings().cleanupLevel, .full)
    }

    func testLaunchAtLoginDefaultsOnAndRoundTrips() throws {
        XCTAssertTrue(AppSettings().launchAtLogin)
        let missing = try JSONDecoder().decode(AppSettings.self, from: Data("{}".utf8))
        XCTAssertTrue(missing.launchAtLogin)

        var settings = AppSettings()
        settings.launchAtLogin = false
        let decoded = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings))
        XCTAssertFalse(decoded.launchAtLogin)
    }

    func testCommandOptionHoldMatchesOnlyThoseModifiers() throws {
        XCTAssertTrue(ModifierChord([.command, .option]).matchesExactly(.commandOption))
        XCTAssertFalse(ModifierChord([.command, .option, .shift]).matchesExactly(.commandOption))
        XCTAssertFalse(ModifierChord.command.matchesExactly(.commandOption))

        var settings = AppSettings()
        settings.shortcutMode = .pushToTalk
        settings.shortcutModifiers = .commandOption
        settings.shortcutKeyCode = AppSettings.modifiersOnlyKeyCode
        let decoded = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings))
        XCTAssertEqual(decoded.shortcutMode, .pushToTalk)
        XCTAssertEqual(decoded.shortcutModifiers, .commandOption)
        XCTAssertEqual(decoded.shortcutKeyCode, AppSettings.modifiersOnlyKeyCode)
    }

    func testRemovesFillersAndFormatsPunctuation() {
        XCTAssertEqual(TextCleaner().clean("um hello comma uh world question mark"), "Hello, world?")
    }

    func testParagraphCue() {
        XCTAssertEqual(TextCleaner().clean("first thought new paragraph second thought"), "First thought\n\nsecond thought")
    }

    func testCanDisableCleanupStages() {
        let options = CleanupOptions(removeFillers: false, spokenPunctuation: false, capitalizeSentences: false)
        XCTAssertEqual(TextCleaner().clean("um hello comma", options: options), "um hello comma")
    }

    // MARK: - Item 11: Unified longest-first escaped dictionary & snippet replacement path

    func testDictionaryAndSnippetExpansion() {
        let dictionary = [DictionaryEntry(spoken: "open flow", replacement: "OpenFlow")]
        let snippets = [Snippet(trigger: "my sign off", expansion: "Thanks,\nArvind")]
        let result = TextCleaner().clean("open flow my sign off", dictionary: dictionary, snippets: snippets)
        XCTAssertEqual(result, "OpenFlow Thanks,\nArvind")
    }

    func testLongerSpokenFormsWinAndReplacementsAreEscapedAcrossBothPaths() {
        let dictionary = [
            DictionaryEntry(spoken: "open", replacement: "Closed"),
            DictionaryEntry(spoken: "open flow", replacement: "Open Flow $1"),
            DictionaryEntry(spoken: "price tag", replacement: "$100\\mo")
        ]
        let snippets = [
            Snippet(trigger: "sign", expansion: "WRONG"),
            Snippet(trigger: "my sign off", expansion: "Best $0 \\ regards")
        ]
        let cleaner = TextCleaner()

        let dictOnly = cleaner.applyDictionary("open flow and open at price tag", dictionary: dictionary)
        XCTAssertEqual(dictOnly, "Open Flow $1 and Closed at $100\\mo")

        let cleaned = cleaner.clean("open flow and open at price tag my sign off", dictionary: dictionary, snippets: snippets)
        XCTAssertEqual(cleaned, "Open Flow $1 and Closed at $100\\mo Best $0 \\ regards")
    }

    func testSnippetExpansionIsNotMutatedByDictionary() {
        let dictionary = [DictionaryEntry(spoken: "openflow", replacement: "OpenFlow")]
        let snippets = [Snippet(trigger: "my email", expansion: "arvind@openflow.dev")]
        let result = TextCleaner().clean("reach me at my email", dictionary: dictionary, snippets: snippets)
        XCTAssertEqual(result, "Reach me at arvind@openflow.dev")
    }

    // MARK: - Item 12: Short-span self-correction & discourse "actually" / "rather"

    func testShortSpanSelfCorrectionKeepsEarlierWords() {
        let cleaner = TextCleaner()
        XCTAssertEqual(
            cleaner.clean("meet on Tuesday sorry Wednesday", dictionary: [], snippets: []),
            "Meet on Wednesday"
        )
        XCTAssertEqual(
            cleaner.clean("meet on Tuesday, sorry, Wednesday at 3 pm", dictionary: [], snippets: []),
            "Meet on Wednesday at 3 pm"
        )
        XCTAssertEqual(
            cleaner.clean("meet on Tuesday, sorry, on Wednesday", dictionary: [], snippets: []),
            "Meet on Wednesday"
        )
        XCTAssertEqual(
            cleaner.clean("send 5 no wait 10 copies", dictionary: [], snippets: []),
            "Send 10 copies"
        )
    }

    func testDiscourseActuallyAndRatherAndApologeticSorrySurvive() {
        let cleaner = TextCleaner()
        XCTAssertEqual(
            cleaner.clean("I actually enjoyed the movie", dictionary: [], snippets: []),
            "I actually enjoyed the movie"
        )
        XCTAssertEqual(
            cleaner.clean("actually we should ship this today", dictionary: [], snippets: []),
            "Actually we should ship this today"
        )
        XCTAssertEqual(
            cleaner.clean("I would rather wait until Friday", dictionary: [], snippets: []),
            "I would rather wait until Friday"
        )
        XCTAssertEqual(
            cleaner.clean("it was rather cold outside", dictionary: [], snippets: []),
            "It was rather cold outside"
        )
        XCTAssertEqual(
            cleaner.clean("I am sorry about the delay", dictionary: [], snippets: []),
            "I am sorry about the delay"
        )
    }

    // MARK: - Item 14: Explicit History training from raw transcript only

    func testLearnsOnlyTheWordsThatChanged() {
        let learned = CorrectionLearner.corrections(
            heard: "meet arvind tomorrow",
            corrected: "meet Arvind M tomorrow"
        )
        XCTAssertEqual(learned, [LearnedCorrection(spoken: "arvind", written: "Arvind M")])
    }

    func testDoesNotLearnWhenTheTextIsAlreadyRight() {
        XCTAssertEqual(
            CorrectionLearner.corrections(heard: "ship the build", corrected: "ship the build"),
            []
        )
        XCTAssertEqual(
            CorrectionLearner.corrections(heard: "Hello", corrected: "hello"),
            []
        )
    }

    func testLearnedCorrectionAutoCorrectsTheNextTranscript() {
        let learned = CorrectionLearner.corrections(heard: "open flow works", corrected: "OpenFlow works")
        let dictionary = CorrectionLearner.merge(learned, into: [])
        let result = TextCleaner().applyDictionary("open flow works today", dictionary: dictionary)
        XCTAssertEqual(result, "OpenFlow works today")
    }

    func testHistoryTrainLearnsOnlyFromRawTranscriptSide() {
        // AI cleanup hallucinated "VoiceLink" in cleanedText, while rawText heard "open flow".
        let entry = TranscriptEntry(
            rawText: "um we use open flow comma today",
            cleanedText: "We use VoiceLink, today."
        )
        let outcome = CorrectionLearner.train(
            entry: entry,
            corrected: "We use OpenFlow, today.",
            into: []
        )
        XCTAssertEqual(outcome?.learned, [LearnedCorrection(spoken: "open flow", written: "OpenFlow")])
        XCTAssertEqual(outcome?.dictionary.map(\.spoken), ["open flow"])
        XCTAssertEqual(outcome?.dictionary.map(\.replacement), ["OpenFlow"])
        XCTAssertEqual(outcome?.updatedEntry.cleanedText, "We use OpenFlow, today.")

        // When rawText already had the right term and only cleanedText was wrong, no bogus dictionary row is learned.
        let alreadyRawRight = TranscriptEntry(
            rawText: "we use OpenFlow today",
            cleanedText: "We use VoiceLink today."
        )
        let second = CorrectionLearner.train(
            entry: alreadyRawRight,
            corrected: "We use OpenFlow today.",
            into: []
        )
        XCTAssertEqual(second?.learned, [])
        XCTAssertEqual(second?.dictionary, [])
    }
}
