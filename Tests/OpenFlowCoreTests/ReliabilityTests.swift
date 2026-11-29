import XCTest
@testable import OpenFlowCore

final class ReliabilityTests: XCTestCase {
    func testSelfCorrectionKeepsTheClauseBeforeTheCue() {
        let cleaner = TextCleaner()
        XCTAssertEqual(cleaner.clean("meet on Tuesday sorry Wednesday", dictionary: [], snippets: []), "Meet on Wednesday")
        XCTAssertEqual(cleaner.clean("meet on Tuesday rather Wednesday", dictionary: [], snippets: []), "Meet on Wednesday")
        XCTAssertEqual(cleaner.clean("this is rather interesting", dictionary: [], snippets: []), "This is rather interesting")
        XCTAssertEqual(cleaner.applySelfCorrections("I actually enjoyed the movie"), "I actually enjoyed the movie")
        XCTAssertEqual(cleaner.applySelfCorrections("I'd rather stay"), "I'd rather stay")
        XCTAssertEqual(cleaner.applySelfCorrections("I'm sorry about that"), "I'm sorry about that")
    }

    func testDictionarySortsAndEscapesReplacements() {
        let dictionary = [
            DictionaryEntry(spoken: "flow", replacement: "Flow"),
            DictionaryEntry(spoken: "open flow", replacement: "OpenFlow $1")
        ]
        let result = TextCleaner().applyDictionary("open flow", dictionary: dictionary)
        XCTAssertEqual(result, "OpenFlow $1")
        XCTAssertEqual(TextCleaner().clean("open flow", dictionary: dictionary, snippets: []), "OpenFlow $1")
    }

    func testMeaningGuardRejectsInventedWeekdayAndNumber() {
        XCTAssertFalse(MeaningGuard.preservesFacts("Meet on Friday", raw: "meet on Tuesday", dictionary: []))
        XCTAssertFalse(MeaningGuard.preservesFacts("Set it for 9", raw: "set it for 4", dictionary: []))
        XCTAssertTrue(MeaningGuard.preservesFacts("Meet on Tuesday.", raw: "meet on Tuesday", dictionary: []))
        XCTAssertTrue(MeaningGuard.preservesFacts("The total is 15.", raw: "the total is fifteen", dictionary: []))
        let dictionary = [DictionaryEntry(spoken: "open flow", replacement: "OpenFlow")]
        XCTAssertFalse(MeaningGuard.preservesFacts("Ship OpenAI today", raw: "ship open flow today", dictionary: dictionary))
        XCTAssertTrue(MeaningGuard.preservesFacts("Ship OpenFlow today", raw: "ship open flow today", dictionary: dictionary))
    }

    func testMeaningGuardFallsBackWhenDictionaryTermChanges() async {
        var settings = AppSettings()
        settings.dictionary = [DictionaryEntry(spoken: "open flow", replacement: "OpenFlow")]
        let outcome = await CleanupEngine.cleanup(
            raw: "ship open flow today",
            settings: settings,
            context: nil,
            chat: { _ in "Ship OpenAI today" }
        )
        XCTAssertFalse(outcome.usedAI)
        XCTAssertEqual(outcome.text, "Ship OpenFlow today")
        XCTAssertTrue(outcome.fallbackReason?.contains("dictionary") == true)
    }

    func testMeaningGuardFallsBackInsideCleanup() async {
        let outcome = await CleanupEngine.cleanup(
            raw: "meet on Tuesday",
            settings: AppSettings(),
            context: nil,
            chat: { _ in "Meet on Friday" }
        )
        XCTAssertFalse(outcome.usedAI)
        XCTAssertEqual(outcome.text, "Meet on Tuesday")
        XCTAssertTrue(outcome.fallbackReason?.contains("weekday") == true)
    }

    func testIntegerPCMLevelIsNotSilence() {
        let quiet = AudioLevelMeter.metrics(int16: [Int16](repeating: 0, count: 160))
        XCTAssertEqual(quiet.peak, 0)
        let spoken = AudioLevelMeter.metrics(int16: [Int16](repeating: 4000, count: 160))
        XCTAssertGreaterThan(spoken.peak, 0.012)
        XCTAssertGreaterThan(spoken.level, 0)
    }

    func testPrerollKeepsOnlyTheLatestSamples() {
        var buffer: [Int16] = []
        let incoming: [Int16] = [1, 2, 3, 4]
        incoming.withUnsafeBufferPointer { CapturePreroll.push($0, into: &buffer, maxCount: 3) }
        XCTAssertEqual(buffer, [2, 3, 4])
        XCTAssertEqual(AudioCaptureLimits.prerollSampleCount, 6_400)
    }

    func testOverlayClock() {
        XCTAssertEqual(OverlayClock.format(0), "0:00")
        XCTAssertEqual(OverlayClock.format(65), "1:05")
        XCTAssertEqual(OverlayClock.format(20 * 60), "20:00")
    }

    func testInsertionResultKeepsAManualCopy() {
        XCTAssertEqual(
            InsertionResult.afterKeystroke(posted: true, restoreClipboard: false),
            .pasted("Inserted and copied. Press ⌘V if you do not see it.")
        )
        XCTAssertEqual(
            InsertionResult.afterKeystroke(posted: true, restoreClipboard: true),
            .pasted("Inserted. The text stays on the clipboard for a few seconds — press ⌘V if you do not see it.")
        )
        XCTAssertEqual(
            InsertionResult.afterKeystroke(posted: false, restoreClipboard: false),
            .copiedOnly("Copied, but the paste keystroke could not be sent. Press ⌘V.")
        )
    }

    func testFailedTakeKeepsOneRecording() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let store = FailedTakeStore(directory: directory)
        try await store.save(Data([1, 2, 3]))
        let loaded = await store.load()
        XCTAssertEqual(loaded, Data([1, 2, 3]))
        try await store.save(Data([9]))
        let replaced = await store.load()
        XCTAssertEqual(replaced, Data([9]))
        await store.delete()
        let gone = await store.load()
        XCTAssertNil(gone)
    }

    func testHistoryDeleteKeepsRowsOutsideTheVisibleSlice() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let store = HistoryStore(fileURL: directory.appendingPathComponent("history.json"), limit: 10)
        for index in 0..<5 {
            try await store.append(TranscriptEntry(rawText: "\(index)", cleanedText: "\(index)"))
        }
        var all = await store.load()
        XCTAssertEqual(all.count, 5)
        let visible = Array(all.prefix(2))
        all.removeAll { $0.id == visible[0].id }
        try await store.replace(with: all)
        let after = await store.load()
        XCTAssertEqual(after.count, 4)
        XCTAssertFalse(after.contains { $0.id == visible[0].id })
    }

    func testAppendHonorsHistoryLimit() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let store = HistoryStore(fileURL: directory.appendingPathComponent("history.json"), limit: 2)
        for index in 0..<4 {
            try await store.append(TranscriptEntry(rawText: "\(index)", cleanedText: "\(index)"))
        }
        let kept = await store.load()
        XCTAssertEqual(kept.map(\.cleanedText), ["3", "2"])
    }

    func testClearLastTranscriptKey() {
        let defaults = UserDefaults(suiteName: "dev.openflow.tests.\(UUID().uuidString)")!
        defaults.set("kept", forKey: SessionDefaults.lastTranscriptKey)
        SessionDefaults.clearLastTranscript(defaults)
        XCTAssertNil(defaults.string(forKey: SessionDefaults.lastTranscriptKey))
    }
}
