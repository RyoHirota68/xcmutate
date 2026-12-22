import FlakyOutsideReach
import XCTest

/// The tests that reach `discount`. Each of them runs both branches, so that every switch of `discount` is reached
/// by two tests and its mutants are narrowed to this suite without shared processes too. Neither is at the boundary.
final class ADiscountTests: XCTestCase {
    func testOrdersFarFromTheThreshold() {
        XCTAssertEqual(discount(for: 500), 10)
        XCTAssertEqual(discount(for: 5), 0)
    }

    func testOtherOrdersFarFromTheThreshold() {
        XCTAssertEqual(discount(for: 1000), 10)
        XCTAssertEqual(discount(for: 0), 0)
    }
}
