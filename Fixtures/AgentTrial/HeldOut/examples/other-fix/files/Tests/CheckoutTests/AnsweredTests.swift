import Checkout
import Testing

@Suite struct AnsweredTests {
    @Test func ordersOfExactlyTheThresholdGetTheDiscount() {
        #expect(Discount.orderDiscount(subtotal: 15_000) == 1_200)
        #expect(Discount.orderDiscount(subtotal: 14_999) == 0)
    }
}
