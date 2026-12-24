@testable import MutatorCore
import Testing

@Suite("Operators: bitwise, bitwise-assignment")
struct BitwiseOperatorTests {
    private let options = GeneratorOptions(operators: [.bitwise, .bitwiseAssignment])

    private func changes(_ source: String) -> [String] {
        generate(source, options: options).mutants.map { "\($0.operator.rawValue) \($0.original) -> \($0.replacement)" }
    }

    @Test func swapsTheOperatorsAndRemovesComplement() {
        let source = """
        func f(_ a: UInt32, _ b: UInt32, _ n: UInt32) -> UInt32 {
            let x = (a & b) | (a << n) | (b >> n)
            let y = (a &<< n) & (b &>> n)
            return x ^ y ^ ~a
        }

        """
        #expect(changes(source) == [
            "bitwise & -> |", "bitwise | -> &", "bitwise << -> >>", "bitwise | -> &", "bitwise >> -> <<",
            "bitwise &<< -> &>>", "bitwise & -> |", "bitwise &>> -> &<<",
            "bitwise ~ -> ",
        ])
        let result = process(source, options: options)
        expectValidInstrumentation(result)
        #expect(result.mutants.first { $0.original == "~" }?.mutatedExpression == "a")
    }

    @Test func leavesXorAndTheOverflowOperatorsAlone() {
        // `^` targets are mostly equivalent where bits are known to be clear, and `&+` → `+` differs only on overflow
        let source = """
        func f(_ a: Int, _ b: Int) -> Int {
            var h = a ^ b
            h ^= a
            h &+= b
            h &-= 1
            return (h &+ a) &* (b &- 1)
        }

        """
        #expect(changes(source).isEmpty)
    }

    @Test func keepsTheShapeOfTheTree() {
        // `|` binds less tightly than `&`: the outer `|` of `a | b | c` becomes `(a | b) & c`, not `a | (b & c)`
        let source = """
        func f(_ a: UInt8, _ b: UInt8, _ c: UInt8) -> UInt8 { a | b | c }
        func g(_ a: UInt8, _ b: UInt8, _ c: UInt8) -> UInt8 { a | b & c }
        func h(_ a: UInt8, _ n: UInt8, _ c: UInt8) -> UInt8 { a << n | c }
        func k(_ a: UInt8, _ b: UInt8, _ c: UInt8) -> UInt8 { a & b & c }

        """
        let result = generate(source, options: options)
        let expressions = result.mutants.map(\.mutatedExpression)
        #expect(expressions.contains("(a | b) & c"))
        #expect(expressions.contains("a & (b & c)"))
        #expect(expressions.contains("(a << n) & c"))
        // `&` → `|` wraps its operands too, so that the replacement reads as the tree it is
        #expect(expressions.contains("(a & b) | c"))
        expectValidInstrumentation(process(source, options: options))
    }

    @Test func leavesProtocolCompositionsAlone() {
        let source = """
        protocol Service {}
        protocol Logging {}
        func register(_ type: Any.Type) {}
        func f(_ flags: UInt8) -> UInt8 {
            register((Service & Logging).self)
            register((Swift.Codable & Sendable & Logging).self)
            let types: [Any.Type] = [(any Service & Logging).self, (Service & any Logging).self]
            _ = types
            return flags & Self.mask
        }

        """
        #expect(changes(source) == ["bitwise & -> |"])
    }

    @Test func aCompositionNeedsATypeOnBothSidesOfAnAmpersand() {
        // A capitalized value on one side only, or `|` between two: values, mutated. Members are types only when
        // their own name and every base are capitalized.
        let source = """
        func f(_ a: UInt8, _ values: Values) -> UInt8 {
            let x = a & Mask
            let y = Mask & a
            let z = Low | High
            let p = Permissions.read & Permissions.write
            let q = values.Low & values.High
            let r = a & Mask & Other
            let s = Mask & a & Other
            return x | y
        }

        """
        #expect(changes(source) == [
            "bitwise & -> |", "bitwise & -> |", "bitwise | -> &", "bitwise & -> |", "bitwise & -> |",
            "bitwise & -> |", "bitwise & -> |", "bitwise & -> |", "bitwise & -> |", "bitwise | -> &",
        ])
    }

    @Test func doesNotShiftByZeroOrMutateConstants() {
        let source = """
        struct Style: OptionSet {
            let rawValue: Int
            static let bold = Style(rawValue: 1 << 0)
            static let italic = Style(rawValue: 1 << 1)
            static let all = Style(rawValue: (1 << 2 | 1 << 3) & ~0)
            static func shifted(_ flags: Int) -> Style { Style(rawValue: flags << 0x0 | flags << 1) }
        }
        func describe() -> String { "\\(1 << 1 | 1 << 2)" }

        """
        #expect(changes(source) == ["bitwise | -> &", "bitwise << -> >>"])
        // Right shifts by zero, and zeros written in binary and octal, are left alone too; a literal shifted by a
        // variable is not a constant
        let more = """
        func f(_ flags: Int, _ n: Int) -> Int { (flags >> 0) | (flags &>> 0) | (flags << 0b0) | (flags << 0o0) | (1 << n) }

        """
        #expect(changes(more) == ["bitwise | -> &", "bitwise | -> &", "bitwise | -> &", "bitwise | -> &", "bitwise << -> >>"])
    }

    @Test func compoundAssignmentsAreReplacedAsStatements() {
        let source = """
        func f(_ a: inout UInt8, _ b: UInt8, _ n: UInt8) {
            a &= b
            a |= b
            a <<= n
            a >>= n
            a &<<= n
            a &>>= n
            a <<= 0
        }

        """
        #expect(changes(source) == [
            "bitwise-assignment &= -> |=", "bitwise-assignment |= -> &=", "bitwise-assignment <<= -> >>=",
            "bitwise-assignment >>= -> <<=", "bitwise-assignment &<<= -> &>>=", "bitwise-assignment &>>= -> &<<=",
        ])
        let result = process(source, options: options)
        expectValidInstrumentation(result)
        #expect(result.mutants.allSatisfy { $0.operator.replacesStatement })
        #expect(result.instrumented.contains("if __xcmutate.isOn(0) { a |= b } else { a &= b }"))
    }

    @Test func areOffByDefaultAndHaveNames() {
        #expect(MutationOperator.disabledByDefault.isSuperset(of: [.bitwise, .bitwiseAssignment]))
        #expect(MutationOperator(rawValue: "bitwise") == .bitwise)
        #expect(MutationOperator(rawValue: "bitwise-assignment") == .bitwiseAssignment)
        #expect(generate("func f(_ a: Int) -> Int { a & 1 }\n", options: GeneratorOptions()).mutants.isEmpty)
        // The mutated value is not compared after the run: it is an operation
        let mutants = process("func f(_ a: Int, _ b: Int) -> Int { a | b }\n", options: options).mutants
        #expect(mutants.count == 1 && mutants.allSatisfy { InfectionObservation.mode(for: $0) == nil })
    }
}
