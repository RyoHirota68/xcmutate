import Checkout
import Testing

@Suite struct OverflowTests {
    // The multiplication overflows and traps: the test process ends without a result for this test.
    @Test func hugeLines() {
        #expect(Discount.bulkDiscount(unitPrice: Int.max, quantity: 10) > 0)
    }
}
