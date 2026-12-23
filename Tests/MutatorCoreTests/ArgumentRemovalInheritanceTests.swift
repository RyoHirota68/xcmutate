import Foundation
@testable import MutatorCore
import Testing

/// `argument-removal` and the methods that a type may inherit from a class of another module: the shorter call may
/// name the superclass's method of the same name (`draft.copy()` names `NSObject.copy()`), not the project's method with
/// its default value.
@Suite("Operator: argument-removal, methods of a superclass of another module")
struct ArgumentRemovalInheritanceTests {
    private let options = GeneratorOptions(operators: [.argumentRemoval])

    private func changes(_ source: String) -> [String] {
        generate(source, options: options).mutants.map { "\($0.original) | \($0.mutatedExpression)" }
    }

    @Test func leavesMethodsOfASubclassOfAClassOfAnotherModuleAlone() {
        let source = """
        import Foundation

        final class Draft: NSObject {
            var items: [String] = []
            func copy(deep: Bool = false) -> Any { deep ? Draft() : self }
        }

        func duplicate(_ draft: Draft) -> Any {
            draft.copy(deep: true)
        }

        """
        #expect(changes(source).isEmpty)
    }

    @Test func leavesMethodsAloneWhenASuperclassMayComeFromAnotherModule() {
        let source = """
        class Mid: Base {}
        final class Leaf: Mid { func layout(compact: Bool = false) {} }
        final class Sheet: Base {}
        extension Sheet { func present(modal: Bool = false) {} }
        protocol Copyable {}
        extension Copyable { func duplicate(deep: Bool = false) {} }
        final class Note: Base, Copyable {}
        protocol Pinned: Base {}
        extension Pinned { func pin(top: Bool = false) {} }
        final class Card: Base, Pinned {}
        protocol Tinted {}
        extension Tinted { func tint(dark: Bool = false) {} }
        extension Base: Tinted {}
        typealias Root = Base
        final class Pane: Root { func close(compact: Bool = false) {} }
        final class Item: Base { func reset(hard: Bool = false) {} }
        struct Entry { func reset(hard: Bool = false) {} }
        func f(_ leaf: Leaf, _ sheet: Sheet, _ note: Note, _ card: Card, _ pane: Pane, _ entry: Entry) {
            leaf.layout(compact: true)
            sheet.present(modal: true)
            note.duplicate(deep: true)
            card.pin(top: true)
            pane.close(compact: true)
            entry.reset(hard: true)  // `Item.reset(hard:)` has the same parameters, and its class may inherit `reset()`
        }
        func g<T: Tinted>(_ t: T) { t.tint(dark: true) }

        """
        #expect(changes(source).isEmpty)
    }

    @Test func removesArgumentsOfMethodsOfTypesWithoutASuperclassOfAnotherModule() {
        let source = """
        class Root { func open(compact: Bool = false) {} }
        final class Panel: Root { func arrange(compact: Bool = false) {} }
        final class Model: ObservableObject, Equatable {
            static func == (a: Model, b: Model) -> Bool { true }
            func refresh(force: Bool = false) {}
        }
        protocol Loading {}
        extension Loading { func load(cached: Bool = true) {} }
        struct Feed: Loading { func render(compact: Bool = false) {} }
        struct Tag: Hashable { func render(compact: Bool = false) {} }
        func f(_ panel: Panel, _ model: Model, _ feed: Feed) {
            panel.arrange(compact: true)
            panel.open(compact: true)
            model.refresh(force: true)
            feed.render(compact: true)
            feed.load(cached: false)
        }

        """
        #expect(changes(source) == [
            "compact: true | panel.arrange()", "compact: true | panel.open()", "force: true | model.refresh()",
            "compact: true | feed.render()", "cached: false | feed.load()",
        ])
    }

    @Test func aClassOfTheTestsCountsWithItsSuperclass() {
        let code = "protocol Store {}\nextension Store { func save(flush: Bool = false) {} }\nfunc f(_ s: Store) { s.save(flush: true) }\n"
        let fake = ProjectDeclarations.scan(sources: ["final class FakeStore: Store {}\n"], parameterLists: true, testSources: [0])
        var withFake = options
        fake.apply(to: &withFake)
        #expect(generate(code, options: withFake).mutants.map(\.mutatedExpression) == ["s.save()"])
        let viewFake = ProjectDeclarations.scan(sources: ["final class FakeView: NSView, Store {}\n"], parameterLists: true, testSources: [0])
        var withViewFake = options
        viewFake.apply(to: &withViewFake)
        #expect(generate(code, options: withViewFake).mutants.isEmpty)
        // A stub of the tests with the name of the superclass does not make it a class of the project
        let stub = ProjectDeclarations.scan(sources: ["class Session {}\n"], parameterLists: true, testSources: [0])
        var withStub = options
        stub.apply(to: &withStub)
        let sub = "final class Client: Session { func send(retry: Bool = false) {} }\nfunc f(_ c: Client) { c.send(retry: true) }\n"
        #expect(generate(sub, options: withStub).mutants.isEmpty)
    }

    @Test func aCopyOfAMethodOnTheTestSideCountsOnce() {
        let code = "final class Uploader { func upload(retry: Bool = false) {} }\nfunc f(_ u: Uploader) { u.upload(retry: true) }\n"
        let spy = ProjectDeclarations.scan(sources: ["final class UploaderSpy { func upload(retry: Bool = false) {} }\n"],
                                           parameterLists: true, testSources: [0])
        var withSpy = options
        spy.apply(to: &withSpy)
        #expect(generate(code, options: withSpy).mutants.map(\.mutatedExpression) == ["u.upload()"])
    }

    @Test func attributesAndCompositionsInAnInheritanceClause() {
        let kept = """
        protocol Loading {}
        extension Loading { func load(cached: Bool = true) {} }
        final class Cache: @unchecked Sendable { func purge(all: Bool = false) {} }
        final class Store: @MainActor Loading {}
        func f(_ cache: Cache, _ store: Store) {
            cache.purge(all: true)
            store.load(cached: false)
        }

        """
        #expect(changes(kept) == ["all: true | cache.purge()", "cached: false | store.load()"])
        let leftAlone = """
        protocol Copyable {}
        extension Copyable { func duplicate(deep: Bool = false) {} }
        typealias Duplicable = Copyable & Equatable
        final class Draft: NSObject, Duplicable {}
        protocol Sized {}
        extension Sized { func resize(fit: Bool = false) {} }
        final class Frame: NSObject, Sized & Hashable {}
        final class Plate: @MainActor NSView {}
        protocol Boxed {}
        extension Boxed { func seal(tight: Bool = false) {} }
        final class Box: Equatable & Boxed { static func == (a: Box, b: Box) -> Bool { true } }
        extension Plate { func shade(dark: Bool = false) {} }
        func f(_ draft: Draft, _ frame: Frame, _ plate: Plate) {
            draft.duplicate(deep: true)
            frame.resize(fit: true)
            plate.shade(dark: true)
            Box().seal(tight: true)  // `Equatable` next to `Boxed`: a method of `Equatable` would win
        }

        """
        #expect(changes(leftAlone).isEmpty)
    }

    @Test func protocolsConstrainedToAClassOfAnotherModule() {
        let source = """
        protocol Copyable: NSObject {}
        extension Copyable {
            func duplicate(deep: Bool = false) -> Any { self }
            func clone() -> Any { duplicate(deep: true) }
        }
        protocol Pinned {}
        extension Pinned where Self: NSView { func pin(top: Bool = false) {} }
        protocol Framed {}
        extension Framed { func frame(inset: Bool = false) where Self: NSView {} }
        protocol Tinted {}
        extension Tinted { func tint(dark: Bool = false) {} }
        func g<T: NSView & Tinted>(_ t: T) { t.tint(dark: true) }
        protocol Faded {}
        extension Faded { func fade(slow: Bool = false) {} }
        func h<T>(_ t: T) where T: NSView, T: Faded { t.fade(slow: true) }
        protocol Refining: Copyable {}
        extension Refining { func refine(strict: Bool = false) {} }
        func k(_ p: some Pinned, _ q: some Framed, _ r: some Refining) {
            p.pin(top: true)
            q.frame(inset: true)
            r.refine(strict: true)
        }

        """
        #expect(changes(source).isEmpty)
        // A protocol of the project in the same places: the removals are made
        let kept = """
        protocol Base {}
        protocol Pinned: Base {}
        extension Pinned where Self: Base { func pin(top: Bool = false) {} }
        protocol Tinted {}
        extension Tinted { func tint(dark: Bool = false) {} }
        func g<T: Base & Tinted>(_ t: T, _ p: some Pinned) {
            t.tint(dark: true)
            p.pin(top: true)
        }

        """
        #expect(changes(kept) == ["dark: true | t.tint()", "top: true | p.pin()"])
    }

    @Test func aNameOfTheProjectThatAClauseMayNotMean() {
        let source = """
        enum Operation { case add }
        final class Sync: Foundation.Operation { func begin(after delay: Int = 0) {} }
        enum Jobs { enum Thread {} }
        final class Worker: Thread { func spin(fast: Bool = false) {} }
        struct Timer {}
        final class Ticker: Timer { func tick(twice: Bool = false) {} }
        protocol Copyable {}
        extension Copyable { func duplicate(deep: Bool = false) {} }
        enum Traits { typealias Both = Copyable & Identifiable }
        final class Draft: NSObject, Traits.Both { let id = 0 }
        func f(_ sync: Sync, _ worker: Worker, _ ticker: Ticker, _ draft: Draft) {
            sync.begin(after: 5)
            worker.spin(fast: true)
            ticker.tick(twice: true)
            draft.duplicate(deep: true)
        }

        """
        #expect(changes(source).isEmpty)
        // A class of the project at the top level, named plainly: the removal is made
        let kept = "class Root {}\nfinal class Leaf: Root { func grow(tall: Bool = false) {} }\nfunc f(_ l: Leaf) { l.grow(tall: true) }\n"
        #expect(changes(kept) == ["tall: true | l.grow()"])
    }

    @Test func extensionsAndAliasesOfANameThatMayBeOfAnotherModule() {
        let source = """
        enum Mocks { final class Timer {} }
        protocol Schedulable {}
        extension Schedulable { func duplicate(deep: Bool = false) {} }
        extension Timer: Schedulable {}
        class Operation {}
        typealias Base = Foundation.Operation
        final class Job: Base { func halt(force: Bool = false) {} }
        extension Foundation.Operation { func pause(soft: Bool = false) {} }
        func f(_ timer: Timer, _ job: Job, _ op: Foundation.Operation) {
            timer.duplicate(deep: true)
            job.halt(force: true)
            op.pause(soft: true)
        }

        """
        #expect(changes(source).isEmpty)
        // An extension through a type alias inside a type, with a type of the project of the same name elsewhere
        let alias = """
        enum Outer { typealias Inner = NSView }
        struct Inner {}
        extension Outer.Inner { func duplicate(deep: Bool = false) {} }
        func f(_ view: NSView) { view.duplicate(deep: true) }

        """
        #expect(changes(alias).isEmpty)
        // A stub of the tests with the name of the type that the code extends
        let code = "protocol Schedulable {}\nextension Schedulable { func duplicate(deep: Bool = false) {} }\nextension Timer: Schedulable {}\nfunc f(_ t: Timer) { t.duplicate(deep: true) }\n"
        let stub = ProjectDeclarations.scan(sources: ["class Timer {}\n"], parameterLists: true, testSources: [0])
        var withStub = options
        stub.apply(to: &withStub)
        #expect(generate(code, options: withStub).mutants.isEmpty)
        // Types of the project, nested or not, and their extensions: the removals are made
        let kept = """
        enum Outer { struct Inner { func fill(full: Bool = false) {} } }
        extension Outer.Inner { func drain(fast: Bool = false) {} }
        struct Point {}
        extension Point { func move(far: Bool = false) {} }
        func f(_ inner: Outer.Inner, _ p: Point) {
            inner.fill(full: true)
            inner.drain(fast: true)
            p.move(far: true)
        }

        """
        #expect(changes(kept) == ["full: true | inner.fill()", "fast: true | inner.drain()", "far: true | p.move()"])
    }

    @Test func protocolsOfAnotherModuleNextToAProtocolOfTheProject() {
        let source = """
        protocol Pageable {}
        extension Pageable { func reversed(deep: Bool = false) -> [Int] { [] } }
        struct Items: Sequence, Pageable { func makeIterator() -> IndexingIterator<[Int]> { [].makeIterator() } }
        protocol Sorted {}
        extension Sorted { func sorted(stable: Bool = false) -> [Int] { [] } }
        func g<T: Sequence & Sorted>(_ t: T) -> [Int] { t.sorted(stable: true) }
        protocol Ranked {}
        extension Ranked where Self: Collection { func ranked(top: Bool = false) {} }
        func f(_ items: Items, _ r: some Ranked) -> [Int] {
            r.ranked(top: true)
            return items.reversed(deep: true)
        }

        """
        #expect(changes(source).isEmpty)
        // The type's own method: not affected by the protocols of other modules
        let kept = "struct Items: Sequence { func makeIterator() -> IndexingIterator<[Int]> { [].makeIterator() }\n  func reversed(deep: Bool = false) -> [Int] { [] } }\nfunc f(_ i: Items) -> [Int] { i.reversed(deep: true) }\n"
        #expect(changes(kept) == ["deep: true | i.reversed()"])
    }

    @Test func conformancesInExtensionsAndConstraintsInOtherPlaces() {
        let source = """
        protocol Pageable {}
        extension Pageable { func flip(deep: Bool = false) {} }
        struct Items: Sequence { func makeIterator() -> IndexingIterator<[Int]> { [].makeIterator() } }
        extension Items: Pageable {}
        protocol Listed {}
        extension Listed { func list(all: Bool = false) {} }
        struct Rows: Listed {}
        extension Rows: Collection {}
        protocol Pinned {}
        extension Pinned { func pin(top: Bool = false) {} }
        func show(_ v: some NSView & Pinned) { v.pin(top: true) }
        protocol Framed {}
        extension Framed { func frame(inset: Bool = false) {} }
        struct Box<T> {}
        extension Box where T: NSView & Framed { func fit(_ t: T) { t.frame(inset: true) } }
        protocol Tinted {}
        extension Tinted { func tint(dark: Bool = false) {} }
        protocol Holder { associatedtype View: NSView, Tinted }
        protocol Sized {}
        extension Sized { func resize(fit: Bool = false) {} }
        class Operation {}
        func run<T: Foundation.Operation & Sized>(_ t: T) { t.resize(fit: true) }
        struct Make { init<T: NSView & Shaded>(_ t: T) { t.shade(dark: true) } }
        protocol Shaded {}
        extension Shaded { func shade(dark: Bool = false) {} }
        func f(_ items: Items, _ rows: Rows, _ h: some Holder) {
            items.flip(deep: true)
            rows.list(all: true)
        }
        func g<H: Holder>(_ v: H.View) { v.tint(dark: true) }

        """
        #expect(changes(source).isEmpty)
    }

    @Test func constraintsOfAGenericParameterWrittenInSeveralPlaces() {
        let source = """
        protocol Copyable {}
        extension Copyable { func duplicate(deep: Bool = false) -> Any { self } }
        final class Holder<T: NSObject> { func run(_ t: T) -> Any where T: Copyable { t.duplicate(deep: true) } }
        protocol Pinned {}
        extension Pinned { func pin(top: Bool = false) {} }
        struct Box<T: NSView> {}
        extension Box where T: Pinned { func fit(_ t: T) { t.pin(top: true) } }
        protocol Host { associatedtype V: NSView }
        protocol Tinted {}
        extension Tinted { func tint(dark: Bool = false) {} }
        extension Host where V: Tinted { func paint(_ v: V) { v.tint(dark: true) } }
        enum Network { class Error: NSError {} }
        extension Network { final class Failure: Error { func retry(soon: Bool = false) {} } }
        func f(_ failure: Network.Failure) { failure.retry(soon: true) }

        """
        #expect(changes(source).isEmpty)
        // The same shapes with a protocol of the project in place of the class: the removals are made
        let kept = """
        protocol Base {}
        protocol Copyable {}
        extension Copyable { func duplicate(deep: Bool = false) -> Any { 0 } }
        final class Holder<T: Base> { func run(_ t: T) -> Any where T: Copyable { t.duplicate(deep: true) } }

        """
        #expect(changes(kept) == ["deep: true | t.duplicate()"])
    }

    /// The module of another package, with a class and a protocol of its own.
    private static let otherModule = """
    open class Base {
        public init() {}
        open func layout() -> String { "Base.layout()" }
    }
    public protocol Refreshing {}
    extension Refreshing {
        public func refresh() -> String { "Refreshing.refresh()" }
    }

    """

    /// Each call on its own line, in a constant whose name the output repeats (a call in `print(…)` is arid).
    private static let program = """
    import Other

    class Mid: Base {}
    final class Feed: Base { func layout(compact: Bool = false) -> String { "Feed.layout(compact: \\(compact))" } }
    final class Leaf: Mid { func layout(compact: Bool = false) -> String { "Leaf.layout(compact: \\(compact))" } }
    protocol Copyable {}
    extension Copyable { func layout(compact: Bool = false) -> String { "Copyable.layout(compact: \\(compact))" } }
    final class Note: Base, Copyable {}
    final class Sheet: Base {}
    extension Sheet { func layout(compact: Bool = false) -> String { "Sheet.layout(compact: \\(compact))" } }

    final class Panel { func arrange(compact: Bool = false) -> String { "Panel.arrange(compact: \\(compact))" } }
    final class Model: Refreshing { func refresh(force: Bool = false) -> String { "Model.refresh(force: \\(force))" } }
    struct Row: Refreshing { func reload(all: Bool = false) -> String { "Row.reload(all: \\(all))" } }
    protocol Pageable {}
    extension Pageable { func refresh(force: Bool = false) -> String { "Pageable.refresh(force: \\(force))" } }
    struct Pages: Refreshing, Pageable {}

    @main enum Main {
        static func main() {
            let feed = Feed().layout(compact: true); print("feed", feed)
            let leaf = Leaf().layout(compact: true); print("leaf", leaf)
            let note = Note().layout(compact: true); print("note", note)
            let sheet = Sheet().layout(compact: true); print("sheet", sheet)
            let panel = Panel().arrange(compact: true); print("panel", panel)
            let model = Model().refresh(force: true); print("model", model)
            let row = Row().reload(all: true); print("row", row)
            let pages = Pages().refresh(force: true); print("pages", pages)
        }
    }

    """

    /// Builds `Other` as a static library and links the program with it; returns what the program prints.
    private func run(_ source: String, in directory: URL, name: String) throws -> String {
        let file = directory.appendingPathComponent("\(name).swift")
        try source.write(to: file, atomically: true, encoding: .utf8)
        let executable = directory.appendingPathComponent(name).path
        let compile = try #require(runProcess("/usr/bin/xcrun", ["swiftc", "-parse-as-library", "-I", directory.path, "-L", directory.path,
                                                                 "-lOther", "-o", executable, file.path]))
        try #require(compile.status == 0, "\(name) does not compile:\n\(compile.output)")
        let run = try #require(runProcess(executable, []))
        try #require(run.status == 0, "\(name) failed:\n\(run.output)")
        return run.output
    }

    private func line(_ output: String, _ name: String) -> String? {
        output.split(separator: "\n").first { $0.hasPrefix("\(name) ") }.map { String($0.dropFirst(name.count + 1)) }
    }

    /// Compiled: each removal that the operator makes calls the project's method with its default value, and the
    /// removals that it does not make name the method of `Base`. `Model` inherits a protocol of another module, which
    /// syntax cannot tell from a class: its call is left alone too, although the shorter call would name its own method.
    @Test(.enabled(if: swiftcAvailable), .timeLimit(.minutes(5)))
    func removedArgumentsNameTheSameMethodAndTheOthersWouldNot() throws {
        try withTemporaryDirectory { directory in
            let other = directory.appendingPathComponent("Other.swift")
            try Self.otherModule.write(to: other, atomically: true, encoding: .utf8)
            let library = try #require(runProcess("/usr/bin/xcrun", [
                "swiftc", "-parse-as-library", "-module-name", "Other", "-emit-library", "-static", "-emit-module",
                "-emit-module-path", directory.appendingPathComponent("Other.swiftmodule").path,
                "-o", directory.appendingPathComponent("libOther.a").path, other.path,
            ]))
            try #require(library.status == 0, "\(library.output)")

            let original = try run(Self.program, in: directory, name: "original")
            #expect(line(original, "feed") == "Feed.layout(compact: true)")
            #expect(line(original, "panel") == "Panel.arrange(compact: true)")

            let mutants = generate(Self.program, options: options).mutants
            #expect(mutants.map(\.mutatedExpression).sorted() == ["Panel().arrange()", "Row().reload()"])
            let expected = ["Panel().arrange()": ("panel", "Panel.arrange(compact: false)"), "Row().reload()": ("row", "Row.reload(all: false)")]
            for mutant in mutants {
                let (name, value) = try #require(expected[mutant.mutatedExpression])
                let output = try run(applySingle(Self.program, mutant), in: directory, name: "mutant\(mutant.id)")
                #expect(line(output, name) == value, "\(mutant.mutatedExpression)" as Comment)
            }

            // The removals that the operator does not make, written by hand
            let notMade = ["feed": "Base.layout()", "leaf": "Base.layout()", "note": "Base.layout()", "sheet": "Base.layout()",
                           "model": "Model.refresh(force: false)", "pages": "Refreshing.refresh()"]
            for (name, value) in notMade {
                let shorter = Self.program.split(separator: "\n", omittingEmptySubsequences: false).map { text in
                    guard text.contains("let \(name) = ") else { return String(text) }
                    return text.replacingOccurrences(of: "(compact: true)", with: "()").replacingOccurrences(of: "(force: true)", with: "()")
                }.joined(separator: "\n")
                #expect(shorter != Self.program)
                let output = try run(shorter, in: directory, name: "removed-\(name)")
                #expect(line(output, name) == value, "\(name)" as Comment)
            }
        }
    }
}
