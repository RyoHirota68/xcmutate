import XCTest
@testable import Fares

/// Computed on first use and then kept for the life of the process: the first run of the tests evaluates `fare(_:)`,
/// a later run in the same process does not.
enum KeptFare {
    static let shortTrip = fare(5)
}

final class AFareTests: XCTestCase {
    func testShortTripIsKept() { XCTAssertEqual(KeptFare.shortTrip, 150) }
    func testDiscountAboveThreshold() { XCTAssertEqual(discount(150), 140) }
    func testNoDiscountBelowThreshold() { XCTAssertEqual(discount(50), 50) }
}
