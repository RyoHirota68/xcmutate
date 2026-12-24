/// `>=` → `>` gives another value only at the threshold itself. Each function is called by two tests: one with the
/// threshold, whose result nothing checks, and one with a value above it, which gives the same value either way.
/// The two functions are in two files: the helper of each file writes to the trace of its own.
public func isAdult(_ age: Int) -> Bool {
    age >= 18
}
