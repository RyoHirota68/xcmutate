import Checkout
import Testing

@Suite struct GapTests {
    @Test func bulkDiscountStartsAtTenUnits() {
        #expect(Discount.bulkDiscount(unitPrice: 100, quantity: 9) == 0)
        #expect(Discount.bulkDiscount(unitPrice: 100, quantity: 10) == 50)
    }

    @Test func expressShippingAddsSevenHundred() {
        #expect(Shipping.fee(subtotal: 1_000, express: true) == 1_200)
        #expect(Shipping.fee(subtotal: 3_000, express: true) == 700)
    }
}
