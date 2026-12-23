import XCTest
@testable import OpenFlowCore

final class HotkeyStateMachineTests: XCTestCase {
    func testHoldToTalk() {
        var m = HotkeyStateMachine(mode: .smart)
        XCTAssertEqual(m.press(at: 0), .start)
        XCTAssertEqual(m.release(at: 1.2), .stop)
        XCTAssertFalse(m.isRecording)
    }

    func testDoubleTapLocksAndNextPressStops() {
        var m = HotkeyStateMachine(mode: .smart)
        XCTAssertEqual(m.press(at: 0), .start)
        XCTAssertEqual(m.release(at: 0.1), .scheduleTapCheck)
        XCTAssertEqual(m.press(at: 0.25), .lock)
        XCTAssertTrue(m.isLocked)
        XCTAssertEqual(m.release(at: 0.3), .none)
        XCTAssertEqual(m.tapWindowExpired(at: 0.46), .none, "Locked recording is not cancelled by the tap timer")
        XCTAssertEqual(m.otherKeyPressed(), .none, "Typing while hands-free does not cancel")
        XCTAssertEqual(m.press(at: 5), .stop)
        XCTAssertEqual(m.release(at: 5.1), .none)
        XCTAssertFalse(m.isRecording)
    }

    func testLoneQuickTapIsDiscarded() {
        var m = HotkeyStateMachine(mode: .smart)
        _ = m.press(at: 0)
        XCTAssertEqual(m.release(at: 0.1), .scheduleTapCheck)
        XCTAssertEqual(m.tapWindowExpired(at: 0.46), .cancel)
        XCTAssertFalse(m.isRecording)
    }

    func testSlowSecondTapStartsFresh() {
        var m = HotkeyStateMachine(mode: .smart)
        _ = m.press(at: 0); _ = m.release(at: 0.1)
        XCTAssertEqual(m.tapWindowExpired(at: 0.46), .cancel)
        XCTAssertEqual(m.press(at: 2), .start)
    }

    func testEscapeAndOtherKeys() {
        var m = HotkeyStateMachine(mode: .smart)
        _ = m.press(at: 0)
        XCTAssertEqual(m.otherKeyPressed(), .cancel, "Fn + another key is a keyboard shortcut, not dictation")
        _ = m.press(at: 1)
        XCTAssertEqual(m.escape(), .cancel)
        XCTAssertEqual(m.escape(), .none)
    }

    func testToggleAndPushToTalk() {
        var t = HotkeyStateMachine(mode: .toggle)
        XCTAssertEqual(t.press(at: 0), .start)
        XCTAssertEqual(t.release(at: 0.05), .none)
        XCTAssertEqual(t.press(at: 3), .stop)

        var p = HotkeyStateMachine(mode: .pushToTalk)
        XCTAssertEqual(p.press(at: 0), .start)
        XCTAssertEqual(p.release(at: 0.1), .stop, "Push to talk never locks")
    }

    func testExternalStartIsStoppedByPress() {
        var m = HotkeyStateMachine(mode: .smart)
        m.startedExternally()
        XCTAssertEqual(m.press(at: 0), .stop)
    }

    func testCommandModifier() {
        XCTAssertEqual(CommandModifier.extra(for: .fn, chord: .controlOption), .shift)
        XCTAssertEqual(CommandModifier.extra(for: .customShortcut, chord: .controlOption), .shift)
        XCTAssertEqual(CommandModifier.extra(for: .customShortcut, chord: .controlShift), .command)
        XCTAssertEqual(CommandModifier.extra(for: .customShortcut, chord: .commandShift), .control)
    }
}

final class ClipboardTransactionTests: XCTestCase {
    final class MockPasteboard: PasteboardAccess {
        var changeCount = 0
        var items: [PasteboardItemSnapshot] = []
        func snapshotItems() -> [PasteboardItemSnapshot] { items }
        func restoreItems(_ items: [PasteboardItemSnapshot]) -> Int { self.items = items; changeCount += 1; return changeCount }
        func writeText(_ text: String) -> Int { items = [.init(representations: ["public.utf8-plain-text": Data(text.utf8)])]; changeCount += 1; return changeCount }
        func readText() -> String? { items.first?.representations["public.utf8-plain-text"].map { String(decoding: $0, as: UTF8.self) } }
        func userCopies(_ text: String) { _ = writeText(text) }
    }

    func testRestoresPreviousClipboard() {
        let pb = MockPasteboard()
        let image = PasteboardItemSnapshot(representations: ["public.png": Data([1, 2, 3]), "public.utf8-plain-text": Data("caption".utf8)])
        pb.items = [image]
        let tx = ClipboardTransaction(pasteboard: pb)
        tx.begin(text: "dictated")
        XCTAssertEqual(pb.readText(), "dictated")
        XCTAssertTrue(tx.finish())
        XCTAssertEqual(pb.items, [image])
    }

    func testDoesNotClobberNewerCopy() {
        let pb = MockPasteboard()
        pb.items = [.init(representations: ["public.utf8-plain-text": Data("old".utf8)])]
        let tx = ClipboardTransaction(pasteboard: pb)
        tx.begin(text: "dictated")
        pb.userCopies("newer")
        XCTAssertFalse(tx.finish())
        XCTAssertEqual(pb.readText(), "newer")
    }

    func testShouldRestoreWhenUserCopiesDuringWait() {
        XCTAssertTrue(ClipboardTransaction.shouldRestore(ourChangeCount: 4, currentChangeCount: 4))
        XCTAssertFalse(ClipboardTransaction.shouldRestore(ourChangeCount: 4, currentChangeCount: 5), "A newer copy must win")
    }

    func testEmptyClipboardRestoresToEmpty() {
        let pb = MockPasteboard()
        let tx = ClipboardTransaction(pasteboard: pb)
        tx.begin(text: "dictated")
        XCTAssertTrue(tx.finish())
        XCTAssertTrue(pb.items.isEmpty)
        XCTAssertFalse(ClipboardTransaction.shouldRestore(ourChangeCount: nil, currentChangeCount: 0))
    }
}

final class ProviderClientTests: XCTestCase {
    let base = URL(string: "https://api.groq.com/openai/v1")!

    func testTranscriptionRequest() throws {
        let request = OpenAICompatibleClient.makeTranscriptionRequest(
            baseURL: base, apiKey: "gsk_secret", audio: Data([0, 1, 2]), model: "whisper-large-v3-turbo",
            language: "en", prompt: "Vocabulary: OpenFlow.", timeout: 30, boundary: "B")
        XCTAssertEqual(request.url?.absoluteString, "https://api.groq.com/openai/v1/audio/transcriptions")
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer gsk_secret")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "multipart/form-data; boundary=B")
        let body = String(decoding: try XCTUnwrap(request.httpBody), as: UTF8.self)
        XCTAssertTrue(body.contains("name=\"model\"\r\n\r\nwhisper-large-v3-turbo\r\n"))
        XCTAssertTrue(body.contains("name=\"language\"\r\n\r\nen\r\n"))
        XCTAssertTrue(body.contains("name=\"prompt\"\r\n\r\nVocabulary: OpenFlow.\r\n"))
        XCTAssertTrue(body.contains("filename=\"audio.wav\""))
        XCTAssertTrue(body.hasSuffix("--B--\r\n"))
        XCTAssertFalse(body.contains("gsk_secret"))
    }

    func testChatRequestBody() throws {
        let messages = [ChatMessage(role: "system", content: "s"), ChatMessage(role: "user", content: "u")]
        let groq = try OpenAICompatibleClient.makeChatRequest(baseURL: base, apiKey: "k", model: "openai/gpt-oss-120b", messages: messages, timeout: 10)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(groq.httpBody)) as? [String: Any])
        XCTAssertEqual(groq.url?.lastPathComponent, "completions")
        XCTAssertEqual(json["model"] as? String, "openai/gpt-oss-120b")
        XCTAssertEqual(json["reasoning_effort"] as? String, "low")
        XCTAssertEqual((json["messages"] as? [[String: String]])?.last?["content"], "u")
        XCTAssertNotNil(json["temperature"])

        let gpt5 = try OpenAICompatibleClient.makeChatRequest(baseURL: base, apiKey: "k", model: "gpt-5-mini", messages: messages, timeout: 10)
        let json5 = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(gpt5.httpBody)) as? [String: Any])
        XCTAssertNil(json5["temperature"])
        XCTAssertNil(json5["reasoning_effort"])
    }

    func testParsing() throws {
        let ok = Data(#"{"choices":[{"message":{"role":"assistant","content":"Hello."}}]}"#.utf8)
        XCTAssertEqual(try OpenAICompatibleClient.parseChatContent(ok), "Hello.")
        let empty = Data(#"{"choices":[{"message":{"role":"assistant","content":""}}]}"#.utf8)
        XCTAssertThrowsError(try OpenAICompatibleClient.parseChatContent(empty))
        XCTAssertEqual(OpenAICompatibleClient.parseErrorMessage(Data(#"{"error":{"message":"Invalid API Key"}}"#.utf8)), "Invalid API Key")
        XCTAssertTrue(ProviderError.http(status: 401, message: "x").localizedDescription.contains("rejected"))
    }

    func testInsertionResultAfterAttempt() {
        XCTAssertEqual(InsertionResult.afterAttempt(accessibilitySucceeded: true, pastePosted: false, copyMessage: "x"), .pasted)
        XCTAssertEqual(InsertionResult.afterAttempt(accessibilitySucceeded: false, pastePosted: true, copyMessage: "x"), .pasted)
        XCTAssertEqual(InsertionResult.afterAttempt(accessibilitySucceeded: false, pastePosted: false, copyMessage: "Copied"), .copiedOnly("Copied"))
    }

    func testWAVHeader() {
        let wav = WAVEncoder.encode(samples: [0, 1000, -1000, 32767], sampleRate: 16_000)
        XCTAssertEqual(wav.count, 44 + 8)
        XCTAssertEqual(String(decoding: wav.prefix(4), as: UTF8.self), "RIFF")
        XCTAssertEqual(String(decoding: wav[8..<12], as: UTF8.self), "WAVE")
        let rate = wav[24..<28].enumerated().reduce(0) { $0 | (Int($1.element) << (8 * $1.offset)) }
        XCTAssertEqual(rate, 16_000)
        XCTAssertEqual(WAVEncoder.duration(sampleCount: 32_000, sampleRate: 16_000), 2)
    }
}

final class AudioAndHistoryTests: XCTestCase {
    func testInt16BuffersAreNotTreatedAsSilence() {
        let samples: [Int16] = [0, 4000, -8000, 12000]
        let metrics = AudioLevelMeter.metrics(int16: samples)
        XCTAssertGreaterThan(metrics.peak, 0.2)
        XCTAssertGreaterThan(metrics.level, 0)
        XCTAssertEqual(AudioCaptureLimits.maxDuration, 20 * 60)
    }

    func testFloatAndInt32MetersAgreeOnAmplitude() {
        let floats: [Float] = [0, 0.5, -0.25]
        let int32: [Int32] = [0, Int32(Int32.max / 2), -(Int32.max / 4)]
        let floatMetrics = AudioLevelMeter.metrics(floats: floats)
        let intMetrics = AudioLevelMeter.metrics(int32: int32)
        XCTAssertEqual(floatMetrics.peak, 0.5, accuracy: 0.01)
        XCTAssertEqual(intMetrics.peak, 0.5, accuracy: 0.01)
        XCTAssertEqual(AudioLevelMeter.metrics(floats: []).peak, 0)
    }

    func testOverlayClockFreezesElapsed() {
        let start = Date(timeIntervalSince1970: 100)
        XCTAssertEqual(OverlayClock.format(65), "1:05")
        XCTAssertEqual(OverlayClock.displayedElapsed(startedAt: start, frozen: 12, now: start.addingTimeInterval(40)), 12)
        XCTAssertEqual(OverlayClock.displayedElapsed(startedAt: start, frozen: nil, now: start.addingTimeInterval(8)), 8)
    }

    func testHistoryStorePersistsLimitAndTrim() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("openflow-history-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let store = HistoryStore(fileURL: url, limit: 2)
        try await store.append(.init(rawText: "one", cleanedText: "one"))
        try await store.append(.init(rawText: "two", cleanedText: "two"))
        try await store.append(.init(rawText: "three", cleanedText: "three"))
        var loaded = await store.load()
        XCTAssertEqual(loaded.map(\.rawText), ["three", "two"])
        await store.setLimit(1)
        try await store.trimToLimit()
        loaded = await store.load()
        XCTAssertEqual(loaded.map(\.rawText), ["three"])
        let limit = await store.currentLimit()
        XCTAssertEqual(limit, 1)
        await store.setLimit(0)
        try await store.append(.init(rawText: "four", cleanedText: "four"))
        loaded = await store.load()
        XCTAssertEqual(loaded.map(\.rawText), ["three"])
    }

    func testClearingHistoryExtrasRemovesLastTranscript() {
        let suite = "openflow-tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("hello", forKey: SessionDefaults.lastTranscriptKey)
        SessionDefaults.clearLastTranscript(defaults)
        XCTAssertNil(defaults.string(forKey: SessionDefaults.lastTranscriptKey))
    }

    func testFailedTakeStoreKeepsOneWavAndDeletes() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("openflow-failed-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = FailedTakeStore(directory: directory)
        try await store.save(Data([1, 2, 3]))
        let firstExists = await store.exists()
        let first = await store.load()
        XCTAssertTrue(firstExists)
        XCTAssertEqual(first, Data([1, 2, 3]))
        try await store.save(Data([9, 9]))
        let second = await store.load()
        XCTAssertEqual(second, Data([9, 9]))
        await store.delete()
        let afterDelete = await store.exists()
        let loadedAfterDelete = await store.load()
        XCTAssertFalse(afterDelete)
        XCTAssertNil(loadedAfterDelete)
    }

    func testMeaningGuardAllowsSupportedFacts() {
        let dictionary = [DictionaryEntry(spoken: "open flow", replacement: "OpenFlow")]
        XCTAssertTrue(MeaningGuard.preservesFacts("Meet on Tuesday at 3.", raw: "meet on Tuesday at 3", dictionary: dictionary))
        XCTAssertTrue(MeaningGuard.preservesFacts("Meet at 3.", raw: "meet at three", dictionary: []))
        XCTAssertFalse(MeaningGuard.preservesFacts("Meet on Wednesday.", raw: "meet on Tuesday", dictionary: []))
        XCTAssertNotNil(MeaningGuard.unsupportedReason("The OpenFlow build.", raw: "the build", dictionary: dictionary))
    }

    func testLearnerUsesExplicitRawSideOnlyInAPI() {
        let fromRaw = CorrectionLearner.corrections(heard: "um open flow please", corrected: "OpenFlow please")
        XCTAssertFalse(fromRaw.isEmpty)
        let fromCleaned = CorrectionLearner.corrections(heard: "OpenFlow please", corrected: "OpenFlow please")
        XCTAssertTrue(fromCleaned.isEmpty, "Training must not invent rows from an already-cleaned transcript")
    }
}
