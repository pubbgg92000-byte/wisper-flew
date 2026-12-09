import XCTest
@testable import OpenFlowCore

final class InputDeviceTests: XCTestCase {
    let jbl = AudioInputDevice(uid: "BT-JBL", name: "JBL Flip 4", isBluetooth: true)
    let buds = AudioInputDevice(uid: "BT-BUDS", name: "Skullcandy Earbuds", isBluetooth: true)

    func testNoChoiceFollowsSystemDefault() {
        XCTAssertEqual(InputDeviceResolution.resolve(preferredUID: nil, preferredName: nil, available: [jbl]), .systemDefault)
        XCTAssertEqual(InputDeviceResolution.resolve(preferredUID: "", preferredName: nil, available: [jbl]), .systemDefault)
        XCTAssertNil(InputDeviceResolution.systemDefault.uid)
    }

    func testConnectedChoiceIsUsed() {
        let r = InputDeviceResolution.resolve(preferredUID: "BT-BUDS", preferredName: "Skullcandy Earbuds", available: [jbl, buds])
        XCTAssertEqual(r, .device(buds))
        XCTAssertEqual(r.uid, "BT-BUDS")
        XCTAssertNil(r.note)
    }

    func testDisconnectedChoiceFallsBackAndSaysSo() {
        let r = InputDeviceResolution.resolve(preferredUID: "BT-BUDS", preferredName: "Skullcandy Earbuds", available: [jbl])
        XCTAssertEqual(r, .missing(name: "Skullcandy Earbuds"))
        XCTAssertNil(r.uid)
        XCTAssertEqual(r.note, "Skullcandy Earbuds isn’t connected — using the system default microphone.")
    }

    func testChoiceSurvivesSettingsRoundTripAndOldFilesDefaultToSystem() throws {
        var settings = AppSettings()
        settings.inputDeviceUID = "BT-BUDS"
        settings.inputDeviceName = "Skullcandy Earbuds"
        let decoded = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings))
        XCTAssertEqual(decoded.inputDeviceUID, "BT-BUDS")
        XCTAssertEqual(decoded.inputDeviceName, "Skullcandy Earbuds")
        let legacy = try JSONDecoder().decode(AppSettings.self, from: Data("{}".utf8))
        XCTAssertNil(legacy.inputDeviceUID)
    }
}
