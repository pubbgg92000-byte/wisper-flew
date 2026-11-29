import XCTest
@testable import OpenFlowCore

final class DictationMicrophoneGateTests: XCTestCase {
    func testNoConnectedMicrophoneBlocksDictationAndExplainsHowToFixIt() {
        for count in [0, -1] {
            let decision = DictationMicrophoneGate.evaluate(connectedInputCount: count)
            XCTAssertFalse(decision.canRecord)
            XCTAssertEqual(decision.overlayMessage, "No microphone connected. Plug in or select one.")
            XCTAssertEqual(
                decision.statusMessage,
                "Microphone is not connected. Plug in a microphone or select one in System Settings → Sound → Input."
            )
            XCTAssertTrue(decision.opensSoundInputSettings)
        }
    }

    func testAnyConnectedMicrophoneAllowsDictation() {
        for count in [1, 2, 5] {
            let decision = DictationMicrophoneGate.evaluate(connectedInputCount: count)
            XCTAssertTrue(decision.canRecord, "A connected input must still start dictation")
            XCTAssertNil(decision.overlayMessage)
            XCTAssertNil(decision.statusMessage)
            XCTAssertFalse(decision.opensSoundInputSettings)
        }
    }

    func testDisconnectCopySaysWhyAndHowToReconnect() {
        XCTAssertEqual(DictationMicrophoneGate.disconnectedOverlayMessage, "Microphone disconnected")
        XCTAssertEqual(
            DictationMicrophoneGate.disconnectedStatusMessage,
            "Microphone disconnected. Plug it back in or select another mic."
        )
    }
}
