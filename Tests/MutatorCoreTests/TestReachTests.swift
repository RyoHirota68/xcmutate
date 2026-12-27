import Foundation
@testable import MutatorCore
@testable import MutatorRunner
import Testing

@Suite("Tests that reach each mutant")
struct TestReachTests {
    /// What the trace file looks like on the simulator (XCTest relays lines with a barrier token).
    static let trace = """
    \(Instrumenter.testTraceMarker) R 9
    Test Case '-[AppTests.CartTests testTotal]' started.

    \(Instrumenter.testTraceMarker) R 1

    \(Instrumenter.testTraceMarker) R 2
    Test Case '-[AppTests.CartTests testTotal]' passed (0.001 seconds).
    Test Case '-[AppTests.CartTests testEmpty]' started.

    \(Instrumenter.testTraceMarker) R 1
    /src/CartTests.swift:9: error: -[AppTests.CartTests testEmpty] : XCTAssertEqual failed
    Test Case '-[AppTests.CartTests testEmpty]' failed (0.002 seconds).
    Test Suite 'CartTests' passed at 2026-11-20 10:00:00.000.

    \(Instrumenter.testTraceMarker) R 8
    XCTestOutputBarrier◇ Test run started.
    XCTestOutputBarrier◇ Suite Price rules started.
    XCTestOutputBarrier◇ Test 割引は合計から引く started.
    XCTestOutputBarrier
    \(Instrumenter.testTraceMarker) R 2

    \(Instrumenter.testTraceMarker) R 3
    ✔ Test 割引は合計から引く passed after 0.001 seconds.
    XCTestOutputBarrier◇ Test rounding(value:) started.
    XCTestOutputBarrier\u{200B}XCTestOutputBarrier◇ Test case passing 1 argument value → 1 to rounding(value:) started.

    \(Instrumenter.testTraceMarker) R 4
    ✘ Test rounding(value:) recorded an issue at PriceTests.swift:9:5: Expectation failed
    ✔ Test case passing 1 argument value → 1 to rounding(value:) passed after 0.001 seconds.
    XCTestOutputBarrier\u{200B}XCTestOutputBarrier◇ Test case passing 1 argument value → 2 to rounding(value:) started.
    ✘ Test rounding(value:) with 2 test cases failed after 0.002 seconds with 1 issue.
    XCTestOutputBarrier◇ Test known() started.
    ━ Test known() recorded a known issue at PriceTests.swift:20:5: Issue recorded
    ━ Test known() passed after 0.001 seconds with 1 known issue.
    XCTestOutputBarrier✔ Suite Price rules passed after 0.005 seconds.
    XCTestOutputBarrier◇ Test freeFunction() started.

    \(Instrumenter.testTraceMarker) R 5
    ✔ Test freeFunction() passed after 0.001 seconds.
    some log line R 77
    """

    @Test func reachIsAttributedToTheRunningTest() {
        let reach = TestReach.parse(Self.trace)
        #expect(reach.reliable)
        #expect(reach.reached == [1, 2, 3, 4, 5, 8, 9])
        #expect(reach.suites[1] == ["CartTests"])
        #expect(reach.suites[2] == ["CartTests", "Price rules"])
        #expect(reach.suites[3] == ["Price rules"])
        #expect(reach.suites[4] == ["Price rules"])
        #expect(reach.tests[1] == ["CartTests/testTotal", "CartTests/testEmpty"])
        #expect(reach.tests[2] == ["CartTests/testTotal", "Price rules/割引は合計から引く"])
        #expect(reach.tests[4] == ["Price rules/rounding(value:)"])
        // Before a test start, between tests, and in a Swift Testing test outside any suite:
        // not attributable, so these mutants are run against everything.
        #expect(reach.outside == [5, 8, 9])
    }

    /// The redirect starts inside the first test that evaluates a switch, so the start lines of that test and of
    /// its suite are missing. The records at the head of the file belong to the test whose end comes first.
    @Test func theTestThatWasRunningWhenTheRedirectStartedIsRecovered() {
        let swiftTesting = """

        \(Instrumenter.testTraceMarker) R 1

        \(Instrumenter.testTraceMarker) R 2
        ✔ Test "空の入力は .none を返す" passed after 0.002 seconds.
        ◇ Test "second" started.
        \(Instrumenter.testTraceMarker) R 2
        ◇ Test case passing 1 argument code → "✔ Test "second" with 2 test cases passed after 0.001 seconds.
        ◇ Test third() started.
        \(Instrumenter.testTraceMarker) R 3
        ➜ Test "device only" skipped: "not on the simulator"
        ✔ Test third() passed after 0.001 seconds.
        ✔ Suite "Checker Tests" passed after 0.025 seconds.
        ◇ Suite OtherTests started.
        ◇ Test other() started.
        \(Instrumenter.testTraceMarker) R 3
        ✔ Test other() passed after 0.001 seconds.
        ✔ Suite OtherTests passed after 0.001 seconds.
        """
        let reach = TestReach.parse(swiftTesting)
        #expect(reach.reliable)
        #expect(reach.outside.isEmpty)
        #expect(reach.suites[1] == ["Checker Tests"])
        #expect(reach.tests[1] == ["Checker Tests/空の入力は .none を返す"])
        // The suite is known only once its end line arrives; the tests that ran before that are attributed then.
        #expect(reach.suites[2] == ["Checker Tests"])
        #expect(reach.tests[2] == ["Checker Tests/空の入力は .none を返す", "Checker Tests/second"])
        #expect(reach.suites[3] == ["Checker Tests", "OtherTests"])

        let xcTest = """
        \(Instrumenter.testTraceMarker) R 7
        Test Case '-[AppTests.CartTests testTotal]' passed (0.001 seconds).
        Test Case '-[AppTests.CartTests testEmpty]' started.
        \(Instrumenter.testTraceMarker) R 8
        Test Case '-[AppTests.CartTests testEmpty]' passed (0.001 seconds).
        """
        let recovered = TestReach.parse(xcTest)
        #expect(recovered.tests[7] == ["CartTests/testTotal"])
        #expect(recovered.outside.isEmpty)

        // Reached while the app was launching: the test runner announces itself afterwards, so nothing is recovered.
        let launch = """
        \(Instrumenter.testTraceMarker) R 7
        Test Suite 'All tests' started at 2026-11-20 10:00:00.000.
        Test Case '-[AppTests.CartTests testTotal]' started.
        Test Case '-[AppTests.CartTests testTotal]' passed (0.001 seconds).
        """
        #expect(TestReach.parse(launch).outside == [7])
        #expect(TestReach.parse(launch).suites[7] == nil)
    }

    @Test func overlappingSwiftTestingTestsMakeTheTraceUnreliable() {
        let parallel = """
        ◇ Suite A started.
        ◇ Test one() started.
        ◇ Test two() started.
        \(Instrumenter.testTraceMarker) R 1
        ✔ Test one() passed after 0.001 seconds.
        ✔ Test two() passed after 0.001 seconds.
        ✔ Suite A passed after 0.002 seconds.
        """
        #expect(!TestReach.parse(parallel).reliable)
    }

    static var tree: [String: Any] { [
        "testNodes": [[
            "nodeType": "Test Plan", "name": "App",
            "children": [[
                "nodeType": "Unit test bundle", "name": "AppTests",
                "children": [
                    ["nodeType": "Test Suite", "name": "CartTests", "children": [
                        ["nodeType": "Test Case", "name": "testTotal()", "nodeIdentifier": "CartTests/testTotal()"],
                        ["nodeType": "Test Case", "name": "testEmpty()", "nodeIdentifier": "CartTests/testEmpty()"],
                    ]],
                    ["nodeType": "Test Suite", "name": "Price rules", "children": [
                        ["nodeType": "Test Case", "name": "割引は合計から引く", "nodeIdentifier": "PriceTests/discount()"],
                        ["nodeType": "Test Case", "name": "rounding(value:)", "nodeIdentifier": "PriceTests/rounding(value:)", "children": [
                            ["nodeType": "Arguments", "name": "1"],
                        ]],
                    ]],
                    ["nodeType": "Test Case", "name": "freeFunction()", "nodeIdentifier": "freeFunction()"],
                ],
            ]],
        ]],
    ] }

    @Test func suitesAreMappedFromDisplayNamesToIdentifiers() {
        let suites = TestSuiteInfo.parse(Self.tree)
        #expect(suites.map(\.name) == ["CartTests", "Price rules", ""])
        #expect(suites.map(\.identifier) == ["CartTests", "PriceTests", ""])
        #expect(suites.map(\.testCount) == [2, 2, 1])
        #expect(suites[1].onlyTestingIdentifier == "AppTests/PriceTests")
    }

    @Test func selectionNarrowsOnlyWhenItIsCertain() {
        let reach = TestReach.parse(Self.trace)
        let suites = TestSuiteInfo.parse(Self.tree)
        let selector = ReachSelector(reach: reach, suites: suites, totalTestCount: 5)
        #expect(selector.usable)
        #expect(selector.selection(for: 1)?.onlyTesting == ["AppTests/CartTests"])
        #expect(selector.selection(for: 1)?.testCount == 2)
        #expect(selector.selection(for: 2)?.onlyTesting == ["AppTests/CartTests", "AppTests/PriceTests"])
        #expect(selector.selection(for: 2)?.testCount == 4)
        // Evaluated by one test only: it may be code that runs once per process (a `static let`, a singleton's
        // init), which the tests of other suites depend on without evaluating it. Not narrowed.
        #expect(reach.tests[3]?.count == 1)
        #expect(selector.selection(for: 3) == nil)
        // With the evidence of a shared process (the switch is evaluated in every run of the tests), it is narrowed
        #expect(selector.selection(for: 3, evenlyEvaluated: true)?.onlyTesting == ["AppTests/PriceTests"])
        var twice = reach
        twice.tests[3]?.append("Price rules/another()")
        #expect(ReachSelector(reach: twice, suites: suites, totalTestCount: 5).selection(for: 3)?.onlyTesting == ["AppTests/PriceTests"])
        // Reached outside a known test, or never reached: no narrowing.
        #expect(selector.selection(for: 5) == nil)
        #expect(selector.selection(for: 9) == nil)
        #expect(selector.selection(for: 42) == nil)

        // The suites do not add up to the tests that ran: nothing is narrowed.
        #expect(!ReachSelector(reach: reach, suites: suites, totalTestCount: 6).usable)
        #expect(ReachSelector(reach: reach, suites: suites, totalTestCount: 6).selection(for: 1) == nil)
        // Two suites with the same display name: that name is not narrowed.
        var ambiguous = suites
        ambiguous.append(TestSuiteInfo(bundle: "OtherTests", name: "CartTests", identifier: "CartTests", testCount: 1))
        let other = ReachSelector(reach: reach, suites: ambiguous, totalTestCount: 6)
        #expect(other.selection(for: 1) == nil)
        #expect(other.narrowing(for: 1) == .unknown)
        // The same identifier in another bundle, under another name: the name still means one suite
        var clash = suites
        clash.append(TestSuiteInfo(bundle: "OtherTests", name: "Other prices", identifier: "PriceTests", testCount: 1))
        #expect(ReachSelector(reach: reach, suites: clash, totalTestCount: 6).selection(for: 3, evenlyEvaluated: true)?.onlyTesting == ["AppTests/PriceTests"])
        #expect(ReachSelector(reach: twice, suites: ambiguous, totalTestCount: 6).selection(for: 3)?.onlyTesting == ["AppTests/PriceTests"])
        // An unreliable trace: nothing is narrowed.
        var unreliable = reach
        unreliable.reliable = false
        #expect(ReachSelector(reach: unreliable, suites: suites, totalTestCount: 5).selection(for: 1) == nil)
    }

    /// A mutant that every suite reaches is run against the whole selection for that reason, not because its tests are
    /// unknown: the time breakdown says which (#187).
    @Test func aMutantThatEverySuiteReachesIsToldApartFromOneWhoseTestsAreUnknown() {
        let reach = TestReach.parse(Self.trace)
        let suites = TestSuiteInfo.parse(Self.tree)
        // With the test outside any suite, the two suites that reach switch 2 are not all of them
        let withFree = ReachSelector(reach: reach, suites: suites, totalTestCount: 5)
        #expect(withFree.narrowing(for: 2) == .narrowed(onlyTesting: ["AppTests/CartTests", "AppTests/PriceTests"], testCount: 4))
        #expect(!withFree.hasOneSuite)
        let named = suites.filter { !$0.identifier.isEmpty }
        let selector = ReachSelector(reach: reach, suites: named, totalTestCount: 4)
        #expect(selector.usable)
        #expect(selector.narrowing(for: 2) == .allSuites)
        #expect(selector.selection(for: 2) == nil)
        #expect(selector.narrowing(for: 1) == .narrowed(onlyTesting: ["AppTests/CartTests"], testCount: 2))
        // One test, no evidence of a shared process; reached outside a test; never reached: not known
        #expect(selector.narrowing(for: 3) == .unknown)
        #expect(selector.narrowing(for: 5) == .unknown)
        #expect(selector.narrowing(for: 42) == .unknown)
        #expect(!selector.hasOneSuite)
        #expect(MutantExecutor.wholeSelectionReason(selector, 2) == "allSuites")
        #expect(MutantExecutor.wholeSelectionReason(selector, 3) == "unnarrowed")
        #expect(MutantExecutor.wholeSelectionReason(nil, 2) == "selection")

        // A single suite: every mutant that it reaches is reached by every suite, even one that one test evaluated
        let cart = ReachSelector(reach: reach, suites: named.filter { $0.identifier == "CartTests" }, totalTestCount: 2)
        #expect(cart.hasOneSuite)
        // Not when the suites do not add up to the tests, or the one suite has no identifier
        #expect(!ReachSelector(reach: reach, suites: cart.suites, totalTestCount: 3).hasOneSuite)
        #expect(!ReachSelector(reach: reach, suites: suites.filter { $0.identifier.isEmpty }, totalTestCount: 1).hasOneSuite)
        #expect(cart.narrowing(for: 1) == .allSuites)
        // Not attributed reliably: not known, and not a single suite either
        #expect(!ReachSelector(reach: reach, suites: named, totalTestCount: 5).hasOneSuite)
        #expect(ReachSelector(reach: reach, suites: named, totalTestCount: 5).narrowing(for: 2) == .unknown)
    }

    /// The helper really writes the per-test trace: stderr goes into the file and a switch is recorded again
    /// after something else (a test boundary) was written.
    @Test(.enabled(if: ExecutionOracleTests.available))
    func helperRecordsReachPerTest() throws {
        let dir = Scratch.unique("xcmutate-s8")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = """
        import Foundation
        func isBig(_ x: Int) -> Bool { x > 10 }
        func isSmall(_ x: Int) -> Bool { x < 3 }
        func boundary(_ text: String) { FileHandle.standardError.write(Data((text + "\\n").utf8)) }
        _ = isBig(1)
        boundary("Test Case '-[M.ATests testOne]' started.")
        _ = isBig(1); _ = isBig(2); _ = isSmall(1)
        boundary("Test Case '-[M.ATests testOne]' passed (0.001 seconds).")
        boundary("Test Case '-[M.BTests testTwo]' started.")
        _ = isBig(3)
        boundary("Test Case '-[M.BTests testTwo]' passed (0.001 seconds).")

        """
        let result = FileProcessor(options: GeneratorOptions(operators: [.boundary])).process(source: source, file: "main.swift", firstID: 0)
        expectValidInstrumentation(result)
        let file = dir.appendingPathComponent("main.swift")
        try result.instrumented.write(to: file, atomically: true, encoding: .utf8)
        let exe = dir.appendingPathComponent("main").path
        let compile = try #require(runSwiftc(["-swift-version", "6", "-warnings-as-errors", "-o", exe, file.path]))
        try #require(compile.status == 0, "\(compile.output)")
        let trace = dir.appendingPathComponent("tests.trace").path
        let run = try #require(runProcess(exe, [], environment: [Instrumenter.traceEnvironmentVariable: trace, Instrumenter.testTraceEnvironmentVariable: "1"]))
        #expect(run.status == 0)
        let reach = TestReach.parse(try String(contentsOfFile: trace, encoding: .utf8))
        let big = try #require(result.mutants.first { $0.start.line == 2 }).id
        let small = try #require(result.mutants.first { $0.start.line == 3 }).id
        #expect(reach.suites[big] == ["ATests", "BTests"])
        #expect(reach.suites[small] == ["ATests"])
        // The very first evaluation happens before any test: the next boundary is a test start, so it stays unattributed.
        #expect(reach.outside == [big])
        #expect(reach.tests[big] == ["ATests/testOne", "BTests/testTwo"])

        // Without the per-test variable the trace keeps its old form, one line per switch.
        let plain = dir.appendingPathComponent("plain.trace")
        _ = runProcess(exe, [], environment: [Instrumenter.traceEnvironmentVariable: plain.path])
        #expect(Trace.read(plain).reached == [big, small])
        #expect(try String(contentsOf: plain, encoding: .utf8).split(separator: "\n").count == 2)
    }

    /// Every mutated file has a helper of its own, and all of them append to the same trace. A record that the helper
    /// of another file writes is not a test boundary: switches that two files evaluate in turn are still recorded
    /// once per test, not once per evaluation.
    @Test(.enabled(if: ExecutionOracleTests.available))
    func helpersOfSeveralFilesRecordOncePerTest() throws {
        let dir = Scratch.unique("xcmutate-s8")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let main = """
        import Foundation
        func isBig(_ x: Int) -> Bool { x > 10 }
        func boundary(_ text: String) { FileHandle.standardError.write(Data((text + "\\n").utf8)) }
        boundary("Test Case '-[M.ATests testOne]' started.")
        for i in 0..<500 { _ = isBig(i); _ = isSmall(i) }
        boundary("Test Case '-[M.ATests testOne]' passed (0.001 seconds).")
        boundary("Test Case '-[M.BTests testTwo]' started.")
        for i in 0..<500 { _ = isSmall(i); _ = isBig(i) }
        boundary("Test Case '-[M.BTests testTwo]' passed (0.001 seconds).")

        """
        let other = """
        func isSmall(_ x: Int) -> Bool { x < 3 }

        """
        let processor = FileProcessor(options: GeneratorOptions(operators: [.boundary]))
        let first = processor.process(source: main, file: "main.swift", firstID: 0)
        let second = processor.process(source: other, file: "Other.swift", firstID: first.mutants.count)
        expectValidInstrumentation(first)
        expectValidInstrumentation(second)
        let mainFile = dir.appendingPathComponent("main.swift")
        let otherFile = dir.appendingPathComponent("Other.swift")
        try first.instrumented.write(to: mainFile, atomically: true, encoding: .utf8)
        try second.instrumented.write(to: otherFile, atomically: true, encoding: .utf8)
        let exe = dir.appendingPathComponent("main").path
        let compile = try #require(runSwiftc(["-swift-version", "6", "-warnings-as-errors", "-o", exe, mainFile.path, otherFile.path]))
        try #require(compile.status == 0, "\(compile.output)")
        let trace = dir.appendingPathComponent("tests.trace").path
        let run = try #require(runProcess(exe, [], environment: [Instrumenter.traceEnvironmentVariable: trace, Instrumenter.testTraceEnvironmentVariable: "1"]))
        #expect(run.status == 0)
        let text = try String(contentsOfFile: trace, encoding: .utf8)
        let big = try #require(first.mutants.first).id
        let small = try #require(second.mutants.first).id
        let records = text.split(separator: "\n").filter { $0.hasPrefix(Instrumenter.testTraceMarker + " R ") }
        #expect(records.filter { $0.hasSuffix(" R \(big)") }.count == 2)
        #expect(records.filter { $0.hasSuffix(" R \(small)") }.count == 2)
        let reach = TestReach.parse(text)
        #expect(reach.suites[big] == ["ATests", "BTests"])
        #expect(reach.suites[small] == ["ATests", "BTests"])
        #expect(reach.tests[big] == ["ATests/testOne", "BTests/testTwo"])
        #expect(reach.tests[small] == ["ATests/testOne", "BTests/testTwo"])
    }

    /// When more than 64 KiB were appended since a helper last looked, it does not read them and records its switches
    /// again, as it did before it could tell records from test boundaries: a record is never missing, and the worst case
    /// is a duplicate. Two cases: a test boundary followed by a long log (the switch must be recorded for the new test),
    /// and more than 64 KiB of lines that look like records of other helpers (recorded again although nothing but
    /// records was appended).
    @Test(.enabled(if: ExecutionOracleTests.available))
    func moreThan64KiBSinceTheLastLookRecordsAgain() throws {
        let dir = Scratch.unique("xcmutate-trace64")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let main = """
        import Foundation
        func isBig(_ x: Int) -> Bool { x > 10 }
        func say(_ text: String) { FileHandle.standardError.write(Data((text + "\\n").utf8)) }
        say("Test Case '-[M.ATests testOne]' started.")
        _ = isBig(1)
        say("Test Case '-[M.ATests testOne]' passed (0.001 seconds).")
        say("Test Case '-[M.BTests testTwo]' started.")
        say(String(repeating: "a line that the test logs\\n", count: 3000))
        _ = isBig(2)
        say("Test Case '-[M.BTests testTwo]' passed (0.001 seconds).")
        say("Test Case '-[M.CTests testThree]' started.")
        _ = isBig(3)
        say(String(repeating: "\(Instrumenter.testTraceMarker) R 999999\\n", count: 4000))
        _ = isBig(4)
        say("Test Case '-[M.CTests testThree]' passed (0.001 seconds).")

        """
        let processor = FileProcessor(options: GeneratorOptions(operators: [.boundary]))
        let instrumented = processor.process(source: main, file: "main.swift", firstID: 0)
        expectValidInstrumentation(instrumented)
        let mainFile = dir.appendingPathComponent("main.swift")
        try instrumented.instrumented.write(to: mainFile, atomically: true, encoding: .utf8)
        let exe = dir.appendingPathComponent("main").path
        let compile = try #require(runSwiftc(["-swift-version", "6", "-warnings-as-errors", "-o", exe, mainFile.path]))
        try #require(compile.status == 0, "\(compile.output)")
        let trace = dir.appendingPathComponent("tests.trace").path
        let run = try #require(runProcess(exe, [], environment: [Instrumenter.traceEnvironmentVariable: trace, Instrumenter.testTraceEnvironmentVariable: "1"]))
        #expect(run.status == 0)
        let text = try String(contentsOfFile: trace, encoding: .utf8)
        let big = try #require(instrumented.mutants.first).id
        // The long log after the boundary of testTwo: the switch is recorded for testTwo
        #expect(TestReach.parse(text).tests[big] == ["ATests/testOne", "BTests/testTwo", "CTests/testThree"])
        // In testThree, more than 64 KiB of record lines between two evaluations: recorded twice
        let third = try #require(text.range(of: "Test Case '-[M.CTests testThree]' started."))
        let records = text[third.upperBound...].split(separator: "\n").filter { $0 == "\(Instrumenter.testTraceMarker) R \(big)" }
        #expect(records.count == 2)
    }

    /// The edges of the lines that end a test process or name a test, and records before a test's extra lines.
    @Test func theLinesAboutTestsAtTheirEdges() {
        // Only the end of the outermost suite ends a process, whether it passed or failed
        #expect(!TestReach.endsOutermostSuite("Test Suite 'All tests' started at 2026-12-24 01:00:00.000."))
        #expect(TestReach.endsOutermostSuite("Test Suite 'Selected tests' failed at 2026-12-24 01:00:00.000."))
        // A Linux line about a test with output glued in front of it is not at the line's start
        #expect(TestReach.xcTestLine("noise Test Case 'CartTests.testA' started at 2026-12-24 01:00:00.000")
                == .boundary(suite: "CartTests", test: "testA", state: "started at 2026-12-24 01:00:00.000", atLineStart: false))
        #expect(TestReach.xcTestLine("Test Case 'CartTests.testA' started at 2026-12-24 01:00:00.000")
                == .boundary(suite: "CartTests", test: "testA", state: "started at 2026-12-24 01:00:00.000", atLineStart: true))
        // Records followed by another line of a test (a measurement) before its end are not that test's
        let reach = TestReach.parse("""
        \(Instrumenter.testTraceMarker) R 5
        Test Case '-[AppTests.PerfTests testSpeed]' measured [Time, seconds] average: 0.001
        Test Case '-[AppTests.PerfTests testSpeed]' passed (0.1 seconds).
        """)
        #expect(reach.reached == [5] && reach.outside == [5] && reach.tests.isEmpty)
    }
}
