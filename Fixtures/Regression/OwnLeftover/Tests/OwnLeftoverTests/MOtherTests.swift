import XCTest

/// Does not reach the mutant: with `--select-tests reach` the mutant's tests are narrowed to the two other suites, and
/// a survivor of them is run again against all tests (the recheck).
final class MOtherTests: XCTestCase {
    func testArithmetic() {
        XCTAssertEqual(2 + 2, 4)
    }
}
