import XCTest
@testable import Fares

/// Computed on first use and then kept for the life of the process: the first run of the tests evaluates
/// `discount(_:)`, a later run in the same process does not.
enum KeptDiscount {
    static let largeOrder = discount(200)
}

final class BFareTests: XCTestCase {
    func testLongTrip() { XCTAssertEqual(fare(20), 400) }
    func testVeryLongTrip() { XCTAssertEqual(fare(30), 600) }
    func testLargeOrderIsKept() { XCTAssertEqual(KeptDiscount.largeOrder, 190) }
}
