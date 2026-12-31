import Foundation
@testable import MutatorCore
@testable import MutatorRunner
import Testing

@Suite("Regressions of early defects, and the operators added with them")
struct DefectRegressionTests {
    // MARK: 判定（純粋関数）

    static func summary(failed: Int, total: Int = 3, message: String = "XCTAssertEqual failed") -> TestSummary {
        TestSummary(result: failed > 0 ? "Failed" : "Passed", totalTestCount: total, passedTests: total - failed,
                    failedTests: failed, skippedTests: 0, expectedFailures: 0,
                    failures: (0..<failed).map { .init(test: "T/test\($0)()", message: message) })
    }

    @Test(arguments: [
        // (終了コード, タイムアウト, 要約, 有効化, 期待)
        (Int32(0), false, summary(failed: 0), true, MutantStatus.survived),
        (0, false, summary(failed: 0), false, .notActivated),
        (65, false, summary(failed: 1), true, .killed),
        (65, false, summary(failed: 1, message: "Crash: SampleApp at f()"), true, .crash),
        (65, false, summary(failed: 1), false, .runnerError),
        (15, true, nil, true, .timeout),
        (15, true, nil, false, .runnerError),       // 有効化される前のタイムアウトは検出に数えない
        (65, false, nil, true, .runnerError),        // xcresult が無い
        (0, false, summary(failed: 0, total: 0), true, .runnerError),  // テストが1件も動かない
        (70, false, nil, false, .runnerError),
    ] as [(Int32, Bool, TestSummary?, Bool, MutantStatus)])
    func classify(exit: Int32, timedOut: Bool, summary: TestSummary?, activated: Bool, expected: MutantStatus) {
        let result = Judgement.classify(exitStatus: exit, timedOut: timedOut, summary: summary, activated: activated,
                                        timeout: 60, logText: "")
        #expect(result.status == expected)
        if expected == .killed || expected == .crash { #expect(result.killedBy == ["T/test0()"]) }
    }

    /// A run that ended without test results says why when its log names a known failure of the runner.
    @Test func theLogSaysWhyARunnerFailed() {
        let log = "Testing started\nUnable to boot the Simulator.\n** TEST FAILED **\n"
        #expect(RunnerErrorPatterns.match(in: log) == "Unable to boot")
        let result = Judgement.classify(exitStatus: 65, timedOut: false, summary: nil, activated: true, timeout: 60, logText: log)
        #expect(result.status == .runnerError)
        #expect(result.detail == "Unable to boot")
        #expect(RunnerErrorPatterns.match(in: "Testing started\n** TEST FAILED **\n") == nil)
    }

    // MARK: Optional チェーン

    @Test func normalizationInsideOptionalChainKeepsTheChain() throws {
        let source = """
        struct User { var name: String }
        func a(_ u: User?) -> Bool? { u?.name.lowercased().hasPrefix("a") }
        func b(_ u: User?) -> Int? { u?.name.uppercased().hashValue }
        func c(_ s: String?) -> Bool { s?.lowercased() == "x" }

        """
        let result = process(source, options: GeneratorOptions(operators: [.normalizationRemoval]))
        expectValidInstrumentation(result)
        #expect(result.mutants.map(\.mutatedExpression) == ["u?.name.hasPrefix(\"a\")", "u?.name.hashValue", "s"])
        #expect(result.instrumented.contains("(__xcmutate.isOn(0) ? (u?.name.hasPrefix(\"a\")) : (u?.name.lowercased().hasPrefix(\"a\")))"))
    }

    @Test func regionInsideOptionalChainIsExcluded() {
        // 範囲を括弧で包むとチェーンが切れる候補は作らない（今の演算子では normalization 以外に起きないことの確認も兼ねる）
        let source = "func f(_ u: [String]?) -> Int? { u?.first?.lowercased().count }\n"
        let ms = generate(source, options: GeneratorOptions()).mutants
        #expect(ms.allSatisfy { !$0.originalExpression.hasSuffix(".lowercased()") || $0.operator != .normalizationRemoval })
        let r = process(source, options: GeneratorOptions())
        expectValidInstrumentation(r)
    }

    // MARK: 文の削除と同じ範囲

    @Test func statementAndExpressionWithTheSameRangeDoNotCrash() {
        let source = "func f(_ s: String) {\n    s.lowercased()\n}\n"
        let result = process(source, options: GeneratorOptions())
        expectValidInstrumentation(result)
        #expect(result.mutants.map(\.operator) == [.sideEffectRemoval])
        #expect(generate(source, options: GeneratorOptions()).ignored.map(\.reason) == [.sameRangeAsStatement])
    }

    // MARK: 差分と上限

    @Test func diffIsAppliedBeforeTheLimit() throws {
        let source = """
        func ok(_ a: Int, _ b: Int, _ c: Int, _ d: Int) -> Bool {
            return a > 0
                && b > 0
                && c > 0
                && d > 0
                && a < 100
                && b < 100
                && c < 100
                && d < 200
        }

        """
        let options = GeneratorOptions(maxSwitchesPerExpression: 8, operators: [.boundary, .logicalConnector])
        let changed = FileProcessor(options: options).process(source: source, file: "F.swift", firstID: 0, changedLines: [9...9])
        #expect(Set(changed.mutants.map(\.original)) == ["&&", "<"])
        // 差分が無いときも、比較と && → || の両方が残る（種類が偏らない）
        let all = generate(source, options: options)
        let kept = Dictionary(grouping: all.mutants, by: \.operator).mapValues(\.count)
        #expect(kept[.boundary] == 4)
        #expect(kept[.logicalConnector] == 4)
    }

    // MARK: break → continue の等価な形

    @Test func equivalentBreakInSwitchIsSkipped() {
        let source = """
        enum K { case a, b }
        func f(_ xs: [K]) -> Int {
            var n = 0
            for x in xs {
                switch x {
                case .a: break
                case .b: n += 1
                }
            }
            for x in xs {
                switch x { case .a: break; case .b: n += 2 }
                n += 1
            }
            return n
        }

        """
        let ms = generate(source, options: GeneratorOptions(operators: [.loopControl])).mutants
        #expect(ms.map(\.start.line) == [11])
    }

    // MARK: コンパイルできない候補

    @Test func compileErrorCandidatesAreNotCreated() {
        let source = """
        @available(macOS 13, *)
        public struct L { @backDeployed(before: macOS 14) public func over(_ a: Int) -> Bool { a > 10 } }
        func kind(_ n: Int) -> String {
            return switch n { case 0: "zero"; default: "pos" }
        }
        @discardableResult func compute() -> Int { 1 }
        func g(_ c: Bool) -> Int {
            let x = if c { compute() } else { 0 }
            return x
        }

        """
        let r = generate(source, options: GeneratorOptions())
        #expect(!r.mutants.contains { $0.operator == .returnValue && $0.originalExpression.hasPrefix("switch") })
        #expect(!r.mutants.contains { $0.operator == .sideEffectRemoval && $0.original == "compute()" })
        #expect(r.ignored.contains { $0.reason == .inlinableBody })
    }

    // MARK: 新しい演算子

    @Test func newOperators() {
        let source = """
        final class VM {
            var items: [Int] = []
            var isAdmin: Bool { items.contains(1) }
            func canEdit(_ id: Int) -> Bool {
                guard isAdmin else { return false }
                if items.isEmpty, id > 0 { return false }
                return items.contains(id)
            }
            func total() -> Int { items.count * 2 + 1 }
            func both(_ a: Bool, _ b: Bool) -> Bool { a && b || false }
            func clamp(_ x: Int) -> Int { min(max(x, 0), 10) }
            func name(_ s: String?) -> String { s ?? "none" }
            func n(_ s: Int?) -> Int { s ?? 0 }
            func label(_ s: String?) -> String { "x" + (s ?? "") }
        }

        """
        let ops: Set<MutationOperator> = [.conditionNegation, .returnNegation, .operandRemoval, .arithmetic, .nilCoalescingDefault, .minMax]
        let ms = generate(source, options: GeneratorOptions(operators: ops)).mutants
        let byOp = Dictionary(grouping: ms, by: \.operator).mapValues { $0.map(\.mutatedExpression) }
        #expect(byOp[.conditionNegation] == ["!(isAdmin)", "!(items.isEmpty)"])
        #expect(byOp[.returnNegation] == ["!(items.contains(1))", "!(items.contains(id))"])
        // `(a && b) || false` の左（`a && b` → false）と、`a && b` の a・b（→ true）。リテラルの `false` は外さない
        #expect(byOp[.operandRemoval]?.sorted() == ["false", "true", "true"])
        #expect(byOp[.arithmetic]?.count == 2)  // `*` と `+`。文字列の `+` は作らない
        #expect(byOp[.nilCoalescingDefault] == ["\"\"", "1", "\"mutated\""])
        #expect(byOp[.minMax] == ["max(max(x, 0), 10)", "min(x, 0)"])
        let result = process(source, options: GeneratorOptions(operators: ops))
        expectValidInstrumentation(result)
    }


    // MARK: what counts as a crash (#640)

    static func failures(_ failures: [TestSummary.Failure], total: Int) -> TestSummary {
        let failed = Set(failures.map(\.test)).count
        return TestSummary(result: "Failed", totalTestCount: total, passedTests: total - failed, failedTests: failed, skippedTests: 0,
                           expectedFailures: 0, failures: failures)
    }

    static func judged(_ summary: TestSummary, activated: Bool = true) -> Judgement.Result {
        Judgement.classify(exitStatus: 65, timedOut: false, summary: summary, activated: activated, timeout: 60, runnerErrorPattern: nil,
                           baseline: BaselineEvidence(testCount: 3, passedTests: 3, skippedTests: 0))
    }

    /// A test's message that speaks of a crash is an ordinary failure: with fewer tests than the baseline it is not
    /// judged, with as many it is Killed. Only the runner's record of a crash waives the count, and never the
    /// activation record.
    @Test func wordsOfACrashInATestsMessageDoNotWaiveTheCountOfTests() throws {
        for message in ["XCTAssertEqual failed - crash count", "XCTAssertEqual failed: (\"1\") is not equal to (\"2\") - exited with status 2",
                        "Issue recorded: Test crashed with signal segv.", "failed - Crash: xctest",
                        // A process that called `exit` did not crash: Xcode names the test, as for any other failure
                        "The test runner exited with code 1 before finishing running tests.",
                        "App (1234) encountered an error (The test runner exited with code 1 before finishing running tests.)"] {
            let fewer = Self.judged(Self.failures([.init(test: "T/a()", message: message)], total: 2))
            #expect(fewer.status == .runnerError, "\(message)")
            #expect(fewer.detail?.contains("2 tests ran, the baseline ran 3") == true, "\(message)")
            let same = Self.judged(Self.failures([.init(test: "T/a()", message: message)], total: 3))
            #expect(same.status == .killed, "\(message)")
            #expect(same.killedBy == ["T/a()"])
        }
        // What the runners write for a crash
        for crash in [TestSummary.Failure(test: "T/a()", message: "Crash: xctest"),
                      .init(test: "T/a()", message: "Test crashed with signal segv."),
                      .init(test: "T/a()", message: "App (1234) encountered an error (Crash: App at f())"),
                      .init(test: "T/a()", message: "crashed: the test process exited with an unexpected signal", crashed: true)] {
            #expect(Self.judged(Self.failures([crash], total: 2)).status == .crash, "\(crash.message)")
            #expect(Self.judged(Self.failures([crash], total: 2), activated: false).status == .runnerError, "\(crash.message)")
        }
        // `swift test` prints a test's message as it is: a message that begins like a runner's record is still the test's
        let swiftPM = SwiftPMResults.summary(xctest: [.init(classname: "LogicKitTests.T", name: "testA", failure: "crashed: the count went down", skipped: false)],
                                             crashedXCTests: [], testing: URL(fileURLWithPath: "/nonexistent/testing.xml"), log: "")
        let failures = try #require(swiftPM?.failures)
        #expect(failures.map(\.crashed) == [false])
        #expect(swiftPM?.hasCrash == false)
        #expect(Self.judged(Self.failures(failures, total: 2)).status == .runnerError)
        // A host's message is read only from its beginning: what a test writes before a quote is never a host's name
        #expect(!TestSummary.Failure.runnerRecordsACrash(test: "T/a()", message: "failed - App (12) encountered an error (Crash: App)"))
        #expect(!TestSummary.Failure.runnerRecordsACrash(test: "T/a()", message: "XCTAssertTrue failed - App (12) encountered an error (Crash: App)"))
        #expect(!TestSummary.Failure.runnerRecordsACrash(test: "T/a()", message: "XCTAssertTrue failed: App (12) encountered an error, crash"))
        #expect(!TestSummary.Failure.runnerRecordsACrash(test: "T/a()", message: "Issue recorded: App (12) encountered an error (Crash: App)"))
        #expect(!TestSummary.Failure.runnerRecordsACrash(test: "T/a()", message: "App (12) encountered an error (no restart)"))
        #expect(TestSummary.Failure.runnerRecordsACrash(test: "T/a()", message: "My-App (12) encountered an error (Early unexpected exit)"))
        #expect(TestSummary.Failure.runnerRecordsACrash(test: "T/a()", message: "Shop - Dev (4321) encountered an error (Crash: Shop - Dev at f())"))

        // Each word alone, in the host's form and in an entry for the host
        for words in ["Crash: App", "Early unexpected exit", "Exception: signal 6"] {
            #expect(TestSummary.Failure.runnerRecordsACrash(test: "T/a()", message: "App (12) encountered an error (\(words))"), "\(words)")
            #expect(TestSummary.Failure.runnerRecordsACrash(test: "App (12) encountered an error", message: words), "\(words)")
        }
        // An entry for the host whose text speaks of the process
        #expect(TestSummary.Failure.runnerRecordsACrash(test: "App (12) encountered an error", message: "Early unexpected exit, operation never finished bootstrapping"))
        #expect(!TestSummary.Failure.runnerRecordsACrash(test: "App (12) encountered an error", message: "The test runner exited with code 1"))
        #expect(!TestSummary.Failure.runnerRecordsACrash(test: "App (12) encountered an error", message: "the host ended unexpectedly"))
    }

    /// A failure that `swift test` counted outside a suite's tests (in its `setUp()`) is not a crash, whatever its
    /// message says.
    @Test func aFailureOutsideTheTestsIsNotACrash() throws {
        let log = "/src/T.swift:3: error: T : crashed: the setup found a crash count\n"
        let summary = try #require(SwiftPMResults.summary(console: .complete([.init(classname: "LogicKitTests.T", name: "testA", failure: nil, skipped: false)], outside: ["T"]),
                                                          testing: URL(fileURLWithPath: "/nonexistent/testing.xml"), log: log))
        #expect(summary.failures.map(\.message) == ["outside its tests: crashed: the setup found a crash count"])
        #expect(summary.failures.map(\.crashed) == [false])
        #expect(!summary.hasCrash)
    }

    /// Two failures are equal only when each of what they say is: the test, the message, the target, whether the
    /// target is in the test's name, and whether it is a crash. A summary without `crashed` equals one whose field
    /// says what its text is read as.
    @Test func failuresAreEqualOnlyWhenEachPartIs() {
        typealias Failure = TestSummary.Failure
        let base = Failure(test: "T/a()", message: "XCTAssertTrue failed", target: "Unit", targetInTest: nil, crashed: false)
        #expect(base == Failure(test: "T/a()", message: "XCTAssertTrue failed", target: "Unit"))
        #expect(base != Failure(test: "T/b()", message: "XCTAssertTrue failed", target: "Unit", crashed: false))
        #expect(base != Failure(test: "T/a()", message: "XCTAssertEqual failed", target: "Unit", crashed: false))
        #expect(base != Failure(test: "T/a()", message: "XCTAssertTrue failed", target: "Other", crashed: false))
        #expect(base != Failure(test: "T/a()", message: "XCTAssertTrue failed", target: "Unit", targetInTest: true, crashed: false))
        #expect(base != Failure(test: "T/a()", message: "XCTAssertTrue failed", target: "Unit", crashed: true))
        #expect(Failure(test: "T/a()", message: "Crash: xctest", crashed: true) == Failure(test: "T/a()", message: "Crash: xctest"))
        #expect(Failure(test: "T/a()", message: "Crash: xctest", crashed: false) != Failure(test: "T/a()", message: "Crash: xctest"))
    }

    /// With a crash and assertions in one run, only the test that crashed is named, with its target; an entry for the
    /// host names no test.
    @Test func aCrashBesideAssertionsNamesOnlyTheTestThatCrashed() {
        let mixed = Self.failures([.init(test: "A/a()", message: "XCTAssertEqual failed - crash count", target: "UnitA"),
                                   .init(test: "B/b()", message: "Crash: xctest", target: "UnitB"),
                                   .init(test: "C/c()", message: "Issue recorded: Crash: xctest", target: "UnitB")], total: 2)
        let result = Self.judged(mixed)
        #expect(result.status == .crash)
        #expect(result.killedBy == ["B/b()"])
        #expect(result.detail == "B/b(): Crash: xctest")
        let observation = MutantObservation(key: "k", id: 1, attempt: 1, exitStatus: 65, timedOut: false, summary: mixed, activated: true,
                                            runnerErrorPattern: nil, durationSeconds: 1, timeoutSeconds: 60)
        #expect(MutantExecutor.inTargets(result.killedBy, [observation]) == ["UnitB/B/b()"])
        #expect(mixed.failures.filter(MutantExecutor.isCrashOfTheProcess).map(\.test) == ["B/b()"])
        let hostOnly = Self.judged(Self.failures([.init(test: "App (12) encountered an error", message: "Test crashed with signal segv."),
                                                  .init(test: "A/a()", message: "XCTAssertEqual failed - crash count")], total: 2))
        #expect(hostOnly.status == .crash)
        #expect(hostOnly.killedBy.isEmpty)
    }

    /// A result bundle of Xcode 27.2 for a package whose tests crash, call `exit(1)` and quote the words of a crash:
    /// only the test whose process crashed is a crash, not the one whose process exited. Xcode 26.2 writes
    /// `Test crashed with signal abrt.` (or `trap.`) for the crash, and the same text for the exit.
    @Test func aResultBundleMarksOnlyTheRunnersRecordOfACrash() throws {
        let json = #"""
        {"result": "Failed", "totalTestCount": 7, "passedTests": 2, "failedTests": 5, "skippedTests": 0, "expectedFailures": 0, "testFailures": [
          {"failureText": "Issue recorded: Crash: xctest", "targetName": "KTests", "testIdentifierString": "DSuite/recordQuote()"},
          {"failureText": "Issue recorded: Test crashed with signal segv.", "targetName": "KTests", "testIdentifierString": "DSuite/recordSignal()"},
          {"failureText": "XCTAssertEqual failed: (\"1\") is not equal to (\"2\") - crash count exited with signal 11", "targetName": "KTests", "testIdentifierString": "ATests/testAssertCrash()"},
          {"failureText": "Crash: xctest", "targetName": "KTests", "testIdentifierString": "BTests/testCrash()"},
          {"failureText": "failed - Crash: xctest", "targetName": "KTests", "testIdentifierString": "CTests/testFailQuote()"},
          {"failureText": "The test runner exited with code 1 before finishing running tests. This may be due to your code calling 'exit', consider adding a symbolic breakpoint on 'exit' to debug.", "targetName": "KTests", "testIdentifierString": "ETests/testExit()"},
          {"failureText": "failed - The test runner exited with code 1", "targetName": "KTests", "testIdentifierString": "CTests/testExitQuote()"},
          {"failureText": "Test crashed with signal trap.", "targetName": "KTests", "testIdentifierString": "FTests/testIndex()"}]}
        """#
        let object = try #require(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        let summary = TestSummary.summary(resultBundle: object)
        #expect(summary.failures.filter(\.isCrash).map(\.test) == ["BTests/testCrash()", "FTests/testIndex()"])
        #expect(summary.failures.allSatisfy { $0.crashed != nil })
        #expect(summary.detection.tests == ["BTests/testCrash()", "FTests/testIndex()"])
    }

    /// The field goes through the journal, and a summary of an earlier version without it gives the same verdict
    /// and the same tests with their targets.
    @Test func whatACrashIsStaysTheSameThroughTheJournal() throws {
        let fresh = Self.failures([.init(test: "A/a()", message: "XCTAssertEqual failed - crash count", target: "UnitA", crashed: false),
                                   .init(test: "B/b()", message: "Crash: xctest", target: "UnitB", crashed: true),
                                   .init(test: "S/c()", message: "crashed: the count went down", target: "UnitS", crashed: false)], total: 2)
        let observation = MutantObservation(key: "k", id: 1, attempt: 1, exitStatus: 65, timedOut: false, summary: fresh, activated: true,
                                            runnerErrorPattern: nil, durationSeconds: 1, timeoutSeconds: 60)
        let baseline = BaselineEvidence(testCount: 3, passedTests: 3, skippedTests: 0)
        let data = try JSONEncoder().encode(observation)
        let resumed = try JSONDecoder().decode(MutantObservation.self, from: data)
        #expect(resumed.summary?.failures.map(\.crashed) == [false, true, false])
        #expect(Judgement.classify(resumed, baseline: baseline) == Judgement.classify(observation, baseline: baseline))
        #expect(Judgement.classify(resumed, baseline: baseline).killedBy == ["B/b()"])
        #expect(MutantExecutor.inTargets(["B/b()"], [resumed]) == ["UnitB/B/b()"])
        // An earlier version wrote no field: its result bundle's texts are read the same way
        var old = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        var summary = try #require(old["summary"] as? [String: Any])
        summary["failures"] = (summary["failures"] as? [[String: Any]] ?? []).prefix(2).map { f in var f = f; f["crashed"] = nil; return f }
        old["summary"] = summary
        let earlier = try JSONDecoder().decode(MutantObservation.self, from: try JSONSerialization.data(withJSONObject: old))
        #expect(earlier.summary?.failures.map(\.crashed) == [nil, nil])
        #expect(earlier.summary?.failures.map(\.isCrash) == [false, true])
        let earlierResult = Judgement.classify(earlier, baseline: baseline)
        #expect(earlierResult.status == .crash)
        #expect(earlierResult.killedBy == ["B/b()"])
        #expect(MutantExecutor.inTargets(earlierResult.killedBy, [earlier]) == ["UnitB/B/b()"])
    }
}
