/// Bodies that are one `#if` block with one expression in each clause: that expression is the implicit return of the
/// clause the compiler keeps. Its removal was a mutant, and without it the function had no return, so every mutant of
/// the function was a CompileError (#688). The second function nests the `#if`.
public func measured(_ value: Int) -> Int {
    #if os(iOS)
    doubled(value)
    #else
    doubled(value > 0 ? value : 100)
    #endif
}

public func measuredNested(_ value: Int) -> Int {
    #if os(iOS)
    doubled(value)
    #else
    #if os(macOS)
    doubled(value == 1 ? 50 : value)
    #else
    doubled(value)
    #endif
    #endif
}

func doubled(_ value: Int) -> Int { value * 2 }
