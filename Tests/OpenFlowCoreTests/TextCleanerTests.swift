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
        XCTAssertEqual(result, "Meet on Wednesday")
    }

    func testSelfCorrectionIsShortSpanOnly() {
        let cleaner = TextCleaner()
        XCTAssertEqual(cleaner.clean("let's meet at 5 I mean 6 tomorrow", dictionary: [], snippets: []), "Let's meet at 6 tomorrow")
        XCTAssertEqual(cleaner.clean("call me on Monday no wait Friday afternoon", dictionary: [], snippets: []), "Call me on Friday afternoon")
        XCTAssertEqual(cleaner.clean("the review is in May sorry June", dictionary: [], snippets: []), "The review is in June")
        // A long clause before the marker is never swallowed.
        XCTAssertEqual(
            cleaner.clean("please send the quarterly numbers to the team before Tuesday sorry Wednesday", dictionary: [], snippets: []),
            "Please send the quarterly numbers to the team before Wednesday"
        )
    }

    func testDiscourseWordsAndApologiesSurvive() {
        let cleaner = TextCleaner()
        for sentence in [
            "I actually enjoyed the movie",
            "I would rather walk home",
            "We could rather easily ship Tuesday",
            "I'm sorry Dave",
            "Actually I think Tuesday works",
            "sorry Wednesday is full"
        ] {
            let result = cleaner.clean(sentence, dictionary: [], snippets: [])
            XCTAssertEqual(result.lowercased(), sentence.lowercased(), sentence)
        }
    }

    func testLongerSpokenFormsWinRegardlessOfRowOrder() {
        let dictionary = [
            DictionaryEntry(spoken: "open", replacement: "Open"),
            DictionaryEntry(spoken: "open flow", replacement: "OpenFlow")
        ]
        let cleaner = TextCleaner()
        XCTAssertEqual(cleaner.applyDictionary("the open flow app", dictionary: dictionary), "the OpenFlow app")
        XCTAssertEqual(cleaner.clean("the open flow app", dictionary: dictionary, snippets: []), "The OpenFlow app")
    }

    func testReplacementsAreLiteralNotTemplates() {
        let dictionary = [DictionaryEntry(spoken: "price", replacement: "$1 and \\0 \\n")]
        let snippets = [Snippet(trigger: "my rate", expansion: "Cost: $5 \\ per $hour")]
        let cleaner = TextCleaner()
        XCTAssertEqual(cleaner.applyDictionary("the price", dictionary: dictionary), "the $1 and \\0 \\n")
        XCTAssertEqual(cleaner.clean("my rate", dictionary: [], snippets: snippets), "Cost: $5 \\ per $hour")
    }

    func testInsertedSnippetTextIsNotRewrittenByTheDictionary() {
        let dictionary = [DictionaryEntry(spoken: "open flow", replacement: "OpenFlow")]
        let snippets = [Snippet(trigger: "my intro", expansion: "I build open flow")]
        let result = TextCleaner().clean("my intro and open flow", dictionary: dictionary, snippets: snippets)
        XCTAssertEqual(result, "I build open flow and OpenFlow")
    }

    func testCleanAndApplyReplacementsAgree() {
        let dictionary = [DictionaryEntry(spoken: "groq", replacement: "Groq"), DictionaryEntry(spoken: "", replacement: "x")]
        let snippets = [Snippet(trigger: "sign off", expansion: "Best,\nA", isEnabled: false)]
        let cleaner = TextCleaner()
        XCTAssertEqual(
            cleaner.clean("use groq sign off", dictionary: dictionary, snippets: snippets),
            cleaner.applyReplacements("Use groq sign off", dictionary: dictionary, snippets: snippets)
        )
        XCTAssertEqual(cleaner.applyDictionary("use groq sign off", dictionary: dictionary), "use Groq sign off")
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

    func testTrainingLearnsFromTheRawTranscriptOnly() {
        // The user fixed a word that only exists in OpenFlow's cleaned text; the raw side has nothing to learn.
        let cleanedOnly = TranscriptEntry(rawText: "ship the build", cleanedText: "Ship the bild.")
        let none = CorrectionLearner.learn(from: cleanedOnly, corrected: "Ship the build.", into: [])
        XCTAssertTrue(none.learned.isEmpty)
        XCTAssertTrue(none.dictionary.isEmpty)

        let entry = TranscriptEntry(rawText: "open flow works", cleanedText: "Open flow works.")
        let learned = CorrectionLearner.learn(from: entry, corrected: "OpenFlow works.", into: [])
        XCTAssertEqual(learned.learned, [LearnedCorrection(spoken: "open flow", written: "OpenFlow")])
        XCTAssertEqual(learned.dictionary.map(\.spoken), ["open flow"])
    }

    func testCommandEntriesAreNeverLearnedFrom() {
        let entry = TranscriptEntry(rawText: "make this formal", cleanedText: "Could you send it?", mode: "command")
        let result = CorrectionLearner.learn(from: entry, corrected: "Could you kindly send it?", into: [])
        XCTAssertTrue(result.learned.isEmpty)
        XCTAssertTrue(result.dictionary.isEmpty)
    }

    func testLearnedCorrectionAutoCorrectsTheNextTranscript() {
        let learned = CorrectionLearner.corrections(heard: "open flow works", corrected: "OpenFlow works")
        let dictionary = CorrectionLearner.merge(learned, into: [])
        let result = TextCleaner().applyDictionary("open flow works today", dictionary: dictionary)
        XCTAssertEqual(result, "OpenFlow works today")
    }
}

