public enum Reader {
    /// The mutant that returns nil here crashes the test (a forced unwrap) before it removes its marker file.
    public static func parse(_ text: String) -> Int? {
        return Int(text)
    }

    /// No test looks at the boundary: `>=` instead of `>` survives.
    public static func isLarge(_ value: Int) -> Bool {
        return value > 100
    }
}
