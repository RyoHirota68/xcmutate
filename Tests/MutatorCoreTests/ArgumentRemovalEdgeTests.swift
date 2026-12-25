@testable import MutatorCore
import Testing

/// `argument-removal`: shapes of calls, declarations and inheritance clauses that the other suites do not reach, and the
/// answers of `InheritanceIndex` for single names.
@Suite("Operator: argument-removal, edge cases")
struct ArgumentRemovalEdgeTests {
    private let options = GeneratorOptions(operators: [.argumentRemoval])

    private func changes(_ source: String, tests: [String] = []) -> [String] {
        var options = options
        if !tests.isEmpty {
            ProjectDeclarations.scan(sources: tests, parameterLists: true, testSources: Set(tests.indices)).apply(to: &options)
        }
        return generate(source, options: options).mutants.map { "\($0.original) | \($0.mutatedExpression)" }
    }

    private func index(_ source: String) -> ArgumentRemovalOperatorCollector.InheritanceIndex {
        .init(ProjectDeclarations.scan(sources: [source], parameterLists: true).parameterLists)
    }

    @Test func laterArgumentsAreStillTriedAfterOneIsLeftAlone() {
        let source = """
        func put(a: Int = 0, _ x: Int, b: Int = 0) {}
        func log(file: String = #file, level: Int = 0) {}
        func make(size: Int = 3, flag: Bool = false) {}
        func f() {
            put(a: 1, 2, b: 3)
            log(file: "x", level: 2)
            make(size: 3, flag: true)
        }

        """
        #expect(changes(source) == ["b: 3 | put(a: 1, 2)", "level: 2 | log(file: \"x\")", "flag: true | make(size: 3)"])
    }

    @Test func aDeclarationThatOnlyTheTestsHaveKeepsTheCallAlone() {
        let source = "func make(a: Int = 1) {}\nfunc f() { make(a: 2) }\n"
        #expect(changes(source) == ["a: 2 | make()"])
        #expect(changes(source, tests: ["func make(b: Int = 0) {}\n"]).isEmpty)
    }

    @Test func otherDeclarationsOfTheNameMustNotFitTheShorterCall() {
        let source = """
        func g(a: Int = 0, x: Int) {}
        func g(y: Int) {}
        struct Point: Equatable { init(x: Int = 0) {} }
        func f() {
            g(a: 1, x: 2)
            _ = Point(x: 1)
        }

        """
        #expect(changes(source) == ["a: 1 | g(x: 2)", "x: 1 | Point()"])
    }

    @Test func defaultsThatNameAMetatypeAreLeftAlone() {
        let source = "func decode(as type: Any.Type = Int.self, strict: Bool = false) {}\nfunc f() { decode(as: String.self, strict: true) }\n"
        #expect(changes(source) == ["strict: true | decode(as: String.self)"])
    }

    @Test func aTypeAliasInAnInheritanceClauseMayBringAnInitializer() {
        let source = """
        protocol Named {}
        protocol Sized {}
        typealias Both = Named & Sized
        struct Label: Both { init(text: String = "") {} }
        func f() { _ = Label(text: "a") }

        """
        #expect(changes(source).isEmpty)
    }

    @Test func compositionAliasesAndAliasesLinkAConformingClassOfAnotherModule() {
        let ends = """
        extension Pinned { func pin(top: Bool = false) {} }
        func f(_ p: some Pinned) { p.pin(top: true) }

        """
        #expect(changes("protocol Pinned {}\n" + ends) == ["top: true | p.pin()"])
        // `Board` is a subclass of `NSView` that conforms to `Pinned` through a type alias
        #expect(changes("protocol Pinned {}\nprotocol Sized {}\ntypealias Both = Pinned & Sized\nfinal class Board: NSView, Both {}\n" + ends).isEmpty)
        #expect(changes("protocol Pinned {}\ntypealias Pin = Pinned\nfinal class Board: NSView, Pin {}\n" + ends).isEmpty)
        #expect(changes("protocol Pinned {}\nprotocol Sized {}\nenum Traits { typealias Both = Pinned & Sized }\nfinal class Board: NSView, Traits.Both {}\n" + ends).isEmpty)
        #expect(changes("protocol Pinned {}\nenum Traits { typealias Pin = App.Pinned }\nfinal class Board: NSView, Traits.Pin {}\n" + ends).isEmpty)
        // An alias of something else does not make the type's methods inherited
        #expect(changes("protocol Pinned {}\ntypealias Handle = NSView\n" + ends) == ["top: true | p.pin()"])
    }

    @Test func aNameAlsoDeclaredInsideAnotherDeclarationMayBeOfAnotherModule() {
        let job = "final class Job: Operation { func run(fast: Bool = false) {} }\nfunc f(_ j: Job) { j.run(fast: true) }\n"
        #expect(changes("class Operation {}\n" + job) == ["fast: true | j.run()"])
        #expect(changes("class Operation {}\nenum Sync { enum Operation {} }\n" + job).isEmpty)
        #expect(changes("class Operation {}\n" + job, tests: ["enum Fakes { enum Operation {} }\n"]).isEmpty)
    }

    @Test func anExtensionOnTheTestSideOfAStubOfTheTests() {
        let code = "protocol Store {}\nextension Store { func save(flush: Bool = false) {} }\nfunc f(_ s: Store) { s.save(flush: true) }\n"
        #expect(changes(code, tests: ["final class FakeStore {}\nextension FakeStore: Store {}\n"]) == ["flush: true | s.save()"])
    }

    @Test func longNamesAndCallsOfTheSameMethodAgain() {
        let source = """
        final class DocumentWindow { func close(force: Bool = false) {} }
        func f(_ w: DocumentWindow) {
            w.close(force: true)
            w.close(force: true)
        }

        """
        #expect(changes(source) == ["force: true | w.close()", "force: true | w.close()"])
    }

    @Test func aProjectProtocolThatRefinesOneOfAnotherModule() {
        let source = """
        protocol Loading {}
        protocol Pageable: Sequence {}
        extension Loading { func load(cached: Bool = true) {} }
        struct Feed: Loading, Pageable {}
        func f(_ feed: Feed) { feed.load(cached: false) }

        """
        #expect(changes(source).isEmpty)
    }

    @Test func singleNamesAskedOfTheIndex() {
        // `Inner` is not declared, so the extension may extend a type of another module
        let nested = index("enum Outer {}\nextension Outer.Inner {}\n")
        #expect(nested.hasSuperclassOfOtherModule("extension:Outer.Inner"))
        #expect(!index("enum Outer { struct Inner {} }\nextension Outer.Inner {}\n").hasSuperclassOfOtherModule("extension:Outer.Inner"))
        // A plain type alias at the top level stands for the class it names
        let aliased = index("class Base {}\ntypealias Root = Base\nfinal class Leaf: Root {}\n")
        #expect(!aliased.hasSuperclassOfOtherModule("Leaf"))
        #expect(!aliased.hasSuperclassOfOtherModule("Root"))
        // A name that the project does not declare, asked about itself, may be a class even if it is a known protocol
        #expect(nested.hasSuperclassOfOtherModule("Equatable"))
        // Two ways to the same protocol before the constraint that leads to a class of another module
        let twice = index("protocol P {}\nprotocol X: P where Self: ZView, Self: P {}\nextension X where Self: NSView {}\n")
        #expect(twice.hasSuperclassOfOtherModule("extension:X"))
        // Two protocols that refine the same one: the second visit of `Root` is skipped, and the constraint on `Self`,
        // still pending below them, names a class of another module
        let diamond = index("protocol Root {}\nprotocol Left: Root {}\nprotocol Right: Root {}\nprotocol Item: Left, Right where Self: NSObject {}\n")
        #expect(diamond.hasSuperclassOfOtherModule("Item"))
    }

    @Test func aliasesWithoutAPlainNameAndChainsOfAliases() {
        let nested = """
        struct Request { init(url: String, timeout: Int = 30) {} }
        struct Response { init(url: String, timeout: Int) {} }
        enum API { typealias Request = Int; typealias Response = Int }
        func f() { _ = Request(url: "a", timeout: 5) }

        """
        #expect(changes(nested) == ["timeout: 5 | Request(url: \"a\")"])
        // Whatever the order in which the aliases are read
        let chain = """
        struct Target { init(x: Int, y: Int = 0) {} }
        typealias A1 = Target
        typealias A2 = A1
        typealias A3 = A2
        typealias A4 = A3
        typealias A5 = A4
        typealias A6 = A5
        func f() { _ = A6(x: 1, y: 2) }

        """
        #expect(changes(chain) == ["y: 2 | A6(x: 1)"])
    }

    @Test func unlabeledParametersWithDefaultsVariadicsAndExtraArguments() {
        let source = """
        func make(_ a: Int, _ b: Int = 0, size: Int = 1) {}
        func log(_ items: Any..., level: Int = 0) {}
        func show(_ v: Int, tint: Int = 0) {}
        func f() {
            make(1, size: 2)
            log(level: 2)
            show(1, 2, tint: 3)
        }

        """
        #expect(changes(source) == ["size: 2 | make(1)", "level: 2 | log()"])
    }

    @Test func genericParametersWithDigitsOrUnderscoresInTheirNames() {
        let source = """
        struct Pair<T1, T2> {}
        extension Pair { func swap(to other: T2? = nil) {} }
        struct Box<Item_> {}
        extension Box { func fill(with item: Item_? = nil) {} }
        func f(_ p: Pair<Int, Int>, _ b: Box<Int>, _ q: Int, _ i: Int) {
            p.swap(to: q)
            b.fill(with: i)
        }

        """
        #expect(changes(source).isEmpty)
    }

    @Test func aMethodOfATypeWhoseNameIsAlsoAClassOfAnotherModule() {
        let source = """
        struct Item { func mark(done: Bool = false) {} }
        enum Kind { case a; func next(wrap: Bool = false) {} }
        actor Worker { func drain(all: Bool = false) {} }
        enum Legacy {
            final class Item: NSObject {}
            final class Kind: NSObject {}
            final class Worker: NSObject {}
        }
        func f(_ i: Item, _ k: Kind, _ w: Worker) async {
            i.mark(done: true)
            k.next(wrap: true)
            await w.drain(all: true)
        }

        """
        #expect(changes(source).isEmpty)
    }

    @Test func typesNestedInAnExtensionOfATypeOfAnotherModule() {
        let source = """
        extension UIColor {
            struct Palette { func tint(dark: Bool = false) {} }
            final class Picker { func pick(all: Bool = false) {} }
            enum Mode { case a; func next(wrap: Bool = false) {} }
            actor Queue { func drain(all: Bool = false) {} }
        }
        func f(_ p: UIColor.Palette, _ k: UIColor.Picker, _ m: UIColor.Mode, _ q: UIColor.Queue) async {
            p.tint(dark: true)
            k.pick(all: true)
            m.next(wrap: true)
            await q.drain(all: true)
        }

        """
        #expect(changes(source) == ["dark: true | p.tint()", "all: true | k.pick()", "wrap: true | m.next()", "all: true | q.drain()"])
    }

    @Test func propertiesOfATypeNestedInAnExtensionOfAGenericType() {
        let source = """
        struct Box<Element> {}
        extension Box { struct Slot { var value: Element? = nil; var count: Int = 0 } }
        struct Pair<T> {}
        extension Pair { struct Cell { var value: T? = nil; var count: Int = 0 } }
        func f(_ e: Int) {
            _ = Box<Int>.Slot(value: e, count: 2)
            _ = Pair<Int>.Cell(value: e, count: 2)
        }

        """
        #expect(changes(source) == ["count: 2 | Box<Int>.Slot(value: e)", "count: 2 | Pair<Int>.Cell(value: e)"])
    }

    @Test func aliasesOfAGenericParameterDeclaredAfterOtherMembers() {
        let source = """
        struct Holder<T> {
            var count: Int = 0
            var items: Boxed? = nil
            typealias Boxed = [Payload]
            typealias Payload = T
        }
        func f(_ x: [Int]) { _ = Holder(count: 1, items: x) }

        """
        #expect(changes(source) == ["count: 1 | Holder(items: x)"])
    }

    @Test func opaqueTypesSelfAndSingleLowercaseLetters() {
        let source = """
        protocol Shape {}
        func draw(in shape: some Shape = Circle(), scale: Int = 1) {}
        struct Node { func link(to other: Self? = nil) {} }
        let k = 1
        struct Box<Element> {}
        extension Box { struct Slot { var size = k } }
        func f(_ n: Node, _ c: Circle) {
            draw(in: c)
            n.link(to: n)
            _ = Box<Int>.Slot(size: 2)
        }

        """
        #expect(changes(source) == ["size: 2 | Box<Int>.Slot()"])
    }

    @Test func extensionsOfQualifiedAndSugaredTypes() {
        let qualified = """
        enum Outer { struct Inner {} }
        extension Outer.Inner { init(size: Int, scale: Int = 1) { self.init() } }
        func f() { _ = Outer.Inner(size: 1, scale: 2) }

        """
        #expect(changes(qualified) == ["scale: 2 | Outer.Inner(size: 1)"])
        // An initializer in an extension of a type of another module may come to any type whose clause names one
        for extended in ["[Int]", "[String: Int]", "Int?"] {
            let source = "extension \(extended) { init(size: Int) { self.init() } }\nstruct Point: Equatable { init(x: Int = 0) {} }\nfunc f() { _ = Point(x: 1) }\n"
            #expect(changes(source).isEmpty, "\(extended)")
        }
    }

    @Test func constraintsOfTheGenericParametersOfMethodsAndInitializers() {
        let ends = "protocol Pinned {}\nextension Pinned { func pin(top: Bool = false) {} }\nfunc f(_ p: some Pinned) { p.pin(top: true) }\n"
        // A method's or an initializer's own `T` is not the type's
        #expect(changes(ends + "struct Holder<T: Pinned> { func run<T: NSView>(_ t: T) {} }\n") == ["top: true | p.pin()"])
        #expect(changes(ends + "struct Holder<T: Pinned> { init<T: NSView>(_ t: T) {} }\n") == ["top: true | p.pin()"])
        // A `where` clause of an initializer: a value of `T` is both
        #expect(changes(ends + "struct Holder<T> { init(_ t: T) where T: Pinned, T: NSView {} }\n").isEmpty)
    }

    @Test func initializersInTheBodyOfAClassOrAnEnum() {
        let source = """
        final class Loader { init(path: String, retries: Int = 0) {} }
        enum Shape { case dot; init(size: Int, round: Bool = false) { self = .dot } }
        func f() {
            _ = Loader(path: "a", retries: 2)
            _ = Shape(size: 1, round: true)
        }

        """
        #expect(changes(source) == ["retries: 2 | Loader(path: \"a\")", "round: true | Shape(size: 1)"])
    }

    @Test func aStubOfTheTestsDoesNotDeclareATypeOfTheProject() {
        let code = "extension Session { init(id: Int) { self.init() } }\nstruct Point: Equatable { init(x: Int = 0) {} }\nfunc f() { _ = Point(x: 1) }\n"
        #expect(changes(code, tests: ["class Session {}\n"]).isEmpty)
    }
}
