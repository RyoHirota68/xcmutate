/// The discount for an order. Its tests (`ADiscountTests`) check orders well above the threshold and well below
/// it, so a change of the boundary is not detected.
public func discount(for total: Int) -> Int {
    if total >= 100 {
        return 10
    }
    return 0
}
