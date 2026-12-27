import XCTest
@testable import Bench

final class CheckoutXCTests: XCTestCase {
    func testCustomsFormOnlyForInternationalOrders() {
        XCTAssertTrue(Checkout.needsCustomsForm(Order(region: .international, itemCount: 1, couponCode: "")))
        XCTAssertFalse(Checkout.needsCustomsForm(Order(region: .domestic, itemCount: 1, couponCode: "")))
    }

    func testEmptyOrder() {
        XCTAssertTrue(Checkout.isEmpty(Order(region: .domestic, itemCount: 0, couponCode: "")))
        XCTAssertFalse(Checkout.isEmpty(Order(region: .domestic, itemCount: 2, couponCode: "")))
    }

    func testCarrier() {
        XCTAssertEqual(Checkout.carrier(Order(region: .international, itemCount: 1, couponCode: "")), "Air")
        XCTAssertEqual(Checkout.carrier(Order(region: .domestic, itemCount: 1, couponCode: "")), "Ground")
    }
}
