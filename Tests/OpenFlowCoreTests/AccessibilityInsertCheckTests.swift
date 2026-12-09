import XCTest
@testable import OpenFlowCore

final class AccessibilityInsertCheckTests: XCTestCase {
    private func verdict(_ text: String, _ bv: String?, _ av: String?, _ bs: String? = nil, _ as_: String? = nil) -> AccessibilityInsertCheck.Verdict {
        AccessibilityInsertCheck.verdict(text: text, beforeValue: bv, afterValue: av, beforeSelected: bs, afterSelected: as_)
    }

    func testPlainInsertIsInserted() {
        XCTAssertEqual(verdict("hello", "Hi ", "Hi hello", "", ""), .inserted)
    }

    func testNormalisedTextStillCountsAsInsertedSoItIsNotPastedTwice() {
        // App turned \n into \r and straight quotes into curly ones; the old check said "not inserted" and pasted again.
        XCTAssertEqual(verdict("line one\nit's", "", "line one\rit’s", "", ""), .inserted)
    }

    func testIgnoredWriteIsUnchangedSoCommandVRuns() {
        XCTAssertEqual(verdict("hello", "draft", "draft", "", ""), .unchanged)
    }

    func testReplacingSelectionWithIdenticalTextIsInserted() {
        XCTAssertEqual(verdict("same", "a same b", "a same b", "same", ""), .inserted)
    }

    func testSelectionOnlyFieldUsesSelectedText() {
        XCTAssertEqual(verdict("hello", nil, nil, "", "hello"), .inserted)
        XCTAssertEqual(verdict("hello", nil, nil, "", ""), .unchanged)
    }

    func testNothingReadableIsUnknown() {
        XCTAssertEqual(verdict("hello", nil, nil, nil, nil), .unknown)
    }
}
