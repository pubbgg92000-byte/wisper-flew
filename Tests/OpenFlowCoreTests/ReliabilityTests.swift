import XCTest
@testable import OpenFlowCore

private final class FakePasteboard: PasteboardAccess {
    static let textType = "public.utf8-plain-text"
    var changeCount = 0
    var items: [PasteboardItemSnapshot] = []
    var temporaryWrites = 0

    init(text: String? = nil) {
        if let text { items = [.init(representations: [Self.textType: Data(text.utf8)])] }
    }

    func snapshotItems() -> [PasteboardItemSnapshot] { items }
    func restoreItems(_ items: [PasteboardItemSnapshot]) -> Int { self.items = items; changeCount += 1; return changeCount }
    func writeText(_ text: String) -> Int {
        items = [.init(representations: [Self.textType: Data(text.utf8)])]
        changeCount += 1
        return changeCount
    }
    func writeTemporaryText(_ text: String) -> Int { temporaryWrites += 1; return writeText(text) }
    func readText() -> String? { items.first?.representations[Self.textType].map { String(decoding: $0, as: UTF8.self) } }
    func userCopies(_ text: String) { _ = writeText(text) }
}

private final class FakeEnvironment: InsertionEnvironment {
    var canUseAccessibility = true
    var canPostEvents = true
    var secure = false
    var accessibilityInsertWorks = false
    var pasteCanBePosted = true
    private(set) var accessibilityInserts: [String] = []
    private(set) var pastesPosted = 0
    private(set) var secureChecks = 0

    func focusedFieldIsSecure() -> Bool { secureChecks += 1; return secure }
    func insertViaAccessibility(_ text: String) -> Bool { accessibilityInserts.append(text); return accessibilityInsertWorks }
    func postPasteShortcut() -> Bool {
        guard pasteCanBePosted else { return false }
        pastesPosted += 1
        return true
    }
}

final class InsertionFlowTests: XCTestCase {
    private func run(
        _ pasteboard: FakePasteboard, _ environment: FakeEnvironment,
        autoPaste: Bool = true, restore: Bool = true, cancelled: Bool = false
    ) -> InsertionResult {
        InsertionFlow.perform(text: "dictated", autoPaste: autoPaste, restoreClipboard: restore, pasteboard: pasteboard, environment: environment, isCancelled: { cancelled })
    }

    func testAccessibilitySuccessLeavesTheClipboardAlone() {
        let pasteboard = FakePasteboard(text: "mine")
        let environment = FakeEnvironment()
        environment.accessibilityInsertWorks = true
        let result = run(pasteboard, environment)
        XCTAssertEqual(result.outcome, .inserted(.accessibility))
        XCTAssertNil(result.pendingRestore)
        XCTAssertEqual(pasteboard.changeCount, 0, "Nothing may be written to the clipboard when Accessibility inserted the text")
        XCTAssertEqual(pasteboard.readText(), "mine")
        XCTAssertEqual(environment.pastesPosted, 0)
    }

    func testPasteIsReportedAfterTheKeystrokeAndTheClipboardIsRestoredWithoutTheTranscript() {
        let pasteboard = FakePasteboard(text: "mine")
        let environment = FakeEnvironment()
        let result = run(pasteboard, environment)
        XCTAssertEqual(result.outcome, .inserted(.pasteShortcut))
        XCTAssertEqual(environment.pastesPosted, 1)
        XCTAssertEqual(pasteboard.readText(), "dictated", "The text is on the clipboard while the target app reads the paste")
        XCTAssertEqual(pasteboard.temporaryWrites, 1, "The paste copy is marked as temporary")

        XCTAssertEqual(result.pendingRestore?.finish(), true)
        XCTAssertEqual(pasteboard.readText(), "mine")
        let afterRestore = pasteboard.changeCount
        XCTAssertEqual(result.pendingRestore?.finish(), false, "A finished transaction never touches the clipboard again")
        XCTAssertEqual(pasteboard.changeCount, afterRestore)
        XCTAssertNotEqual(pasteboard.readText(), "dictated", "The transcript is not written back after the restore")
    }

    func testACopyMadeDuringTheRestoreWaitWins() {
        let pasteboard = FakePasteboard(text: "mine")
        let result = run(pasteboard, FakeEnvironment())
        pasteboard.userCopies("copied while waiting")
        XCTAssertEqual(result.pendingRestore?.finish(), false)
        XCTAssertEqual(pasteboard.readText(), "copied while waiting")
    }

    func testPasteThatCannotBePostedIsReportedAsCopied() {
        for restore in [true, false] {
            let pasteboard = FakePasteboard(text: "mine")
            let environment = FakeEnvironment()
            environment.pasteCanBePosted = false
            let result = run(pasteboard, environment, restore: restore)
            XCTAssertEqual(result.outcome, .copiedOnly(.pasteNotPosted))
            XCTAssertNil(result.pendingRestore, "Nothing was pasted, so the text must stay on the clipboard")
            XCTAssertEqual(pasteboard.readText(), "dictated")
        }
    }

    func testSecureFieldIsNeverTypedOrPastedInto() {
        let pasteboard = FakePasteboard(text: "mine")
        let environment = FakeEnvironment()
        environment.secure = true
        environment.accessibilityInsertWorks = true
        let result = run(pasteboard, environment)
        XCTAssertEqual(result.outcome, .copiedOnly(.secureField))
        XCTAssertTrue(environment.accessibilityInserts.isEmpty)
        XCTAssertEqual(environment.pastesPosted, 0)
        XCTAssertEqual(pasteboard.readText(), "dictated")
    }

    func testMissingPermissionAndAutoPasteOffOnlyCopy() {
        let denied = FakeEnvironment()
        denied.canUseAccessibility = false
        denied.canPostEvents = false
        let deniedBoard = FakePasteboard()
        XCTAssertEqual(run(deniedBoard, denied).outcome, .copiedOnly(.missingPermission))
        XCTAssertEqual(deniedBoard.readText(), "dictated")
        XCTAssertEqual(denied.pastesPosted, 0)

        let off = FakeEnvironment()
        let offBoard = FakePasteboard()
        XCTAssertEqual(run(offBoard, off, autoPaste: false).outcome, .copiedOnly(.autoPasteOff))
        XCTAssertEqual(offBoard.readText(), "dictated")
        XCTAssertTrue(off.accessibilityInserts.isEmpty)
        XCTAssertEqual(off.pastesPosted, 0)
    }

    func testPostEventAccessWithoutAccessibilityStillPastes() {
        let environment = FakeEnvironment()
        environment.canUseAccessibility = false
        let result = run(FakePasteboard(), environment)
        XCTAssertEqual(result.outcome, .inserted(.pasteShortcut))
        XCTAssertEqual(environment.secureChecks, 0)
        XCTAssertTrue(environment.accessibilityInserts.isEmpty)
    }

    func testCancelledDictationInsertsNothing() {
        let pasteboard = FakePasteboard(text: "mine")
        let environment = FakeEnvironment()
        environment.accessibilityInsertWorks = true
        let result = run(pasteboard, environment, cancelled: true)
        XCTAssertEqual(result.outcome, .cancelled)
        XCTAssertEqual(pasteboard.changeCount, 0)
        XCTAssertTrue(environment.accessibilityInserts.isEmpty)
        XCTAssertEqual(environment.pastesPosted, 0)
    }

    func testRestoreOffKeepsTheTextOnTheClipboard() {
        let pasteboard = FakePasteboard(text: "mine")
        let result = run(pasteboard, FakeEnvironment(), restore: false)
        XCTAssertEqual(result.outcome, .inserted(.pasteShortcut))
        XCTAssertNil(result.pendingRestore)
        XCTAssertEqual(pasteboard.readText(), "dictated")
        XCTAssertEqual(pasteboard.temporaryWrites, 0)
    }

    func testSecureFieldPolicy() {
        XCTAssertTrue(SecureFieldPolicy.isSecure(subrole: "AXSecureTextField"))
        XCTAssertFalse(SecureFieldPolicy.isSecure(subrole: "AXSearchField"))
        XCTAssertFalse(SecureFieldPolicy.isSecure(subrole: nil))
    }

    func testGenerationGateDropsCancelledAndReplacedTakes() {
        var gate = GenerationGate()
        let first = gate.begin()
        XCTAssertTrue(gate.isCurrent(first))
        gate.invalidate()
        XCTAssertFalse(gate.isCurrent(first), "A cancelled take is no longer current")
        let second = gate.begin()
        XCTAssertTrue(gate.isCurrent(second))
        let third = gate.begin()
        XCTAssertFalse(gate.isCurrent(second), "A newer take replaces the older one")
        XCTAssertTrue(gate.isCurrent(third))
    }
}

final class AudioCaptureTests: XCTestCase {
    func testCapIsTwentyMinutes() {
        XCTAssertEqual(RecordingLimit.maxDuration, 20 * 60)
        XCTAssertEqual(RecordingLimit.maxSamples(sampleRate: 16_000), 19_200_000)
        XCTAssertFalse(RecordingLimit.isNearLimit(elapsed: 18 * 60))
        XCTAssertTrue(RecordingLimit.isNearLimit(elapsed: 19 * 60 + 30))
    }

    func testBufferStopsAtTheCapAndSaysSo() {
        var buffer = CappedSampleBuffer(capacity: 10)
        XCTAssertFalse(buffer.append([1, 2, 3, 4]))
        XCTAssertFalse(buffer.hitCap)
        XCTAssertTrue(buffer.append([5, 6, 7, 8, 9, 10, 11, 12]), "The append that reaches the cap reports it")
        XCTAssertTrue(buffer.hitCap)
        XCTAssertEqual(buffer.samples, [1, 2, 3, 4, 5, 6, 7, 8, 9, 10], "Everything up to the cap is kept")
        XCTAssertFalse(buffer.append([32_000]), "The cap is reported once")
        XCTAssertEqual(buffer.samples.count, 10)
        XCTAssertLessThan(buffer.peak, 0.01, "Dropped samples do not count towards the peak")

        buffer.reset()
        XCTAssertFalse(buffer.hitCap)
        XCTAssertTrue(buffer.samples.isEmpty)
    }

    func testPeakAndLevelComeFromSixteenBitSamples() {
        XCTAssertEqual(AudioLevel.measure([Int16]()), .silent)
        let quiet = AudioLevel.measure([Int16](repeating: 0, count: 512))
        XCTAssertEqual(quiet.peak, 0)
        XCTAssertEqual(quiet.normalized, 0)

        let speech = AudioLevel.measure((0..<512).map { Int16($0 % 2 == 0 ? 8_000 : -8_000) })
        XCTAssertEqual(speech.peak, 8_000.0 / 32_768.0, accuracy: 0.0001)
        XCTAssertGreaterThan(speech.peak, 0.012, "Real speech in an integer buffer is not mistaken for silence")
        XCTAssertGreaterThan(speech.normalized, 0.5)
        XCTAssertLessThanOrEqual(AudioLevel.measure([Int16.min, Int16.max]).peak, 1)

        var buffer = CappedSampleBuffer(capacity: 1_000)
        buffer.append([0, 16_384, -100])
        XCTAssertEqual(buffer.peak, 0.5, accuracy: 0.0001)
    }

    func testFailedAudioStoreKeepsOneRecording() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("openflow-failed-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = FailedAudioStore(directory: directory)
        XCTAssertNil(store.pending())
        XCTAssertNil(store.loadAudio())

        let first = FailedAudioInfo(createdAt: Date(timeIntervalSince1970: 100), duration: 4.5, mode: "dictation", reason: "offline", appName: "Notes")
        try store.save(wav: Data([1, 2, 3]), info: first)
        XCTAssertEqual(store.pending(), first)
        XCTAssertEqual(store.loadAudio(), Data([1, 2, 3]))

        let newer = FailedAudioInfo(createdAt: Date(timeIntervalSince1970: 200), duration: 9, mode: "command", reason: "timeout")
        try store.save(wav: Data([9, 9]), info: newer)
        XCTAssertEqual(store.pending(), newer)
        XCTAssertEqual(store.loadAudio(), Data([9, 9]), "A newer failure replaces the older recording")
        let audioFiles = try FileManager.default.contentsOfDirectory(atPath: directory.path).filter { $0.hasSuffix(".wav") }
        XCTAssertEqual(audioFiles.count, 1, "Only one recording is ever kept")
        let permissions = try FileManager.default.attributesOfItem(atPath: store.audioURL.path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(permissions?.intValue, 0o600)

        store.clear()
        XCTAssertNil(store.pending())
        XCTAssertNil(store.loadAudio())
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.audioURL.path))
    }

    func testHistoryLimitIsPersistedToTheFile() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("openflow-history-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let store = HistoryStore(fileURL: url, limit: 5)
        for index in 1...5 { try await store.append(TranscriptEntry(rawText: "raw \(index)", cleanedText: "clean \(index)")) }
        var onDisk = try JSONDecoder().decode([TranscriptEntry].self, from: Data(contentsOf: url))
        XCTAssertEqual(onDisk.count, 5)

        try await store.setLimit(2)
        onDisk = try JSONDecoder().decode([TranscriptEntry].self, from: Data(contentsOf: url))
        XCTAssertEqual(onDisk.map(\.cleanedText), ["clean 5", "clean 4"], "Older entries are removed from the file, not just hidden")

        try await store.append(TranscriptEntry(rawText: "raw 6", cleanedText: "clean 6"))
        let afterAppend = await store.load()
        XCTAssertEqual(afterAppend.map(\.cleanedText), ["clean 6", "clean 5"])

        try await store.setLimit(0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path), "A limit of zero keeps nothing on disk")
        try await store.append(TranscriptEntry(rawText: "raw 7", cleanedText: "clean 7"))
        let afterZero = await store.load()
        XCTAssertTrue(afterZero.isEmpty)

        let reopened = HistoryStore(fileURL: url, limit: 3)
        let reopenedLimit = await reopened.limit
        XCTAssertEqual(reopenedLimit, 3)
    }

    func testPhasesAndElapsedTime() {
        for phase in DictationPhase.allCases where phase != .idle {
            XCTAssertNotEqual(phase.title, DictationPhase.idle.title, "Only idle may read as ready")
        }
        XCTAssertEqual(DictationPhase.allCases.filter(\.isProcessing), [.transcribing, .refining, .inserting])
        XCTAssertTrue(DictationPhase.listening.isListening)
        XCTAssertFalse(DictationPhase.listening.isProcessing)
        XCTAssertFalse(DictationPhase.idle.isProcessing)

        XCTAssertEqual(ElapsedTime.string(0), "0:00")
        XCTAssertEqual(ElapsedTime.string(7.9), "0:07")
        XCTAssertEqual(ElapsedTime.string(75), "1:15")
        XCTAssertEqual(ElapsedTime.string(20 * 60), "20:00")
        XCTAssertEqual(ElapsedTime.string(3_723), "1:02:03")
        XCTAssertEqual(ElapsedTime.string(-3), "0:00")
    }
}
