import SwiftSyntax

/// A parameter of a function, an initializer or an enum case declared in the project: its argument label (`_` when it
/// has none), the text of its type and of its default value, if any, and whether its type names a generic parameter
/// (which a removal could leave with nothing to infer it from).
public struct DeclaredParameter: Sendable, Hashable {
    public var label: String
    public var defaultValue: String?
    public var type: String
    public var isGeneric: Bool
    /// The type that the extension around the declaration extends, whose generic parameters the type may name
    public var extendedType: String?
    /// Declared in a file of tests, which the code under test cannot see
    public var inTests: Bool
    /// For a method: the type whose body, extension or protocol declares it, whose superclasses may declare a method
    /// of the same name
    public var owner: String?

    public init(label: String, defaultValue: String?, type: String = "", isGeneric: Bool = false, extendedType: String? = nil,
                inTests: Bool = false, owner: String? = nil) {
        self.label = label
        self.defaultValue = defaultValue
        self.type = type
        self.isGeneric = isGeneric
        self.extendedType = extendedType
        self.inTests = inTests
        self.owner = owner
    }
}

/// `argument-removal`: removes one labeled argument of a call, so that the parameter's default value is used
/// (`Request(url: u, timeout: 5)` → `Request(url: u)`).
///
/// Syntax does not show which declaration a call names, so the call is matched by name with the declarations of the
/// project (`ProjectDeclarations.parameterLists`): the name of a function or an enum case, or for an initializer the
/// name of its type (`Request(…)`, `Request.init(…)`; the memberwise initializer of a struct included). An argument is
/// removed only when exactly one declaration of that name has all the labels left after the removal, that declaration
/// takes the call as it is and has a default value for the argument's label, and the argument is not the text of that
/// default value. So, among the declarations that the tool knows, the call names the same one before and after the
/// removal. docs/operators.md lists what is left alone: calls of functions that the project does not declare, `.init(…)`,
/// defaults that the compiler fills in (`#file`, `T.self`), generic parameters, types that may inherit an initializer.
final class ArgumentRemovalOperatorCollector: SyntaxVisitor {
    let options: GeneratorOptions
    var candidates: [Candidate] = []
    lazy var inheritance = InheritanceIndex(options.projectParameterLists)

    init(options: GeneratorOptions) {
        self.options = options
        super.init(viewMode: .sourceAccurate)
    }

    /// The name under which the declarations that a call may name are listed, or nil when the callee is not a name
    /// (a closure, a subscript) or the call delegates to another initializer (`self.init`, `super.init`).
    static func calleeKey(_ call: FunctionCallExprSyntax) -> String? {
        let callee = call.calledExpression
        if let ref = callee.as(DeclReferenceExprSyntax.self) {
            return ref.baseName.tokenKind == .keyword(.`init`) ? nil : Self.name(ref.baseName)
        }
        guard let member = callee.as(MemberAccessExprSyntax.self) else { return nil }
        // `super.load(…)` names the declaration of a superclass, which may be in another module
        if member.base?.is(SuperExprSyntax.self) == true { return nil }
        guard member.declName.baseName.tokenKind == .keyword(.`init`) else { return Self.name(member.declName.baseName) }
        guard let base = member.base else { return nil }
        if base.is(SuperExprSyntax.self) { return nil }
        if let ref = base.as(DeclReferenceExprSyntax.self) {
            // A type, not a variable that holds one (`builder.init(…)`)
            guard ref.baseName.tokenKind != .keyword(.`self`), ref.baseName.tokenKind != .keyword(.Self),
                  Self.name(ref.baseName).first?.isUppercase == true else { return nil }
            return Self.name(ref.baseName)
        }
        if let type = base.as(MemberAccessExprSyntax.self) { return Self.name(type.declName.baseName) }
        return nil
    }

    override func visit(_ node: FunctionCallExprSyntax) -> SyntaxVisitorContinueKind {
        guard options.operators.contains(.argumentRemoval), let key = Self.calleeKey(node),
              let found = Self.declarations(key, options.projectParameterLists), !ExclusionRules.isAridCall(node, options: options) else {
            return .visitChildren
        }
        // A declaration listed both from the test side and from the code (the file being mutated, which a config may
        // take from a folder of tests) counts once, as code
        let code = Set(found.filter { $0.first?.inTests != true })
        let codeWithoutOwners = Set(code.map(Self.withoutOwner))
        let declared = code.union(found.filter { $0.first?.inTests == true && !codeWithoutOwners.contains(Self.withoutOwner(Self.asCode($0))) })
        let arguments = Array(node.arguments)
        let labels = arguments.compactMap { $0.label.map(Self.name) }
        let callLabels = Set(labels)
        // A label given twice, or a trailing closure: which parameter an argument binds to depends on the position,
        // and a trailing closure could move onto the removed parameter
        guard callLabels.count == labels.count, node.trailingClosure == nil, node.additionalTrailingClosures.isEmpty else {
            return .visitChildren
        }
        // An implicit member (`.preset(size: 2)`): in the parentheses of the switch it may no longer take its type from
        // the context (a chain, a generic parameter as in `.buttonStyle(.primary(size: 2))`)
        if Self.startsWithImplicitMember(node.calledExpression) { return .visitChildren }
        // A type whose initializers may come from elsewhere: a class with a superclass, or a type that conforms to a
        // protocol of the project with an initializer in an extension. The shorter call could name one of those.
        if Self.mayInheritInitializer(declared, options.projectParameterLists) { return .visitChildren }
        let unlabeled = arguments.count - labels.count
        for (index, argument) in arguments.enumerated() {
            guard let label = argument.label.map(Self.name), !options.aridArgumentLabels.contains(label) else { continue }
            // An unlabeled argument after it could move onto an earlier parameter with a default
            if arguments[(index + 1)...].contains(where: { $0.label == nil }) { continue }
            // The declarations that the call may name after the removal: the labels left are labels of their
            // parameters. There must be one, with a default for the label, that also takes the call as it is (each
            // of its labeled parameters without a default is in the call). Otherwise the call may come to name
            // another declaration, or name one that the tool does not know (an inherited initializer).
            let left = callLabels.subtracting([label])
            let fitting = declared.filter { $0.first?.label != Self.inheritedMarker && left.isSubset(of: Set($0.map(\.label))) }
            // The same parameters declared by methods of several types count as one declaration
            guard Set(fitting.map(Self.withoutOwner)).count == 1, let list = fitting.first, list.first?.inTests != true,
                  let parameter = list.first(where: { $0.label == label }), let value = parameter.defaultValue,
                  callLabels.isSubset(of: Set(list.map(\.label))),
                  list.allSatisfy({ $0.label == "_" || $0.defaultValue != nil || callLabels.contains($0.label) }),
                  Self.takesUnlabeled(unlabeled, list) else { continue }
            // Declared in an extension of a type of another module (`extension UIColor`): the call may name one of that
            // module's declarations, which the tool does not know
            if let extended = parameter.extendedType, !Self.declaredTypes(options.projectParameterLists).contains(extended) { continue }
            // A method of a type that may inherit from a class of another module (`final class Draft: NSObject`), or of
            // a protocol that such a type conforms to: the shorter call may name the superclass's method of the same
            // name (`draft.copy()` names `NSObject.copy()`), which the tool does not know
            if fitting.contains(where: { $0.first?.owner.map { inheritance.mayInheritMethods($0) } ?? false }) { continue }
            // A type that names a generic parameter: the argument may be what fixes it
            if parameter.isGeneric || Self.namesGenericOfExtendedType(parameter, options.projectParameterLists) { continue }
            // A default that the compiler fills in from the place of the call or from the type
            if value.hasPrefix("#") || value.hasSuffix(".self") { continue }
            // The argument is the default value itself: removing it changes nothing
            if value == argument.expression.trimmedDescription { continue }
            let removed: ByteRange
            if index + 1 < arguments.count {
                // `a: 1, b: 2` → `b: 2`: up to the next argument
                removed = ByteRange(start: argument.positionAfterSkippingLeadingTrivia.utf8Offset,
                                    end: arguments[index + 1].positionAfterSkippingLeadingTrivia.utf8Offset)
            } else if index > 0, let comma = arguments[index - 1].trailingComma {
                // `a: 1, b: 2` → `a: 1`: from the comma before it
                removed = ByteRange(start: comma.positionAfterSkippingLeadingTrivia.utf8Offset,
                                    end: argument.endPositionBeforeTrailingTrivia.utf8Offset)
            } else {
                removed = ByteRange(start: argument.positionAfterSkippingLeadingTrivia.utf8Offset,
                                    end: argument.endPositionBeforeTrailingTrivia.utf8Offset)
            }
            candidates.append(Candidate(
                op: .argumentRemoval, node: Syntax(node), region: node.trimmedByteRange, point: argument.trimmedByteRange,
                edits: [Edit(range: removed, text: "")], original: "\(label): \(argument.expression.trimmedDescription)", replacement: ""))
        }
        return .visitChildren
    }

    /// The first parameter of the list that marks a type with an inheritance clause (`defaultValue` is `class` for a
    /// class; the other parameters name what it inherits), and the key of the protocols that declare an initializer
    /// in an extension.
    static let inheritedMarker = "*inherits*"
    static let protocolInitializers = "*protocol-initializers*"

    /// Whether a type is a class with a superclass, or conforms (directly, or through the protocols that its protocols
    /// inherit) to a protocol of the project with an initializer in an extension, or to something the tool cannot name.
    static func mayInheritInitializer(_ declared: Set<[DeclaredParameter]>, _ lists: [String: Set<[DeclaredParameter]>]) -> Bool {
        let withInitializers = Set((lists[protocolInitializers] ?? []).compactMap { $0.first?.label })
        // An extension with an initializer of a type that the project does not declare (`extension Decodable`): any
        // name in an inheritance clause that the project does not declare may lead to it (`Codable`)
        let declaredTypes = Set((lists[declaredTypeNames] ?? []).compactMap { $0.first?.label })
        let extendsOtherModules = !withInitializers.subtracting(declaredTypes).isEmpty
        // A type alias in an inheritance clause may stand for a composition
        let aliases = Set((lists[typeAliases] ?? []).compactMap { $0.first?.label })
        var pending = declared.filter { $0.first?.label == inheritedMarker }.map { $0 }
        var seen: Set<String> = []
        while let list = pending.popLast() {
            if list.first?.defaultValue == "class" { return true }
            for name in list.dropFirst().map(\.label) where seen.insert(name).inserted {
                if name == unknownType || withInitializers.contains(name) || aliases.contains(name) { return true }
                if extendsOtherModules, !declaredTypes.contains(name) { return true }
                pending += (lists[name] ?? []).filter { $0.first?.label == inheritedMarker }
            }
        }
        return false
    }

    static let unknownType = "*unknown*"

    static func declaredTypes(_ lists: [String: Set<[DeclaredParameter]>]) -> Set<String> {
        Set((lists[declaredTypeNames] ?? []).compactMap { $0.first?.label })
    }

    /// Whether the root of a postfix chain is an implicit member (`.primary.sized(2)`, `.preset(size: 2).padded(by: 4)`).
    static func startsWithImplicitMember(_ expression: ExprSyntax) -> Bool {
        var current = expression
        while true {
            if let member = current.as(MemberAccessExprSyntax.self) {
                guard let base = member.base else { return true }
                current = base
            } else if let call = current.as(FunctionCallExprSyntax.self) {
                current = call.calledExpression
            } else if let subscriptCall = current.as(SubscriptCallExprSyntax.self) {
                current = subscriptCall.calledExpression
            } else if let optional = current.as(OptionalChainingExprSyntax.self) {
                current = optional.expression
            } else if let forced = current.as(ForceUnwrapExprSyntax.self) {
                current = forced.expression
            } else {
                return false
            }
        }
    }

    static func asCode(_ list: [DeclaredParameter]) -> [DeclaredParameter] { list.map { var p = $0; p.inTests = false; return p } }
    static func withoutOwner(_ list: [DeclaredParameter]) -> [DeclaredParameter] { list.map { var p = $0; p.owner = nil; return p } }

    /// The key of the types and protocols that the project and its tests declare: the name, with as its type a name
    /// that may be a superclass (one entry for each), or empty. For a class, the names of the first type of its
    /// inheritance clause, where Swift requires a superclass to be written; for a protocol, every name of its clause,
    /// where a superclass constraint may stand.
    static let typeDeclarations = "*type-declarations*"
    /// What a type conforms to or inherits, in its declaration or an extension: the name of the type, with one name
    /// of its inheritance clause as its type (each member of a composition, without attributes such as `@unchecked`).
    static let conformances = "*conformances*"
    /// Names that the instances of a type may also have as a type: `extension P where Self: NSObject`, or a generic
    /// parameter `T: NSObject & P` (then `P` with `NSObject`): the name of the type, with the other name as its type.
    static let selfConstraints = "*self-constraints*"
    /// The members of a type alias at the top level that stands for a composition (`typealias Both = P & Q`).
    static let aliasMembers = "*alias-members*"
    /// The members of what a type alias inside a type stands for (`enum Traits { typealias Both = P & Q }`): a clause
    /// may name it (`Traits.Both`), but a name of another module may be the same as its own.
    static let nestedAliasMembers = "*nested-alias-members*"
    /// What each type, protocol and type alias of the project and of its tests is: `class`, `protocol`, `other`,
    /// `nested alias` or `qualified alias` (a type alias at the top level of a qualified name), after `nested ` when it
    /// is declared inside another declaration, and all after `test ` on the test side. `extended` marks a name that an
    /// extension of the code extends.
    static let typeKinds = "*type-kinds*"
    /// The constraints of a generic parameter of a type or of an associated type, wherever they are written (the
    /// clause of the type, a `where` clause of a method or of an extension): `Holder.T`, with one name as its type.
    static let scopedConstraints = "*scoped-constraints*"

    /// Protocols of the standard library and of Apple's frameworks that often come first in the inheritance clause of
    /// a class: not a superclass. A method of the same name in an extension of a protocol of another module does not
    /// take the call from the type's own method.
    static let knownProtocols: Set<String> = [
        "AnyObject", "Equatable", "Hashable", "Comparable", "Identifiable", "Codable", "Encodable", "Decodable", "Sendable",
        "CustomStringConvertible", "CustomDebugStringConvertible", "Error", "LocalizedError", "ObservableObject",
        "CaseIterable", "RawRepresentable", "Sequence", "Collection", "IteratorProtocol",
    ]

    /// Before the name of a type in an extension, as the owner of its methods and in the conformances it adds.
    static let extensionPrefix = "extension:"

    /// Which types may inherit methods from a class that the project does not declare, built once for a file.
    struct InheritanceIndex {
        /// The superclass candidates of each type that the project or its tests declare (see `typeDeclarations`)
        var superclasses: [String: Set<String>] = [:]
        var constraints: [String: Set<String>] = [:]
        /// The types whose inheritance clause (or the clause of one of their extensions) names a type
        var inheritors: [String: Set<String>] = [:]
        var aliases: [String: String] = [:]
        var aliasMembers: [String: Set<String>] = [:]
        var nestedAliasMembers: [String: Set<String>] = [:]
        /// The names that a clause names unambiguously as a class or a protocol of the project: declared at the top level
        /// as one, and not also as a type or a type alias inside another declaration, which a name of another module
        /// could be the same as (`enum Sync { enum Operation }` next to `class Job: Operation`)
        var projectClassesAndProtocols: Set<String> = []
        /// The names whose own inheritance clause the tool may read: declared at the top level of the code, or only at
        /// the top level of the tests and not extended by the code (`extension Timer: Schedulable` next to a stub
        /// `class Timer` of the tests extends the type of another module), and in neither case also inside another
        /// declaration
        var ownClauseKnown: Set<String> = []
        /// What each type conforms to or inherits, in its declaration or an extension
        var conformsTo: [String: Set<String>] = [:]
        var protocolNames: Set<String> = []
        var aliasNames: Set<String> = []
        /// The names under which the extensions of a type are recorded (`extension:Items`, `extension:Outer.Items`),
        /// by the last part of the name
        var extensionsByName: [String: Set<String>] = [:]
        /// The types that the code of the project declares (a stub of the tests may have the name of a type of another
        /// module)
        var declaredTypes: Set<String>
        var answers: [String: Bool] = [:]

        init(_ lists: [String: Set<[DeclaredParameter]>]) {
            declaredTypes = ArgumentRemovalOperatorCollector.declaredTypes(lists)
            func pairs(_ key: String) -> [(String, String)] { (lists[key] ?? []).compactMap(\.first).map { ($0.label, $0.type) } }
            for (name, type) in pairs(typeDeclarations) { superclasses[name, default: []].insert(type) }
            for (name, type) in pairs(selfConstraints) { constraints[name, default: []].insert(type) }
            // `class Holder<T: NSObject>` with `func run(_ t: T) where T: Copyable`: a value of `T` is both
            var scoped: [String: Set<String>] = [:]
            for (key, type) in pairs(scopedConstraints) { scoped[key, default: []].insert(type) }
            for group in scoped.values {
                for name in group { constraints[name, default: []].formUnion(group.subtracting([name])) }
            }
            for (name, type) in pairs(conformances) {
                inheritors[type, default: []].insert(name)
                conformsTo[name, default: []].insert(type)
            }
            for (name, type) in pairs(ArgumentRemovalOperatorCollector.aliasMembers) { aliasMembers[name, default: []].insert(type) }
            for (name, type) in pairs(ArgumentRemovalOperatorCollector.nestedAliasMembers) { nestedAliasMembers[name, default: []].insert(type) }
            let kinds = pairs(typeKinds)
            let nested = Set(kinds.filter { $0.1.hasPrefix("nested ") || $0.1.hasPrefix("test nested ") }.map(\.0))
            projectClassesAndProtocols = Set(kinds.filter { $0.1 == "class" || $0.1 == "protocol" }.map(\.0))
                .subtracting(nested).intersection(declaredTypes)
            let codeTopLevel = Set(kinds.filter { ["class", "protocol", "other"].contains($0.1) }.map(\.0))
            let testTopLevel = Set(kinds.filter { ["test class", "test protocol", "test other"].contains($0.1) }.map(\.0))
            let extended = Set(kinds.filter { $0.1 == "extended" }.map(\.0))
            ownClauseKnown = codeTopLevel.union(testTopLevel.subtracting(extended).subtracting(declaredTypes)).subtracting(nested)
            protocolNames = Set(kinds.filter { $0.1.hasSuffix("protocol") }.map(\.0))
            // A name given to more than one type by type aliases stands for an unknown one
            aliases = Dictionary(pairs(typeAliases)) { a, b in a == b ? a : "" }
            // `typealias Base = Foundation.Operation`: not the project's `Operation`
            for (name, kind) in kinds where kind == "qualified alias" { aliases[name] = "" }
            aliasNames = Set(aliases.keys).union(aliasMembers.keys).union(nestedAliasMembers.keys)
            for name in Set(conformsTo.keys).union(constraints.keys) where name.hasPrefix(extensionPrefix) {
                if let last = Self.extendedName(name) { extensionsByName[last, default: []].insert(name) }
            }
        }

        /// Whether a type, or a type below it (a subclass, a protocol that refines it, a type that conforms to it,
        /// also in an extension or through a type alias), may be a subclass of a class that the project does not
        /// declare: then the instances on which a method of the type is called may have methods of that class, which
        /// the tool does not know.
        /// The last part of the name of the type that an extension extends (`extension:Outer.Items` → `Items`).
        static func extendedName(_ name: String) -> String? {
            guard name.hasPrefix(extensionPrefix) else { return nil }
            return name.dropFirst(extensionPrefix.count).split(separator: ".").last.map(String.init)
        }

        /// A type and its extensions: what one adds (a conformance, a constraint) is the other's too.
        func sameType(_ name: String) -> Set<String> {
            if let extended = Self.extendedName(name) { return [extended] }
            return extensionsByName[name] ?? []
        }

        mutating func mayInheritMethods(_ owner: String) -> Bool {
            if let answer = answers[owner] { return answer }
            // An extension's methods are methods of the type it extends, and of the types below that type
            var below: Set<String> = [owner]
            var pending = [owner]
            while let name = pending.popLast() {
                var next = inheritors[name] ?? []
                next.formUnion(sameType(name))
                // `typealias Alias = Owner` or `= Owner & Other`: an inheritance clause may name the alias
                next.formUnion(aliases.filter { $0.value == name }.keys)
                next.formUnion(aliasMembers.filter { $0.value.contains(name) }.keys)
                next.formUnion(nestedAliasMembers.filter { $0.value.contains(name) }.keys)
                for type in next where below.insert(type).inserted { pending.append(type) }
            }
            let answer = below.contains { hasSuperclassOfOtherModule($0) } || mayMeetProtocolOfOtherModule(owner, below)
            answers[owner] = answer
            return answer
        }

        /// For a method in an extension of a protocol of the project: whether a type below the protocol, or a generic
        /// parameter or a `where Self:` clause with it, also conforms to a protocol that is not one of the project
        /// (`struct Items: Sequence, Pageable`). The two extensions do not rank above each other, and the compiler
        /// takes the method that the shorter call matches without a default (`items.reversed()` names
        /// `Sequence.reversed()`). A protocol of another module that the project's protocol refines does not do this,
        /// but it is not told apart here.
        func mayMeetProtocolOfOtherModule(_ owner: String, _ below: Set<String>) -> Bool {
            guard protocolNames.contains(Self.extendedName(owner) ?? owner) else { return false }
            var seen: Set<String> = []
            var pending = Array(below)
            while let name = pending.popLast() {
                guard seen.insert(name).inserted else { continue }
                pending += sameType(name)
                for other in (conformsTo[name] ?? []).union(constraints[name] ?? []) {
                    guard projectClassesAndProtocols.contains(other) else { return true }
                    pending.append(other)
                }
            }
            return false
        }

        /// Whether a type is not declared here (a type of another module, which may be a class), or may be a subclass
        /// of a class that is not declared here: through its chain of superclasses, the superclass constraints of a
        /// protocol, or the constraints on `Self` that its extensions or generic parameters add.
        func hasSuperclassOfOtherModule(_ type: String) -> Bool {
            var seen: Set<String> = []
            var pending = [type]
            while let name = pending.popLast() {
                guard seen.insert(name).inserted else { continue }
                if name == unknownType { return true }
                pending += constraints[name] ?? []
                // The type itself (also one of the tests) counts with its own inheritance clause; a name that another
                // clause names, only when it is unambiguously a class or a protocol of the project
                if name == type, name.hasPrefix(extensionPrefix) {
                    // An extension (of a method's type, or that adds a conformance): the name it extends must be
                    // unambiguous, `Outer.Inner` with `Outer` of the project, or a type of the project at the top level
                    let path = name.dropFirst(extensionPrefix.count).split(separator: ".").map(String.init)
                    // A type alias (`enum Outer { typealias Inner = NSView }`) may stand for a class of another module
                    guard let last = path.last, !aliasNames.contains(last), path.count == 1 ? ownClauseKnown.contains(last)
                            : declaredTypes.contains(path[0]) && superclasses[last] != nil else { return true }
                    pending += (superclasses[last] ?? []).filter { !$0.isEmpty }
                    pending += constraints[last] ?? []
                } else if let candidates = superclasses[name], name == type || projectClassesAndProtocols.contains(name) {
                    // The type itself, declared with the method or with the conformance, counts with its own clause
                    pending += candidates.filter { !$0.isEmpty }
                } else if superclasses[name] != nil {
                    // A name of the project or of the tests that is not unambiguously one of its classes or protocols:
                    // the clause, or an extension, may name a type of another module of the same name
                    return true
                } else if let members = aliasMembers[name] {
                    pending += members
                } else if let aliased = aliases[name] {
                    // A type alias that is not a plain name at the top level may stand for any type
                    if aliased.isEmpty { return true }
                    pending.append(aliased)
                } else if name == type || !knownProtocols.contains(name) {
                    // A name that is not declared here may be a class of another module
                    return true
                }
            }
            return false
        }
    }

    static let typeAliases = "*type-aliases*"
    static let declaredTypeNames = "*declared-types*"

    /// The parameter lists under a name, and under the names that type aliases of the project give the same type
    /// (`typealias Req = Request`: an `extension Req` adds initializers of `Request`).
    static func declarations(_ key: String, _ lists: [String: Set<[DeclaredParameter]>]) -> Set<[DeclaredParameter]>? {
        let aliases = (lists[typeAliases] ?? []).compactMap(\.first)
        var names: Set<String> = [key]
        var changed = true
        while changed {
            changed = false
            for alias in aliases where !alias.type.isEmpty && names.contains(alias.label) != names.contains(alias.type) {
                names.formUnion([alias.label, alias.type])
                changed = true
            }
        }
        let found = names.compactMap { lists[$0] }
        return found.isEmpty ? nil : found.reduce(into: Set<[DeclaredParameter]>()) { $0.formUnion($1) }
    }

    /// Whether a declaration takes that many unlabeled arguments: at least its unlabeled parameters without a default,
    /// at most all of them (any number with a variadic one).
    static func takesUnlabeled(_ count: Int, _ list: [DeclaredParameter]) -> Bool {
        let parameters = list.filter { $0.label == "_" }
        let variadic = parameters.contains { $0.type.hasSuffix("...") }
        let required = parameters.filter { $0.defaultValue == nil && !$0.type.hasSuffix("...") }.count
        return count >= required && (variadic || count <= parameters.count)
    }
    static let genericParameters = "*generic-parameters*"

    /// Whether the type of a parameter declared in an extension names a generic parameter of the extended type.
    static func namesGenericOfExtendedType(_ parameter: DeclaredParameter, _ lists: [String: Set<[DeclaredParameter]>]) -> Bool {
        guard let extended = parameter.extendedType else { return false }
        let names = Set((lists[genericParameters] ?? []).compactMap(\.first).filter { $0.label == extended }
            .flatMap { $0.type.split(separator: " ").map(String.init) })
        guard !names.isEmpty else { return false }
        var identifiers: Set<String> = []
        var current = ""
        for character in parameter.type + " " {
            if character.isLetter || character.isNumber || character == "_" { current.append(character) } else {
                if !current.isEmpty { identifiers.insert(current) }
                current = ""
            }
        }
        return !identifiers.isDisjoint(with: names)
    }

    /// A label or a name without backticks (`` `in` `` → `in`).
    static func name(_ token: TokenSyntax) -> String { token.text.filter { $0 != "`" } }
}

/// Collects the parameter lists of the functions, initializers and enum cases of a file, under the name a call uses.
final class ParameterListFinder: SyntaxVisitor {
    var lists: [String: Set<[DeclaredParameter]>] = [:]
    let inTests: Bool

    init(inTests: Bool = false) {
        self.inTests = inTests
        super.init(viewMode: .sourceAccurate)
    }

    /// Adds a parameter list of a declaration under a name.
    private func add(_ name: String, _ list: [DeclaredParameter]) {
        lists[name, default: []].insert(inTests ? list.map { var p = $0; p.inTests = true; return p } : list)
    }

    private static func parameters(_ clause: FunctionParameterClauseSyntax, of declaration: some SyntaxProtocol) -> [DeclaredParameter] {
        let generics = genericNames(around: Syntax(declaration))
        let extended = extendedType(around: Syntax(declaration))
        let owner = declaration.is(FunctionDeclSyntax.self) ? owner(around: Syntax(declaration)) : nil
        return clause.parameters.map {
            DeclaredParameter(label: ArgumentRemovalOperatorCollector.name($0.firstName), defaultValue: $0.defaultValue?.value.trimmedDescription,
                              type: $0.type.trimmedDescription + ($0.ellipsis == nil ? "" : "..."), isGeneric: Self.isGeneric($0.type, generics),
                              extendedType: extended, owner: owner)
        }
    }

    /// The type whose body, extension or protocol is nearest around a declaration (unknown for an extension of a type
    /// without a name here), or nil at the top level.
    static func owner(around node: Syntax) -> String? {
        var current = node.parent
        while let n = current {
            if let extensionDecl = n.as(ExtensionDeclSyntax.self) { return extensionName(extensionDecl.extendedType) }
            if n.is(StructDeclSyntax.self) || n.is(ClassDeclSyntax.self) || n.is(EnumDeclSyntax.self) || n.is(ActorDeclSyntax.self)
                || n.is(ProtocolDeclSyntax.self), let type = n.asProtocol(NamedDeclSyntax.self) {
                return ArgumentRemovalOperatorCollector.name(type.name)
            }
            current = n.parent
        }
        return nil
    }

    /// The name of the type that the nearest extension around a declaration extends, if no type declaration is nearer.
    static func extendedType(around node: Syntax) -> String? {
        var current = node.parent
        while let n = current {
            if let extensionDecl = n.as(ExtensionDeclSyntax.self) { return typeName(extensionDecl.extendedType) }
            if n.is(StructDeclSyntax.self) || n.is(ClassDeclSyntax.self) || n.is(EnumDeclSyntax.self) || n.is(ActorDeclSyntax.self) { return nil }
            current = n.parent
        }
        return nil
    }

    /// The generic parameters of a declaration and of the types around it. In an extension, the generic parameters of
    /// the type are not written; the usual names (`T`, `Element`, `Value` …) stand for them.
    static func genericNames(around node: Syntax) -> Set<String> {
        var names: Set<String> = []
        var current: Syntax? = node
        while let n = current {
            let clause = n.as(FunctionDeclSyntax.self)?.genericParameterClause ?? n.as(InitializerDeclSyntax.self)?.genericParameterClause
                ?? n.as(StructDeclSyntax.self)?.genericParameterClause ?? n.as(ClassDeclSyntax.self)?.genericParameterClause
                ?? n.as(EnumDeclSyntax.self)?.genericParameterClause ?? n.as(ActorDeclSyntax.self)?.genericParameterClause
            if let clause {
                let parameters = Set(clause.parameters.map { $0.name.text })
                names.formUnion(parameters)
                if let members = n.asProtocol(DeclGroupSyntax.self)?.memberBlock { names.formUnion(genericAliases(members, parameters)) }
            }
            if n.is(ExtensionDeclSyntax.self) || n.is(ProtocolDeclSyntax.self) {
                names.formUnion(["Element", "Key", "Value", "Wrapped", "Base", "Index", "Output", "Input", "Failure", "Success", "Self"])
                names.insert("*single-letter*")
            }
            current = n.parent
        }
        return names
    }

    static func isGeneric(_ type: TypeSyntax, _ names: Set<String>) -> Bool { mentions(type, names) }

    /// The type aliases among the members of a generic type that stand for a type naming its generic parameters
    /// (`typealias Payload = T`).
    static func genericAliases(_ members: MemberBlockSyntax, _ parameters: Set<String>) -> Set<String> {
        var names = parameters
        var found: Set<String> = []
        var changed = true
        while changed {
            changed = false
            for member in members.members {
                guard let alias = member.decl.as(TypeAliasDeclSyntax.self), !found.contains(alias.name.text),
                      mentions(alias.initializer.value, names) else { continue }
                found.insert(alias.name.text)
                names.insert(alias.name.text)
                changed = true
            }
        }
        return found
    }

    /// Whether a type, or an expression that gives a property its type (`[Item]()`), names a generic parameter.
    static func mentions(_ node: some SyntaxProtocol, _ names: Set<String>) -> Bool {
        node.tokens(viewMode: .sourceAccurate).contains { token in
            if token.tokenKind == .keyword(.some) || token.tokenKind == .keyword(.Self) { return true }
            guard case .identifier(let text) = token.tokenKind else { return false }
            return names.contains(text) || (names.contains("*single-letter*") && text.count == 1 && text.first?.isUppercase == true)
        }
    }

    /// The name of a type as a call writes it: `Foo` for `Foo<Int>` and `Module.Foo`, `Array` for `[Int]`.
    static func typeName(_ type: TypeSyntax) -> String? {
        if let identifier = type.as(IdentifierTypeSyntax.self) { return ArgumentRemovalOperatorCollector.name(identifier.name) }
        if let member = type.as(MemberTypeSyntax.self) { return ArgumentRemovalOperatorCollector.name(member.name) }
        if type.is(ArrayTypeSyntax.self) { return "Array" }
        if type.is(DictionaryTypeSyntax.self) { return "Dictionary" }
        if type.is(OptionalTypeSyntax.self) || type.is(ImplicitlyUnwrappedOptionalTypeSyntax.self) { return "Optional" }
        return nil
    }

    override func visit(_ node: FunctionDeclSyntax) -> SyntaxVisitorContinueKind {
        add(ArgumentRemovalOperatorCollector.name(node.name), Self.parameters(node.signature.parameterClause, of: node))
        recordGenericConstraints(node.genericParameterClause, node.genericWhereClause,
                                 scope: Self.owner(around: Syntax(node)).map(Self.scopeName), localClause: true)
        if let owner = Self.owner(around: Syntax(node)) { recordSelfConstraints(owner, node.genericWhereClause) }
        return .visitChildren
    }

    override func visit(_ node: InitializerDeclSyntax) -> SyntaxVisitorContinueKind {
        recordGenericConstraints(node.genericParameterClause, node.genericWhereClause,
                                 scope: Self.owner(around: Syntax(node)).map(Self.scopeName), localClause: true)
        let list = Self.parameters(node.signature.parameterClause, of: node)
        var current = node.parent
        while let n = current {
            if let type = n.asProtocol(NamedDeclSyntax.self), n.is(StructDeclSyntax.self) || n.is(ClassDeclSyntax.self)
                || n.is(EnumDeclSyntax.self) || n.is(ActorDeclSyntax.self) {
                add(ArgumentRemovalOperatorCollector.name(type.name), list)
                break
            }
            if let extensionDecl = n.as(ExtensionDeclSyntax.self) {
                if let name = Self.typeName(extensionDecl.extendedType) {
                    add(name, list)
                    lists[ArgumentRemovalOperatorCollector.protocolInitializers, default: []].insert([DeclaredParameter(label: name, defaultValue: nil)])
                }
                break
            }
            if let protocolDecl = n.as(ProtocolDeclSyntax.self) {
                lists[ArgumentRemovalOperatorCollector.protocolInitializers, default: []].insert(
                    [DeclaredParameter(label: ArgumentRemovalOperatorCollector.name(protocolDecl.name), defaultValue: nil)])
                break
            }
            current = n.parent
        }
        return .visitChildren
    }

    /// Records the name of a type or a protocol that the code of the project declares (not the test side: a stub there
    /// may have the name of a type of another module). The other records of the test side only ever keep an argument
    /// from being removed.
    private func recordDeclared(_ name: TokenSyntax) {
        recordType(name)
        guard !inTests else { return }
        lists[ArgumentRemovalOperatorCollector.declaredTypeNames, default: []].insert(
            [DeclaredParameter(label: ArgumentRemovalOperatorCollector.name(name), defaultValue: nil)])
    }

    /// Records a type or a protocol of the project or of its tests (see `ArgumentRemovalOperatorCollector.typeDeclarations`).
    private func recordType(_ name: TokenSyntax) {
        addPair(ArgumentRemovalOperatorCollector.typeDeclarations, ArgumentRemovalOperatorCollector.name(name), "")
    }

    /// Marks a type whose initializers the compiler may write, so that the tool does not know them all.
    private func markUnknownInitializers(_ name: TokenSyntax) {
        lists[ArgumentRemovalOperatorCollector.name(name), default: []].insert(
            [DeclaredParameter(label: ArgumentRemovalOperatorCollector.inheritedMarker, defaultValue: "class")])
    }

    /// Marks a type with an inheritance clause (see `ArgumentRemovalOperatorCollector.inheritedMarker`).
    private func markInheritance(_ name: TokenSyntax, _ clause: InheritanceClauseSyntax?, isClass: Bool) {
        guard let clause else { return }
        let marker = DeclaredParameter(label: ArgumentRemovalOperatorCollector.inheritedMarker, defaultValue: isClass ? "class" : nil)
        lists[ArgumentRemovalOperatorCollector.name(name), default: []].insert([marker] + Self.inherited(clause))
    }

    /// The names in a type of an inheritance clause or a constraint: each member of a composition, without attributes
    /// (`@unchecked Sendable`) and `any`; a type without a name here counts as unknown.
    /// With `qualifiedAsUnknown`, a qualified name (`Foundation.Operation`) counts as unknown: its last part may be
    /// the name of a type of the project.
    static func memberNames(_ type: TypeSyntax, qualifiedAsUnknown: Bool = false) -> [String] {
        if let attributed = type.as(AttributedTypeSyntax.self) { return memberNames(attributed.baseType, qualifiedAsUnknown: qualifiedAsUnknown) }
        if let someOrAny = type.as(SomeOrAnyTypeSyntax.self) { return memberNames(someOrAny.constraint, qualifiedAsUnknown: qualifiedAsUnknown) }
        if let composition = type.as(CompositionTypeSyntax.self) {
            return composition.elements.flatMap { memberNames($0.type, qualifiedAsUnknown: qualifiedAsUnknown) }
        }
        if qualifiedAsUnknown, type.is(MemberTypeSyntax.self) { return [ArgumentRemovalOperatorCollector.unknownType] }
        return [typeName(type) ?? ArgumentRemovalOperatorCollector.unknownType]
    }

    /// The name under which an extension is recorded: `extension:` and the type as written without generic arguments
    /// (`extension:Outer.Inner`), or unknown.
    static func extensionName(_ type: TypeSyntax) -> String {
        var parts: [String] = []
        var current: TypeSyntax? = type
        while let t = current {
            if let member = t.as(MemberTypeSyntax.self) {
                parts.insert(ArgumentRemovalOperatorCollector.name(member.name), at: 0)
                current = member.baseType
            } else if let identifier = t.as(IdentifierTypeSyntax.self) {
                parts.insert(ArgumentRemovalOperatorCollector.name(identifier.name), at: 0)
                current = nil
            } else if let name = typeName(t), parts.isEmpty {
                // `[Int]`, `Int?`: a type of another module
                parts = [name]
                current = nil
            } else {
                return ArgumentRemovalOperatorCollector.unknownType
            }
        }
        return ArgumentRemovalOperatorCollector.extensionPrefix + parts.joined(separator: ".")
    }

    /// Whether a declaration is outside any other declaration (a type, an extension, a function).
    static func isTopLevel(_ node: Syntax) -> Bool {
        var current = node.parent
        while let n = current {
            if n.asProtocol(DeclGroupSyntax.self) != nil || n.is(FunctionDeclSyntax.self) || n.is(InitializerDeclSyntax.self)
                || n.is(AccessorDeclSyntax.self) || n.is(ClosureExprSyntax.self) || n.is(VariableDeclSyntax.self) { return false }
            current = n.parent
        }
        return true
    }

    private func recordKind(_ name: TokenSyntax, _ node: some SyntaxProtocol, _ kind: String) {
        addPair(ArgumentRemovalOperatorCollector.typeKinds, ArgumentRemovalOperatorCollector.name(name),
                (inTests ? "test " : "") + (Self.isTopLevel(Syntax(node)) ? "" : "nested ") + kind)
    }

    private func addPair(_ key: String, _ name: String, _ type: String) {
        lists[key, default: []].insert([DeclaredParameter(label: name, defaultValue: nil, type: type)])
    }

    /// Records what a type conforms to or inherits (see `ArgumentRemovalOperatorCollector.conformances`).
    private func recordConformances(_ name: String, _ clause: InheritanceClauseSyntax?) {
        for inherited in clause?.inheritedTypes ?? [] {
            for member in Self.bothNames(inherited.type) { addPair(ArgumentRemovalOperatorCollector.conformances, name, member) }
        }
    }

    /// The names of `memberNames`, and for a qualified name (`Foundation.Operation`) unknown as well: the last part
    /// links it to a type of the project of that name, unknown keeps it from standing for that type.
    static func bothNames(_ type: TypeSyntax) -> [String] {
        Array(Set(memberNames(type)).union(memberNames(type, qualifiedAsUnknown: true))).sorted()
    }

    /// Records that a value has all the names of a group (a composition, the constraints of a generic parameter).
    private func recordTogether(_ group: [String]) {
        let names = Set(group)
        guard names.count > 1 else { return }
        for name in names { for other in names where other != name { addPair(ArgumentRemovalOperatorCollector.selfConstraints, name, other) } }
    }

    /// `some NSView & Pinned`, `any Sequence & Pageable`, a composition in a clause or a constraint: a value of it has
    /// every name of it.
    override func visit(_ node: CompositionTypeSyntax) -> SyntaxVisitorContinueKind {
        recordTogether(node.elements.flatMap { Self.bothNames($0.type) })
        return .visitChildren
    }

    /// `associatedtype View: NSView, Pinned`
    override func visit(_ node: AssociatedTypeDeclSyntax) -> SyntaxVisitorContinueKind {
        var group = (node.inheritanceClause?.inheritedTypes ?? []).flatMap { Self.bothNames($0.type) }
        for requirement in node.genericWhereClause?.requirements ?? [] {
            guard case .conformanceRequirement(let conformance) = requirement.requirement,
                  conformance.leftType.trimmedDescription == node.name.text else { continue }
            group += Self.bothNames(conformance.rightType)
        }
        recordTogether(group)
        if let scope = Self.owner(around: Syntax(node)).map(Self.scopeName) {
            for member in group { addPair(ArgumentRemovalOperatorCollector.scopedConstraints, scope + "." + node.name.text, member) }
        }
        return .visitChildren
    }

    /// The name of a type for `scopedConstraints`: the last part of the name of an extended type.
    static func scopeName(_ owner: String) -> String {
        ArgumentRemovalOperatorCollector.InheritanceIndex.extendedName(owner) ?? owner
    }

    /// Records the constraints on `Self` of a where clause around the methods of a type (`where Self: NSObject`).
    private func recordSelfConstraints(_ name: String, _ clause: GenericWhereClauseSyntax?) {
        for requirement in clause?.requirements ?? [] {
            let pair: (TypeSyntax, TypeSyntax)?
            switch requirement.requirement {
            case .conformanceRequirement(let conformance): pair = (conformance.leftType, conformance.rightType)
            case .sameTypeRequirement(let sameType):
                pair = Syntax(sameType.leftType).as(TypeSyntax.self).flatMap { left in Syntax(sameType.rightType).as(TypeSyntax.self).map { (left, $0) } }
            default: pair = nil
            }
            guard let (left, right) = pair, left.trimmedDescription == "Self" else { continue }
            for member in Self.memberNames(right, qualifiedAsUnknown: true) { addPair(ArgumentRemovalOperatorCollector.selfConstraints, name, member) }
        }
    }

    /// Records the names that a generic parameter of a declaration must have together (`T: NSObject & P`, or
    /// `T: NSObject` with `where T: P`): a value of `T` is an instance of each of them.
    /// `scope`: the type whose generic parameters and associated types a constraint that does not name a parameter of
    /// `clause` (with `localClause`, the clause of a method) or that names one of the type's own may name.
    private func recordGenericConstraints(_ clause: GenericParameterClauseSyntax?, _ whereClause: GenericWhereClauseSyntax?,
                                          scope: String?, localClause: Bool) {
        var names: [String: [String]] = [:]
        for parameter in clause?.parameters ?? [] {
            if let inherited = parameter.inheritedType { names[parameter.name.text, default: []] += Self.bothNames(inherited) }
        }
        let requirements = Array(whereClause?.requirements ?? []) + Array(clause?.genericWhereClause?.requirements ?? [])
        for requirement in requirements {
            guard case .conformanceRequirement(let conformance) = requirement.requirement else { continue }
            names[conformance.leftType.trimmedDescription, default: []] += Self.bothNames(conformance.rightType)
        }
        let local = localClause ? Set((clause?.parameters ?? []).map(\.name.text)) : []
        for (parameter, group) in names {
            recordTogether(group)
            let name = parameter.hasPrefix("Self.") ? String(parameter.dropFirst(5)) : parameter
            guard let scope, !local.contains(name) else { continue }
            for member in group { addPair(ArgumentRemovalOperatorCollector.scopedConstraints, scope + "." + name, member) }
        }
    }

    /// What a type inherits, by name; a composition or another type that has no name here counts as unknown.
    static func inherited(_ clause: InheritanceClauseSyntax) -> [DeclaredParameter] {
        clause.inheritedTypes.map { DeclaredParameter(label: typeName($0.type) ?? ArgumentRemovalOperatorCollector.unknownType, defaultValue: nil) }
    }

    /// `typealias Req = Request` (the aliased name, or empty when it is not a plain name: a composition, a function type).
    override func visit(_ node: TypeAliasDeclSyntax) -> SyntaxVisitorContinueKind {
        // Only a type alias at the top level names the same type everywhere; one inside a type is listed without the
        // type it stands for, so that an inheritance clause that names it still counts as unknown
        let isTopLevel = node.parent?.is(CodeBlockItemSyntax.self) == true && node.parent?.parent?.parent?.is(SourceFileSyntax.self) == true
        let name = ArgumentRemovalOperatorCollector.name(node.name)
        let members = Self.memberNames(node.initializer.value)
        if !isTopLevel {
            addPair(ArgumentRemovalOperatorCollector.typeKinds, name, (inTests ? "test " : "") + "nested alias")
            for member in members { addPair(ArgumentRemovalOperatorCollector.nestedAliasMembers, name, member) }
        } else if node.initializer.value.is(MemberTypeSyntax.self) {
            addPair(ArgumentRemovalOperatorCollector.typeKinds, name, "qualified alias")
        } else if node.initializer.value.is(CompositionTypeSyntax.self) || node.initializer.value.is(AttributedTypeSyntax.self) {
            for member in Self.memberNames(node.initializer.value, qualifiedAsUnknown: true) {
                addPair(ArgumentRemovalOperatorCollector.aliasMembers, name, member)
            }
        }
        lists[ArgumentRemovalOperatorCollector.typeAliases, default: []].insert(
            [DeclaredParameter(label: ArgumentRemovalOperatorCollector.name(node.name), defaultValue: nil,
                               type: isTopLevel ? Self.typeName(node.initializer.value) ?? "" : "")])
        return .visitChildren
    }

    override func visit(_ node: ProtocolDeclSyntax) -> SyntaxVisitorContinueKind {
        recordDeclared(node.name)
        recordKind(node.name, node, "protocol")
        markInheritance(node.name, node.inheritanceClause, isClass: false)
        let name = ArgumentRemovalOperatorCollector.name(node.name)
        recordConformances(name, node.inheritanceClause)
        // A protocol may require a superclass anywhere in its clause (`protocol Pinned: UIView`), or in its where clause
        for inherited in node.inheritanceClause?.inheritedTypes ?? [] {
            for member in Self.memberNames(inherited.type, qualifiedAsUnknown: true) { addPair(ArgumentRemovalOperatorCollector.typeDeclarations, name, member) }
        }
        recordSelfConstraints(name, node.genericWhereClause)
        recordGenericConstraints(nil, node.genericWhereClause, scope: name, localClause: false)
        return .visitChildren
    }

    override func visit(_ node: ClassDeclSyntax) -> SyntaxVisitorContinueKind {
        recordDeclared(node.name)
        recordKind(node.name, node, "class")
        recordGenerics(node.name, node.genericParameterClause, node.memberBlock)
        markInheritance(node.name, node.inheritanceClause, isClass: true)
        let name = ArgumentRemovalOperatorCollector.name(node.name)
        recordConformances(name, node.inheritanceClause)
        for member in node.inheritanceClause?.inheritedTypes.first.map({ Self.memberNames($0.type, qualifiedAsUnknown: true) }) ?? [] {
            addPair(ArgumentRemovalOperatorCollector.typeDeclarations, name, member)
        }
        recordGenericConstraints(node.genericParameterClause, node.genericWhereClause,
                                 scope: ArgumentRemovalOperatorCollector.name(node.name), localClause: false)
        // Without a designated initializer in its body, a class may get an `init()` from the compiler
        let designated = node.memberBlock.members.contains {
            guard let initializer = $0.decl.as(InitializerDeclSyntax.self) else { return false }
            return !initializer.modifiers.contains { $0.name.text == "convenience" }
        }
        if node.inheritanceClause == nil, !designated { markUnknownInitializers(node.name) }
        return .visitChildren
    }

    override func visit(_ node: EnumDeclSyntax) -> SyntaxVisitorContinueKind {
        recordDeclared(node.name)
        recordKind(node.name, node, "other")
        recordGenerics(node.name, node.genericParameterClause, node.memberBlock)
        recordConformances(ArgumentRemovalOperatorCollector.name(node.name), node.inheritanceClause)
        recordGenericConstraints(node.genericParameterClause, node.genericWhereClause,
                                 scope: ArgumentRemovalOperatorCollector.name(node.name), localClause: false)
        // With a raw type the compiler writes `init?(rawValue:)`, which the tool does not list: treated as a class
        markInheritance(node.name, node.inheritanceClause, isClass: true)
        return .visitChildren
    }

    override func visit(_ node: ActorDeclSyntax) -> SyntaxVisitorContinueKind {
        recordDeclared(node.name)
        recordKind(node.name, node, "other")
        recordGenerics(node.name, node.genericParameterClause, node.memberBlock)
        markInheritance(node.name, node.inheritanceClause, isClass: false)
        recordConformances(ArgumentRemovalOperatorCollector.name(node.name), node.inheritanceClause)
        recordGenericConstraints(node.genericParameterClause, node.genericWhereClause,
                                 scope: ArgumentRemovalOperatorCollector.name(node.name), localClause: false)
        // Without an initializer in its body, an actor may get an `init()` from the compiler
        if !node.memberBlock.members.contains(where: { $0.decl.is(InitializerDeclSyntax.self) }) { markUnknownInitializers(node.name) }
        return .visitChildren
    }

    override func visit(_ node: ExtensionDeclSyntax) -> SyntaxVisitorContinueKind {
        // A conformance added in an extension (`extension Point: Shape`)
        if let name = Self.typeName(node.extendedType), let clause = node.inheritanceClause {
            let marker = DeclaredParameter(label: ArgumentRemovalOperatorCollector.inheritedMarker, defaultValue: nil)
            lists[name, default: []].insert([marker] + Self.inherited(clause))
        }
        let name = Self.extensionName(node.extendedType)
        recordConformances(name, node.inheritanceClause)
        recordSelfConstraints(name, node.genericWhereClause)
        // `extension Box where T: NSView & Pinned`, or `where T: NSView, T: Pinned`
        recordGenericConstraints(nil, node.genericWhereClause, scope: Self.typeName(node.extendedType), localClause: false)
        if !inTests, let extended = Self.typeName(node.extendedType) { addPair(ArgumentRemovalOperatorCollector.typeKinds, extended, "extended") }
        return .visitChildren
    }

    /// Records the generic parameters of a type, for the declarations in its extensions.
    private func recordGenerics(_ name: TokenSyntax, _ clause: GenericParameterClauseSyntax?, _ members: MemberBlockSyntax) {
        guard let clause else { return }
        let parameters = Set(clause.parameters.map { $0.name.text })
        let names = parameters.union(Self.genericAliases(members, parameters))
        lists[ArgumentRemovalOperatorCollector.genericParameters, default: []].insert(
            [DeclaredParameter(label: ArgumentRemovalOperatorCollector.name(name), defaultValue: nil, type: names.sorted().joined(separator: " "))])
    }

    /// The memberwise initializer of a struct that declares no initializer in its body: a parameter for each stored
    /// property, with the initial value of a `var` as its default (a `let` with an initial value takes no parameter).
    override func visit(_ node: StructDeclSyntax) -> SyntaxVisitorContinueKind {
        recordDeclared(node.name)
        recordKind(node.name, node, "other")
        recordGenerics(node.name, node.genericParameterClause, node.memberBlock)
        markInheritance(node.name, node.inheritanceClause, isClass: false)
        recordConformances(ArgumentRemovalOperatorCollector.name(node.name), node.inheritanceClause)
        recordGenericConstraints(node.genericParameterClause, node.genericWhereClause,
                                 scope: ArgumentRemovalOperatorCollector.name(node.name), localClause: false)
        let members = node.memberBlock.members.map(\.decl)
        // A macro on the struct may write an initializer: the initializers of the struct are not known (the marker of a
        // class)
        guard node.attributes.isEmpty else {
            markUnknownInitializers(node.name)
            return .visitChildren
        }
        guard !members.contains(where: { $0.is(InitializerDeclSyntax.self) }) else { return .visitChildren }
        // A property inside `#if` may or may not be there
        guard !members.contains(where: { $0.is(IfConfigDeclSyntax.self) }) else {
            markUnknownInitializers(node.name)
            return .visitChildren
        }
        let generics = Self.genericNames(around: Syntax(node))
        var list: [DeclaredParameter] = []
        for member in members {
            guard let variable = member.as(VariableDeclSyntax.self),
                  !variable.modifiers.contains(where: { ["static", "class", "lazy"].contains($0.name.text) }) else { continue }
            // A property wrapper or a macro may take the property out of the initializer, or change its parameter
            if !variable.attributes.isEmpty {
                markUnknownInitializers(node.name)
                return .visitChildren
            }
            let isLet = variable.bindingSpecifier.tokenKind == .keyword(.let)
            for binding in variable.bindings {
                guard let pattern = binding.pattern.as(IdentifierPatternSyntax.self) else { continue }
                // A computed property (an accessor block without `willSet` / `didSet` only) is not stored
                if let accessors = binding.accessorBlock {
                    guard case .accessors(let list) = accessors.accessors,
                          list.allSatisfy({ ["willSet", "didSet"].contains($0.accessorSpecifier.text) }) else { continue }
                }
                if isLet, binding.initializer != nil { continue }
                // Without a written type, the type comes from the initial value
                let type = binding.typeAnnotation?.type
                let isGeneric = type.map { Self.isGeneric($0, generics) }
                    ?? binding.initializer.map { Self.mentions($0.value, generics) } ?? false
                // A `var` of an Optional type without an initial value starts as `nil`
                // (only `T?` and `T!`: a property of the type written `Optional<T>` takes a parameter without a default)
                let isOptional = type.map { $0.is(OptionalTypeSyntax.self) || $0.is(ImplicitlyUnwrappedOptionalTypeSyntax.self) } ?? false
                let defaultValue = isLet ? nil : binding.initializer?.value.trimmedDescription ?? (isOptional ? "nil" : nil)
                list.append(DeclaredParameter(label: ArgumentRemovalOperatorCollector.name(pattern.identifier),
                                              defaultValue: defaultValue,
                                              type: type?.trimmedDescription ?? "", isGeneric: isGeneric))
            }
        }
        add(ArgumentRemovalOperatorCollector.name(node.name), list)
        return .visitChildren
    }

    override func visit(_ node: EnumCaseElementSyntax) -> SyntaxVisitorContinueKind {
        if let clause = node.parameterClause {
            let generics = Self.genericNames(around: Syntax(node))
            add(ArgumentRemovalOperatorCollector.name(node.name), clause.parameters.map {
                DeclaredParameter(label: $0.firstName.map(ArgumentRemovalOperatorCollector.name) ?? "_",
                                  defaultValue: $0.defaultValue?.value.trimmedDescription,
                                  type: $0.type.trimmedDescription, isGeneric: Self.isGeneric($0.type, generics))
            })
        }
        return .visitChildren
    }
}
