import Ranges

/// A module that uses the library; it has @inlinable code of its own that calls the library's.
public enum Grades {
    public static let pass = Window(lower: 50, upper: 101)

    @inlinable
    public static func passed(_ score: Int) -> Bool {
        Window(lower: 50, upper: 101).contains(score)
    }

    public static func passing(_ scores: [Int]) -> Int {
        pass.count(in: scores)
    }

    public static func normalized(_ score: Int) -> Int {
        Window(lower: 0, upper: 101).clamped(score)
    }

    public static func label(_ scores: [Int]) -> String {
        let window = Window(lower: scores.min() ?? 0, upper: (scores.max() ?? 0) + 1)
        return "\(describe(window)), middle \(window.middle), width \(window.width)"
    }
}
