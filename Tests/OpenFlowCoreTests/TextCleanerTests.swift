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

    func testSimpleSpokenCorrection() {
        let result = TextCleaner().clean("meet on Tuesday sorry Wednesday", dictionary: [], snippets: [])
        XCTAssertEqual(result, "Meet on Wednesday", "Only the corrected word is replaced; the rest of the sentence stays")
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

