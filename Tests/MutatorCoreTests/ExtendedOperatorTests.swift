@testable import MutatorCore
import SwiftParser
import SwiftSyntax
import Testing

@Suite("Operators for return values and control flow")
struct ExtendedOperatorTests {
    private func mutants(_ source: String, _ ops: Set<MutationOperator>) -> [Mutant] {
        generate(source, options: GeneratorOptions(operators: ops)).mutants
    }

    /// The value that return-value takes for the type written as `text` in a type annotation.
    /// The type must parse as the annotation, so that nil comes from `defaultValue(for:)` and not from a parse that
    /// went elsewhere.
    private func defaultValue(_ text: String, sourceLocation: Testing.SourceLocation = #_sourceLocation) -> String? {
        let file = Parser.parse(source: "let x: \(text)")
        let binding = file.statements.first?.item.as(VariableDeclSyntax.self)?.bindings.first
        guard let type = binding?.typeAnnotation?.type else {
            Issue.record("`\(text)` does not parse as a type annotation", sourceLocation: sourceLocation)
            return "no type annotation"
        }
        return ExtendedOperatorCollector.defaultValue(for: type)
    }

    @Test func returnValueEnumAlternatives() {
        let source = """
        enum R { case has, no, unknown, other }
        func check(_ m: Int?, _ s: Bool) -> R {
            guard let m else { return .no }
            if m > 5 { return .other }
            if m < 0 { return .unknown }
            return s ? .has : .no
        }

        """
        let ms = mutants(source, [.returnValue])
        // 同じ関数で返している case（出現順: no, other, unknown, has）から、自分以外を最大2つ
        #expect(ms.map { "\($0.original)->\($0.replacement)" } == [
            ".no->.other", ".no->.unknown", ".other->.no", ".other->.unknown", ".unknown->.no", ".unknown->.other",
        ])
        expectValidInstrumentation(process(source, options: GeneratorOptions(operators: [.returnValue])))
    }

    @Test func returnValueFromTypeAnnotation() {
        let source = """
        func a(_ x: Int) -> Int? { return x }
        func b() -> [String] { return ["a"] }
        func c() -> [String: Int] { return ["a": 1] }
        func d() -> String { return "x" }
        func e(_ x: Int) -> Int { return x + 1 }
        func f() -> Double { return 0 }
        func g() -> Bool { return true }
        func h<T>(_ t: T) -> T { return t }
        func i() -> Int? { return nil }
        func j() throws -> Int { return try k() }
        func k() throws -> Int { 1 }
        var p: [Int] { return [1] }
        let q: (Int) -> Int = { x in return x }
        struct S { init?(x: Int) { return nil } ; func me() -> S { return self } }

        """
        let ms = mutants(source, [.returnValue])
        #expect(ms.map { "\($0.originalExpression)->\($0.replacement)" } == [
            "x->nil", "[\"a\"]->[]", "[\"a\": 1]->[:]", "\"x\"->\"\"", "x + 1->0", "k()->0", "[1]->[]",
        ])
        let result = process(source, options: GeneratorOptions(operators: [.returnValue]))
        expectValidInstrumentation(result)
        #expect(result.instrumented.contains("return try (__xcmutate.isOn(5) ? (0) : (k()))"))
    }

    @Test func returnValueSkipsMemberTypesOfGenericCollections() {
        // #632: a member type such as `Array<Int>.Index` is not a collection; `[]` there does not compile.
        #expect(defaultValue("Array<Int>.Index") == nil)
        #expect(defaultValue("Set<String>.Index") == nil)
        #expect(defaultValue("Dictionary<String, Int>.Keys") == nil)
        #expect(defaultValue("Optional<Int>.Wrapped") == nil)
        #expect(defaultValue("[Int].Index") == nil)
        #expect(defaultValue("(Int) -> [Int]") == nil)
        // Brackets that do not close (source that does not parse) give no value.
        #expect(defaultValue("[Int") == nil)
        #expect(defaultValue("Array<Int") == nil)
        #expect(defaultValue("[Int]") == "[]")
        #expect(defaultValue("[[Int]]") == "[]")
        #expect(defaultValue("[String: [Int]]") == "[:]")
        #expect(defaultValue("Array<Int>") == "[]")
        #expect(defaultValue("Array<Set<Int>>") == "[]")
        #expect(defaultValue("Array<(Int) -> Int>") == "[]")
        #expect(defaultValue("Set<String>") == "[]")
        #expect(defaultValue("Dictionary<String, Array<Int>>") == "[:]")
        #expect(defaultValue("Optional<Int>") == "nil")
        #expect(defaultValue("Array<Int>.Index?") == "nil")

        let source = """
        func firstEven(_ slice: ArraySlice<Int>) -> Array<Int>.Index {
            return slice.firstIndex(where: { $0 % 2 == 0 }) ?? slice.endIndex
        }
        func firstKey(_ set: Set<String>) -> Set<String>.Index {
            return set.startIndex
        }
        func keys(_ d: [String: Int]) -> Dictionary<String, Int>.Keys {
            return d.keys
        }
        func all(_ xs: [Int]) -> Array<Int> {
            return xs
        }

        """
        #expect(mutants(source, [.returnValue]).map { "\($0.originalExpression)->\($0.replacement)" } == ["xs->[]"])
    }

    @Test func returnValueFollowsTheOutermostTypeNode() {
        // #643: only the outermost node decides. A function that returns an optional is a function; nil fits only an
        // optional function.
        #expect(defaultValue("() -> Int?") == nil)
        #expect(defaultValue("@Sendable () -> Int?") == nil)
        #expect(defaultValue("(Int) throws -> [Int]?") == nil)
        #expect(defaultValue("(() -> Int)?") == "nil")
        #expect(defaultValue("Optional<() -> Int>") == "nil")
        #expect(defaultValue("Array<(Int) -> Int>") == "[]")
        #expect(defaultValue("[(Int) -> Int?]") == "[]")
        #expect(defaultValue("[String: () -> Int?]") == "[:]")
        #expect(defaultValue("Dictionary<String, () -> Int?>") == "[:]")
        #expect(defaultValue("sending Int?") == "nil")
        // The number of generic arguments must fit the type.
        #expect(defaultValue("Optional<Int, Int>") == nil)
        #expect(defaultValue("Array<Int, Int>") == nil)
        #expect(defaultValue("Dictionary<String>") == nil)
        #expect(defaultValue("String<Int>") == nil)
        // Left alone: implicitly unwrapped optionals, member types, parenthesized types, aliases, generic parameters.
        #expect(defaultValue("Int!") == nil)
        #expect(defaultValue("Swift.Int") == nil)
        #expect(defaultValue("Swift.Optional<Int>") == nil)
        #expect(defaultValue("([Int])") == nil)
        #expect(defaultValue("(Int, Int)") == nil)
        #expect(defaultValue("Element") == nil)
        #expect(defaultValue("Bool") == nil)
        #expect(defaultValue("some Collection") == nil)
        #expect(defaultValue("Int.Type") == nil)
        #expect(defaultValue("String") == "\"\"")
        #expect(defaultValue("CGFloat") == "0")
    }

    @Test func returnValueOfFunctionTypes() {
        let source = """
        func factory(_ f: @escaping () -> Int?) -> () -> Int? { return f }
        func maybeFactory(_ f: @escaping () -> Int) -> (() -> Int)? { return f }
        func table(_ t: [String: () -> Int?]) -> [String: () -> Int?] { return t }
        func handlers(_ h: [(Int) -> Int]) -> Array<(Int) -> Int> { return h }
        func index(_ xs: [Int]) -> Array<Int>.Index { return xs.startIndex }
        func maybeIndex(_ xs: [Int]) -> Array<Int>.Index? { return xs.firstIndex(of: 1) }
        struct Box {
            var f: () -> Int?
            var maker: () -> Int? { get { return f } }
            var maybeMaker: (() -> Int?)? { get { return f } }
        }

        """
        #expect(mutants(source, [.returnValue]).map { "\($0.originalExpression)->\($0.replacement)" } == [
            "f->nil", "t->[:]", "h->[]", "xs.firstIndex(of: 1)->nil", "f->nil",
        ])
        expectValidInstrumentation(process(source, options: GeneratorOptions(operators: [.returnValue])))
    }

    @Test func implicitReturnValueOfFunctionTypes() {
        let source = """
        func factory(_ f: @escaping () -> Int?) -> () -> Int? { f }
        func maybeFactory(_ f: @escaping () -> Int) -> (() -> Int)? { f }
        func table(_ t: [String: () -> Int?]) -> [String: () -> Int?] { t }
        func handlers(_ h: [(Int) -> Int]) -> Array<(Int) -> Int> { h }
        func index(_ xs: [Int]) -> Array<Int>.Index { xs.startIndex }
        func maybeIndex(_ xs: [Int]) -> Array<Int>.Index? { xs.firstIndex(of: 1) }
        struct Box {
            var f: () -> Int?
            var maker: () -> Int? { f }
            var maybeMaker: (() -> Int?)? { get { f } }
            subscript(i: Int) -> () -> Int? { f }
        }
        let pick = { (x: Int) -> (() -> Int)? in nil ?? { x } }
        let call = { (f: @escaping () -> Int?) -> () -> Int? in f }

        """
        #expect(mutants(source, [.implicitReturnValue]).map { "\($0.originalExpression)->\($0.replacement)" } == [
            "f->nil", "t->[:]", "h->[]", "xs.firstIndex(of: 1)->nil", "f->nil", "nil ?? { x }->nil",
        ])
        expectValidInstrumentation(process(source, options: GeneratorOptions(operators: [.implicitReturnValue])))
    }

    @Test func earlyReturnForFlagInLoop() throws {
        let source = """
        enum R { case has, no, unknown }
        func check(_ xs: [R]) -> R {
            var hasUnknown = false
            for x in xs {
                switch x {
                case .has: return .has
                case .no: continue
                case .unknown: hasUnknown = true
                }
            }
            hasUnknown = true
            return hasUnknown ? .unknown : .no
        }
        func any(_ xs: [Int]) -> Bool {
            var found = false
            for x in xs where x > 0 { found = true }
            return found
        }
        func notAFlag(_ xs: [Int]) -> Bool {
            var found = true
            for _ in xs { found = true }
            return found
        }

        """
        let ms = mutants(source, [.earlyReturn])
        #expect(ms.map { "\($0.original)->\($0.replacement)" } == ["hasUnknown = true->return .unknown", "found = true->return true"])
        let result = process(source, options: GeneratorOptions(operators: [.earlyReturn, .booleanLiteral]))
        expectValidInstrumentation(result)
        #expect(result.instrumented.contains("case .unknown: if __xcmutate.isOn(1) { return .unknown } else { hasUnknown = (__xcmutate.isOn(2) ? (false) : (true)) }"))
    }

    @Test func conditionRemovalOnlyForMultipleConditions() {
        let source = """
        func f(_ s: String?, _ n: Int, _ x: Int?) -> Bool {
            guard let h = s, !h.isEmpty, n > 0 else { return false }
            if n > 1 { return true }
            if case .some(let v) = x, v > 2, try! g() { return true }
            while let y = x, y > 3 { break }
            return false
        }
        func g() throws -> Bool { true }

        """
        let ms = mutants(source, [.conditionRemoval])
        #expect(ms.map(\.original) == ["!h.isEmpty", "n > 0", "v > 2", "try! g()"].filter { $0 != "try! g()" })
        expectValidInstrumentation(process(source, options: GeneratorOptions(operators: [.conditionRemoval, .negationRemoval, .boundary])))
    }

    @Test func loopControl() {
        let source = """
        func f(_ xs: [Int]) -> Int {
            var n = 0
            outer: for x in xs {
                if x < 0 { continue }
                if x > 100 { break }
                for y in xs { if y == x { continue outer } }
                switch x { case 1: break; default: n += 1 }
                n += x
            }
            switch n { case 0: break; default: n += 1 }
            let g = { (v: Int) -> Void in for _ in 0..<v { } }
            _ = g
            return n
        }

        """
        let ms = mutants(source, [.loopControl])
        #expect(ms.map { "\($0.start.line):\($0.original)->\($0.replacement)" } == [
            "4:continue->break", "5:break->continue", "7:break->continue",
        ])
        let result = process(source, options: GeneratorOptions(operators: [.loopControl]))
        expectValidInstrumentation(result)
        #expect(result.instrumented.contains("if x < 0 { if __xcmutate.isOn(0) { break } else { continue } }"))
    }

    @Test func normalizationRemoval() {
        let source = """
        import Foundation
        func f(_ a: String, _ b: String) -> Bool {
            a.lowercased() == b.trimmingCharacters(in: .whitespaces).uppercased() && a.count > 0
        }

        """
        let ms = mutants(source, [.normalizationRemoval])
        #expect(ms.map(\.original) == [".lowercased()", ".trimmingCharacters(in: .whitespaces)", ".uppercased()"])
        // `String(…)`: the receiver may be a `Character` or a `Substring`, and both branches of the switch need one type
        #expect(ms.map(\.mutatedExpression) == ["String(describing: a)", "String(describing: b)", "String(describing: b.trimmingCharacters(in: .whitespaces))"])
        expectValidInstrumentation(process(source))
    }

    @Test func configuredAridCalls() {
        let source = """
        func f(_ x: Int) {
            Crashlytics.crashlytics().record(error: x > 0 ? E.a : E.b)
            LoginAnalytics.send(x == 1)
            sendAnalytics(x < 3)
            other(x >= 4)
        }

        """
        var options = GeneratorOptions()
        options.aridCallPatterns = ["Crashlytics", "LoginAnalytics", "sendAnalytics"]
        let result = generate(source, options: options)
        #expect(result.mutants.map(\.original) == ["other(x >= 4)", ">="])
        #expect(result.ignored.filter { $0.reason == .aridCall }.count == 7)
        // 既定（パターン無し）では対象
        #expect(generate(source).mutants.count == 9)
    }

    @Test func normalizationOnOptionalChainDropsTheQuestionMark() {
        let source = """
        import Foundation
        func f(_ url: URL) -> Bool { url.scheme?.lowercased() == "https" }

        """
        let ms = mutants(source, [.normalizationRemoval])
        #expect(ms.map(\.mutatedExpression) == ["url.scheme"])
        expectValidInstrumentation(process(source))
    }

    @Test func continueThatEndsTheLoopBodyInsideSwitchIsSkipped() {
        let source = """
        func f(_ xs: [Int]) -> Int {
            var n = 0
            for x in xs {
                switch x {
                case 0: continue
                default: n += 1
                }
            }
            for x in xs {
                if x > 0 {
                    switch x { case 1: continue; default: break }
                }
                n += 1
            }
            repeat { switch n { case 0: continue; default: n -= 1 } } while n > 0
            return n
        }

        """
        let ms = mutants(source, [.loopControl])
        // 1つ目の switch の continue と repeat の中の continue は等価なので作らない。2つ目は if の後に `n += 1` が続くので作る
        #expect(ms.map { "\($0.start.line):\($0.original)" } == ["11:continue", "11:break"])
    }

    /// `continue` → `break` inside a `switch` runs the statements after the `switch`: a constant declared without a
    /// value before it and read after it is then read uninitialized, and the whole function does not compile (#622).
    static let uninitializedAfterSwitch = """
    enum Token { case number(Int), open, close }
    func load(_ tokens: [Token]) -> [Int] {
        var stack: [Int] = []
        var result: [Int] = []
        var index = 0
        while index < tokens.count {
            let value: Int
            switch tokens[index] {
            case .number(let n):
                value = n * 2
            case .open:
                stack.append(0)
                index += 1
                continue
            case .close:
                value = stack.removeLast()
            }
            index += 1
            if stack.isEmpty { result.append(value) } else { stack[stack.count - 1] += value }
        }
        return result
    }
    func outside(_ xs: [Int]) -> Int {
        var last: Int
        var n = 0
        for x in xs {
            switch x {
            case 0: continue
            default: last = x
            }
            n += last
        }
        return n
    }
    func assignedFirst(_ xs: [Int]) -> Int {
        var n = 0
        for x in xs {
            let value: Int
            switch x {
            case 0:
                value = -1
                continue
            default: value = x
            }
            n += value
        }
        return n
    }
    func notRead(_ xs: [Int]) -> Int {
        var n = 0
        for x in xs {
            let value: Int
            switch x {
            case 0: continue
            default: value = x; n += value
            }
            n += 1
        }
        return n
    }
    func qualified(_ xs: [Int]) -> Int {
        struct Box { var value = 0 }
        var box = Box()
        for x in xs {
            let value: Int
            switch x {
            case 0: continue
            default: value = x; box.value += value
            }
            box.value += 1
        }
        return box.value
    }
    func optional(_ xs: [Int]) -> Int {
        var last: Int?
        var n = 0
        for x in xs {
            switch x {
            case 0: continue
            default: last = x
            }
            n += last ?? 0
        }
        return n
    }
    func assignedBefore(_ xs: [Int]) -> Int {
        let base: Int
        base = xs.count
        var n = 0
        for x in xs {
            switch x {
            case 0: continue
            default: n += x
            }
            n += base
        }
        return n
    }
    func shadowed(_ xs: [Int]) -> Int {
        var n = 0
        for x in xs {
            let value: Int
            switch x {
            case 0:
                var value = 0
                value = 5
                n += value
                continue
            default: value = x
            }
            n += value
        }
        return n
    }
    func assignedAgain(_ xs: [Int]) -> String {
        var text = ""
        for x in xs {
            let label: String
            switch x {
            case 0:
                label = "zero"
                text += label
                continue
            default: break
            }
            label = "n"
            text += label
        }
        return text
    }
    func shorthand(_ xs: [Int?]) -> Int {
        var n = 0
        for x in xs {
            let cached: Int?
            switch x {
            case nil: continue
            default: cached = x
            }
            guard let cached else { continue }
            n += cached
        }
        return n
    }
    func captured(_ xs: [Int]) -> Int {
        var n = 0
        for x in xs {
            let value: Int
            switch x {
            case 0: continue
            default: value = x
            }
            let add = { [value] in value + 1 }
            n += add()
        }
        return n
    }
    func outerAssigned(_ xs: [Int]) -> Int {
        var value: Int
        value = 0
        var n = value
        for x in xs {
            let value: Int
            switch x {
            case 0: continue
            default: value = x
            }
            n += value
        }
        return n
    }
    func outerVar(_ xs: [Int]) -> String {
        var label: String
        var text = ""
        for x in xs {
            let label: String
            switch x {
            case 0:
                label = "zero"
                text += label
                continue
            default: break
            }
            label = "n"
            text += label
        }
        label = text
        return label
    }
    final class Holder {
        var xs: [Int] = [0, 11]
        var n = 0
        deinit {
            for x in xs {
                let value: Int
                switch x {
                case 0: continue
                default: value = x
                }
                n += value
            }
        }
    }
    func holder() -> Int {
        let value: Int
        value = 1
        _ = Holder()
        return value
    }
    print(load([.number(1), .open, .number(2), .close]), outside([0, 1]), assignedFirst([0, 2]), notRead([0, 3]), qualified([0, 4]))
    func viaFunction(_ xs: [Int]) -> Int {
        var n = 0
        for x in xs {
            let value: Int
            func show() { n += value }
            func outer() { show() }
            switch x {
            case 0: continue
            default: value = x
            }
            outer()
        }
        return n
    }
    print(outerAssigned([0, 12]), outerVar([0, 13]), holder(), viaFunction([0, 14]))
    print(optional([0, 5]), assignedBefore([0, 6]), shadowed([0, 7]), assignedAgain([0, 8]), shorthand([nil, 9]), captured([0, 10]))

    """

    @Test func continueThatWouldLeaveAConstantUninitializedIsSkipped() {
        let ms = mutants(Self.uninitializedAfterSwitch, [.loopControl])
        // Skipped: load (line 14) and outside (28) read the variable after the switch, shadowed (108) assigns only its
        // own `value`, assignedAgain (123) assigns the `let` again after the switch, shorthand (136) reads it with
        // `guard let cached`, captured (149) with `[value]`; outerAssigned (164) and outerVar (180) declare the inner
        // `let` again under the name of an outer variable (assigned before the loop, or a `var`), and Holder's deinit
        // (196) is read up to the deinit only, viaFunction (217) reads it through the local functions it calls.
        // Made: assignedFirst assigns it before the continue, notRead does not read it after the switch, qualified
        // reads only `box.value`, optional's `var last: Int?` starts as nil, assignedBefore assigns it before the loop
        // (and the continue of shorthand's guard is not inside a switch)
        #expect(ms.filter { $0.original == "continue" }.map(\.start.line) == [42, 54, 67, 79, 92, 139])
    }

    @Test(.enabled(if: swiftcAvailable), .timeLimit(.minutes(5)))
    func theSkippedContinuesDoNotCompileAsBreakAndTheOthersDo() throws {
        try withTemporaryDirectory { directory in
            let source = Self.uninitializedAfterSwitch
            let original = try compileSwift(source, in: directory, name: "original", arguments: ["-swift-version", "5"])
            try #require(original.status == 0, "the original must compile:\n\(original.output)")
            // Each skipped continue, as break: the compiler refuses it
            for line in [14, 28, 108, 123, 136, 149, 164, 180, 196, 217] {
                var lines = source.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
                lines[line - 1] = lines[line - 1].replacingOccurrences(of: "continue", with: "break")
                let mutated = try compileSwift(lines.joined(separator: "\n"), in: directory, name: "skipped\(line)", arguments: ["-swift-version", "5"])
                #expect(mutated.status != 0 && mutated.output.contains([123, 180].contains(line) ? "may only be initialized once" : "before being initialized"), "line \(line):\n\(mutated.output)")
            }
            // The mutants that are made compile, embedded together
            let result = FileProcessor(options: GeneratorOptions(operators: [.loopControl])).process(source: source, file: "main.swift", firstID: 0)
            expectValidInstrumentation(result)
            let instrumented = try compileSwift(result.instrumented, in: directory, name: "instrumented", arguments: ["-swift-version", "5"])
            #expect(instrumented.status == 0, "\(instrumented.output)")
        }
    }

    @Test func branchMapPointsToMutatedBranches() throws {
        let source = "func f(_ a: Int) -> Bool { a > 0 && a < 9 }\n"
        let result = process(source, options: expressionOnly)
        let (text, branches) = Instrumenter.instrumentWithBranches(source: source, mutants: result.mutants)
        let bytes = Array(text.utf8)
        for m in result.mutants {
            let range = try #require(branches[m.id])
            #expect(String(decoding: bytes[range.start..<range.end], as: UTF8.self) == m.mutatedExpression)
        }
    }
}

