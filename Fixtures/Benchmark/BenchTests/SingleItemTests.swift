import Testing
@testable import Bench

// The deliberately missing assertion: this test calls isSingleItem but checks nothing that tells `==` from `!=`.
// scripts/benchmark-xcmutate.sh turns the marked line into an assertion for its run "after the assertion".
struct SingleItemTests {
    @Test func singleItemOrder() {
        let order = Order(region: .domestic, itemCount: 1, couponCode: "")
        _ = Checkout.isSingleItem(order)
        // missing assertion (matched): #expect(Checkout.isSingleItem(order))
    }
}
