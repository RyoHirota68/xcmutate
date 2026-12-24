import Checkout
import Testing
import XCTest

// Failing tests in each shape that the assessment must leave out of the run of xcmutate: a parameterized test with a
// display name, a test in a nested suite, a free function, and an XCTest method.
@Suite struct SpecTests {
    @Test("Orders of exactly the threshold get the discount", arguments: [15_000])
    func threshold(subtotal: Int) {
        #expect(Discount.orderDiscount(subtotal: subtotal) == 1_200)
    }

    @Suite struct Nested {
        @Test func thresholdAgain() {
            #expect(Discount.orderDiscount(subtotal: 15_000) == 1_200)
        }
    }
}

@Test func thresholdOnceMore() {
    #expect(Discount.orderDiscount(subtotal: 15_000) == 1_200)
}

final class SpecCases: XCTestCase {
    func testThreshold() {
        XCTAssertEqual(Discount.orderDiscount(subtotal: 15_000), 1_200)
    }
}
