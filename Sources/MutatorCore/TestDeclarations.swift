import SwiftParser
import SwiftSyntax

/// What a Swift file declares, as far as reusing results between runs (`--reuse`) needs to know: which types a
/// test identifier such as `CartTests/testTotal()` can refer to, and whether the file holds tests at all.
public enum TestImports {
    static let frameworks: Set<String> = ["XCTest", "Testing", "Quick", "Nimble"]

    /// Whether the file imports a test framework or imports a module `@testable`: by its import declarations, not by
    /// its text (a product file that holds `import XCTest` in a multi-line string, a template for a test file, is not test code).
    public static func importsTestFramework(_ source: String) -> Bool {
        // Most files do not mention any of this; they are not parsed
        guard source.contains("@testable") || frameworks.contains(where: { source.contains($0) }) else { return false }
        final class Visitor: SyntaxVisitor {
            var found = false
            override func visit(_ node: ImportDeclSyntax) -> SyntaxVisitorContinueKind {
                if let first = node.path.first?.name.text, TestImports.frameworks.contains(first) { found = true }
                for element in node.attributes {
                    if case let .attribute(attribute) = element, attribute.attributeName.trimmedDescription == "testable" { found = true }
                }
                return .skipChildren
            }
        }
        let visitor = Visitor(viewMode: .sourceAccurate)
        visitor.walk(Parser.parse(source: source))
        return visitor.found
    }
}

public struct DeclaredClass: Sendable, Equatable, Hashable {
    public var name: String
    /// The first name of the inheritance clause, without its module and generic arguments (`BaseTests<Int>` is
    /// `BaseTests`): the superclass, or a protocol. Nil without an inheritance clause.
    public var firstInherited: String?
    /// Marked `@objc(Name)`: XCTest knows the class by that name, not by its Swift name.
    public var objcRenamed = false
    /// Declared `final`: no class can inherit from it.
    public var isFinal = false
    /// Declared `private` or `fileprivate`: the Objective-C runtime, through which XCTest finds the class, may know it by
    /// a mangled name.
    public var isPrivate = false
    /// The first inherited name was written with a module or an outer type (`TestKit.ContractTests`): the plain name
    /// may be another type of the tree.
    public var firstInheritedQualified = false
    /// Declared with generic parameters: the Objective-C runtime does not see its methods, so XCTest runs none of them
    /// in it (a subclass that fixes the parameters runs them).
    public var isGeneric = false
}

public struct TestDeclarations: Sendable, Equatable {
    /// Types declared or extended in the file (at any nesting level) with the names of their inheritance clauses.
    public var types: [String: Set<String>] = [:]
    /// Functions at file level that are marked `@Test`.
    public var topLevelTests: Set<String> = []
    /// Whether the file declares tests: a `@Test` function, a `@Suite` type, or a method named `test…` in a class.
    public var declaresTests = false
    /// Types that hold tests in this file: marked `@Suite`, or holding a `@Test` function or a method named `test…`
    /// in a class or an extension.
    public var testTypes: Set<String> = []
    /// Declarations at file level that other files can use besides the test types and their extensions: functions,
    /// variables, other types and extensions of other types that are not `private` or `fileprivate` ("func make",
    /// "extension Cart"). A change of such a file can change what tests elsewhere do.
    public var sharedDeclarations: [String] = []
    /// Test types declared as classes without `final`: other files may subclass them and inherit their tests.
    public var openTestClasses: Set<String> = []
    /// Types declared inside another type or extension, or extended by a qualified name (`extension Outer.Inner`):
    /// their test identifier is not `Target/Name`.
    public var nestedTypes: Set<String> = []
    /// Each class declared in the file (at any nesting level, two of one name each listed) with the first name of its
    /// inheritance clause: its superclass, or a protocol; nil without an inheritance clause.
    public var classes: [DeclaredClass] = []
    /// Types that hold Swift Testing tests: marked `@Suite`, or holding an `@Test` function.
    public var swiftTestingTypes: Set<String> = []
    /// Types with a method that XCTest runs if the type is a test case: an instance method named test… without
    /// parameters (`testTypes` also has types with a static method or one with parameters named so, which it never runs).
    public var xctestTypes: Set<String> = []
    /// The types of `xctestTypes` with such a method in their declaration, not only in an extension (Objective-C does
    /// not see a method of an extension of a generic class or of a subclass of one, so XCTest does not run it).
    public var xctestDeclaredTypes: Set<String> = []
    /// Types declared (not only extended) in the file, at any nesting level.
    public var declaredTypes: Set<String> = []
    /// Protocols declared at file level.
    public var protocols: Set<String> = []
    /// Type aliases declared in the file (at any level), with the plain name of the type they stand for, without
    /// module and generic arguments (`typealias MemoryBase = BaseStoreTests<MemoryStore>` is `BaseStoreTests`).
    public var typeAliases: [String: String] = [:]

    public static func scan(source: String) -> TestDeclarations {
        final class Visitor: SyntaxVisitor {
            var result = TestDeclarations()
            var classDepth = 0
            /// The types around the current declaration, innermost last.
            var typeStack: [String] = []

            func attributeNames(_ attributes: AttributeListSyntax) -> [String] {
                attributes.compactMap { element -> String? in
                    guard case let .attribute(attribute) = element else { return nil }
                    return attribute.attributeName.trimmedDescription
                }
            }

            func add(_ name: String, _ inheritance: InheritanceClauseSyntax?, _ attributes: AttributeListSyntax, qualified: Bool = false, extending: Bool = false) {
                if !typeStack.isEmpty || qualified { result.nestedTypes.insert(name) }
                if !extending { result.declaredTypes.insert(name) }
                let inherited = Set((inheritance?.inheritedTypes ?? []).map { $0.type.trimmedDescription.split(separator: ".").last.map(String.init) ?? "" })
                result.types[name, default: []].formUnion(inherited)
                if attributeNames(attributes).contains(where: { $0 == "Suite" || $0 == "Testing.Suite" }) {
                    result.declaresTests = true
                    result.testTypes.insert(name)
                    result.swiftTestingTypes.insert(name)
                }
                typeStack.append(name)
            }

            override func visit(_ node: ClassDeclSyntax) -> SyntaxVisitorContinueKind {
                add(node.name.text, node.inheritanceClause, node.attributes)
                var qualified = false
                let first = node.inheritanceClause?.inheritedTypes.first.map { inherited -> String in
                    // `@unchecked Sendable`, `@MainActor P`: the type under the attributes
                    var type = inherited.type
                    while let attributed = type.as(AttributedTypeSyntax.self) { type = attributed.baseType }
                    if let member = type.as(MemberTypeSyntax.self) { qualified = true; return member.name.text }
                    if let identifier = type.as(IdentifierTypeSyntax.self) { return identifier.name.text }
                    return type.trimmedDescription
                }
                let objcRenamed = node.attributes.contains { element in
                    guard case let .attribute(attribute) = element else { return false }
                    return attribute.attributeName.trimmedDescription == "objc" && attribute.arguments != nil
                }
                result.classes.append(DeclaredClass(name: node.name.text, firstInherited: first, objcRenamed: objcRenamed,
                                                    isFinal: node.modifiers.contains { $0.name.text == "final" },
                                                    isPrivate: node.modifiers.contains { ["private", "fileprivate"].contains($0.name.text) },
                                                    firstInheritedQualified: qualified, isGeneric: node.genericParameterClause != nil))
                classDepth += 1
                return .visitChildren
            }
            override func visitPost(_ node: ClassDeclSyntax) { classDepth -= 1; typeStack.removeLast() }
            override func visit(_ node: StructDeclSyntax) -> SyntaxVisitorContinueKind { add(node.name.text, node.inheritanceClause, node.attributes); return .visitChildren }
            override func visitPost(_ node: StructDeclSyntax) { typeStack.removeLast() }
            override func visit(_ node: EnumDeclSyntax) -> SyntaxVisitorContinueKind { add(node.name.text, node.inheritanceClause, node.attributes); return .visitChildren }
            override func visitPost(_ node: EnumDeclSyntax) { typeStack.removeLast() }
            override func visit(_ node: ActorDeclSyntax) -> SyntaxVisitorContinueKind { add(node.name.text, node.inheritanceClause, node.attributes); return .visitChildren }
            override func visitPost(_ node: ActorDeclSyntax) { typeStack.removeLast() }
            override func visit(_ node: ProtocolDeclSyntax) -> SyntaxVisitorContinueKind {
                if typeStack.isEmpty { result.protocols.insert(node.name.text) }
                return .skipChildren
            }
            override func visit(_ node: TypeAliasDeclSyntax) -> SyntaxVisitorContinueKind {
                var type = node.initializer.value
                while let attributed = type.as(AttributedTypeSyntax.self) { type = attributed.baseType }
                let target = type.as(MemberTypeSyntax.self)?.name.text ?? type.as(IdentifierTypeSyntax.self)?.name.text ?? type.trimmedDescription
                result.typeAliases[node.name.text] = target
                return .skipChildren
            }
            override func visit(_ node: ExtensionDeclSyntax) -> SyntaxVisitorContinueKind {
                // `extension Outer.Inner` extends `Inner`; an extension of a class may hold test methods too
                let parts = node.extendedType.trimmedDescription.split(separator: ".")
                let name = parts.last.map(String.init) ?? ""
                add(name, node.inheritanceClause, node.attributes, qualified: parts.count > 1, extending: true)
                classDepth += 1
                return .visitChildren
            }
            override func visitPost(_ node: ExtensionDeclSyntax) { classDepth -= 1; typeStack.removeLast() }

            override func visit(_ node: FunctionDeclSyntax) -> SyntaxVisitorContinueKind {
                let isTest = attributeNames(node.attributes).contains { $0 == "Test" || $0 == "Testing.Test" }
                if isTest {
                    result.declaresTests = true
                    if node.parent?.parent?.parent?.is(SourceFileSyntax.self) == true { result.topLevelTests.insert(node.name.text) }
                }
                if classDepth > 0, node.name.text.hasPrefix("test") { result.declaresTests = true }
                if isTest || (classDepth > 0 && node.name.text.hasPrefix("test")), let type = typeStack.last { result.testTypes.insert(type) }
                if isTest, let type = typeStack.last { result.swiftTestingTypes.insert(type) }
                // (a member of the type, not a function inside a body)
                if TestDeclarations.isXCTestMethod(node), let block = node.parent?.parent?.parent, block.is(MemberBlockSyntax.self), let type = typeStack.last {
                    result.xctestTypes.insert(type)
                    if block.parent?.is(ExtensionDeclSyntax.self) == false { result.xctestDeclaredTypes.insert(type) }
                }
                return .visitChildren
            }
        }
        let tree = Parser.parse(source: source)
        let visitor = Visitor(viewMode: .sourceAccurate)
        visitor.walk(tree)
        var result = visitor.result
        // What the file offers other files, once the test types are known
        // `private(set)` hides only the setter: other files can still read the value
        func hidden(_ modifiers: DeclModifierListSyntax) -> Bool {
            modifiers.contains { ["private", "fileprivate"].contains($0.name.text) && $0.detail == nil }
        }
        let declaredHere = Set(tree.statements.compactMap { item -> String? in
            guard let decl = item.item.as(DeclSyntax.self) else { return nil }
            return decl.as(ClassDeclSyntax.self)?.name.text ?? decl.as(StructDeclSyntax.self)?.name.text
                ?? decl.as(EnumDeclSyntax.self)?.name.text ?? decl.as(ActorDeclSyntax.self)?.name.text
        })
        /// The members of a test type that other files can use: static and class members, methods that are not
        /// tests, and nested types, unless private. Stored instance properties, initializers and overrides (setUp)
        /// are the suite's own state, which other files would reach only through an instance of the suite.
        func sharedMembers(of type: String, _ members: MemberBlockItemListSyntax, isClass: Bool) {
            for member in members {
                let decl = member.decl
                if let function = decl.as(FunctionDeclSyntax.self) {
                    let names = function.attributes.compactMap { element -> String? in
                        guard case let .attribute(attribute) = element else { return nil }
                        return attribute.attributeName.trimmedDescription
                    }
                    let modifiers = function.modifiers.map(\.name.text)
                    // XCTest runs such methods of classes only
                    let isTest = names.contains { $0 == "Test" || $0 == "Testing.Test" } || (isClass && TestDeclarations.isXCTestMethod(function))
                    if isTest || hidden(function.modifiers) || modifiers.contains("override") { continue }
                    result.sharedDeclarations.append("\(type).\(function.name.text)")
                } else if let variable = decl.as(VariableDeclSyntax.self) {
                    let modifiers = variable.modifiers.map(\.name.text)
                    let computed = variable.bindings.contains { $0.accessorBlock != nil }
                    guard !hidden(variable.modifiers), !modifiers.contains("override"),
                          modifiers.contains("static") || modifiers.contains("class") || computed else { continue }
                    result.sharedDeclarations.append("\(type)." + variable.bindings.map { $0.pattern.trimmedDescription }.joined(separator: ", "))
                } else if decl.is(InitializerDeclSyntax.self) || decl.is(DeinitializerDeclSyntax.self) {
                    continue
                } else if let nested = decl.asProtocol(NamedDeclSyntax.self), !(decl.asProtocol(WithModifiersSyntax.self).map { hidden($0.modifiers) } ?? false) {
                    result.sharedDeclarations.append("\(type).\(nested.name.text)")
                } else if !decl.is(PoundSourceLocationSyntax.self), !(decl.asProtocol(WithModifiersSyntax.self).map { hidden($0.modifiers) } ?? false) {
                    result.sharedDeclarations.append("\(type): " + (decl.trimmedDescription.split(separator: "\n").first.map { String($0.prefix(60)) } ?? "a member"))
                }
            }
        }
        for item in tree.statements {
            guard let decl = item.item.as(DeclSyntax.self) else { continue }
            if decl.is(ImportDeclSyntax.self) { continue }
            if let node = decl.as(ClassDeclSyntax.self) {
                if result.testTypes.contains(node.name.text) {
                    if !node.modifiers.contains(where: { $0.name.text == "final" }) { result.openTestClasses.insert(node.name.text) }
                    sharedMembers(of: node.name.text, node.memberBlock.members, isClass: true)
                } else if !hidden(node.modifiers) { result.sharedDeclarations.append("class \(node.name.text)") }
            } else if let node = decl.as(StructDeclSyntax.self) {
                if result.testTypes.contains(node.name.text) { sharedMembers(of: node.name.text, node.memberBlock.members, isClass: false) }
                else if !hidden(node.modifiers) { result.sharedDeclarations.append("struct \(node.name.text)") }
            } else if let node = decl.as(EnumDeclSyntax.self) {
                if result.testTypes.contains(node.name.text) { sharedMembers(of: node.name.text, node.memberBlock.members, isClass: false) }
                else if !hidden(node.modifiers) { result.sharedDeclarations.append("enum \(node.name.text)") }
            } else if let node = decl.as(ActorDeclSyntax.self) {
                if result.testTypes.contains(node.name.text) { sharedMembers(of: node.name.text, node.memberBlock.members, isClass: false) }
                else if !hidden(node.modifiers) { result.sharedDeclarations.append("actor \(node.name.text)") }
            } else if let node = decl.as(ExtensionDeclSyntax.self) {
                let name = node.extendedType.trimmedDescription.split(separator: ".").last.map(String.init) ?? ""
                if !result.testTypes.contains(name) || !declaredHere.contains(name) {
                    // An extension of another type, or of a test type declared in another file (whose subclasses,
                    // elsewhere, inherit the tests it adds)
                    if !hidden(node.modifiers) { result.sharedDeclarations.append("extension \(name)") }
                } else {
                    // An extension of a class declared in this file
                    let isClass = tree.statements.contains { $0.item.as(ClassDeclSyntax.self)?.name.text == name }
                    sharedMembers(of: name, node.memberBlock.members, isClass: isClass)
                }
            } else if let node = decl.as(FunctionDeclSyntax.self) {
                let isTest = node.attributes.contains { element in
                    guard case let .attribute(attribute) = element else { return false }
                    return ["Test", "Testing.Test"].contains(attribute.attributeName.trimmedDescription)
                }
                if !isTest, !hidden(node.modifiers) { result.sharedDeclarations.append("func \(node.name.text)") }
            } else if let node = decl.as(VariableDeclSyntax.self) {
                if !hidden(node.modifiers) { result.sharedDeclarations.append("var " + node.bindings.map { $0.pattern.trimmedDescription }.joined(separator: ", ")) }
            } else if !(decl.is(PoundSourceLocationSyntax.self)) {
                // Type aliases, protocols, operators, macros, #if blocks: whatever they are, other files may use them
                result.sharedDeclarations.append(decl.trimmedDescription.split(separator: "\n").first.map { String($0.prefix(60)) } ?? "a declaration")
            }
        }
        return result
    }

    /// Whether XCTest runs the method in a test case: an instance method named test… without parameters, generic
    /// parameters, a result (other than `Void`) or typed throws, whose Objective-C selector is its name (no `@nonobjc`,
    /// no `@objc(name)`).
    static func isXCTestMethod(_ function: FunctionDeclSyntax) -> Bool {
        let modifiers = function.modifiers.map(\.name.text)
        let result = function.signature.returnClause?.type.trimmedDescription
        let objcNamed = function.attributes.contains { element in
            guard case let .attribute(attribute) = element else { return false }
            let name = attribute.attributeName.trimmedDescription
            return name == "nonobjc" || (name == "objc" && attribute.arguments != nil)
        }
        return function.name.text.hasPrefix("test") && function.signature.parameterClause.parameters.isEmpty
            && function.genericParameterClause == nil && (result == nil || result == "Void" || result == "()")
            && function.signature.effectSpecifiers?.throwsClause?.type == nil && !objcNamed
            && !modifiers.contains("static") && !modifiers.contains("class")
    }

    /// The tokens that start on the given lines, joined by a space: the text of a declaration without comments,
    /// line breaks and indentation, so that reformatting it does not look like a change.
    public static func tokenText(source: String, lines: LineSpan) -> String {
        let tree = Parser.parse(source: source)
        let converter = SourceLocationConverter(fileName: "", tree: tree)
        var parts: [String] = []
        for token in tree.tokens(viewMode: .sourceAccurate) {
            let line = converter.location(for: token.positionAfterSkippingLeadingTrivia).line
            if line > lines.end { break }
            if line >= lines.start, !token.text.isEmpty { parts.append(token.text) }
        }
        return parts.joined(separator: " ")
    }
}
