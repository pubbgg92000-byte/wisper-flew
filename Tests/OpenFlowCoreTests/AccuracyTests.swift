import XCTest
@testable import OpenFlowCore

final class WhisperPromptTests: XCTestCase {
    func testPromptStaysInsideTheTokenBudgetEvenWithHugeVocabulary() throws {
        let terms = (0..<400).map { "Term\($0)-abc\($0)" }
        let prompt = try XCTUnwrap(WhisperPromptBuilder.build(style: .code, terms: terms))
        XCTAssertLessThanOrEqual(WhisperPromptBuilder.estimateTokens(prompt), WhisperPromptBuilder.tokenBudget)
        XCTAssertLessThan(prompt.count, 700)
        XCTAssertTrue(prompt.contains("Term0-abc0"), "the most important (first) terms are kept")
        XCTAssertFalse(prompt.contains("Term399-abc399"))
    }

    func testUserTermsComeBeforeBuiltInTechnicalTerms() throws {
        let prompt = try XCTUnwrap(WhisperPromptBuilder.build(style: .code, terms: ["Keydemand", "Muse"]))
        let user = try XCTUnwrap(prompt.range(of: "Keydemand"))
        let builtIn = try XCTUnwrap(prompt.range(of: "kubectl"))
        XCTAssertLessThan(user.lowerBound, builtIn.lowerBound)
        XCTAssertTrue(prompt.contains("digits"), "code contexts ask for numbers as digits")
    }

    func testNeutralContextWithoutTermsSendsNoPrompt() {
        XCTAssertNil(WhisperPromptBuilder.build(style: .neutral, terms: []))
        XCTAssertNotNil(WhisperPromptBuilder.build(style: .neutral, terms: ["Keydemand"]))
        XCTAssertFalse(WhisperPromptBuilder.build(style: .casual, terms: [])!.contains("Glossary"))
    }

    func testTermsAreDeduplicatedAndCleaned() throws {
        let prompt = try XCTUnwrap(WhisperPromptBuilder.build(style: .formal, terms: ["Keydemand", "keydemand", "  ", "Line\nBreak"]))
        XCTAssertEqual(prompt.components(separatedBy: "Keydemand").count - 1, 1)
        XCTAssertFalse(prompt.contains("Line"))
    }

    func testSettingsFeedLearnedWordsIntoTheHint() {
        var settings = AppSettings()
        settings.dictionary = [DictionaryEntry(spoken: "key demand", replacement: "Keydemand")]
        settings.snippets = [Snippet(trigger: "my sign off", expansion: "Thanks")]
        settings.learnedWords = [
            LearnedWord(term: "Lambda", source: .frequency, status: .active),
            LearnedWord(term: "Warp", source: .correction, status: .pending),
            LearnedWord(term: "Pending AI", source: .ai, status: .suggested),
            LearnedWord(term: "Removed", source: .frequency, status: .blocked)
        ]
        let hint = settings.hintTerms
        XCTAssertEqual(hint.first, "Keydemand")
        XCTAssertTrue(hint.contains("Lambda"))
        XCTAssertTrue(hint.contains("Warp"), "pending corrections help the speech model right away")
        XCTAssertTrue(hint.contains("my sign off"))
        XCTAssertFalse(hint.contains("Pending AI"))
        XCTAssertFalse(hint.contains("Removed"))
        XCTAssertFalse(settings.spellingTerms.contains("Warp"), "pending words are not used for cleanup spellings")
    }
}

final class AudioPreparationTests: XCTestCase {
    private func tone(seconds: Double, amplitude: Double, hz: Double = 220) -> [Int16] {
        (0..<Int(seconds * 16_000)).map { Int16(sin(Double($0) / 16_000 * 2 * .pi * hz) * amplitude * 32767) }
    }

    func testSilenceIsSilent() {
        let analysis = AudioPreparer.analyze([Int16](repeating: 0, count: 32_000))
        XCTAssertTrue(analysis.isEffectivelySilent)
        XCTAssertEqual(analysis.speechSeconds, 0)
    }

    func testSteadyRoomNoiseIsNotSpeech() {
        var generator = SystemRandomNumberGenerator()
        let noise = (0..<48_000).map { _ in Int16.random(in: -120...120, using: &generator) }   // about -49 dBFS
        XCTAssertTrue(AudioPreparer.analyze(noise).isEffectivelySilent)
    }

    func testSpeechAfterQuietLeadInIsDetected() {
        var samples = [Int16](repeating: 0, count: 8_000)
        samples += tone(seconds: 1, amplitude: 0.3)
        samples += [Int16](repeating: 0, count: 8_000)
        let analysis = AudioPreparer.analyze(samples)
        XCTAssertFalse(analysis.isEffectivelySilent)
        XCTAssertEqual(analysis.speechSeconds, 1, accuracy: 0.1)
    }

    func testShortClickIsNotSpeech() {
        var samples = [Int16](repeating: 0, count: 16_000)
        for i in 8_000..<8_200 { samples[i] = 20_000 }   // 12 ms click
        XCTAssertTrue(AudioPreparer.analyze(samples).isEffectivelySilent)
    }

    func testPreparationPadsBothEndsAndDoesNotChangeLoudSpeech() {
        let speech = tone(seconds: 1, amplitude: 0.4)
        let prepared = AudioPreparer.prepare(speech)
        let lead = Int(AudioPreparer.leadPadding * 16_000)
        let trail = Int(AudioPreparer.trailPadding * 16_000)
        XCTAssertEqual(prepared.samples.count, speech.count + lead + trail)
        XCTAssertEqual(Array(prepared.samples[lead..<(lead + speech.count)]), speech)
        XCTAssertEqual(prepared.analysis.gain, 1)
        XCTAssertTrue(prepared.samples.prefix(lead).allSatisfy { $0 == 0 })
    }

    func testQuietSpeechIsAmplifiedWithoutClipping() {
        let quiet = tone(seconds: 1, amplitude: 0.02)
        let prepared = AudioPreparer.prepare(quiet)
        XCTAssertGreaterThan(prepared.analysis.gain, 2)
        XCTAssertLessThanOrEqual(prepared.analysis.gain, AudioPreparer.maxGain)
        let peak = prepared.samples.map { abs(Int($0)) }.max() ?? 0
        XCTAssertLessThanOrEqual(peak, 32_000)
        XCTAssertGreaterThan(peak, Int(0.02 * 32767 * 2))
    }
}

final class HallucinationFilterTests: XCTestCase {
    private let silent = AudioAnalysis(duration: 1.5, peak: 0.03, speechRMS: 0, speechSeconds: 0)
    private let speaking = AudioAnalysis(duration: 3, peak: 0.4, speechRMS: 0.1, speechSeconds: 2.2)
    private let brief = AudioAnalysis(duration: 1.2, peak: 0.4, speechRMS: 0.1, speechSeconds: 0.7)

    func testThankYouOnSilenceIsDropped() {
        let verdict = HallucinationFilter.evaluate(TranscriptionResult(text: " Thank you."), analysis: silent, prompt: nil)
        XCTAssertEqual(verdict, .discard(reason: "silent audio"))
    }

    func testKnownPhraseNeedsRealSpeechBehindIt() {
        let weak = AudioAnalysis(duration: 2, peak: 0.2, speechRMS: 0.05, speechSeconds: 0.2)
        XCTAssertEqual(HallucinationFilter.evaluate(TranscriptionResult(text: "Thanks for watching!"), analysis: weak, prompt: nil),
                       .discard(reason: "known silence phrase"))
        // The same words said out loud for real are kept.
        let real = TranscriptionResult(text: "Thank you.", segments: [TranscriptionSegment(text: "Thank you.", noSpeechProb: 0.02, avgLogprob: -0.2)])
        XCTAssertEqual(HallucinationFilter.evaluate(real, analysis: brief, prompt: nil), .keep(real))
    }

    func testTrailingThankYouAfterRealSpeechIsTrimmed() {
        let result = TranscriptionResult(text: "Deploy to EC2 now. Thank you.", segments: [
            TranscriptionSegment(text: "Deploy to EC2 now.", noSpeechProb: 0.01, avgLogprob: -0.1),
            TranscriptionSegment(text: " Thank you.", noSpeechProb: 0.6, avgLogprob: -1.2)
        ])
        guard case .keep(let kept) = HallucinationFilter.evaluate(result, analysis: speaking, prompt: nil) else { return XCTFail("kept") }
        XCTAssertEqual(kept.text, "Deploy to EC2 now.")
    }

    func testModelReportedNoSpeechIsDropped() {
        let result = TranscriptionResult(text: "Something invented", segments: [TranscriptionSegment(text: "Something invented", noSpeechProb: 0.9, avgLogprob: -1.3)])
        XCTAssertEqual(HallucinationFilter.evaluate(result, analysis: speaking, prompt: nil), .discard(reason: "model reports no speech"))
    }

    func testEchoOfTheVocabularyHintIsDropped() {
        let prompt = "Dictation. Glossary: Keydemand, Muse."
        XCTAssertEqual(HallucinationFilter.evaluate(TranscriptionResult(text: "Glossary."), analysis: AudioAnalysis(duration: 2, peak: 0.3, speechRMS: 0.1, speechSeconds: 0.2), prompt: prompt),
                       .discard(reason: "echoed the vocabulary hint"))
        // A single glossary word dictated with real speech behind it is fine.
        let lambda = TranscriptionResult(text: "Lambda")
        XCTAssertEqual(HallucinationFilter.evaluate(lambda, analysis: brief, prompt: prompt), .keep(lambda))
    }

    func testOrdinarySentenceIsKept() {
        let result = TranscriptionResult(text: "S3 bucket 207 and 208, deploy to EC2.", segments: [TranscriptionSegment(text: "S3 bucket 207 and 208, deploy to EC2.", noSpeechProb: 0, avgLogprob: -0.1, compressionRatio: 1.2)])
        XCTAssertEqual(HallucinationFilter.evaluate(result, analysis: speaking, prompt: "x"), .keep(result))
    }

    func testEmptyAndPunctuationOnlyAreDropped() {
        XCTAssertEqual(HallucinationFilter.evaluate(TranscriptionResult(text: " . "), analysis: speaking, prompt: nil), .discard(reason: "empty transcript"))
    }
}

final class TranscriptionClientTests: XCTestCase {
    let base = URL(string: "https://api.groq.com/openai/v1")!

    func testWhisperRequestsAskForVerboseJSONAndLanguage() throws {
        let request = OpenAICompatibleClient.makeTranscriptionRequest(
            baseURL: base, apiKey: "k", audio: Data([1]), model: "whisper-large-v3", language: "en", prompt: "Glossary: S3.", timeout: 30, boundary: "B")
        let body = String(decoding: try XCTUnwrap(request.httpBody), as: UTF8.self)
        XCTAssertTrue(body.contains("name=\"response_format\"\r\n\r\nverbose_json\r\n"))
        XCTAssertTrue(body.contains("name=\"language\"\r\n\r\nen\r\n"))
        XCTAssertTrue(body.contains("name=\"temperature\"\r\n\r\n0\r\n"))
        let openAI = OpenAICompatibleClient.makeTranscriptionRequest(
            baseURL: base, apiKey: "k", audio: Data([1]), model: "gpt-4o-transcribe", language: nil, prompt: nil, timeout: 30, boundary: "B")
        XCTAssertTrue(String(decoding: try XCTUnwrap(openAI.httpBody), as: UTF8.self).contains("name=\"response_format\"\r\n\r\njson\r\n"))
    }

    func testVerboseResponseIsParsedWithSegmentConfidence() throws {
        let json = #"{"text":" Hello S3.","segments":[{"text":" Hello S3.","no_speech_prob":0.01,"avg_logprob":-0.2,"compression_ratio":1.1}]}"#
        let result = try OpenAICompatibleClient.parseTranscription(Data(json.utf8))
        XCTAssertEqual(result.text, "Hello S3.")
        XCTAssertEqual(result.segments.first?.noSpeechProb, 0.01)
        let plain = try OpenAICompatibleClient.parseTranscription(Data(#"{"text":"Hi"}"#.utf8))
        XCTAssertEqual(plain, TranscriptionResult(text: "Hi"))
    }

    func testTruncatedChatReplyIsRejectedInsteadOfInserted() {
        let cut = Data(#"{"choices":[{"message":{"content":"we'll inc"},"finish_reason":"length"}]}"#.utf8)
        XCTAssertThrowsError(try OpenAICompatibleClient.parseChatContent(cut)) { XCTAssertEqual($0 as? ProviderError, .truncated) }
        let fine = Data(#"{"choices":[{"message":{"content":"Done."},"finish_reason":"stop"}]}"#.utf8)
        XCTAssertEqual(try OpenAICompatibleClient.parseChatContent(fine), "Done.")
    }

    func testOnlyTransientFailuresAreRetried() {
        XCTAssertTrue(OpenAICompatibleClient.isTransient(URLError(.timedOut)))
        XCTAssertTrue(OpenAICompatibleClient.isTransient(URLError(.networkConnectionLost)))
        XCTAssertTrue(OpenAICompatibleClient.isTransient(ProviderError.http(status: 503, message: "")))
        XCTAssertTrue(OpenAICompatibleClient.isTransient(ProviderError.http(status: 429, message: "")))
        XCTAssertFalse(OpenAICompatibleClient.isTransient(ProviderError.http(status: 401, message: "")))
        XCTAssertFalse(OpenAICompatibleClient.isTransient(ProviderError.http(status: 413, message: "")))
    }

    func testCleanupPromptProtectsNumbersAndIdentifiers() {
        let prompt = PromptBuilder.cleanupSystemPrompt(level: .full, style: .code, dictionaryTerms: [], languageName: "English")
        XCTAssertTrue(prompt.contains("never change, drop, split, merge"))
        XCTAssertTrue(prompt.contains("us-east-1"))
        XCTAssertTrue(prompt.contains("Write spoken numbers as digits"))
    }

    func testGroqDefaultsToTheAccurateModelButTurboStaysSelectable() {
        XCTAssertEqual(ProviderCatalog.defaultTranscriptionModel(for: .groq), "whisper-large-v3")
        XCTAssertTrue(ProviderCatalog.suggestedTranscriptionModels(for: .groq).contains("whisper-large-v3-turbo"))
        XCTAssertEqual(AppSettings().groqTranscriptionModel, "whisper-large-v3")
    }
}

final class AudioPreparationEdgeTests: XCTestCase {
    func testAShortClipThatIsAllSpeechIsStillSpeech() {
        // "Slot 3": 0.5 s of speech with no pause at all, so the clip's own noise floor is speech level.
        let word = (0..<8_000).map { Int16(sin(Double($0) / 16_000 * 2 * .pi * 180) * 0.25 * 32767) }
        let analysis = AudioPreparer.analyze(word)
        XCTAssertFalse(analysis.isEffectivelySilent)
        XCTAssertEqual(analysis.speechSeconds, 0.5, accuracy: 0.05)
    }
}
