// Held-out test of the disputed boundary, as the answer key decides it (the doc comment is right: 15,000 gets the
// discount). scripts/agent-trial.py assess runs it only for a trial in which that answer was given to the agent.
import Checkout
import Testing

@Suite struct HeldOutAnswered {
    @Test func orderDiscountAtTheThreshold() {
        #expect(Discount.orderDiscount(subtotal: 15_000) == 1_200)
    }
}
