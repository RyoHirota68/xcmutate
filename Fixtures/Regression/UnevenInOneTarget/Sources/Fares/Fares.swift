/// Each function is evaluated unequally often by one test target (a value kept once per process) and evaluated in
/// every run by the other. AFareTests keeps a fare and checks discounts; BFareTests checks fares and keeps a discount.
public func fare(_ kilometres: Int) -> Int {
    if kilometres > 10 { return kilometres * 20 }
    return kilometres * 30
}

public func discount(_ price: Int) -> Int {
    price >= 100 ? price - 10 : price
}
