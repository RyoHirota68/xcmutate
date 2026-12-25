import SwiftOperators
import SwiftParser
import SwiftSyntax

/// The input at which a `boundary` mutant differs from the original, for the reports: in a comparison of a name with
/// an integer literal (`totalPrice >= 5_000`), `<` and `<=` (and `>` and `>=`) give different results only when the
/// two sides are equal, so the input is the name with the value of the literal.
///
/// It reads the text of the expression that the mutant recorded (`Mutant.originalExpression`): nothing is evaluated,
/// no neighbouring value is computed, and the working tree is not read. Anything else than one comparison with that
/// operator between a simple name and a decimal integer literal gives nil: calls, computations, two names, other
/// literals, and text that does not parse.
public enum BoundaryInput {
    public struct Suggestion: Equatable, Sendable {
        /// The name on one side of the comparison, as written (`totalPrice`).
        public var name: String
        /// The literal on the other side, as written (`5_000`, `-1`).
        public var literal: String
    }

    static let operators: Set<String> = ["<", "<=", ">", ">="]

    /// - Parameter expression: the text of the comparison (`Mutant.originalExpression`).
    /// - Parameter operator: the operator that the mutant changes (`Mutant.original`); the comparison must use it.
    public static func suggestion(expression: String, operator op: String) -> Suggestion? {
        guard operators.contains(op), let parsed = parse(expression),
              let infix = unwrapped(parsed).as(InfixOperatorExprSyntax.self),
              let token = infix.operator.as(BinaryOperatorExprSyntax.self)?.operator, token.text == op else { return nil }
        let left = unwrapped(infix.leftOperand)
        let right = unwrapped(infix.rightOperand)
        if let name = name(left), let literal = literal(right) { return Suggestion(name: name, literal: literal) }
        if let name = name(right), let literal = literal(left) { return Suggestion(name: name, literal: literal) }
        return nil
    }

    /// The expression, folded by the standard operators; nil when it does not parse or holds more than one expression.
    static func parse(_ text: String) -> ExprSyntax? {
        guard !text.isEmpty else { return nil }
        let file = Parser.parse(source: text)
        guard !file.hasError, file.statements.count == 1, let item = file.statements.first?.item.as(ExprSyntax.self) else { return nil }
        guard let folded = try? OperatorTable.standardOperators.foldAll(item) else { return nil }
        return folded.as(ExprSyntax.self)
    }

    /// The expression inside any number of parentheses: `((x))` is `x`. A tuple of more than one element, or with a
    /// label, stays as it is.
    static func unwrapped(_ expression: ExprSyntax) -> ExprSyntax {
        var current = expression
        while let tuple = current.as(TupleExprSyntax.self), tuple.elements.count == 1, let only = tuple.elements.first, only.label == nil {
            current = only.expression
        }
        return current
    }

    /// A simple name: an identifier without arguments, module or member (`price`, not `cart.price` or `f()`).
    static func name(_ expression: ExprSyntax) -> String? {
        guard let reference = expression.as(DeclReferenceExprSyntax.self), reference.argumentNames == nil,
              case .identifier = reference.baseName.tokenKind else { return nil }
        return reference.baseName.text
    }

    /// A decimal integer literal, or one with a minus sign, as written (separators kept); nil for hexadecimal, octal
    /// and binary literals, which a report would have to convert.
    static func literal(_ expression: ExprSyntax) -> String? {
        if let integer = expression.as(IntegerLiteralExprSyntax.self) { return decimal(integer.literal.text) }
        if let prefix = expression.as(PrefixOperatorExprSyntax.self), prefix.operator.text == "-",
           let integer = prefix.expression.as(IntegerLiteralExprSyntax.self), let digits = decimal(integer.literal.text) {
            return "-" + digits
        }
        return nil
    }

    static func decimal(_ text: String) -> String? {
        guard let first = text.first, first.isASCII, first.isNumber,
              text.allSatisfy({ ($0.isASCII && $0.isNumber) || $0 == "_" }) else { return nil }
        return text
    }
}
