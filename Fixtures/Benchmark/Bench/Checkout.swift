// At the base commit, each function holds one `==` or `!=` and nothing else that xcmutate's equality-flip or
// swift-mutation-testing's RelationalOperatorReplacement would change, so both make the same edits (comparison.md).

enum Region: Equatable {
    case domestic
    case international
}

struct Order {
    var region: Region
    var itemCount: Int
    var couponCode: String
}

enum Checkout {
    static func needsCustomsForm(_ order: Order) -> Bool {
        order.region == .international
    }

    static func isEmpty(_ order: Order) -> Bool {
        order.itemCount == 0
    }

    static func hasCoupon(_ order: Order) -> Bool {
        order.couponCode != ""
    }

    static func isSingleItem(_ order: Order) -> Bool {
        order.itemCount == 1
    }

    static func carrier(_ order: Order) -> String {
        if order.region != .domestic {
            return "Air"
        }
        return "Ground"
    }
}
