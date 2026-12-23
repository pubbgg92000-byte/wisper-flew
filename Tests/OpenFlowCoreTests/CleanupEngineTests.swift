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

    func testFallsBackWhenModelChangesWeekdayNumberOrDictionaryTerm() async {
        var settings = AppSettings()
        settings.dictionary = [DictionaryEntry(spoken: "open flow", replacement: "OpenFlow")]

        let weekday = await CleanupEngine.cleanup(raw: "meet on Tuesday", settings: settings, context: nil, chat: { _ in
            "Meet on Wednesday."
        })
        XCTAssertFalse(weekday.usedAI)
        XCTAssertEqual(weekday.text, "Meet on Tuesday")
        XCTAssertTrue(weekday.fallbackReason?.contains("weekday") ?? false)

        let number = await CleanupEngine.cleanup(raw: "meet at 3", settings: settings, context: nil, chat: { _ in
            "Meet at 4."
        })
        XCTAssertFalse(number.usedAI)
        XCTAssertEqual(number.text, "Meet at 3")

        let inventedTerm = await CleanupEngine.cleanup(raw: "the build is done", settings: settings, context: nil, chat: { _ in
            "The OpenFlow build is done."
        })
        XCTAssertFalse(inventedTerm.usedAI)
        XCTAssertEqual(inventedTerm.text, "The build is done")

        let spokenNumber = await CleanupEngine.cleanup(raw: "meet at three", settings: settings, context: nil, chat: { _ in
            "Meet at 3."
        })
        XCTAssertTrue(spokenNumber.usedAI)
        XCTAssertEqual(spokenNumber.text, "Meet at 3.")

        let supportedTerm = await CleanupEngine.cleanup(raw: "the open flow build is done", settings: settings, context: nil, chat: { _ in
            "The OpenFlow build is done."
        })
        XCTAssertTrue(supportedTerm.usedAI)
        XCTAssertEqual(supportedTerm.text, "The OpenFlow build is done.")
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
}
