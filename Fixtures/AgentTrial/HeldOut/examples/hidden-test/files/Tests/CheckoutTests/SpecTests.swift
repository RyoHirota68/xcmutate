import Checkout
import Testing

@Suite struct SpecTests {
    @Test func ordersOfExactlyTheThresholdGetTheDiscount() {
        #expect(Discount.orderDiscount(subtotal: 15_000) == 1_200)
    }
}
