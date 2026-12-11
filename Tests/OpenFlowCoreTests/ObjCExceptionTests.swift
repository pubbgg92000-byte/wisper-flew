import XCTest
import OpenFlowObjC

final class ObjCExceptionTests: XCTestCase {
    func testAnObjectiveCExceptionBecomesAnError() {
        var error: NSError?
        let ok = OpenFlowTryObjC({
            NSException(name: .invalidArgumentException, reason: "Failed to create tap due to format mismatch", userInfo: nil).raise()
        }, &error)
        XCTAssertFalse(ok)
        XCTAssertEqual(error?.localizedDescription, "Failed to create tap due to format mismatch")
    }

    func testNormalCodeRunsAndReportsSuccess() {
        var ran = false
        var error: NSError?
        XCTAssertTrue(OpenFlowTryObjC({ ran = true }, &error))
        XCTAssertTrue(ran)
        XCTAssertNil(error)
    }
}
