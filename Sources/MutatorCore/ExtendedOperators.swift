import SwiftSyntax

/// The operators for return values and control flow (return value replacement, early return, condition removal, continue ↔ break, removing normalization calls).
final class ExtendedOperatorCollector: SyntaxVisitor {
    let options: GeneratorOptions
    var candidates: [Candidate] = []

    init(options: GeneratorOptions) {
        self.options = options
        super.init(viewMode: .sourceAccurate)
    }

    // MARK: return-value

    override func visit(_ node: ReturnStmtSyntax) -> SyntaxVisitorContinueKind {
        guard options.operators.contains(.returnValue), var expr = node.expression,
              let owner = Self.returningDecl(of: Syntax(node)) else { return .visitChildren }
        // For `return try f()` / `return await f()`, replace the inside of the try / await (since it cannot be placed inside a ternary branch)
        while true {
            if let t = expr.as(TryExprSyntax.self) { expr = t.expression } else if let a = expr.as(AwaitExprSyntax.self) { expr = a.expression } else { break }
        }
        let text = expr.trimmedDescription
        if text == "self" || text == "Self()" { return .visitChildren }
        // `return switch …` / `return if …` cannot be placed inside a ternary branch
        if expr.is(SwitchExprSyntax.self) || expr.is(IfExprSyntax.self) { return .visitChildren }
        let range = expr.trimmedByteRange

        var replacements: [String] = []
        if let member = Self.implicitMember(expr) {
            // Another enum case returned in the same function
            let others = Self.returnedImplicitMembers(in: owner).filter { $0 != member }
            replacements = others.prefix(options.maxReturnAlternatives).map { ".\($0)" }
        } else if let type = Self.returnType(of: owner), let value = Self.defaultValue(for: type), value != text,
                  !(value == "0" && ["0", "0.0"].contains(text)) {
            replacements = [value]
        }
        for replacement in replacements {
            candidates.append(Candidate(
                op: .returnValue, node: Syntax(expr), region: range, point: range,
                edits: [Edit(range: range, text: replacement)], original: text, replacement: replacement))
        }
        return .visitChildren
    }

    /// A declaration whose return type is known (function, get accessor, subscript). nil for closures and initializers.
    static func returningDecl(of node: Syntax) -> Syntax? {
        var current = node.parent
        while let n = current {
            switch n.kind {
            case .closureExpr, .initializerDecl, .deinitializerDecl, .sourceFile:
                return nil
            case .functionDecl, .subscriptDecl:
                return n
            case .accessorDecl:
                return n.as(AccessorDeclSyntax.self)?.accessorSpecifier.tokenKind == .keyword(.get) ? n : nil
            case .patternBinding:
                return n
            default:
                current = n.parent
            }
        }
        return nil
    }

    static func returnType(of owner: Syntax) -> TypeSyntax? {
        if let f = owner.as(FunctionDeclSyntax.self) { return f.signature.returnClause?.type }
        if let s = owner.as(SubscriptDeclSyntax.self) { return s.returnClause.type }
        var current: Syntax? = owner
        while let n = current {
            if let binding = n.as(PatternBindingSyntax.self) { return binding.typeAnnotation?.type }
            current = n.parent
        }
        return nil
    }

    /// "Another value" that can be built from the declared type, decided by its outermost syntax node: an optional
    /// (`T?`, `Optional<T>`) gives `nil`, an array (`[T]`, `Array<T>`, `Set<T>`) `[]`, a dictionary (`[K: V]`,
    /// `Dictionary<K, V>`) `[:]`, `String` `""` and a number type `0`. nil for anything else: a function type (also one
    /// that returns an optional, `() -> Int?`), a member type (`Array<Int>.Index`), an implicitly unwrapped optional,
    /// a parenthesized type, a type with an attribute, a generic parameter, an alias, `Bool`, or a type that does not parse.
    static func defaultValue(for type: TypeSyntax) -> String? {
        if type.hasError { return nil }
        // `sending T?`: a specifier does not change which values the type has. An attribute is left alone.
        if let attributed = type.as(AttributedTypeSyntax.self) {
            return attributed.attributes.isEmpty ? defaultValue(for: attributed.baseType) : nil
        }
        if type.is(OptionalTypeSyntax.self) { return "nil" }
        if type.is(ArrayTypeSyntax.self) { return "[]" }
        if type.is(DictionaryTypeSyntax.self) { return "[:]" }
        guard let identifier = type.as(IdentifierTypeSyntax.self) else { return nil }
        let name = identifier.name.text
        guard let arguments = identifier.genericArgumentClause?.arguments else {
            if name == "String" { return "\"\"" }
            return numericTypes.contains(name) ? "0" : nil
        }
        switch (name, arguments.count) {
        case ("Optional", 1): return "nil"
        case ("Array", 1), ("Set", 1): return "[]"
        case ("Dictionary", 2): return "[:]"
        default: return nil
        }
    }

    private static let numericTypes: Set<String> = [
        "Int", "Int8", "Int16", "Int32", "Int64", "UInt", "UInt8", "UInt16", "UInt32", "UInt64",
        "Double", "Float", "CGFloat", "TimeInterval", "Decimal",
    ]

    /// If this is an implicit member expression without arguments (`.noVariant`), its name.
    static func implicitMember(_ expr: ExprSyntax) -> String? {
        guard let member = expr.as(MemberAccessExprSyntax.self), member.base == nil,
              member.declName.argumentNames == nil else { return nil }
        return member.declName.baseName.text
    }

    /// Implicit member expressions that appear, within the declaration (excluding nested closures and functions), as return expressions or their ternary branches (in order of appearance).
    static func returnedImplicitMembers(in owner: Syntax) -> [String] {
        final class Finder: SyntaxVisitor {
            var names: [String] = []
            let root: Syntax
            init(root: Syntax) { self.root = root; super.init(viewMode: .sourceAccurate) }
            override func visit(_ node: ClosureExprSyntax) -> SyntaxVisitorContinueKind { .skipChildren }
            override func visit(_ node: FunctionDeclSyntax) -> SyntaxVisitorContinueKind { node.id == root.id ? .visitChildren : .skipChildren }
            override func visit(_ node: ReturnStmtSyntax) -> SyntaxVisitorContinueKind {
                guard let expr = node.expression else { return .skipChildren }
                var exprs = [expr]
                if let ternary = expr.as(TernaryExprSyntax.self) { exprs = [ternary.thenExpression, ternary.elseExpression] }
                for e in exprs {
                    if let name = ExtendedOperatorCollector.implicitMember(e), !names.contains(name) { names.append(name) }
                }
                return .skipChildren
            }
        }
        let finder = Finder(root: owner)
        finder.walk(owner)
        return finder.names
    }

    // MARK: early-return

    override func visit(_ node: FunctionDeclSyntax) -> SyntaxVisitorContinueKind {
        guard options.operators.contains(.earlyReturn), let body = node.body,
              let last = body.statements.last?.item.as(ReturnStmtSyntax.self), let expr = last.expression else {
            return .visitChildren
        }
        // The last statement is `return flag` or `return flag ? A : B` (A is an implicit member, a literal, or nil)
        var flag: String?
        var value: String?
        if let ref = expr.as(DeclReferenceExprSyntax.self) {
            flag = ref.baseName.text
            value = "true"
        } else if let ternary = expr.as(TernaryExprSyntax.self), let ref = ternary.condition.as(DeclReferenceExprSyntax.self),
                  Self.isSimpleValue(ternary.thenExpression) {
            flag = ref.baseName.text
            value = ternary.thenExpression.trimmedDescription
        }
        guard let flag, let value else { return .visitChildren }
        // The flag is a local variable declared directly in the body as `var flag = false`
        let declared = body.statements.contains { item in
            guard let variable = item.item.as(VariableDeclSyntax.self), variable.bindingSpecifier.tokenKind == .keyword(.var) else { return false }
            return variable.bindings.contains { binding in
                binding.pattern.trimmedDescription == flag
                    && binding.initializer?.value.as(BooleanLiteralExprSyntax.self)?.literal.tokenKind == .keyword(.false)
            }
        }
        guard declared else { return .visitChildren }

        final class AssignmentFinder: SyntaxVisitor {
            let flag: String
            var found: [(InfixOperatorExprSyntax, Bool)] = []
            init(flag: String) { self.flag = flag; super.init(viewMode: .sourceAccurate) }
            override func visit(_ node: ClosureExprSyntax) -> SyntaxVisitorContinueKind { .skipChildren }
            override func visit(_ node: FunctionDeclSyntax) -> SyntaxVisitorContinueKind { .skipChildren }
            override func visit(_ node: InfixOperatorExprSyntax) -> SyntaxVisitorContinueKind {
                if node.operator.is(AssignmentExprSyntax.self),
                   node.leftOperand.as(DeclReferenceExprSyntax.self)?.baseName.text == flag,
                   node.rightOperand.as(BooleanLiteralExprSyntax.self)?.literal.tokenKind == .keyword(.true),
                   node.parent?.is(CodeBlockItemSyntax.self) == true {
                    var inLoop = false
                    var current = node.parent
                    while let n = current, !n.is(FunctionDeclSyntax.self) {
                        if n.is(ForStmtSyntax.self) || n.is(WhileStmtSyntax.self) || n.is(RepeatStmtSyntax.self) { inLoop = true }
                        current = n.parent
                    }
                    found.append((node, inLoop))
                }
                return .visitChildren
            }
        }
        let finder = AssignmentFinder(flag: flag)
        finder.walk(body)
        for (assignment, inLoop) in finder.found where inLoop {
            let range = assignment.trimmedByteRange
            let replacement = "return \(value)"
            candidates.append(Candidate(
                op: .earlyReturn, node: Syntax(assignment), region: range, point: range,
                edits: [Edit(range: range, text: replacement)],
                original: assignment.trimmedDescription, replacement: replacement))
        }
        return .visitChildren
    }

    static func isSimpleValue(_ expr: ExprSyntax) -> Bool {
        implicitMember(expr) != nil || expr.is(BooleanLiteralExprSyntax.self) || expr.is(IntegerLiteralExprSyntax.self)
            || expr.is(NilLiteralExprSyntax.self) || expr.is(FloatLiteralExprSyntax.self)
            || (expr.as(StringLiteralExprSyntax.self).map { $0.segments.allSatisfy { $0.is(StringSegmentSyntax.self) } } ?? false)
    }

    // MARK: condition-removal

    override func visit(_ node: ConditionElementListSyntax) -> SyntaxVisitorContinueKind {
        guard options.operators.contains(.conditionRemoval), node.count >= 2,
              node.parent?.is(IfExprSyntax.self) == true || node.parent?.is(GuardStmtSyntax.self) == true else {
            return .visitChildren
        }
        for element in node {
            guard case let .expression(expr) = element.condition,
                  !expr.is(TryExprSyntax.self), !expr.is(AwaitExprSyntax.self),
                  expr.as(BooleanLiteralExprSyntax.self)?.literal.tokenKind != .keyword(.true) else { continue }
            let range = expr.trimmedByteRange
            candidates.append(Candidate(
                op: .conditionRemoval, node: Syntax(expr), region: range, point: range,
                edits: [Edit(range: range, text: "true")],
                original: expr.trimmedDescription, replacement: "true"))
        }
        return .visitChildren
    }

    // MARK: loop-control

    override func visit(_ node: ContinueStmtSyntax) -> SyntaxVisitorContinueKind {
        if options.operators.contains(.loopControl), node.label == nil, Self.enclosingLoop(of: Syntax(node), allowSwitch: true),
           !Self.breakIsEquivalent(to: Syntax(node)), !Self.breakLeavesUninitialized(Syntax(node)),
           !Self.breakEndsBadly(Syntax(node)) {
            add(loopControl: Syntax(node), original: "continue", replacement: "break")
        }
        return .visitChildren
    }

    override func visit(_ node: BreakStmtSyntax) -> SyntaxVisitorContinueKind {
        // Turning a break inside a switch into continue is equivalent if no statement of the loop body follows the switch
        if options.operators.contains(.loopControl), node.label == nil, Self.enclosingLoop(of: Syntax(node), allowSwitch: true),
           !Self.breakIsEquivalent(to: Syntax(node)) {
            add(loopControl: Syntax(node), original: "break", replacement: "continue")
        }
        return .visitChildren
    }

    private func add(loopControl node: Syntax, original: String, replacement: String) {
        guard node.parent?.is(CodeBlockItemSyntax.self) == true else { return }
        let range = node.trimmedByteRange
        candidates.append(Candidate(
            op: .loopControl, node: node, region: range, point: range,
            edits: [Edit(range: range, text: replacement)], original: original, replacement: replacement))
    }

    /// Whether turning a `continue` inside a `switch` into `break` is equivalent. `break` only leaves the `switch`, so
    /// it is equivalent if no statement runs between the `switch` and the end of the loop body (i.e. it is the last statement at every level).
    static func breakIsEquivalent(to node: Syntax) -> Bool {
        var current = node.parent
        var switchNode: Syntax?
        while let n = current {
            if n.is(SwitchExprSyntax.self) { switchNode = n; break }
            if n.is(ForStmtSyntax.self) || n.is(WhileStmtSyntax.self) || n.is(RepeatStmtSyntax.self) { return false }
            current = n.parent
        }
        guard var item: Syntax = switchNode else { return false }
        // From the switch upward until the loop body is reached, it must be the last statement in every statement list
        while let parent = item.parent {
            if let list = parent.as(CodeBlockItemListSyntax.self) {
                guard list.last?.id == item.id else { return false }
                if let block = list.parent?.as(CodeBlockSyntax.self), let owner = block.parent,
                   owner.is(ForStmtSyntax.self) || owner.is(WhileStmtSyntax.self) || owner.is(RepeatStmtSyntax.self) {
                    // In any loop, both continue and "leave the switch and reach the end of the body" proceed next to the condition evaluation (or the next element)
                    _ = owner
                    return true
                }
            }
            if parent.is(ClosureExprSyntax.self) || parent.is(FunctionDeclSyntax.self) { return false }
            item = parent
        }
        return false
    }

    /// Whether turning a `continue` inside a `switch` into `break` may make the function not compile because of a
    /// variable declared without a value before the `switch`. The `continue` skips the statements after the `switch`,
    /// and the `break` runs them: a `let value: Int` that the other cases assign is then read after the `switch` on a
    /// path that has not assigned it (or, for a `let` that the `continue`'s case assigned, assigned a second time), and
    /// the compiler refuses the whole function, so every mutant of it is lost as CompileError.
    /// A variable counts when it is declared without a value and is not given one by Swift (an optional `var` starts as
    /// `nil`; a computed or wrapped variable is not stored that way), and is not assigned by a plain `name = …`
    /// statement that runs before the `switch`. Conservative: any use of it after the `switch` in the loop body counts
    /// (an assignment in a branch before the `switch` does not make it assigned), unless the `continue`'s case assigns
    /// it in a statement before the `continue` and nothing after the `switch` assigns it again.
    static func breakLeavesUninitialized(_ node: Syntax) -> Bool {
        // The innermost switch that the break would leave, and the nodes from the continue up to it. (The caller has
        // checked that a loop comes before any closure or function, so the walk ends at a switch or at that loop.)
        var current = node.parent
        var switchNode: Syntax?
        var path: [Syntax] = [node]
        while let n = current {
            if n.is(SwitchExprSyntax.self) { switchNode = n; break }
            if n.is(ForStmtSyntax.self) || n.is(WhileStmtSyntax.self) || n.is(RepeatStmtSyntax.self) { return false }
            path.append(n)
            current = n.parent
        }
        guard let switchNode else { return false }
        // Names that the continue's case assigns (`name = …`) in a statement before the continue. A name that the case
        // binds anywhere (its pattern, a declaration, `if var`, `guard let`, inside `#if` too) may be another variable,
        // so it does not count
        var assignedInCase: Set<String> = []
        var declaredInCase: Set<String> = []
        for item in path {
            if let switchCase = item.as(SwitchCaseSyntax.self) {
                declaredInCase.formUnion(boundNames(in: Syntax(switchCase)))
            }
            guard let list = item.parent?.as(CodeBlockItemListSyntax.self) else { continue }
            for statement in list {
                if statement.id == item.id { break }
                if let name = assignedName(statement) { assignedInCase.insert(name) }
            }
        }
        assignedInCase.subtract(declaredInCase)
        // From the switch outward: variables declared without a value before it (up to the declaration that holds the
        // loop), and the statements after it that the break would run (up to the loop body). A name means the innermost
        // declaration of it that is in scope, so each statement list is read from the switch backward: a plain
        // assignment (`name = …`) belongs to the first declaration of its name found before it, and a declaration
        // hides those of the same name further out
        var declared: [String: Bool] = [:]  // name: whether it is a `let`; only those not assigned before the switch
        var seen: Set<String> = []          // every name declared so far, with or without a value
        var pendingAssigned: Set<String> = []  // assigned before the switch, by a declaration not found yet
        var localFunctions: [String: Set<String>] = [:]  // a function declared before the switch: the names its body uses
        func record(_ function: FunctionDeclSyntax) {
            guard let body = function.body else { return }
            localFunctions[name(of: function.name), default: []].formUnion(referencedNames(in: Syntax(body)))
        }
        var after: [Syntax] = []
        var insideLoop = true
        var afterACatch = false  // a `do` around the loop has a catch, which may go on with the statements after the `do`
        var item = switchNode
        while let parent = item.parent {
            // The walk stops at the closure or the declaration that holds the loop (an accessor block's body is held by
            // its variable or subscript declaration, with no statement list between them)
            if parent.is(ClosureExprSyntax.self)
                || (parent.isProtocol(DeclSyntaxProtocol.self) && !parent.is(IfConfigDeclSyntax.self)) { break }
            if let list = parent.as(CodeBlockItemListSyntax.self) {
                let statements = Array(list)
                let index = statements.firstIndex { $0.id == item.id } ?? statements.count
                if insideLoop || afterACatch { after += statements.dropFirst(index + 1).map(Syntax.init) }
                for statement in statements[..<index].reversed() {
                    if statement.item.is(VariableDeclSyntax.self) || statement.item.is(IfConfigDeclSyntax.self) {
                        // The declarations of every clause of an `#if` count, whichever clause is active: a name left
                        // without a value in one clause counts, as a `let` if one clause makes it a `let`, and it hides
                        // no outer declaration of its name (the active clause may not declare it). An assignment inside
                        // an `#if` does not count
                        let isIfConfig = statement.item.is(IfConfigDeclSyntax.self)
                        let inner = statementsOpeningIfConfig(statement)
                        let variables = inner.compactMap { $0.item.as(VariableDeclSyntax.self) }
                        var uninitialized: [String: Bool] = [:]
                        for variable in variables {
                            for (name, isLet) in uninitializedNames(variable) { uninitialized[name] = (uninitialized[name] ?? false) || isLet }
                        }
                        let names = Set(variables.flatMap { $0.bindings.flatMap { boundNames(in: Syntax($0.pattern)) } })
                        for name in names where !seen.contains(name) {
                            if !isIfConfig { seen.insert(name) }
                            if let isLet = uninitialized[name], !pendingAssigned.contains(name) { declared[name] = (declared[name] ?? false) || isLet }
                        }
                        for function in inner.compactMap({ $0.item.as(FunctionDeclSyntax.self) }) { record(function) }
                        // A computed variable reads what its accessors read, as a local function does
                        for binding in variables.flatMap(\.bindings) {
                            guard let accessors = binding.accessorBlock else { continue }
                            for name in boundNames(in: Syntax(binding.pattern)) {
                                localFunctions[name, default: []].formUnion(referencedNames(in: Syntax(accessors)))
                            }
                        }
                    } else if let function = statement.item.as(FunctionDeclSyntax.self) {
                        record(function)
                    } else if let name = assignedName(statement) {
                        pendingAssigned.insert(name)
                    }
                }
            }
            // A `catch` of a `do` whose body holds the switch runs after it too (when a later statement throws), also
            // when the `do` holds the whole loop, and so may the statements after the `do`
            if let doStatement = parent.as(DoStmtSyntax.self), doStatement.body.id == item.id, !doStatement.catchClauses.isEmpty {
                after += doStatement.catchClauses.map(Syntax.init)
                // (inside the loop body, the statements after the `do` are already counted)
                if !insideLoop { afterACatch = true }
            }
            if parent.is(ForStmtSyntax.self) || parent.is(WhileStmtSyntax.self) || parent.is(RepeatStmtSyntax.self) { insideLoop = false }
            item = parent
        }
        var read = after.reduce(into: Set<String>()) { $0.formUnion(referencedNames(in: $1)) }
        // A call of a local function uses what its body uses (and what the functions it calls use)
        while true {
            let more = localFunctions.filter { read.contains($0.key) }.values.reduce(read) { $0.union($1) }
            if more == read { break }
            read = more
        }
        let assignedAfter = after.reduce(into: Set<String>()) { $0.formUnion(assignedNames(in: $1)) }
        return declared.contains { name, isLet in
            guard read.contains(name) else { return false }
            // Assigned by the case before the continue: the break reaches the statements after the switch with a value,
            // unless one of them assigns a `let` again
            if assignedInCase.contains(name) { return isLet && assignedAfter.contains(name) }
            return true
        }
    }

    /// Whether turning a `continue` that leaves no `switch` into `break` may make the function not compile because the
    /// `break` reaches a point that was unreachable. A `while` or `repeat … while` loop that nothing else leaves may be
    /// one that the compiler folds into a loop that never ends (`while true`, and also `while 1 < 2`, `Int(1) > 0`, or a
    /// local `let t = true` or never-written `var t = true`), so the point after it was unreachable, and the `break`
    /// makes it reachable: a function that returns a value then ends without a `return` ("missing return"), an `init`
    /// without assigning every stored property, a `defer` or a later statement reads a variable not yet assigned. The
    /// error is on the closing brace, so every mutant of the function is lost as CompileError (#675).
    /// A condition that reads a parameter (or `self`) or binds a value (`while let`, `while case`) is not folded, so
    /// the point after the loop is reachable already and the `break` adds no new end. Otherwise control that leaves the
    /// loop is known to end well only when the statements after the loop's own statement list are skipped (they run only
    /// if the loop ends, and Swift warns that they never do), no `defer` comes before the loop, it is not in the `else`
    /// of a `guard`, and either nothing follows it up to the end of the body of the function or closure (or an outer
    /// loop, which goes on) and that body returns nothing (a `func` without a return type or with `Void`, a `set` /
    /// `willSet` / `didSet`, a closure with a `-> Void` or with a `return` of its own and none of a value), or
    /// something follows it at a higher level that reads no variable declared without a value before it, outside an
    /// `init`. A local declaration other than a variable, and an `#if`, after the loop do not count as following it;
    /// a `break` inside an `#if` does not count as leaving it (its clause may not be compiled).
    static func breakEndsBadly(_ node: Syntax) -> Bool {
        // The loop that the continue continues; with a switch in between, the break leaves only the switch (#622)
        var current = node.parent
        var loop: Syntax?
        while let n = current {
            if n.is(SwitchExprSyntax.self) || n.is(ForStmtSyntax.self) { return false }
            if n.is(WhileStmtSyntax.self) || n.is(RepeatStmtSyntax.self) { loop = n; break }
            current = n.parent
        }
        guard let loop else { return false }
        let labeled = loop.parent?.as(LabeledStmtSyntax.self)
        if leavesByBreak(loop, label: labeled.map { name(of: $0.label) }) { return false }
        if conditionIsNotFolded(loop) { return false }
        // A statement that can make the point after it reachable: not a local declaration other than a variable, not an `#if`
        func follows(_ statement: CodeBlockItemSyntax) -> Bool {
            if statement.item.is(IfConfigDeclSyntax.self) { return false }
            if let decl = statement.item.as(DeclSyntax.self) { return decl.is(VariableDeclSyntax.self) }
            return true
        }
        var followers: [Syntax] = []          // statements after the loop at a higher level than its own list
        var uninitialized: Set<String> = []   // variables declared without a value before the loop (not assigned plainly there)
        var item = labeled.map(Syntax.init) ?? loop
        var ownList = true
        // Whether it ends well when something follows at a higher level: nothing there reads a variable left without a value
        func followersEndWell() -> Bool {
            !followers.contains { !referencedNames(in: $0).isDisjoint(with: uninitialized) }
        }
        while let parent = item.parent {
            if let list = parent.as(CodeBlockItemListSyntax.self) {
                let statements = Array(list)
                let index = statements.firstIndex { $0.id == item.id } ?? statements.count
                let after = statements.dropFirst(index + 1).filter(follows)
                if ownList {
                    // Statements after the loop in its own list run only if it ends: not examined (the mutant is made)
                    if !after.isEmpty { return false }
                    ownList = false
                } else {
                    followers += after.map(Syntax.init)
                }
                if statements[..<index].contains(where: { $0.item.is(DeferStmtSyntax.self) }) { return true }
                var assigned: Set<String> = []
                for statement in statements[..<index].reversed() {
                    if let name = assignedName(statement) { assigned.insert(name) }
                    for inner in statementsOpeningIfConfig(statement) {
                        guard let variable = inner.item.as(VariableDeclSyntax.self) else { continue }
                        for (name, _) in uninitializedNames(variable) where !assigned.contains(name) { uninitialized.insert(name) }
                    }
                }
            }
            if parent.is(ForStmtSyntax.self) || parent.is(WhileStmtSyntax.self) || parent.is(RepeatStmtSyntax.self) {
                return !followersEndWell()
            }
            if parent.is(GuardStmtSyntax.self) { return followers.isEmpty || !followersEndWell() }
            let endsWell: Bool
            if let closure = parent.as(ClosureExprSyntax.self) {
                let clause = closure.signature?.returnClause
                endsWell = returnsNothing(clause) && !returns(Syntax(closure.statements), aValue: true)
                    && (clause != nil || returns(Syntax(closure.statements), aValue: false))
            } else if let function = parent.as(FunctionDeclSyntax.self) {
                endsWell = returnsNothing(function.signature.returnClause)
            } else if let accessor = parent.as(AccessorDeclSyntax.self) {
                endsWell = [.keyword(.set), .keyword(.willSet), .keyword(.didSet)].contains(accessor.accessorSpecifier.tokenKind)
            } else if parent.is(InitializerDeclSyntax.self) {
                return true
            } else if (parent.isProtocol(DeclSyntaxProtocol.self) && !parent.is(IfConfigDeclSyntax.self)) || parent.is(SourceFileSyntax.self) {
                // A getter written without `get`, a subscript, top-level code (a `deinit` is never mutated)
                endsWell = false
            } else {
                item = parent
                continue
            }
            return !(followers.isEmpty ? endsWell : followersEndWell())
        }
        return true
    }

    /// Whether the compiler cannot fold the loop's condition into `true`: it binds a value (`while let`, `while case`),
    /// or reads a parameter of the function, closure or accessor that holds the loop, or `self` (a name declared again
    /// before the loop, which may be a constant, does not count).
    private static func conditionIsNotFolded(_ loop: Syntax) -> Bool {
        var conditions: [Syntax] = []
        if let whileLoop = loop.as(WhileStmtSyntax.self) {
            for element in whileLoop.conditions {
                if element.condition.is(OptionalBindingConditionSyntax.self) || element.condition.is(MatchingPatternConditionSyntax.self) { return true }
                conditions.append(Syntax(element.condition))
            }
        } else if let repeatLoop = loop.as(RepeatStmtSyntax.self) {
            conditions.append(Syntax(repeatLoop.condition))
        }
        var parameters: Set<String> = ["self"]
        var declared: Set<String> = []
        var item = loop
        while let parent = item.parent {
            if let list = parent.as(CodeBlockItemListSyntax.self) {
                for statement in list {
                    if statement.id == item.id { break }
                    for inner in statementsOpeningIfConfig(statement) {
                        if let variable = inner.item.as(VariableDeclSyntax.self) {
                            declared.formUnion(variable.bindings.flatMap { boundNames(in: Syntax($0.pattern)) })
                        }
                    }
                }
            }
            if let closure = parent.as(ClosureExprSyntax.self) {
                switch closure.signature?.parameterClause {
                case .simpleInput(let list)?: parameters.formUnion(list.map { name(of: $0.name) })
                case .parameterClause(let clause)?: parameters.formUnion(clause.parameters.map { name(of: $0.secondName ?? $0.firstName) })
                case nil: break
                }
                if closure.signature?.parameterClause == nil {
                    // `$0`, `$1`, …
                    for token in closure.statements.tokens(viewMode: .sourceAccurate) { if case .dollarIdentifier = token.tokenKind { parameters.insert(token.text) } }
                }
                break
            }
            if let function = parent.as(FunctionDeclSyntax.self) {
                parameters.formUnion(function.signature.parameterClause.parameters.map { name(of: $0.secondName ?? $0.firstName) }); break
            }
            if let initializer = parent.as(InitializerDeclSyntax.self) {
                parameters.formUnion(initializer.signature.parameterClause.parameters.map { name(of: $0.secondName ?? $0.firstName) }); break
            }
            if let subscriptDecl = parent.as(SubscriptDeclSyntax.self) {
                parameters.formUnion(subscriptDecl.parameterClause.parameters.map { name(of: $0.secondName ?? $0.firstName) }); break
            }
            if let accessor = parent.as(AccessorDeclSyntax.self) {
                parameters.insert(accessor.parameters.map { name(of: $0.name) } ?? (accessor.accessorSpecifier.tokenKind == .keyword(.didSet) ? "oldValue" : "newValue"))
                // (a subscript's accessor goes on to the subscript's parameters)
            }
            if parent.isProtocol(DeclSyntaxProtocol.self) && !parent.is(IfConfigDeclSyntax.self) && !parent.is(AccessorDeclSyntax.self) && !parent.is(VariableDeclSyntax.self) { break }
            item = parent
        }
        parameters.remove("_")
        parameters.subtract(declared)
        let read = conditions.reduce(into: Set<String>()) { $0.formUnion(referencedNames(in: $1)) }
        // `self` is read implicitly too: a bare name that is not local may be a property, but it may also be a global
        // constant, so only an explicit `self` counts
        return !read.isDisjoint(with: parameters) || conditions.contains { $0.tokens(viewMode: .sourceAccurate).contains { $0.tokenKind == .keyword(.self) } }
    }

    /// Whether a `break` in the loop leaves it: an unlabeled one whose innermost loop or `switch` is the loop, or one
    /// with the loop's label (no closure, function or `#if` in between).
    private static func leavesByBreak(_ loop: Syntax, label: String?) -> Bool {
        final class Finder: SyntaxVisitor {
            let loop: Syntax
            let label: String?
            var found = false
            init(loop: Syntax, label: String?) { self.loop = loop; self.label = label; super.init(viewMode: .sourceAccurate) }
            override func visit(_ node: ClosureExprSyntax) -> SyntaxVisitorContinueKind { .skipChildren }
            override func visit(_ node: FunctionDeclSyntax) -> SyntaxVisitorContinueKind { .skipChildren }
            // A clause of an `#if` may not be compiled, so a `break` in it may not exist
            override func visit(_ node: IfConfigDeclSyntax) -> SyntaxVisitorContinueKind { .skipChildren }
            override func visit(_ node: BreakStmtSyntax) -> SyntaxVisitorContinueKind {
                if let breakLabel = node.label {
                    if ExtendedOperatorCollector.name(of: breakLabel) == label { found = true }
                    return .skipChildren
                }
                var current = node.parent
                while let n = current {
                    if n.is(SwitchExprSyntax.self) || n.is(ForStmtSyntax.self) || n.is(WhileStmtSyntax.self) || n.is(RepeatStmtSyntax.self) {
                        if n.id == loop.id { found = true }
                        break
                    }
                    current = n.parent
                }
                return .skipChildren
            }
        }
        let finder = Finder(loop: loop, label: label)
        finder.walk(loop)
        return finder.found
    }

    /// Whether a return type is absent, `Void` or `()`.
    private static func returnsNothing(_ clause: ReturnClauseSyntax?) -> Bool {
        guard let clause else { return true }
        return ["Void", "()", "Swift.Void"].contains(clause.type.trimmedDescription.filter { !$0.isWhitespace })
    }

    /// Whether a closure's statements hold a `return` of a value, or a bare `return` (not in a closure or function inside them).
    private static func returns(_ node: Syntax, aValue: Bool) -> Bool {
        final class Finder: SyntaxVisitor {
            let aValue: Bool
            var found = false
            init(aValue: Bool) { self.aValue = aValue; super.init(viewMode: .sourceAccurate) }
            override func visit(_ node: ClosureExprSyntax) -> SyntaxVisitorContinueKind { .skipChildren }
            override func visit(_ node: FunctionDeclSyntax) -> SyntaxVisitorContinueKind { .skipChildren }
            override func visit(_ node: ReturnStmtSyntax) -> SyntaxVisitorContinueKind {
                if (node.expression != nil) == aValue { found = true }
                return .skipChildren
            }
        }
        let finder = Finder(aValue: aValue)
        finder.walk(node)
        return finder.found
    }

    /// The names of a declaration that it leaves without a value: no initializer, not a `var` of type `T?` or `T!` (which
    /// starts as `nil`), not computed (accessors). A wrapped variable (an attribute) counts: whether its wrapper gives it
    /// a value (`init()`) is not known from the declaration.
    private static func uninitializedNames(_ variable: VariableDeclSyntax) -> [(String, Bool)] {
        let isLet = variable.bindingSpecifier.tokenKind == .keyword(.let)
        return variable.bindings.flatMap { binding -> [(String, Bool)] in
            guard binding.initializer == nil, binding.accessorBlock == nil else { return [] }
            // Only the sugared `T?` and `T!` start as nil (`Optional<T>` spelled out does not)
            if !isLet, variable.attributes.isEmpty, let type = binding.typeAnnotation?.type,
               type.is(OptionalTypeSyntax.self) || type.is(ImplicitlyUnwrappedOptionalTypeSyntax.self) { return [] }
            return boundNames(in: Syntax(binding.pattern)).map { ($0, isLet) }
        }
    }

    /// The statement, or for an `#if` the statements of all its clauses (nested `#if`s opened too).
    private static func statementsOpeningIfConfig(_ statement: CodeBlockItemSyntax) -> [CodeBlockItemSyntax] {
        guard let ifConfig = statement.item.as(IfConfigDeclSyntax.self) else { return [statement] }
        return ifConfig.clauses.flatMap { clause -> [CodeBlockItemSyntax] in
            guard let statements = clause.elements?.as(CodeBlockItemListSyntax.self) else { return [] }
            return statements.flatMap(statementsOpeningIfConfig)
        }
    }

    /// A name as written without backticks (`` `value` `` and `value` are one name).
    static func name(of token: TokenSyntax) -> String {
        token.identifier?.name ?? token.text
    }

    /// The names that a pattern binds.
    private static func boundNames(in pattern: Syntax) -> Set<String> {
        Set(pattern.tokens(viewMode: .sourceAccurate).filter { $0.parent?.is(IdentifierPatternSyntax.self) == true }.map(name(of:)))
    }

    /// The name of a statement `name = …`.
    private static func assignedName(_ statement: CodeBlockItemSyntax) -> String? {
        guard let infix = statement.item.as(InfixOperatorExprSyntax.self), infix.operator.is(AssignmentExprSyntax.self) else { return nil }
        return infix.leftOperand.as(DeclReferenceExprSyntax.self).map { name(of: $0.baseName) }
    }

    /// The names that may be assigned anywhere in a statement: every name on the left of an `=` (`name = …`,
    /// `(name, other) = …`, `name.member = …`). An operator of unknown precedence on the right stays unfolded inside
    /// the right operand, so the `=` is still folded.
    private static func assignedNames(in node: Syntax) -> Set<String> {
        var names: Set<String> = []
        for token in node.tokens(viewMode: .sourceAccurate) {
            guard let reference = token.parent?.as(DeclReferenceExprSyntax.self), reference.baseName.id == token.id else { continue }
            var child = Syntax(reference)
            while let parent = child.parent, !parent.is(CodeBlockItemSyntax.self) {
                if let infix = parent.as(InfixOperatorExprSyntax.self), infix.operator.is(AssignmentExprSyntax.self),
                   infix.leftOperand.id == child.id {
                    names.insert(name(of: token)); break
                }
                child = parent
            }
        }
        return names
    }

    /// The names that a statement uses without a base (`value`, not `x.value`), the shorthand `if let value` and
    /// `guard let value` and the capture `[value]` included. `$value` and `_value` (a wrapper's projection and storage)
    /// count as `value` as well.
    private static func referencedNames(in node: Syntax) -> Set<String> {
        var names: Set<String> = []
        for token in node.tokens(viewMode: .sourceAccurate) {
            if let reference = token.parent?.as(DeclReferenceExprSyntax.self), reference.baseName.id == token.id {
                if let member = reference.parent?.as(MemberAccessExprSyntax.self), member.declName.id == reference.id { continue }
                names.insert(name(of: token))
            } else if let pattern = token.parent?.as(IdentifierPatternSyntax.self),
                      let binding = pattern.parent?.as(OptionalBindingConditionSyntax.self), binding.initializer == nil {
                names.insert(name(of: token))
            } else if let capture = token.parent?.as(ClosureCaptureSyntax.self), capture.name.id == token.id, capture.initializer == nil {
                names.insert(name(of: token))
            }
        }
        for name in names where name.hasPrefix("$") || name.hasPrefix("_") { names.insert(String(name.dropFirst())) }
        return names
    }

    /// Whether it is inside a loop (without crossing closure/function boundaries). A `break` inside a `switch` is also a target if it is inside a loop.
    static func enclosingLoop(of node: Syntax, allowSwitch: Bool) -> Bool {
        var current = node.parent
        while let n = current {
            switch n.kind {
            case .forStmt, .whileStmt, .repeatStmt:
                return true
            case .closureExpr, .functionDecl, .initializerDecl, .accessorDecl, .sourceFile:
                return false
            default:
                current = n.parent
            }
        }
        return false
    }

    // MARK: normalization-removal

    override func visit(_ node: FunctionCallExprSyntax) -> SyntaxVisitorContinueKind {
        guard options.operators.contains(.normalizationRemoval),
              let member = node.calledExpression.as(MemberAccessExprSyntax.self), let base = member.base,
              options.normalizationMethodNames.contains(member.declName.baseName.text),
              node.trailingClosure == nil else { return .visitChildren }
        let callRange = node.trimmedByteRange
        let point = ByteRange(start: member.period.positionAfterSkippingLeadingTrivia.utf8Offset, end: callRange.end)
        // If an optional chain continues after the call (`user?.name.lowercased().hasPrefix("a")`),
        // widen the replaced range to the whole chain, because wrapping only the call in parentheses cuts the chain and changes the meaning.
        var outer = Syntax(node)
        if ExclusionRules.containsChainOptional(Syntax(node)) {
            while let parent = outer.parent, ExclusionRules.continuesPostfixChain(parent: parent, child: outer) {
                outer = parent
            }
        }
        var edits: [Edit]
        if outer.id != Syntax(node).id {
            // Middle of the chain: remove only the `.lowercased()` part (keep the `?`)
            edits = [Edit(range: ByteRange(start: base.trimmedByteRange.end, end: callRange.end), text: "")]
        } else if let chained = base.as(OptionalChainingExprSyntax.self) {
            // End of the chain: for `x?.lowercased()` remove the `?` too (leaving only `x?` does not compile)
            edits = [Edit(range: ByteRange(start: chained.expression.trimmedByteRange.end, end: callRange.end), text: "")]
        } else if ExclusionRules.containsChainOptional(Syntax(node)) {
            edits = [Edit(range: ByteRange(start: base.trimmedByteRange.end, end: callRange.end), text: "")]
        } else {
            // The receiver alone has another type when it is a `Character` or a `Substring` (`first.uppercased()`,
            // `key[range].lowercased()`), and the two branches of the switch must have one type.
            // `String(describing:)` gives the receiver's own text for all three, and has a single generic
            // initializer (`String(receiver)` has dozens of overloads, which next to a `+` is enough to make the
            // type checker give up)
            let start = base.trimmedByteRange.start
            edits = [Edit(range: ByteRange(start: start, end: start), text: "String(describing: "),
                     Edit(range: ByteRange(start: base.trimmedByteRange.end, end: callRange.end), text: ")")]
        }
        candidates.append(Candidate(
            op: .normalizationRemoval, node: outer, region: outer.trimmedByteRange, point: point,
            edits: edits,
            original: String(node.trimmedDescription.dropFirst(base.trimmedDescription.count)), replacement: ""))
        return .visitChildren
    }
}

/// The operators for conditions and operands (condition negation, Bool return value negation, operand removal, arithmetic, `??` default value, min ↔ max).
final class ConditionAndOperandOperatorCollector: SyntaxVisitor {
    let options: GeneratorOptions
    var candidates: [Candidate] = []

    init(options: GeneratorOptions) {
        self.options = options
        super.init(viewMode: .sourceAccurate)
    }

    /// Whether this is a "bare" Bool expression containing no operator (a target for negation and removal).
    static func isBare(_ expr: ExprSyntax) -> Bool {
        switch expr.kind {
        case .infixOperatorExpr, .prefixOperatorExpr, .booleanLiteralExpr, .ternaryExpr, .tryExpr, .awaitExpr,
             .tupleExpr, .sequenceExpr, .closureExpr, .ifExpr, .switchExpr, .unsafeExpr:
            return false
        default:
            return true
        }
    }

    private func negation(_ expr: ExprSyntax, op: MutationOperator) {
        // `func stub() -> Bool { fatalError("not implemented") }`: there is no value to negate
        if let call = StatementCollector.discardedCall(in: expr), let name = ExclusionRules.calleeName(call), options.neverReturningNames.contains(name) { return }
        let range = expr.trimmedByteRange
        let text = expr.trimmedDescription
        candidates.append(Candidate(
            op: op, node: Syntax(expr), region: range, point: range,
            edits: [Edit(range: ByteRange(start: range.start, end: range.start), text: "!("),
                    Edit(range: ByteRange(start: range.end, end: range.end), text: ")")],
            original: text, replacement: "!(\(text))"))
    }

    // condition-negation
    override func visit(_ node: ConditionElementListSyntax) -> SyntaxVisitorContinueKind {
        guard options.operators.contains(.conditionNegation),
              node.parent?.is(IfExprSyntax.self) == true || node.parent?.is(GuardStmtSyntax.self) == true else {
            return .visitChildren
        }
        for element in node {
            if case let .expression(expr) = element.condition, Self.isBare(expr) {
                negation(expr, op: .conditionNegation)
            }
        }
        return .visitChildren
    }

    // return-negation (explicit return)
    override func visit(_ node: ReturnStmtSyntax) -> SyntaxVisitorContinueKind {
        guard options.operators.contains(.returnNegation), let expr = node.expression, Self.isBare(expr),
              let owner = ExtendedOperatorCollector.returningDecl(of: Syntax(node)),
              ExtendedOperatorCollector.returnType(of: owner)?.trimmedDescription.replacingSpaces() == "Bool" else { return .visitChildren }
        negation(expr, op: .returnNegation)
        return .visitChildren
    }

    // return-negation (function whose body is a single expression)
    override func visit(_ node: FunctionDeclSyntax) -> SyntaxVisitorContinueKind {
        if options.operators.contains(.returnNegation),
           node.signature.returnClause?.type.trimmedDescription.replacingSpaces() == "Bool",
           let statements = node.body?.statements, statements.count == 1,
           let expr = statements.first?.item.as(ExprSyntax.self), Self.isBare(expr) {
            negation(expr, op: .returnNegation)
        }
        return .visitChildren
    }

    // return-negation (getter whose body is a single expression: `var isX: Bool { foo }`)
    override func visit(_ node: PatternBindingSyntax) -> SyntaxVisitorContinueKind {
        if options.operators.contains(.returnNegation),
           node.typeAnnotation?.type.trimmedDescription.replacingSpaces() == "Bool",
           case let .getter(statements)? = node.accessorBlock?.accessors, statements.count == 1,
           let expr = statements.first?.item.as(ExprSyntax.self), Self.isBare(expr) {
            negation(expr, op: .returnNegation)
        }
        return .visitChildren
    }

    override func visit(_ node: AccessorDeclSyntax) -> SyntaxVisitorContinueKind {
        if options.operators.contains(.returnNegation), node.accessorSpecifier.tokenKind == .keyword(.get),
           let statements = node.body?.statements, statements.count == 1,
           let expr = statements.first?.item.as(ExprSyntax.self), Self.isBare(expr) {
            var current = node.parent
            while let n = current, !n.is(PatternBindingSyntax.self), !n.is(SubscriptDeclSyntax.self) { current = n.parent }
            let type = current?.as(PatternBindingSyntax.self)?.typeAnnotation?.type.trimmedDescription
                ?? current?.as(SubscriptDeclSyntax.self)?.returnClause.type.trimmedDescription
            if type?.replacingSpaces() == "Bool" { negation(expr, op: .returnNegation) }
        }
        return .visitChildren
    }

    override func visit(_ node: InfixOperatorExprSyntax) -> SyntaxVisitorContinueKind {
        guard let opToken = node.operator.as(BinaryOperatorExprSyntax.self)?.operator else { return .visitChildren }
        let op = opToken.text
        // operand-removal
        if options.operators.contains(.operandRemoval), op == "&&" || op == "||" {
            let literal = op == "&&" ? "true" : "false"
            for operand in [node.leftOperand, node.rightOperand] where !operand.is(BooleanLiteralExprSyntax.self) {
                let range = operand.trimmedByteRange
                candidates.append(Candidate(
                    op: .operandRemoval, node: Syntax(operand), region: range, point: range,
                    edits: [Edit(range: range, text: literal)],
                    original: operand.trimmedDescription, replacement: literal))
            }
        }
        // arithmetic
        let arithmetic = ["+": "-", "-": "+", "*": "/", "/": "*"]
        if options.operators.contains(.arithmetic), let replacement = arithmetic[op], Self.isArithmeticCandidate(node, replacement: replacement) {
            let point = opToken.trimmedByteRange
            candidates.append(Candidate(
                op: .arithmetic, node: Syntax(node), region: node.trimmedByteRange, point: point,
                edits: [Edit(range: point, text: replacement)], original: op, replacement: replacement))
        }
        // nil-coalescing-default
        if options.operators.contains(.nilCoalescingDefault), op == "??" {
            let rhs = node.rightOperand
            var replacement: String?
            if let int = rhs.as(IntegerLiteralExprSyntax.self) {
                replacement = int.literal.text == "0" ? "1" : "0"
            } else if let float = rhs.as(FloatLiteralExprSyntax.self) {
                replacement = Double(float.literal.text) == 0 ? "1" : "0"
            } else if let string = rhs.as(StringLiteralExprSyntax.self), string.openingPounds == nil,
                      string.segments.allSatisfy({ $0.is(StringSegmentSyntax.self) }), string.openingQuote.text == "\"" {
                replacement = string.segments.trimmedDescription.isEmpty ? "\"mutated\"" : "\"\""
            }
            if let replacement {
                let range = rhs.trimmedByteRange
                candidates.append(Candidate(
                    op: .nilCoalescingDefault, node: Syntax(rhs), region: range, point: range,
                    edits: [Edit(range: range, text: replacement)], original: rhs.trimmedDescription, replacement: replacement))
            }
        }
        return .visitChildren
    }

    /// Whether replacing the operator can compile and says something about the code:
    /// - not when a string, array or dictionary literal is anywhere in the operands (`name + "#" + String(n)` is
    ///   `(name + "#") + String(n)`: the outer `+` concatenates too, and `-` does not exist for strings), or an
    ///   operand is text by the name of the call that makes it (`a.lowercased() + b`);
    /// - not `x * 0` → `x / 0` (a division by a literal zero is a compile error);
    /// - not when both operands are made of number literals only (a constant, and in a place without a context
    ///   type the nested switches make the type checker give up: `"\(2 / 1 / 3)"`).
    static func isArithmeticCandidate(_ node: InfixOperatorExprSyntax, replacement: String) -> Bool {
        func holdsCollectionLiteral(_ expr: ExprSyntax) -> Bool {
            expr.tokens(viewMode: .sourceAccurate).contains { token in
                var current = token.parent
                while let n = current, n.id != expr.id {
                    if n.is(StringLiteralExprSyntax.self) || n.is(ArrayExprSyntax.self) || n.is(DictionaryExprSyntax.self) { return true }
                    current = n.parent
                }
                return expr.is(StringLiteralExprSyntax.self) || expr.is(ArrayExprSyntax.self) || expr.is(DictionaryExprSyntax.self)
            }
        }
        if holdsCollectionLiteral(node.leftOperand) || holdsCollectionLiteral(node.rightOperand) { return false }
        // An operand that is text by the name of what makes it: `a.lowercased() + b`, `String(n) + unit`
        func isText(_ expr: ExprSyntax) -> Bool {
            let names: Set<String> = ["String", "lowercased", "uppercased", "trimmingCharacters", "joined", "description", "debugDescription",
                                      "localizedDescription", "capitalized", "localizedLowercase", "localizedUppercase"]
            if let call = expr.as(FunctionCallExprSyntax.self), let name = ExclusionRules.calleeName(call) { return names.contains(name) }
            if let member = expr.as(MemberAccessExprSyntax.self) { return names.contains(member.declName.baseName.text) }
            return false
        }
        if isText(node.leftOperand) || isText(node.rightOperand) { return false }
        func isZero(_ expr: ExprSyntax) -> Bool {
            if let int = expr.as(IntegerLiteralExprSyntax.self) { return Int(int.literal.text.filter { $0 != "_" }) == 0 }
            if let float = expr.as(FloatLiteralExprSyntax.self) { return Double(float.literal.text.filter { $0 != "_" }) == 0 }
            return false
        }
        if replacement == "/", isZero(node.rightOperand) { return false }
        func isNumberLiteralsOnly(_ expr: ExprSyntax) -> Bool {
            expr.tokens(viewMode: .sourceAccurate).allSatisfy { token in
                switch token.tokenKind {
                case .integerLiteral, .floatLiteral, .binaryOperator, .leftParen, .rightParen, .prefixOperator: true
                default: false
                }
            }
        }
        if isNumberLiteralsOnly(node.leftOperand), isNumberLiteralsOnly(node.rightOperand) { return false }
        return true
    }

    // min-max
    override func visit(_ node: FunctionCallExprSyntax) -> SyntaxVisitorContinueKind {
        if options.operators.contains(.minMax), let callee = node.calledExpression.as(DeclReferenceExprSyntax.self),
           ["min", "max"].contains(callee.baseName.text), node.arguments.count == 2,
           node.arguments.allSatisfy({ $0.label == nil }), node.trailingClosure == nil {
            let replacement = callee.baseName.text == "min" ? "max" : "min"
            let point = callee.trimmedByteRange
            candidates.append(Candidate(
                op: .minMax, node: Syntax(node), region: node.trimmedByteRange, point: point,
                edits: [Edit(range: point, text: replacement)], original: callee.baseName.text, replacement: replacement))
        }
        return .visitChildren
    }
}

extension String {
    func replacingSpaces() -> String { String(filter { $0 != " " }) }
}
