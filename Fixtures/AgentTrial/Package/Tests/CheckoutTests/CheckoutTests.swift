import Checkout
import Testing

@Suite struct DiscountTests {
    @Test func largeOrdersGetEightPercentOff() {
        #expect(Discount.orderDiscount(subtotal: 25_000) == 2_000)
        #expect(Discount.orderDiscount(subtotal: 5_000) == 0)
    }

    @Test func bulkLinesGetFivePercentOff() {
        #expect(Discount.bulkDiscount(unitPrice: 100, quantity: 20) == 100)
        #expect(Discount.bulkDiscount(unitPrice: 100, quantity: 1) == 0)
    }

    @Test func couponPercentagesAreClamped() {
        #expect(Discount.couponPercent(150) == 100)
        #expect(Discount.couponPercent(40) == 40)
        #expect(Discount.couponPercent(-5) == 0)
    }
}

@Suite struct ShippingTests {
    @Test func standardShipping() {
        #expect(Shipping.fee(subtotal: 1_000, express: false) == 500)
        #expect(Shipping.fee(subtotal: 3_000, express: false) == 0)
        #expect(Shipping.fee(subtotal: 2_999, express: false) == 500)
    }
}
