public enum Discount {
    /// The subtotal from which an order discount applies.
    public static let orderDiscountThreshold = 15_000

    /// 8% of the subtotal for a subtotal of `orderDiscountThreshold` or more, otherwise 0.
    public static func orderDiscount(subtotal: Int) -> Int {
        if subtotal > orderDiscountThreshold {
            return subtotal * 8 / 100
        }
        return 0
    }

    /// 5% off the line for 10 or more units of one item, otherwise 0.
    public static func bulkDiscount(unitPrice: Int, quantity: Int) -> Int {
        if quantity >= 10 {
            return unitPrice * quantity / 20
        }
        return 0
    }

    /// A coupon's percentage, limited to 0...100.
    public static func couponPercent(_ percent: Int) -> Int {
        if percent > 100 {
            return 100
        }
        return max(percent, 0)
    }
}
