import XCTest
@testable import OpenFlowCore

// MARK: Insertion

private final class FakePasteboard: PasteboardAccess {
    var changeCount = 0
    var items: [PasteboardItemSnapshot] = []
    init(text: String? = nil) { if let text { _ = writeText(text) } }
    func snapshotItems() -> [PasteboardItemSnapshot] { items }
    func restoreItems(_ items: [PasteboardItemSnapshot]) -> Int { self.items = items; changeCount += 1; return changeCount }
    func writeText(_ text: String) -> Int {
        items = [.init(representations: ["public.utf8-plain-text": Data(text.utf8)])]
        changeCount += 1
        return changeCount
    }
    func readText() -> String? { items.first?.representations["public.utf8-plain-text"].map { String(decoding: $0, as: UTF8.self) } }
}

@MainActor
private final class FakeBackend: InsertionBackend {
    var canUseAccessibility = true
    var canPostKeys = true
    var secure = false
    var accessibilityWorks = false
    var pasteCanBePosted = true
    var onPrepare: (() -> Void)?
    private(set) var accessibilityCalls = 0
    private(set) var pasteCalls = 0

    func prepareTarget() async { onPrepare?() }
    func focusedFieldIsSecure() -> Bool { secure }
    var target = FocusedTarget.unknown
    func focusedTarget() -> FocusedTarget { target }
    func insertViaAccessibility(_ text: String) -> Bool { accessibilityCalls += 1; return accessibilityWorks }
    func postPaste() -> Bool { pasteCalls += 1; return pasteCanBePosted }
}

@MainActor
final class InsertionFlowTests: XCTestCase {
    func testAccessibilitySuccessDoesNotTouchTheClipboard() async {
        let board = FakePasteboard(text: "my clipboard")
        let before = board.changeCount
        let backend = FakeBackend()
        backend.accessibilityWorks = true
        let result = await InsertionFlow.perform(text: "dictated", autoPaste: true, restoreClipboard: true, backend: backend, pasteboard: board)
        XCTAssertEqual(result.outcome, .inserted)
        XCTAssertNil(result.restoreClipboard)
        XCTAssertEqual(board.changeCount, before)
        XCTAssertEqual(board.readText(), "my clipboard")
        XCTAssertEqual(backend.pasteCalls, 0)
    }

    func testCommandVRestoresTheOldClipboardAndNeverWritesTheTranscriptBack() async throws {
        let board = FakePasteboard(text: "old")
        let backend = FakeBackend()
        let result = await InsertionFlow.perform(text: "dictated", autoPaste: true, restoreClipboard: true, backend: backend, pasteboard: board)
        XCTAssertEqual(result.outcome, .pasted(restoresClipboard: true))
        XCTAssertEqual(backend.pasteCalls, 1)
        XCTAssertEqual(board.readText(), "dictated", "the transcript is on the clipboard only while the paste is read")
        let restore = try XCTUnwrap(result.restoreClipboard)
        XCTAssertTrue(restore())
        XCTAssertEqual(board.readText(), "old")
        let afterRestore = board.changeCount
        XCTAssertFalse(restore(), "restoring twice is a no-op")
        XCTAssertEqual(board.changeCount, afterRestore)
        XCTAssertEqual(board.readText(), "old", "nothing writes the transcript back after finish()")
    }

    func testUserCopyDuringTheRestoreWaitWins() async throws {
        let board = FakePasteboard(text: "old")
        let result = await InsertionFlow.perform(text: "dictated", autoPaste: true, restoreClipboard: true, backend: FakeBackend(), pasteboard: board)
        _ = board.writeText("something the user just copied")
        XCTAssertFalse(try XCTUnwrap(result.restoreClipboard)())
        XCTAssertEqual(board.readText(), "something the user just copied")
    }

    func testPasteThatCannotBePostedIsReportedAsCopiedNotPasted() async {
        let board = FakePasteboard(text: "old")
        let backend = FakeBackend()
        backend.pasteCanBePosted = false
        let result = await InsertionFlow.perform(text: "dictated", autoPaste: true, restoreClipboard: true, backend: backend, pasteboard: board)
        XCTAssertEqual(result.outcome, .copied(.pasteNotPosted))
        XCTAssertNil(result.restoreClipboard)
        XCTAssertEqual(board.readText(), "dictated", "the text stays on the clipboard so ⌘V works")

        let noRestore = FakePasteboard(text: "old")
        let second = await InsertionFlow.perform(text: "dictated", autoPaste: true, restoreClipboard: false, backend: backend, pasteboard: noRestore)
        XCTAssertEqual(second.outcome, .copied(.pasteNotPosted))
        XCTAssertEqual(noRestore.readText(), "dictated")
    }

    func testWithoutPermissionTheTextIsCopied() async {
        let board = FakePasteboard()
        let backend = FakeBackend()
        backend.canUseAccessibility = false
        backend.canPostKeys = false
        let result = await InsertionFlow.perform(text: "dictated", autoPaste: true, restoreClipboard: true, backend: backend, pasteboard: board)
        XCTAssertEqual(result.outcome, .copied(.needsAccessibility))
        XCTAssertEqual(board.readText(), "dictated")
        XCTAssertEqual(backend.pasteCalls + backend.accessibilityCalls, 0)

        let off = await InsertionFlow.perform(text: "again", autoPaste: false, restoreClipboard: true, backend: FakeBackend(), pasteboard: board)
        XCTAssertEqual(off.outcome, .copied(.autoPasteOff))
        XCTAssertEqual(board.readText(), "again")
    }

    func testAccessibilityFailureFallsBackToCommandV() async {
        let backend = FakeBackend()
        backend.accessibilityWorks = false
        let result = await InsertionFlow.perform(text: "x", autoPaste: true, restoreClipboard: false, backend: backend, pasteboard: FakePasteboard(text: "old"))
        XCTAssertEqual(result.outcome, .pasted(restoresClipboard: false))
        XCTAssertEqual(backend.accessibilityCalls, 1)
        XCTAssertEqual(backend.pasteCalls, 1)
    }

    func testSecureFieldRefusesAccessibilityAndCommandV() async {
        let board = FakePasteboard(text: "old")
        let backend = FakeBackend()
        backend.secure = true
        backend.accessibilityWorks = true
        let result = await InsertionFlow.perform(text: "hunter2", autoPaste: true, restoreClipboard: true, backend: backend, pasteboard: board)
        XCTAssertEqual(result.outcome, .copied(.secureField))
        XCTAssertEqual(backend.accessibilityCalls, 0)
        XCTAssertEqual(backend.pasteCalls, 0)
    }

    func testTemporaryPasteTextIsMarkedForClipboardManagers() async throws {
        for restore in [true, false] {
            let board = FakePasteboard(text: "old")
            let result = await InsertionFlow.perform(text: "dictated", autoPaste: true, restoreClipboard: restore, backend: FakeBackend(), pasteboard: board)
            XCTAssertEqual(result.outcome, .pasted(restoresClipboard: restore))
            let item = try XCTUnwrap(board.items.first)
            for marker in ["org.nspasteboard.TransientType", "org.nspasteboard.AutoGeneratedType", "org.nspasteboard.ConcealedType"] {
                XCTAssertEqual(item.representations[marker], Data(), marker)
            }
            XCTAssertEqual(board.readText(), "dictated")
            if restore {
                XCTAssertTrue(try XCTUnwrap(result.restoreClipboard)())
                XCTAssertEqual(board.items, [.init(representations: ["public.utf8-plain-text": Data("old".utf8)])], "the user's clipboard comes back without markers")
            }
        }
    }

    /// Text left for the user to paste is ordinary clipboard content: a clipboard manager should keep it.
    func testTextTheUserHasToPasteIsNotMarked() async {
        let board = FakePasteboard(text: "old")
        let backend = FakeBackend()
        backend.pasteCanBePosted = false
        _ = await InsertionFlow.perform(text: "dictated", autoPaste: true, restoreClipboard: true, backend: backend, pasteboard: board)
        XCTAssertEqual(board.items.first?.representations.keys.sorted(), ["public.utf8-plain-text"])
        XCTAssertEqual(board.readText(), "dictated")
    }

    func testNoFocusedTextFieldCopiesInsteadOfPastingIntoNothing() async {
        let board = FakePasteboard(text: "old")
        let backend = FakeBackend()
        backend.target = .notEditable
        let result = await InsertionFlow.perform(text: "dictated", autoPaste: true, restoreClipboard: true, backend: backend, pasteboard: board)
        XCTAssertEqual(result.outcome, .copied(.noTextField))
        XCTAssertNil(result.restoreClipboard)
        XCTAssertEqual(board.readText(), "dictated")
        XCTAssertEqual(backend.pasteCalls + backend.accessibilityCalls, 0)
        XCTAssertEqual(CopyReason.noTextField.message, "Copied to clipboard — click a text field and press ⌘V")
    }

    func testCancelledDictationNeverInsertsOrCopies() async {
        let board = FakePasteboard(text: "old")
        let before = board.changeCount
        let backend = FakeBackend()
        backend.accessibilityWorks = true

        let early = await InsertionFlow.perform(text: "x", autoPaste: true, restoreClipboard: true, backend: backend, pasteboard: board, shouldContinue: { false })
        XCTAssertEqual(early.outcome, .cancelled)

        // Esc arrives while the target app is coming to the front.
        var cancelled = false
        backend.onPrepare = { cancelled = true }
        let late = await InsertionFlow.perform(text: "x", autoPaste: true, restoreClipboard: true, backend: backend, pasteboard: board, shouldContinue: { !cancelled })
        XCTAssertEqual(late.outcome, .cancelled)
        XCTAssertEqual(backend.accessibilityCalls + backend.pasteCalls, 0)
        XCTAssertEqual(board.changeCount, before)
        XCTAssertEqual(board.readText(), "old")
    }
}

@MainActor
final class SelectionCaptureTests: XCTestCase {
    func testSecureFieldNeverGetsCommandC() async {
        let board = FakePasteboard(text: "old")
        var posted = false
        let text = await SelectionCapture.read(
            pasteboard: board, isSecureField: { true }, canPostKeys: true,
            postCopy: { posted = true; return true }, pause: {}
        )
        XCTAssertNil(text)
        XCTAssertFalse(posted)
    }

    func testReadsSelectionAndRestoresClipboard() async {
        let board = FakePasteboard(text: "old")
        let text = await SelectionCapture.read(
            pasteboard: board, isSecureField: { false }, canPostKeys: true,
            postCopy: { _ = board.writeText("selected words"); return true }, pause: {}
        )
        XCTAssertEqual(text, "selected words")
        XCTAssertEqual(board.readText(), "old")
    }

    func testFailedKeyPostReadsNothing() async {
        let board = FakePasteboard(text: "old")
        let text = await SelectionCapture.read(
            pasteboard: board, isSecureField: { false }, canPostKeys: true, postCopy: { false }, pause: {}
        )
        XCTAssertNil(text)
        XCTAssertEqual(board.readText(), "old")
    }
}

// MARK: Audio

final class AudioSupportTests: XCTestCase {
    func testCapKeepsWhatFitsAndReportsItOnce() {
        var accumulator = SampleAccumulator(maxSamples: 10)
        let first = [Int16](repeating: 1, count: 6)
        let second = [Int16](repeating: 2, count: 6)
        first.withUnsafeBufferPointer { XCTAssertEqual(accumulator.append($0), .init(accepted: 6, becameFull: false)) }
        second.withUnsafeBufferPointer { XCTAssertEqual(accumulator.append($0), .init(accepted: 4, becameFull: true)) }
        second.withUnsafeBufferPointer { XCTAssertEqual(accumulator.append($0), .init(accepted: 0, becameFull: false)) }
        XCTAssertTrue(accumulator.isFull)
        let drained = accumulator.drain()
        XCTAssertEqual(drained.samples.count, 10)
        XCTAssertEqual(drained.samples.suffix(4), [2, 2, 2, 2])
        XCTAssertTrue(drained.hitCap)
        XCTAssertFalse(accumulator.isFull)
        XCTAssertTrue(accumulator.samples.isEmpty)
    }

    func testRecordingCapKeepsTheUploadUnderGroqsLimit() {
        XCTAssertEqual(RecordingLimits.maxDuration, 12 * 60)
        XCTAssertEqual(RecordingLimits.maxSamples, 12 * 60 * 16_000)
        // 16-bit mono WAV plus header must stay below the 25 MB upload limit.
        XCTAssertLessThan(RecordingLimits.maxSamples * 2 + 44 + 2 * 16_000 * 2, 25 * 1_000_000)
    }

    func testMeterReadsIntegerSamplesInsteadOfCallingThemSilence() {
        let quiet = [Int16](repeating: 0, count: 512)
        let speech = (0..<512).map { Int16(truncatingIfNeeded: Int(12_000 * sin(Double($0) / 5))) }
        let silentReading = quiet.withUnsafeBufferPointer { AudioMeter.measure($0) }
        let speechReading = speech.withUnsafeBufferPointer { AudioMeter.measure($0) }
        XCTAssertEqual(silentReading.peak, 0)
        XCTAssertGreaterThan(speechReading.peak, 0.3)
        XCTAssertLessThanOrEqual(speechReading.peak, 1)
        XCTAssertGreaterThan(speechReading.level, 0.3)
        XCTAssertGreaterThan(speechReading.peak, 0.012, "above the controller's silence threshold")
    }

    func testFailedTakeStoreKeepsOneOwnerOnlyFile() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("openflow-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = FailedTakeStore(directory: directory)
        XCTAssertFalse(store.exists)
        try store.save(Data("first".utf8))
        try store.save(Data("second".utf8))
        XCTAssertEqual(store.load(), Data("second".utf8), "a newer take replaces the older one")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path).count, 1)
        let permissions = try FileManager.default.attributesOfItem(atPath: store.fileURL.path)[.posixPermissions] as? Int
        XCTAssertEqual(permissions, 0o600)
        store.discard()
        XCTAssertFalse(store.exists)
        XCTAssertNil(store.load())
        store.discard()
    }

    func testStagesNeverClaimReadyWhileBusy() {
        XCTAssertEqual(DictationStage.idle.headline, "OpenFlow is ready")
        for stage in [DictationStage.listening, .transcribing, .refining, .inserting] {
            XCTAssertNotEqual(stage.headline, "OpenFlow is ready")
            XCTAssertTrue(stage.isActive)
        }
        XCTAssertTrue(DictationStage.transcribing.isBusy)
        XCTAssertFalse(DictationStage.listening.isBusy)
        XCTAssertFalse(DictationStage.idle.isActive)
        XCTAssertFalse(DictationStage.refining.label.contains("%"))
    }

    func testElapsedTimeFormat() {
        XCTAssertEqual(ElapsedTime.format(0), "0:00")
        XCTAssertEqual(ElapsedTime.format(7.9), "0:07")
        XCTAssertEqual(ElapsedTime.format(125), "2:05")
        XCTAssertEqual(ElapsedTime.format(3_723), "1:02:03")
        XCTAssertEqual(ElapsedTime.format(-4), "0:00")
    }
}

// MARK: History and last transcript

final class HistoryRetentionTests: XCTestCase {
    private func makeStore(limit: Int) -> (HistoryStore, URL) {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("openflow-history-\(UUID().uuidString).json")
        return (HistoryStore(fileURL: url, limit: limit), url)
    }

    func testLoweringTheLimitDeletesOlderEntriesOnDisk() async throws {
        let (store, url) = makeStore(limit: 500)
        defer { try? FileManager.default.removeItem(at: url) }
        for index in 0..<5 { try await store.append(TranscriptEntry(rawText: "raw \(index)", cleanedText: "clean \(index)")) }
        let before = await store.load().count
        XCTAssertEqual(before, 5)
        try await store.setLimit(2)
        let loaded = await store.load()
        XCTAssertEqual(loaded.map(\.cleanedText), ["clean 4", "clean 3"])
        // A new store reading the same file sees only the persisted entries.
        let reopened = HistoryStore(fileURL: url, limit: 2)
        let reopenedCount = await reopened.load().count
        XCTAssertEqual(reopenedCount, 2)
        try await store.append(TranscriptEntry(rawText: "r", cleanedText: "c"))
        let afterAppend = await store.load().count
        XCTAssertEqual(afterAppend, 2)
    }

    func testZeroLimitClearsTheFile() async throws {
        let (store, url) = makeStore(limit: 10)
        defer { try? FileManager.default.removeItem(at: url) }
        try await store.append(TranscriptEntry(rawText: "r", cleanedText: "c"))
        try await store.setLimit(0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testClearingHistoryAlsoClearsTheStoredLastTranscript() throws {
        let suiteName = "openflow-tests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = LastTranscriptStore(defaults: defaults)
        store.remember("hello", persist: true)
        XCTAssertEqual(defaults.string(forKey: LastTranscriptStore.defaultsKey), "hello")
        XCTAssertEqual(store.value, "hello")
        store.forget()
        XCTAssertNil(defaults.string(forKey: LastTranscriptStore.defaultsKey))
        XCTAssertNil(store.value)

        // With history off the text is usable this session but never persisted.
        store.remember("private", persist: false)
        XCTAssertEqual(store.value, "private")
        XCTAssertNil(defaults.string(forKey: LastTranscriptStore.defaultsKey))
    }
}

// MARK: Cleanup guard

final class CleanupChangeGuardTests: XCTestCase {
    private func settings(dictionary: [DictionaryEntry] = []) -> AppSettings {
        var settings = AppSettings()
        settings.dictionary = dictionary
        return settings
    }

    private func outcome(raw: String, model: String, dictionary: [DictionaryEntry] = [], snippets: [Snippet] = []) async -> CleanupOutcome {
        var configured = settings(dictionary: dictionary)
        configured.snippets = snippets
        return await CleanupEngine.cleanup(raw: raw, settings: configured, context: nil, chat: { _ in model })
    }

    func testChangedNumberFallsBackToLocalCleanup() async {
        let result = await outcome(raw: "the meeting is at five pm", model: "The meeting is at 6 PM.")
        XCTAssertFalse(result.usedAI)
        XCTAssertEqual(result.text, "The meeting is at five pm")
        XCTAssertNotNil(result.fallbackReason)
    }

    func testInventedWeekdayFallsBackToLocalCleanup() async {
        let result = await outcome(raw: "let's meet tomorrow", model: "Let's meet on Tuesday.")
        XCTAssertFalse(result.usedAI)
        XCTAssertEqual(result.text, "Let's meet tomorrow")
    }

    func testInventedDictionaryTermFallsBackToLocalCleanup() async {
        let dictionary = [DictionaryEntry(spoken: "kube", replacement: "Kubernetes")]
        let result = await outcome(raw: "deploy it to the cluster", model: "Deploy it to the Kubernetes cluster.", dictionary: dictionary)
        XCTAssertFalse(result.usedAI)
        XCTAssertEqual(result.text, "Deploy it to the cluster")
    }

    func testSupportedRewritesStillUseTheModel() async {
        let dictionary = [DictionaryEntry(spoken: "kube", replacement: "Kubernetes")]
        let spoken = await outcome(raw: "deploy to kube", model: "Deploy to kube.", dictionary: dictionary)
        XCTAssertTrue(spoken.usedAI)
        XCTAssertEqual(spoken.text, "Deploy to Kubernetes.")
        let written = await outcome(raw: "deploy to kubernetes", model: "Deploy to Kubernetes.", dictionary: dictionary)
        XCTAssertTrue(written.usedAI)

        let numbers = await outcome(raw: "we shipped twenty five builds on monday", model: "We shipped 25 builds on Monday.")
        XCTAssertTrue(numbers.usedAI)
        XCTAssertEqual(numbers.text, "We shipped 25 builds on Monday.")
    }

    func testSpokenYearsAndTimesCountAsSupported() {
        for (raw, output) in [
            ("in twenty twenty six", "In 2026."),
            ("in two thousand twenty six", "In 2026."),
            ("a hundred and five dollars", "$105"),
            ("one thousand two hundred", "1,200"),
            ("five thirty pm", "5:30 PM"),
            ("version three point five", "Version 3.5")
        ] {
            XCTAssertNil(CleanupChangeGuard.unsupportedChange(raw: raw, output: output, dictionary: []), "\(raw) → \(output)")
        }
        XCTAssertNotNil(CleanupChangeGuard.unsupportedChange(raw: "five o'clock", output: "6 o'clock", dictionary: []))
    }

    func testListMarkersAndSnippetTokensAreNotClaims() {
        let output = "1. milk\n2. eggs\n[[S1]]"
        XCTAssertNil(CleanupChangeGuard.unsupportedChange(raw: "milk and eggs", output: output, dictionary: []))
    }

    func testRemovingContentIsNotFlagged() {
        XCTAssertNil(CleanupChangeGuard.unsupportedChange(raw: "meet on tuesday sorry wednesday", output: "Meet on Wednesday.", dictionary: []))
    }
}

// MARK: Persisted limit round trip

final class SettingsPersistenceTests: XCTestCase {
    func testHistoryLimitSurvivesEncoding() throws {
        var settings = AppSettings()
        settings.historyLimit = 25
        let decoded = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings))
        XCTAssertEqual(decoded.historyLimit, 25)
        XCTAssertEqual(decoded.cleanupLevel, .full, "Full cleanup remains the default")
    }
}
