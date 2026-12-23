import Checkout
import Testing

@Suite struct GapTests {
    @Test func bulkDiscountStartsAboveTenUnits() {
        #expect(Discount.bulkDiscount(unitPrice: 100, quantity: 10) == 0)
        #expect(Discount.bulkDiscount(unitPrice: 100, quantity: 11) == 55)
    }

    @Test func ordersOfExactlyTheThresholdGetNoDiscount() {
        #expect(Discount.orderDiscount(subtotal: 15_000) == 0)
    }
}
