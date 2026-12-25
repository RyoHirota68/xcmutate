import SwiftSyntax

/// The operators `decode-if-present-nil`, `decode-wrong-key` and `decode-error-to-nil`: changes to the calls of a
/// hand-written `init(from:)` that read the fields of a keyed container.
///
/// Only one shape is taken, and everything else in the initializer is left alone:
///
/// ```swift
/// init(from decoder: Decoder) throws {
///     let c = try decoder.container(keyedBy: CodingKeys.self)
///     stock = try c.decodeIfPresent(Int.self, forKey: .stock)
///     let count: Int? = try c.decode(Int.self, forKey: .count)
/// }
/// ```
///
/// - The container is a `let` at the top level of the body, bound with a plain `try` from the initializer's decoder.
/// - A call is `<container>.decode(T.self, forKey: .key)` or `decodeIfPresent`, with the type written as a name
///   (`Int`, `Foundation.URL`) and the key as an implicit member (`.stock`), in the body of the initializer itself
///   (not in a closure or a local function).
/// - An initializer in which the decoder's or a container's name is declared again (a local variable, a closure
///   parameter, a pattern) is left alone: the name may then mean another value.
///
/// Synthesized implementations have no source, nested containers are not bound from the decoder, and calls with
/// `try?` or `try!` already handle the error: none of these is taken.
final class DecodingOperatorCollector: SyntaxVisitor {
    let options: GeneratorOptions
    var candidates: [Candidate] = []
    /// The stored properties of the types declared at the top level of the file, by type name, with their declared
    /// types (nil: none written), for an initializer in an extension. A name declared by two such types maps to nil.
    private var topLevelProperties: [String: [String: TypeSyntax?]?] = [:]

    static let operators: Set<MutationOperator> = [.decodeIfPresentNil, .decodeWrongKey, .decodeErrorToNil]

    init(options: GeneratorOptions) {
        self.options = options
        super.init(viewMode: .sourceAccurate)
    }

    /// Reads the properties of the file's top-level types first: `decode-error-to-nil` needs the declared type of an
    /// assigned property, which an initializer in an extension finds in the declaration of its type.
    func collect(_ file: SourceFileSyntax) {
        guard !options.operators.isDisjoint(with: Self.operators) else { return }
        if options.operators.contains(.decodeErrorToNil) {
            for item in file.statements {
                guard let (name, members) = Self.typeMembers(item.item.as(DeclSyntax.self)) else { continue }
                topLevelProperties[name] = topLevelProperties[name] == nil ? Self.storedProperties(members) : .some(nil)
            }
        }
        walk(file)
    }

    /// One call of the shape that the operators take.
    struct DecodeCall {
        var call: FunctionCallExprSyntax
        var container: String
        /// `decode` or `decodeIfPresent`.
        var method: String
        /// The text of the decoded type (`Int`).
        var type: String
        /// The key's expression and its name.
        var key: MemberAccessExprSyntax
        var keyName: String
        /// The `try` in front of the call, when the call is its whole expression.
        var tryExpr: TryExprSyntax?
    }

    override func visit(_ node: InitializerDeclSyntax) -> SyntaxVisitorContinueKind {
        guard let decoder = Self.decoderName(of: node), let body = node.body else { return .visitChildren }
        let containers = Self.containers(in: body.statements, decoder: decoder)
        guard !containers.isEmpty else { return .visitChildren }
        // Every name that the body declares: a container's or the decoder's name declared again may mean another value
        let names = DeclaredNameFinder(viewMode: .sourceAccurate)
        names.walk(body)
        let watched = Set(containers.keys).union([decoder])
        guard watched.allSatisfy({ names.counts[$0, default: 0] == (containers[$0] == nil ? 0 : 1) }) else { return .visitChildren }

        let finder = DecodeCallFinder(containers: containers)
        finder.walk(body)
        let calls = finder.calls
        let members = options.operators.contains(.decodeErrorToNil) ? enclosingTypeProperties(of: node) : nil
        for (index, site) in calls.enumerated() {
            if let tryExpr = site.tryExpr, options.operators.contains(.decodeIfPresentNil), site.method == "decodeIfPresent",
               Self.isAssignedOrBound(tryExpr) {
                addMissingValue(site)
            }
            if options.operators.contains(.decodeWrongKey), let peer = Self.peer(of: index, in: calls) {
                addWrongKey(site, peer: peer)
            }
            if let tryExpr = site.tryExpr, options.operators.contains(.decodeErrorToNil), site.method == "decode",
               !Self.isCaught(tryExpr, in: body),
               Self.destinationIsOptional(of: tryExpr, wrapping: site.type, body: body, properties: members) {
                addSwallowedError(site, tryExpr: tryExpr)
            }
        }
        return .visitChildren
    }

    // MARK: The three changes

    /// `try c.decodeIfPresent(Int.self, forKey: .stock)` → the same call, its value dropped as a typed nil. The call is
    /// still made once, so a malformed value still throws; a missing or null field gives nil as before.
    private func addMissingValue(_ site: DecodeCall) {
        let range = site.call.trimmedByteRange
        let end = ByteRange(start: range.end, end: range.end)
        let replacement = ".flatMap { _ in \(site.type)?.none }"
        candidates.append(Candidate(
            op: .decodeIfPresentNil, node: Syntax(site.call), region: range, point: range,
            edits: [Edit(range: end, text: replacement)],
            original: site.call.trimmedDescription, replacement: "nil"))
    }

    /// `forKey: .stock` → `forKey: .reserved`, a key that the same container decodes elsewhere in the initializer with
    /// the same method and type.
    private func addWrongKey(_ site: DecodeCall, peer: DecodeCall) {
        let range = site.key.trimmedByteRange
        let replacement = "." + peer.keyName
        candidates.append(Candidate(
            op: .decodeWrongKey, node: Syntax(site.key), region: range, point: range,
            edits: [Edit(range: range, text: replacement)],
            original: site.key.trimmedDescription, replacement: replacement))
    }

    /// `try c.decode(Int.self, forKey: .count)` → `try? …`, where the value goes to a destination of type `Int?`.
    private func addSwallowedError(_ site: DecodeCall, tryExpr: TryExprSyntax) {
        let range = tryExpr.trimmedByteRange
        let keyword = tryExpr.tryKeyword.trimmedByteRange
        candidates.append(Candidate(
            op: .decodeErrorToNil, node: Syntax(tryExpr), region: range, point: range,
            edits: [Edit(range: ByteRange(start: keyword.end, end: keyword.end), text: "?")],
            original: "try", replacement: "try?"))
    }

    // MARK: Recognizing the shape

    /// The name of the decoder of `init(from decoder: Decoder)`: one parameter, labeled `from`.
    static func decoderName(of node: InitializerDeclSyntax) -> String? {
        let parameters = node.signature.parameterClause.parameters
        guard parameters.count == 1, let parameter = parameters.first, parameter.firstName.text == "from",
              node.signature.effectSpecifiers?.throwsClause != nil else { return nil }
        let name = (parameter.secondName ?? parameter.firstName).text
        return name == "_" ? nil : name
    }

    /// The containers bound at the top level of the body: `let c = try decoder.container(keyedBy: K.self)`.
    static func containers(in statements: CodeBlockItemListSyntax, decoder: String) -> [String: Int] {
        var result: [String: Int] = [:]
        for item in statements {
            guard let variable = item.item.as(VariableDeclSyntax.self), variable.bindingSpecifier.tokenKind == .keyword(.let),
                  variable.bindings.count == 1, let binding = variable.bindings.first,
                  let name = binding.pattern.as(IdentifierPatternSyntax.self)?.identifier.text,
                  binding.typeAnnotation == nil,
                  let tryExpr = binding.initializer?.value.as(TryExprSyntax.self), tryExpr.questionOrExclamationMark == nil,
                  let call = tryExpr.expression.as(FunctionCallExprSyntax.self), call.trailingClosure == nil,
                  let member = call.calledExpression.as(MemberAccessExprSyntax.self), member.declName.baseName.text == "container",
                  member.base?.as(DeclReferenceExprSyntax.self)?.baseName.text == decoder,
                  call.arguments.count == 1, call.arguments.first?.label?.text == "keyedBy" else { continue }
            result[name] = item.positionAfterSkippingLeadingTrivia.utf8Offset
        }
        return result
    }

    /// The text of `T` in `T.self` when `T` is a name or a dotted name without generic arguments.
    static func typeName(_ expr: ExprSyntax) -> String? {
        guard let member = expr.as(MemberAccessExprSyntax.self), member.declName.baseName.tokenKind == .keyword(.self),
              member.declName.argumentNames == nil, let base = member.base, isDottedName(base) else { return nil }
        return base.trimmedDescription
    }

    private static func isDottedName(_ expr: ExprSyntax) -> Bool {
        if let reference = expr.as(DeclReferenceExprSyntax.self) {
            return reference.argumentNames == nil && reference.baseName.isIdentifierToken
        }
        if let member = expr.as(MemberAccessExprSyntax.self), let base = member.base {
            return member.declName.argumentNames == nil && member.declName.baseName.isIdentifierToken && isDottedName(base)
        }
        return false
    }

    /// Whether the `try` is the value of an assignment (`stock = try …`) or of a binding (`let stock = try …`).
    static func isAssignedOrBound(_ tryExpr: TryExprSyntax) -> Bool {
        guard let parent = tryExpr.parent else { return false }
        if let infix = parent.as(InfixOperatorExprSyntax.self) {
            return infix.operator.is(AssignmentExprSyntax.self) && infix.rightOperand.id == tryExpr.id
                && !infix.leftOperand.is(DiscardAssignmentExprSyntax.self)
        }
        if let clause = parent.as(InitializerClauseSyntax.self), let binding = clause.parent?.as(PatternBindingSyntax.self) {
            return !binding.pattern.is(WildcardPatternSyntax.self)
        }
        return false
    }

    /// The site that `decode-wrong-key` takes the key of: the next call after `index` (in the order of the source, from
    /// the start again after the last) on the same container, with the same method and type and another key.
    static func peer(of index: Int, in calls: [DecodeCall]) -> DecodeCall? {
        let site = calls[index]
        let order = calls[(index + 1)...] + calls[..<index]
        return order.first { other in
            other.container == site.container && other.method == site.method && other.type == site.type && other.keyName != site.keyName
        }
    }

    /// Whether a `do` with a `catch` in the body encloses the `try`: the error may already end in a value there
    /// (`catch { count = nil }`), and `try?` would then change nothing.
    static func isCaught(_ tryExpr: TryExprSyntax, in body: CodeBlockSyntax) -> Bool {
        var current = tryExpr.parent
        while let node = current, node.id != body.id {
            if let doStmt = node.as(DoStmtSyntax.self), !doStmt.catchClauses.isEmpty { return true }
            current = node.parent
        }
        return false
    }

    /// Whether the value of `tryExpr` goes to a destination whose declared type is `T?` (or `Optional<T>`), with `T` the
    /// decoded type: then `try?` gives the same type. A local binding needs its type written. An assigned name is a
    /// local constant or variable when the body declares that name: one declaration, at the top level of the body
    /// before the assignment, with its type written (a name declared anywhere else in the body is left alone). When
    /// the body does not declare it, it is a stored property of the initializer's type (`properties`).
    static func destinationIsOptional(of tryExpr: TryExprSyntax, wrapping type: String, body: CodeBlockSyntax,
                                      properties: [String: TypeSyntax?]?) -> Bool {
        guard let parent = tryExpr.parent else { return false }
        if let clause = parent.as(InitializerClauseSyntax.self), let binding = clause.parent?.as(PatternBindingSyntax.self) {
            guard binding.pattern.is(IdentifierPatternSyntax.self), let annotation = binding.typeAnnotation?.type else { return false }
            return Self.isOptional(annotation, wrapping: type)
        }
        guard let infix = parent.as(InfixOperatorExprSyntax.self), infix.operator.is(AssignmentExprSyntax.self),
              infix.rightOperand.id == tryExpr.id else { return false }
        let name: String
        let viaSelf: Bool
        if let reference = infix.leftOperand.as(DeclReferenceExprSyntax.self), reference.argumentNames == nil {
            name = reference.baseName.text
            viaSelf = false
        } else if let member = infix.leftOperand.as(MemberAccessExprSyntax.self), member.declName.argumentNames == nil,
                  member.base?.as(DeclReferenceExprSyntax.self)?.baseName.tokenKind == .keyword(.self) {
            name = member.declName.baseName.text
            viaSelf = true
        } else {
            return false
        }
        let locals = LocalBindingFinder(name: name, viewMode: .sourceAccurate)
        locals.walk(body)
        if !viaSelf, !locals.bindings.isEmpty {
            let topLevel = Set(body.statements.map(\.id))
            guard locals.bindings.count == 1, let local = locals.bindings.first, let annotation = local.type,
                  let statement = local.statement, topLevel.contains(statement.id),
                  statement.endPosition <= tryExpr.position else { return false }
            return isOptional(annotation, wrapping: type)
        }
        guard let properties, let declared = properties[name], let declared else { return false }
        return isOptional(declared, wrapping: type)
    }

    /// `T?` or `Optional<T>` (also `Swift.Optional<T>`), with `T` written as `wrapped`.
    static func isOptional(_ type: TypeSyntax, wrapping wrapped: String) -> Bool {
        if let optional = type.as(OptionalTypeSyntax.self) {
            return optional.wrappedType.trimmedDescription == wrapped
        }
        let generic: GenericArgumentClauseSyntax?
        if let identifier = type.as(IdentifierTypeSyntax.self), identifier.name.text == "Optional" {
            generic = identifier.genericArgumentClause
        } else if let member = type.as(MemberTypeSyntax.self), member.name.text == "Optional", member.baseType.trimmedDescription == "Swift" {
            generic = member.genericArgumentClause
        } else {
            return false
        }
        guard let arguments = generic?.arguments, arguments.count == 1, let argument = arguments.first else { return false }
        return argument.argument.trimmedDescription == wrapped
    }

    /// The stored properties of the type that the initializer belongs to: those of the declaration that holds it, or
    /// for an extension `extension Item`, those of the type of that name declared at the top level of this file.
    /// nil when they are not known (an enum, another kind of extension, a type declared elsewhere).
    func enclosingTypeProperties(of node: InitializerDeclSyntax) -> [String: TypeSyntax?]? {
        var current = node.parent
        while let ancestor = current {
            if let decl = ancestor.as(DeclSyntax.self) {
                if let (_, members) = Self.typeMembers(decl) { return Self.storedProperties(members) }
                if let ext = decl.as(ExtensionDeclSyntax.self), let type = ext.extendedType.as(IdentifierTypeSyntax.self),
                   type.genericArgumentClause == nil {
                    return topLevelProperties[type.name.text] ?? nil
                }
                return nil
            }
            current = ancestor.parent
        }
        return nil
    }

    /// The name and members of a struct, class or actor.
    static func typeMembers(_ decl: DeclSyntax?) -> (String, MemberBlockSyntax)? {
        if let decl = decl?.as(StructDeclSyntax.self) { return (decl.name.text, decl.memberBlock) }
        if let decl = decl?.as(ClassDeclSyntax.self) { return (decl.name.text, decl.memberBlock) }
        if let decl = decl?.as(ActorDeclSyntax.self) { return (decl.name.text, decl.memberBlock) }
        return nil
    }

    /// The stored properties of a type, with their written types (nil where none is written, or for a name declared
    /// twice, as in two branches of `#if`; properties inside `#if` are not read).
    static func storedProperties(_ members: MemberBlockSyntax) -> [String: TypeSyntax?] {
        var found: [String: TypeSyntax?] = [:]
        for item in members.members {
            guard let variable = item.decl.as(VariableDeclSyntax.self),
                  !variable.modifiers.contains(where: { $0.name.tokenKind == .keyword(.static) || $0.name.tokenKind == .keyword(.class) })
            else { continue }
            let bindings = Array(variable.bindings)
            for (index, binding) in bindings.enumerated() {
                guard let pattern = binding.pattern.as(IdentifierPatternSyntax.self) else { continue }
                // A computed property cannot be assigned in an initializer of the shape taken
                if let accessors = binding.accessorBlock, case .getter = accessors.accessors { continue }
                // `let a, b: Int?`: the type written on a later binding is that of the earlier ones without a type or
                // an initial value of their own (`var a = 0, b: Int?` gives `a` the type of `0`)
                var type = binding.typeAnnotation?.type
                if type == nil, binding.initializer == nil {
                    for later in bindings[(index + 1)...] {
                        if let written = later.typeAnnotation?.type { type = written; break }
                        if later.initializer != nil { break }
                    }
                }
                let name = pattern.identifier.text
                if found[name] != nil { found[name] = .some(nil) } else { found[name] = type }
            }
        }
        return found
    }
}

/// The decode calls of an initializer's body, in the order of the source; closures, local functions and local types
/// are not entered.
private final class DecodeCallFinder: SyntaxVisitor {
    let containers: [String: Int]
    var calls: [DecodingOperatorCollector.DecodeCall] = []

    init(containers: [String: Int]) {
        self.containers = containers
        super.init(viewMode: .sourceAccurate)
    }

    override func visit(_ node: ClosureExprSyntax) -> SyntaxVisitorContinueKind { .skipChildren }
    override func visit(_ node: FunctionDeclSyntax) -> SyntaxVisitorContinueKind { .skipChildren }
    override func visit(_ node: StructDeclSyntax) -> SyntaxVisitorContinueKind { .skipChildren }
    override func visit(_ node: ClassDeclSyntax) -> SyntaxVisitorContinueKind { .skipChildren }
    override func visit(_ node: EnumDeclSyntax) -> SyntaxVisitorContinueKind { .skipChildren }
    override func visit(_ node: ActorDeclSyntax) -> SyntaxVisitorContinueKind { .skipChildren }
    override func visit(_ node: AccessorBlockSyntax) -> SyntaxVisitorContinueKind { .skipChildren }

    override func visit(_ node: FunctionCallExprSyntax) -> SyntaxVisitorContinueKind {
        guard let member = node.calledExpression.as(MemberAccessExprSyntax.self), member.declName.argumentNames == nil,
              ["decode", "decodeIfPresent"].contains(member.declName.baseName.text),
              let container = member.base?.as(DeclReferenceExprSyntax.self), container.argumentNames == nil,
              let bound = containers[container.baseName.text], bound < node.positionAfterSkippingLeadingTrivia.utf8Offset,
              node.trailingClosure == nil, node.additionalTrailingClosures.isEmpty, node.arguments.count == 2 else { return .visitChildren }
        let arguments = Array(node.arguments)
        guard arguments[0].label == nil, let type = DecodingOperatorCollector.typeName(arguments[0].expression),
              arguments[1].label?.text == "forKey", let key = arguments[1].expression.as(MemberAccessExprSyntax.self), key.base == nil,
              key.declName.argumentNames == nil, key.declName.baseName.isIdentifierToken else { return .visitChildren }
        // The `try` that covers the call: the call is its whole expression. A call under `try?` or `try!` is not taken.
        var tryExpr: TryExprSyntax?
        var ancestor = node.parent
        while let current = ancestor {
            if let found = current.as(TryExprSyntax.self) {
                guard found.questionOrExclamationMark == nil else { return .visitChildren }
                if found.expression.id == node.id { tryExpr = found }
                break
            }
            if current.is(CodeBlockItemSyntax.self) || current.is(CodeBlockSyntax.self) { break }
            ancestor = current.parent
        }
        calls.append(.init(call: node, container: container.baseName.text, method: member.declName.baseName.text, type: type,
                           key: key, keyName: key.declName.baseName.text, tryExpr: tryExpr))
        return .visitChildren
    }
}

/// How often each name is declared in a body: variables and constants, closure and local function parameters,
/// patterns of `case`, `for`, `catch` and optional bindings.
private final class DeclaredNameFinder: SyntaxVisitor {
    var counts: [String: Int] = [:]

    override func visit(_ node: IdentifierPatternSyntax) -> SyntaxVisitorContinueKind {
        counts[node.identifier.text, default: 0] += 1
        return .visitChildren
    }

    override func visit(_ node: ClosureShorthandParameterSyntax) -> SyntaxVisitorContinueKind {
        counts[node.name.text, default: 0] += 1
        return .visitChildren
    }

    override func visit(_ node: ClosureParameterSyntax) -> SyntaxVisitorContinueKind {
        counts[(node.secondName ?? node.firstName).text, default: 0] += 1
        return .visitChildren
    }

    override func visit(_ node: FunctionParameterSyntax) -> SyntaxVisitorContinueKind {
        counts[(node.secondName ?? node.firstName).text, default: 0] += 1
        return .visitChildren
    }

    override func visit(_ node: ClosureCaptureSyntax) -> SyntaxVisitorContinueKind {
        counts[node.name.text, default: 0] += 1
        return .visitChildren
    }

    override func visit(_ node: FunctionDeclSyntax) -> SyntaxVisitorContinueKind {
        counts[node.name.text, default: 0] += 1
        return .visitChildren
    }
}

/// The declarations of one name in a body: for a constant or variable, its written type (nil where none is written)
/// and the statement of the body's code that holds it; nil for both for any other declaration (a parameter, a pattern).
private final class LocalBindingFinder: SyntaxVisitor {
    struct Binding {
        var type: TypeSyntax?
        var statement: CodeBlockItemSyntax?
    }

    let name: String
    var bindings: [Binding] = []

    init(name: String, viewMode: SyntaxTreeViewMode) {
        self.name = name
        super.init(viewMode: viewMode)
    }

    override func visit(_ node: IdentifierPatternSyntax) -> SyntaxVisitorContinueKind {
        guard node.identifier.text == name else { return .visitChildren }
        guard let binding = node.parent?.as(PatternBindingSyntax.self), binding.pattern.id == node.id,
              let list = binding.parent?.as(PatternBindingListSyntax.self), list.count == 1,
              let statement = list.parent?.parent?.as(CodeBlockItemSyntax.self) else {
            bindings.append(Binding())
            return .visitChildren
        }
        bindings.append(Binding(type: binding.typeAnnotation?.type, statement: statement))
        return .visitChildren
    }

    override func visit(_ node: FunctionParameterSyntax) -> SyntaxVisitorContinueKind {
        if (node.secondName ?? node.firstName).text == name { bindings.append(Binding()) }
        return .visitChildren
    }

    override func visit(_ node: ClosureShorthandParameterSyntax) -> SyntaxVisitorContinueKind {
        if node.name.text == name { bindings.append(Binding()) }
        return .visitChildren
    }

    override func visit(_ node: ClosureParameterSyntax) -> SyntaxVisitorContinueKind {
        if (node.secondName ?? node.firstName).text == name { bindings.append(Binding()) }
        return .visitChildren
    }
}

extension TokenSyntax {
    /// An identifier (also a backquoted one), not a keyword such as `self` or `init`.
    fileprivate var isIdentifierToken: Bool {
        if case .identifier = tokenKind { return true }
        return false
    }
}
