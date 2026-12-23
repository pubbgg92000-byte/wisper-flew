import XCTest
@testable import OpenFlowCore

final class MicrophoneKeepReadyTests: XCTestCase {
    private let start = Date(timeIntervalSinceReferenceDate: 1_000_000)
    private func at(_ seconds: TimeInterval) -> Date { start.addingTimeInterval(seconds) }

    private func launched(minutes: Int = 15) -> MicrophoneKeepReady {
        var policy = MicrophoneKeepReady()
        policy.configure(enabled: true, idleMinutes: minutes, now: start)
        return policy
    }

    func testNothingOpensAtLaunchUntilTheFirstDictation() {
        var policy = launched()
        XCTAssertFalse(policy.mayOpen(now: at(1)))
        policy.dictationStarted(now: at(10))
        XCTAssertTrue(policy.mayOpen(now: at(11)))
    }

    /// The v0.15 bug: the watchdog reopened the microphone 5 seconds after the idle timeout had closed it.
    func testIdleCloseBlocksWatchdogWakeAndDeviceChangesUntilTheNextDictation() {
        var policy = launched()
        policy.dictationStarted(now: at(0))
        policy.dictationEnded(now: at(20))
        XCTAssertEqual(policy.warmUntil, at(20 + 900))
        XCTAssertFalse(policy.expireIfDue(now: at(900)))
        XCTAssertTrue(policy.mayRetry(now: at(919)))
        XCTAssertTrue(policy.expireIfDue(now: at(920)))
        XCTAssertFalse(policy.expireIfDue(now: at(921)), "only the first call reports the change")
        XCTAssertTrue(policy.closedByIdleTimeout)
        // Watchdog ticks for an hour.
        for tick in stride(from: 925.0, to: 4_525, by: 5) { XCTAssertFalse(policy.mayRetry(now: at(tick))) }
        // Waking the Mac and plugging in a microphone both reset the backoff, and that is all they may do.
        policy.resetBackoff()
        XCTAssertFalse(policy.mayOpen(now: at(4_600)))
        // Applying unchanged settings again, or another time limit, does not reopen it either.
        policy.configure(enabled: true, idleMinutes: 30, now: at(4_700))
        XCTAssertFalse(policy.mayOpen(now: at(4_701)))

        policy.dictationStarted(now: at(5_000))
        policy.dictationEnded(now: at(5_010))
        XCTAssertTrue(policy.mayRetry(now: at(5_015)))
        XCTAssertEqual(policy.warmUntil, at(5_010 + 1_800))
    }

    func testWindowThatRanOutWhileTheMacSleptDoesNotReopen() {
        var policy = launched(minutes: 5)
        policy.dictationEnded(now: at(0))
        XCTAssertFalse(policy.mayOpen(now: at(301)), "even before anything has noticed the deadline")
    }

    func testReleaseAndWarmUp() {
        var policy = launched(minutes: 2)
        policy.dictationEnded(now: at(0))
        policy.release()
        XCTAssertFalse(policy.mayRetry(now: at(5)))
        policy.arm(now: at(60))
        XCTAssertTrue(policy.mayRetry(now: at(61)))
        XCTAssertEqual(policy.warmUntil, at(180))
    }

    func testTurningTheSettingOnStartsAWindowAndOffCloses() {
        var policy = MicrophoneKeepReady()
        policy.configure(enabled: false, idleMinutes: 15, now: start)
        XCTAssertFalse(policy.mayOpen(now: at(1)))
        policy.configure(enabled: true, idleMinutes: 15, now: at(10))
        XCTAssertEqual(policy.warmUntil, at(910))
        policy.configure(enabled: false, idleMinutes: 15, now: at(20))
        XCTAssertFalse(policy.mayOpen(now: at(21)))
        policy.dictationStarted(now: at(30))
        XCTAssertFalse(policy.mayOpen(now: at(31)), "never kept open while the setting is off")
    }

    func testNeverMeansNoDeadline() {
        var policy = launched(minutes: 0)
        XCTAssertTrue(policy.mayOpen(now: at(1)), "opens at launch, as before")
        XCTAssertNil(policy.warmUntil)
        XCTAssertFalse(policy.expireIfDue(now: at(100_000)))
        XCTAssertTrue(policy.mayOpen(now: at(100_000)))
    }

    func testRetriesBackOffToOnceAMinute() {
        var policy = launched(minutes: 0)
        var attempts: [TimeInterval] = []
        for tick in stride(from: 0.0, to: 3_600, by: 5) where policy.mayRetry(now: at(tick)) {
            attempts.append(tick)
            policy.openFailed(now: at(tick))
        }
        XCTAssertEqual(Array(attempts.prefix(6)), [0, 5, 20, 50, 110, 170])
        XCTAssertLessThan(attempts.count, 65, "was one every 5 seconds: 720 an hour")
        XCTAssertFalse(policy.mayRetry(now: at(3_601)))
        policy.resetBackoff()
        XCTAssertTrue(policy.mayRetry(now: at(3_601)))
        XCTAssertEqual(policy.openFailed(now: at(3_601)), 5)
    }

    func testDictationResetsTheBackoff() {
        var policy = launched()
        policy.dictationEnded(now: at(0))
        for _ in 0..<6 { policy.openFailed(now: at(1)) }
        XCTAssertFalse(policy.mayRetry(now: at(30)))
        policy.dictationStarted(now: at(31))
        XCTAssertTrue(policy.mayRetry(now: at(32)))
    }

    func testStatusTitles() {
        let time: (Date) -> String = { _ in "12:25 AM" }
        XCTAssertEqual(MicrophoneStatus.warm(until: start).title(time: time), "Mic: Warm (until 12:25 AM)")
        XCTAssertEqual(MicrophoneStatus.released.title(time: time), "Mic: Idle (released)")
        XCTAssertEqual(MicrophoneStatus.off.title(time: time), "Mic: Off")
        XCTAssertTrue(MicrophoneStatus.warm(until: nil).canRelease)
        XCTAssertTrue(MicrophoneStatus.released.canWarmUp)
        XCTAssertFalse(MicrophoneStatus.off.canWarmUp)
    }

    func testVersion4SettingsMoveToTheWarmWindowOnce() throws {
        let json = #"{"settingsVersion": 4, "keepMicrophoneReady": false, "keepMicrophoneReadyMinutes": 0, "restoreClipboard": false}"#
        var settings = try JSONDecoder().decode(AppSettings.self, from: Data(json.utf8))
        XCTAssertTrue(SettingsMigration.apply(to: &settings))
        XCTAssertEqual(settings.settingsVersion, 5)
        XCTAssertTrue(settings.keepMicrophoneReady)
        XCTAssertEqual(settings.keepMicrophoneReadyMinutes, 15)
        XCTAssertTrue(settings.restoreClipboard)
        // Choosing "Never" afterwards sticks.
        settings.keepMicrophoneReadyMinutes = 0
        var again = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings))
        XCTAssertFalse(SettingsMigration.apply(to: &again))
        XCTAssertEqual(again.keepMicrophoneReadyMinutes, 0)
    }

    func testAChosenTimeLimitSurvivesTheMigration() throws {
        let json = #"{"settingsVersion": 4, "keepMicrophoneReady": false, "keepMicrophoneReadyMinutes": 30}"#
        var settings = try JSONDecoder().decode(AppSettings.self, from: Data(json.utf8))
        SettingsMigration.apply(to: &settings)
        XCTAssertEqual(settings.keepMicrophoneReadyMinutes, 30)
        XCTAssertFalse(settings.keepMicrophoneReady)
    }
}

final class SilenceDiagnosisTests: XCTestCase {
    func testPausedIPhoneIsNamed() {
        let result = SilenceDiagnosis.diagnose(peak: 0, duration: 3, isContinuity: true, releasedBeforeReady: false)
        XCTAssertEqual(result, .phonePaused)
        XCTAssertEqual(result.overlayText, "iPhone microphone is paused — resume it on your iPhone")
        // The pill never reached "listening", but the clip is long enough to be sure.
        XCTAssertEqual(SilenceDiagnosis.diagnose(peak: 0, duration: 3, isContinuity: true, releasedBeforeReady: true), .phonePaused)
    }

    func testOtherSilenceIsNotBlamedOnThePhone() {
        XCTAssertEqual(SilenceDiagnosis.diagnose(peak: 0, duration: 3, isContinuity: false, releasedBeforeReady: false), .noSpeech)
        XCTAssertEqual(SilenceDiagnosis.diagnose(peak: 0, duration: 0.8, isContinuity: true, releasedBeforeReady: true), .notReady)
        // A live iPhone microphone in a quiet room has a noise floor: nobody spoke, it is not paused.
        XCTAssertEqual(SilenceDiagnosis.diagnose(peak: 0.006, duration: 3, isContinuity: true, releasedBeforeReady: false), .phoneQuiet)
        XCTAssertEqual(SilenceDiagnosis.diagnose(peak: 0.002, duration: 1, isContinuity: false, releasedBeforeReady: true), .notReady)
    }
}

final class ReleaseTimingTests: XCTestCase {
    func testTailEndsEarlyOnlyWhenQuiet() {
        XCTAssertFalse(ReleaseTail.isFinished(elapsed: 0.1, recentPeak: 0, overallPeak: 0.5), "always waits for sound still on its way")
        XCTAssertTrue(ReleaseTail.isFinished(elapsed: 0.28, recentPeak: 0.004, overallPeak: 0.5))
        XCTAssertFalse(ReleaseTail.isFinished(elapsed: 0.28, recentPeak: 0.2, overallPeak: 0.5), "still talking")
        XCTAssertFalse(ReleaseTail.isFinished(elapsed: 0.28, recentPeak: 0.02, overallPeak: 0.1), "a quiet last word of a quiet speaker")
        XCTAssertFalse(ReleaseTail.isFinished(elapsed: 0.3, recentPeak: nil, overallPeak: 0))
        XCTAssertTrue(ReleaseTail.isFinished(elapsed: 0.45, recentPeak: 0.9, overallPeak: 0.9))
    }

    func testRecentPeakLooksOnlyAtTheEnd() {
        var samples = SampleAccumulator(maxSamples: 100)
        [Int16(16384), 0, 0, -8192, 0].withUnsafeBufferPointer { _ = samples.append($0) }
        XCTAssertEqual(samples.recentPeak(2), 0.25)
        XCTAssertEqual(samples.recentPeak(5), 0.5)
        XCTAssertNil(samples.recentPeak(6))
    }

    func testLogLineHasEveryStage() {
        var timings = StageTimings()
        timings.finalizeMs = 12.4; timings.asrMs = 500; timings.payloadBytes = 320_044; timings.audioSeconds = 10
        timings.insertMs = 8; timings.releaseToPasteMs = 1_234
        let line = timings.logLine
        for part in ["finalizeMs=12", "asrMs=500", "payloadBytes=320044", "audioSeconds=10.0", "cleanupMs=0", "insertMs=8", "releaseToPasteMs=1234"] {
            XCTAssertTrue(line.contains(part), part)
        }
    }

    func testUploadIsCompactSixteenKilohertzMono() {
        let wav = WAVEncoder.encode(samples: [Int16](repeating: 1, count: 16_000), sampleRate: 16_000)
        XCTAssertEqual(wav.count, 44 + 32_000, "one second of 16 kHz mono 16-bit audio plus the header")
    }

    func testSlowContextIsNotWaitedFor() async {
        let slow = Task<Int, Never> { try? await Task.sleep(nanoseconds: 2_000_000_000); return 1 }
        let started = Date()
        let late = await firstValue(of: slow, within: 0.05)
        XCTAssertNil(late)
        XCTAssertLessThan(Date().timeIntervalSince(started), 1)
        slow.cancel()
        let quick = await firstValue(of: Task<Int, Never> { 7 }, within: 1)
        XCTAssertEqual(quick, 7)
    }
}
