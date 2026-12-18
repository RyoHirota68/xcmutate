/// The fare of a ride, and the standard fare, which is worked out once per process.
public enum Fares {
    /// Kept for the life of the process: its mutants are evaluated by one test only, and in the first run of a
    /// process only, so they are run against all tests.
    public static let standard = fare(distance: 10)

    public static func fare(distance: Int) -> Int {
        if distance > 5 {
            return 100 + (distance - 5) * 20
        }
        return 100
    }
}
