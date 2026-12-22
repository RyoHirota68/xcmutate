import SwiftParser
import SwiftSyntax

/// Which mutants replace a value whose type, as far as the file shows, may be one that cannot be copied.
///
/// The comparison that records infection (`InfectionObservation`) passes the original and the mutated value to a
/// generic function, which requires `Copyable`; for a noncopyable value the build fails, and the run has to build
/// again without the comparison. Such a value could not be compared exactly in any case (only `Bool`, the numbers,
/// `String` and their optionals can), so leaving the comparison out from the start loses nothing.
///
/// The type of an expression is known here only from the syntax: an expression that is returned (`return x`, the
/// single expression of a body, or a branch of an `if` or `switch` expression that is one of those) has the declared
/// return type of its function, getter, subscript or closure. That type may be noncopyable when it spells
/// `~Copyable`, or names, as Swift looks the name up from there, a struct, an enum or an associated type that the
/// file declares `~Copyable`, a `typealias` of such a type, a generic parameter that an enclosing declaration
/// constrains `~Copyable`, or `Self` in a type declared `~Copyable` (or an extension of one). A noncopyable type that
/// is declared in another file, and the return type of a closure that does not declare it, are not seen; their build
/// errors still lead to the rebuild without the comparison.
enum NoncopyableValues {
    /// The IDs of those of `mutants` whose value may be noncopyable.
    static func mutants(_ mutants: [Mutant], in source: String) -> Set<Int> {
        // Every rule needs `~Copyable` in the file
        guard !mutants.isEmpty, source.contains("Copyable") else { return [] }
        let tree = Parser.parse(source: source)
        let declared = DeclaredTypes(viewMode: .sourceAccurate)
        declared.walk(tree)
        guard declared.suppressesCopyable else { return [] }
        let finder = ExpressionFinder(regions: Set(mutants.map(\.region)))
        finder.walk(tree)
        var result: Set<Int> = []
        for mutant in mutants {
            guard let expression = finder.expressions[mutant.region], let type = returnType(of: expression) else { continue }
            if declared.mayBeNoncopyable(type, at: Syntax(expression)) { result.insert(mutant.id) }
        }
        return result
    }

    // MARK: - Where the value goes

    /// The declared type of the value of an expression that a body returns, or nil when that is not its place.
    static func returnType(of expression: ExprSyntax) -> TypeSyntax? {
        var node = Syntax(expression)
        while true {
            node = keepingType(node)
            if let statement = node.parent?.as(ReturnStmtSyntax.self) {
                return enclosingReturnType(of: Syntax(statement))
            }
            // An `if` or `switch` expression at the place of a statement
            if let statement = node.parent?.as(ExpressionStmtSyntax.self) { node = Syntax(statement) }
            // The single expression of a body, or of a branch of an `if` or `switch` expression, gives its value
            guard let item = node.parent?.as(CodeBlockItemSyntax.self), let items = item.parent?.as(CodeBlockItemListSyntax.self),
                  items.count == 1, let owner = items.parent else { return nil }
            if let block = owner.as(CodeBlockSyntax.self), let body = block.parent {
                if let function = body.as(FunctionDeclSyntax.self) { return function.signature.returnClause?.type }
                if let accessor = body.as(AccessorDeclSyntax.self) { return valueType(of: accessor) }
                guard var branch = body.as(IfExprSyntax.self) else { return nil }
                // `else if`: the outermost `if` is the expression
                while let outer = branch.parent?.as(IfExprSyntax.self) { branch = outer }
                node = Syntax(branch)
                continue
            }
            if let switchCase = owner.as(SwitchCaseSyntax.self), let switchExpression = switchCase.parent?.parent?.as(SwitchExprSyntax.self) {
                node = Syntax(switchExpression)
                continue
            }
            if let closure = owner.as(ClosureExprSyntax.self) { return closure.signature?.returnClause?.type }
            if let accessors = owner.as(AccessorBlockSyntax.self) { return valueType(of: accessors) }
            return nil
        }
    }

    /// The node itself, or the parentheses or the ternary (`c ? a : b` is not folded here) whose value it is.
    static func keepingType(_ start: Syntax) -> Syntax {
        var node = start
        while true {
            if let element = node.parent?.as(LabeledExprSyntax.self), element.label == nil,
               let list = element.parent?.as(LabeledExprListSyntax.self), list.count == 1,
               let tuple = list.parent?.as(TupleExprSyntax.self) {
                node = Syntax(tuple)
            } else if let ternary = node.parent?.as(UnresolvedTernaryExprSyntax.self), ternary.thenExpression.id == node.id,
                      let sequence = ternary.parent?.parent?.as(SequenceExprSyntax.self) {
                node = Syntax(sequence)
            } else if let list = node.parent?.as(ExprListSyntax.self), let sequence = list.parent?.as(SequenceExprSyntax.self),
                      list.count >= 3, list.last?.id == node.id,
                      list.dropLast().last?.is(UnresolvedTernaryExprSyntax.self) == true {
                node = Syntax(sequence)
            } else if let wrapper = node.parent,
                      wrapper.is(TryExprSyntax.self) || wrapper.is(AwaitExprSyntax.self) || wrapper.is(ConsumeExprSyntax.self) {
                // `return try await make()`: the operators take the expression after `try` and `await`
                node = wrapper
            } else {
                return node
            }
        }
    }

    /// The return type of the function, getter, subscript or closure that a `return` leaves.
    static func enclosingReturnType(of node: Syntax) -> TypeSyntax? {
        var current = node.parent
        while let candidate = current {
            if let function = candidate.as(FunctionDeclSyntax.self) { return function.signature.returnClause?.type }
            if let closure = candidate.as(ClosureExprSyntax.self) { return closure.signature?.returnClause?.type }
            if let accessor = candidate.as(AccessorDeclSyntax.self) { return valueType(of: accessor) }
            // A getter without `get { }`: the block belongs to the property or the subscript itself
            if let accessors = candidate.as(AccessorBlockSyntax.self) { return valueType(of: accessors) }
            if candidate.is(InitializerDeclSyntax.self) || candidate.is(DeinitializerDeclSyntax.self) { return nil }
            current = candidate.parent
        }
        return nil
    }

    /// The type that a getter gives: that of its property or subscript. Other accessors return nothing.
    static func valueType(of accessor: AccessorDeclSyntax) -> TypeSyntax? {
        guard accessor.accessorSpecifier.tokenKind == .keyword(.get),
              let block = accessor.parent?.parent?.as(AccessorBlockSyntax.self) else { return nil }
        return valueType(of: block)
    }

    static func valueType(of block: AccessorBlockSyntax) -> TypeSyntax? {
        if let binding = block.parent?.as(PatternBindingSyntax.self) { return binding.typeAnnotation?.type }
        if let subscriptDecl = block.parent?.as(SubscriptDeclSyntax.self) { return subscriptDecl.returnClause.type }
        return nil
    }

    // MARK: - What the names mean

    /// `Copyable` or `Swift.Copyable`.
    static func isCopyable(_ type: TypeSyntax) -> Bool {
        ["Copyable", "Swift.Copyable"].contains(type.trimmedDescription)
    }

    /// Whether an inheritance clause or a constraint spells `~Copyable`.
    static func suppressesCopyable(_ node: some SyntaxProtocol) -> Bool {
        if let suppressed = node.as(SuppressedTypeSyntax.self) { return isCopyable(suppressed.type) }
        return node.children(viewMode: .sourceAccurate).contains { suppressesCopyable($0) }
    }

    /// Whether an inheritance clause lists `Copyable` itself (a conformance, not `~Copyable`).
    static func listsCopyable(_ clause: InheritanceClauseSyntax) -> Bool {
        clause.inheritedTypes.contains { isCopyable($0.type) }
    }

    /// The names of a type that the declarations around a node are in (`["Outer", "Inner"]`), outermost first; an
    /// extension counts as the type it extends.
    static func typePath(of node: Syntax) -> [String] {
        var path: [String] = []
        var current = node.parent
        while let candidate = current {
            if let names = ownPath(of: candidate) { path.insert(contentsOf: names, at: 0) }
            current = candidate.parent
        }
        return path
    }

    /// What a type declaration or an extension adds to the path of the types it is in; nil for any other node.
    static func ownPath(of node: Syntax) -> [String]? {
        if let decl = node.as(StructDeclSyntax.self) { return [decl.name.text] }
        if let decl = node.as(EnumDeclSyntax.self) { return [decl.name.text] }
        if let decl = node.as(ClassDeclSyntax.self) { return [decl.name.text] }
        if let decl = node.as(ActorDeclSyntax.self) { return [decl.name.text] }
        if let decl = node.as(ProtocolDeclSyntax.self) { return [decl.name.text] }
        if let decl = node.as(ExtensionDeclSyntax.self) { return components(of: decl.extendedType) ?? [decl.extendedType.trimmedDescription] }
        return nil
    }

    /// Whether a declaration is local: inside the body of a function, an accessor, an initializer or a closure.
    static func isLocal(_ node: Syntax) -> Bool {
        var current = node.parent
        while let candidate = current {
            if candidate.is(CodeBlockSyntax.self) || candidate.is(ClosureExprSyntax.self) || candidate.is(AccessorBlockSyntax.self) { return true }
            current = candidate.parent
        }
        return false
    }

    /// `A.B.C` as `["A", "B", "C"]`, without generic arguments; nil for another shape of type.
    static func components(of type: TypeSyntax) -> [String]? {
        if let identifier = type.as(IdentifierTypeSyntax.self) { return [identifier.name.text] }
        if let member = type.as(MemberTypeSyntax.self), let base = components(of: member.baseType) { return base + [member.name.text] }
        return nil
    }

    static func genericWhereClause(of node: Syntax) -> GenericWhereClauseSyntax? {
        if let decl = node.as(FunctionDeclSyntax.self) { return decl.genericWhereClause }
        if let decl = node.as(SubscriptDeclSyntax.self) { return decl.genericWhereClause }
        if let decl = node.as(InitializerDeclSyntax.self) { return decl.genericWhereClause }
        if let decl = node.as(StructDeclSyntax.self) { return decl.genericWhereClause }
        if let decl = node.as(EnumDeclSyntax.self) { return decl.genericWhereClause }
        if let decl = node.as(ClassDeclSyntax.self) { return decl.genericWhereClause }
        if let decl = node.as(ActorDeclSyntax.self) { return decl.genericWhereClause }
        if let decl = node.as(ExtensionDeclSyntax.self) { return decl.genericWhereClause }
        if let decl = node.as(ProtocolDeclSyntax.self) { return decl.genericWhereClause }
        if let decl = node.as(TypeAliasDeclSyntax.self) { return decl.genericWhereClause }
        return nil
    }

    /// The generic parameters that a declaration introduces or constrains, and whether each may be noncopyable there:
    /// `<T: ~Copyable>` or `where T: ~Copyable` make it so, `where T: Copyable` undoes an outer `~Copyable`.
    static func genericParameters(of node: Syntax) -> [String: Bool] {
        var result: [String: Bool] = [:]
        if let clause = node.asProtocol(WithGenericParametersSyntax.self)?.genericParameterClause {
            for parameter in clause.parameters {
                result[parameter.name.text] = parameter.inheritedType.map { suppressesCopyable($0) } ?? false
            }
        }
        for requirement in genericWhereClause(of: node)?.requirements ?? [] {
            guard let conformance = requirement.requirement.as(ConformanceRequirementSyntax.self) else { continue }
            let name = conformance.leftType.trimmedDescription
            if suppressesCopyable(conformance.rightType) {
                result[name] = true
            } else if isCopyable(conformance.rightType) {
                result[name] = false
            }
        }
        return result
    }

    /// The types, associated types and type aliases that the file declares outside function bodies, by their path
    /// (`Outer.Inner`), and the types that an extension makes `Copyable` under conditions.
    final class DeclaredTypes: SyntaxVisitor {
        enum Entry {
            /// A type or an associated type, and whether it is declared `~Copyable`.
            case type(noncopyable: Bool)
            /// A type alias: the type it stands for, looked up from where it is declared.
            case alias(TypeSyntax, at: Syntax)
        }

        var entries: [String: Entry] = [:]
        /// Whether `~Copyable` appears at all.
        var suppressesCopyable = false
        /// Extensions that add `Copyable` (`extension Box: Copyable where T: Copyable`).
        var copyableExtensions: [ExtensionDeclSyntax] = []
        /// The paths of the types that those extensions name, once the whole file is read.
        lazy var conditionallyCopyable: Set<String> = Set(copyableExtensions.compactMap { extensionDecl in
            NoncopyableValues.components(of: extensionDecl.extendedType).flatMap { resolve($0, from: Syntax(extensionDecl))?.key }
        })

        override func visit(_ node: SuppressedTypeSyntax) -> SyntaxVisitorContinueKind {
            if NoncopyableValues.isCopyable(node.type) { suppressesCopyable = true }
            return .skipChildren
        }

        func add(_ name: String, at node: some SyntaxProtocol, _ entry: Entry) {
            // A local type is seen only in its body; it is left out (a value of it gets the rebuild if need be)
            guard !NoncopyableValues.isLocal(Syntax(node)) else { return }
            let key = (NoncopyableValues.typePath(of: Syntax(node)) + [name]).joined(separator: ".")
            // A name declared twice (in `#if` branches, say) is noncopyable when one of them is
            if case .type(noncopyable: true) = entries[key] { return }
            entries[key] = entry
        }

        func addType(_ name: String, at node: some SyntaxProtocol, inheritance: InheritanceClauseSyntax?) {
            add(name, at: node, .type(noncopyable: inheritance.map { NoncopyableValues.suppressesCopyable($0) } ?? false))
        }

        override func visit(_ node: StructDeclSyntax) -> SyntaxVisitorContinueKind {
            addType(node.name.text, at: node, inheritance: node.inheritanceClause)
            return .visitChildren
        }

        override func visit(_ node: EnumDeclSyntax) -> SyntaxVisitorContinueKind {
            addType(node.name.text, at: node, inheritance: node.inheritanceClause)
            return .visitChildren
        }

        override func visit(_ node: ClassDeclSyntax) -> SyntaxVisitorContinueKind {
            addType(node.name.text, at: node, inheritance: nil)
            return .visitChildren
        }

        override func visit(_ node: ActorDeclSyntax) -> SyntaxVisitorContinueKind {
            addType(node.name.text, at: node, inheritance: nil)
            return .visitChildren
        }

        override func visit(_ node: ProtocolDeclSyntax) -> SyntaxVisitorContinueKind {
            // A protocol as a type (`any P`) can be copied
            addType(node.name.text, at: node, inheritance: nil)
            return .visitChildren
        }

        override func visit(_ node: AssociatedTypeDeclSyntax) -> SyntaxVisitorContinueKind {
            // Only the protocol's requirements see `~Copyable` here, and they have no bodies; in an extension of the
            // protocol it is `Copyable` unless a requirement there says otherwise (`genericParameters(of:)`)
            addType(node.name.text, at: node, inheritance: nil)
            return .visitChildren
        }

        override func visit(_ node: TypeAliasDeclSyntax) -> SyntaxVisitorContinueKind {
            add(node.name.text, at: node, .alias(node.initializer.value, at: Syntax(node)))
            return .visitChildren
        }

        override func visit(_ node: ExtensionDeclSyntax) -> SyntaxVisitorContinueKind {
            if let inheritance = node.inheritanceClause, NoncopyableValues.listsCopyable(inheritance) { copyableExtensions.append(node) }
            return .visitChildren
        }

        /// The declaration that a qualified name (`A.B`) means where `site` is, looked up from the innermost type
        /// outwards, with its path.
        func resolve(_ components: [String], from site: Syntax) -> (key: String, entry: Entry)? {
            let path = NoncopyableValues.typePath(of: site)
            for count in stride(from: path.count, through: 0, by: -1) {
                let key = (path.prefix(count) + components).joined(separator: ".")
                if let entry = entries[key] { return (key, entry) }
            }
            return nil
        }

        /// The innermost type declaration or extension around a node.
        static func innermostGroup(of node: Syntax) -> Syntax? {
            var current = node.parent
            while let candidate = current {
                if NoncopyableValues.ownPath(of: candidate) != nil { return candidate }
                current = candidate.parent
            }
            return nil
        }

        /// Whether `Self` may be noncopyable where `site` is: in a type declared `~Copyable`, a protocol that
        /// suppresses `Copyable`, or an extension of such a type. In an extension, the generic parameters of the
        /// extended type are `Copyable` unless it says `~Copyable` (SE-0427), so a type that the file makes
        /// `Copyable` under conditions, and `Optional` or `Result`, are noncopyable there only with such a requirement.
        func selfMayBeNoncopyable(at site: Syntax, depth: Int) -> Bool {
            guard let group = Self.innermostGroup(of: site) else { return false }
            guard let extensionDecl = group.as(ExtensionDeclSyntax.self) else {
                return group.asProtocol(DeclGroupSyntax.self)?.inheritanceClause.map { NoncopyableValues.suppressesCopyable($0) } ?? false
            }
            let suppressed = NoncopyableValues.genericParameters(of: group).values.contains(true)
            guard let path = NoncopyableValues.components(of: extensionDecl.extendedType) else { return false }
            guard let (key, entry) = resolve(path, from: group) else {
                return suppressed && ["Optional", "Result", "Swift.Optional", "Swift.Result"].contains(path.joined(separator: "."))
            }
            switch entry {
            case .type(let noncopyable):
                guard noncopyable else { return false }
                return conditionallyCopyable.contains(key) ? suppressed : true
            case .alias(let aliased, let at):
                return mayBeNoncopyable(aliased, at: at, depth: depth + 1, useExtension: extensionDecl)
            }
        }

        /// Whether a type, as written at `site`, may be noncopyable (see `NoncopyableValues`). The parameters and
        /// results of a function type and metatypes do not count: they can be copied. Generic arguments count only
        /// for `Optional`, `Result` and a type that the file makes `Copyable` under conditions.
        ///
        /// - Parameter useExtension: The extension that the type is used in, when it is looked up from a type alias
        ///   declared elsewhere: there the generic parameters of types are those of the extension (SE-0427).
        func mayBeNoncopyable(_ type: TypeSyntax, at site: Syntax, depth: Int = 0, useExtension: ExtensionDeclSyntax? = nil) -> Bool {
            guard depth < 8 else { return false }
            let useExtension = useExtension ?? Self.innermostGroup(of: site)?.as(ExtensionDeclSyntax.self)
            func arguments(_ clause: GenericArgumentClauseSyntax?) -> Bool {
                clause.map { check(Syntax($0)) } ?? false
            }
            func means(_ entry: Entry, key: String, _ clause: GenericArgumentClauseSyntax?) -> Bool {
                switch entry {
                case .type(let noncopyable):
                    guard noncopyable else { return false }
                    if conditionallyCopyable.contains(key), let clause { return arguments(clause) }
                    return true
                case .alias(let aliased, let at):
                    return mayBeNoncopyable(aliased, at: at, depth: depth + 1, useExtension: useExtension)
                }
            }
            /// A name alone: the members of the types around `site` and the generic parameters of the declarations
            /// around it, from the innermost outwards, then the file's own top level.
            func simpleName(_ name: String, _ clause: GenericArgumentClauseSyntax?) -> Bool {
                if name == "Self" { return selfMayBeNoncopyable(at: site, depth: depth) }
                var current: Syntax? = site.is(TypeAliasDeclSyntax.self) ? site : site.parent
                while let candidate = current {
                    if let own = NoncopyableValues.ownPath(of: candidate) {
                        let key = (NoncopyableValues.typePath(of: candidate) + own + [name]).joined(separator: ".")
                        if let entry = entries[key] { return means(entry, key: key, clause) }
                    }
                    if let generic = NoncopyableValues.genericParameters(of: candidate)[name] {
                        // A parameter of a type, reached through an alias, means what the extension that uses it says
                        if depth > 0, let useExtension, NoncopyableValues.ownPath(of: candidate) != nil {
                            return NoncopyableValues.genericParameters(of: Syntax(useExtension))[name] ?? false
                        }
                        return generic
                    }
                    current = candidate.parent
                }
                if let entry = entries[name] { return means(entry, key: name, clause) }
                return ["Optional", "Result"].contains(name) && arguments(clause)
            }
            func check(_ node: Syntax) -> Bool {
                if node.is(FunctionTypeSyntax.self) || node.is(MetatypeTypeSyntax.self) { return false }
                if let suppressed = node.as(SuppressedTypeSyntax.self) { return NoncopyableValues.isCopyable(suppressed.type) }
                if let identifier = node.as(IdentifierTypeSyntax.self) {
                    return simpleName(identifier.name.text, identifier.genericArgumentClause)
                }
                if let member = node.as(MemberTypeSyntax.self) {
                    // The member decides, not the type it is declared in
                    guard var path = NoncopyableValues.components(of: TypeSyntax(member)) else { return false }
                    if path.first == "Self", path.count == 2 {
                        // `Self.Value`: an associated type is noncopyable where a requirement says so
                        var current = site.parent
                        while let candidate = current {
                            let parameters = NoncopyableValues.genericParameters(of: candidate)
                            if let generic = parameters["Self.\(path[1])"] ?? parameters[path[1]] { return generic }
                            current = candidate.parent
                        }
                    }
                    if path.first == "Self", let group = Self.innermostGroup(of: site) {
                        path = NoncopyableValues.typePath(of: group) + (NoncopyableValues.ownPath(of: group) ?? []) + path.dropFirst()
                    }
                    if let (key, entry) = resolve(path, from: site) { return means(entry, key: key, member.genericArgumentClause) }
                    return ["Swift.Optional", "Swift.Result"].contains(path.joined(separator: ".")) && arguments(member.genericArgumentClause)
                }
                return node.children(viewMode: .sourceAccurate).contains(where: check)
            }
            return check(Syntax(type))
        }
    }

    /// The outermost expression that spans each of the given ranges exactly.
    final class ExpressionFinder: SyntaxAnyVisitor {
        let regions: Set<ByteRange>
        var expressions: [ByteRange: ExprSyntax] = [:]

        init(regions: Set<ByteRange>) {
            self.regions = regions
            super.init(viewMode: .sourceAccurate)
        }

        override func visitAny(_ node: Syntax) -> SyntaxVisitorContinueKind {
            if let expression = node.as(ExprSyntax.self) {
                let start = node.positionAfterSkippingLeadingTrivia.utf8Offset
                let end = node.endPositionBeforeTrailingTrivia.utf8Offset
                if start <= end {
                    let range = ByteRange(start: start, end: end)
                    if regions.contains(range), expressions[range] == nil { expressions[range] = expression }
                }
            }
            return .visitChildren
        }
    }
}
