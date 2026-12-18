import SwiftSyntax

/// The methods of the standard library that `collection-method` swaps or removes.
///
/// Syntax alone does not show the type of the receiver, so a call is taken by its name and the shape of its arguments:
/// `items.first`, `name.hasPrefix(p)`, `values.filter { … }`. A call on a type of the project that has a member of the
/// same name would be a false match: members declared anywhere in the project with one of these names
/// (`ProjectDeclarations.memberNames`) leave the name out altogether. The false matches that remain fail to compile
/// (`set.last`: a `Set` has `first` but no `last`; `text.reversed()` is not a `String`) and are reported as CompileError.
public enum CollectionMethods {
    /// Each name and the name it becomes.
    public static let swaps: [String: String] = [
        "first": "last", "last": "first",
        "prefix": "suffix", "suffix": "prefix",
        "dropFirst": "dropLast", "dropLast": "dropFirst",
        "hasPrefix": "hasSuffix", "hasSuffix": "hasPrefix",
        "min": "max", "max": "min",
        "allSatisfy": "contains", "contains": "allSatisfy",
    ]
    /// Calls that are removed: the receiver takes the place of the call.
    public static let removals: Set<String> = ["filter", "sorted", "reversed"]
    /// Every name the operator looks at.
    public static let names: Set<String> = Set(swaps.keys).union(removals)
}

/// `collection-method`: swaps a method of a collection or a string for its counterpart (`first` ↔ `last`,
/// `prefix(n)` ↔ `suffix(n)`, `dropFirst` ↔ `dropLast`, `hasPrefix` ↔ `hasSuffix`, `min()` ↔ `max()`,
/// `allSatisfy` ↔ `contains(where:)`), or removes `filter`, `sorted` and `reversed()`.
final class CollectionMethodOperatorCollector: SyntaxVisitor {
    let options: GeneratorOptions
    var candidates: [Candidate] = []

    init(options: GeneratorOptions) {
        self.options = options
        super.init(viewMode: .sourceAccurate)
    }

    /// `items.first` / `items.last` as a property (the calls go through `visit(FunctionCallExprSyntax)`).
    override func visit(_ node: MemberAccessExprSyntax) -> SyntaxVisitorContinueKind {
        guard options.operators.contains(.collectionMethod) else { return .skipChildren }
        let name = node.declName.baseName.text
        guard name == "first" || name == "last", node.declName.argumentNames == nil, isCandidate(member: node, name: name) else {
            return .visitChildren
        }
        if let call = node.parent?.as(FunctionCallExprSyntax.self), call.calledExpression.id == node.id { return .visitChildren }
        swap(Syntax(node), member: node, name: name, edits: [])
        return .visitChildren
    }

    override func visit(_ node: FunctionCallExprSyntax) -> SyntaxVisitorContinueKind {
        guard options.operators.contains(.collectionMethod) else { return .skipChildren }
        guard let member = node.calledExpression.as(MemberAccessExprSyntax.self), member.declName.argumentNames == nil,
              node.additionalTrailingClosures.isEmpty else { return .visitChildren }
        let name = member.declName.baseName.text
        guard CollectionMethods.names.contains(name), isCandidate(member: member, name: name) else { return .visitChildren }
        let arguments = Array(node.arguments)
        let labels = arguments.map { $0.label?.text }
        let closure = node.trailingClosure != nil
        let oneUnlabeled = labels == [nil] && !closure
        let onlyClosure = arguments.isEmpty && closure
        switch name {
        case "first", "last":
            if onlyClosure || (labels == ["where"] && !closure) { swap(Syntax(node), member: member, name: name, edits: []) }
        case "prefix", "suffix", "hasPrefix", "hasSuffix":
            if oneUnlabeled { swap(Syntax(node), member: member, name: name, edits: []) }
        case "dropFirst", "dropLast":
            if (arguments.isEmpty && !closure) || oneUnlabeled { swap(Syntax(node), member: member, name: name, edits: []) }
        case "min", "max":
            if arguments.isEmpty && !closure { swap(Syntax(node), member: member, name: name, edits: []) }
        case "allSatisfy":
            if onlyClosure {
                swap(Syntax(node), member: member, name: name, edits: [], replacement: "contains(where:)")
            } else if oneUnlabeled, let argument = arguments.first {
                let at = argument.expression.positionAfterSkippingLeadingTrivia.utf8Offset
                swap(Syntax(node), member: member, name: name, edits: [Edit(range: ByteRange(start: at, end: at), text: "where: ")],
                     replacement: "contains(where:)")
            }
        case "contains":
            // `contains(x)` looks for an element and has no counterpart; only the form with a predicate is swapped
            if onlyClosure {
                swap(Syntax(node), member: member, name: name, edits: [], original: "contains(where:)")
            } else if labels == ["where"], !closure, let argument = arguments.first, let label = argument.label {
                let range = ByteRange(start: label.positionAfterSkippingLeadingTrivia.utf8Offset,
                                      end: argument.expression.positionAfterSkippingLeadingTrivia.utf8Offset)
                swap(Syntax(node), member: member, name: name, edits: [Edit(range: range, text: "")], original: "contains(where:)")
            }
        case "filter":
            if onlyClosure || oneUnlabeled { remove(node, member: member) }
        case "sorted":
            if (arguments.isEmpty && !closure) || onlyClosure || (labels == ["by"] && !closure) { remove(node, member: member) }
        case "reversed":
            if arguments.isEmpty && !closure { remove(node, member: member) }
        default:
            break
        }
        return .visitChildren
    }

    /// Whether syntax allows the member to be the standard library's: it has a receiver that is a value (not a type
    /// name, not `.first` alone), the project declares no member of that name, and the expression is not assigned to.
    private func isCandidate(member: MemberAccessExprSyntax, name: String) -> Bool {
        guard let base = member.base, !options.projectMemberNames.contains(name) else { return false }
        if let reference = base.as(DeclReferenceExprSyntax.self), reference.baseName.text.first?.isUppercase == true { return false }
        if base.is(TypeExprSyntax.self) || base.is(GenericSpecializationExprSyntax.self) { return false }
        return true
    }

    /// The node whose text the switch replaces. When an optional chain runs through the call and continues after
    /// it (`user?.items.first?.name`), it is the whole chain: parentheses around the call alone would end the chain.
    private func outermost(_ node: Syntax) -> Syntax {
        var outer = node
        if ExclusionRules.containsChainOptional(node) {
            while let parent = outer.parent, ExclusionRules.continuesPostfixChain(parent: parent, child: outer) { outer = parent }
        }
        return outer
    }

    /// Whether the expression is the left side of an assignment (`model.first = x`): the standard library's `first` is
    /// read-only, so this is a member of the project, and a switch cannot be assigned to.
    private func isAssigned(_ node: Syntax) -> Bool {
        guard let infix = node.parent?.as(InfixOperatorExprSyntax.self), infix.leftOperand.id == node.id else { return false }
        return infix.operator.is(AssignmentExprSyntax.self)
    }

    private func swap(_ node: Syntax, member: MemberAccessExprSyntax, name: String, edits: [Edit],
                      original: String? = nil, replacement: String? = nil) {
        guard let other = CollectionMethods.swaps[name] else { return }
        let outer = outermost(node)
        if isAssigned(outer) { return }
        let point = member.declName.baseName.trimmedByteRange
        candidates.append(Candidate(
            op: .collectionMethod, node: outer, region: outer.trimmedByteRange, point: point,
            edits: [Edit(range: point, text: other)] + edits,
            original: original ?? name, replacement: replacement ?? other))
    }

    /// The receiver takes the place of the call: `values.filter { … }` → `values`.
    private func remove(_ node: FunctionCallExprSyntax, member: MemberAccessExprSyntax) {
        guard let base = member.base else { return }
        // `values.lazy.filter { … }` is a lazy wrapper of another type than `values.lazy`
        if base.tokens(viewMode: .sourceAccurate).contains(where: { $0.text == "lazy" }) { return }
        let outer = outermost(Syntax(node))
        if isAssigned(outer) { return }
        let callRange = node.trimmedByteRange
        // At the end of an optional chain the `?` goes too: `values?.sorted()` → `values` (`values?` alone does not compile)
        var cut = base.trimmedByteRange.end
        if outer.id == Syntax(node).id, let chained = base.as(OptionalChainingExprSyntax.self) { cut = chained.expression.trimmedByteRange.end }
        candidates.append(Candidate(
            op: .collectionMethod, node: outer, region: outer.trimmedByteRange,
            point: ByteRange(start: member.period.positionAfterSkippingLeadingTrivia.utf8Offset, end: callRange.end),
            edits: [Edit(range: ByteRange(start: cut, end: callRange.end), text: "")],
            original: String(node.trimmedDescription.dropFirst(base.trimmedDescription.count)), replacement: ""))
    }
}
