import XCTest
@testable import OpenFlowCore

final class TextCleanerTests: XCTestCase {
    func testSmartShortcutIsDefault() {
        XCTAssertEqual(AppSettings().shortcutMode, .smart)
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

    func testDictionaryAndSnippetExpansion() {
        let dictionary = [DictionaryEntry(spoken: "open flow", replacement: "OpenFlow")]
        let snippets = [Snippet(trigger: "my sign off", expansion: "Thanks,\nArvind")]
        let result = TextCleaner().clean("open flow my sign off", dictionary: dictionary, snippets: snippets)
        XCTAssertEqual(result, "OpenFlow Thanks,\nArvind")
    }

    func testShortSpanSpokenCorrectionKeepsLeadingWords() {
        let result = TextCleaner().clean("meet on Tuesday sorry Wednesday", dictionary: [], snippets: [])
        XCTAssertEqual(result, "Meet on Wednesday")
    }

    func testDiscourseActuallyAndRatherSurvive() {
        XCTAssertEqual(
            TextCleaner().clean("I actually enjoyed the movie", dictionary: [], snippets: []),
            "I actually enjoyed the movie"
        )
        XCTAssertEqual(
            TextCleaner().applySelfCorrections("I actually enjoyed the movie"),
            "I actually enjoyed the movie"
        )
        XCTAssertEqual(
            TextCleaner().clean("I'd rather wait until Friday", dictionary: [], snippets: []),
            "I'd rather wait until Friday"
        )
        XCTAssertEqual(
            TextCleaner().applySelfCorrections("I'd rather wait until Friday"),
            "I'd rather wait until Friday"
        )
    }

    func testApologyIsNotASelfCorrection() {
        XCTAssertEqual(
            TextCleaner().applySelfCorrections("I'm sorry about that"),
            "I'm sorry about that"
        )
    }

    func testReplacementsPreferLongerSpokenFormsAndEscapeDollars() {
        let dictionary = [
            DictionaryEntry(spoken: "flow", replacement: "Wrong"),
            DictionaryEntry(spoken: "open flow", replacement: "OpenFlow"),
            DictionaryEntry(spoken: "price", replacement: "$100")
        ]
        let snippets = [Snippet(trigger: "my sign off", expansion: "Thanks $1")]
        let cleaner = TextCleaner()
        XCTAssertEqual(cleaner.applyReplacements("open flow", dictionary: dictionary, snippets: []), "OpenFlow")
        XCTAssertEqual(cleaner.applyDictionary("the price is fair", dictionary: dictionary), "the $100 is fair")
        XCTAssertEqual(
            cleaner.applyReplacements("my sign off", dictionary: [], snippets: snippets),
            "Thanks $1"
        )
        XCTAssertEqual(
            cleaner.clean("open flow my sign off", dictionary: dictionary, snippets: snippets),
            "OpenFlow Thanks $1"
        )
    }

    func testHistoryLimitRoundTripsInSettings() throws {
        var settings = AppSettings()
        settings.historyLimit = 25
        let decoded = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings))
        XCTAssertEqual(decoded.historyLimit, 25)
        let missing = try JSONDecoder().decode(AppSettings.self, from: Data("{}".utf8))
        XCTAssertEqual(missing.historyLimit, 100)
    }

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
}

