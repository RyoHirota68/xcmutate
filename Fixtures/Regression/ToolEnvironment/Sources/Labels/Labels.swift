public enum Labels {
    /// Tested only through the message of a failure that a test expects with an issue matcher.
    public static func describe(_ count: Int) -> String {
        if count == 1 { return "one item" }
        return "\(count) items"
    }

    /// Tested only by a test that skips itself when CI is set in its environment.
    public static func total(_ values: [Int]) -> Int {
        var sum = 0
        for value in values { sum += value }
        return sum
    }
}
