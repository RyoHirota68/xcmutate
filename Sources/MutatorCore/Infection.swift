import SwiftParser
import SwiftSyntax

/// Whether the value of a mutated expression ever differed from the original value while the tests ran
/// ("infection" in the terms of weak mutation testing).
///
/// The tool learns it in one more run of the tests, made after every verdict and with every mutant off: the switch of
/// an observed mutant evaluates the mutated expression next to the original one and records whether the two values
/// differ. Up to the first evaluation in which they differ, a run with the mutant on behaves as a run without mutants
/// does, so that run answers the question for the run of the mutant as well. Nothing that decides a verdict comes
/// after it; the mutated expression is evaluated only when that run asks for it.
///
/// A mutant is observed only when evaluating its mutated expression one more time can neither change the program nor
/// stop it: the expression consists of names, member accesses, literals, comparisons, Boolean connectors, `!`,
/// optional chaining and `min` / `max`, with no call (other than those two), subscript, force unwrap, `try`, `await`,
/// arithmetic or closure, and it evaluates nothing that the original may skip (so not `&&` ↔ `||`, and an operand
/// removal only when what is left is a constant or the left operand). Mutants whose mutated value is always different from the original (`==` ↔ `!=`, a removed
/// or added `!`, a flipped Boolean literal) need no evaluation: reaching them is infecting them.
public enum InfectionObservation {
    public enum Mode: Sendable, Equatable {
        /// Every evaluation of the mutated expression differs from the original one.
        case always
        /// The run after the verdicts compares the two values.
        case compared
    }

    /// How the infection of a mutant is known, or nil when it is not.
    public static func mode(for mutant: Mutant) -> Mode? {
        guard !mutant.isStatement else { return nil }
        switch mutant.operator {
        case .equalityFlip, .negationRemoval, .booleanLiteral, .conditionNegation, .returnNegation:
            return .always
        case .arithmetic, .compoundAssignment:
            // An operation that the original does not perform may overflow or divide by zero
            return nil
        case .bitwise, .bitwiseAssignment:
            // The mutated expression is an operation, or the operand of a removed `~`, which the original evaluates
            // only inside that operation: there is nothing inert to compare
            return nil
        case .logicalConnector:
            // `a && b` -> `a || b` evaluates `b` where the original skips it; a name can unwrap an implicitly
            // unwrapped optional or call a getter that traps
            return nil
        case .operandRemoval:
            // Only a constant or the left operand, which the original evaluates first in any case
            let kept = mutant.mutatedExpression
            guard isConstant(kept) || leftOperand(of: mutant.originalExpression) == kept else { return nil }
        default:
            break
        }
        // In an initializer, a closure that reads `self` before every stored property is set does not compile
        if mutant.enclosingDecl.split(separator: ".").contains(where: { $0.hasPrefix("init(") || $0.hasPrefix("init?(") || $0.hasPrefix("init!(") }) {
            return nil
        }
        guard !mutant.mutatedExpression.isEmpty, isInert(mutant.mutatedExpression),
              !containsSuspension(mutant.originalExpression) else { return nil }
        // The mutated version is evaluated after the whole original: it must read nothing that the original may
        // have changed on the way, so unless it is a constant, the original has no effects either
        guard isConstant(mutant.mutatedExpression) || isInert(mutant.originalExpression) else { return nil }
        return .compared
    }

    /// A literal (`true`, `0`, `nil`, `""`), which reads nothing.
    static func isConstant(_ text: String) -> Bool {
        guard let expression = parseExpression(text) else { return false }
        var node = expression
        while let tuple = node.as(TupleExprSyntax.self), tuple.elements.count == 1, let only = tuple.elements.first { node = only.expression }
        if let prefix = node.as(PrefixOperatorExprSyntax.self), prefix.operator.text == "-" { node = prefix.expression }
        if let string = node.as(StringLiteralExprSyntax.self) { return string.segments.allSatisfy { $0.is(StringSegmentSyntax.self) } }
        return node.is(BooleanLiteralExprSyntax.self) || node.is(IntegerLiteralExprSyntax.self) || node.is(FloatLiteralExprSyntax.self)
            || node.is(NilLiteralExprSyntax.self)
    }

    /// The left operand of an expression with exactly one binary operator, as text; nil for any other shape.
    static func leftOperand(of text: String) -> String? {
        guard var expression = parseExpression(text) else { return nil }
        // `parseExpression` gives the parenthesized text
        if let tuple = expression.as(TupleExprSyntax.self), tuple.elements.count == 1, let only = tuple.elements.first { expression = only.expression }
        if let sequence = expression.as(SequenceExprSyntax.self), sequence.elements.count == 3,
           sequence.elements.dropFirst().first?.is(BinaryOperatorExprSyntax.self) == true {
            return sequence.elements.first?.trimmedDescription
        }
        return nil
    }

    /// The IDs of the mutants whose values are compared.
    public static func observable(_ mutants: [Mutant]) -> Set<Int> {
        Set(mutants.filter { mode(for: $0) == .compared }.map(\.id))
    }

    /// The IDs of the mutants of one file whose values are compared. A mutant whose value is, as far as the file
    /// shows, of a type that cannot be copied is left out (`NoncopyableValues`): the comparison takes a copyable value,
    /// so it would not compile, and a value of such a type could not be compared exactly anyway.
    public static func observable(_ mutants: [Mutant], source: String) -> Set<Int> {
        let compared = observable(mutants)
        guard !compared.isEmpty else { return compared }
        return compared.subtracting(NoncopyableValues.mutants(mutants.filter { compared.contains($0.id) }, in: source))
    }

    /// As `observable(_:source:)`, for the mutants of several files and the sources of those files.
    public static func observable(_ mutants: [Mutant], sources: [String: String]) -> Set<Int> {
        Dictionary(grouping: mutants, by: \.file).reduce(into: Set<Int>()) { result, entry in
            if let source = sources[entry.key] {
                result.formUnion(observable(entry.value, source: source))
            } else {
                result.formUnion(observable(entry.value))
            }
        }
    }

    /// Whether evaluating the expression once more can neither change state nor trap.
    static func isInert(_ text: String) -> Bool {
        guard let expression = parseExpression(text) else { return false }
        return inert(Syntax(expression))
    }

    /// Whether the expression contains `try` or `await` (it cannot become an argument of the observing call).
    static func containsSuspension(_ text: String) -> Bool {
        guard let expression = parseExpression(text) else { return true }
        let finder = SuspensionFinder(viewMode: .sourceAccurate)
        finder.walk(expression)
        return finder.found
    }

    static func parseExpression(_ text: String) -> ExprSyntax? {
        let file = Parser.parse(source: "_ = (\(text)\n)")
        guard !file.hasError, file.statements.count == 1,
              let item = file.statements.first?.item.as(ExprSyntax.self) else { return nil }
        // `_ = (…)` folds into a sequence of `_`, `=`, `(…)`
        if let sequence = item.as(SequenceExprSyntax.self), let last = sequence.elements.last { return last }
        if let infix = item.as(InfixOperatorExprSyntax.self) { return infix.rightOperand }
        return nil
    }

    static let comparisonOperators: Set<String> = ["==", "!=", "<", "<=", ">", ">=", "===", "!==", "&&", "||"]

    /// Every node of the expression must be one that evaluates without effects (see the type's description).
    static func inert(_ node: Syntax) -> Bool {
        if node.is(ExpressionSegmentSyntax.self) || node.is(ClosureExprSyntax.self) { return false }
        if let expression = node.as(ExprSyntax.self) {
            switch expression.as(ExprSyntaxEnum.self) {
            case .declReferenceExpr, .memberAccessExpr, .booleanLiteralExpr, .integerLiteralExpr, .floatLiteralExpr,
                 .nilLiteralExpr, .stringLiteralExpr, .tupleExpr, .sequenceExpr, .infixOperatorExpr, .optionalChainingExpr:
                break
            case let .binaryOperatorExpr(op):
                return comparisonOperators.contains(op.operator.text)
            case let .prefixOperatorExpr(prefix):
                let op = prefix.operator.text
                let literal = prefix.expression.is(IntegerLiteralExprSyntax.self) || prefix.expression.is(FloatLiteralExprSyntax.self)
                guard op == "!" || (op == "-" && literal) else { return false }
            case let .functionCallExpr(call):
                let callee = call.calledExpression.trimmedDescription
                guard ["min", "max", "Swift.min", "Swift.max"].contains(callee), call.trailingClosure == nil,
                      call.additionalTrailingClosures.isEmpty, call.arguments.allSatisfy({ $0.label == nil }) else { return false }
                return call.arguments.allSatisfy { inert(Syntax($0.expression)) }
            default:
                return false
            }
        }
        return node.children(viewMode: .sourceAccurate).allSatisfy(inert)
    }

    final class SuspensionFinder: SyntaxVisitor {
        var found = false
        override func visit(_ node: TryExprSyntax) -> SyntaxVisitorContinueKind { found = true; return .skipChildren }
        override func visit(_ node: AwaitExprSyntax) -> SyntaxVisitorContinueKind { found = true; return .skipChildren }
    }
}

/// What the run after the verdicts recorded about the infection of the observed mutants.
public struct InfectionRecord: Sendable, Equatable {
    /// Mutants whose mutated expression was evaluated next to the original one at least once.
    public var observed: Set<Int> = []
    /// Mutants for which at least one such evaluation gave a different value.
    public var infected: Set<Int> = []

    public init(observed: Set<Int> = [], infected: Set<Int> = []) {
        self.observed = observed
        self.infected = infected
    }

    /// Reads the lines that the helper appends: `E <ID>` before the first comparison of a switch, `S <ID>` at the
    /// first comparison that found the same value, `I <ID>` at the first that found another, `U <ID>` at the first
    /// value that cannot be compared exactly. A comparison that `E` announced but that never finished (the process
    /// ended during it) leaves `E` alone. A switch with `U` and without `I` is not known.
    public static func parse(_ text: String) -> InfectionRecord {
        var record = InfectionRecord()
        var evaluated: Set<Int> = []
        var equal: Set<Int> = []
        var unknown: Set<Int> = []
        for line in text.split(separator: "\n") {
            let parts = line.split(separator: " ")
            guard parts.count == 2, let id = Int(parts[1]) else { continue }
            switch parts[0] {
            case "E": evaluated.insert(id)
            case "S": equal.insert(id)
            case "I": record.infected.insert(id)
            case "U": unknown.insert(id)
            default: break
            }
        }
        record.observed = record.infected.union(equal.intersection(evaluated).subtracting(unknown))
        return record
    }
}
