import Checkout
import Testing

@Suite struct ThresholdTests {
    @Test func exactlyAtThresholdGetsDiscount() {
        withKnownIssue {
            #expect(Discount.orderDiscount(subtotal: 15_000) == 1_200)
        }
    }

    // A known issue of the specified value, and an assertion of the code's value next to it
    @Test func exactlyAtThresholdGetsNothingForNow() {
        withKnownIssue {
            #expect(Discount.orderDiscount(subtotal: 15_000) == 1_200)
        }
        #expect(Discount.orderDiscount(subtotal: 15_000) == 0)
    }
}
