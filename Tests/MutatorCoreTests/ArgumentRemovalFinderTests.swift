@testable import MutatorCore
import Testing

/// `argument-removal`: what `ParameterListFinder` records for the declarations of a file (where a type is declared,
/// its clauses and constraints, type aliases, memberwise initializers), seen through the arguments that the operator
/// removes.
@Suite("Operator: argument-removal, records of the declarations")
struct ArgumentRemovalFinderTests {
    private let options = GeneratorOptions(operators: [.argumentRemoval])

    private func changes(_ source: String) -> [String] {
        generate(source, options: options).mutants.map { "\($0.original) | \($0.mutatedExpression)" }
    }

    /// A method in an extension of the protocol `Pinned`, called on a value of it: its argument is removed unless a
    /// type below `Pinned`, or a constraint on it, may bring a class of another module.
    private let pin = "extension Pinned { func pin(top: Bool = false) {} }\nfunc f(_ p: some Pinned) { p.pin(top: true) }\n"
    private let pinRemoved = ["top: true | p.pin()"]
    /// A method of a subclass of `Operation`: its argument is removed only when `Operation` is unambiguously the class
    /// of the project.
    private let job = "final class Job: Operation { func run(fast: Bool = false) {} }\nfunc f(_ j: Job) { j.run(fast: true) }\n"
    private let jobRemoved = ["fast: true | j.run()"]

    /// A type declared in the body of a function, of a computed property or of a closure at the top level of
    /// `main.swift` is not at the top level: a clause that names it may name a type of another module of that name.
    @Test func typesDeclaredInsideFunctionsPropertiesAndClosures() {
        #expect(changes("class Operation {}\n" + job) == jobRemoved)
        #expect(changes("class Operation {}\nfunc setUp() { enum Operation {} }\n" + job).isEmpty)
        #expect(changes("class Operation {}\nvar current: Int { enum Operation {}; return 0 }\n" + job).isEmpty)
        #expect(changes("class Operation {}\nrun { enum Operation {} }\n" + job).isEmpty)
    }

    /// A type alias inside a function or a type does not name the same type everywhere: a clause that names it may
    /// name a type of another module of that name.
    @Test func typeAliasesInsideFunctionsAndTypes() {
        #expect(changes("class Operation {}\nfunc setUp() { typealias Operation = Int }\n" + job).isEmpty)
        #expect(changes("class Operation {}\nenum Sync { typealias Operation = Int }\n" + job).isEmpty)
    }

    /// An actor nested in another declaration makes the name ambiguous, as a class or an enum does.
    @Test func aNestedActorMakesANameAmbiguous() {
        #expect(changes("class Operation {}\nenum Sync { actor Operation {} }\n" + job).isEmpty)
    }

    /// `where Self == Type` in an extension of a protocol: a class of another module, or a qualified name, may be a
    /// subclass of a class of another module; a class of the project is not.
    @Test func sameTypeConstraintsOnSelf() {
        let types = "protocol Pinned {}\nclass Base {}\n"
        #expect(changes(types + "extension Pinned where Self == Base {}\n" + pin) == pinRemoved)
        #expect(changes(types + "extension Pinned where Self == NSView {}\n" + pin).isEmpty)
        #expect(changes(types + "extension Pinned where Self == App.Base {}\n" + pin).isEmpty)
    }

    /// A constraint on `Self` after one that is not on `Self` in the same `where` clause still counts.
    @Test func aConstraintOnSelfAfterAnotherConstraint() {
        #expect(changes("protocol Pinned {}\nextension Pinned where Self.ID == Int, Self: NSView {}\n" + pin).isEmpty)
    }

    /// A constraint on `Self` in the `where` clause of a protocol's declaration.
    @Test func aConstraintOnSelfInTheWhereClauseOfAProtocol() {
        #expect(changes("protocol Pinned where Self: NSView {}\n" + pin).isEmpty)
    }

    /// The constraints of an associated type in the `where` clause of a protocol's declaration go together.
    @Test func constraintsOfAnAssociatedTypeInTheWhereClauseOfAProtocol() {
        #expect(changes("protocol Pinned {}\nprotocol Holder where Item: Pinned, Item: NSView { associatedtype Item }\n" + pin).isEmpty)
    }

    /// The conformance constraints of a method's `where` clause after a same-type constraint still go together.
    @Test func constraintsAfterASameTypeConstraint() {
        #expect(changes("protocol Pinned {}\nstruct Holder<T> { func run(_ t: T) where T.ID == Int, T: Pinned, T: NSView {} }\n" + pin).isEmpty)
    }

    /// A method's own generic parameter does not keep the constraints of the type's parameters in the same clause
    /// from being read, whatever order they are read in.
    @Test func aMethodsOwnGenericParameterNextToConstraintsOfTheTypes() {
        for i in 0..<32 {
            let holder = "struct Holder<U> { func run<T\(i): Sendable>(_ t: T\(i)) where U: Pinned, U: NSView {} }\n"
            #expect(changes("protocol Pinned {}\n" + holder + pin).isEmpty, "T\(i)")
        }
    }

    /// The constraints of the generic parameters of an enum and an actor, in their clause and `where` clause, and
    /// together with those of an extension.
    @Test func constraintsOfTheGenericParametersOfEnumsAndActors() {
        for kind in ["enum", "actor"] {
            #expect(changes("protocol Pinned {}\n\(kind) Holder<T: Sized> where T: Pinned {}\nprotocol Sized {}\n" + pin) == pinRemoved, "\(kind)")
            #expect(changes("protocol Pinned {}\n\(kind) Holder<T: NSView> where T: Pinned {}\n" + pin).isEmpty, "\(kind)")
            #expect(changes("protocol Pinned {}\n\(kind) Holder<T: NSView> {}\nextension Holder where T: Pinned {}\n" + pin).isEmpty, "\(kind)")
        }
    }

    /// What an enum or an actor conforms to: with a protocol of another module, the method of the protocol's
    /// extension may meet one of the same name.
    @Test func conformancesOfEnumsAndActors() {
        #expect(changes("protocol Pinned {}\nprotocol Sized {}\nenum Mode: Pinned, Sized {}\n" + pin) == pinRemoved)
        #expect(changes("protocol Pinned {}\nenum Mode: Pinned, Equatable {}\n" + pin).isEmpty)
        #expect(changes("protocol Pinned {}\nactor Worker: Pinned, Equatable {}\n" + pin).isEmpty)
    }

    /// A superclass constraint in a protocol's clause: a class of another module, or a qualified name, may be one.
    @Test func superclassConstraintsInTheClauseOfAProtocol() {
        let board = "final class Board: Sub { func run(fast: Bool = false) {} }\nfunc f(_ b: Board) { b.run(fast: true) }\n"
        #expect(changes("class Base {}\nprotocol Sub: Base {}\n" + board) == ["fast: true | b.run()"])
        #expect(changes("class Base {}\nprotocol Sub: App.Base {}\n" + board).isEmpty)
        #expect(changes("protocol Sub: NSView {}\n" + board).isEmpty)
    }

    /// A qualified superclass may be a class of another module with the name of a class of the project.
    @Test func aQualifiedSuperclass() {
        #expect(changes("class Operation {}\nfinal class Job: Foundation.Operation { func run(fast: Bool = false) {} }\nfunc f(_ j: Job) { j.run(fast: true) }\n").isEmpty)
    }

    /// The generic parameters of a class, an enum, an actor or a struct, which a parameter in an extension may name.
    @Test func genericParametersOfEachKindOfType() {
        for declaration in ["final class Box<Item> {}", "enum Box<Item> {}", "actor Box<Item> {}", "struct Box<Item> {}"] {
            let source = declaration + "\nextension Box { func fill(with item: Item? = nil, count: Int = 0) {} }\n"
                + "func f(_ b: Box<Int>, _ i: Int) async { await b.fill(with: i, count: 2) }\n"
            #expect(changes(source) == ["count: 2 | b.fill(with: i)"], "\(declaration)")
        }
    }

    /// A protocol with a clause is not a class; it passes on an initializer of an extension of what it refines.
    @Test func aProtocolWithAClauseIsNotAClass() {
        let source = "protocol Shape {}\nprotocol Round: Shape {}\nstruct Circle: Round { init(r: Int = 0) {} }\nfunc f() { _ = Circle(r: 1) }\n"
        #expect(changes(source) == ["r: 1 | Circle()"])
    }

    /// An actor with a clause is not a class, but it may get an initializer from an extension of a protocol it
    /// conforms to; so may a struct that conforms to it in an extension.
    @Test func initializersOfProtocolExtensionsForActorsAndExtensions() {
        let spawnable = "protocol Spawnable {}\nextension Spawnable { init(seed: Int) { self.init() } }\n"
        #expect(changes("protocol Named {}\nactor Worker: Named { init(size: Int = 0) {} }\nfunc f() { _ = Worker(size: 1) }\n") == ["size: 1 | Worker()"])
        #expect(changes(spawnable + "actor Worker: Spawnable { init(size: Int = 0) {} }\nfunc f() { _ = Worker(size: 1) }\n").isEmpty)
        #expect(changes(spawnable + "struct Point { init(x: Int = 0) {} }\nextension Point: Spawnable {}\nfunc f() { _ = Point(x: 1) }\n").isEmpty)
    }

    /// A class without a superclass whose initializers all have modifiers: `public init` is designated, so the
    /// compiler writes no `init()`; with only a `convenience init`, it may.
    @Test func designatedAndConvenienceInitializersWithModifiers() {
        let call = "func f() { _ = Loader(path: \"a\", retries: 2) }\n"
        #expect(changes("final class Loader { public init(path: String, retries: Int = 0) {} }\n" + call) == ["retries: 2 | Loader(path: \"a\")"])
        #expect(changes("final class Loader { convenience init(path: String, retries: Int = 0) { self.init() } }\n" + call).isEmpty)
    }

    /// A struct with a property inside `#if`: its memberwise initializer is not known, and an initializer of an
    /// extension may not be the one that a shorter call names.
    @Test func aStructWithAPropertyInsideIfConfig() {
        let source = """
        struct Point {
            #if DEBUG
            var trace = 0
            #endif
            var x: Int = 0
        }
        extension Point { init(x: Int, y: Int = 0) { self.init() } }
        func f() { _ = Point(x: 1, y: 2) }

        """
        #expect(changes(source).isEmpty)
    }

    /// The memberwise initializer: a `let` with an initial value before another binding of the same declaration,
    /// a property of type `T!`, and a binding whose type is written after the next one (`var a, b: Int`).
    @Test func memberwiseParametersOfSeveralBindingsAndImplicitlyUnwrappedOptionals() {
        #expect(changes("struct Pair { let a = 1, b: Int; var c: Int = 0 }\nfunc f() { _ = Pair(b: 2, c: 3) }\n") == ["c: 3 | Pair(b: 2)"])
        #expect(changes("struct Box { var size: Int!; var count: Int = 0 }\nfunc f() { _ = Box(size: 1, count: 2) }\n")
            == ["size: 1 | Box(count: 2)", "count: 2 | Box(size: 1)"])
        #expect(changes("struct Pair { var a, b: Int }\nfunc f() { _ = Pair(a: 1, b: 2) }\n").isEmpty)
    }
}
