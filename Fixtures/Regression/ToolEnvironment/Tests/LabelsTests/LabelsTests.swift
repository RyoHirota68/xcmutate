import Labels
import XCTest

final class ExpectedFailureTests: XCTestCase {
    func testTheMessageOfTheExpectedFailure() {
        XCTExpectFailure {
            $0.compactDescription == "failed - wrong: one item"
        }
        XCTFail("wrong: \(Labels.describe(1))")
    }
}

final class EmptyTotalTests: XCTestCase {
    // Reaches total, so the tool sees its mutants evaluated, but does not tell them apart from the original
    func testEmpty() {
        XCTAssertEqual(Labels.total([]), 0)
    }
}

final class SkippedOnCITests: XCTestCase {
    func testTotal() throws {
        // xcodebuild does not hand CI to the test process, so this test runs there; the regression script sets CI
        try XCTSkipIf(ProcessInfo.processInfo.environment["CI"] != nil)
        XCTAssertEqual(Labels.total([2, 3]), 5)
    }
}
