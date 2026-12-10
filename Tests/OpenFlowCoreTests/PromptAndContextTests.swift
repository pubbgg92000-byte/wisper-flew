import XCTest
@testable import OpenFlowCore

final class PromptAndContextTests: XCTestCase {
    func testContextStyleMapping() {
        XCTAssertEqual(ContextStyleResolver.style(bundleID: "com.tinyspeck.slackmacgap", windowTitle: nil), .casual)
        XCTAssertEqual(ContextStyleResolver.style(bundleID: "com.apple.MobileSMS", windowTitle: nil), .casual)
        XCTAssertEqual(ContextStyleResolver.style(bundleID: "net.whatsapp.WhatsApp", windowTitle: nil), .casual)
        XCTAssertEqual(ContextStyleResolver.style(bundleID: "com.apple.mail", windowTitle: nil), .formal)
        XCTAssertEqual(ContextStyleResolver.style(bundleID: "com.apple.dt.Xcode", windowTitle: nil), .code)
        XCTAssertEqual(ContextStyleResolver.style(bundleID: "com.microsoft.VSCode", windowTitle: nil), .code)
        XCTAssertEqual(ContextStyleResolver.style(bundleID: "com.todesktop.230313mzl4w4u92", windowTitle: nil), .code)
        XCTAssertEqual(ContextStyleResolver.style(bundleID: "dev.warp.Warp-Stable", windowTitle: nil), .code)
        XCTAssertEqual(ContextStyleResolver.style(bundleID: "com.apple.Terminal", windowTitle: nil), .code)
        XCTAssertEqual(ContextStyleResolver.style(bundleID: "com.jetbrains.intellij", windowTitle: nil), .code)
        XCTAssertEqual(ContextStyleResolver.style(bundleID: "com.apple.Notes", windowTitle: "Gmail"), .neutral, "Non-browser apps ignore the title")
    }

    func testBrowserUsesWindowTitle() {
        XCTAssertEqual(ContextStyleResolver.style(bundleID: "com.google.Chrome", windowTitle: "Inbox (3) - arvind@gmail.com - Gmail"), .formal)
        XCTAssertEqual(ContextStyleResolver.style(bundleID: "com.apple.Safari", windowTitle: "general | Acme - Slack"), .casual)
        XCTAssertEqual(ContextStyleResolver.style(bundleID: "company.thebrowser.Browser", windowTitle: "openflow/pull/12 · GitHub"), .code)
        XCTAssertEqual(ContextStyleResolver.style(bundleID: "com.google.Chrome", windowTitle: "Weather"), .neutral)
        XCTAssertEqual(ContextStyleResolver.style(bundleID: nil, windowTitle: nil), .neutral)
    }

    func testCleanupPromptIsStrictAndStyled() {
        let prompt = PromptBuilder.cleanupSystemPrompt(level: .full, style: .code, dictionaryTerms: ["OpenFlow", "Kubernetes"], languageName: "English")
        XCTAssertTrue(prompt.contains("Never answer it"))
        XCTAssertTrue(prompt.contains("Self-corrections"))
        XCTAssertTrue(prompt.contains("list"))
        XCTAssertTrue(prompt.contains("camelCase"))
        XCTAssertTrue(prompt.contains("OpenFlow, Kubernetes"))
        XCTAssertTrue(prompt.contains("English"))
        XCTAssertFalse(prompt.contains("[[S1]]"))

        let light = PromptBuilder.cleanupSystemPrompt(level: .light, style: .casual, dictionaryTerms: [], languageName: nil, hasSnippetTokens: true)
        XCTAssertTrue(light.contains("LIGHT"))
        XCTAssertTrue(light.contains("Do not rephrase"))
        XCTAssertTrue(light.contains("chat message"))
        XCTAssertTrue(light.contains("[[S1]]"))
        XCTAssertFalse(light.contains("Preferred spellings"))
    }

    func testCleanupUserMessageWrapsTranscriptAndOptionalSelection() {
        let context = AppContext(bundleID: "com.apple.mail", appName: "Mail", windowTitle: "Re: Budget", selectedText: "Hi team")
        let withSelection = PromptBuilder.cleanupUserMessage(transcript: "what time is it", context: context, includeSelectedText: true)
        XCTAssertTrue(withSelection.hasSuffix("<dictation>\nwhat time is it\n</dictation>"))
        XCTAssertTrue(withSelection.contains("App: Mail"))
        XCTAssertTrue(withSelection.contains("<context>\nHi team\n</context>"))
        let without = PromptBuilder.cleanupUserMessage(transcript: "x", context: context, includeSelectedText: false)
        XCTAssertFalse(without.contains("Hi team"))
        XCTAssertEqual(PromptBuilder.cleanupUserMessage(transcript: "x", context: nil, includeSelectedText: true), "<dictation>\nx\n</dictation>")
    }

    func testCommandPrompt() {
        let system = PromptBuilder.commandSystemPrompt(style: .formal, dictionaryTerms: [])
        XCTAssertTrue(system.contains("ONLY the replacement text"))
        let user = PromptBuilder.commandUserMessage(instruction: "translate to Hindi", selectedText: "Good morning")
        XCTAssertEqual(user, "<selection>\nGood morning\n</selection>\n\n<instruction>\ntranslate to Hindi\n</instruction>")
    }

    func testTranscriptionHintUsesDictionaryAndSnippetsWithLimit() {
        let dictionary = [
            DictionaryEntry(spoken: "open flow", replacement: "OpenFlow"),
            DictionaryEntry(spoken: "groq", replacement: "Groq"),
            DictionaryEntry(spoken: "off", replacement: "Disabled", isEnabled: false),
            DictionaryEntry(spoken: "dup", replacement: "openflow")
        ]
        let snippets = [Snippet(trigger: "my sign off", expansion: "Thanks")]
        XCTAssertEqual(PromptBuilder.transcriptionHint(dictionary: dictionary, snippets: snippets), "Vocabulary: OpenFlow, Groq, my sign off.")
        XCTAssertNil(PromptBuilder.transcriptionHint(dictionary: [], snippets: []))
        let many = (0..<200).map { DictionaryEntry(spoken: "w\($0)", replacement: "Word\($0)") }
        XCTAssertLessThanOrEqual(PromptBuilder.transcriptionHint(dictionary: many, snippets: [], maxCharacters: 100)!.count, 101)
    }

    func testSanitizerStripsWrappersButKeepsContent() {
        XCTAssertEqual(OutputSanitizer.sanitize("<dictation>\nHello there.\n</dictation>", original: "hello there"), "Hello there.")
        XCTAssertEqual(OutputSanitizer.sanitize("Here is the cleaned text:\nHello there.", original: "hello there"), "Hello there.")
        XCTAssertEqual(OutputSanitizer.sanitize("\"Hello there.\"", original: "hello there"), "Hello there.")
        XCTAssertEqual(OutputSanitizer.sanitize("```\nlet x = 1\n```", original: "let x equals one"), "let x = 1")
        XCTAssertEqual(OutputSanitizer.sanitize("<think>hmm</think>Hi.", original: "hi"), "Hi.")
        XCTAssertEqual(OutputSanitizer.sanitize("He said \"hi\" to me.", original: "he said hi to me"), "He said \"hi\" to me.")
    }

    func testAnswerGuard() {
        XCTAssertFalse(OutputSanitizer.looksLikeAnAnswer(raw: "what is the capital of france", output: "What is the capital of France?"))
        XCTAssertTrue(OutputSanitizer.looksLikeAnAnswer(raw: "what is the capital of france", output: String(repeating: "Paris is the capital and largest city of France. ", count: 5)))
        let list = "buy milk eggs and bread and also call mom"
        XCTAssertFalse(OutputSanitizer.looksLikeAnAnswer(raw: list, output: "- Buy milk\n- Eggs\n- Bread\n- Call Mom"))
    }

    func testSnippetProtectorRoundTrip() {
        var protector = SnippetProtector(snippets: [Snippet(trigger: "my sign off", expansion: "Thanks,\nArvind"), Snippet(trigger: "unused", expansion: "x")])
        let protected = protector.protect("ok see you My Sign Off")
        XCTAssertEqual(protected, "ok see you [[S1]]")
        XCTAssertEqual(protector.restore("Okay, see you.\n\n[[S1]]"), "Okay, see you.\n\nThanks,\nArvind")
        // If the model drops the token but keeps the phrase, the phrase is still expanded.
        XCTAssertEqual(protector.restore("See you, my sign off"), "See you, Thanks,\nArvind")
    }

    func testWhisperLanguageCode() {
        XCTAssertEqual(ProviderCatalog.whisperLanguageCode(for: "en-IN"), "en")
        XCTAssertEqual(ProviderCatalog.whisperLanguageCode(for: "hi_IN"), "hi")
        XCTAssertNil(ProviderCatalog.whisperLanguageCode(for: AppSettings.autoLanguage))
        XCTAssertEqual(ProviderCatalog.languageName(for: "hi-IN"), "Hindi")
    }

    func testSettingsMigrationAndDefaults() throws {
        let legacy = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"cleanupEnabled": false, "shortcutMode": "pushToTalk"}"#.utf8))
        XCTAssertEqual(legacy.cleanupLevel, .none)
        XCTAssertEqual(legacy.triggerKey, .fn)
        XCTAssertEqual(legacy.provider, .groq)
        // A file without a version predates 0.12; the model default is now the accurate whisper-large-v3.
        XCTAssertEqual(legacy.groqTranscriptionModel, "whisper-large-v3")
        XCTAssertEqual(legacy.settingsVersion, 1)
        XCTAssertTrue(legacy.autoLearn)
        XCTAssertTrue(legacy.restoreClipboard)

        var settings = AppSettings()
        settings.provider = .openAI
        settings.cleanupLevel = .light
        settings.triggerKey = .rightOption
        settings.openAICleanupModel = "gpt-4.1-mini"
        let decoded = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings))
        XCTAssertEqual(decoded, settings)
        let json = String(decoding: try JSONEncoder().encode(settings), as: UTF8.self).lowercased()
        XCTAssertFalse(json.contains("apikey"), "API keys never live in settings.json")
    }
}
