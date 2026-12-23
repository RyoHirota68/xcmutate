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
        struct Feed: Loading, Hashable { func render(compact: Bool = false) {} }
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

    @main enum Main {
        static func main() {
            let feed = Feed().layout(compact: true); print("feed", feed)
            let leaf = Leaf().layout(compact: true); print("leaf", leaf)
            let note = Note().layout(compact: true); print("note", note)
            let sheet = Sheet().layout(compact: true); print("sheet", sheet)
            let panel = Panel().arrange(compact: true); print("panel", panel)
            let model = Model().refresh(force: true); print("model", model)
            let row = Row().reload(all: true); print("row", row)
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
                           "model": "Model.refresh(force: false)"]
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
