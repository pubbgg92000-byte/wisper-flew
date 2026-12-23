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

final class ClipboardAndInsertionTests: XCTestCase {
    final class MockPasteboard: PasteboardAccess {
        var changeCount = 0
        var transient = false
        var items: [PasteboardItemSnapshot] = []
        func setTransient(_ transient: Bool) { self.transient = transient }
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

    func testEmptyClipboardRestoresToEmpty() {
        let pb = MockPasteboard()
        let tx = ClipboardTransaction(pasteboard: pb)
        tx.begin(text: "dictated")
        XCTAssertTrue(tx.finish())
        XCTAssertTrue(pb.items.isEmpty)
        XCTAssertFalse(ClipboardTransaction.shouldRestore(ourChangeCount: nil, currentChangeCount: 0))
    }

    // MARK: - Items 1 & 2: Honest outcome, AX preserves clipboard, finish() never writes transcript back

    func testAccessibilityInsertSuccessDoesNotTouchClipboard() async {
        let pb = MockPasteboard()
        _ = pb.writeText("user's original clipboard")
        let initialChangeCount = pb.changeCount
        var pastePosted = false

        let outcome = await InsertionCoordinator.insert(
            "dictated text",
            autoPaste: true,
            restoreClipboard: true,
            restoreDelay: 0.8,
            pasteboard: pb,
            canUseAccessibility: { true },
            canPostEvents: { true },
            prepareTargetApp: { true },
            isSecureField: { false },
            tryAccessibilityInsert: { _ in .inserted },
            postPasteShortcut: { pastePosted = true; return true },
            scheduleRestore: { _, _ in XCTFail("No restore timer needed for AX insert") }
        )

        XCTAssertEqual(outcome, .pasted)
        XCTAssertFalse(pastePosted)
        XCTAssertEqual(pb.changeCount, initialChangeCount)
        XCTAssertEqual(pb.readText(), "user's original clipboard")
    }

    func testPasteFallbackRestoresClipboardWithoutRewritingTranscriptAndRespectsNewerUserCopy() async {
        let pb = MockPasteboard()
        _ = pb.writeText("before dictation")
        var restoreCallback: (() -> Void)?

        let outcome = await InsertionCoordinator.insert(
            "dictated text",
            autoPaste: true,
            restoreClipboard: true,
            restoreDelay: 0.8,
            pasteboard: pb,
            canUseAccessibility: { true },
            canPostEvents: { true },
            prepareTargetApp: { true },
            isSecureField: { false },
            tryAccessibilityInsert: { _ in .unsupported },
            postPasteShortcut: { true },
            scheduleRestore: { _, block in restoreCallback = block }
        )

        XCTAssertEqual(outcome, .pasted)
        XCTAssertEqual(pb.readText(), "dictated text")
        restoreCallback?()
        // Previous clipboard restored; transcript is NOT written back afterwards.
        XCTAssertEqual(pb.readText(), "before dictation")

        // Now verify user copying during the restore wait wins.
        var secondRestore: (() -> Void)?
        let secondOutcome = await InsertionCoordinator.insert(
            "second dictation",
            autoPaste: true,
            restoreClipboard: true,
            restoreDelay: 0.8,
            pasteboard: pb,
            canUseAccessibility: { false },
            canPostEvents: { true },
            prepareTargetApp: { true },
            isSecureField: { false },
            tryAccessibilityInsert: { _ in .unsupported },
            postPasteShortcut: { true },
            scheduleRestore: { _, block in secondRestore = block }
        )
        XCTAssertEqual(secondOutcome, .pasted)
        pb.userCopies("copied during wait")
        secondRestore?()
        XCTAssertEqual(pb.readText(), "copied during wait")
    }

    func testUnpostablePasteReportsCopiedOnlyNotPasted() async {
        let pb = MockPasteboard()
        _ = pb.writeText("prior")

        // Case A: AX insert unsupported and canPostEvents is false.
        let noPostPerm = await InsertionCoordinator.insert(
            "hello",
            autoPaste: true,
            restoreClipboard: true,
            restoreDelay: 0.8,
            pasteboard: pb,
            canUseAccessibility: { true },
            canPostEvents: { false },
            prepareTargetApp: { true },
            isSecureField: { false },
            tryAccessibilityInsert: { _ in .unsupported },
            postPasteShortcut: { XCTFail("Cannot post"); return false },
            scheduleRestore: { _, _ in }
        )
        if case .copiedOnly = noPostPerm {} else {
            XCTFail("Expected .copiedOnly, got \(noPostPerm)")
        }
        XCTAssertEqual(pb.readText(), "hello")

        // Case B: CGEvent posting itself fails.
        let postFailed = await InsertionCoordinator.insert(
            "world",
            autoPaste: true,
            restoreClipboard: true,
            restoreDelay: 0.8,
            pasteboard: pb,
            canUseAccessibility: { false },
            canPostEvents: { true },
            prepareTargetApp: { true },
            isSecureField: { false },
            tryAccessibilityInsert: { _ in .unsupported },
            postPasteShortcut: { false },
            scheduleRestore: { _, _ in XCTFail("Should not schedule restore when paste failed") }
        )
        if case .copiedOnly = postFailed {} else {
            XCTFail("Expected .copiedOnly, got \(postFailed)")
        }
        XCTAssertEqual(pb.readText(), "world")
    }

    // MARK: - Item 3: Refuse secure fields for Command-C, Accessibility insert, and Command-V

    func testSecureFieldRefusesInsertionAndCommandCopy() async {
        let pb = MockPasteboard()
        var axCalled = false
        var pastePosted = false

        let outcome = await InsertionCoordinator.insert(
            "top secret",
            autoPaste: true,
            restoreClipboard: true,
            restoreDelay: 0.8,
            pasteboard: pb,
            canUseAccessibility: { true },
            canPostEvents: { true },
            prepareTargetApp: { true },
            isSecureField: { true },
            tryAccessibilityInsert: { _ in axCalled = true; return .inserted },
            postPasteShortcut: { pastePosted = true; return true },
            scheduleRestore: { _, _ in }
        )
        if case .copiedOnly(let reason) = outcome {
            XCTAssertTrue(reason.localizedCaseInsensitiveContains("secure") || reason.localizedCaseInsensitiveContains("password"))
        } else {
            XCTFail("Expected secure field refusal (.copiedOnly), got \(outcome)")
        }
        XCTAssertFalse(axCalled)
        XCTAssertFalse(pastePosted)
        XCTAssertEqual(pb.readText(), "top secret")

        // Command-C selection read must also refuse secure fields without posting ⌘C.
        var copyPosted = false
        let copied = await InsertionCoordinator.copySelection(
            pasteboard: pb,
            canPostEvents: { true },
            isSecureField: { true },
            postCopyShortcut: { copyPosted = true; return true },
            pollStep: {}
        )
        XCTAssertNil(copied)
        XCTAssertFalse(copyPosted)
    }

    // MARK: - Item 4: Cancelled dictation generation must not insert

    func testCancelledGenerationNeverInsertsOrModifiesClipboard() async {
        var tracker = DictationGenerationTracker()
        let gen1 = tracker.begin()
        XCTAssertTrue(tracker.isActive(gen1))

        let pb = MockPasteboard()
        _ = pb.writeText("keep me")
        let initialCount = pb.changeCount
        var attemptedInsert = false

        let outcome = await InsertionCoordinator.insert(
            "should never appear",
            autoPaste: true,
            restoreClipboard: true,
            restoreDelay: 0.8,
            pasteboard: pb,
            isCancelled: { !tracker.isActive(gen1) },
            canUseAccessibility: { true },
            canPostEvents: { true },
            prepareTargetApp: {
                // User presses Esc while target app is activating.
                tracker.cancelCurrent()
                return true
            },
            isSecureField: { false },
            tryAccessibilityInsert: { _ in attemptedInsert = true; return .inserted },
            postPasteShortcut: { attemptedInsert = true; return true },
            scheduleRestore: { _, _ in }
        )

        XCTAssertEqual(outcome, .cancelled)
        XCTAssertFalse(attemptedInsert)
        XCTAssertEqual(pb.changeCount, initialCount)
        XCTAssertEqual(pb.readText(), "keep me")

        // Starting a newer generation also invalidates an older generation ID.
        let gen2 = tracker.begin()
        let gen3 = tracker.begin()
        XCTAssertFalse(tracker.isActive(gen2))
        XCTAssertTrue(tracker.isActive(gen3))
    }
}

final class AudioAndStorageTests: XCTestCase {
    // MARK: - Item 5: 20-minute cap stops cleanly and suppresses post-cap waveform

    func testTwentyMinuteDefaultCapAndSampleAccumulatorClamping() {
        XCTAssertEqual(SampleAccumulator.defaultMaxDuration, 20 * 60)

        var acc = SampleAccumulator(sampleRate: 10, maxDuration: 1.0) // maxSamples = 10
        XCTAssertEqual(acc.maxSamples, 10)

        let loud = AudioLevelReading(peak: 0.5, normalizedLevel: 0.7)
        XCTAssertTrue(acc.recordReading(loud))
        XCTAssertFalse(acc.append([100, 200, 300, 400, 500, 600]))
        XCTAssertEqual(acc.samples.count, 6)
        XCTAssertFalse(acc.didReachCap)

        // Crossing the cap clamps to 10 samples and signals cap reached exactly once.
        XCTAssertTrue(acc.append([700, 800, 900, 1000, 1100, 1200]))
        XCTAssertEqual(acc.samples, [100, 200, 300, 400, 500, 600, 700, 800, 900, 1000])
        XCTAssertTrue(acc.didReachCap)

        // Further samples and waveform readings are suppressed once capped.
        XCTAssertFalse(acc.recordReading(loud))
        XCTAssertFalse(acc.append([1300, 1400]))
        XCTAssertEqual(acc.samples.count, 10)
    }

    // MARK: - Item 6: Single WAV failed-audio store lifecycle

    func testFailedAudioStoreKeepsSingleWAVAndDeletesCleanly() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("openflow-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = FailedAudioStore(appSupportURL: tempDir)
        XCTAssertFalse(store.hasAudio)

        // Empty / header-only WAV is rejected.
        let emptyWAV = WAVEncoder.encode(samples: [], sampleRate: 16_000)
        XCTAssertFalse(store.save(wav: emptyWAV))
        XCTAssertFalse(store.hasAudio)

        // First failed take is persisted.
        let firstWAV = WAVEncoder.encode(samples: [1000, -1000, 2000], sampleRate: 16_000)
        XCTAssertTrue(store.save(wav: firstWAV))
        XCTAssertTrue(store.hasAudio)
        XCTAssertEqual(store.load(), firstWAV)

        // Newer failed take overwrites the single file (no multi-WAV accumulation).
        let secondWAV = WAVEncoder.encode(samples: [4000, -4000, 8000, -8000], sampleRate: 16_000)
        XCTAssertTrue(store.save(wav: secondWAV))
        let files = try FileManager.default.contentsOfDirectory(atPath: tempDir.path)
        XCTAssertEqual(files.count, 1)
        XCTAssertEqual(store.load(), secondWAV)

        // Cleared after success, cancel, or newer take.
        store.clear()
        XCTAssertFalse(store.hasAudio)
        XCTAssertNil(store.load())
    }

    // MARK: - Item 7: Non-float PCM peak & level meter

    func testInt16AndInt32LevelMeterHandlesNonFloatBuffersAndExtremes() {
        let int16Samples: [Int16] = [0, 8_192, -8_192, Int16.min, Int16.max]
        let r16 = int16Samples.withUnsafeBufferPointer { AudioLevelMeter.measureInt16($0) }
        XCTAssertNotNil(r16)
        XCTAssertEqual(r16!.peak, 1.0, accuracy: 0.001)
        XCTAssertGreaterThan(r16!.normalizedLevel, 0.5)

        // Moderate speech level in Int16 is well above silencePeak (0.012).
        let speech16 = Array(repeating: Int16(2_000), count: 256)
        let speechReading16 = speech16.withUnsafeBufferPointer { AudioLevelMeter.measureInt16($0) }
        XCTAssertGreaterThan(speechReading16?.peak ?? 0, 0.05)
        XCTAssertGreaterThan(speechReading16?.normalizedLevel ?? 0, 0.1)

        // Int32 buffer (including Int32.min without overflow).
        let int32Samples: [Int32] = [0, 200_000_000, -200_000_000, Int32.min]
        let r32 = int32Samples.withUnsafeBufferPointer { AudioLevelMeter.measureInt32($0) }
        XCTAssertNotNil(r32)
        XCTAssertEqual(r32!.peak, 1.0, accuracy: 0.001)
        XCTAssertGreaterThan(r32!.normalizedLevel, 0.4)
    }

    // MARK: - Item 8: Persist historyLimit to disk & clear lastTranscript on clearHistory

    func testHistoryStorePersistsLimitToFileAndClearsLastTranscript() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("openflow-hist-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let historyURL = tempDir.appendingPathComponent("history.json")
        let suiteName = "dev.openflow.tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = HistoryStore(fileURL: historyURL, limit: 5, defaults: defaults)
        for i in 1...5 {
            try await store.append(TranscriptEntry(rawText: "raw \(i)", cleanedText: "clean \(i)"))
        }
        defaults.set("clean 5", forKey: HistoryStore.lastTranscriptKey)

        // Lowering historyLimit truncates the persisted file on disk, not just in memory.
        try await store.setLimit(2)
        let verifier = HistoryStore(fileURL: historyURL, limit: 500, defaults: defaults)
        let onDisk = await verifier.load()
        XCTAssertEqual(onDisk.map(\.cleanedText), ["clean 5", "clean 4"])

        // Clearing history also clears UserDefaults lastTranscript.
        try await store.clear()
        XCTAssertNil(defaults.string(forKey: HistoryStore.lastTranscriptKey))
        let afterClear = await verifier.load()
        XCTAssertTrue(afterClear.isEmpty)
    }

    // MARK: - Items 9 & 10: Elapsed timer formatting & unified DictationPhase

    func testElapsedFormatterAndUnifiedPhase() {
        XCTAssertEqual(ElapsedTimeFormatter.format(0), "0:00")
        XCTAssertEqual(ElapsedTimeFormatter.format(9.8), "0:09")
        XCTAssertEqual(ElapsedTimeFormatter.format(65), "1:05")
        XCTAssertEqual(ElapsedTimeFormatter.format(1200), "20:00")

        for stage in [ProcessingStage.transcribing, .refining, .inserting] {
            let phase = DictationPhase.processing(stage)
            XCTAssertTrue(phase.isProcessing)
            XCTAssertTrue(phase.isBusy)
            XCTAssertFalse(phase.isListening)
            XCTAssertNotEqual(phase.homeHeadline, "OpenFlow is ready")
            XCTAssertEqual(phase.homeHeadline, stage.label)
            XCTAssertEqual(phase.statusBarSymbol, "ellipsis.circle")
        }
        XCTAssertEqual(DictationPhase.idle.homeHeadline, "OpenFlow is ready")
        XCTAssertEqual(DictationPhase.listening(.hold).homeHeadline, "Listening…")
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

    func testWAVHeader() {
        let wav = WAVEncoder.encode(samples: [0, 1000, -1000, 32767], sampleRate: 16_000)
        XCTAssertEqual(wav.count, 44 + 8)
        XCTAssertEqual(String(decoding: wav.prefix(4), as: UTF8.self), "RIFF")
        XCTAssertEqual(String(decoding: wav[8..<12], as: UTF8.self), "WAVE")
        let rate = wav[24..<28].enumerated().reduce(0) { $0 | (Int($1.element) << (8 * $1.offset)) }
        XCTAssertEqual(rate, 16_000)
        XCTAssertEqual(WAVEncoder.duration(sampleCount: 32_000, sampleRate: 16_000), 2)
        XCTAssertEqual(WAVEncoder.duration(wavData: wav), 4.0 / 16_000.0, accuracy: 0.000_01)
    }
}
