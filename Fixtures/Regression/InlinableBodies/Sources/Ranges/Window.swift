/// A half-open range of integers. Its public code is @inlinable: other modules compile it into their own code.
public struct Window: Sendable, Equatable {
    public let lower: Int
    public let upper: Int

    @inlinable
    public init(lower: Int, upper: Int) {
        self.lower = lower
        self.upper = upper
    }

    @inlinable
    public func contains(_ value: Int) -> Bool {
        value >= lower && value < upper
    }

    @inlinable
    public func clamped(_ value: Int) -> Int {
        if value < lower { return lower }
        if value >= upper { return upper - 1 }
        return value
    }

    @inlinable
    public var isEmpty: Bool { upper <= lower }

    /// Generic, with a closure: specialized in the module that calls it.
    @inlinable
    public func count<S: Sequence>(in values: S) -> Int where S.Element == Int {
        values.reduce(0) { contains($1) ? $0 + 1 : $0 }
    }

    @inlinable
    public var middle: Int { isEmpty ? lower : lower + Window.half(upper - lower) }

    /// Not @inlinable: its body stays in this module, and @inlinable code may call it.
    @usableFromInline
    static func half(_ width: Int) -> Int { width / 2 }

    /// Emitted into the clients only: still left out.
    @_alwaysEmitIntoClient
    public var width: Int { isEmpty ? 0 : upper - lower }
}

/// Not @inlinable: mutated as before.
public func describe(_ window: Window) -> String {
    window.isEmpty ? "empty" : "\(window.lower)..<\(window.upper)"
}
