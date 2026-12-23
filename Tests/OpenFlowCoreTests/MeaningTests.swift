import XCTest
@testable import OpenFlowCore

final class ReplacementPathTests: XCTestCase {
    private let cleaner = TextCleaner()

    func testLongerSpokenFormsWinInEveryPath() {
        // Deliberately listed shortest first.
        let dictionary = [
            DictionaryEntry(spoken: "flow", replacement: "Flo"),
            DictionaryEntry(spoken: "open flow", replacement: "OpenFlow"),
            DictionaryEntry(spoken: "open flow pro", replacement: "OpenFlow Pro")
        ]
        let input = "open flow pro and open flow and flow"
        let expected = "OpenFlow Pro and OpenFlow and Flo"
        XCTAssertEqual(cleaner.applyDictionary(input, dictionary: dictionary), expected)
        XCTAssertEqual(cleaner.applyReplacements(input, dictionary: dictionary, snippets: []), expected)
        XCTAssertEqual(cleaner.clean(input, dictionary: dictionary, snippets: []), expected)

        var settings = AppSettings()
        settings.dictionary = dictionary
        for level in CleanupLevel.allCases {
            settings.cleanupLevel = level
            XCTAssertEqual(CleanupEngine.localCleanup(input, settings: settings), expected, "level \(level)")
        }
    }

    func testReplacementsAreInsertedLiterally() {
        let dictionary = [DictionaryEntry(spoken: "price tag", replacement: "$1 \\ $0")]
        let snippets = [Snippet(trigger: "my path", expansion: "C:\\Users\\$1")]
        let expected = "The $1 \\ $0 is at C:\\Users\\$1"
        XCTAssertEqual(cleaner.clean("the price tag is at my path", dictionary: dictionary, snippets: snippets), expected)
        XCTAssertEqual(cleaner.applyReplacements("The price tag is at my path", dictionary: dictionary, snippets: snippets), expected)
        XCTAssertEqual(cleaner.applyDictionary("price tag", dictionary: dictionary), "$1 \\ $0")
    }

    func testOnePassNeverRewritesAReplacement() {
        let dictionary = [
            DictionaryEntry(spoken: "acme", replacement: "Acme Corp"),
            DictionaryEntry(spoken: "corp", replacement: "Corporation")
        ]
        XCTAssertEqual(cleaner.applyDictionary("acme and corp", dictionary: dictionary), "Acme Corp and Corporation")

        // Snippet text is inserted exactly as saved, even if it contains a dictionary word.
        let snippets = [Snippet(trigger: "my sign off", expansion: "Thanks, acme team")]
        XCTAssertEqual(cleaner.applyReplacements("my sign off", dictionary: dictionary, snippets: snippets), "Thanks, acme team")
    }

    func testWholePhrasesOnlyAndOddSpokenForms() {
        let dictionary = [
            DictionaryEntry(spoken: "art", replacement: "Art"),
            DictionaryEntry(spoken: "c plus plus", replacement: "C++"),
            DictionaryEntry(spoken: "c++", replacement: "C++ (language)"),
            DictionaryEntry(spoken: "  spaced  ", replacement: "Spaced"),
            DictionaryEntry(spoken: "", replacement: "never"),
            DictionaryEntry(spoken: "off", replacement: "ON", isEnabled: false)
        ]
        XCTAssertEqual(cleaner.applyDictionary("start the art cart", dictionary: dictionary), "start the Art cart")
        XCTAssertEqual(cleaner.applyDictionary("I like c  plus plus", dictionary: dictionary), "I like C++")
        XCTAssertEqual(cleaner.applyDictionary("c++ is off", dictionary: dictionary), "C++ (language) is off")
        XCTAssertEqual(cleaner.applyDictionary("SPACED out", dictionary: dictionary), "Spaced out")
        XCTAssertEqual(cleaner.applyDictionary("", dictionary: dictionary), "")
    }

    func testSnippetProtectorUsesTheSameMatcher() {
        var protector = SnippetProtector(snippets: [
            Snippet(trigger: "sign off", expansion: "Bye"),
            Snippet(trigger: "my sign off", expansion: "Thanks,\n$1 Arvind")
        ])
        let protected = protector.protect("ok my sign off")
        XCTAssertEqual(protected, "ok [[S2]]", "The longer trigger wins")
        XCTAssertEqual(protector.restore("OK.\n[[S2]]"), "OK.\nThanks,\n$1 Arvind")
        XCTAssertEqual(protector.lostTokens(in: "OK."), ["[[S2]]"])
        XCTAssertTrue(protector.lostTokens(in: "OK. [[S2]]").isEmpty)
        XCTAssertTrue(protector.lostTokens(in: "OK, my sign off").isEmpty, "A kept trigger phrase is still expanded")
    }
}

final class SelfCorrectionTests: XCTestCase {
    private func full(_ text: String) -> String {
        TextCleaner().clean(text, dictionary: [], snippets: [])
    }

    func testOnlyTheCorrectedWordIsReplaced() {
        XCTAssertEqual(full("meet on Tuesday sorry Wednesday"), "Meet on Wednesday")
        XCTAssertEqual(full("meet on Tuesday, sorry, Wednesday at noon"), "Meet on Wednesday at noon")
        XCTAssertEqual(full("let's meet on Tuesday—sorry—Wednesday"), "Let's meet on Wednesday")
        XCTAssertEqual(full("Meet on Tuesday. Sorry, Wednesday."), "Meet on Wednesday.")
        XCTAssertEqual(full("the launch is in March I mean April next year"), "The launch is in April next year")
        XCTAssertEqual(full("see you tomorrow no wait Friday"), "See you Friday")
        XCTAssertEqual(full("send it Monday sorry Tuesday sorry Wednesday"), "Send it Wednesday")
    }

    func testNumbers() {
        XCTAssertEqual(full("call me at 5 sorry 6 pm"), "Call me at 6 pm")
        XCTAssertEqual(full("we need twenty five sorry twenty six chairs"), "We need twenty six chairs")
        XCTAssertEqual(full("page twenty five sorry thirty"), "Page thirty")
        XCTAssertEqual(full("it costs five thirty sorry six thirty"), "It costs six thirty")
        XCTAssertEqual(full("book three actually four seats"), "Book four seats")
        // Unclear how much was taken back: leave every word in place.
        XCTAssertEqual(full("come at five thirty sorry six"), "Come at five thirty sorry six")
    }

    func testDiscourseWordsSurvive() {
        for sentence in [
            "I actually enjoyed the movie",
            "I would rather stay home",
            "It was rather good actually",
            "Actually I think Tuesday works",
            "I'd rather meet on Tuesday than Wednesday",
            "Sorry I am late",
            "I am sorry I missed your call on Tuesday",
            "I'm sorry John",
            "You know what I mean about Tuesday",
            "Tuesday is actually fine",
            "I said sorry on Wednesday",
            "This one actually two of them are broken",
            "Wait no that is wrong"
        ] {
            XCTAssertEqual(full(sentence), sentence)
            XCTAssertEqual(SelfCorrection.apply(sentence), sentence)
        }
    }

    func testLightLevelDoesNotRewriteCorrections() {
        var settings = AppSettings()
        settings.cleanupLevel = .light
        XCTAssertEqual(CleanupEngine.localCleanup("meet on Tuesday sorry Wednesday", settings: settings), "Meet on Tuesday sorry Wednesday")
        settings.cleanupLevel = .full
        XCTAssertEqual(CleanupEngine.localCleanup("meet on Tuesday sorry Wednesday", settings: settings), "Meet on Wednesday")
    }

    func testNumberWordParsing() {
        XCTAssertEqual(NumberWords.parseSingleNumeral(["twenty", "five"]), 25)
        XCTAssertEqual(NumberWords.parseSingleNumeral(["two", "hundred", "and", "five"]), 205)
        XCTAssertEqual(NumberWords.parseSingleNumeral(["two", "thousand", "twenty", "six"]), 2026)
        XCTAssertEqual(NumberWords.parseSingleNumeral(["twelve", "hundred"]), 1200)
        XCTAssertEqual(NumberWords.parseSingleNumeral(["twenty", "first"]), 21)
        XCTAssertEqual(NumberWords.parseSingleNumeral(["hundred"]), 100)
        XCTAssertNil(NumberWords.parseSingleNumeral(["five", "thirty"]))
        XCTAssertNil(NumberWords.parseSingleNumeral(["twenty", "twenty"]))
        XCTAssertNil(NumberWords.parseSingleNumeral(["five", "five"]))
        XCTAssertNil(NumberWords.parseSingleNumeral([]))
    }
}

final class MeaningGuardTests: XCTestCase {
    private func check(_ raw: String, _ output: String, dictionary: [DictionaryEntry] = [], language: String? = "en") -> String? {
        MeaningGuard.violation(raw: raw, output: output, dictionary: dictionary, languageCode: language)
    }

    func testSupportedNumbersPass() {
        XCTAssertNil(check("we have twenty five people", "We have 25 people."))
        XCTAssertNil(check("meet at three thirty pm", "Meet at 3:30 PM."))
        XCTAssertNil(check("meet at five pm", "Meet at 5:00 PM."))
        XCTAssertNil(check("in twenty twenty six", "In 2026."))
        XCTAssertNil(check("born in nineteen ninety nine", "Born in 1999."))
        XCTAssertNil(check("it costs one thousand two hundred fifty dollars", "It costs $1,250."))
        XCTAssertNil(check("call five five five one two three four", "Call 555-1234."))
        XCTAssertNil(check("the third of march", "March 3rd."))
        XCTAssertNil(check("half past ten", "10:30"))
        XCTAssertNil(check("two and a half hours", "2.5 hours"))
        XCTAssertNil(check("there are 25 people", "There are twenty-five people."))
        XCTAssertNil(check("first buy milk second call mom", "1. Buy milk\n2. Call Mom"))
        XCTAssertNil(check("buy milk then call mom then sleep", "1. Buy milk\n2. Call Mom\n3. Sleep"), "List numbering is formatting")
        XCTAssertNil(check("five sorry six people", "Six people."), "Dropping the abandoned number is fine")
    }

    func testChangedNumbersFail() {
        XCTAssertNotNil(check("we have twenty five people", "We have 26 people."))
        XCTAssertNotNil(check("we have 25 people", "We have 52 people."))
        XCTAssertNotNil(check("we have five people", "We have six people."))
        XCTAssertNotNil(check("send the report", "Send the report by 5 PM."))
        XCTAssertNotNil(check("meet at three thirty", "Meet at 3:45."))
    }

    func testWeekdays() {
        XCTAssertNil(check("meet on tuesday sorry wednesday", "Meet on Wednesday."))
        XCTAssertNil(check("every tuesday", "On Tuesdays."))
        XCTAssertNotNil(check("meet on tuesday sorry wednesday", "Meet on Thursday."))
        XCTAssertNotNil(check("see you tomorrow", "See you on Friday."))
    }

    func testDictionaryTerms() {
        let dictionary = [
            DictionaryEntry(spoken: "open flow", replacement: "OpenFlow"),
            DictionaryEntry(spoken: "arvin", replacement: "Arvind"),
            DictionaryEntry(spoken: "gpt four", replacement: "GPT-4")
        ]
        XCTAssertNil(check("the open flow build is ready", "The OpenFlow build is ready.", dictionary: dictionary))
        XCTAssertNil(check("ask aravind about it", "Ask Arvind about it.", dictionary: dictionary), "A near miss in the transcript supports the preferred spelling")
        XCTAssertNil(check("we use gpt four here", "We use GPT-4 here.", dictionary: dictionary), "Digits inside a dictionary term are not judged as numbers")
        XCTAssertNil(check("the build is ready", "The build is ready.", dictionary: dictionary))

        XCTAssertNotNil(check("the build is ready", "The OpenFlow build is ready.", dictionary: dictionary), "A term that was never said")
        XCTAssertNotNil(check("the open flow build is ready", "The Overflow build is ready.", dictionary: dictionary), "A term that was said but changed")
        XCTAssertNotNil(check("ask arvin about it", "Ask Alvin about it.", dictionary: dictionary))
    }

    func testOtherLanguagesOnlyJudgeDigitForDigitChanges() {
        XCTAssertNil(check("tengo veinte perros", "Tengo 20 perros.", language: "es"), "Number words in other languages cannot be read")
        XCTAssertNotNil(check("tengo 25 perros", "Tengo 26 perros.", language: "es"))
        XCTAssertNotNil(check("i have twenty five dogs", "I have 26 dogs.", language: nil), "English number words are judged even when the language is auto")
    }

    func testEngineFallsBackToLocalCleanupWhenMeaningChanges() async {
        var settings = AppSettings()
        settings.localeIdentifier = "en-US"

        let weekday = await CleanupEngine.cleanup(raw: "meet on Tuesday sorry Wednesday", settings: settings, context: nil, chat: { _ in "Meet on Thursday." })
        XCTAssertFalse(weekday.usedAI)
        XCTAssertEqual(weekday.text, "Meet on Wednesday")
        XCTAssertTrue(weekday.fallbackReason?.contains("weekday") ?? false)

        let number = await CleanupEngine.cleanup(raw: "we need fifteen chairs", settings: settings, context: nil, chat: { _ in "We need 50 chairs." })
        XCTAssertFalse(number.usedAI)
        XCTAssertEqual(number.text, "We need fifteen chairs")
        XCTAssertTrue(number.fallbackReason?.contains("number") ?? false)

        settings.dictionary = [DictionaryEntry(spoken: "open flow", replacement: "OpenFlow")]
        let term = await CleanupEngine.cleanup(raw: "the build is done", settings: settings, context: nil, chat: { _ in "The OpenFlow build is done." })
        XCTAssertFalse(term.usedAI)
        XCTAssertEqual(term.text, "The build is done")

        let faithful = await CleanupEngine.cleanup(raw: "um we need fifteen chairs for the open flow demo on tuesday", settings: settings, context: nil, chat: { _ in
            "We need 15 chairs for the open flow demo on Tuesday."
        })
        XCTAssertTrue(faithful.usedAI)
        XCTAssertEqual(faithful.text, "We need 15 chairs for the OpenFlow demo on Tuesday.")
    }

    func testSnippetTextIsNotJudgedOrRewritten() async {
        var settings = AppSettings()
        settings.localeIdentifier = "en-US"
        settings.snippets = [Snippet(trigger: "my number", expansion: "Call 555-0100 on Monday, open flow team")]
        settings.dictionary = [DictionaryEntry(spoken: "open flow", replacement: "OpenFlow")]
        let kept = await CleanupEngine.cleanup(raw: "reach me my number", settings: settings, context: nil, chat: { _ in "Reach me: [[S1]]" })
        XCTAssertTrue(kept.usedAI)
        XCTAssertEqual(kept.text, "Reach me: Call 555-0100 on Monday, open flow team")

        let dropped = await CleanupEngine.cleanup(raw: "reach me my number", settings: settings, context: nil, chat: { _ in "Reach me." })
        XCTAssertFalse(dropped.usedAI, "A snippet the model dropped is restored by local cleanup")
        XCTAssertEqual(dropped.text, "Reach me Call 555-0100 on Monday, open flow team")
    }
}

final class ExplicitLearningTests: XCTestCase {
    func testLearnsFromTheRawSideOnly() {
        // The cleanup wrote "Arvin"; the user corrected it. The learned key is what was actually heard.
        let learned = CorrectionLearner.explicitCorrections(
            raw: "um meet arvin tomorrow", cleaned: "Meet Arvin tomorrow.", corrected: "Meet Arvind tomorrow."
        )
        XCTAssertEqual(learned, [LearnedCorrection(spoken: "arvin", written: "Arvind")])
    }

    func testNothingIsLearnedWithoutAUserChange() {
        // Raw and cleaned differ a lot, but the user saved the text unchanged.
        XCTAssertEqual(CorrectionLearner.explicitCorrections(
            raw: "um so i wanna meet on tuesday sorry wednesday", cleaned: "I want to meet on Wednesday.", corrected: "I want to meet on Wednesday."
        ), [])
    }

    func testModelWordingIsNotLearnedAsSpoken() {
        // The model wrote "Open Flo"; the raw transcript had "open flow". The row is keyed by the raw words.
        let learned = CorrectionLearner.explicitCorrections(
            raw: "the open flow build", cleaned: "The Open Flo build.", corrected: "The OpenFlow build."
        )
        XCTAssertEqual(learned, [LearnedCorrection(spoken: "open flow", written: "OpenFlow")])

        // A change to words the raw transcript never contained is not learned at all.
        XCTAssertEqual(CorrectionLearner.explicitCorrections(
            raw: "send the report", cleaned: "Send the quarterly report.", corrected: "Send the monthly report."
        ), [])
    }
}
