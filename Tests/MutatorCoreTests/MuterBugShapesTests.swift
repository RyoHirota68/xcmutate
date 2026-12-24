import Foundation
@testable import MutatorCore
import Testing

/// The shapes of code behind bugs that Muter fixed in its release 17 (2026-11-25), checked on xcmutate: a ternary
/// whose else-expression is a comparison (Muter #308, #323), a call that is the implicit return value (#262, #265),
/// non-ASCII text before a mutated token (#257, #270), side effects in nested blocks and in `for` / `while` / `repeat`
/// bodies (#254, #303), and covered code after uncovered code (#324). The program is compiled and run: every switch,
/// turned on alone, must give the output of the program with that one change written in.
@Suite(.serialized) struct MuterBugShapesTests {
    static let program = """
    // コメント 🎌: non-ASCII text before the mutated tokens
    func calculateSth() -> Int { return 2 }
    func calculate() -> Int {
        calculateSth()
    }
    var computed: Int { calculateSth() }

    func elseIsComparison(_ f: Bool, _ c: Int, _ d: Int) -> Bool { f ? false : c < d }
    func bothAreComparisons(_ f: Bool, _ c: Int, _ d: Int) -> Bool { f ? c < d : c > d }
    func elseIsNilCoalescing(_ f: Bool, _ x: Int?, _ y: Int) -> Int { f ? y : x ?? 0 }
    func elseIsTernary(_ f: Bool, _ g: Bool) -> Int { f ? 1 : g ? 2 : 3 }
    func insideComparison(_ f: Bool, _ x: Int) -> Bool { x < (f ? 1 : 2) }
    func conditionIsComparison(_ a: Int, _ b: Int) -> Int { a == b ? 1 : 2 }

    func 判定(_ 値: Int) -> Bool { let 名前 = "表示する名前🎈"; return 名前.count > 0 && 値 > 1 }

    var log: [String] = []
    func record(_ s: String) { log.append(s) }
    func process(_ groups: [[String]]) {
        for group in groups {
            record("outer")
            for item in group {
                record("inner " + item)
            }
        }
        var i = 0
        while i < 2 {
            record("while \\(i)")
            i += 1
        }
        repeat {
            record("repeat")
        } while false
    }

    func pick(_ one: Bool, _ two: Bool) -> String {
        if one {
            return one ? "first" : "none"
        }
        return two ? "second" : "none"
    }

    print(calculate(), computed)
    print(elseIsComparison(true, 1, 2), elseIsComparison(false, 1, 2), bothAreComparisons(true, 1, 2), bothAreComparisons(false, 1, 2))
    print(elseIsNilCoalescing(true, nil, 3), elseIsNilCoalescing(false, 4, 3), elseIsTernary(true, true), elseIsTernary(false, true), elseIsTernary(false, false))
    print(insideComparison(true, 1), insideComparison(false, 1), conditionIsComparison(1, 1), conditionIsComparison(1, 2), 判定(2), 判定(0))
    process([["a", "b"], ["c"]])
    print(log)
    print(pick(false, true), pick(false, false))

    """

    static let file = "Prüfung_日本語.swift"

    static func line(_ text: String) -> Int {
        let lines = program.components(separatedBy: "\n")
        return (lines.firstIndex { $0.contains(text) } ?? -1) + 1
    }

    static func process() -> FileResult {
        FileProcessor(options: GeneratorOptions()).process(source: program, file: file, firstID: 0)
    }

    @Test func theMutantsOfTheShapesAreMade() {
        let result = Self.process()
        expectValidInstrumentation(result)
        let made = Set(result.mutants.map { "\($0.operator.rawValue) \($0.start.line)" })
        // The call that is the value of a body is left out with a reason, not removed
        #expect(result.ignored.filter { $0.reason == .implicitReturn }.map(\.start.line)
            == [Self.line("    calculateSth()"), Self.line("var computed")])
        for text in ["f ? false : c < d", "f ? c < d : c > d", "f ? y : x ?? 0", "f ? 1 : g ? 2 : 3", "x < (f ? 1 : 2)", "a == b ? 1 : 2",
                     "one ? \"first\"", "two ? \"second\""] {
            #expect(made.contains("ternary-swap \(Self.line(text))"), "no ternary-swap on the line of \(text)")
        }
        // Both nesting levels of the `for` loops, the `while` body and the `repeat` body
        for text in ["record(\"outer\")", "record(\"inner \" + item)", "record(\"while", "record(\"repeat\")"] {
            #expect(made.contains("side-effect-removal \(Self.line(text))"), "no side-effect-removal on the line of \(text)")
        }
        #expect(made.contains("logical-connector \(Self.line("名前.count > 0"))"))
        // Positions after the non-ASCII text are on the operator itself
        let connector = result.mutants.first { $0.operator == .logicalConnector }
        #expect(connector?.original == "&&")
    }

    @Test(.enabled(if: swiftcAvailable), .timeLimit(.minutes(10)))
    func everySwitchBehavesLikeTheMutationWrittenIn() async throws {
        try await withTemporaryDirectory { directory in
            let result = Self.process()
            let arguments = ["-swift-version", "5"]
            let original = try compileSwift(Self.program, in: directory, name: "Prüfung_original", arguments: arguments)
            try #require(original.status == 0, "the original must compile:\n\(original.output)")
            let instrumented = try compileSwift(result.instrumented, in: directory, name: "Prüfung_instrumented", arguments: arguments)
            try #require(instrumented.status == 0, "the instrumented program must compile:\n\(instrumented.output)")
            let before = try #require(runProcess(original.executable, []))
            let neutral = try #require(runProcess(instrumented.executable, []))
            #expect(neutral.output == before.output)

            // Each mutant's run with its switch on and its own program with the change written in (`m<ID>`) do not
            // depend on the other mutants': they run several at a time, and are checked below in the mutants' order
            let written = result.mutants.map { (id: $0.id, source: applySingle(Self.program, $0)) }
            let executable = instrumented.executable
            typealias Ran = (status: Int32, output: String)
            let outcomes = await concurrently(written) { mutant -> (viaSwitch: Ran?, single: Ran?, expected: Ran?) in
                let viaSwitch = runProcess(executable, [], environment: [Instrumenter.environmentVariable: String(mutant.id)])
                let file = directory.appendingPathComponent("m\(mutant.id).swift")
                let program = directory.appendingPathComponent("m\(mutant.id)").path
                guard (try? mutant.source.write(to: file, atomically: true, encoding: .utf8)) != nil else { return (viaSwitch, nil, nil) }
                let single = runSwiftc(arguments + ["-o", program, file.path])
                return (viaSwitch, single, single?.status == 0 ? runProcess(program, []) : nil)
            }
            var changed = 0
            for (mutant, (viaSwitch, single, expected)) in zip(result.mutants, outcomes) {
                let viaSwitch = try #require(viaSwitch, "mutant \(mutant.id): the instrumented program could not be started")
                let single = try #require(single, "mutant \(mutant.id): its source could not be written or swiftc not started")
                try #require(single.status == 0, "mutant \(mutant.id) written in does not compile:\n\(single.output)")
                let expected = try #require(expected, "mutant \(mutant.id): the program written in could not be started")
                #expect(viaSwitch.output == expected.output,
                        "mutant \(mutant.id) (\(mutant.operator.rawValue) on line \(mutant.start.line)) differs")
                if expected.output != before.output { changed += 1 }
            }
            #expect(changed >= result.mutants.count / 2)

            // Reach comes from the switches that a run evaluates, not from coverage regions: the ternary inside the
            // `if` that no call enters is not reached, the one on a later line is.
            let trace = directory.appendingPathComponent("reach.trace").path
            _ = runProcess(instrumented.executable, [], environment: [Instrumenter.traceEnvironmentVariable: trace])
            let reached = Set(try String(contentsOfFile: trace, encoding: .utf8).split(separator: "\n")
                .compactMap { $0.hasPrefix("R ") ? Int($0.dropFirst(2)) : nil })
            let swaps = result.mutants.filter { $0.operator == .ternarySwap }
            let inside = try #require(swaps.first { $0.start.line == Self.line("one ? \"first\"") })
            let after = try #require(swaps.first { $0.start.line == Self.line("two ? \"second\"") })
            #expect(!reached.contains(inside.id))
            #expect(reached.contains(after.id))
        }
    }
}
