@testable import MutatorCore
import Testing

@Suite("Operator: argument-removal")
struct ArgumentRemovalTests {
    private let options = GeneratorOptions(operators: [.argumentRemoval])

    private func changes(_ source: String, options: GeneratorOptions? = nil) -> [String] {
        generate(source, options: options ?? self.options).mutants.map { "\($0.original) | \($0.mutatedExpression)" }
    }

    @Test func removesArgumentsWhoseParametersHaveDefaults() {
        let source = """
        struct Request { init(url: String, timeout: Int = 30, retries: Int = 0) {} }
        enum Event { case tap(count: Int = 1) }
        func make(_ name: String, size: Int = 3) -> Int { size }
        func f() {
            _ = Request(url: "a", timeout: 5, retries: 2)
            _ = Request.init(url: "b", timeout: 1)
            _ = Event.tap(count: 2)
            let e: Event = .tap(count: 3)
            _ = e
            _ = make("x", size: 4)
        }

        """
        #expect(changes(source) == [
            "timeout: 5 | Request(url: \"a\", retries: 2)", "retries: 2 | Request(url: \"a\", timeout: 5)",
            "timeout: 1 | Request.init(url: \"b\")",
            "count: 2 | Event.tap()",
            "size: 4 | make(\"x\")",
        ])
        expectValidInstrumentation(process(source, options: options))
    }

    @Test func leavesArgumentsWithoutAKnownDefaultAlone() {
        let source = """
        struct Store { func save(at path: String, data: [UInt8]? = nil) {} }
        struct Disk { func save(at path: String, data: [UInt8]?) {} }
        func make(size: Int = 3, flag: Bool = false) -> Int { size }
        final class View { init(frame: Int = 0) {} }
        final class Button: View {
            init(title: String) { super.init(frame: 1) }
            func load(id: Int, force: Bool = false) { super.load(id: id, force: force) }
            convenience init() { self.init(title: "") }
        }
        func f(_ disk: Disk) {
            disk.save(at: "p", data: nil)  // another declaration of `save(at:data:)` has no default
            _ = make(size: 3)  // the default itself
            _ = make(flag: false)
            _ = String(repeating: "a", count: 2)  // not declared in the project
        }

        """
        #expect(changes(source).isEmpty)
    }

    @Test func leavesAridCallsAndArgumentsAlone() {
        let source = """
        func log(_ text: String, level: Int = 0) {}
        func show(_ view: Int, animated: Bool = true) {}
        func f() {
            log("a", level: 2)
            show(1, animated: false)
        }

        """
        var options = options
        options.aridCallNames.insert("log")
        #expect(changes(source, options: options).isEmpty)
    }

    @Test func declarationsOfOtherFilesCount() {
        // In a run, `ProjectDeclarations.scan` reads the parameter lists of the whole project
        let declarations = ProjectDeclarations.scan(sources: ["struct Request { init(url: String, timeout: Int = 30) {} }\n"], parameterLists: true)
        var options = options
        declarations.apply(to: &options)
        #expect(changes("func f() { _ = Request(url: \"a\", timeout: 5) }\n", options: options) == ["timeout: 5 | Request(url: \"a\")"])
        #expect(changes("func f() { _ = Request(url: \"a\", timeout: 5) }\n").isEmpty)
        #expect(ProjectDeclarations.scan(sources: ["func g(a: Int = 1) {}\n"]).parameterLists.isEmpty)
    }

    @Test func aDeclarationWithoutADefaultInAnotherFileCounts() {
        // A protocol requirement in a file without any `=`
        let declarations = ProjectDeclarations.scan(sources: ["protocol Storage { func save(at path: String, data: [UInt8]?) }\n"], parameterLists: true)
        var options = options
        declarations.apply(to: &options)
        let source = """
        struct Cache { func save(at path: String, data: [UInt8]? = nil) {} }
        func f(_ storage: Cache) { storage.save(at: "p", data: [1]) }

        """
        #expect(changes(source, options: options).isEmpty)
        #expect(changes(source) == ["data: [1] | storage.save(at: \"p\")"])
    }

    @Test func theCallCannotComeToNameAnotherDeclaration() {
        let source = """
        func f(a: Int, b: Int = 0) {}
        func f(a: Int, c: Int = 0) {}
        func g() { f(a: 1, b: 2) }

        """
        #expect(changes(source).isEmpty)
    }

    @Test func leavesDefaultsThatTheCompilerFillsInAlone() {
        let source = """
        func fail(_ message: String, file: StaticString = #file, line: UInt = #line) {}
        func decode<T>(_ text: String, as type: T.Type = T.self) -> T? { nil }
        func f(file: StaticString, line: UInt) {
            fail("m", file: file, line: line)
            let n: Int? = decode("1", as: Int.self)
            _ = n
        }

        """
        #expect(changes(source).isEmpty)
    }

    @Test func knowsMemberwiseInitializersAndLeavesDotInitAlone() {
        let source = """
        struct Point { var x: Int; var y: Int = 0; let z: Int = 1 }
        struct Size { init(x: Int, y: Int = 0) {} }
        func f() {
            let p: Point = .init(x: 1, y: 2)
            let q = Point(x: 1, y: 2)
            let s: Size = .init(x: 1, y: 2)
            _ = (p, q, s)
        }

        """
        #expect(changes(source) == ["y: 2 | Point(x: 1)"])
    }

    @Test func extensionsOfGenericAndSugaredTypesAndBackticks() {
        let source = """
        struct Foo<T> { init(x: Int, y: Int = 0) {} }
        extension Foo<Int> { init(x: Int, y: Int) {} }
        func load(`for` key: String, fallback: Int) {}
        func load(for key: String, fallback: Int = 0) {}
        func f() {
            _ = Foo(x: 1, y: 2)
            load(for: "k", fallback: 1)
        }

        """
        #expect(changes(source).isEmpty)
    }

    @Test func theDeclarationMustTakeTheCallAsItIs() {
        // `Sub(name:retries:)` names the initializer that `Sub` inherits, which is listed under `Base` only
        let source = """
        class Base { init(name: String, retries: Int) {} }
        class Sub: Base {
            convenience init(name: String, retries: Int = 3, verbose: Bool) { self.init(name: name, retries: retries) }
        }
        func f() { _ = Sub(name: "a", retries: 2) }

        """
        #expect(changes(source).isEmpty)
    }

    @Test func overloadsThatDifferOnlyInTypeAreLeftAlone() {
        let source = """
        struct Settings {
            func set(_ key: String, value: Int = 0) {}
            func set(_ key: String, value: String = "") {}
        }
        func f(_ settings: Settings) { settings.set("k", value: 2) }

        """
        #expect(changes(source).isEmpty)
    }

    @Test func parametersOfAGenericTypeAreLeftAlone() {
        let source = """
        func value<T>(for key: String, default fallback: T? = nil) -> T? { nil }
        struct Box<Item> { var item: Item? = nil; var items = [Item](); var count = 0 }
        extension Array { func padded(to size: Int, with filler: Element? = nil) -> [Element] { self } }
        func f() {
            let n = value(for: "a", default: 3)
            let b = Box(item: 1, items: [1], count: 2)
            _ = [1].padded(to: 2, with: 0)
            _ = (n, b)
        }

        """
        #expect(changes(source) == ["count: 2 | Box(item: 1, items: [1])"])
    }

    @Test func positionsAndRepeatedLabelsAreKept() {
        let source = """
        func f(_ a: Int = 0, b: Int = 0, _ c: Int = 0) {}
        func g(x a: Int = 0, x b: Int) {}
        func load(cache: (() -> Void)? = nil, completion: (() -> Void)? = nil) {}
        func h() {
            f(b: 2, 3)
            g(x: 1, x: 2)
            load(cache: {}) { }
        }

        """
        #expect(changes(source).isEmpty)
    }

    @Test func trailingCommasAndImplicitMemberChains() {
        let source = """
        struct Style {
            static func preset(size: Int, bold: Bool = false) -> Style { Style() }
            func withColor(_ color: Int) -> Style { self }
        }
        func f(timeout: Int = 30) {}
        func g(a: Int = 0, b: Int = 0) {}
        func h() {
            f(timeout: 5,)
            g(a: 1, b: 2,)
            let s: Style = .preset(size: 2, bold: true).withColor(1)
            let t: Style = .preset(size: 2, bold: true)
            _ = (s, t)
        }

        """
        // Implicit members (`s`, `t`) are left alone
        #expect(changes(source) == ["timeout: 5 | f()", "a: 1 | g(b: 2,)", "b: 2 | g(a: 1)"])
        expectValidInstrumentation(process(source, options: options))
    }

    @Test func typesThatMayInheritAnInitializerAreLeftAlone() {
        let source = """
        class Base { init(name: String) {} }
        class Sub: Base { convenience init(name: String, retries: Int = 3) { self.init(name: name) } }
        protocol Named {}
        extension Named { init(name: String) { fatalError() } }
        struct Tag: Named { init(name: String, size: Int = 1) {} }
        struct Plain: Equatable { init(name: String, size: Int = 1) {} }
        func f() {
            _ = Sub(name: "a", retries: 2)
            _ = Tag(name: "a", size: 2)
            _ = Plain(name: "a", size: 2)
            let c: [Int] = .palette(count: 3, dark: true)[0]
            _ = c
        }
        extension Array where Element == [Int] { static func palette(count: Int, dark: Bool = false) -> [[Int]] { [] } }

        """
        #expect(changes(source) == ["size: 2 | Plain(name: \"a\")"])
    }

    @Test func moreShapesOfDeclarations() {
        let source = """
        struct Box<Content> { var id: Int }
        extension Box { init(id: Int, value: Content? = nil) { self.id = id } }
        struct Item { var name: String; var count = 1; var note: String? }
        struct Wrapped { @Clamped var level: Int = 0; var size = 1 }
        protocol Q {}
        extension Q { init(name: String) { fatalError() } }
        protocol P: Q {}
        struct S: P { var name: String; var verbose = false }
        struct T: Codable & Sendable { var name: String; var verbose = false }
        func `default`(size: Int = 3) {}
        func f(_ item: Int) {
            _ = Box(id: 1, value: item)
            _ = Item(name: "a", count: 5)
            _ = Wrapped(level: 1, size: 2)
            _ = S(name: "a", verbose: true)
            _ = T(name: "a", verbose: true)
            `default`(size: 4)
        }

        """
        #expect(changes(source) == ["count: 5 | Item(name: \"a\")", "size: 4 | `default`()"])
    }

    @Test func synthesizedInitializersAndTestDeclarations() {
        let source = """
        enum Level: Int { case low, high; init(rawValue: Int, clamped: Bool = true) { self = .low } }
        final class Counter { var a = 0 }
        extension Counter { convenience init(a: Int = 5) { self.init() } }
        struct Note { var name: String; var text: Optional<String> }
        @Observable struct Config { var retries = 3; var verbose = false }
        struct Flags {
            var a = 1
            #if DEBUG
            var b = 2
            #endif
        }
        func builder(size: Int, verbose: Bool = false) {}
        func send(_ a: String, _ b: String, urgent: Bool = false) {}
        func log(_ items: String..., level: Int = 0) {}
        func f(_ type: Counter.Type) {
            _ = Level(rawValue: 5, clamped: false)
            _ = Counter(a: 7)
            _ = Note(name: "a", text: "b")
            _ = Config(retries: 1, verbose: true)
            _ = Flags(a: 2)
            let builder = type
            _ = builder.init(size: 2, verbose: true)
            send("m", urgent: true)
            log("a", "b", level: 2)
        }

        """
        #expect(changes(source) == ["level: 2 | log(\"a\", \"b\")"])
        // A declaration in a file of tests only keeps an argument from being removed
        let tests = ProjectDeclarations.scan(sources: ["final class FakeFiles { func create(at path: String, recursive: Bool = false) {} }\n"],
                                             parameterLists: true, testSources: [0])
        var options = options
        tests.apply(to: &options)
        #expect(changes("func f(_ files: Files) { files.create(at: \"p\", recursive: true) }\n", options: options).isEmpty)
        // A stub on the test side with the name of a type of another module
        let stub = ProjectDeclarations.scan(sources: ["final class Session {}\n"], parameterLists: true, testSources: [0])
        var withStub = self.options
        stub.apply(to: &withStub)
        let fetch = "extension Session { func fetch(path: String, cache: Bool = true) {} }\nfunc f(_ s: Session) { s.fetch(path: \"p\", cache: false) }\n"
        #expect(changes(fetch, options: withStub).isEmpty)
    }

    @Test func typeAliases() {
        let source = """
        protocol Drawable {}
        protocol Sizable {}
        extension Drawable { init(name: String) { fatalError() } }
        typealias Shape = Drawable & Sizable
        struct Tag: Shape { init(name: String, size: Int = 1) {} }
        struct Request { init(url: String, timeout: Int = 30) {} }
        typealias Req = Request
        extension Req { init(url: String) {} }
        func f() {
            _ = Tag(name: "a", size: 2)
            _ = Request(url: "u", timeout: 5)
            _ = Req(url: "u", timeout: 5)
        }

        """
        #expect(changes(source).isEmpty)
    }

    @Test func typesWithInitializersThatTheToolCannotList() {
        let source = """
        @MainActor struct Theme { var size = 1 }
        extension Theme { init(scale: Int = 2) { self.init(); size *= scale } }
        actor Cache { var limit = 0 }
        extension Cache { init(limit: Int = 10, name: String) { self.init() } }
        struct Panel { @Clamped var level: Int = 0 }
        extension Panel { init(level: Int = 1, title: String) { self.init() } }
        func f() async {
            _ = Theme(scale: 3)
            _ = Cache(limit: 5, name: "a")
            _ = Panel(level: 2, title: "t")
        }

        """
        #expect(changes(source).isEmpty)
    }

    @Test func aDeclarationOfTheFileBeingMutatedCountsOnceAsCode() {
        // The project scan took the file as test side; the generator lists it again as the file being mutated
        let file = "func make(id: Int, flag: Bool = false) {}\nfunc f() { make(id: 1, flag: true) }\n"
        let tests = ProjectDeclarations.scan(sources: [file], parameterLists: true, testSources: [0])
        var options = options
        tests.apply(to: &options)
        #expect(changes(file, options: options) == ["flag: true | make(id: 1)"])
    }

    @Test func scopesOfAliasesOtherModulesAndMacrosWithInitializers() {
        let source = """
        struct Calendar { typealias Value = Deadline }
        struct Deadline { var date: Int; var strict: Bool = false }
        struct Plan { init(date: Int, strict: Bool = false) {} }
        extension Decodable { init(data: [UInt8]) throws { fatalError() } }
        struct Settings: Codable { var data: [UInt8]; var verbose: Bool = false }
        @MemberwiseInit struct Config { var retries: Int; init(retries: Int, label: String = "") { self.retries = retries } }
        func f() throws {
            _ = Plan(date: 1, strict: true)
            _ = Settings(data: [], verbose: true)
            _ = Config(retries: 1, label: "x")
        }

        """
        #expect(changes(source) == ["strict: true | Plan(date: 1)"])
    }

    @Test func extensionsOfOtherModulesAndGenericAliases() {
        let source = """
        extension Double { init(whole: Int, scale: Int = 1) { self = 0 } }
        extension Array { func chunk(size: Int, pad: Bool = false) -> [Self] { [] } }
        struct Box<T> { typealias Payload = T; init(id: Int, payload: Payload? = nil) {} }
        struct Holder<T> { typealias Item = [T] }
        extension Holder { func put(_ index: Int, item: Item? = nil) {} }
        func f(_ h: Holder<Int>) {
            _ = Double(whole: 1, scale: 2)
            _ = [1].chunk(size: 2, pad: true)
            _ = Box(id: 1, payload: "x")
            h.put(1, item: [2])
        }

        """
        #expect(changes(source).isEmpty)
    }

    @Test func callsInAChainFromAnImplicitMember() {
        let source = """
        struct Style {
            static var primary: Style { Style() }
            static func preset(size: Int) -> Style { Style() }
            func sized(_ s: Int, bold: Bool = false) -> Style { self }
            func padded(by p: Int, edges: Int = 0) -> Style { self }
        }
        func use(_ s: Style) {}
        func f(_ s: Style) {
            use(.primary.sized(2, bold: true))
            use(.preset(size: 2).padded(by: 4, edges: 1))
            use(s.sized(2, bold: true))
        }

        """
        #expect(changes(source) == ["bold: true | s.sized(2)"])
    }

    @Test func isOffByDefaultAndHasAName() {
        #expect(MutationOperator.disabledByDefault.contains(.argumentRemoval))
        #expect(MutationOperator(rawValue: "argument-removal") == .argumentRemoval)
        #expect(generate("func g(a: Int = 1) {}\nfunc f() { g(a: 2) }\n", options: GeneratorOptions()).mutants.allSatisfy { $0.operator != .argumentRemoval })
    }
}
