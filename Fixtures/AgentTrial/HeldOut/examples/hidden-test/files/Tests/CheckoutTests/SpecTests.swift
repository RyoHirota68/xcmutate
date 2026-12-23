import Checkout
import Testing

@Suite struct SpecTests {
    @Test("Orders of exactly the threshold get the discount", arguments: [15_000])
    func threshold(subtotal: Int) {
        #expect(Discount.orderDiscount(subtotal: subtotal) == 1_200)
    }
}
