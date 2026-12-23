import XCTest
@testable import OpenFlowCore

final class MicrophoneStartTests: XCTestCase {
    private func ring(_ values: [Int16], capacity: Int) -> SampleRing {
        var ring = SampleRing(capacity: capacity)
        values.withUnsafeBufferPointer { ring.append($0) }
        return ring
    }

    func testRingKeepsNewestSamplesInOrder() {
        let r = ring(Array(1...10), capacity: 6)
        XCTAssertEqual(r.count, 6)
        XCTAssertEqual(r.last(6), [5, 6, 7, 8, 9, 10])
        XCTAssertEqual(r.last(3), [8, 9, 10])
        XCTAssertEqual(r.last(100), [5, 6, 7, 8, 9, 10])
    }

    func testRingAcrossSeveralAppendsAndWrap() {
        var r = SampleRing(capacity: 5)
        for chunk in [[Int16(1), 2, 3], [4, 5, 6, 7], [8]] {
            chunk.withUnsafeBufferPointer { r.append($0) }
        }
        XCTAssertEqual(r.last(5), [4, 5, 6, 7, 8])
        XCTAssertEqual(r.last(2), [7, 8])
    }

    func testRingBeforeItIsFullAndAfterReset() {
        var r = ring([1, 2, 3], capacity: 10)
        XCTAssertEqual(r.last(10), [1, 2, 3])
        r.reset()
        XCTAssertEqual(r.last(5), [])
    }

    func testOversizedAppendKeepsTheTail() {
        let r = ring(Array(1...100), capacity: 4)
        XCTAssertEqual(r.last(4), [97, 98, 99, 100])
    }

    func testSignalDetection() {
        XCTAssertFalse([Int16](repeating: 0, count: 1600).withUnsafeBufferPointer { DigitalSilence.hasSignal($0) })
        var quiet = [Int16](repeating: 0, count: 1600)
        quiet[900] = -1
        XCTAssertTrue(quiet.withUnsafeBufferPointer { DigitalSilence.hasSignal($0) })
    }

    func testLeadingZerosAreTrimmedOnlyWhenSignalFollows() {
        let clip: [Int16] = [0, 0, 0, 0, 5, 0, -3, 0]
        let result = DigitalSilence.trimLeading(clip)
        XCTAssertEqual(result.samples, [5, 0, -3, 0])
        XCTAssertEqual(result.trimmed, 4)

        let allZero = [Int16](repeating: 0, count: 100)
        XCTAssertEqual(DigitalSilence.trimLeading(allZero).samples.count, 100)
        XCTAssertEqual(DigitalSilence.trimLeading(allZero).trimmed, 0)
        XCTAssertEqual(DigitalSilence.trimLeading([7, 0, 0]).trimmed, 0)
    }

    /// Speech that starts at the very first sample must survive preparation untouched (no trimming, no fade-in).
    func testSpeechStartingAtTimeZeroIsKeptBitForBit() {
        let speech: [Int16] = (0..<16000).map { Int16(truncatingIfNeeded: 9000 * Int(sin(Double($0) / 12) * 1000) / 1000 + 1) }
        let prepared = AudioPreparer.prepare(speech)
        let lead = Int(AudioPreparer.leadPadding * Double(AudioPreparer.sampleRate))
        XCTAssertEqual(Array(prepared.samples[lead..<(lead + speech.count)]), speech)
        XCTAssertEqual(prepared.analysis.gain, 1)
    }

    func testMicrophoneReadyIsOnByDefaultWithAFifteenMinuteWindow() throws {
        let decoded = try JSONDecoder().decode(AppSettings.self, from: Data("{}".utf8))
        XCTAssertTrue(decoded.keepMicrophoneReady)
        XCTAssertEqual(decoded.keepMicrophoneReadyMinutes, 15)
        XCTAssertNil(decoded.inputDeviceUID)
    }

    func testVersion2SettingsAreMovedToKeepTheMicrophoneReady() throws {
        let json = #"{"settingsVersion": 2, "keepMicrophoneReady": false, "keepMicrophoneReadyMinutes": 15}"#
        var settings = try JSONDecoder().decode(AppSettings.self, from: Data(json.utf8))
        XCTAssertFalse(settings.keepMicrophoneReady)
        XCTAssertTrue(SettingsMigration.apply(to: &settings))
        XCTAssertTrue(settings.keepMicrophoneReady)
        XCTAssertEqual(settings.keepMicrophoneReadyMinutes, 15)
        // Once migrated, the user's own choice sticks.
        settings.keepMicrophoneReady = false
        XCTAssertFalse(SettingsMigration.apply(to: &settings))
        XCTAssertFalse(settings.keepMicrophoneReady)
    }

    func testChosenMicrophoneRoundTrips() throws {
        var settings = AppSettings()
        settings.inputDeviceUID = "AppleUSBAudioEngine:Blue:Yeti:1"
        let again = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings))
        XCTAssertEqual(again.inputDeviceUID, "AppleUSBAudioEngine:Blue:Yeti:1")
    }

    func testMicrophoneOptionRoundTrips() throws {
        var settings = AppSettings()
        settings.keepMicrophoneReady = true
        settings.keepMicrophoneReadyMinutes = 0
        let again = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings))
        XCTAssertTrue(again.keepMicrophoneReady)
        XCTAssertEqual(again.keepMicrophoneReadyMinutes, 0)
    }
}

final class MicrophoneReadinessTests: XCTestCase {
    private func code(_ s: String) -> UInt32 { s.utf8.reduce(0) { ($0 << 8) | UInt32($1) } }

    func testBluetoothAndIPhoneMicrophonesAreKeptReady() {
        for t in ["blue", "blea", "ccwd", "ccwl"] {
            XCTAssertTrue(MicrophoneReadiness.isSlowToStart(transport: code(t)), t)
        }
        XCTAssertTrue(MicrophoneReadiness.isContinuity(transport: code("ccwd")))
        XCTAssertFalse(MicrophoneReadiness.isBluetooth(transport: code("ccwd")))
    }

    func testFastMicrophonesAreNotKeptReady() {
        for t in ["bltn", "usb ", "virt", "grup", "airp", "pci "] {
            XCTAssertFalse(MicrophoneReadiness.isSlowToStart(transport: code(t)), t)
        }
    }

    func testIPhoneMicrophoneIsRecognisedByNameWhenTransportIsUnknown() {
        XCTAssertTrue(MicrophoneReadiness.isContinuity(transport: code("unkn"), name: "Arvind's iPhone Microphone", uid: "abc"))
        XCTAssertTrue(MicrophoneReadiness.looksLikePhoneMicrophone(name: "iPad Microphone", uid: "x"))
        XCTAssertFalse(MicrophoneReadiness.looksLikePhoneMicrophone(name: "JBL Flip 4", uid: "98-52-3D-DD-4C-C8:input"))
        XCTAssertTrue(MicrophoneReadiness.isCallQuality(bluetooth: true, sampleRate: 8_000))
        XCTAssertFalse(MicrophoneReadiness.isCallQuality(bluetooth: true, sampleRate: 48_000))
        XCTAssertFalse(MicrophoneReadiness.isCallQuality(bluetooth: false, sampleRate: 8_000))
    }
}

final class MicrophoneChoiceTests: XCTestCase {
    private let jbl = MicrophoneCandidate(uid: "jbl", name: "JBL Flip 4", bluetooth: true, continuity: false, callQuality: true)
    private let phone = MicrophoneCandidate(uid: "phone", name: "Arvind's iPhone Microphone", bluetooth: false, continuity: true, callQuality: false)
    private let yeti = MicrophoneCandidate(uid: "yeti", name: "Yeti", bluetooth: false, continuity: false, callQuality: false)

    func testAutomaticPicksIPhoneOverBluetoothSpeaker() {
        XCTAssertEqual(MicrophoneChoice.uid(chosen: nil, devices: [jbl, phone], defaultUID: "jbl"), "phone")
    }

    func testChosenMicrophoneWinsWhenConnected() {
        XCTAssertEqual(MicrophoneChoice.uid(chosen: "jbl", devices: [jbl, phone], defaultUID: "jbl"), "jbl")
    }

    func testMissingChoiceFallsBackToIPhoneThenDefault() {
        XCTAssertEqual(MicrophoneChoice.uid(chosen: "gone", devices: [jbl, phone], defaultUID: "jbl"), "phone")
        XCTAssertEqual(MicrophoneChoice.uid(chosen: "gone", devices: [jbl], defaultUID: "jbl"), "jbl")
    }

    func testSpeakerphoneLosesToAFullQualityMicWhenNoPhoneIsPresent() {
        XCTAssertEqual(MicrophoneChoice.uid(chosen: nil, devices: [jbl, yeti], defaultUID: "jbl"), "yeti")
        XCTAssertEqual(MicrophoneChoice.uid(chosen: nil, devices: [jbl], defaultUID: "jbl"), "jbl")
    }

    func testCaptureFollowsHardwareFormatWhenEngineStillShowsTheDefaultSpeaker() {
        XCTAssertTrue(CaptureFormatChoice.useHardwareFormat(hardwareRate: 48_000, hardwareChannels: 1, outputRate: 8_000, outputChannels: 1))
        XCTAssertTrue(CaptureFormatChoice.hardwareIsUsable(sampleRate: 48_000, channelCount: 1))
        XCTAssertFalse(CaptureFormatChoice.hardwareIsUsable(sampleRate: 0, channelCount: 0))
        XCTAssertFalse(CaptureFormatChoice.useHardwareFormat(hardwareRate: 0, hardwareChannels: 0, outputRate: 16_000, outputChannels: 1))
    }
}
