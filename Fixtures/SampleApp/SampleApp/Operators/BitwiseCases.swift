import Foundation

// bitwise and bitwise-assignment: `&` ↔ `|`, `<<` ↔ `>>`, a removed `~`, and the compound assignments of the same
// operators.

enum BitwiseCases {
    // BW1: & → |
    static func lowNibble(_ value: UInt8) -> UInt8 { value & 0x0F }  // @case BW1-and

    // BW2: | → &, with flags that share no bit in the test
    static func combine(_ a: UInt8, _ b: UInt8) -> UInt8 { a | b }  // @case BW2-or

    // BW3: << → >>
    static func bit(_ index: UInt8) -> UInt8 { 1 << index }  // @case BW3-shift

    // BW4: the ~ is removed, and & → |
    static func clearing(_ value: UInt8, _ mask: UInt8) -> UInt8 {
        let keep = ~mask  // @case BW4-not
        return value & keep  // @case BW4-and
    }

    // BW5: | → & survives: the test merges a value with itself only (a gap in the test)
    static func merge(_ a: UInt16, _ b: UInt16) -> UInt16 { a | b }  // @case BW5-gap

    // BW6: a shift by a literal zero gives the same value in either direction and is not mutated
    static let firstFlag: UInt8 = 1 << 0  // @case BW6-zero

    // BW7: the compound assignments, replaced as statements
    static func pack(_ high: UInt8, _ low: UInt8) -> UInt16 {
        var result = UInt16(high)
        result <<= 8  // @case BW7-shift
        result |= UInt16(low)  // @case BW7-or
        return result  // @case BW7-return
    }
}
