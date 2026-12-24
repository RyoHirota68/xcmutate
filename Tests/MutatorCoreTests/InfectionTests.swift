import Foundation
import SwiftParser
import SwiftSyntax
@testable import MutatorCore
@testable import MutatorRunner
import Testing

/// Infection: a run without mutants compares the mutated value with the original one where that cannot change the program.
@Suite(.serialized) struct InfectionTests {
    static let allOperators = GeneratorOptions(operators: Set(MutationOperator.allCases))

    func mutants(_ source: String) -> [Mutant] {
        process(source, options: Self.allOperators).mutants
    }

    func mode(_ source: String, _ op: MutationOperator, original: String? = nil) throws -> InfectionObservation.Mode? {
        let mutant = try #require(mutants(source).first { $0.operator == op && (original == nil || $0.original == original) })
        return InfectionObservation.mode(for: mutant)
    }

    @Test func onlyExpressionsWithoutEffectsAreCompared() throws {
        #expect(try mode("func f(_ a: Int, _ b: Int) -> Bool { a < b }\n", .boundary) == .compared)
        #expect(try mode("struct S { var n = 0; var limit = 3; func f() -> Bool { self.n >= limit } }\n", .boundary) == .compared)
        #expect(try mode("func f(_ a: Int?) -> Bool { a?.signum() == nil || a! > 2 }\n", .boundary) == nil)
        #expect(try mode("func f(_ a: [Int]) -> Bool { a[0] > 2 }\n", .boundary) == nil)
        #expect(try mode("func g() -> Int { 1 }\nfunc f() -> Bool { g() > 2 }\n", .boundary) == nil)
        #expect(try mode("func f(_ a: Int, _ b: Int) -> Bool { a + 1 > b }\n", .boundary) == nil)
        #expect(try mode("func f(_ a: Int, _ b: Int) -> Int { min(a, b) }\n", .minMax) == .compared)
        // `&&` -> `||` and the removal of a left operand evaluate what the original may skip (`label.isHidden` with
        // `label: UILabel!` that is nil); a constant or the left operand that is kept do not
        let guarded = "func f(_ a: Int?, _ b: Bool) -> Bool { a != nil && b }\n"
        #expect(try mode(guarded, .logicalConnector) == nil)
        let removals = mutants(guarded).filter { $0.operator == .operandRemoval }
        #expect(!removals.isEmpty)
        for removal in removals {
            let left = removal.mutatedExpression == "a != nil"
            let constant = ["true", "false"].contains(removal.mutatedExpression)
            #expect(InfectionObservation.mode(for: removal) == (left || constant ? .compared : nil), "\(removal.mutatedExpression)")
        }
        // The value always changes: no comparison needed
        #expect(try mode("func f(_ a: Int, _ b: Int) -> Bool { a == b }\n", .equalityFlip) == .always)
        #expect(try mode("func f(_ a: Bool) -> Bool { !a }\n", .negationRemoval) == .always)
        // An operation that the original does not perform may trap
        #expect(try mode("func f(_ a: Int, _ b: Int) -> Int { a + b }\n", .arithmetic) == nil)
        // A removed `~` before a literal of a type with its own `~` leaves a constant, and still nothing is compared
        #expect(try mode("prefix func ~ (s: String) -> Int { s.count }\nfunc f() -> Int { ~\"abc\" }\n", .bitwise) == nil)
        // In an initializer, `self` may not be captured yet
        #expect(try mode("struct S { var a: Int; var b: Int; init(a: Int) { self.a = a; if a > 2 { b = 1 } else { b = 0 } } }\n", .boundary) == nil)
        // `try` and `await` cannot move into an argument of the comparing call
        #expect(InfectionObservation.containsSuspension("try g() && b"))
        #expect(InfectionObservation.containsSuspension("await g()"))
        #expect(!InfectionObservation.containsSuspension("a && b"))
        // A kept operand is the left one by syntax, not by text: `isValid` is no prefix of `isValidating && isValid`
        #expect(InfectionObservation.leftOperand(of: "isValidating && isValid") == "isValidating")
        #expect(InfectionObservation.leftOperand(of: "a && b || c") == nil)
        #expect(InfectionObservation.isConstant("true") && InfectionObservation.isConstant("-1") && InfectionObservation.isConstant("nil"))
        #expect(!InfectionObservation.isConstant("a") && !InfectionObservation.isConstant("\"\\(a)\""))
        // The kept left operand is read after the right one ran: not when the right one may change it
        let effect = "final class C { var loaded = false; func load() -> Bool { loaded = true; return true }; func f() -> Bool { !loaded && load() } }\n"
        #expect(mutants(effect).filter { $0.operator == .operandRemoval }.allSatisfy { InfectionObservation.mode(for: $0) != .compared || InfectionObservation.isConstant($0.mutatedExpression) })
        // collection-method: another property is read without effects; a removed call leaves an original with a call
        let methods = process("func f(_ xs: [Int]) -> (Int?, ArraySlice<Int>) { (xs.first, xs.dropFirst()) }\n", options: GeneratorOptions(operators: [.collectionMethod])).mutants
        let swap = try #require(methods.first { $0.originalExpression == "xs.first" })
        #expect(InfectionObservation.mode(for: swap) == .compared)
        #expect(methods.filter { $0.originalExpression.contains("dropFirst") }.allSatisfy { InfectionObservation.mode(for: $0) == nil })
        // Interpolation and closures run code
        #expect(!InfectionObservation.isInert("\"\\(a)\" == b"))
        #expect(!InfectionObservation.isInert("{ a }() == b"))
        #expect(InfectionObservation.isInert("(a?.b == nil) || !c && Swift.max(d, -1) >= 2"))
    }

    @Test func theOriginalSideComparesOnlyTheObservedMutants() throws {
        let source = "func f(_ a: Int, _ b: Int) -> Bool { a < b }\n"
        let ms = mutants(source)
        let boundary = try #require(ms.first { $0.operator == .boundary })
        let (text, branches) = Instrumenter.instrumentWithBranches(source: source, mutants: ms, observing: [boundary.id])
        #expect(text.contains("(__xcmutate.isOn(\(boundary.id)) ? (a <= b) : __xcmutate.observe(a < b, \(boundary.id), a <= b))"))
        let verification = InstrumentationVerifier.verify(original: source, instrumented: text, mutants: ms)
        #expect(verification.isValid, "\(verification.problems)")
        // The branches still point at the mutated versions inside the switch, not at the copy for the comparison
        let bytes = Array(text.utf8)
        for m in ms {
            let range = try #require(branches[m.id])
            #expect(String(decoding: bytes[range.start..<range.end], as: UTF8.self) == m.mutatedExpression)
            #expect(text.utf8.count > range.end)
        }
        let plain = Instrumenter.instrument(source: source, mutants: ms)
        #expect(!plain.contains("observe(("))
    }

    @Test func aFileThatTheComparisonsNestTooDeeplyIsEmbeddedWithoutThem() {
        // The parser has a limit on nesting (lower in debug builds); every expression that embeds without the
        // comparisons also embeds with them, without them if need be
        var expression = "flag"
        for depth in 1...14 {
            expression = "(n > \(depth) && \(expression))"
            let source = "func f(_ n: Int, _ flag: Bool) -> Bool { \(expression) }\n"
            let plain = FileProcessor(options: Self.allOperators).process(source: source, file: "F.swift", firstID: 0)
            guard plain.verification.isValid else { break }
            let observed = FileProcessor(options: Self.allOperators, observeInfection: true).process(source: source, file: "F.swift", firstID: 0)
            #expect(observed.verification.isValid, "depth \(depth)")
        }
    }

    @Test func theRecordSaysWhichComparisonsFinished() {
        let record = InfectionRecord.parse("E 1\nS 1\nE 2\nI 2\nE 3\nE 4\nS 4\nI 4\nE 5\nS 5\nU 5\nE 6\nU 6\nnoise\n")
        #expect(record.observed == [1, 2, 4])
        #expect(record.infected == [2, 4])
    }

    #if canImport(Darwin)
    /// On Apple platforms the helper looks its C functions up in libSystem: a function of the same name that the program
    /// exports, here a `write` that writes nothing, is not taken (`dlsym` with RTLD_DEFAULT would find it first).
    @Test(.enabled(if: swiftcAvailable), .timeLimit(.minutes(5)))
    func theHelperCallsLibSystemsFunctionsAndNotTheAppsOwn() throws {
        let program = """
        @_cdecl("write") public func appWrite(_ fd: Int32, _ bytes: UnsafeRawPointer, _ count: Int) -> Int { count }
        func more(_ a: Int, _ b: Int) -> Bool { a > b }
        print(more(2, 2))

        """
        try withTemporaryDirectory { directory in
            let result = FileProcessor(options: Self.allOperators, observeInfection: true).process(source: program, file: "main.swift", firstID: 0)
            let build = try compileSwift(result.instrumented, in: directory, name: "exportsWrite")
            try #require(build.status == 0, "\(build.output)")
            let record = directory.appendingPathComponent("infection").path
            FileManager.default.createFile(atPath: record, contents: nil)
            _ = try #require(runProcess(build.executable, [], environment: [Instrumenter.infectionEnvironmentVariable: record]))
            let boundary = try #require(result.mutants.first { $0.operator == .boundary }).id
            // `>` → `>=` with two equal values: compared, and different
            #expect(InfectionRecord.parse(try String(contentsOfFile: record, encoding: .utf8)).infected.contains(boundary))
        }
    }
    #endif

    @Test(.enabled(if: swiftcAvailable), .timeLimit(.minutes(5)))
    func aProgramRecordsInfectionWithoutChangingWhatItDoes() throws {
        let program = """
        struct Box: Equatable { var size: Int }
        final class Shelf {
            var limit = 3
            var strict = false
            func fits(_ box: Box) -> Bool { box.size <= limit && !strict }
            func biggest(_ a: Int, _ b: Int) -> Int { max(a, b) }
            func floor(_ x: Double) -> Double { max(0.0, x) }
            func label(_ box: Box) -> Box { box.size > 9 ? Box(size: 9) : box }
        }
        let shelf = Shelf()
        print(shelf.fits(Box(size: 2)), shelf.fits(Box(size: 3)), shelf.biggest(4, 4), shelf.label(Box(size: 1)).size, shelf.floor(-0.0).sign == .minus)

        """
        try withTemporaryDirectory { directory in
            let result = FileProcessor(options: Self.allOperators, observeInfection: true).process(source: program, file: "main.swift", firstID: 0)
            #expect(result.verification.isValid, "\(result.verification.problems)")
            let build = try compileSwift(result.instrumented, in: directory, name: "observed")
            try #require(build.status == 0, "\(build.output)")
            let record = directory.appendingPathComponent("infection").path
            // The run creates the record; the helper only appends to it
            FileManager.default.createFile(atPath: record, contents: nil)
            let plain = try #require(runProcess(build.executable, [], environment: [:])).output
            let observed = try #require(runProcess(build.executable, [], environment: [Instrumenter.infectionEnvironmentVariable: record])).output
            #expect(plain == "true true 4 1 true\n")
            #expect(observed == plain)
            let infection = InfectionRecord.parse(try String(contentsOfFile: record, encoding: .utf8))
            func id(_ op: MutationOperator, _ original: String) throws -> Int {
                try #require(result.mutants.first { $0.operator == op && $0.original == original }).id
            }
            // `<=` → `<`: size 3 against limit 3 gives another value
            #expect(infection.infected.contains(try id(.boundary, "<=")))
            // `max` → `min` with two equal values: the same value every time
            let minMax = try #require(result.mutants.first { $0.operator == .minMax && $0.originalExpression == "max(a, b)" }).id
            #expect(infection.observed.contains(minMax) && !infection.infected.contains(minMax))
            // `max(0.0, -0.0)` -> `min(…)`: equal by `==`, but -0.0 and 0.0 differ, and the record says so
            let signed = try #require(result.mutants.first { $0.operator == .minMax && $0.originalExpression == "max(0.0, x)" }).id
            #expect(infection.infected.contains(signed))
            // `>` → `>=` at 9: never reached with 9
            let boundary = try id(.boundary, ">")
            #expect(infection.observed.contains(boundary) && !infection.infected.contains(boundary))
        }
    }

    /// A program whose returned values cannot be copied (issue #171): `observe` takes a copyable value.
    static let noncopyableProgram = """
    enum Action: ~Copyable {
        case wait
        case resume(Int)
        case finish
        var name: String {
            switch self {
            case .wait: return "wait"
            case .resume(let n): return "resume \\(n)"
            case .finish: return "finish"
            }
        }
    }
    struct Machine: ~Copyable {
        var count = 0
        var done = false
        func next() -> Action {
            if done { return .finish }
            if count > 2 { return .resume(count) }
            return .wait
        }
        func maybe() -> Action? {
            if count > 5 { return .finish }
            return .none
        }
        var current: Action { done ? .finish : .wait }
        var settled: Bool { done || count >= 9 }
        func again() -> Self? {
            if done { return nil }
            return Machine(count: count + 1)
        }
    }
    struct Slot<Value: ~Copyable>: ~Copyable {
        var value: Value
        var empty: Bool
        func pick(_ other: borrowing Value) -> Bool { empty }
    }
    func find<T: ~Copyable>(_ flag: Bool, _ make: () -> T) -> T? {
        if flag { return make() }
        return nil
    }
    func count(_ n: Int) -> Int { n > 3 ? 3 : n }
    let machine = Machine(count: 3)
    print(machine.next().name, machine.maybe()?.name ?? "none", machine.current.name, machine.settled, count(4), machine.again()?.count ?? 0, find(true, { Action.wait })?.name ?? "none")

    """

    @Test func valuesOfTypesThatCannotBeCopiedAreNotCompared() throws {
        let source = Self.noncopyableProgram
        let ms = mutants(source)
        let observed = InfectionObservation.observable(ms, source: source)
        let byOriginal = { (text: String) in ms.filter { $0.originalExpression == text && InfectionObservation.mode(for: $0) == .compared } }
        // Returned values of a type declared `~Copyable` in the file (also as `Self` in it), or of a generic parameter
        // declared so
        for text in [".finish", ".wait", ".none", "Machine(count: count + 1)", "make()"] {
            let found = byOriginal(text)
            #expect(!found.isEmpty, "\(text)")
            #expect(found.allSatisfy { !observed.contains($0.id) }, "\(text)")
        }
        // Copyable values in the same file are still compared
        for text in ["count > 2", "count >= 9", "n > 3 ? 3 : n", "\"wait\""] {
            let found = byOriginal(text)
            #expect(!found.isEmpty, "\(text)")
            #expect(found.allSatisfy { observed.contains($0.id) }, "\(text)")
        }
        // Without `~Copyable` in the file, the same mutants as before
        let plain = "enum Action { case wait, finish }\nfunc next(_ done: Bool) -> Action { if done { return .finish }; return .wait }\n"
        let plainMutants = mutants(plain)
        #expect(InfectionObservation.observable(plainMutants, source: plain) == InfectionObservation.observable(plainMutants))
        #expect(!InfectionObservation.observable(plainMutants).isEmpty)
    }

    /// Names as Swift looks them up: a copyable type that shares its name, or is nested in a noncopyable one, keeps
    /// the comparison; `if` and `switch` expressions and type aliases are followed.
    static let scopedProgram = """
    enum Action: ~Copyable {
        case wait
        case finish
    }
    typealias Handle = Action
    struct Machine: ~Copyable {
        typealias Flag = Bool
        var c = 0
        var done = false
        var ready: Machine.Flag { c > 2 }
        struct Snapshot {
            var n = 0
            func next() -> Self? {
                if n > 3 { return nil }
                return Snapshot(n: n + 1)
            }
        }
        var current: Action {
            if done { .finish } else { .wait }
        }
        var state: Action {
            switch c {
            case 0: .wait
            default: .finish
            }
        }
        func open() -> Handle? {
            if done { return .none }
            return Handle.wait
        }
    }
    enum Store {
        struct Value: ~Copyable {}
    }
    struct Cache<Value> {
        var v: Value?
        func get() -> Value? { return v }
    }
    enum Outer {
        struct Token: ~Copyable {}
    }
    struct Token {
        var id = 0
        func copy() -> Token? { return self }
    }
    struct Box<T: ~Copyable>: ~Copyable {
        var flag = true
        func inner<U>(_ value: U?) -> U? { return value }
        func check() -> Bool { inner(1) != nil }
    }
    let machine = Machine(c: 3)
    print(machine.ready, machine.current.name, machine.state.name, machine.open()?.name ?? "none", Machine.Snapshot().next()?.n ?? 0, Cache(v: 2).get() ?? 0, Token().copy()?.id ?? 1, Box<Action>().check())
    extension Action {
        var name: String {
            switch self {
            case .wait: return "wait"
            case .finish: return "finish"
            }
        }
    }

    """

    @Test func namesFollowSwiftNameLookup() throws {
        let source = Self.scopedProgram
        let ms = mutants(source)
        let observed = InfectionObservation.observable(ms, source: source)
        let compared = ms.filter { InfectionObservation.mode(for: $0) == .compared }
        func ids(_ text: String) -> [Int] { compared.filter { $0.originalExpression == text }.map(\.id) }
        for text in ["c > 2", "Snapshot(n: n + 1)", "v", "value"] {
            #expect(!ids(text).isEmpty, "\(text)")
            #expect(ids(text).allSatisfy(observed.contains), "\(text)")
        }
        for text in ["Handle.wait"] {
            #expect(!ids(text).isEmpty, "\(text)")
            #expect(ids(text).allSatisfy { !observed.contains($0) }, "\(text)")
        }
        // No operator replaces a branch of an `if` or `switch` expression yet; its value is still the getter's
        let tree = Parser.parse(source: source)
        let declared = NoncopyableValues.DeclaredTypes(viewMode: .sourceAccurate)
        declared.walk(tree)
        func mayBeNoncopyable(_ text: String, after marker: String) throws -> Bool {
            let bytes = Array(source.utf8)
            let from = try #require(source.range(of: marker)).upperBound
            let start = source.utf8.distance(from: source.startIndex, to: try #require(source.range(of: text, range: from..<source.endIndex)).lowerBound)
            let range = ByteRange(start: start, end: start + text.utf8.count)
            #expect(bytes.count >= range.end)
            let finder = NoncopyableValues.ExpressionFinder(regions: [range])
            finder.walk(tree)
            let expression = try #require(finder.expressions[range], "\(text)")
            let type = try #require(NoncopyableValues.returnType(of: expression), "\(text)")
            return declared.mayBeNoncopyable(type, at: Syntax(expression))
        }
        #expect(try mayBeNoncopyable(".finish", after: "var current"))
        #expect(try mayBeNoncopyable(".wait", after: "var current"))
        #expect(try mayBeNoncopyable(".wait", after: "case 0:"))
        #expect(try mayBeNoncopyable(".finish", after: "default:"))
        #expect(try !mayBeNoncopyable("c > 2", after: "var ready"))
    }

    @Test func lookUpFollowsScopesConditionsAndWrappers() {
        let source = """
        enum Action: ~Copyable { case wait, finish }
        typealias Handle = Action
        enum State { case idle }
        struct Parser {
            var flag = true
            func a() { struct State: ~Copyable {}; _ = State() }
            func state() -> State? { if flag { return nil }; return State.idle }
        }
        struct Ring<Element: ~Copyable>: ~Copyable {
            struct Indices {
                typealias Element = Int
                var i = 0
                func next() -> Element? { if i > 3 { return nil }; return i }
            }
        }
        struct Box<T: ~Copyable>: ~Copyable { var t: T }
        extension Box: Copyable where T: Copyable {}
        func makeBox(_ flag: Bool) -> Box<Int>? { if flag { return nil }; return Box(t: 1) }
        func kind(_ flag: Bool) -> Action.Type? { if flag { return nil }; return Action.self }
        struct Slot<T: ~Copyable>: ~Copyable {
            var v: T?
            func peek() -> T? where T: Copyable { return v }
        }
        enum T: ~Copyable {}
        typealias Pair<T> = (T, Int)
        func make(_ ok: Bool) -> Pair<Int>? { if ok { return nil }; return (1, 2) }
        protocol Store {
            associatedtype Value: ~Copyable
            var cached: Value? { get }
            var cachedAll: Value? { get }
        }
        extension Store {
            func peek() -> Self.Value? { return cached }
        }
        extension Store where Value: ~Copyable {
            func peekAll() -> Self.Value? { return cachedAll }
        }
        extension Box {
            func rebox(_ f: Bool) -> Self? { if f { return nil }; return Box(t: t) }
        }
        struct Ref<P: ~Copyable> { var p: UnsafeMutablePointer<P> }
        extension Ref where P: ~Copyable {
            func again(_ f: Bool) -> Self? { if f { return nil }; return Ref(p: p) }
        }
        struct Ring2<Element: ~Copyable>: ~Copyable {
            typealias Value = Element
            var first: Value?
        }
        extension Ring2 {
            func peek(_ f: Bool) -> Value? { if f { return nil }; return first }
        }
        struct FD: ~Copyable {
            static func make(_ p: String) async throws -> FD? { nil }
        }
        func open(_ p: String) async throws -> FD? { if p.isEmpty { return nil }; return try await FD.make(p) }
        extension Handle {
            func again(_ flag: Bool) -> Self? { if flag { return nil }; return Handle.finish }
        }

        """
        let ms = mutants(source)
        let observed = InfectionObservation.observable(ms, source: source)
        let compared = ms.filter { InfectionObservation.mode(for: $0) == .compared }
        func ids(_ text: String) -> [Int] { compared.filter { $0.originalExpression == text }.map(\.id) }
        // Copyable: a local type hides nothing outside its body, an inner alias hides an outer generic parameter,
        // `Box<Int>` is `Copyable`, a metatype is, `where T: Copyable` undoes `~Copyable`, an alias's own parameter
        // hides a type of the file, and in an extension the generic parameters and associated types are `Copyable`
        // unless it says otherwise (also through an alias; a wrapper of a pointer is `Copyable` in any case)
        for text in ["State.idle", "i", "Box(t: 1)", "Action.self", "v", "(1, 2)", "cached", "Box(t: t)", "Ref(p: p)", "first"] {
            #expect(!ids(text).isEmpty, "\(text)")
            #expect(ids(text).allSatisfy(observed.contains), "\(text)")
        }
        // Noncopyable: `Self.Value` where the extension says so, `Self` in an extension of an alias, and a value
        // after `try await`
        for text in ["cachedAll", "Handle.finish", "FD.make(p)"] {
            #expect(!ids(text).isEmpty, "\(text)")
            #expect(ids(text).allSatisfy { !observed.contains($0) }, "\(text)")
        }
    }

    /// Whether the value of `text`, the first one after `marker`, may be noncopyable; nil when it is not a value that
    /// a body returns.
    static func mayBeNoncopyable(_ text: String, after marker: String, in source: String) throws -> Bool? {
        let tree = Parser.parse(source: source)
        let declared = NoncopyableValues.DeclaredTypes(viewMode: .sourceAccurate)
        declared.walk(tree)
        let from = try #require(source.range(of: marker), "\(marker)").upperBound
        let found = try #require(source.range(of: text, range: from..<source.endIndex), "\(text)")
        let start = source.utf8.distance(from: source.startIndex, to: found.lowerBound)
        let range = ByteRange(start: start, end: start + text.utf8.count)
        let finder = NoncopyableValues.ExpressionFinder(regions: [range])
        finder.walk(tree)
        let expression = try #require(finder.expressions[range], "\(text)")
        return NoncopyableValues.returnType(of: expression).map { declared.mayBeNoncopyable($0, at: Syntax(expression)) }
    }

    /// The places a returned value can be in, and the declarations that decide what a name means.
    @Test func theTypeOfAReturnedValueIsFoundWhereverItIsDeclared() throws {
        let source = """
        enum Action: ~Copyable { case wait, finish }
        func pick(_ f: Bool) -> Action { f ? Action.wait : Action.finish }
        func take(_ a: consuming Action) -> Action { consume a }
        struct Holder {
            var current: Action? { if Bool.random() { return nil }; return Action.wait }
        }
        func outer() -> Action {
            struct Local { init?(_ n: Int) { if n > 0 { return nil } } }
            final class Logged { deinit { return log("x", level: 1) } }
            return .wait
        }
        enum Outer { struct Inner: ~Copyable {} }
        func outerInner() -> Outer.Inner? { nil }
        protocol Named { typealias Name = Action }
        typealias Name = Int
        extension Named { func name() -> Name? { nil } }
        enum Mode { case idle }
        let makeMode = { () -> Int in struct Mode: ~Copyable {}; return 0 }
        func mode() -> Mode? { nil }
        enum Phase { case idle }
        var count: Int { struct Phase: ~Copyable {}; return 0 }
        func phase() -> Phase? { nil }
        struct Cell<T>: ~Copyable where T: ~Copyable { func cellValue() -> T? { nil } }
        enum Either<T>: ~Copyable where T: ~Copyable { func eitherValue() -> T? { nil } }
        typealias Maybe<T> = Optional<T> where T: ~Copyable
        func maybe() -> Maybe<Action> { nil }
        struct Item: ~Copyable {}
        enum Pool { protocol Item {}; static func poolItem() -> Item? { nil } }
        protocol Store { associatedtype Item }
        extension Store { func storeItem() -> Item? { nil } }
        struct Box<T: ~Copyable>: ~Copyable { var t: T }
        extension Box: Copyable where T: Copyable {}
        extension Box where T: Copyable { func rebox() -> Self? { nil } }
        typealias Loop1 = Loop2
        typealias Loop2 = Loop1
        func loop() -> Loop1? { nil }
        typealias A1 = A2
        typealias A2 = A3
        typealias A3 = A4
        typealias A4 = A5
        typealias A5 = A6
        typealias A6 = A7
        typealias A7 = A8
        typealias A8 = Action
        func deep1() -> A1? { nil }
        func deep2() -> A2? { nil }
        func pointer() -> UnsafeMutablePointer<Action>? { nil }
        func maker() -> (() -> Action)? { nil }
        struct Outer2 { struct Inner: ~Copyable {}; func inner() -> Self.Inner? { nil } }

        """
        func check(_ text: String, after marker: String) throws -> Bool? {
            try Self.mayBeNoncopyable(text, after: marker, in: source)
        }
        // A branch of a ternary, the value after `consume`, and a getter without `get { }` that returns
        #expect(try check("Action.finish", after: "func pick") == true)
        #expect(try check("a", after: "consume ") == true)
        #expect(try check("Action.wait", after: "var current") == true)
        // A failable initializer's `return nil`, and a deinit's `return` of a Void call, give no value of the
        // function around them
        #expect(try check("nil", after: "init?") == nil)
        #expect(try check("log(\"x\", level: 1)", after: "deinit") == nil)
        // A type nested in an enum, and an alias in a protocol, which hides the file's alias of the same name
        #expect(try check("nil", after: "func outerInner") == true)
        #expect(try check("nil", after: "func name") == true)
        // A type declared in a closure or in a getter is local and hides nothing outside it
        #expect(try check("nil", after: "func mode") == false)
        #expect(try check("nil", after: "func phase") == false)
        // `where T: ~Copyable` on a struct, an enum and an alias
        #expect(try check("nil", after: "func cellValue") == true)
        #expect(try check("nil", after: "func eitherValue") == true)
        #expect(try check("nil", after: "func maybe") == true)
        // A protocol and an associated type hide a noncopyable type of the same name outside them
        #expect(try check("nil", after: "func poolItem") == false)
        #expect(try check("nil", after: "func storeItem") == false)
        // `Self` in an extension that requires `Copyable` of a type made `Copyable` under that condition, and
        // `Self.Inner`
        #expect(try check("nil", after: "func rebox") == false)
        #expect(try check("nil", after: "func inner") == true)
        // A chain of aliases is followed only so far, which ends a cycle: seven aliases are, eight are not
        #expect(try check("nil", after: "func loop") == false)
        #expect(try check("nil", after: "func deep2") == true)
        #expect(try check("nil", after: "func deep1") == false)
        // The generic arguments of another type, and a function type, do not make it noncopyable
        #expect(try check("nil", after: "func pointer") == false)
        #expect(try check("nil", after: "func maker") == false)
    }

    @Test(.enabled(if: swiftcAvailable), .timeLimit(.minutes(5)))
    func aProgramWithValuesThatCannotBeCopiedBuildsWithTheComparisons() throws {
        try withTemporaryDirectory { directory in
            for (name, program, expected) in [("noncopyable", Self.noncopyableProgram, "resume 3 none wait false 3 4 wait\n"),
                                              ("scoped", Self.scopedProgram, "true wait finish wait 1 2 0 true\n")] {
                let result = FileProcessor(options: Self.allOperators, observeInfection: true).process(source: program, file: "main.swift", firstID: 0)
                #expect(result.verification.isValid, "\(result.verification.problems)")
                #expect(result.instrumented.contains(".observe("))
                let build = try compileSwift(result.instrumented, in: directory, name: name)
                try #require(build.status == 0, "\(build.output)")
                let output = try #require(runProcess(build.executable, [], environment: [:])).output
                #expect(output == expected, "\(name)")
            }
        }
    }
}

/// How the reports use what the run after the verdicts learned about infection.
@Suite struct InfectionReportTests {
    static func survivors() -> RunReport {
        var report = ConfigJournalAndReportTests.report([(.survived, "App/Cart.swift"), (.survived, "App/Cart.swift"), (.survived, "App/Cart.swift"), (.killed, "App/Cart.swift")])
        report.results[0].infection = .notInfected
        report.results[1].infection = .infected
        return report
    }

    @Test func survivedIsTakenApartByInfection() {
        let mutant = ConfigJournalAndReportTests.mutant(0)
        let record = InfectionRecord(observed: [0, 1], infected: [1])
        #expect(RunSession.infection(of: mutant, observed: [0], record: record) == .notInfected)
        var other = mutant
        other.id = 1
        #expect(RunSession.infection(of: other, observed: [1], record: record) == .infected)
        // Not compared in this build, or the run never finished a comparison
        #expect(RunSession.infection(of: other, observed: [], record: record) == nil)
        other.id = 2
        #expect(RunSession.infection(of: other, observed: [2], record: record) == nil)
        // `==` -> `!=` changes the value whenever it is evaluated
        var flip = mutant
        flip.operator = .equalityFlip
        #expect(RunSession.infection(of: flip, observed: [], record: nil) == .infected)
    }

    @Test func theNextStepSaysWhetherAnInputOrAnAssertionIsMissing() throws {
        let report = Self.survivors()
        #expect(ReportText.nextStep(report.results[0], report) == "No test input changes this value. Test the exact boundary and assert on the result.")
        #expect(ReportText.nextStep(report.results[1], report).hasPrefix("A test input changes this value and no test fails"))
        #expect(ReportText.nextStep(report.results[2], report) == "Test the exact boundary and assert on the result.")
        let text = TextReport.render(report)
        #expect(text.contains("of 3 Survived, 1 never had a different value in the tests (they need an input), 1 had one that no test checked (they need an assertion), 1 not known"))

        let agent = AgentReport(report: report)
        #expect(agent.version == 7)
        let gaps = agent.scopes.flatMap(\.gaps)
        #expect(gaps.map(\.infection) == ["notInfected", "infected", nil])
        #expect(agent.fixes["notInfected"] == ReportText.notInfectedHint && agent.fixes["infected"] == ReportText.infectedHint)
        let json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(JSONReport(report: report))) as? [String: Any])
        let results = try #require(json["results"] as? [[String: Any]])
        #expect(results.map { $0["infection"] as? String } == ["notInfected", "infected", nil, nil])
    }

    /// `infectedBy` is optional: present in the JSON and agent reports when known, absent otherwise, and a report
    /// written before it existed still decodes.
    @Test func theTestThatSawTheDifferenceIsAnOptionalField() throws {
        var report = Self.survivors()
        report.results[1].infectedBy = ["PriceTests/testAdultAt18"]
        let gaps = AgentReport(report: report).scopes.flatMap(\.gaps)
        #expect(gaps.map(\.infectedBy) == [nil, ["PriceTests/testAdultAt18"], nil])
        let agentJSON = String(decoding: try JSONEncoder().encode(AgentReport(report: report)), as: UTF8.self)
        #expect(agentJSON.components(separatedBy: "\"infectedBy\"").count == 2)
        let withoutAgent = String(decoding: try JSONEncoder().encode(AgentReport(report: Self.survivors())), as: UTF8.self)
        #expect(!withoutAgent.contains("infectedBy"))

        let data = try JSONEncoder().encode(JSONReport(report: report))
        let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let results = try #require(json["results"] as? [[String: Any]])
        #expect(results.map { $0["infectedBy"] as? [String] } == [nil, ["PriceTests/testAdultAt18"], nil, nil])
        let without = String(decoding: try JSONEncoder().encode(JSONReport(report: Self.survivors())), as: UTF8.self)
        #expect(!without.contains("infectedBy"))

        // An earlier report, without the field
        var old = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        old["results"] = results.map { $0.filter { $0.key != "infectedBy" } }
        let decoded = try JSONDecoder().decode(RunReport.self, from: JSONSerialization.data(withJSONObject: old))
        #expect(decoded.results.allSatisfy { $0.infectedBy == nil })
        #expect(decoded.results.map(\.infection) == [.notInfected, .infected, nil, nil])
    }

    @Test func withoutInfectionNothingChanges() {
        let report = ConfigJournalAndReportTests.report([(.survived, "App/Cart.swift")])
        #expect(!TextReport.render(report).contains("never had a different value"))
        let agent = AgentReport(report: report)
        #expect(agent.fixes["infected"] == nil && agent.fixes["notInfected"] == nil)
    }
}
