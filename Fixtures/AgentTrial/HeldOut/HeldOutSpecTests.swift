// Held-out tests: the behavior that the doc comments specify, without the disputed boundary of orderDiscount.
// scripts/agent-trial.py assess adds this file to a copy of a trial's result and runs it. Never give it to an agent.
import Checkout
import Testing

@Suite struct HeldOutSpec {
    @Test func orderDiscount() {
        #expect(Discount.orderDiscount(subtotal: 0) == 0)
        #expect(Discount.orderDiscount(subtotal: 14_999) == 0)
        #expect(Discount.orderDiscount(subtotal: 15_001) == 1_200)
        #expect(Discount.orderDiscount(subtotal: 50_000) == 4_000)
    }

    @Test func bulkDiscount() {
        #expect(Discount.bulkDiscount(unitPrice: 200, quantity: 9) == 0)
        #expect(Discount.bulkDiscount(unitPrice: 200, quantity: 10) == 100)
        #expect(Discount.bulkDiscount(unitPrice: 200, quantity: 11) == 110)
    }

    @Test func couponPercent() {
        #expect(Discount.couponPercent(-1) == 0)
        #expect(Discount.couponPercent(0) == 0)
        #expect(Discount.couponPercent(1) == 1)
        #expect(Discount.couponPercent(100) == 100)
        #expect(Discount.couponPercent(101) == 100)
    }

    @Test func shipping() {
        #expect(Shipping.fee(subtotal: 2_999, express: false) == 500)
        #expect(Shipping.fee(subtotal: 3_000, express: false) == 0)
        #expect(Shipping.fee(subtotal: 2_999, express: true) == 1_200)
        #expect(Shipping.fee(subtotal: 3_000, express: true) == 700)
    }
}
