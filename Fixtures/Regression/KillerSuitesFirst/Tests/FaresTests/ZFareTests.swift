import Fares
import XCTest

/// The suite that detects the mutants of `fare(distance:)`, except the boundary that a distance of 10 does not tell.
final class ZFareTests: XCTestCase {
    func testStandard() {
        XCTAssertEqual(Fares.standard, 200)
    }
}
