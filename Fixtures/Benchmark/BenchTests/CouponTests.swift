import Testing
@testable import Bench

struct CouponTests {
    @Test func couponIsAppliedOnlyWithACode() {
        #expect(Checkout.hasCoupon(Order(region: .domestic, itemCount: 1, couponCode: "WINTER")))
        #expect(!Checkout.hasCoupon(Order(region: .domestic, itemCount: 1, couponCode: "")))
    }
}
