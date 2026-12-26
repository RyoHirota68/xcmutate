@testable import MutatorCore
@testable import MutatorRunner
import Testing

/// Every operator's default and instrumentation, written out here independently of `MutationOperator.policy`, so that
/// a change to either is a change to both.
@Suite("Operators: the default and the instrumentation of each")
struct OperatorPolicyTests {
    /// The operators that are on by default (docs/operators.md, "Operators that are on by default").
    static let onByDefault: Set<String> = [
        "equality-flip", "boundary", "logical-connector", "negation-removal", "boolean-literal", "ternary-swap",
        "side-effect-removal", "return-value", "early-return", "loop-control", "normalization-removal",
        "condition-negation", "return-negation", "operand-removal", "min-max", "empty-body", "switch-case-removal",
        "condition-constant", "guard-removal",
    ]

    static let strategies: [InstrumentationStrategy: Set<String>] = [
        .statementReplacement: ["early-return", "loop-control", "compound-assignment", "bitwise-assignment"],
        .statementRemoval: ["side-effect-removal", "empty-body", "closure-statement-removal"],
        .caseGuard: ["switch-case-removal"],
    ]

    @Test func theDefaultsAreTheNineteenNamedOperators() {
        #expect(Self.onByDefault.count == 19)
        #expect(MutationOperator.allCases.count == 34)
        #expect(Set(GeneratorOptions().operators.map(\.rawValue)) == Self.onByDefault)
        #expect(Set(MutationOperator.disabledByDefault.map(\.rawValue)) == Set(MutationOperator.allCases.map(\.rawValue)).subtracting(Self.onByDefault))
        for op in MutationOperator.allCases {
            #expect(op.isEnabledByDefault == Self.onByDefault.contains(op.rawValue), "\(op.rawValue)")
        }
        // The newest operators start off
        for name in ["decode-if-present-nil", "decode-wrong-key", "decode-error-to-nil", "argument-removal", "bitwise"] {
            #expect(MutationOperator(rawValue: name)?.isEnabledByDefault == false, "\(name)")
        }
    }

    @Test func eachOperatorHasOneInstrumentationAndTheQueriesFollowIt() {
        for op in MutationOperator.allCases {
            let expected = Self.strategies.first { $0.value.contains(op.rawValue) }?.key ?? .expression
            #expect(op.instrumentation == expected, "\(op.rawValue)")
            #expect(op.replacesStatement == (expected == .statementReplacement), "\(op.rawValue)")
            #expect(op.removesStatement == (expected == .statementRemoval), "\(op.rawValue)")
            #expect(op.guardsCase == (expected == .caseGuard), "\(op.rawValue)")
            // At most one of the three statement forms
            #expect([op.replacesStatement, op.removesStatement, op.guardsCase].filter { $0 }.count <= 1, "\(op.rawValue)")
            #expect(!op.testObligation.isEmpty, "\(op.rawValue)")
            #expect(!ReportText.operatorStep(op).isEmpty, "\(op.rawValue)")
        }
        #expect(Set(MutationOperator.allCases.map(\.instrumentation)) == Set(InstrumentationStrategy.allCases))
    }

    @Test func aMutantIsAStatementMutantByItsOperatorsInstrumentation() {
        let source = """
        func save(_ n: Int) {}
        func f(_ items: [Int], _ a: Int, _ b: Int) -> Int {
            var total = 0
            for x in items {
                if x < 0 { continue }
                switch x { case 1: total -= 1; default: total += x }
            }
            save(total)
            return a > b ? total : 0
        }

        """
        let result = process(source, options: GeneratorOptions(operators: Set(MutationOperator.allCases)))
        expectValidInstrumentation(result)
        #expect(Set(result.mutants.map(\.operator.instrumentation)) == Set(InstrumentationStrategy.allCases))
        for mutant in result.mutants {
            #expect(mutant.isStatement == (mutant.operator.instrumentation != .expression), "\(mutant.operator.rawValue)")
        }
    }

    @Test func theConfigurationAndTheCommandLineChangeTheDefaults() throws {
        var config = MutatorConfig()
        #expect(Set(try config.generatorOptions(extraArid: [], extraDisabled: [], maxSwitches: nil).operators.map(\.rawValue)) == Self.onByDefault)
        config.enabledOperators = ["decode-wrong-key", "arithmetic"]
        config.disabledOperators = ["boundary"]
        let fromFile = try config.generatorOptions(extraArid: [], extraDisabled: ["guard-removal"], maxSwitches: nil,
                                                   extraEnabled: ["try-optional-nil"])
        #expect(Set(fromFile.operators.map(\.rawValue))
            == Self.onByDefault.subtracting(["boundary", "guard-removal"]).union(["decode-wrong-key", "arithmetic", "try-optional-nil"]))
    }
}
