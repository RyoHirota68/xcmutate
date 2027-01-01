@testable import MutatorCore
import Foundation
import Testing

/// `continue` → `break` inside a `switch` runs the statements after the `switch`. When a variable declared without a
/// value before the `switch` is then read on a path that has not assigned it (or a `let` is assigned twice), the whole
/// function does not compile and every mutant of it is lost as CompileError (#622): such a mutant is not made.
/// Each `continue` of the program says whether its mutant is made (`// made`) or not: `// skipped` (the `break` reads a
/// variable before it is initialized), `// skipped-once` (the `break` assigns a `let` twice) or `// cautious` (the
/// `break` would compile, but the declaration does not show it). Each function differs from a made one in one thing only.
@Suite("loop-control: a break that would leave a variable uninitialized")
struct LoopControlInitializationTests {
    static let program = """
    @propertyWrapper struct Zero { var wrappedValue: Int = 0 }
    @propertyWrapper struct Given { var wrappedValue: Int; init(wrappedValue: Int) { self.wrappedValue = wrappedValue } }
    @propertyWrapper struct Projected {
        var wrappedValue: Int
        var projectedValue: Int { wrappedValue * 2 }
        init(wrappedValue: Int) { self.wrappedValue = wrappedValue }
    }
    struct Failure: Error {}
    func check(_ x: Int) throws { if x > 100 { throw Failure() } }
    enum Token { case number(Int), open, close }

    // The shape of #622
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
                continue // skipped
            case .close:
                value = stack.removeLast()
            }
            index += 1
            if stack.isEmpty { result.append(value) } else { stack[stack.count - 1] += value }
        }
        return result
    }
    func declaredBeforeTheLoop(_ xs: [Int]) -> Int {
        var last: Int
        var n = 0
        for x in xs {
            switch x {
            case 0: continue // skipped
            default: last = x
            }
            n += last
        }
        return n
    }
    func assignedBeforeTheContinue(_ xs: [Int]) -> Int {
        var n = 0
        for x in xs {
            let value: Int
            switch x {
            case 0:
                value = -1
                continue // made
            default: value = x
            }
            n += value
        }
        return n
    }
    func assignedAfterTheContinue(_ xs: [Int]) -> Int {
        var n = 0
        for x in xs {
            let value: Int
            switch x % 3 {
            case 0:
                if x > 5 { continue } // skipped
                value = 0
            default: value = x
            }
            n += value
        }
        return n
    }
    func notReadAfterTheSwitch(_ xs: [Int]) -> Int {
        var n = 0
        for x in xs {
            let value: Int
            switch x {
            case 0: continue // made
            default: value = x; n += value
            }
            n += 1
        }
        return n
    }
    func readThroughABase(_ xs: [Int]) -> Int {
        struct Box { var value = 0 }
        var box = Box()
        for x in xs {
            let value: Int
            switch x {
            case 0: continue // made
            default: value = x; box.value += value
            }
            box.value += 1
        }
        return box.value
    }
    func optionalVar(_ xs: [Int]) -> Int {
        var last: Int?
        var n = 0
        for x in xs {
            switch x {
            case 0: continue // made
            default: last = x
            }
            n += last ?? 0
        }
        return n
    }
    func unwrappedVar(_ xs: [Int]) -> Int {
        var last: Int!
        var n = 0
        for x in xs {
            switch x {
            case 0: continue // made
            default: last = x
            }
            n += last ?? 0
        }
        return n
    }
    // Only `T?` and `T!` start as nil
    func optionalSpelledOut(_ xs: [Int]) -> Int {
        var last: Optional<Int>
        var n = 0
        for x in xs {
            switch x {
            case 0: continue // skipped
            default: last = x
            }
            n += last ?? 0
        }
        return n
    }
    func wrapped(_ xs: [Int]) -> Int {
        var n = 0
        for x in xs {
            @Zero var value: Int
            switch x {
            case 0: continue // cautious
            default: value = x
            }
            n += value
        }
        return n
    }
    func wrappedWithoutADefault(_ xs: [Int]) -> Int {
        var n = 0
        for x in xs {
            @Given var value: Int
            switch x {
            case 0: continue // skipped
            default: value = x
            }
            n += value
        }
        return n
    }
    func assignedBeforeTheLoop(_ xs: [Int]) -> Int {
        let base: Int
        base = xs.count
        var n = 0
        for x in xs {
            switch x {
            case 0: continue // made
            default: n += x
            }
            n += base
        }
        return n
    }
    func shadowedInTheCase(_ xs: [Int]) -> Int {
        var n = 0
        for x in xs {
            let value: Int
            switch x {
            case 0:
                var value = 0
                value = 5
                n += value
                continue // skipped
            default: value = x
            }
            n += value
        }
        return n
    }
    func shadowedByThePattern(_ xs: [Int]) -> Int {
        var n = 0
        for x in xs {
            let value: Int
            switch x {
            case 0: value = 1
            case var value:
                value = 5
                n += value
                continue // skipped
            }
            n += value
        }
        return n
    }
    func letAssignedAgain(_ xs: [Int]) -> String {
        var text = ""
        for x in xs {
            let label: String
            switch x {
            case 0:
                label = "zero"
                text += label
                continue // skipped-once
            default: break
            }
            label = "n"
            text += label
        }
        return text
    }
    func letAssignedAgainInABranch(_ xs: [Int]) -> String {
        var text = ""
        for x in xs {
            let label: String
            switch x {
            case 0:
                label = "zero"
                text += label
                continue // skipped-once
            default: break
            }
            if x > 5 { label = "big" } else { label = "small" }
            text += label
        }
        return text
    }
    func varAssignedAgain(_ xs: [Int]) -> Int {
        var n = 0
        for x in xs {
            var value: Int
            switch x {
            case 0:
                value = 1
                continue // made
            default: value = x
            }
            value = 2
            n += value
        }
        return n
    }
    func readByShorthand(_ xs: [Int?]) -> Int {
        var n = 0
        for x in xs {
            let cached: Int?
            switch x {
            case nil: continue // skipped
            default: cached = x
            }
            guard let cached else { continue } // made
            n += 1
        }
        return n
    }
    func readByACapture(_ xs: [Int]) -> Int {
        var n = 0
        for x in xs {
            let value: Int
            switch x {
            case 0: continue // skipped
            default: value = x
            }
            let one = { [value] in 1 }
            n += one()
        }
        return n
    }
    func readByALocalFunction(_ xs: [Int]) -> Int {
        var n = 0
        for x in xs {
            let value: Int
            func show() { n += value }
            func outer() { show() }
            switch x {
            case 0: continue // skipped
            default: value = x
            }
            outer()
        }
        return n
    }
    func outerVariableAssigned(_ xs: [Int]) -> Int {
        var value: Int
        value = 0
        var n = value
        for x in xs {
            let value: Int
            switch x {
            case 0: continue // skipped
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
                continue // skipped-once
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
                case 0: continue // skipped
                default: value = x
                }
                n += value
            }
        }
    }
    func insideIfConfig(_ xs: [Int]) -> Int {
        var n = 0
        for x in xs {
            let value: Int
            #if true
            switch x {
            case 0: continue // skipped
            default: value = x
            }
            #endif
            n += value
        }
        return n
    }
    func declaredInsideIfConfig(_ xs: [Int]) -> Int {
        var n = 0
        for x in xs {
            #if false
            let value = 0
            #else
            let value: Int
            #endif
            switch x {
            case 0: continue // skipped
            default: value = x
            }
            n += value
        }
        return n
    }
    func hiddenOnlyInAnInactiveClause(_ xs: [Int]) -> Int {
        var value: Int
        var n = 0
        for x in xs {
            #if NEVER
            var value = 0
            #endif
            switch x {
            case 0: continue // skipped
            default: value = x
            }
            n += value
        }
        value = n
        return value
    }
    func letInOneClause(_ xs: [Int]) -> String {
        var text = ""
        for x in xs {
            #if NEVER
            var label: String
            #else
            let label: String
            #endif
            switch x {
            case 0:
                label = "zero"
                text += label
                continue // skipped-once
            default: break
            }
            label = "n"
            text += label
        }
        return text
    }
    func shadowedByAnIfVar(_ xs: [Int]) -> Int {
        var n = 0
        for x in xs {
            let value: Int
            switch x {
            case 0:
                if var value = Int("5") {
                    value = 6
                    n += value
                    continue // skipped
                }
                value = 0
            default: value = x
            }
            n += value
        }
        return n
    }
    func readByAComputedVariable(_ xs: [Int]) -> Int {
        var n = 0
        for x in xs {
            let value: Int
            var doubled: Int { value * 2 }
            switch x {
            case 0: continue // skipped
            default: value = x
            }
            n += doubled
        }
        return n
    }
    func letAssignedAgainInATuple(_ xs: [Int]) -> String {
        var text = ""
        var k = 0
        for x in xs {
            let label: String
            switch x {
            case 0:
                label = "zero"
                text += label
                continue // skipped-once
            default: break
            }
            (label, k) = ("n", k + 1)
            text += label
        }
        return text
    }
    func readByAProjection(_ xs: [Int]) -> Int {
        var n = 0
        for x in xs {
            @Projected var value: Int
            switch x {
            case 0: continue // skipped
            default: value = x
            }
            n += $value
        }
        return n
    }
    func readInACatch(_ xs: [Int]) -> Int {
        var n = 0
        for x in xs {
            let value: Int
            do {
                switch x {
                case 0: continue // skipped
                default: value = x
                }
                try check(x)
            } catch {
                n += value
            }
        }
        return n
    }
    func readInACatchAroundTheLoop(_ xs: [Int]) -> Int {
        var value: Int
        var n = 0
        do {
            for x in xs {
                switch x {
                case 0: continue // skipped
                default: value = x
                }
                try check(x)
            }
        } catch {
            n += value
        }
        return n
    }
    func readAfterACatchAroundTheLoop(_ xs: [Int]) -> Int {
        var value: Int
        do {
            for x in xs {
                switch x {
                case 0: continue // skipped
                default: value = x
                }
                try check(x)
            }
            return 0
        } catch {}
        return value
    }
    func catchInsideTheLoop(_ xs: [Int]) -> Int {
        let total: Int
        var n = 0
        for x in xs {
            do {
                switch x {
                case 0: continue // made
                default: n += x
                }
                try check(x)
            } catch {}
        }
        total = n
        return total
    }
    func letInTheFirstClause(_ xs: [Int]) -> String {
        var text = ""
        for x in xs {
            #if true
            let label: String
            #else
            var label: String
            #endif
            switch x {
            case 0:
                label = "zero"
                text += label
                continue // skipped-once
            default: break
            }
            label = "n"
            text += label
        }
        return text
    }
    func letInAClauseOverAnOuterVar(_ xs: [Int]) -> String {
        var label: String
        var text = ""
        for x in xs {
            #if true
            let label: String
            #endif
            switch x {
            case 0:
                label = "zero"
                text += label
                continue // skipped-once
            default: break
            }
            label = "n"
            text += label
        }
        label = text
        return label
    }
    func initializedInnerHidesOuter(_ xs: [Int]) -> Int {
        let value: Int
        var n = 0
        for x in xs {
            var value = 0
            switch x {
            case 0: continue // made
            default: value = x
            }
            n += value
        }
        value = n
        return value
    }
    func readByALocalFunctionInIfConfig(_ xs: [Int]) -> Int {
        var n = 0
        for x in xs {
            let value: Int
            #if true
            func show() { n += value }
            #endif
            switch x {
            case 0: continue // skipped
            default: value = x
            }
            show()
        }
        return n
    }
    func readByAComputedVariableInIfConfig(_ xs: [Int]) -> Int {
        var n = 0
        for x in xs {
            #if true
            let value: Int
            var doubled: Int { value * 2 }
            #endif
            switch x {
            case 0: continue // skipped
            default: value = x
            }
            n += doubled
        }
        return n
    }
    func readByTheStorage(_ xs: [Int]) -> Int {
        var n = 0
        for x in xs {
            @Given var value: Int
            switch x {
            case 0: continue // skipped
            default: value = x
            }
            n += _value.wrappedValue
        }
        return n
    }
    func readsALongerName(_ xs: [Int]) -> Int {
        var n = 0
        let nvalue = 1
        for x in xs {
            let value: Int
            switch x {
            case 0: continue // made
            default: value = x; n += value
            }
            n += nvalue
        }
        return n
    }
    func backticked(_ xs: [Int]) -> Int {
        var n = 0
        for x in xs {
            let `value`: Int
            switch x {
            case 0: continue // skipped
            default: `value` = x
            }
            n += value
        }
        return n
    }
    // The continues of loops inside a switch are not inside that switch
    func loopsInsideASwitch(_ xs: [Int], _ y: Int) -> Int {
        var n = 0
        for _ in 0..<2 {
            let value: Int
            switch y {
            case 0:
                for x in xs { if x == 0 { continue }; n += x } // made
                var i = 0
                while i < 2 { i += 1; if i == 1 { continue }; n += i } // made
                var j = 0
                repeat { j += 1; if j == 1 { continue }; n += j } while j < 2 // made
                value = 1
            default: value = 2
            }
            n += value
        }
        return n
    }
    // Names outside the closure, the nested function or the getter that holds the loop are other variables
    func loopInAClosure(_ xs: [Int]) -> Int {
        let total: Int
        var n = 0
        [1].forEach { total in
            for x in xs {
                switch x {
                case 0: continue // made
                default: n += x
                }
                n += total
            }
        }
        total = n
        return total
    }
    func loopInANestedFunction(_ xs: [Int]) -> Int {
        let total: Int
        func sum(_ total: Int) -> Int {
            var n = 0
            for x in xs {
                switch x {
                case 0: continue // made
                default: n += x
                }
                n += total
            }
            return n
        }
        total = sum(1)
        return total
    }
    func loopInAGetter(_ xs: [Int]) -> Int {
        let total: Int
        var sum: Int {
            var n = 0
            for x in xs {
                switch x {
                case 0: continue // made
                default: n += x
                }
                n += total
            }
            return n
        }
        total = 1
        return sum
    }
    // A statement after the loop is not after the switch
    func readAfterAFor(_ xs: [Int]) -> Int {
        let total: Int
        var n = 0
        for x in xs {
            switch x {
            case 0: continue // made
            default: n += x
            }
            n += 1
        }
        total = n
        return total
    }
    func readAfterAWhile(_ xs: [Int]) -> Int {
        let total: Int
        var n = 0
        var i = 0
        while i < xs.count {
            i += 1
            switch xs[i - 1] {
            case 0: continue // made
            default: n += 1
            }
            n += 1
        }
        total = n
        return total
    }
    func readAfterARepeat(_ xs: [Int]) -> Int {
        let total: Int
        var n = 0
        var i = 0
        repeat {
            i += 1
            switch i {
            case 1: continue // made
            default: n += 1
            }
            n += 1
        } while i < xs.count
        total = n
        return total
    }
    _ = Holder()
    print(load([.number(1), .open, .number(2), .close]), declaredBeforeTheLoop([0, 1]), assignedBeforeTheContinue([0, 2]),
          assignedAfterTheContinue([0, 3]), notReadAfterTheSwitch([0, 4]), readThroughABase([0, 5]), optionalVar([0, 6]),
          unwrappedVar([0, 7]), optionalSpelledOut([0, 8]), wrapped([0, 9]), assignedBeforeTheLoop([0, 10]),
          shadowedInTheCase([0, 11]), shadowedByThePattern([0, 12]), letAssignedAgain([0, 13]),
          letAssignedAgainInABranch([0, 14]), varAssignedAgain([0, 15]), readByShorthand([nil, 16]), readByACapture([0, 17]),
          readByALocalFunction([0, 18]), outerVariableAssigned([0, 19]), outerVar([0, 20]), insideIfConfig([0, 21]),
          declaredInsideIfConfig([0, 29]), backticked([0, 30]), wrappedWithoutADefault([0, 31]),
          hiddenOnlyInAnInactiveClause([0, 32]), letInOneClause([0, 33]), shadowedByAnIfVar([0, 34]),
          readByAComputedVariable([0, 35]), letAssignedAgainInATuple([0, 36]), readByAProjection([0, 37]), readInACatch([0, 38]),
          readInACatchAroundTheLoop([0, 39]), readAfterACatchAroundTheLoop([0, 40]),
          catchInsideTheLoop([0, 41]), letInTheFirstClause([0, 42]), letInAClauseOverAnOuterVar([0, 43]),
          initializedInnerHidesOuter([0, 44]), readByALocalFunctionInIfConfig([0, 45]),
          readByAComputedVariableInIfConfig([0, 46]), readByTheStorage([0, 48]),
          readsALongerName([0, 49]),
          loopsInsideASwitch([0, 22], 0), loopInAClosure([0, 23]), loopInANestedFunction([0, 24]), loopInAGetter([0, 25]),
          readAfterAFor([0, 26]), readAfterAWhile([0, 27]), readAfterARepeat([0, 28]))

    """

    /// The lines of the program with a `continue`, by their mark.
    static func marked(_ mark: String) -> [Int] {
        program.split(separator: "\n", omittingEmptySubsequences: false).enumerated()
            .filter { $0.element.contains("continue") && $0.element.hasSuffix("// \(mark)") }.map { $0.offset + 1 }
    }

    @Test func aContinueIsTurnedIntoBreakOnlyWhereTheFunctionStillCompiles() {
        let made = generate(Self.program, options: GeneratorOptions(operators: [.loopControl])).mutants
            .filter { $0.original == "continue" }.map(\.start.line)
        #expect(Self.marked("made").count == 20 && Self.marked("skipped").count == 25 && Self.marked("skipped-once").count == 7
            && Self.marked("cautious").count == 1)
        #expect(made == Self.marked("made"))
    }

    /// An operator declared in another file has no known precedence, so the assignment after the `switch` stays an
    /// unfolded sequence: its left side still counts as assigned, and the `let` would be assigned twice. (The compiler
    /// cannot check this in one file, which would declare the operator; the shape is `letAssignedAgain`'s.)
    @Test func aLetAssignedAgainThroughAnOperatorOfAnotherFileIsNotMadeTwice() {
        let source = """
        func f(_ xs: [Int]) -> String {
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
                label = "n" <~> "m"
                text += label
            }
            return text
        }
        """
        let made = generate(source, options: GeneratorOptions(operators: [.loopControl])).mutants.filter { $0.original == "continue" }
        #expect(made.isEmpty)
    }

    /// The compiler is the judge of the marks: each skipped `continue`, written as `break`, does not compile, and the
    /// mutants that are made compile, embedded together.
    @Test(.enabled(if: swiftcAvailable), .timeLimit(.minutes(5)))
    func theSkippedContinuesDoNotCompileAsBreakAndTheOthersDo() throws {
        try withTemporaryDirectory { directory in
            let original = try compileSwift(Self.program, in: directory, name: "original", arguments: ["-swift-version", "5"])
            try #require(original.status == 0, "the original must compile:\n\(original.output)")
            let expected = Self.marked("skipped").map { ($0, "before being initialized") }
                + Self.marked("skipped-once").map { ($0, "may only be initialized once") }
            func asBreak(_ line: Int) throws -> (status: Int32, output: String, executable: String) {
                var lines = Self.program.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
                lines[line - 1] = lines[line - 1].replacingOccurrences(of: "continue", with: "break")
                return try compileSwift(lines.joined(separator: "\n"), in: directory, name: "break\(line)", arguments: ["-swift-version", "5"])
            }
            for (line, message) in expected {
                let mutated = try asBreak(line)
                #expect(mutated.status != 0 && mutated.output.contains(message), "line \(line):\n\(mutated.output)")
            }
            for line in Self.marked("cautious") {
                let mutated = try asBreak(line)
                #expect(mutated.status == 0, "line \(line):\n\(mutated.output)")
            }
            let result = FileProcessor(options: GeneratorOptions(operators: [.loopControl])).process(source: Self.program, file: "main.swift", firstID: 0)
            expectValidInstrumentation(result)
            let instrumented = try compileSwift(result.instrumented, in: directory, name: "instrumented", arguments: ["-swift-version", "5"])
            #expect(instrumented.status == 0, "\(instrumented.output)")
        }
    }

    /// `continue` → `break` outside a `switch` leaves the loop. A `while` or `repeat` loop that nothing else leaves may
    /// never end for the compiler, and then the `break` reaches a point that was unreachable: the end of a function that
    /// returns a value, of an `init`, of a `guard`'s `else`, or an exit where a `defer` reads a variable (#675). Each
    /// `continue` says whether its mutant is made (`// made`) or not: `// skipped` (the `break` does not compile) or
    /// `// cautious` (the `break` would compile, but the check does not show it).
    static let fallingOffProgram = """
    struct Failure: Error {}
    func next(_ x: Int) throws -> Int { if x > 100 { throw Failure() }; return x + 1 }

    // The shape of #675
    func firstEven(_ values: [Int]) -> Int? {
        var index = 0
        while true {
            if index >= values.count { return nil }
            if values[index] % 2 != 0 {
                index += 1
                continue // skipped
            }
            return values[index]
        }
    }
    func inARepeat(_ values: [Int]) -> Int {
        var index = 0
        repeat {
            index += 1
            if index < values.count { continue } // skipped
            return index
        } while true
    }
    // The compiler folds more than `true`
    func foldedCondition(_ values: [Int]) -> Int {
        let forever = true
        var index = 0
        while forever {
            index += 1
            if index < values.count { continue } // skipped
            return index
        }
    }
    func comparedConstants(_ values: [Int]) -> Int {
        var index = 0
        while 1 < 2 {
            index += 1
            if index < values.count { continue } // skipped
            return index
        }
    }
    func neverReturning(_ values: [Int]) -> Never {
        var index = 0
        while true {
            index += 1
            if index < values.count { continue } // skipped
            fatalError("\\(index)")
        }
    }
    func aClosureThatReturnsAValue() -> ([Int]) -> Int {
        return { values in
            var index = 0
            while true {
                index += 1
                if index < values.count { continue } // skipped
                return index
            }
        }
    }
    struct Counter {
        var values: [Int]
        var firstLarge: Int {
            var index = 0
            while true {
                index += 1
                if values[index % values.count] < 10 { continue } // skipped
                return index
            }
        }
        var last = 0 {
            didSet {
                var index = 0
                while true {
                    index += 1
                    if index < last { continue } // made
                    return
                }
            }
        }
    }
    struct Limit {
        let value: Int
        init(_ values: [Int]) {
            var index = 0
            while true {
                index += 1
                if index < values.count { continue } // skipped
                value = index
                return
            }
        }
    }
    func onlyOneBranchLoops(_ values: [Int], _ flag: Bool) -> Int {
        if flag {
            var index = 0
            while true {
                index += 1
                if index < values.count { continue } // skipped
                return index
            }
        } else {
            return 0
        }
    }
    func insideADo(_ values: [Int]) -> Int {
        do {
            var index = 0
            while true {
                index = try next(index)
                if index < values.count { continue } // skipped
                return index
            }
        } catch {
            return -1
        }
    }
    func readByADefer(_ values: [Int]) {
        var found: Int
        defer { print(found) }
        var index = 0
        while true {
            index += 1
            if index < values.count { continue } // skipped
            found = index
            return
        }
    }
    func inTheElseOfAGuard(_ values: [Int]) {
        guard values.isEmpty else {
            var index = 0
            while true {
                index += 1
                if index < values.count { continue } // skipped
                return
            }
        }
    }
    func withABreak(_ values: [Int]) -> Int {
        var index = 0
        while true {
            index += 1
            if index > 50 { break }
            if index < values.count { continue } // made
            return index
        }
        return 0
    }
    func withALabeledBreak(_ values: [Int]) -> Int {
        var index = 0
        outer: while true {
            for value in values where value < 0 { break outer }
            index += 1
            if index < values.count { continue } // made
            return index
        }
        return 0
    }
    func inAFor(_ values: [Int]) -> Int {
        for value in values {
            if value % 2 != 0 { continue } // made
            return value
        }
        return 0
    }
    func returnsNothing(_ values: [Int]) {
        var index = 0
        while true {
            index += 1
            if index < values.count { continue } // made
            print(index)
            return
        }
    }
    func returnsVoid(_ values: [Int]) -> () {
        var index = 0
        while true {
            index += 1
            if index < values.count { continue } // made
            return
        }
    }
    func aClosureThatReturnsNothing(_ values: [Int]) {
        let work = {
            var index = 0
            while true {
                index += 1
                if index < values.count { continue } // made
                print(index)
                return
            }
        }
        work()
    }
    func followedByAReturn(_ values: [Int]) -> Int? {
        var index = 0
        while index < values.count {
            if values[index] % 2 != 0 {
                index += 1
                continue // made
            }
            return values[index]
        }
        return nil
    }
    func inANestedLoop(_ values: [Int]) -> Int {
        var total = 0
        while true {
            for value in values {
                if value < 0 { continue } // made
                total += value
            }
            return total
        }
    }
    func aVarNeverWritten(_ values: [Int]) -> Int {
        var forever = true
        var index = 0
        while forever {
            index += 1
            if index < values.count { continue } // skipped
            return index
        }
    }
    // A condition that reads a parameter or binds a value is not folded: the point after the loop is reachable already
    func boundByTheCondition(_ values: [Int]) {
        var iterator = values.makeIterator()
        defer { print("done") }
        while let value = iterator.next() {
            if value < 0 { continue } // made
            print(value)
        }
    }
    struct Total {
        var sum = 0
        let count: Int
        init(_ values: [Int]) {
            count = values.count
            var index = 0
            while index < values.count {
                index += 1
                if values[index - 1] < 0 { continue } // made
                sum += values[index - 1]
            }
        }
    }
    // Something after the loop at a higher level
    func readAfterTheBranch(_ values: [Int], _ flag: Bool) -> Int {
        let result: Int
        if flag {
            var index = 0
            while true {
                index += 1
                if index < values.count { continue } // skipped
                return index
            }
        } else {
            result = 5
        }
        return result
    }
    func returnsAfterTheBranch(_ values: [Int], _ flag: Bool) -> Int {
        if flag {
            var index = 0
            while true {
                index += 1
                if index < values.count { continue } // made
                return index
            }
        }
        return 0
    }
    func aFunctionAfterTheLoop(_ values: [Int]) -> Int {
        var index = 0
        while true {
            index += 1
            if index < values.count { continue } // skipped
            return index
        }
        func helper() {}
    }
    func aClosureThatOnlyThrows() -> () throws -> Int {
        let pick: () throws -> Int = {
            var index = 0
            while true {
                index += 1
                if index < 3 { continue } // skipped
                throw Failure()
            }
        }
        return pick
    }
    // A clause of an `#if` may not be compiled (here `DEBUG` is not set)
    func aBreakInsideIfConfig(_ values: [Int]) -> Int {
        var index = 0
        while true {
            #if DEBUG
            if index > 50 { break }
            #endif
            index += 1
            if index < values.count { continue } // skipped
            return index
        }
        #if DEBUG
        return -1
        #endif
    }
    // A continue inside a switch: the break leaves only the switch
    func inASwitch(_ values: [Int]) -> Int {
        var index = 0
        while true {
            index += 1
            switch index {
            case 1: continue // made
            default: break
            }
            return index + values.count
        }
    }
    // Which breaks leave the loop (a `defer` would otherwise make the mutant not made)
    func leftByABreak(_ values: [Int]) {
        defer { print("done") }
        var index = 0
        while true {
            index += 1
            if index > 50 { break }
            if index < values.count { continue } // made
            return
        }
    }
    func leftByALabeledBreak(_ values: [Int]) {
        defer { print("done") }
        var index = 0
        outer: while true {
            for value in values where value < 0 { break outer }
            index += 1
            if index < values.count { continue } // made
            return
        }
    }
    func breaksOfInnerStatements(_ values: [Int]) {
        var found: Int
        defer { print(found) }
        var index = 0
        while true {
            index += 1
            switch index {
            case 0: break
            default: print(index)
            }
            for value in values where value < 0 { break }
            inner: for value in values where value > 100 { break inner }
            while index > 100 { break }
            repeat { break } while index > 100
            if index < values.count { continue } // skipped
            found = index
            return
        }
    }
    // The end of an outer loop's body goes on with that loop
    func inAnOuterWhile(_ values: [Int]) -> Int {
        while true {
            var index = 0
            while true {
                index += 1
                if index < values.count { continue } // made
                return index
            }
        }
    }
    func inAnOuterRepeat(_ values: [Int]) -> Int {
        repeat {
            var index = 0
            while true {
                index += 1
                if index < values.count { continue } // made
                return index
            }
        } while true
    }
    struct Drain {
        let count: Int
        init(_ values: [Int]) {
            count = values.count
            for value in values {
                var index = 0
                while true {
                    index += 1
                    if index < value { continue } // made
                    return
                }
            }
        }
    }
    func aClosureWithATypeThatOnlyThrows() -> () throws -> Int {
        let pick = { () throws -> Int in
            var index = 0
            while true {
                index += 1
                if index < 3 { continue } // skipped
                throw Failure()
            }
        }
        return pick
    }
    func aVoidClosureThatStops() -> () -> Void {
        let stop = { () -> Void in
            var index = 0
            while true {
                index += 1
                if index < 3 { continue } // made
                fatalError()
            }
        }
        return stop
    }
    // Something after the loop at a higher level
    struct Chosen {
        let value: Int
        init(_ values: [Int], _ flag: Bool) {
            if flag {
                var index = 0
                while true {
                    index += 1
                    if index < values.count { continue } // skipped
                    value = index
                    return
                }
            } else {
                value = 0
            }
            print("chosen")
        }
    }
    struct Getter {
        var values: [Int]
        var firstOrZero: Int {
            if !values.isEmpty {
                var index = 0
                while true {
                    index += 1
                    if index < values.count { continue } // made
                    return index
                }
            }
            return 0
        }
        // The parameters of a subscript and the value of a setter
        subscript(limit: Int) -> Int {
            get { 0 }
            set {
                defer { print("done") }
                var index = 0
                while index < limit {
                    index += 1
                    if index % 2 == 0 { continue } // made
                    print(index)
                }
            }
        }
        var total: Int {
            get { 0 }
            set {
                defer { print("done") }
                var index = 0
                while index < newValue {
                    index += 1
                    if index % 2 == 0 { continue } // made
                    print(index)
                }
            }
        }
        func readsSelf() {
            defer { print("done") }
            var index = 0
            while index < self.values.count {
                index += 1
                if index % 2 == 0 { continue } // made
                print(index)
            }
        }
    }
    func assignedBeforeTheBranch(_ values: [Int], _ flag: Bool) -> Int {
        let result: Int
        result = 5
        if flag {
            var index = 0
            while true {
                index += 1
                if index < values.count { continue } // made
                return index
            }
        }
        return result
    }
    func followedInAGuard(_ values: [Int], _ flag: Bool) {
        guard values.isEmpty else {
            if flag {
                var index = 0
                while true {
                    index += 1
                    if index < values.count { continue } // made
                    return
                }
            }
            print("not empty")
            return
        }
    }
    func readUninitializedInAGuard(_ values: [Int], _ flag: Bool) {
        let result: Int
        guard values.isEmpty else {
            if flag {
                var index = 0
                while true {
                    index += 1
                    if index < values.count { continue } // skipped
                    return
                }
            } else {
                result = 1
            }
            print(result)
            return
        }
        result = 0
        print(result)
    }
    // A loop in an active clause of an `#if`
    func inAnActiveClause(_ values: [Int]) {
        var index = 0
        #if swift(>=5.0)
        while true {
            index += 1
            if index < values.count { continue } // made
            return
        }
        #endif
    }
    func readsAParameterInAnActiveClause(_ values: [Int]) {
        defer { print("done") }
        var index = 0
        #if swift(>=5.0)
        while index < values.count {
            index += 1
            if index % 2 == 0 { continue } // made
            print(index)
        }
        #endif
    }
    // Conditions that are not folded, and one that is
    func matchedByTheCondition(_ values: [Int?]) {
        var iterator = values.makeIterator()
        defer { print("done") }
        while case let value?? = iterator.next() {
            if value < 0 { continue } // made
            print(value)
        }
    }
    func readByTheRepeatCondition(_ values: [Int]) {
        defer { print("done") }
        var index = 0
        repeat {
            index += 1
            if index < 2 { continue } // made
            print(index)
        } while index < values.count
    }
    func aParameterHidden(_ values: [Int]) -> Int {
        let values = true
        var index = 0
        while values {
            index += 1
            if index < 3 { continue } // skipped
            return index
        }
    }
    func closureParameters() -> [(Int) -> Void] {
        let named: (Int) -> Void = { limit in
            defer { print("done") }
            var index = 0
            while index < limit {
                index += 1
                if index % 2 == 0 { continue } // made
                print(index)
            }
        }
        let typed = { (limit: Int) in
            defer { print("done") }
            var index = 0
            while index < limit {
                index += 1
                if index % 2 == 0 { continue } // made
                print(index)
            }
        }
        let anonymous: (Int) -> Void = {
            defer { print("done") }
            var index = 0
            while index < $0 {
                index += 1
                if index % 2 == 0 { continue } // made
                print(index)
            }
        }
        return [named, typed, anonymous]
    }
    // A local type cannot read the function's parameters: `limit` is its property, which the check does not follow
    func aPropertyNamedAsAParameter(_ limit: Int) {
        struct Local {
            var limit = 3
            var value: Int {
                get { 0 }
                set {
                    defer { print("done") }
                    var index = 0
                    while index < limit {
                        index += 1
                        if index % 2 == 0 { continue } // cautious
                        print(index)
                    }
                }
            }
        }
        _ = Local()
    }
    func insideAnOuterLoop(_ values: [Int]) -> Int {
        var total = 0
        for value in values {
            var index = 0
            while true {
                index += 1
                if index < value { continue } // made
                total += index
                break
            }
        }
        for value in values {
            var index = 0
            while true {
                index += 1
                if index < value { continue } // made
                total += index
                if total > 0 { return total }
            }
        }
        return total
    }

    """

    static func fallingOffMarked(_ mark: String) -> [Int] {
        fallingOffProgram.split(separator: "\n", omittingEmptySubsequences: false).enumerated()
            .filter { $0.element.contains("continue") && $0.element.hasSuffix("// \(mark)") }.map { $0.offset + 1 }
    }

    @Test func aContinueIsNotTurnedIntoABreakThatReachesAnUnreachableEnd() {
        let made = generate(Self.fallingOffProgram, options: GeneratorOptions(operators: [.loopControl])).mutants
            .filter { $0.original == "continue" }.map(\.start.line)
        #expect(Self.fallingOffMarked("made").count == 34 && Self.fallingOffMarked("skipped").count == 22
            && Self.fallingOffMarked("cautious").count == 1)
        #expect(made == Self.fallingOffMarked("made"))
    }

    /// The compiler is the judge: each skipped `continue`, written as `break`, does not compile, and the mutants that
    /// are made compile, embedded together.
    @Test(.enabled(if: swiftcAvailable), .timeLimit(.minutes(5)))
    func theSkippedContinuesThatReachAnUnreachableEndDoNotCompileAsBreak() throws {
        try withTemporaryDirectory { directory in
            let original = try compileSwift(Self.fallingOffProgram, in: directory, name: "original", arguments: ["-swift-version", "5"])
            try #require(original.status == 0, "the original must compile:\n\(original.output)")
            let messages = ["missing return", "missing call to another never-returning function",
                            "without initializing all stored properties", "before being initialized", "must not fall through"]
            func asBreak(_ line: Int) throws -> (status: Int32, output: String, executable: String) {
                var lines = Self.fallingOffProgram.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
                lines[line - 1] = lines[line - 1].replacingOccurrences(of: "continue", with: "break")
                return try compileSwift(lines.joined(separator: "\n"), in: directory, name: "break\(line)", arguments: ["-swift-version", "5"])
            }
            for line in Self.fallingOffMarked("skipped") {
                let mutated = try asBreak(line)
                #expect(mutated.status != 0 && messages.contains { mutated.output.contains($0) }, "line \(line):\n\(mutated.output)")
            }
            // Not made although its `break` compiles: the mark cannot hide a real failure
            for line in Self.fallingOffMarked("cautious") {
                let mutated = try asBreak(line)
                #expect(mutated.status == 0, "line \(line):\n\(mutated.output)")
            }
            let result = FileProcessor(options: GeneratorOptions(operators: [.loopControl])).process(source: Self.fallingOffProgram, file: "main.swift", firstID: 0)
            expectValidInstrumentation(result)
            let instrumented = try compileSwift(result.instrumented, in: directory, name: "instrumented", arguments: ["-swift-version", "5"])
            #expect(instrumented.status == 0, "\(instrumented.output)")
        }
    }
}
