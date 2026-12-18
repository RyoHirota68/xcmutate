import SwiftParser
import SwiftSyntax

/// What the generator needs to know about the files of the project other than the one it mutates.
///
/// - Functions declared `-> Never` in any file: a call to one must not be wrapped for removal, or the function that
///   ends with it no longer returns on every path and does not compile even with all mutants off.
/// - Result builder types (`@resultBuilder`) whose name does not end in `Builder`: statements in their bodies are
///   not wrapped in `if`, which the builder may not accept.
/// - Members of types (and extensions) that bear a name of `collection-method` (`var first: Step`): a call of that
///   name may be the project's own, which has no counterpart.
public struct ProjectDeclarations: Sendable, Equatable {
    public var neverReturningNames: Set<String> = []
    public var resultBuilderNames: Set<String> = []
    public var memberNames: Set<String> = []

    public init() {}

    /// `memberNames`: whether to look for the members of `collection-method` too (only when it is on: it opens more files).
    public static func scan(sources: [String], memberNames: Bool = false) -> ProjectDeclarations {
        var result = ProjectDeclarations()
        for source in sources where source.contains("Never") || source.contains("resultBuilder")
            || (memberNames && ProjectDeclarationFinder.mayDeclareMember(source)) {
            let finder = ProjectDeclarationFinder(viewMode: .sourceAccurate)
            finder.walk(Parser.parse(source: source))
            result.neverReturningNames.formUnion(finder.neverReturningNames)
            result.resultBuilderNames.formUnion(finder.resultBuilderNames)
            result.memberNames.formUnion(finder.memberNames)
        }
        return result
    }

    /// Adds the declarations to the options (the lists the user configured are kept).
    public func apply(to options: inout GeneratorOptions) {
        options.neverReturningNames.formUnion(neverReturningNames)
        options.resultBuilderNames.formUnion(resultBuilderNames)
        options.projectMemberNames.formUnion(memberNames)
    }
}

final class ProjectDeclarationFinder: SyntaxVisitor {
    var neverReturningNames: Set<String> = []
    var resultBuilderNames: Set<String> = []
    var memberNames: Set<String> = []

    /// A quick test on the text before parsing: whether the file may declare a member named as a method of `collection-method`.
    static func mayDeclareMember(_ source: String) -> Bool {
        CollectionMethods.names.contains { name in
            ["func \(name)", "var \(name)", "let \(name)", "case \(name)"].contains { source.contains($0) }
        }
    }

    /// Notes the name when the declaration is a member of a type, an extension or a protocol (a local `let first` is not).
    private func noteMember(_ node: some SyntaxProtocol, name: String) {
        guard CollectionMethods.names.contains(name) else { return }
        var current = node.parent
        while let n = current {
            if n.is(MemberBlockItemSyntax.self) { memberNames.insert(name); return }
            if n.is(CodeBlockSyntax.self) || n.is(ClosureExprSyntax.self) || n.is(SourceFileSyntax.self) || n.is(AccessorBlockSyntax.self) { return }
            current = n.parent
        }
    }

    override func visit(_ node: FunctionDeclSyntax) -> SyntaxVisitorContinueKind {
        if let type = node.signature.returnClause?.type.trimmedDescription, type == "Never" || type == "Swift.Never" {
            neverReturningNames.insert(node.name.text)
        }
        noteMember(node, name: node.name.text)
        return .visitChildren
    }

    override func visit(_ node: VariableDeclSyntax) -> SyntaxVisitorContinueKind {
        for binding in node.bindings {
            if let name = binding.pattern.as(IdentifierPatternSyntax.self)?.identifier.text { noteMember(node, name: name) }
        }
        return .visitChildren
    }

    override func visit(_ node: EnumCaseElementSyntax) -> SyntaxVisitorContinueKind {
        noteMember(node, name: node.name.text)
        return .visitChildren
    }

    private func note(_ node: some WithAttributesSyntax, name: String) {
        if ExclusionRules.hasAttribute(Syntax(node), in: ["resultBuilder", "_functionBuilder"]) { resultBuilderNames.insert(name) }
    }

    override func visit(_ node: StructDeclSyntax) -> SyntaxVisitorContinueKind { note(node, name: node.name.text); return .visitChildren }
    override func visit(_ node: EnumDeclSyntax) -> SyntaxVisitorContinueKind { note(node, name: node.name.text); return .visitChildren }
    override func visit(_ node: ClassDeclSyntax) -> SyntaxVisitorContinueKind { note(node, name: node.name.text); return .visitChildren }
    override func visit(_ node: ActorDeclSyntax) -> SyntaxVisitorContinueKind { note(node, name: node.name.text); return .visitChildren }
}

/// Extracts only the `precedencegroup` and `operator` declarations from multiple files.
///
/// When the precedence group of a custom operator is declared in another file (of the same module), a single file is not enough
/// to fold the expression, and no mutants can be created for it (`unfoldable-operators`). Collecting the declarations from the
/// files of the target module and passing them to `GeneratorOptions.extraOperatorDeclarations` makes folding possible.
public enum OperatorDeclarations {
    public static func extract(from sources: [String]) -> String {
        var decls: [String] = []
        for source in sources where source.contains("operator") || source.contains("precedencegroup") {
            let tree = Parser.parse(source: source)
            for item in tree.statements {
                if let d = item.item.as(PrecedenceGroupDeclSyntax.self) { decls.append(d.trimmedDescription) }
                if let d = item.item.as(OperatorDeclSyntax.self) { decls.append(d.trimmedDescription) }
            }
        }
        return decls.joined(separator: "\n")
    }
}
