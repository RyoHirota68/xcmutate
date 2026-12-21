import Foundation
import Testing
@testable import SampleApp

/// bitwise and bitwise-assignment. BW5 is left with a gap in the test on purpose.
@MainActor
@Suite struct BitwiseCasesTests {
    @Test func bw1LowNibble() {
        #expect(BitwiseCases.lowNibble(0xAB) == 0x0B)
    }

    @Test func bw2Combine() {
        #expect(BitwiseCases.combine(0b0001, 0b0100) == 0b0101)
    }

    @Test func bw3Bit() {
        #expect(BitwiseCases.bit(3) == 8)
    }

    @Test func bw4Clearing() {
        #expect(BitwiseCases.clearing(0xFF, 0x0F) == 0xF0)
    }

    /// BW5: the same value on both sides, for which `|` and `&` agree
    @Test func bw5Merge() {
        #expect(BitwiseCases.merge(3, 3) == 3)
    }

    @Test func bw6FirstFlag() {
        #expect(BitwiseCases.firstFlag == 1)
    }

    @Test func bw7Pack() {
        #expect(BitwiseCases.pack(0x12, 0x34) == 0x1234)
    }
}
