/// The fare of a trip. The tests use it only through values kept for the life of the process (`KeptFares`), so its
/// switches are evaluated in the first run of the tests in a process and not in a later one.
public func fare(_ kilometres: Int) -> Int {
    if kilometres > 10 {
        return kilometres * 20
    }
    return kilometres * 30
}
