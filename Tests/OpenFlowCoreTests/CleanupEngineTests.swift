import XCTest
@testable import OpenFlowCore

final class CleanupEngineTests: XCTestCase {
    private actor Recorder {
        var messages: [[ChatMessage]] = []
        func record(_ m: [ChatMessage]) { messages.append(m) }
    }

    func testUsesModelOutputAndRestoresSnippetsAndDictionary() async {
        var settings = AppSettings()
        settings.snippets = [Snippet(trigger: "my sign off", expansion: "Thanks,\nArvind")]
        settings.dictionary = [DictionaryEntry(spoken: "open flow", replacement: "OpenFlow")]
        let recorder = Recorder()
        let outcome = await CleanupEngine.cleanup(
            raw: "um the open flow build is done my sign off", settings: settings,
            context: AppContext(bundleID: "com.tinyspeck.slackmacgap", appName: "Slack"),
            chat: { messages in
                await recorder.record(messages)
                return "The open flow build is done.\n[[S1]]"
            })
        XCTAssertTrue(outcome.usedAI)
        XCTAssertEqual(outcome.text, "The OpenFlow build is done.\nThanks,\nArvind")
        let sent = await recorder.messages.first
        XCTAssertEqual(sent?.count, 2)
        XCTAssertTrue(sent?[0].content.contains("chat message") ?? false)
        XCTAssertTrue(sent?[1].content.contains("[[S1]]") ?? false)
        XCTAssertFalse(sent?[1].content.contains("my sign off") ?? true)
    }

    func testFallsBackOnErrorAndTimeout() async {
        let settings = AppSettings()
        struct Boom: Error {}
        let failed = await CleanupEngine.cleanup(raw: "um hello comma world", settings: settings, context: nil, chat: { _ in throw Boom() })
        XCTAssertFalse(failed.usedAI)
        XCTAssertEqual(failed.text, "Hello, world")
        XCTAssertNotNil(failed.fallbackReason)

        let slow = await CleanupEngine.cleanup(raw: "um hello", settings: settings, context: nil, chat: { _ in
            try await Task.sleep(nanoseconds: 2_000_000_000); return "late"
        }, timeout: 0.2)
        XCTAssertFalse(slow.usedAI)
        XCTAssertEqual(slow.text, "Hello")
    }

    func testRejectsAnswersInsteadOfRewrites() async {
        let outcome = await CleanupEngine.cleanup(raw: "what is the capital of france", settings: AppSettings(), context: nil, chat: { _ in
            String(repeating: "The capital of France is Paris, a city known for art and food. ", count: 4)
        })
        XCTAssertFalse(outcome.usedAI)
        XCTAssertEqual(outcome.text, "What is the capital of france")
    }

    func testNoneLevelSkipsModel() async {
        var settings = AppSettings()
        settings.cleanupLevel = .none
        settings.dictionary = [DictionaryEntry(spoken: "open flow", replacement: "OpenFlow")]
        let outcome = await CleanupEngine.cleanup(raw: "um open flow rocks", settings: settings, context: nil, chat: { _ in
            XCTFail("should not call the model"); return ""
        })
        XCTAssertEqual(outcome.text, "um OpenFlow rocks")
        XCTAssertFalse(outcome.usedAI)
    }

    func testNoChatUsesLocalCleanup() async {
        let outcome = await CleanupEngine.cleanup(raw: "hello world question mark", settings: AppSettings(), context: nil, chat: nil)
        XCTAssertEqual(outcome.text, "Hello world?")
        XCTAssertFalse(outcome.usedAI)
    }

    func testContextAwarenessOffUsesNeutralStyle() {
        var settings = AppSettings()
        settings.contextAwareness = false
        var protector = SnippetProtector(snippets: [])
        let messages = CleanupEngine.cleanupMessages(raw: "hi", settings: settings, context: AppContext(bundleID: "com.apple.dt.Xcode", appName: "Xcode"), protector: &protector)
        XCTAssertFalse(messages[0].content.contains("camelCase"))
        XCTAssertFalse(messages[1].content.contains("Xcode"))
    }

    func testCommandAppliesInstruction() async throws {
        let recorder = Recorder()
        let result = try await CleanupEngine.command(instruction: "make this more formal", selection: "hey can u send it", settings: AppSettings(), context: nil, chat: { messages in
            await recorder.record(messages)
            return "Could you please send it?"
        })
        XCTAssertEqual(result, "Could you please send it?")
        let sent = await recorder.messages.first
        XCTAssertTrue(sent?[1].content.contains("<instruction>\nmake this more formal\n</instruction>") ?? false)
    }

    // MARK: - Item 13: Fidelity fallback when model changes numbers, weekdays, or dictionary terms

    func testFallsBackWhenModelChangesOrDropsNumbers() async {
        let settings = AppSettings()

        let changedNumber = await CleanupEngine.cleanup(
            raw: "meet me at 3 pm",
            settings: settings,
            context: nil,
            chat: { _ in "Meet me at 4 PM." }
        )
        XCTAssertFalse(changedNumber.usedAI)
        XCTAssertEqual(changedNumber.text, "Meet me at 3 pm")

        let droppedNumber = await CleanupEngine.cleanup(
            raw: "please send 25 copies",
            settings: settings,
            context: nil,
            chat: { _ in "Please send copies." }
        )
        XCTAssertFalse(droppedNumber.usedAI)
        XCTAssertEqual(droppedNumber.text, "Please send 25 copies")

        // Legitimate spoken-to-digit formatting is preserved.
        let validSpokenNumber = await CleanupEngine.cleanup(
            raw: "send twenty five dollars at 3 pm",
            settings: settings,
            context: nil,
            chat: { _ in "Send $25.00 at 3:00 PM." }
        )
        XCTAssertTrue(validSpokenNumber.usedAI)
        XCTAssertEqual(validSpokenNumber.text, "Send $25.00 at 3:00 PM.")
    }

    func testFallsBackWhenModelChangesOrInventsWeekdays() async {
        let settings = AppSettings()

        let changedDay = await CleanupEngine.cleanup(
            raw: "let's sync on Tuesday",
            settings: settings,
            context: nil,
            chat: { _ in "Let's sync on Wednesday." }
        )
        XCTAssertFalse(changedDay.usedAI)
        XCTAssertEqual(changedDay.text, "Let's sync on Tuesday")

        let inventedDay = await CleanupEngine.cleanup(
            raw: "let's sync tomorrow",
            settings: settings,
            context: nil,
            chat: { _ in "Let's sync on Monday." }
        )
        XCTAssertFalse(inventedDay.usedAI)
        XCTAssertEqual(inventedDay.text, "Let's sync tomorrow")

        // Self-corrected weekday in raw allows keeping the corrected weekday, but not inventing a third one.
        let validSelfCorrection = await CleanupEngine.cleanup(
            raw: "meet on Tuesday sorry Wednesday",
            settings: settings,
            context: nil,
            chat: { _ in "Meet on Wednesday." }
        )
        XCTAssertTrue(validSelfCorrection.usedAI)
        XCTAssertEqual(validSelfCorrection.text, "Meet on Wednesday.")

        let invalidSelfCorrection = await CleanupEngine.cleanup(
            raw: "meet on Tuesday sorry Wednesday",
            settings: settings,
            context: nil,
            chat: { _ in "Meet on Thursday." }
        )
        XCTAssertFalse(invalidSelfCorrection.usedAI)
        XCTAssertEqual(invalidSelfCorrection.text, "Meet on Wednesday")
    }

    func testFallsBackWhenModelHallucinatesOrAltersDictionaryTerms() async {
        var settings = AppSettings()
        settings.dictionary = [
            DictionaryEntry(spoken: "open flow", replacement: "OpenFlow"),
            DictionaryEntry(spoken: "kube", replacement: "Kubernetes")
        ]

        // Injecting "Kubernetes" when neither "kube" nor "Kubernetes" appeared in raw falls back.
        let hallucinatedTerm = await CleanupEngine.cleanup(
            raw: "deploy the container now",
            settings: settings,
            context: nil,
            chat: { _ in "Deploy the Kubernetes container now." }
        )
        XCTAssertFalse(hallucinatedTerm.usedAI)
        XCTAssertEqual(hallucinatedTerm.text, "Deploy the container now")

        // Rewriting "open flow" into an unrelated brand drops the supported dictionary term -> falls back.
        let alteredTerm = await CleanupEngine.cleanup(
            raw: "we shipped open flow today",
            settings: settings,
            context: nil,
            chat: { _ in "We shipped VoiceLink today." }
        )
        XCTAssertFalse(alteredTerm.usedAI)
        XCTAssertEqual(alteredTerm.text, "We shipped OpenFlow today")
    }
}
