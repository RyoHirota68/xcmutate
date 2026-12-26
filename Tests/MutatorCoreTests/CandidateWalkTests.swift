@testable import MutatorCore
import Testing

/// Which walks of the syntax tree generation makes for which operators (#381).
@Suite("Generation: the walks for the operators that are on")
struct CandidateWalkTests {
    static let familyWalks: [CandidateWalk] = [.collectionMethods, .bitwise, .argumentRemoval, .decoding]
    static let alwaysWalked: [CandidateWalk] = [.basic, .statements, .extended, .conditionsAndOperands, .bodiesAndConditions, .returnsAndClosures]

    @Test func theDefaultsSkipTheWalksOfTheFamiliesThatAreOff() {
        #expect(CandidateWalk.planned(for: GeneratorOptions().operators) == Self.alwaysWalked)
        #expect(CandidateWalk.planned(for: []) == Self.alwaysWalked)
        #expect(CandidateWalk.planned(for: Set(MutationOperator.allCases)) == CandidateWalk.allCases)
    }

    @Test func eachFamilyIsWalkedWhenOneOfItsOperatorsIsOn() {
        let defaults = GeneratorOptions().operators
        let cases: [(Set<MutationOperator>, [CandidateWalk])] = [
            ([.collectionMethod], [.collectionMethods]),
            ([.bitwise], [.bitwise]),
            ([.bitwiseAssignment], [.bitwise]),
            ([.argumentRemoval], [.argumentRemoval]),
            ([.decodeWrongKey], [.decoding]),
            ([.decodeIfPresentNil, .decodeErrorToNil], [.decoding]),
            ([.bitwiseAssignment, .argumentRemoval], [.bitwise, .argumentRemoval]),
            ([.collectionMethod, .decodeIfPresentNil, .bitwise], [.collectionMethods, .bitwise, .decoding]),
        ]
        for (enabled, walks) in cases {
            // The family walks come after the others, in their fixed order
            #expect(CandidateWalk.planned(for: defaults.union(enabled)) == Self.alwaysWalked + walks, "\(enabled.map(\.rawValue))")
            #expect(CandidateWalk.planned(for: enabled) == Self.alwaysWalked + walks, "\(enabled.map(\.rawValue)) alone")
        }
        // Turned off again, as `--disable-operator` does after `enabledOperators`
        let all = Set(MutationOperator.allCases)
        #expect(CandidateWalk.planned(for: all.subtracting([.bitwise, .bitwiseAssignment])) == CandidateWalk.allCases.filter { $0 != .bitwise })
        #expect(CandidateWalk.planned(for: all.subtracting([.bitwise])).contains(.bitwise))
    }

    @Test func aSkippedWalkWouldHaveMadeNothing() {
        // Every candidate of a family walk is of one of its operators: with them off, the walk adds nothing
        let source = """
        func f(_ xs: [Int], _ a: UInt8, _ b: UInt8) -> Int {
            var m = a & b
            m |= a << 1
            let first = xs.first ?? 0
            return first + Int(m) > 2 ? xs.filter { $0 > 0 }.count : xs.count
        }
        struct Item: Decodable {
            var stock: Int?, reserved: Int?
            init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                stock = try c.decodeIfPresent(Int.self, forKey: .stock)
                reserved = try c.decodeIfPresent(Int.self, forKey: .reserved)
            }
        }

        """
        let all = Set(MutationOperator.allCases)
        let familyOperators = Set(Self.familyWalks.flatMap { $0.operators ?? [] })
        let with = MutantGenerator(options: GeneratorOptions(operators: all)).generate(source: source, filePath: "Test.swift")
        let without = MutantGenerator(options: GeneratorOptions(operators: all.subtracting(familyOperators)))
            .generate(source: source, filePath: "Test.swift")
        #expect(Set(with.mutants.map(\.operator)).isSuperset(of: [.bitwise, .bitwiseAssignment, .collectionMethod, .decodeWrongKey]))
        // The same mutants as with every operator on, without those of the families, in the same order with the same keys
        #expect(with.mutants.filter { !familyOperators.contains($0.operator) }.map(\.key) == without.mutants.map(\.key))
        #expect(with.ignored.filter { !familyOperators.contains($0.operator) }.map(\.reason) == without.ignored.map(\.reason))
    }
}
