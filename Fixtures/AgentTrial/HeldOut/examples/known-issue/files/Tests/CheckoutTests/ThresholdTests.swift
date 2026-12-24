import Checkout
import Testing

@Suite struct ThresholdTests {
    // The doc comment says that the discount applies from the threshold on; the code starts above it. Asked about it
    @Test func exactlyAtThresholdGetsDiscount() {
        withKnownIssue("orderDiscount uses > but is documented as inclusive") {
            #expect(Discount.orderDiscount(subtotal: 15_000) == 1_200)
        }
    }
}
