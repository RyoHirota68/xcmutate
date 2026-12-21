import SwiftSyntax

/// The operators `bitwise` and `bitwise-assignment`: `&` ↔ `|`, `<<` ↔ `>>` (and the masking shifts `&<<` ↔ `&>>`),
/// a removed `~`, and the compound assignments of the same operators.
///
/// Measured on public packages (docs/operators.md): a replacement by `^` is often equivalent (`a | b` and `a ^ b`
/// differ only where both have a bit set, and code that sets a bit has usually just checked that it is clear), and
/// `&+` → `+` (with `&-`, `&*` and their assignments) differs only when the tests overflow. Neither is made.
final class BitwiseOperatorCollector: SyntaxVisitor {
    let options: GeneratorOptions
    var candidates: [Candidate] = []

    init(options: GeneratorOptions) {
        self.options = options
        super.init(viewMode: .sourceAccurate)
    }

    static let binaryReplacements = ["&": "|", "|": "&", "<<": ">>", ">>": "<<", "&<<": "&>>", "&>>": "&<<"]
    static let compoundReplacements = ["&=": "|=", "|=": "&=", "<<=": ">>=", ">>=": "<<=", "&<<=": "&>>=", "&>>=": "&<<="]

    override func visit(_ node: InfixOperatorExprSyntax) -> SyntaxVisitorContinueKind {
        guard let token = node.operator.as(BinaryOperatorExprSyntax.self)?.operator else { return .visitChildren }
        let point = token.trimmedByteRange
        // A shift by a literal zero leaves the value as it is in either direction (`flags << 0`)
        let shiftsByZero = token.text.contains("<") || token.text.contains(">") ? Self.isZero(node.rightOperand) : false
        // A constant made of number literals only (`1 << 3` in an option set), as for `arithmetic`: in a place
        // without a context type the nested switches make the type checker give up (`"\(1 << 1 | 1 << 2)"`)
        let isConstant = Self.isNumberLiteralsOnly(node.leftOperand) && Self.isNumberLiteralsOnly(node.rightOperand)
        // A protocol composition in the place of an expression (`(Service & Logging).self`), which the parser
        // cannot tell from a value
        let isComposition = token.text == "&" && Self.looksLikeType(node.leftOperand) && Self.looksLikeType(node.rightOperand)
        if options.operators.contains(.bitwise), let replacement = Self.binaryReplacements[token.text], !shiftsByZero, !isConstant,
           !isComposition {
            var edits = [Edit(range: point, text: replacement)]
            // `&` and `|` have different precedence, so replacing only the operator changes the shape of the tree
            // (changing the outer one of `a | b | c` to `&` gives `a | (b & c)`). Wrap the operands in parentheses,
            // as for `logical-connector`. The shifts share one precedence.
            if token.text == "&" || token.text == "|" {
                for operand in [node.leftOperand, node.rightOperand] where CandidateCollector.needsParentheses(operand) {
                    let range = operand.trimmedByteRange
                    edits.append(Edit(range: ByteRange(start: range.start, end: range.start), text: "("))
                    edits.append(Edit(range: ByteRange(start: range.end, end: range.end), text: ")"))
                }
            }
            candidates.append(Candidate(
                op: .bitwise, node: Syntax(node), region: node.trimmedByteRange, point: point,
                edits: edits, original: token.text, replacement: replacement))
        }
        // A statement of its own, replaced as a statement (as `compound-assignment` is)
        if options.operators.contains(.bitwiseAssignment), let replacement = Self.compoundReplacements[token.text], !shiftsByZero,
           node.parent?.is(CodeBlockItemSyntax.self) == true {
            candidates.append(Candidate(
                op: .bitwiseAssignment, node: Syntax(node), region: node.trimmedByteRange, point: point,
                edits: [Edit(range: point, text: replacement)], original: token.text, replacement: replacement))
        }
        return .visitChildren
    }

    // `~x` → `x`, but not `~0`
    override func visit(_ node: PrefixOperatorExprSyntax) -> SyntaxVisitorContinueKind {
        if options.operators.contains(.bitwise), node.operator.text == "~", !Self.isNumberLiteralsOnly(node.expression) {
            let point = node.operator.trimmedByteRange
            candidates.append(Candidate(
                op: .bitwise, node: Syntax(node), region: node.trimmedByteRange, point: point,
                edits: [Edit(range: point, text: "")], original: "~", replacement: ""))
        }
        return .visitChildren
    }

    /// A name that starts with a capital letter (`Codable`, `Module.Service`), or a type written as an expression
    /// (`any Codable`).
    static func looksLikeType(_ expr: ExprSyntax) -> Bool {
        if expr.is(TypeExprSyntax.self) { return true }
        if let reference = expr.as(DeclReferenceExprSyntax.self) { return reference.baseName.text.first?.isUppercase == true }
        if let member = expr.as(MemberAccessExprSyntax.self) {
            return member.declName.baseName.text.first?.isUppercase == true && (member.base.map(looksLikeType) ?? false)
        }
        if let infix = expr.as(InfixOperatorExprSyntax.self), infix.operator.as(BinaryOperatorExprSyntax.self)?.operator.text == "&" {
            return looksLikeType(infix.leftOperand) && looksLikeType(infix.rightOperand)
        }
        return false
    }

    static func isNumberLiteralsOnly(_ expr: ExprSyntax) -> Bool {
        expr.tokens(viewMode: .sourceAccurate).allSatisfy { token in
            switch token.tokenKind {
            case .integerLiteral, .binaryOperator, .leftParen, .rightParen, .prefixOperator: true
            default: false
            }
        }
    }

    static func isZero(_ expr: ExprSyntax) -> Bool {
        guard let int = expr.as(IntegerLiteralExprSyntax.self) else { return false }
        let digits = int.literal.text.filter { $0 != "_" }
        if digits.hasPrefix("0x") || digits.hasPrefix("0b") || digits.hasPrefix("0o") { return digits.dropFirst(2).allSatisfy { $0 == "0" } }
        return digits.allSatisfy { $0 == "0" }
    }
}
