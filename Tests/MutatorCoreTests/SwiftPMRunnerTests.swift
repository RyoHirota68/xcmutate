import Foundation
@testable import MutatorCore
@testable import MutatorRunner
import Testing

/// `--runner swiftpm`: the results of `swift test` read as the summary that the verdicts use. The texts are those
/// that `swift test --parallel --xunit-output` wrote with Swift 6.4.2 (paths shortened).
@Suite("--runner swiftpm: reading swift test")
struct SwiftPMRunnerTests {
    static func write(_ xctest: String?, _ testing: String?) throws -> URL {
        let dir = Scratch.unique("xcmutate-swiftpm")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let xunit = dir.appendingPathComponent("tests.xml")
        if let xctest { try xctest.write(to: xunit, atomically: true, encoding: .utf8) }
        if let testing { try testing.write(to: SwiftPMResults.swiftTestingFile(for: xunit), atomically: true, encoding: .utf8) }
        return xunit
    }

    static let passingXCTest = """
    <?xml version="1.0" encoding="UTF-8"?>
    <testsuites>
    <testsuite name="TestResults" errors="0" tests="2" failures="0" time="0.9">
    <testcase classname="LogicKitTests.SubtotalTests" name="testSubtotalMultipliesAndAdds" time="0.3">
    </testcase>
    <testcase classname="LogicKitTests.SubtotalTests" name="testTaxCountsTaxableLinesOnly" time="0.3">
    </testcase>
    </testsuite>
    </testsuites>
    """
    static let passingTesting = """
    <?xml version="1.0" encoding="UTF-8"?>
    <testsuites>
      <testsuite name="TestResults" errors="0" tests="1" failures="0" skipped="0" time="0.0007">
        <testcase classname="LogicKitTests.DiscountTests" name="discountSteps(subtotal:expected:)" time="0.0002" />
      </testsuite>
    </testsuites>
    """

    @Test func passingRun() throws {
        let xunit = try Self.write(Self.passingXCTest, Self.passingTesting)
        let summary = try #require(SwiftPMResults.summary(xunit: xunit, log: ""))
        #expect(summary.totalTestCount == 3)
        #expect(summary.failedTests == 0)
        #expect(summary.passedTests == 3)
        #expect(summary.result == "Passed")
    }

    /// A failure is named `Suite/test()`, with the message from the log (the XCTest file only says "failure").
    @Test func failuresAreNamedWithTheirMessages() throws {
        let xctest = Self.passingXCTest.replacingOccurrences(of: "name=\"testTaxCountsTaxableLinesOnly\" time=\"0.3\">", with: "name=\"testTaxCountsTaxableLinesOnly\" time=\"0.3\">\n<failure message=\"failure\"></failure>")
        let testing = Self.passingTesting.replacingOccurrences(of: "time=\"0.0002\" />", with: "time=\"0.0002\"><failure message=\"Expectation failed\" /></testcase>")
        let log = """
        /work/src/Tests/LogicKitTests/PricingTests.swift:11: error: -[LogicKitTests.SubtotalTests testTaxCountsTaxableLinesOnly] : XCTAssertEqual failed: ("0") is not equal to ("30")
        ✘ Test discountSteps(subtotal:expected:) recorded an issue with 2 arguments subtotal → 10000, expected → 1000 at PricingTests.swift:23:9: Expectation failed: Pricing.discount(for: subtotal) == expected
        """
        let xunit = try Self.write(xctest, testing)
        let summary = try #require(SwiftPMResults.summary(xunit: xunit, log: log))
        #expect(summary.failedTests == 2)
        #expect(summary.totalTestCount == 3)
        // With the test target, the module of the test's class name (#519)
        #expect(summary.failures.contains(.init(test: "SubtotalTests/testTaxCountsTaxableLinesOnly()", message: "XCTAssertEqual failed: (\"0\") is not equal to (\"30\")", target: "LogicKitTests")))
        #expect(summary.failures.contains(.init(test: "DiscountTests/discountSteps(subtotal:expected:)", message: "Expectation failed: Pricing.discount(for: subtotal) == expected", target: "LogicKitTests")))
        #expect(!summary.hasCrash)
    }

    /// XCTest under --parallel: the process of the test that crashed is named by SwiftPM's line; its result is a crash.
    @Test func anXCTestCrash() throws {
        let xctest = Self.passingXCTest.replacingOccurrences(of: "name=\"testTaxCountsTaxableLinesOnly\" time=\"0.3\">", with: "name=\"testTaxCountsTaxableLinesOnly\" time=\"0.3\">\n<failure message=\"failure\"></failure>")
        let log = "error: Process '/Xcode/usr/bin/xctest -XCTest LogicKitTests.SubtotalTests/testTaxCountsTaxableLinesOnly /work/LogicKitTests.xctest' exited with unexpected signal code 5"
        let xunit = try Self.write(xctest, Self.passingTesting)
        let summary = try #require(SwiftPMResults.summary(xunit: xunit, log: log))
        #expect(summary.hasCrash)
        #expect(summary.detection.tests == ["SubtotalTests/testTaxCountsTaxableLinesOnly()"])
        #expect(summary.failedTests == 1)
        // The module of the crashed test, from the result file that holds it (#519)
        #expect(summary.failures.filter(\.isCrash).map(\.target) == ["LogicKitTests"])
    }

    /// Swift Testing: its file is cut off; the test that started and never ended is the one that crashed.
    @Test func aSwiftTestingCrash() throws {
        let log = """
        ◇ Test run started.
        ◇ Suite DiscountTests started.
        ◇ Test totalAppliesDiscountAndTax() started.
        ✔ Test totalAppliesDiscountAndTax() passed after 0.001 seconds.
        ◇ Test crashesInSwiftTesting() started.
        Swift/ContiguousArrayBuffer.swift:695: Fatal error: Index out of range
        error: Process '/Xcode/swiftpm-testing-helper --test-bundle-path /work/LogicKitTests.xctest --testing-library swift-testing' exited with unexpected signal code 5
        """
        let xunit = try Self.write(Self.passingXCTest, "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<testsuites>\n")
        let summary = try #require(SwiftPMResults.summary(xunit: xunit, log: log))
        #expect(summary.hasCrash)
        #expect(summary.failures.map(\.test) == ["crashesInSwiftTesting()"])
        // Found by its name alone, which another module may have too: no target (#519)
        #expect(summary.failures.map(\.target) == [nil])
        // The cut-off file holds no case; the count is what ran (it differs from the baseline, which a crash may)
        #expect(summary.totalTestCount == 2)
    }

    /// No result file and no crash: no evidence (the verdict is RunnerError).
    @Test func noResultsAreNoSummary() throws {
        let xunit = try Self.write(nil, nil)
        #expect(SwiftPMResults.summary(xunit: xunit, log: "error: could not build") == nil)
    }

    /// `swift build` colors its diagnostics in a file too.
    @Test func coloredDiagnosticsAreRead() {
        let log = "/work/src/Sources/LogicKit/Edge.swift:18:34: \u{1B}[1;31merror: \u{1B}[1;39mbinary operator '-' cannot be applied to two 'String' operands\u{1B}[0;0m"
        #expect(CompilerDiagnostic.errors(inLog: log) == [CompilerDiagnostic(path: "/work/src/Sources/LogicKit/Edge.swift", line: 18, column: 34, message: "binary operator '-' cannot be applied to two 'String' operands")])
    }

    /// Swift 6.4 puts a hyperlink (OSC 8) around the diagnostic group of a message, in a file too (#618): the message
    /// keeps its text and loses the escape sequences and the URL.
    @Test func hyperlinkedDiagnosticsAreRead() {
        let link = "\u{1B}]8;;https://docs.swift.org/compiler/documentation/diagnostics/sendable-closure-captures\u{1B}\\SendableClosureCaptures\u{1B}]8;;\u{1B}\\"
        let log = """
        /work/src/Tests/T/SynchronizedTests.swift:239:17: error: capture of 'container' with non-Sendable type 'Container' in a '@Sendable' closure [#\(link)]
        /work/src/Tests/T/SynchronizedTests.swift:240:9: \u{1B}[1;31merror: \u{1B}[1;39mcapture of 'c' in a '@Sendable' closure [#\u{1B}]8;;https://example.com/a\u{07}A\u{1B}]8;;\u{07}]\u{1B}[0m
        \u{1B}]8;;file:///work/src/Sources/S/A.swift\u{1B}\\/work/src/Sources/S/A.swift:3:1\u{1B}]8;;\u{1B}\\: error: missing return
        """
        #expect(CompilerDiagnostic.errors(inLog: log) == [
            CompilerDiagnostic(path: "/work/src/Sources/S/A.swift", line: 3, column: 1, message: "missing return"),
            CompilerDiagnostic(path: "/work/src/Tests/T/SynchronizedTests.swift", line: 239, column: 17,
                               message: "capture of 'container' with non-Sendable type 'Container' in a '@Sendable' closure [#SendableClosureCaptures]"),
            CompilerDiagnostic(path: "/work/src/Tests/T/SynchronizedTests.swift", line: 240, column: 9,
                               message: "capture of 'c' in a '@Sendable' closure [#A]"),
        ])
        // The lines that the message of a failed build shows, and the line of a missing file
        let lines = RunSession.buildErrorLines(inLog: log + "\n\u{1B}[1;31merror: \u{1B}[0mfatalError [#\(link)]")
        #expect(lines.allSatisfy { !$0.contains("\u{1B}") && !$0.contains("https://") })
        #expect(lines.last == "error: fatalError [#SendableClosureCaptures]")
        #expect(RunSession.missingFileLine(inLog: "\u{1B}[1;31merror: \u{1B}[0mno such module [#\(link)]: No such file or directory")
                == "error: no such module [#SendableClosureCaptures]: No such file or directory")
        // Indented error lines are shown without their indentation; a line that names no error is no missing file
        #expect(RunSession.buildErrorLines(inLog: "    error: unable to resolve\n\tnote: x") == ["error: unable to resolve"])
        #expect(RunSession.missingFileLine(inLog: "warning: Local.xcconfig not found\nerror: Local.xcconfig: No such file or directory")
                == "error: Local.xcconfig: No such file or directory")
        // A log without escapes is returned as it is
        #expect(TerminalEscapes.removed(from: "a [#B] \\ ] c") == "a [#B] \\ ] c")
    }

    /// The summary goes through the result directory, where the verdict code reads summaries.
    @Test func theSummaryIsLoadedFromTheResultDirectory() throws {
        let xunit = try Self.write(Self.passingXCTest, Self.passingTesting)
        let summary = try #require(SwiftPMResults.summary(xunit: xunit, log: ""))
        try JSONEncoder().encode(summary).write(to: xunit.deletingLastPathComponent().appendingPathComponent(SwiftPMResults.summaryFileName))
        #expect(TestSummary.load(xunit.deletingLastPathComponent(), interruptedBy: nil) == summary)
    }

    /// The options that this runner does not support yet are refused before anything runs (exit code 64).
    @Test(.enabled(if: CommandLineTests.available)) func unsupportedOptionsAreRefused() throws {
        func run(_ arguments: [String]) throws -> (Int32, String) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: try #require(CommandLineTests.executable))
            process.arguments = arguments
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = pipe
            try process.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return (process.terminationStatus, String(decoding: data, as: UTF8.self))
        }
        let noPackage = try run(["run", "--project", "App.xcodeproj", "--scheme", "App", "--runner", "swiftpm"])
        #expect(noPackage.0 == 64 && noPackage.1.contains("--runner swiftpm needs --package"))
        let shared = try run(["run", "--package", ".", "--runner", "swiftpm", "--select-tests", "auto", "--test-plan", "P"])
        #expect(shared.0 == 64 && shared.1.contains("does not support --select-tests auto, --test-plan / --only-test-configuration yet"))
        let simulator = try run(["run", "--package", ".", "--runner", "swiftpm", "--destination", "platform=iOS Simulator,name=iPhone 16"])
        #if os(macOS)
        #expect(simulator.0 == 64 && simulator.1.contains("runs the tests on this Mac: leave out --destination, or give 'platform=macOS'."))
        #else
        #expect(simulator.0 == 64 && simulator.1.contains("runs the tests on this machine:"))
        #endif
    }
}

/// `--only-testing` / `--skip-testing` with `--runner swiftpm`: the identifiers of `-only-testing:` as SwiftPM's patterns.
@Suite("--runner swiftpm: test filters")
struct SwiftPMFilterTests {
    @Test func identifiersBecomePatterns() throws {
        #expect(Xcode.swiftTestPattern(for: "LogicKitTests") == #"^LogicKitTests\."#)
        #expect(Xcode.swiftTestPattern(for: "LogicKitTests/SubtotalTests") == #"^LogicKitTests\.SubtotalTests(/|\(|$)"#)
        #expect(Xcode.swiftTestPattern(for: "LogicKitTests/SubtotalTests/testTax()") == #"^LogicKitTests\.SubtotalTests/testTax(\(\)(/|$)|$)"#)
        #expect(Xcode.swiftTestPattern(for: "LogicKitTests/SubtotalTests/testTax") == #"^LogicKitTests\.SubtotalTests/testTax(\(|$)"#)
        #expect(Xcode.swiftTestPattern(for: "LogicKitTests/DiscountTests/steps(x:)") == #"^LogicKitTests\.DiscountTests/steps\(x:\)(/|$)"#)
        // What SwiftPM matches them against: XCTest and Swift Testing specifiers
        func matches(_ identifier: String, _ specifier: String) throws -> Bool {
            try Regex(Xcode.swiftTestPattern(for: identifier)).firstMatch(in: specifier) != nil
        }
        #expect(try matches("LogicKitTests/SubtotalTests", "LogicKitTests.SubtotalTests/testTax"))
        #expect(try !matches("LogicKitTests/SubtotalTests", "LogicKitTests.SubtotalTestsMore/testTax"))
        #expect(try matches("LogicKitTests/SubtotalTests/testTax()", "LogicKitTests.SubtotalTests/testTax"))
        #expect(try !matches("LogicKitTests/SubtotalTests/testTax()", "LogicKitTests.SubtotalTests/testTaxOther"))
        #expect(try matches("LogicKitTests/DiscountTests/discountSteps(subtotal:expected:)", "LogicKitTests.DiscountTests/discountSteps(subtotal:expected:)"))
        #expect(try matches("LogicKitTests/headOfEmpty()", "LogicKitTests.headOfEmpty()"))
        #expect(try !matches("Other", "LogicKitTests.SubtotalTests/testTax"))
        // SwiftPM's identifier of a Swift Testing test goes on with its source location: a function with argument
        // labels matches by its whole name, one without by `name()`, and neither matches the other's overloads
        let labeled = "LogicKitTests.DiscountTests/steps(x:)/DiscountTests.swift:12:5"
        let unlabeled = "LogicKitTests.DiscountTests/steps()/DiscountTests.swift:9:5"
        #expect(try matches("LogicKitTests/DiscountTests/steps(x:)", labeled))
        #expect(try !matches("LogicKitTests/DiscountTests/steps(x:)", unlabeled))
        #expect(try !matches("LogicKitTests/DiscountTests/steps(x:)", "LogicKitTests.DiscountTests/steps(x:y:)/DiscountTests.swift:15:5"))
        #expect(try matches("LogicKitTests/DiscountTests/steps()", unlabeled))
        #expect(try !matches("LogicKitTests/DiscountTests/steps()", labeled))
        #expect(try !matches("LogicKitTests/DiscountTests/steps()", "LogicKitTests.DiscountTests/stepsMore()/DiscountTests.swift:20:5"))
        // A name without parentheses matches every function of that name, as before
        #expect(try matches("LogicKitTests/DiscountTests/steps", labeled))
        #expect(try matches("LogicKitTests/DiscountTests/steps", unlabeled))
        // A whole suite, and a function outside a suite
        #expect(try matches("LogicKitTests/DiscountTests", labeled))
        #expect(try matches("LogicKitTests/rounding(value:)", "LogicKitTests.rounding(value:)/RoundingTests.swift:3:1"))
        #expect(try !matches("LogicKitTests/rounding(value:)", "LogicKitTests.roundingMore(value:)/RoundingTests.swift:8:1"))
        // XCTest's identifiers: the name without `()`
        #expect(try matches("LogicKitTests/SubtotalTests/testTax()", "LogicKitTests.SubtotalTests/testTax"))
        #expect(try matches("LogicKitTests/SubtotalTests/testTax", "LogicKitTests.SubtotalTests/testTax"))
    }
}


/// `--runner swiftpm --select-tests reach`: the record of a run in which every XCTest test has a process of its own,
/// and the suites from SwiftPM's result files.
@Suite("--runner swiftpm: reach")
struct SwiftPMReachTests {
    /// Each process begins its record at its first switch, after its start lines: the records before the end of its
    /// test belong to that test, also after the end of an earlier process. (The trace that such a run wrote.)
    @Test func recordsOfEveryProcessBelongToItsTest() {
        let marker = Instrumenter.testTraceMarker + " R "
        let trace = """
        \(marker)0
        \(marker)1
        Test Case '-[LogicKitTests.SubtotalTests testA]' passed (0.001 seconds).
        Test Suite 'SubtotalTests' passed at 2026-12-11 16:42:33.975.
        Test Suite 'LogicKitTests.xctest' passed at 2026-12-11 16:42:33.975.
        Test Suite 'Selected tests' passed at 2026-12-11 16:42:33.975.
        \(marker)0
        \(marker)2
        Test Case '-[LogicKitTests.SubtotalTests testB]' passed (0.000 seconds).
        Test Suite 'SubtotalTests' passed at 2026-12-11 16:42:34.024.
        Test Suite 'Selected tests' passed at 2026-12-11 16:42:34.024.
        \(marker)4
        ◇ Test case passing 1 argument x → 1 to steps(x:) started.
        \(marker)4
        ✔ Test steps(x:) with 2 test cases passed after 0.001 seconds.
        ◇ Test other() started.
        \(marker)5
        ✔ Test other() passed after 0.001 seconds.
        ✔ Suite DiscountTests passed after 0.001 seconds.
        """
        let reach = TestReach.parse(trace)
        #expect(reach.tests[0] == ["SubtotalTests/testA", "SubtotalTests/testB"])
        #expect(reach.tests[2] == ["SubtotalTests/testB"])
        #expect(reach.tests[4] == ["DiscountTests/steps(x:)"])
        #expect(reach.tests[5] == ["DiscountTests/other()"])
        #expect(reach.outside.isEmpty)
        #expect(reach.reliable)
        // Within one process (no outermost end in between) records before a test's end stay outside, as before
        let oneProcess = TestReach.parse("""
        Test Case '-[M.S testA]' started.
        Test Case '-[M.S testA]' passed (0.001 seconds).
        Test Suite 'S' passed at 2026-12-11 16:42:33.975.
        \(marker)7
        Test Case '-[M.S testB]' passed (0.001 seconds).
        """)
        #expect(oneProcess.outside == [7])
    }

    @Test func suitesComeFromTheResultFiles() throws {
        let dir = Scratch.unique("xcmutate-suites")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let xctest = dir.appendingPathComponent("xctest.xml"), testing = dir.appendingPathComponent("swift-testing.xml")
        try SwiftPMRunnerTests.passingXCTest.write(to: xctest, atomically: true, encoding: .utf8)
        try """
        <testsuites><testsuite name="TestResults" tests="2">
        <testcase classname="LogicKitTests.DiscountTests" name="discountSteps(subtotal:expected:)" time="0.25" />
        <testcase classname="LogicKitTests" name="topLevel()" time="0.5" />
        </testsuite></testsuites>
        """.write(to: testing, atomically: true, encoding: .utf8)
        let suites = SwiftPMResults.suites(xctest: xctest, testing: testing)
        #expect(suites.map(\.onlyTestingIdentifier) == ["LogicKitTests/SubtotalTests", "LogicKitTests/DiscountTests", "LogicKitTests/topLevel()"])
        #expect(suites.map(\.testCount) == [2, 1, 1])
        #expect(suites[0].seconds == 0.6)
    }
}

/// What `swift test` writes on Linux (swift:6.3 image, aarch64).
@Suite("--runner swiftpm: Linux's lines")
struct SwiftPMLinuxLinesTests {
    @Test func anXCTestCrashOnLinuxNamesItsTest() {
        let log = """
        ◇ Test discountSteps(subtotal:expected:) started.
        error: Process '/tmp/work/DerivedData/SwiftPM/aarch64-unknown-linux-gnu/debug/LogicKitPackageTests.xctest LogicKitTests.EdgeXCTests/testFirstOrZero' exited with unexpected signal code 5
        """
        let crashes = SwiftPMResults.crashes(inLog: log)
        #expect(crashes.crashed)
        #expect(crashes.xctests == ["EdgeXCTests/testFirstOrZero()"])
        // Swift Testing was running side by side: its open test is not taken for the one that crashed
        #expect(crashes.swiftTesting.isEmpty)
    }

    @Test func aSwiftTestingCrashOnLinuxNamesItsOpenTest() {
        let log = """
        ◇ Test headOfEmptyIsMinusOne() started.
        error: Process '/tmp/work/DerivedData/SwiftPM/aarch64-unknown-linux-gnu/debug/LogicKitPackageTests.xctest --testing-library swift-testing' exited with unexpected signal code 5
        """
        #expect(SwiftPMResults.crashes(inLog: log).swiftTesting == ["headOfEmptyIsMinusOne()"])
    }

    /// From Swift 6.4, SwiftPM on Linux builds the tests with Swift Build: the process is `<name>-test-runner`
    @Test func aCrashOfATestRunnerOfSwift64IsACrash() {
        let xctest = "error: Process '/tmp/work/DerivedData/SwiftPM/aarch64-unknown-linux-gnu/Products/Debug-linux/LogicKitPackageTests-test-runner LogicKitTests.EdgeXCTests/testFirstOrZero' exited with unexpected signal code 5"
        #expect(SwiftPMResults.crashes(inLog: xctest).xctests == ["EdgeXCTests/testFirstOrZero()"])
        #expect(SwiftPMResults.xctestCrashed(inLog: xctest))
        let testing = """
        ◇ Test headOfEmptyIsMinusOne() started.
        error: Process '/tmp/work/DerivedData/SwiftPM/aarch64-unknown-linux-gnu/Products/Debug-linux/LogicKitPackageTests-test-runner --testing-library swift-testing' exited with unexpected signal code 5
        """
        #expect(SwiftPMResults.crashes(inLog: testing).swiftTesting == ["headOfEmptyIsMinusOne()"])
        #expect(!SwiftPMResults.xctestCrashed(inLog: testing))
        // A path with a space
        #expect(SwiftPMResults.crashes(inLog: "error: Process '/home/u/My Pkg/.build/Debug-linux/LibPackageTests-test-runner Lib.Bar/testX' exited with unexpected signal code 5").xctests == ["Bar/testX()"])
    }

    /// Swift Testing runs its tests side by side: when its process dies, many have started and not ended (#229)
    static let crashLine = "error: Process '/tmp/work/DerivedData/SwiftPM/out/Products/Debug-linux-x86_64/LogicKitTests-test-runner --skip-build --parallel --testing-library swift-testing' exited with unexpected signal code 4"
    static let runningTests = """
    ◇ Test run started.
    ◇ Suite DiscountTests started.
    ◇ Test discountSteps(subtotal:expected:) started.
    ◇ Test headOfEmptyIsMinusOne() started.
    ◇ Test "Rounds half up" (aka 'roundsHalfUp()') started.
    ◇ Test countUp() started.
    ◇ Test case passing 1 argument subtotal → 1 (Swift.Int) to discountSteps(subtotal:expected:) started.
    ✔ Test case passing 1 argument subtotal → 1 (Swift.Int) to discountSteps(subtotal:expected:) passed after 0.001 seconds.
    ✔ Test discountSteps(subtotal:expected:) with 1 test case passed after 0.001 seconds.
    ✘ Test countUp() recorded an issue at EdgeTests.swift:12:9: Expectation failed: 3 == 4
    Swift/ContiguousArrayBuffer.swift:695: Fatal error: Index out of range
    """

    @Test func aSwiftTestingCrashNamesTheTestOnTheStackOfTheThreadThatCrashed() {
        let backtrace = """

        *** Signal 4: Backtracing from 0x7f0dce4ddbdf... done ***

        *** Program crashed: Illegal instruction at 0x00007f0dce4ddbdf ***

        Thread 4 "DispatchWorker" crashed:

         0                  0x00007f0dce4ddbdf closure #1 in closure #1 in _assertionFailure(_:_:file:line:flags:) + 623 in libswiftCore.so
         1 [ra]             0x00007f0dce4fc29d Array.subscript.getter + 124 in libswiftCore.so
         2 [ra]             0x00007f0dce4fc29e Stack.countUp() + 20 in LogicKit.so
         3 [ra]             0x00007f0dceafee18 EdgeTests.headOfEmptyIsMinusOne() + 1591 in LogicKitTests.so at /tmp/work/src/Tests/LogicKitTests/EdgeTests.swift:88:9
         4 [ra]             0x00007f0dceaf5607 $s13LogicKitTests04EdgeC0V21headOfEmptyIsMinusOne4TestfMp_7__localfMu0_ #1 @Sendable (_:) in static EdgeTests.$s13LogicKitTests04EdgeC0V21headOfEmptyIsMinusOne4TestfMp_17Z2a2b0b9ea0f299fafMu_
         5 [async]          0x00007f0dcd098e00 specialized static Runner._applyScopingTraits(for:testCase:_:) in libTesting.so

        Thread 0 "LogicKitTests":

        0      0x00007f0dccc2f4c6 EdgeTests.countUp() + 12 in LogicKitTests.so

        """
        let crashes = SwiftPMResults.crashes(inLog: Self.runningTests + backtrace + Self.crashLine)
        // The tests that were running are kept beside the one named, for the run without mutants after the crash
        let named = SwiftPMResults.summary(xctest: nil, crashedXCTests: [], testing: URL(fileURLWithPath: "/nonexistent/x-swift-testing.xml"),
                                           log: Self.runningTests + backtrace + Self.crashLine)
        #expect(named?.detection.tests == ["headOfEmptyIsMinusOne()"])
        #expect(named?.runningAtCrash?.count == 3)
        // `Stack.countUp()`, the code under test, has the name of the running test `countUp()`: only the frame that
        // Swift Testing's thunk calls is the test
        #expect(crashes.swiftTesting == ["headOfEmptyIsMinusOne()"])
        #expect(crashes.swiftTestingRunning == ["headOfEmptyIsMinusOne()", "\"Rounds half up\" (aka 'roundsHalfUp()')", "countUp()"])
        // A display name: its function is on the stack
        let display = backtrace.replacingOccurrences(of: "EdgeTests.headOfEmptyIsMinusOne() + 1591", with: "RoundingTests.roundsHalfUp() + 1591")
            .replacingOccurrences(of: "21headOfEmptyIsMinusOne", with: "12roundsHalfUp")
        #expect(SwiftPMResults.crashes(inLog: Self.runningTests + display + Self.crashLine).swiftTesting == ["\"Rounds half up\" (aka 'roundsHalfUp()')"])
        // The macro's frames name another test than the frame above them (the test's own frame is missing, as when it
        // was merged into a thunk that is not recognized): that frame is the code under test, and no test is named
        let missing = backtrace.replacingOccurrences(of: "0x00007f0dceafee18 EdgeTests.headOfEmptyIsMinusOne() + 1591 in LogicKitTests.so at /tmp/work/src/Tests/LogicKitTests/EdgeTests.swift:88:9", with: "[thunk] 0x00007f0dceafee18 $s13LogicKitTests04EdgeC0V21headOfEmptyIsMinusOneyyKFTATQ0_ in LogicKitTests.so")
        #expect(missing != backtrace)
        #expect(SwiftPMResults.crashes(inLog: Self.runningTests + missing + Self.crashLine).swiftTesting.isEmpty)
        // A demangled frame of the macro names the test as well
        let demangled = backtrace.replacingOccurrences(of: "$s13LogicKitTests04EdgeC0V21headOfEmptyIsMinusOne4TestfMp_7__localfMu0_", with: "peer macro @Test expansion #1 of headOfEmptyIsMinusOne in EdgeTests")
        #expect(SwiftPMResults.crashes(inLog: Self.runningTests + demangled + Self.crashLine).swiftTesting == ["headOfEmptyIsMinusOne()"])
        #expect(SwiftPMResults.macroFrameNames(" 4 $s13LogicKitTests04EdgeC0V21headOfEmptyIsMinusOne4TestfMp_", function: "headOfEmptyIsMinusOne()"))
        #expect(!SwiftPMResults.macroFrameNames(" 4 $s13LogicKitTests04EdgeC0V21headOfEmptyIsMinusOne4TestfMp_", function: "countUp()"))
        #expect(!SwiftPMResults.macroFrameNames(" 4 $s1T7countUp21countUpAndDownAgainXyz4TestfMp_", function: "countUpAndDown()"))
        // Words that the mangling took from the names before: `04EdgeC0` is `EdgeTests`, `0a4CartB0` is `emptyCartTotal`
        // after `ShopTests` and `CartTests` (words `Shop`, `Tests`, `Cart`; `empty` and `Total` are new)
        #expect(SwiftPMResults.mangledIdentifiers("13LogicKitTests04EdgeC0V21headOfEmptyIsMinusOne4TestfMp_") == ["LogicKitTests", "EdgeTests", "headOfEmptyIsMinusOne", "Test"])
        #expect(SwiftPMResults.mangledIdentifiers("9ShopTests04CartB0V05emptyC5Total4TestfMp_") == ["ShopTests", "CartTests", "emptyCartTotal", "Test"])
        #expect(SwiftPMResults.macroFrameNames(" 4 $s9ShopTests04CartB0V05emptyC5Total4TestfMp_7__localfMu0_", function: "emptyCartTotal()"))
        #expect(!SwiftPMResults.macroFrameNames(" 4 $s9ShopTests04CartB0V05emptyC5Total4TestfMp_7__localfMu0_", function: "emptyCart()"))
        // Frames of the macro that name no test of the run (a name in Punycode, kept encoded) leave the frame above
        // them to decide only when one test is running
        #expect(SwiftPMResults.mangledIdentifiers("9ShopTests04CartB0V0011_abc_def12340a5TotalB0") == ["ShopTests", "CartTests", "abc_def1234", "ShopTotalTests"])
        let punycode = backtrace.replacingOccurrences(of: "21headOfEmptyIsMinusOne4TestfMp_", with: "0011ow1a1b2c3dx4TestfMp_")
        #expect(SwiftPMResults.crashes(inLog: Self.runningTests + punycode + Self.crashLine).swiftTesting.isEmpty)
        #expect(SwiftPMResults.crashes(inLog: "◇ Test headOfEmptyIsMinusOne() started.\n" + punycode + Self.crashLine).swiftTesting == ["headOfEmptyIsMinusOne()"])
        // A private test: its file's discriminator follows its name
        let privateTest = backtrace.replacingOccurrences(of: "21headOfEmptyIsMinusOne4TestfMp_", with: "21headOfEmptyIsMinusOne33_7C834A6FDB2C0401E308917983F6680ELL4TestfMp_")
        #expect(SwiftPMResults.crashes(inLog: Self.runningTests + privateTest + Self.crashLine).swiftTesting == ["headOfEmptyIsMinusOne()"])
        #expect(SwiftPMResults.macroFrameNames(" 4 peer macro @Test expansion #1 of (emptyCartTotal in _7C834A6FDB2C0401E308917983F6680E) in ShopTests.CartTests", function: "emptyCartTotal()"))
        #expect(SwiftPMResults.macroFrameNames(" 4 $s9ShopTests04CartB0V05emptyC5Total33_7C834A6FDB2C0401E308917983F6680ELL4TestfMp_", function: "emptyCartTotal()"))
        #expect(!SwiftPMResults.macroFrameNames(" 4 peer macro @Test expansion #1 of countUpAndDown in EdgeTests", function: "countUp()"))
        // Only the declaration that `@Test` is attached to: not the suite, nor the frames of another peer macro
        #expect(!SwiftPMResults.macroFrameNames(" 4 $s13LogicKitTests04EdgeC0V21headOfEmptyIsMinusOne4TestfMp_", function: "EdgeTests()"))
        #expect(!SwiftPMResults.macroFrameNames(" 4 $s8LogicKit5StackV7countUp7MockablefMp_", function: "countUp()"))
        #expect(!SwiftPMResults.macroFrameNames(" 4 peer macro @Mockable expansion #1 of countUp in Stack", function: "countUp()"))
        // A test of the same base name with other labels: the macro's frames do not tell which of them it was
        let labels = "◇ Test headOfEmptyIsMinusOne() started.\n◇ Test headOfEmptyIsMinusOne(x:) started.\n" + backtrace + Self.crashLine
        #expect(SwiftPMResults.crashes(inLog: labels).swiftTesting.isEmpty)
        // The test with other labels ended: the running one is named
        let ended = "◇ Test headOfEmptyIsMinusOne(x:) started.\n✔ Test headOfEmptyIsMinusOne(x:) passed after 0.1 seconds.\n◇ Test headOfEmptyIsMinusOne() started.\n◇ Test countUp() started.\n" + backtrace + Self.crashLine
        #expect(SwiftPMResults.crashes(inLog: ended).swiftTesting == ["headOfEmptyIsMinusOne()"])
        // A test of another suite with a display name and the same function ended: the running one is named
        let displayEnded = "◇ Test \"Head\" (aka 'headOfEmptyIsMinusOne()') started.\n✔ Test \"Head\" (aka 'headOfEmptyIsMinusOne()') passed after 0.1 seconds.\n◇ Test headOfEmptyIsMinusOne() started.\n◇ Test countUp() started.\n" + backtrace + Self.crashLine
        #expect(SwiftPMResults.crashes(inLog: displayEnded).swiftTesting == ["headOfEmptyIsMinusOne()"])
        // A thread without Swift Testing's thunk (an XCTest process's backtrace, printed with -v) names no test
        let xctest = """
        *** Program crashed: Illegal instruction at 0x00007f0dce4ddbdf ***

        Thread 1 "LogicKitPackag" crashed:

        0 [ra] 0x00007f0dce4fc29d EdgeXCTests.countUp() + 12 in LogicKitPackageTests.xctest
        1 [ra] 0x00007f0dce4fc29e @objc EdgeXCTests.countUp() in LogicKitPackageTests.xctest

        """
        let none = SwiftPMResults.crashes(inLog: Self.runningTests + "\n" + xctest + Self.crashLine)
        #expect(none.swiftTesting.isEmpty)
        #expect(none.swiftTestingRunning.count == 3)
        // A frame of another peer macro (a mock) between the test and the crash: the test is the frame above the
        // outermost run of such frames
        let mock = backtrace.replacingOccurrences(of: "Stack.countUp() + 20 in LogicKit.so",
                                                  with: "$s8LogicKit9StackMockV5fetchyyF7MockablefMp_ + 8 in LogicKitTests.so\n         2 [ra]             0x1 EdgeTests.countUp() + 3 in LogicKitTests.so")
        #expect(SwiftPMResults.crashes(inLog: Self.runningTests + mock + Self.crashLine).swiftTesting == ["headOfEmptyIsMinusOne()"])
        // Source lines below a frame, frames left out, and thunks between the test and the macro's frames
        let sources = backtrace
            .replacingOccurrences(of: "in LogicKit.so\n", with: "in LogicKit.so at /tmp/work/src/Sources/LogicKit/Stack.swift:12:5\n\n            11│   func countUp() {\n            12│     items[3]\n              │          ▲\n            13│   }\n\n...\n")
            .replacingOccurrences(of: "         4 [ra]             0x00007f0dceaf5607 $s13", with: "         4 [ra] [thunk]     0x1 partial apply for closure #1 in EdgeTests.x\n         4 [ra]             0x00007f0dceaf5607 $s13")
        #expect(SwiftPMResults.crashes(inLog: Self.runningTests + sources + Self.crashLine).swiftTesting == ["headOfEmptyIsMinusOne()"])
        // More backtraces than processes that died: a test printed one, and no test is named
        #expect(SwiftPMResults.crashes(inLog: Self.runningTests + backtrace + backtrace + Self.crashLine).swiftTesting.isEmpty)
        // The backtrace shows a test that is not running: no test is named, also when one test is running
        let other = "◇ Test countUp() started.\n" + backtrace + Self.crashLine
        #expect(SwiftPMResults.crashes(inLog: other).swiftTesting.isEmpty)
        let summary = SwiftPMResults.summary(xctest: nil, crashedXCTests: [], testing: URL(fileURLWithPath: "/nonexistent/x-swift-testing.xml"), log: other)
        #expect(summary?.runningAtCrash == ["countUp()"])
        #expect(summary?.failures.first?.message.hasSuffix("while 1 of its tests was running (countUp()); its output does not tell that it crashed") == true)
        // Frames left out next to the test's (a deep recursion): the frame above the macro's is not known to be the test
        let recursion = """
        *** Program crashed: Bad pointer dereference at 0x00007ffd8b1a4ff8 ***

        Thread 4 "DispatchWorker" crashed:

         0 [ra]             0x00007f0dce4fc29e Stack.countUp() + 20 in LogicKit.so
         1 [ra]             0x00007f0dce4fc29e Stack.countUp() + 20 in LogicKit.so
        ...
        52 [ra]             0x00007f0dceaf5607 $s13LogicKitTests04EdgeC0V21headOfEmptyIsMinusOne4TestfMp_7__localfMu0_ #1 @Sendable (_:) in static EdgeTests.x
        53 [async]          0x00007f0dcd098e00 specialized static Runner._applyScopingTraits(for:testCase:_:) in libTesting.so

        """
        #expect(SwiftPMResults.crashes(inLog: Self.runningTests + recursion + Self.crashLine).swiftTesting.isEmpty)
        // Two running tests with the function's name (in two suites): neither is named
        let twice = "◇ Test headOfEmptyIsMinusOne() started.\n◇ Test \"Head of empty\" (aka 'headOfEmptyIsMinusOne()') started.\n" + backtrace + Self.crashLine
        #expect(SwiftPMResults.crashes(inLog: twice).swiftTesting.isEmpty)
        // The test's frame merged into a thunk, above it the code under test with the name of another running test:
        // the macro's frames name the test of the thunk
        let merged = backtrace.replacingOccurrences(of: "EdgeTests.headOfEmptyIsMinusOne() + 1591", with: "partial apply for EdgeTests.headOfEmptyIsMinusOne() + 1591")
        let mergedLog = "◇ Test headOfEmptyIsMinusOne() started.\n◇ Test countUp() started.\n" + merged + Self.crashLine
        #expect(SwiftPMResults.crashes(inLog: mergedLog).swiftTesting == ["headOfEmptyIsMinusOne()"])
        // A running test with a display name without its function: the backtrace is not compared
        let mixed = "◇ Test headOfEmptyIsMinusOne() started.\n◇ Test \"Counts up\" started.\n" + backtrace + Self.crashLine
        #expect(SwiftPMResults.crashes(inLog: mixed).swiftTesting.isEmpty)
        // A test whose name begins with `run`
        #expect(SwiftPMResults.crashes(inLog: "◇ Test runsBackwards() started.\n" + Self.crashLine).swiftTesting == ["runsBackwards()"])
        #expect(SwiftPMResults.crashes(inLog: "◇ Test run with 5 tests in 2 suites started.\n◇ Test runsBackwards() started.\n" + Self.crashLine).swiftTesting == ["runsBackwards()"])
        // The only running test has a display name without its function, and the backtrace shows another test that started
        let another = "◇ Test \"Head of empty\" started.\n◇ Test headOfEmptyIsMinusOne() started.\n✔ Test headOfEmptyIsMinusOne() passed after 0.1 seconds.\n" + backtrace + Self.crashLine
        #expect(SwiftPMResults.crashes(inLog: another).swiftTesting.isEmpty)
        let sameName = "◇ Test headOfEmptyIsMinusOne() started.\n◇ Test headOfEmptyIsMinusOne() started.\n" + backtrace + Self.crashLine
        #expect(SwiftPMResults.crashes(inLog: sameName).swiftTesting.isEmpty)
        // The only running test has a display name without its function (no -v): it is the one that crashed
        let unnamed = "◇ Test \"Head of empty\" started.\n" + backtrace + Self.crashLine
        #expect(SwiftPMResults.crashes(inLog: unnamed).swiftTesting == ["\"Head of empty\""])
        // Another test started and ended, and the backtrace does not show it: the only running test is still the one
        // that crashed (#284)
        let endedElsewhere = "◇ Test \"Head of empty\" started.\n◇ Test countUp() started.\n✔ Test countUp() passed after 0.1 seconds.\n" + backtrace + Self.crashLine
        #expect(SwiftPMResults.crashes(inLog: endedElsewhere).swiftTesting == ["\"Head of empty\""])
    }

    @Test func oneEndOfATestNameOfTwoSuitesEndsOneOfThem() {
        let log = """
        ◇ Test initialState() started.
        ◇ Test initialState() started.
        ◇ Test other() started.
        ✔ Test initialState() passed after 0.001 seconds.
        ✔ Test other() passed after 0.001 seconds.
        \(Self.crashLine)
        """
        // The name that stays open was started twice: it does not tell which suite's test it is
        #expect(SwiftPMResults.crashes(inLog: log).swiftTesting.isEmpty)
        #expect(SwiftPMResults.crashes(inLog: log).swiftTestingRunning == ["initialState()"])
    }

    @Test func aSwiftTestingCrashWithSeveralRunningTestsAndNoBacktraceNamesNone() throws {
        let log = Self.runningTests + "\n" + Self.crashLine
        let crashes = SwiftPMResults.crashes(inLog: log)
        #expect(crashes.swiftTesting.isEmpty)
        #expect(crashes.swiftTestingRunning.count == 3)
        let summary = try #require(SwiftPMResults.summary(xctest: nil, crashedXCTests: [], testing: URL(fileURLWithPath: "/nonexistent/x-swift-testing.xml"), log: log))
        #expect(summary.hasCrash)
        #expect(summary.detection.tests.isEmpty)
        let judged = Judgement.classify(exitStatus: 1, timedOut: false, summary: summary, activated: true, timeout: 60, runnerErrorPattern: nil, baseline: nil)
        #expect(judged.status == .crash)
        #expect(judged.killedBy.isEmpty)
        #expect(summary.runningAtCrash == ["headOfEmptyIsMinusOne()", "\"Rounds half up\" (aka 'roundsHalfUp()')", "countUp()"])
        #expect(judged.detail == "crashed: the Swift Testing process exited with an unexpected signal while 3 of its tests were running (headOfEmptyIsMinusOne(), \"Rounds half up\" (aka 'roundsHalfUp()'), countUp()); its output does not tell which of them crashed")
        // One running test is the one that crashed
        let one = "◇ Test headOfEmptyIsMinusOne() started.\n" + Self.crashLine
        #expect(SwiftPMResults.crashes(inLog: one).swiftTesting == ["headOfEmptyIsMinusOne()"])
    }

    @Test func aFrameNamesATestByItsWholeFunction() {
        #expect(SwiftPMResults.frameNames(" 4 [ra]  0x1 Suite.f() + 12 in T.so", function: "f()"))
        #expect(SwiftPMResults.frameNames(" 4 [ra]  0x1 closure #1 in Suite.f(x:)", function: "f(x:)"))
        #expect(SwiftPMResults.frameNames(" 4 [ra]  0x1 f() + 12 in T.so", function: "f()"))
        #expect(!SwiftPMResults.frameNames(" 4 [ra]  0x1 Suite.af() + 12 in T.so", function: "f()"))
        #expect(!SwiftPMResults.frameNames(" 4 [ra]  0x1 Suite.f().getter + 12 in T.so", function: "f()"))
        #expect(SwiftPMResults.swiftTestingFunction("\"A (b) c\" (aka 'g(x:)')") == "g(x:)")
        #expect(SwiftPMResults.swiftTestingFunction("g(x:)") == "g(x:)")
        #expect(SwiftPMResults.swiftTestingFunction("\"A (b) c\"") == nil)
    }

    @Test func linuxFailureMessages() {
        let log = #"/tmp/work2/src/Tests/LogicKitTests/EdgeXCTests.swift:10: error: EdgeXCTests.testCountUp : XCTAssertEqual failed: ("4") is not equal to ("3") -"#
        #expect(SwiftPMResults.failureMessages(inLog: log).xctest == ["EdgeXCTests/testCountUp()": #"XCTAssertEqual failed: ("4") is not equal to ("3")"#])
    }

    @Test func linuxTestCaseLinesAreBoundaries() {
        let marker = Instrumenter.testTraceMarker + " R "
        let reach = TestReach.parse("""
        Test Case 'SubtotalTests.testA' started at 2026-12-11 08:17:40.675
        \(marker)3
        Test Case 'SubtotalTests.testA' passed (0.001 seconds)
        """)
        #expect(reach.tests[3] == ["SubtotalTests/testA"])
    }

    /// The layouts of the test products after `swift build --build-tests`, by toolchain and build system: the
    /// `.xctestrun` names the test targets, and without test products the error says where it looked.
    @Test func testProductsOfEachLayout() throws {
        let fm = FileManager.default
        func scratch(_ files: [String]) throws -> URL {
            let root = Scratch.unique("xcmutate-products")
            for file in files {
                let url = root.appendingPathComponent(file)
                try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data().write(to: url)
            }
            try fm.createDirectory(at: root, withIntermediateDirectories: true)
            return root
        }
        func targets(_ files: [String]) throws -> [String]? {
            let root = try scratch(files)
            defer { try? fm.removeItem(at: root) }
            return Xcode.writeSwiftPMXctestrun(scratchPath: root).map { TestSelector.testTargets(xctestrun: $0).map(\.name) }
        }
        // macOS: bundles in out/Products/Debug
        #expect(try targets(["out/Products/Debug/LogicKitTests.xctest/Contents/Info.plist", "out/Products/Debug/LogicKit.o"]) == ["LogicKitTests"])
        // Linux, Swift 6.3 with the native build system: one executable for all test targets
        #expect(try targets(["x86_64-unknown-linux-gnu/debug/LogicKitPackageTests.xctest"]) == ["LogicKitPackageTests"])
        // Linux, Swift 6.4: a library and its runner per test target, in a directory named after the platform
        #expect(try targets(["out/Products/Debug-linux-x86_64/DequeTests.so", "out/Products/Debug-linux-x86_64/DequeTests-test-runner",
                             "out/Products/Debug-linux-x86_64/HeapTests.so", "out/Products/Debug-linux-x86_64/HeapTests-test-runner",
                             "out/Products/Debug-linux-x86_64/DequeModule.so"]) == ["DequeTests", "HeapTests"])
        // A runner without its library is not a test product
        #expect(try targets(["out/Products/Debug-linux-x86_64/Tool-test-runner"]) == nil)

        let root = try scratch(["out/Products/Debug-linux-x86_64/DequeModule.so"])
        defer { try? fm.removeItem(at: root) }
        let message = Xcode.missingSwiftPMTestProducts(scratchPath: root)
        #expect(message.contains(root.appendingPathComponent("out/Products/Debug-linux-x86_64").path + " (DequeModule.so)"))
        #expect(!message.contains("Build/Products"))
    }
}

@Suite("--runner swiftpm: a nonzero exit without a failed test")
struct SwiftPMUnjudgedExitTests {
    /// The end of a run in which a library ended the Swift Testing process with exit(1) (a mutant that made an argument
    /// parser refuse a test's own command type), as `swift test` wrote it.
    static let log = """
    ◇ Test makeNames_interpolations() started.
    ◇ Test case passing 1 argument tcData → empty elements to isDefaultValue(tcData:) started.
    ✔ Test usageCustomization_helpMessage() passed after 0.001 seconds.


    ----------------------------------------------------------------------
    Validation failed for `M`:

    - Multiple (2) `Option` or `Flag` arguments are named "--".
    ----------------------------------------------------------------------


    Note: Some test targets reported failures:
    - ArgumentParserUnitTests (Swift Testing)
    """

    @Test func theLastOutputIsTheLastBlockBesidesTestLines() {
        #expect(SwiftPMResults.lastOutput(Self.log) == "Validation failed for `M`: - Multiple (2) `Option` or `Flag` arguments are named \"--\".")
        #expect(SwiftPMResults.lastOutput("◇ Test a() started.\n✔ Test a() passed after 0.001 seconds.\n") == nil)
        // Standard output before the test lines of standard error (Linux): the last block besides test lines
        #expect(SwiftPMResults.lastOutput("◇ Test a() started.\nInvalid name 'name': it must not start with a dash\n◇ Test b() started.\n✔ Test b() passed after 0.001 seconds.\n") == "Invalid name 'name': it must not start with a dash")
        #expect(SwiftPMResults.lastOutput("no test line at all\n") == "no test line at all")
        let long = "◇ Test a() started.\n" + String(repeating: "x", count: 400)
        #expect(SwiftPMResults.lastOutput(long)?.count == 300)
    }

    static func observation(driver: String?, summary: TestSummary? = nil) -> MutantObservation {
        var o = MutantObservation(key: "k", id: 15, attempt: 2, exitStatus: 1, timedOut: false, summary: summary, activated: true,
                                  runnerErrorPattern: nil, durationSeconds: 2.5, timeoutSeconds: 49)
        o.driver = driver
        o.lastOutput = SwiftPMResults.lastOutput(Self.log)
        o.logPath = "/work/logs/mutant-15-run2.log"
        return o
    }

    /// No test is known to have failed: no verdict, and the detail names the driver, what the process printed last
    /// and the log.
    @Test func theDetailNamesTheDriverTheLastOutputAndTheLog() {
        let result = Judgement.classify(Self.observation(driver: "swift test"), baseline: BaselineEvidence(testCount: 244, passedTests: 244, skippedTests: 0))
        #expect(result.status == .runnerError)
        #expect(result.killedBy.isEmpty)
        #expect(result.detail == "swift test exited with status 1 and no test failures were recorded; it printed last: \"Validation failed for `M`: - Multiple (2) `Option` or `Flag` arguments are named \"--\".\"; log: /work/logs/mutant-15-run2.log")
        // The XCTest file was read and every test in it passed: the same
        let passed = TestSummary(result: "Passed", totalTestCount: 30, passedTests: 30, failedTests: 0, skippedTests: 0, expectedFailures: 0, failures: [])
        #expect(Judgement.classify(Self.observation(driver: "swift test", summary: passed), baseline: nil).detail?.hasPrefix("swift test exited with status 1 and no test failures were recorded; it printed last:") == true)
        // xcodebuild keeps its name
        #expect(Judgement.classify(Self.observation(driver: nil), baseline: nil).detail?.hasPrefix("xcodebuild exited with status 1") == true)
        // A failed test is evidence: Killed, and nothing about the last output
        let failed = TestSummary(result: "Failed", totalTestCount: 244, passedTests: 243, failedTests: 1, skippedTests: 0, expectedFailures: 0,
                                 failures: [TestSummary.Failure(test: "S/t()", message: "Expectation failed")])
        let killed = Judgement.classify(Self.observation(driver: "swift test", summary: failed), baseline: BaselineEvidence(testCount: 244, passedTests: 244, skippedTests: 0))
        #expect(killed.status == .killed)
        #expect(killed.detail?.contains("printed last") == false)
    }

    /// The end of a run on Linux (Swift 6.4) in which a mutant removed the guard of a recursion's depth and a Swift
    /// Testing test recursed without a bound: the test started and never ended, the rest passed, and `swift test`
    /// exited with status 1 without SwiftPM's line about a signal and without Swift Testing's summary.
    static let overflowLog = """
    ◇ Test run started.
    ↳ Testing Library Version: 6.4.4 (e8fb4ac7ece3c3e)
    ◇ Suite "URL Encoded Form Tests" started.
    ◇ Test "Test Heavily Nested Array Parsing" started.
    ◇ Test "Test Custom Encode" started.
    ◇ Test case passing 1 argument value → "a" to "Test Raw Enum" started.
    ◇ Test "Test Raw Enum" started.
    ◇ Test decodesFlags() started.
    ✔ Test "Test Custom Encode" passed after 0.013 seconds.
    ✔ Test "Test Raw Enum" passed after 0.013 seconds.
    ✔ Test decodesFlags() passed after 0.013 seconds.
    2026-12-22T03:11:58+0000 info: method=POST path=/json [Vapor] Request
    ✔ Suite "Content Tests" passed after 0.038 seconds.
    Note: Some test targets reported failures:
      - VaporTests (Swift Testing)
    """

    @Test func theTestsThatStartedAndDidNotEndAreRead() {
        #expect(SwiftPMResults.unfinishedSwiftTesting(inLog: Self.overflowLog) == ["\"Test Heavily Nested Array Parsing\""])
        // Without a line that the process died from a signal, it is not a crash
        #expect(SwiftPMResults.crashes(inLog: Self.overflowLog).crashed == false)
        #expect(SwiftPMResults.crashes(inLog: Self.overflowLog).swiftTesting.isEmpty)
        #expect(SwiftPMResults.unfinishedSwiftTesting(inLog: "◇ Test a() started.\n✘ Test a() failed after 0.001 seconds with 1 issue.\n").isEmpty)
        #expect(SwiftPMResults.unfinishedSwiftTesting(inLog: Self.log) == ["makeNames_interpolations()"])
        // Only before Swift Testing's summary: after it, the process ran to its end
        #expect(SwiftPMResults.unfinishedSwiftTestingBeforeSummary(inLog: Self.overflowLog) == ["\"Test Heavily Nested Array Parsing\""])
        #expect(SwiftPMResults.unfinishedSwiftTestingBeforeSummary(inLog: Self.overflowLog
            + "\n\u{2718} Test run with 4 tests in 1 suite failed after 0.040 seconds with 1 issue.\n").isEmpty)
        #expect(SwiftPMResults.unfinishedSwiftTestingBeforeSummary(inLog: Self.overflowLog
            + "\n\u{2714} Test run with 4 tests in 1 suite passed after 0.040 seconds.\n").isEmpty)
    }

    /// The tests that were running when the process ended are named in the detail, which stays a RunnerError: exit(1)
    /// in a test gives the same lines.
    @Test func theDetailNamesTheSwiftTestingTestsThatDidNotEnd() {
        var o = Self.observation(driver: "swift test")
        o.lastOutput = SwiftPMResults.lastOutput(Self.overflowLog)
        o.unfinishedSwiftTesting = SwiftPMResults.unfinishedSwiftTesting(inLog: Self.overflowLog)
        let result = Judgement.classify(o, baseline: BaselineEvidence(testCount: 99, passedTests: 99, skippedTests: 0))
        #expect(result.status == .runnerError)
        #expect(result.killedBy.isEmpty)
        #expect(result.detail == "swift test exited with status 1 and no test failures were recorded; the Swift Testing process ended during \"Test Heavily Nested Array Parsing\", without SwiftPM's line about a signal (as after exit() in the tested code, or a stack overflow on Linux); it printed last: \"2026-12-22T03:11:58+0000 info: method=POST path=/json [Vapor] Request\"; log: /work/logs/mutant-15-run2.log")
        o.unfinishedSwiftTesting = ["a()", "b()", "c()"]
        #expect(Judgement.classify(o, baseline: nil).detail?.contains("ended during a(), b() and c(), without") == true)
        o.unfinishedSwiftTesting = (1...10).map { "t\($0)()" }
        #expect(Judgement.classify(o, baseline: nil).detail?.contains("ended during t1(), t2(), t3(), t4(), t5(), t6(), t7(), t8(), t9() and t10(), without") == true)
        o.unfinishedSwiftTesting = (1...13).map { "t\($0)()" }
        #expect(Judgement.classify(o, baseline: nil).detail?.contains("ended during t1(), t2(), t3(), t4(), t5(), t6(), t7(), t8(), t9(), t10() and 3 more, without") == true)
        // A failed test is evidence: Killed, and nothing about the tests that did not end
        let failed = TestSummary(result: "Failed", totalTestCount: 99, passedTests: 98, failedTests: 1, skippedTests: 0, expectedFailures: 0,
                                 failures: [TestSummary.Failure(test: "S/t()", message: "Expectation failed")])
        o.summary = failed
        #expect(Judgement.classify(o, baseline: nil).detail?.contains("ended during") == false)
    }
}

/// `--runner swiftpm` without `--parallel`: XCTest's lines in the log of one process, as `swift test` wrote them with
/// Swift 6.4.2 on macOS and Swift 6.3.3 on Linux (a probe package; dates shortened).
@Suite("--runner swiftpm: XCTest's lines in one process")
struct SwiftPMConsoleTests {
    static func macOS(_ body: String, failures: Int = 0, executed: Int = 2, skipped: Int = 0) -> String {
        let counts = "\t Executed \(executed) test\(executed == 1 ? "" : "s"), with \(skipped > 0 ? "\(skipped) test\(skipped == 1 ? "" : "s") skipped and " : "")\(failures) failure\(failures == 1 ? "" : "s") (0 unexpected) in 0.001 (0.002) seconds"
        let result = failures > 0 ? "failed" : "passed"
        return """
        Test Suite 'All tests' started at 2026-12-21 10:19:05.741.
        Test Suite 'ProbeTests.xctest' started at 2026-12-21 10:19:05.741.
        Test Suite 'ATests' started at 2026-12-21 10:19:05.742.
        \(body)
        Test Suite 'ATests' \(result) at 2026-12-21 10:19:05.744.
        \(counts)
        Test Suite 'ProbeTests.xctest' \(result) at 2026-12-21 10:19:05.744.
        \(counts)
        Test Suite 'All tests' \(result) at 2026-12-21 10:19:05.744.
        \(counts)
        """
    }

    static let twoPassed = """
    Test Case '-[ProbeTests.ATests test1Pass]' started.
    Test Case '-[ProbeTests.ATests test1Pass]' passed (0.000 seconds).
    Test Case '-[ProbeTests.ATests test2Pass]' started.
    Test Case '-[ProbeTests.ATests test2Pass]' passed (0.000 seconds).
    """

    @Test func everyTestThatEndsOnceIsRead() {
        guard case .complete(let cases, _) = SwiftPMResults.readConsole(Self.macOS(Self.twoPassed)) else { Issue.record("not complete"); return }
        #expect(cases.map(\.identifier) == ["ATests/test1Pass()", "ATests/test2Pass()"])
        #expect(cases.allSatisfy { $0.failure == nil && !$0.skipped })
        // A failure with its message line, and Swift Testing's lines after XCTest's
        let failed = Self.macOS("""
        Test Case '-[ProbeTests.ATests test1Pass]' started.
        Test Case '-[ProbeTests.ATests test1Pass]' passed (0.000 seconds).
        Test Case '-[ProbeTests.ATests test2Fail]' started.
        Tests/ProbeTests/ATests.swift:5: error: -[ProbeTests.ATests test2Fail] : XCTAssertEqual failed: ("1") is not equal to ("2") - probe failure
        Test Case '-[ProbeTests.ATests test2Fail]' failed (0.861 seconds).
        """, failures: 1) + "\n\u{25C7} Test run started.\n\u{2714} Test run with 2 tests in 0 suites passed after 0.001 seconds.\n"
        guard case .complete(let read, _) = SwiftPMResults.readConsole(failed) else { Issue.record("not complete"); return }
        #expect(read.map { $0.failure != nil } == [false, true])
        // Linux writes the names without the module, and the time after "started"
        let linux = """
        Test Suite 'All tests' started at 2026-12-21 01:47:01.086
        Test Suite 'ProbePackageTests.xctest' started at 2026-12-21 01:47:01.087
        Test Suite 'ATests' started at 2026-12-21 01:47:01.087
        Test Case 'ATests.test1Pass' started at 2026-12-21 01:47:01.087
        Test Case 'ATests.test1Pass' passed (0.0 seconds)
        Test Suite 'ATests' passed at 2026-12-21 01:47:01.088
        \t Executed 1 test, with 0 failures (0 unexpected) in 0.0 (0.0) seconds
        Test Suite 'ProbePackageTests.xctest' passed at 2026-12-21 01:47:01.088
        \t Executed 1 test, with 0 failures (0 unexpected) in 0.0 (0.0) seconds
        Test Suite 'All tests' passed at 2026-12-21 01:47:01.088
        \t Executed 1 test, with 0 failures (0 unexpected) in 0.0 (0.0) seconds
        """
        guard case .complete(let onLinux, _) = SwiftPMResults.readConsole(linux) else { Issue.record("not complete"); return }
        #expect(onLinux.map(\.identifier) == ["ATests/test1Pass()"])
        // A skipped test, counted among the executed ones
        let skipped = Self.macOS("""
        Test Case '-[ProbeTests.ATests testSkip]' started.
        Tests/ProbeTests/ATests.swift:23: -[ProbeTests.ATests testSkip] : Test skipped - probe skip
        Test Case '-[ProbeTests.ATests testSkip]' skipped (0.001 seconds).
        """, executed: 1, skipped: 1)
        guard case .complete(let skip, _) = SwiftPMResults.readConsole(skipped) else { Issue.record("not complete"); return }
        #expect(skip.map(\.skipped) == [true])
        // A test's output without a line break before XCTest's line
        let glued = Self.macOS(Self.twoPassed.replacingOccurrences(of: "Test Case '-[ProbeTests.ATests test1Pass]' passed", with: "....Test Case '-[ProbeTests.ATests test1Pass]' passed"))
        guard case .complete(let afterDots, _) = SwiftPMResults.readConsole(glued) else { Issue.record("not complete"); return }
        #expect(afterDots.count == 2)
        let gluedCounts = Self.macOS(Self.twoPassed).replacingOccurrences(of: "Test Suite 'ATests' passed at 2026-12-21 10:19:05.744.\n", with: "Test Suite 'ATests' passed at 2026-12-21 10:19:05.744.\nlog without a break")
        guard case .complete(let beforeCounts, _) = SwiftPMResults.readConsole(gluedCounts) else { Issue.record("not complete"); return }
        #expect(beforeCounts.count == 2)
        let gluedError = Self.macOS(Self.twoPassed.replacingOccurrences(of: "Test Case '-[ProbeTests.ATests test2Pass]' started.", with: "MyLib: error: not foundTest Case '-[ProbeTests.ATests test2Pass]' started."))
        guard case .complete(let afterError, _) = SwiftPMResults.readConsole(gluedError) else { Issue.record("not complete"); return }
        #expect(afterError.count == 2)
        // A performance test's measurement, and a failure whose message quotes XCTest's lines
        let measured = Self.macOS("""
        Test Case '-[ProbeTests.ATests test1Pass]' started.
        Tests/ProbeTests/ATests.swift:9: Test Case '-[ProbeTests.ATests test1Pass]' measured [Time, seconds] average: 0.001, relative standard deviation: 10.000%, values: [0.001, 0.001], name: "Time"
        Test Case '-[ProbeTests.ATests test1Pass]' passed (0.300 seconds).
        Test Case '-[ProbeTests.ATests test2Pass]' started.
        Tests/ProbeTests/ATests.swift:12: error: -[ProbeTests.ATests test2Pass] : XCTAssertEqual failed: ("Test Case '-[M.S t]' passed (0.1 seconds).") is not equal to ("Test Suite 'S' started")
        Test Case '-[ProbeTests.ATests test2Pass]' failed (0.001 seconds).
        """, failures: 1)
        guard case .complete(let withMeasure, _) = SwiftPMResults.readConsole(measured) else { Issue.record("not complete"); return }
        #expect(withMeasure.map { $0.failure != nil } == [false, true])
        // No XCTest line: the filter selected no XCTest test
        #expect(SwiftPMResults.readConsole("\u{25C7} Test run started.\n\u{2714} Test run with 1 test in 0 suites passed after 0.001 seconds.\n") == .complete([], outside: []))
    }

    @Test func aFailureOutsideTheTestsIsTheirSuites() throws {
        // A failure in the class's setUp(): the suite fails, none of its tests does (Swift 6.4.2, macOS)
        let log = """
        Test Suite 'Selected tests' started at 2026-12-21 12:15:54.328.
        Test Suite 'ProbeTests.xctest' started at 2026-12-21 12:15:54.328.
        Test Suite 'DTests' started at 2026-12-21 12:15:54.328.
        Tests/ProbeTests/ATests.swift:26: error: DTests : failed - probe class setUp
        Test Case '-[ProbeTests.DTests testD1]' started.
        Test Case '-[ProbeTests.DTests testD1]' passed (0.000 seconds).
        Test Case '-[ProbeTests.DTests testD2]' started.
        Test Case '-[ProbeTests.DTests testD2]' passed (0.000 seconds).
        Test Suite 'DTests' failed at 2026-12-21 12:15:54.329.
        \t Executed 2 tests, with 1 failure (0 unexpected) in 0.000 (0.001) seconds
        Test Suite 'ProbeTests.xctest' failed at 2026-12-21 12:15:54.329.
        \t Executed 2 tests, with 1 failure (0 unexpected) in 0.001 (0.001) seconds
        Test Suite 'Selected tests' failed at 2026-12-21 12:15:54.329.
        \t Executed 2 tests, with 1 failure (0 unexpected) in 0.001 (0.002) seconds
        """
        let reading = SwiftPMResults.readConsole(log)
        guard case .complete(let cases, let outside) = reading else { Issue.record("not complete"); return }
        #expect(cases.count == 2 && outside == ["DTests"])
        let summary = try #require(SwiftPMResults.summary(console: reading, testing: URL(fileURLWithPath: "/nonexistent/t.xml"), log: log))
        #expect(summary.failedTests == 1 && summary.totalTestCount == 2)
        #expect(summary.failures.first?.test == "DTests" && summary.failures.first?.message == "outside its tests: failed - probe class setUp")
    }

    @Test func linesThatATestPrintsLikeXCTestsOwnMakeTheRunUnreadable() {
        func unreadable(_ log: String) -> Bool { if case .unreadable = SwiftPMResults.readConsole(log) { true } else { false } }
        // Another test's end, written to standard error while a test runs (macOS: in place)
        #expect(unreadable(Self.macOS("""
        Test Case '-[ProbeTests.ATests test1Pass]' started.
        Test Case '-[ProbeTests.ATests test2Pass]' failed (0.001 seconds).
        Test Case '-[ProbeTests.ATests test1Pass]' passed (0.000 seconds).
        Test Case '-[ProbeTests.ATests test2Pass]' started.
        Test Case '-[ProbeTests.ATests test2Pass]' passed (0.000 seconds).
        """)))
        // Its own end, followed by XCTest's
        #expect(unreadable(Self.macOS("""
        Test Case '-[ProbeTests.ATests test1Pass]' started.
        Test Case '-[ProbeTests.ATests test1Pass]' failed (0.001 seconds).
        Test Case '-[ProbeTests.ATests test1Pass]' passed (0.000 seconds).
        Test Case '-[ProbeTests.ATests test2Pass]' started.
        Test Case '-[ProbeTests.ATests test2Pass]' passed (0.000 seconds).
        """, failures: 0)))
        // Printed to standard output and written when the process ended (macOS: after the last suite)
        #expect(unreadable(Self.macOS(Self.twoPassed) + "\nTest Case '-[ProbeTests.ATests test1Pass]' failed (0.001 seconds).\n"))
        // A test's own line that starts like the counts but is not: ignored
        guard case .complete = SwiftPMResults.readConsole(Self.macOS(Self.twoPassed.replacingOccurrences(of: "Test Case '-[ProbeTests.ATests test2Pass]' started.", with: "Executed migration for test database\nTest Case '-[ProbeTests.ATests test2Pass]' started."))) else { Issue.record("not read"); return }
        // A line of counts that follows no suite
        #expect(unreadable(Self.macOS("""
        Test Case '-[ProbeTests.ATests test1Pass]' started.
        Executed 3 tests, with 1 failure (0 unexpected) in 0.1 (0.1) seconds
        Test Case '-[ProbeTests.ATests test1Pass]' passed (0.000 seconds).
        Test Case '-[ProbeTests.ATests test2Pass]' started.
        Test Case '-[ProbeTests.ATests test2Pass]' passed (0.000 seconds).
        """)))
        // A name that is not -[Module.Suite test]
        #expect(unreadable(Self.macOS(Self.twoPassed.replacingOccurrences(of: "-[ProbeTests.ATests test1Pass]", with: "-[ProbeTests.ATests test1Pass extra]"))))
        // A test that starts while another runs, and a suite that starts inside a test
        #expect(unreadable(Self.macOS("""
        Test Case '-[ProbeTests.ATests test1Pass]' started.
        Test Case '-[ProbeTests.ATests test2Pass]' started.
        Test Case '-[ProbeTests.ATests test2Pass]' passed (0.000 seconds).
        Test Case '-[ProbeTests.ATests test1Pass]' passed (0.000 seconds).
        """)))
        #expect(unreadable(Self.macOS("""
        Test Case '-[ProbeTests.ATests test1Pass]' started.
        Test Suite 'Other' started at 2026-12-21 10:19:05.742.
        Test Suite 'Other' passed at 2026-12-21 10:19:05.742.
        \t Executed 0 tests, with 0 failures (0 unexpected) in 0.0 (0.0) seconds
        Test Case '-[ProbeTests.ATests test1Pass]' passed (0.000 seconds).
        Test Case '-[ProbeTests.ATests test2Pass]' started.
        Test Case '-[ProbeTests.ATests test2Pass]' passed (0.000 seconds).
        """)))
        // A suite that ends without its counts
        #expect(unreadable(Self.macOS(Self.twoPassed).replacingOccurrences(of: "Test Suite 'ATests' passed at 2026-12-21 10:19:05.744.\n\t Executed 2 tests, with 0 failures (0 unexpected) in 0.001 (0.002) seconds\n", with: "Test Suite 'ATests' passed at 2026-12-21 10:19:05.744.\n")))
        // Counts that do not match the tests read
        #expect(unreadable(Self.macOS(Self.twoPassed, executed: 3)))
        // A suite that passed with failures counted
        #expect(unreadable(Self.macOS(Self.twoPassed).replacingOccurrences(of: "with 0 failures", with: "with 1 failure")))
    }

    @Test func aProcessThatEndsInTheMiddleIsACrashOnlyWithASignal() {
        let cut = """
        Test Suite 'All tests' started at 2026-12-21 10:19:05.741.
        Test Suite 'ProbeTests.xctest' started at 2026-12-21 10:19:05.741.
        Test Suite 'ATests' started at 2026-12-21 10:19:05.742.
        Test Case '-[ProbeTests.ATests test1Pass]' started.
        Test Case '-[ProbeTests.ATests test1Pass]' passed (0.000 seconds).
        Test Case '-[ProbeTests.ATests test5Crash]' started.
        """
        let signal = "error: Process '/usr/bin/xctest /tmp/p/.build/out/Products/Debug/ProbeTests.xctest' exited with unexpected signal code 5\nProbeTests/ATests.swift:14: Fatal error: probe crash\n"
        guard case .crashed(let before, let open) = SwiftPMResults.readConsole(cut + "\n" + signal) else { Issue.record("not a crash"); return }
        #expect(before.map(\.identifier) == ["ATests/test1Pass()"])
        #expect(open?.identifier == "ATests/test5Crash()")
        // The same lines without a signal: a test that called exit(0) or exit(1). Not read as passed or failed
        if case .unreadable(let reason) = SwiftPMResults.readConsole(cut) {
            #expect(reason.contains("ATests/test5Crash() was running, without SwiftPM's line about a signal"))
        } else {
            Issue.record("read")
        }
        // A package whose path holds "swift-testing" crashes in XCTest
        let named = "error: Process '/usr/bin/xctest /tmp/swift-testing-extras/.build/out/Products/Debug/swift-testing-extrasPackageTests.xctest' exited with unexpected signal code 11\n"
        if case .crashed = SwiftPMResults.readConsole(cut + "\n" + named) {} else { Issue.record("not read as a crash of XCTest") }
        // Swift Testing's crash is not XCTest's
        let testing = "error: Process '/usr/bin/swiftpm-testing-helper --test-bundle-path /tmp/p/ProbeTests.xctest --testing-library swift-testing' exited with unexpected signal code 5\n"
        if case .crashed = SwiftPMResults.readConsole(cut + "\n" + testing) { Issue.record("read as a crash of XCTest") }
    }

    @Test func aCrashBetweenTestsIsACrash() throws {
        let log = """
        Test Suite 'All tests' started at 2026-12-21 10:19:05.741.
        Test Suite 'ProbeTests.xctest' started at 2026-12-21 10:19:05.741.
        Test Suite 'ATests' started at 2026-12-21 10:19:05.742.
        Test Case '-[ProbeTests.ATests test1Pass]' started.
        Test Case '-[ProbeTests.ATests test1Pass]' passed (0.000 seconds).
        error: Process '/usr/bin/xctest /tmp/p/ProbeTests.xctest' exited with unexpected signal code 11
        """
        let reading = SwiftPMResults.readConsole(log)
        #expect(reading == .crashed([SwiftPMResults.Case(classname: "ProbeTests.ATests", name: "test1Pass", failure: nil, skipped: false)], open: nil))
        let summary = try #require(SwiftPMResults.summary(console: reading, testing: URL(fileURLWithPath: "/nonexistent/t.xml"), log: log))
        #expect(summary.hasCrash && summary.failedTests == 1)
        // Before the first line of XCTest
        let early = "error: Process '/usr/bin/xctest /tmp/p/ProbeTests.xctest' exited with unexpected signal code 11\n"
        #expect(SwiftPMResults.readConsole(early) == .crashed([], open: nil))
        #expect(try #require(SwiftPMResults.summary(console: .crashed([], open: nil), testing: URL(fileURLWithPath: "/nonexistent/t.xml"), log: early)).hasCrash)
    }

    @Test func theSummaryOfACrashNamesTheTestThatWasRunning() throws {
        let dir = Scratch.unique("xcmutate-console")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let reading = SwiftPMResults.ConsoleReading.crashed([SwiftPMResults.Case(classname: "ProbeTests.ATests", name: "test1Pass", failure: nil, skipped: false)],
                                                            open: SwiftPMResults.Case(classname: "ProbeTests.ATests", name: "test5Crash", failure: nil, skipped: false))
        let log = "error: Process '/usr/bin/xctest /tmp/ProbeTests.xctest' exited with unexpected signal code 5\n"
        let summary = try #require(SwiftPMResults.summary(console: reading, testing: dir.appendingPathComponent("tests-swift-testing.xml"), log: log))
        #expect(summary.failures.map(\.test) == ["ATests/test5Crash()"])
        #expect(summary.failures.first?.message.hasPrefix("crashed") == true)
        #expect(summary.totalTestCount == 2 && summary.passedTests == 1)
        #expect(SwiftPMResults.summary(console: .unreadable("x"), testing: dir.appendingPathComponent("t.xml"), log: "") == nil)
    }
}

/// `swift test --parallel -v`: SwiftPM records an XCTest test by the status of its process, and with `-v` it prints
/// what each test process wrote when all have ended, in the order of its `[n/m] Testing` lines. The lines are those
/// of Swift 6.4.2 on macOS and of corelibs XCTest on Linux.
@Suite("--runner swiftpm: a test process that ends before its test under --parallel")
struct SwiftPMUnfinishedTests {
    static func output(_ body: String, ended: Bool = true, top: String = "Selected tests") -> String {
        "Test Suite '\(top)' started at 2026-12-21 18:11:11.540.\n" + body
            + (ended ? "\nTest Suite '\(top)' passed at 2026-12-21 18:11:11.542.\n\t Executed 1 test, with 0 failures (0 unexpected) in 0.001 (0.003) seconds" : "")
    }

    static let progress = """
    [1/4] Testing LibTests.ATests/testA
    [2/4] Testing LibTests.HelpTests/testCountsArguments
    [3/4] Testing LibTests.ObjTests/testO
    [4/4] Testing LibTests.Outer.InnerTests/testN
    """

    @Test func theOutputThatLacksItsEndIsThatOfTheTestInTheSameOrder() {
        let log = [
            Self.progress,
            Self.output("Test Case '-[LibTests.ATests testA]' started.\nTest Case '-[LibTests.ATests testA]' passed (0.001 seconds).\nhello"),
            Self.output("Test Case '-[LibTests.HelpTests testCountsArguments]' started.\nusage: tool [--help]", ended: false),
            // A class renamed with @objc(Renamed): XCTest names it by that name
            Self.output("Test Case '-[Renamed testO]' started.\nTest Case '-[Renamed testO]' passed (0.001 seconds).\nno line break at the end"),
            // A nested class: xctest runs no test for SwiftPM's name, and the process ends
            Self.output("Test Suite 'LibTests.xctest' started at 2026-12-21 18:11:11.635.\nTest Suite 'LibTests.xctest' passed at 2026-12-21 18:11:11.637."),
        ].joined(separator: "\n")
        let ends = SwiftPMResults.parallelEnds(log: log)
        #expect(ends.unknown == nil)
        #expect(ends.unfinished == [.init(specifier: "LibTests.HelpTests/testCountsArguments", printed: "usage: tool [--help]")])
        #expect(ends.unfinished.first?.identifier == "HelpTests/testCountsArguments()")
    }

    @Test func outputsThatDoNotMatchTheTestsAreNoEvidence() {
        let log = Self.progress + "\n" + Self.output("") + "\n" + Self.output("")
        #expect(SwiftPMResults.parallelEnds(log: log).unknown == "SwiftPM printed the output of 2 XCTest test processes for 4 tests")
        // A test that prints XCTest's lines of the outermost suite: they can stand for those of a process that ended
        // in the middle, so the ends are unknown
        let printedStart = "\nTest Suite 'Selected tests' started at 2026-12-21 18:11:11.540."
        let late = Self.progress + "\n" + [Self.output(""), Self.output(""), Self.output(""), Self.output("") + printedStart].joined(separator: "\n")
        #expect(SwiftPMResults.parallelEnds(log: late).unknown == "a test printed XCTest's line of the outermost suite: 5 lines that it started and 4 that it ended for 4 XCTest tests")
        // A printed pair, and a process that ended in the middle: as many lines as tests, but one output has two ends
        let pair = printedStart + "\nTest Suite 'Selected tests' passed at 2026-12-21 18:11:11.541."
        let hidden = "[1/3] Testing LibTests.ATests/testA\n[2/3] Testing LibTests.BTests/testB\n[3/3] Testing LibTests.CTests/testC\n"
            + [Self.output("") + pair, Self.output("", ended: false), Self.output("")].joined(separator: "\n")
        #expect(SwiftPMResults.parallelEnds(log: hidden).unknown != nil)
        let record = SwiftPMResults.parallelEnds(log: Self.progress + "\n", record: [Self.output("") + pair, Self.output(""), Self.output(""), Self.output("")].joined(separator: "\n"))
        #expect(record.unknown?.hasPrefix("a test printed XCTest's line of the outermost suite") == true)
        #expect(SwiftPMResults.parallelEnds(log: Self.progress).unknown?.hasPrefix("SwiftPM printed no line of XCTest") == true)
        // No line of SwiftPM about XCTest processes: nothing is known
        #expect(SwiftPMResults.parallelEnds(log: "◇ Test run started.\n").unknown == "SwiftPM wrote no line about the XCTest test processes")
        // A test that prints XCTest's line of the outermost suite: no verdict
        let printing = Self.progress + "\n" + [
            Self.output("Test Suite 'Selected tests' started at 2026-12-21 18:11:11.540."),
            Self.output(""), Self.output(""), Self.output(""),
        ].joined(separator: "\n")
        #expect(SwiftPMResults.parallelEnds(log: printing).unknown?.hasPrefix("a test printed XCTest's line of the outermost suite: 5 lines") == true)
        // Such a line in the middle of a line is not XCTest's
        let glued = Self.progress + "\n" + [Self.output("text Test Suite 'Selected tests' started at 2026-12-21"), Self.output(""), Self.output(""), Self.output("")].joined(separator: "\n")
        #expect(SwiftPMResults.parallelEnds(log: glued) == SwiftPMResults.ParallelEnds())
    }

    /// Another kind of progress output (no lines `[n/m]`): the outputs are counted against the tests of the result file
    @Test func withoutSwiftPMsLinesTheOutputsAreCounted() {
        let ended = [Self.output(""), Self.output("")].joined(separator: "\n")
        #expect(SwiftPMResults.parallelEnds(log: ended, tests: 2) == SwiftPMResults.ParallelEnds(named: false))
        let one = [Self.output(""), Self.output("", ended: false)].joined(separator: "\n")
        #expect(SwiftPMResults.parallelEnds(log: one, tests: 2).unknown?.hasPrefix("1 of the 2 XCTest test processes ended before their test did") == true)
    }

    /// Swift Testing's lines after the outputs of XCTest are not the last process's; a test's own line like them is
    @Test func swiftTestingsLinesEndTheLastOutput() {
        let log = "[1/1] Testing LibTests.HelpTests/testCountsArguments\n" + Self.output("")
            + "\n\u{25C7} Test run started.\nconfig.yml:3: error: key : bad\n\u{2714} Test run with 1 test passed after 0.001 seconds.\n"
        #expect(SwiftPMResults.parallelEnds(log: log).failedInOutput.isEmpty)
        let own = "[1/1] Testing LibTests.HelpTests/testCountsArguments\n" + Self.output("\u{2714} Test Done")
        #expect(SwiftPMResults.parallelEnds(log: own) == SwiftPMResults.ParallelEnds())
    }

    @Test func linuxOutputs() {
        let log = """
        [1/2] Testing LibTests.ATests/testA
        [2/2] Testing LibTests.ATests/testB
        Test Suite 'Selected tests' started at 2026-12-21 08:17:40.670
        Test Case 'ATests.testA' started at 2026-12-21 08:17:40.675
        Test Case 'ATests.testA' passed (0.001 seconds)
        Test Suite 'Selected tests' passed at 2026-12-21 08:17:40.676
        \t Executed 1 test, with 0 failures (0 unexpected) in 0.001 (0.001) seconds
        Test Suite 'Selected tests' started at 2026-12-21 08:17:40.690
        Test Case 'ATests.testB' started at 2026-12-21 08:17:40.691
        """
        #expect(SwiftPMResults.parallelEnds(log: log).unfinished.map(\.specifier) == ["LibTests.ATests/testB"])
    }

    /// The run that records the tests of --select-tests reach: XCTest's lines from the first switch on are in the record
    @Test func theRecordHoldsTheEndsOfTheTracedRun() {
        // A switch reached before XCTest's first line: the start lines are in the record too
        let early = Self.progress + "\n"
        let all = (0..<4).map { _ in Self.output("") }.joined(separator: "\n")
        #expect(SwiftPMResults.parallelEnds(log: early, record: all) == SwiftPMResults.ParallelEnds(named: false))
        let log = Self.progress + "\n" + [Self.output("", ended: false), Self.output("", ended: false), Self.output(""), Self.output("")].joined(separator: "\n")
        let record = "__xcmutate R 2\nTest Suite 'Selected tests' passed at 2026-12-21 17:47:53.887.\n"
        #expect(SwiftPMResults.parallelEnds(log: log, record: record).unknown?.hasPrefix("1 of the 4 XCTest test processes ended") == true)
        #expect(SwiftPMResults.parallelEnds(log: log, record: record + record) == SwiftPMResults.ParallelEnds(named: false))
    }

    static let xunit = """
    <?xml version="1.0" encoding="UTF-8"?>
    <testsuites>
    <testsuite name="TestResults" errors="0" tests="2" failures="1" time="0.9">
    <testcase classname="ToolTests.ParserTests" name="testHelp" time="0.3">
    FAILURE_A</testcase>
    <testcase classname="CoreTests.ParserTests" name="testHelp" time="0.3">
    FAILURE_B</testcase>
    </testsuite>
    </testsuites>
    """
    static let failure = "<failure message=\"failed\"></failure>\n"
    static let progressOfTwo = "[1/2] Testing ToolTests.ParserTests/testHelp\n[2/2] Testing CoreTests.ParserTests/testHelp\n"

    static func summary(a: Bool, b: Bool, endedA: Bool, failedLineA: Bool, endedB: Bool, crashB: Bool = false) throws -> (summary: TestSummary?, noEvidence: (reason: String, printed: String?)?) {
        let file = try SwiftPMRunnerTests.write(Self.xunit.replacingOccurrences(of: "FAILURE_A", with: a ? Self.failure : "").replacingOccurrences(of: "FAILURE_B", with: b ? Self.failure : ""), nil)
        // SwiftPM's line about a process that died comes among its lines while the processes run, before the outputs
        let log = Self.progressOfTwo
            + (crashB ? "error: Process '/usr/bin/xctest -XCTest CoreTests.ParserTests/testHelp /tmp/LibPackageTests.xctest' exited with unexpected signal code 5\n" : "")
            + Self.output("Test Case '-[ToolTests.ParserTests testHelp]' started." + (failedLineA ? "\n/tmp/Tests/ParserTests.swift:4: error: -[ToolTests.ParserTests testHelp] : XCTAssertTrue failed\nTest Case '-[ToolTests.ParserTests testHelp]' failed (0.001 seconds)." : ""), ended: endedA) + "\n"
            + Self.output("Test Case '-[CoreTests.ParserTests testHelp]' started.\nerror: a name is needed", ended: endedB) + "\n"
        return SwiftPMResults.parallelSummary(xctest: file, testing: SwiftPMResults.swiftTestingFile(for: file), log: log)
    }

    @Test func aTestThatDidNotEndIsNeitherAPassNorAFailure() throws {
        // exit(0) in CoreTests' test, ToolTests' test of the same name passed: no evidence
        let passed = try Self.summary(a: false, b: false, endedA: true, failedLineA: false, endedB: false)
        #expect(passed.summary == nil)
        #expect(passed.noEvidence?.reason.hasPrefix("the process of ParserTests/testHelp() ended before the test did, without a signal") == true)
        #expect(passed.noEvidence?.printed == "error: a name is needed")
        // exit(1): SwiftPM's failure without XCTest's line is no evidence either
        #expect(try Self.summary(a: false, b: true, endedA: true, failedLineA: false, endedB: false).summary == nil)
        // A real failure of the test of the same name in the other module is kept, and decides
        let killed = try Self.summary(a: true, b: true, endedA: true, failedLineA: true, endedB: false)
        #expect(killed.noEvidence == nil)
        #expect(killed.summary?.failedTests == 1 && killed.summary?.totalTestCount == 2)
        // A crash is a crash
        let crashed = try Self.summary(a: false, b: true, endedA: true, failedLineA: false, endedB: false, crashB: true)
        #expect(crashed.summary?.hasCrash == true)
        // Both ended
        #expect(try Self.summary(a: false, b: false, endedA: true, failedLineA: false, endedB: true).summary?.result == "Passed")
        // exit(1) after the processes all wrote their ends (a test that ended its process in tearDown, say): no line of
        // XCTest that the test failed, no evidence
        let late = try Self.summary(a: false, b: true, endedA: true, failedLineA: false, endedB: true)
        #expect(late.summary == nil && late.noEvidence?.reason.hasPrefix("SwiftPM records ParserTests/testHelp() as failed") == true)
    }

    /// With `-v` SwiftPM prints what every test process wrote, also one that passed: a line like SwiftPM's about a
    /// process that died that names a test the result file lists as passed is one that a test printed.
    @Test func aCrashLineThatATestPrintedIsNotACrash() throws {
        func file(failedB: Bool) throws -> URL {
            try SwiftPMRunnerTests.write("""
            <?xml version="1.0" encoding="UTF-8"?>
            <testsuites>
            <testsuite name="TestResults" errors="0" tests="2" failures="\(failedB ? 1 : 0)" time="0.9">
            <testcase classname="LibTests.ATests" name="testA" time="0.3"></testcase>
            <testcase classname="LibTests.BTests" name="testB" time="0.3">\(failedB ? "<failure message=\"failed\"></failure>" : "")</testcase>
            </testsuite>
            </testsuites>
            """, nil)
        }
        let passing = try file(failedB: false)
        let testing = SwiftPMResults.swiftTestingFile(for: passing)
        let progress = "[1/2] Testing LibTests.ATests/testA\n[2/2] Testing LibTests.BTests/testB\n"
        let fake = "error: Process '/tmp/LibPackageTests.xctest LibTests.BTests/testB' exited with unexpected signal code 11"
        // Printed by test A, or by test B itself after XCTest's last line, about test B, which passed; or about another
        // process. A line like SwiftPM's `[n/m] Testing …` in an output is a test's too
        let other = "error: Process '/usr/bin/git status' exited with unexpected signal code 9"
        for log in [progress + Self.output(fake) + "\n" + Self.output(""), progress + Self.output("") + "\n" + Self.output("") + "\n" + fake,
                    progress + Self.output(other) + "\n" + Self.output(""), progress + Self.output("[1/3] Testing connection") + "\n" + Self.output("[2/2] Testing LibTests.BTests/testB")] {
            let passed = SwiftPMResults.parallelSummary(xctest: passing, testing: testing, log: log)
            #expect(passed.summary?.failedTests == 0 && passed.noEvidence == nil)
        }
        // SwiftPM's own line about test B, whose process died (the result file lists it as failed), wherever it is
        let failing = try file(failedB: true)
        for log in [fake + "\n" + progress + Self.output("") + "\n" + Self.output("", ended: false),
                    progress + fake + "\n" + Self.output("") + "\n" + Self.output("", ended: false),
                    progress + Self.output("") + "\n" + Self.output("", ended: false) + "\n" + fake] {
            #expect(SwiftPMResults.parallelSummary(xctest: failing, testing: testing, log: log).summary?.hasCrash == true)
        }
        // A line about Swift Testing's process, whose result file is complete: a test printed it
        let testingLine = "error: Process '/x/swiftpm-testing-helper --testing-library swift-testing' exited with unexpected signal code 11"
        try "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<testsuites>\n</testsuites>\n".write(to: testing, atomically: true, encoding: .utf8)
        #expect(SwiftPMResults.parallelSummary(xctest: passing, testing: testing, log: progress + Self.output(testingLine) + "\n" + Self.output("")).summary?.hasCrash == false)
        // Cut off, as when Swift Testing's process died
        try "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<testsuites>\n".write(to: testing, atomically: true, encoding: .utf8)
        #expect(SwiftPMResults.parallelSummary(xctest: passing, testing: testing, log: progress + Self.output("") + "\n" + Self.output("") + "\n" + testingLine).summary?.hasCrash == true)
        try? FileManager.default.removeItem(at: testing)
        // The Linux executable of Swift 6.4
        let runner = "error: Process '/tmp/Debug-linux/LibPackageTests-test-runner LibTests.BTests/testB' exited with unexpected signal code 5\n"
        #expect(SwiftPMResults.parallelSummary(xctest: failing, testing: testing, log: progress + runner + Self.output("") + "\n" + Self.output("", ended: false)).summary?.hasCrash == true)
    }

    /// Swift 6.4 on Linux runs the Swift Testing tests of each test target in a process of its own. When one of them
    /// dies, the result file made from theirs is complete and holds the other targets' tests only (seen in a package
    /// with two test targets, `ATests` and `BTests`, in which a test of `ATests` read `[][0]`).
    @Test func aCrashOfTheSwiftTestingProcessOfOneOfSeveralTargetsIsACrash() throws {
        let xctest = try SwiftPMRunnerTests.write("""
        <?xml version="1.0" encoding="UTF-8"?>
        <testsuites>
        <testsuite name="TestResults" errors="0" tests="0" failures="0" time="0.0">
        </testsuite>
        </testsuites>
        """, nil)
        let testing = SwiftPMResults.swiftTestingFile(for: xctest)
        defer { try? FileManager.default.removeItem(at: testing) }
        func merged(_ classnames: [String]) throws {
            let cases = classnames.enumerated().map { "<testcase classname=\"\($0.element)\" name=\"t\($0.offset)()\" time=\"0.0003\"/>" }
            try (["<testsuites>", "<testsuite name=\"TestResults\" errors=\"0\" tests=\"\(cases.count)\" failures=\"0\" skipped=\"0\" time=\"0.001\">"]
                 + cases + ["</testsuite>", "</testsuites>"]).joined(separator: "\n").write(to: testing, atomically: true, encoding: .utf8)
        }
        func line(_ target: String) -> String {
            "error: Process '/w/.build/x86_64-unknown-linux-gnu/debug/\(target)-test-runner --skip-build --parallel -v --xunit-output /tmp/swiftpm-test-output-.H4QUH0/xunit-1-\(target).xml --testing-library swift-testing' exited with unexpected signal code 4"
        }
        let log = """
        \u{25C7} Test a1() started.
        \u{25C7} Test a2() started.
        Swift/ContiguousArrayBuffer.swift:695: Fatal error: Index out of range
        *** Program crashed: Illegal instruction at 0x0000 ***
        \(line("ATests"))
        \u{25C7} Test b1() started.
        \u{2714} Test b1() passed after 0.001 seconds.
        \u{2714} Test run with 1 test in 1 suite passed after 0.003 seconds.
        """
        #expect(SwiftPMResults.swiftTestingTarget(ofCrashLine: Substring(line("ATests"))) == "ATests")
        // The module of a target whose name is not an identifier
        #expect(SwiftPMResults.swiftTestingTarget(ofCrashLine: Substring(line("My-Tests"))) == "My_Tests")
        #expect(SwiftPMResults.swiftTestingTarget(ofCrashLine: Substring(line("2Tests"))) == "_2Tests")
        #expect(SwiftPMResults.swiftTestingTarget(ofCrashLine: "error: Process '/x/swiftpm-testing-helper --testing-library swift-testing' exited with unexpected signal code 11") == nil)
        try merged(["BTests", "BTests.Suite"])
        let both: Set<String> = ["ATests", "BTests"]
        let crashed = try #require(SwiftPMResults.parallelSummary(xctest: xctest, testing: testing, log: log, testingModules: both).summary)
        #expect(crashed.hasCrash && crashed.failedTests > 0)
        #expect(crashed.failures.first?.message.contains("Swift Testing process") == true)
        // ATests's Swift Testing tests are not known to have run without mutants (or this run does not select them):
        // its tests would be missing from the file anyway, and the line can be a test's
        #expect(SwiftPMResults.parallelSummary(xctest: xctest, testing: testing, log: log, testingModules: ["BTests"]).summary?.hasCrash == false)
        // ATests's process ran to its end: its tests are in the file, and the line is one that a test printed
        try merged(["ATests", "BTests"])
        #expect(SwiftPMResults.parallelSummary(xctest: xctest, testing: testing, log: log, testingModules: both).summary?.hasCrash == false)
        try merged(["ATests.Suite", "BTests"])
        #expect(SwiftPMResults.parallelSummary(xctest: xctest, testing: testing, log: log, testingModules: both).summary?.hasCrash == false)
        // Cut off (Swift 6.3, one process for all targets): as before
        try "<testsuites>\n".write(to: testing, atomically: true, encoding: .utf8)
        #expect(SwiftPMResults.parallelSummary(xctest: xctest, testing: testing, log: log).summary?.hasCrash == true)
        // The tests of a result file that is complete, by module, as `swift test --filter` names them; none of one that
        // is cut off
        #expect(SwiftPMResults.testsOfCompleteFile(testing).isEmpty)
        try merged(["ATests.Suite", "BTests"])
        let tests = SwiftPMResults.testsOfCompleteFile(testing)
        #expect(tests == ["ATests": ["ATests.Suite/t0()"], "BTests": ["BTests.t1()"]])
        // The targets of which a run selects one of these tests: --select-tests reach narrows to XCTest's class in
        // ATests, which leaves out every Swift Testing test of ATests
        #expect(Xcode.selectedModules(tests, only: [], skip: []) == both)
        #expect(Xcode.selectedModules(tests, only: ["ATests/XCTSuite/testX", "BTests/t1()"], skip: []) == ["BTests"])
        #expect(Xcode.selectedModules(tests, only: ["ATests/Suite"], skip: []) == ["ATests"])
        #expect(Xcode.selectedModules(tests, only: ["ATests"], skip: []) == ["ATests"])
        #expect(Xcode.selectedModules(tests, only: [], skip: ["ATests/Suite"]) == ["BTests"])
        #expect(Xcode.selectedModules(tests, only: [], skip: ["BTests"]) == ["ATests"])
        #expect(Xcode.selectedModules(["ATests": ["ATests.Suite/t0()", "ATests.Suite/t2()"]], only: [], skip: ["ATests/Suite/t0()"]) == ["ATests"])
        // A function with argument labels, as the result file names it (without its source location)
        let labeled = ["ATests": Set(["ATests.Suite/t0(x:)"]), "BTests": Set(["BTests.Suite/t0()"])]
        #expect(Xcode.selectedModules(labeled, only: [], skip: ["ATests/Suite/t0(x:)"]) == ["BTests"])
        #expect(Xcode.selectedModules(labeled, only: ["ATests/Suite/t0(x:)"], skip: []) == ["ATests"])
        #expect(Xcode.selectedModules(labeled, only: [], skip: ["BTests/Suite/t0()"]) == ["ATests"])
        #expect(Xcode.selectedModules(["ATests": ["ATests.Suite/t0(x:)"]], only: ["ATests/Suite/t0()"], skip: []).isEmpty)
    }

    /// SwiftPM joins a process's standard output and standard error: XCTest's suite line can follow a test's text on
    /// the same line
    @Test func aSuiteLineAfterATestsTextCounts() {
        let glued = "[1/1] Testing LibTests.NoisyTests/testNoisy\nTest Suite 'Selected tests' started at 2026-12-22 07:37:17.773.\nlog line 4993 with some text tTest Suite 'Selected tests' passed at 2026-12-22 07:37:17.788."
        #expect(SwiftPMResults.parallelEnds(log: glued) == SwiftPMResults.ParallelEnds())
        // Text that a test printed with such a line inside is not XCTest's line
        let printed = "[1/1] Testing LibTests.NoisyTests/testNoisy\nTest Suite 'Selected tests' started at 2026-12-22 07:37:17.773.\nlog: Test Suite 'Selected tests' passed at 2026-12-22 07:37:17.788. (copied)"
        #expect(SwiftPMResults.parallelEnds(log: printed).unfinished.map(\.specifier) == ["LibTests.NoisyTests/testNoisy"])
    }

    /// `--test-arg --no-parallel` after the tool's `--parallel`: SwiftPM writes no result file for XCTest, and the
    /// outputs are not read (XCTest ran in one process)
    @Test func withoutXCTestsResultFileTheOutputsAreNotRead() throws {
        let missing = Scratch.unique("absent", suffix: "/tests.xml")
        let log = "Test Suite 'All tests' started at 2026-12-22 08:30:00.000.\nTest Suite 'All tests' passed at 2026-12-22 08:30:00.100.\n\t Executed 2 tests, with 0 failures (0 unexpected) in 0.001 (0.002) seconds"
        #expect(SwiftPMResults.parallelSummary(xctest: missing, testing: SwiftPMResults.swiftTestingFile(for: missing), log: log).noEvidence == nil)
    }

    /// XCTest's issue line names the test of its output or its class; a library's line of the same shape does not
    @Test func anIssueLineNamesTheTestOfItsOutput() throws {
        let xunit = """
        <?xml version="1.0" encoding="UTF-8"?>
        <testsuites>
        <testsuite name="TestResults" errors="0" tests="1" failures="1" time="0.9">
        <testcase classname="LibTests.ConfigTests" name="testLoads" time="0.3">
        <failure message="failed"></failure>
        </testcase>
        </testsuite>
        </testsuites>
        """
        let file = try SwiftPMRunnerTests.write(xunit, nil)
        let testing = SwiftPMResults.swiftTestingFile(for: file)
        let progress = "[1/1] Testing LibTests.ConfigTests/testLoads\n"
        // A parser's diagnostic, then exit(1)
        let library = progress + Self.output("settings.yml:3: error: key : unknown value", ended: false)
        #expect(SwiftPMResults.parallelSummary(xctest: file, testing: testing, log: library).summary == nil)
        // XCTest's lines on Linux: the test, and the class (in setUp())
        for line in ["/src/Tests/ConfigTests.swift:9: error: ConfigTests.testLoads : XCTAssertTrue failed",
                     "/src/Tests/ConfigTests.swift:4: error: ConfigTests : XCTAssertTrue failed",
                     "/src/Tests/ConfigTests.swift:9: error: -[LibTests.ConfigTests testLoads] : XCTAssertTrue failed"] {
            #expect(SwiftPMResults.parallelSummary(xctest: file, testing: testing, log: progress + Self.output(line, ended: false)).summary?.failedTests == 1)
        }
        // Another test's name is not this test's failure
        let other = progress + Self.output("/src/Tests/ConfigTests.swift:9: error: ConfigTests.testSaves : XCTAssertTrue failed", ended: false)
        #expect(SwiftPMResults.parallelSummary(xctest: file, testing: testing, log: other).summary == nil)
    }

    /// An assertion that failed before the process ended is evidence; so is a crash, whatever the outputs say.
    @Test func whatDecidesComesFirst() throws {
        let xunit = """
        <?xml version="1.0" encoding="UTF-8"?>
        <testsuites>
        <testsuite name="TestResults" errors="0" tests="1" failures="1" time="0.9">
        <testcase classname="LibTests.HelpTests" name="testCountsArguments" time="0.3">
        <failure message="failed"></failure>
        </testcase>
        </testsuite>
        </testsuites>
        """
        let file = try SwiftPMRunnerTests.write(xunit, nil)
        let testing = SwiftPMResults.swiftTestingFile(for: file)
        let asserted = "[1/1] Testing LibTests.HelpTests/testCountsArguments\n" + Self.output("""
        Test Case '-[LibTests.HelpTests testCountsArguments]' started.
        /tmp/Tests/HelpTests.swift:6: error: -[LibTests.HelpTests testCountsArguments] : XCTAssertEqual failed: ("0") is not equal to ("2")
        """, ended: false)
        let killed = SwiftPMResults.parallelSummary(xctest: file, testing: testing, log: asserted)
        #expect(killed.summary?.failures.first?.message == #"XCTAssertEqual failed: ("0") is not equal to ("2")"#)
        // A crash before XCTest's first line: the outputs do not match the tests, and the crash decides
        // SwiftPM writes its line about the process that died before its line `[n/m]` for that test
        let crash = "error: Process '/usr/bin/xctest -XCTest LibTests.HelpTests/testCountsArguments /tmp/LibPackageTests.xctest' exited with unexpected signal code 5\n[1/1] Testing LibTests.HelpTests/testCountsArguments\n"
        #expect(SwiftPMResults.parallelSummary(xctest: file, testing: testing, log: crash).summary?.hasCrash == true)
        // A class renamed with @objc(Renamed), and a failure in the class's setUp(): the process's own lines are evidence
        let renamed = "[1/1] Testing LibTests.HelpTests/testCountsArguments\n" + Self.output("""
        Test Case '-[Renamed testCountsArguments]' started.
        /tmp/Tests/HelpTests.swift:6: error: -[Renamed testCountsArguments] : XCTAssertEqual failed
        Test Case '-[Renamed testCountsArguments]' failed (0.001 seconds).
        """)
        #expect(SwiftPMResults.parallelSummary(xctest: file, testing: testing, log: renamed).summary?.failedTests == 1)
        let outside = "[1/1] Testing LibTests.HelpTests/testCountsArguments\n" + Self.output("""
        /tmp/Tests/HelpTests.swift:3: error: HelpTests : XCTAssertTrue failed
        Test Suite 'HelpTests' failed at 2026-12-21 18:11:11.541.
        """, ended: false) + "\nTest Suite 'Selected tests' failed at 2026-12-21 18:11:11.542."
        #expect(SwiftPMResults.parallelSummary(xctest: file, testing: testing, log: outside).summary?.failedTests == 1)
        // A sanitizer's report
        let sanitizer = "[1/1] Testing LibTests.HelpTests/testCountsArguments\n" + Self.output("==4242==ERROR: AddressSanitizer: heap-buffer-overflow on address 0x1", ended: false)
        #expect(SwiftPMResults.parallelSummary(xctest: file, testing: testing, log: sanitizer).summary?.failedTests == 1)
        // A library's own diagnostic, then exit(1): not XCTest's line, no evidence
        let library = "[1/1] Testing LibTests.HelpTests/testCountsArguments\n" + Self.output("input.swift:3: error: unknown option '--x'", ended: false)
        #expect(SwiftPMResults.parallelSummary(xctest: file, testing: testing, log: library).summary == nil)
        // Outputs that cannot be told apart (no line of SwiftPM about the processes): a failure needs XCTest's line
        // that names the test
        #expect(SwiftPMResults.parallelSummary(xctest: file, testing: testing, log: "input.swift:3: error: unknown option\n").summary == nil)
        let named = "/tmp/Tests/HelpTests.swift:6: error: -[LibTests.HelpTests testCountsArguments] : XCTAssertEqual failed\n"
        #expect(SwiftPMResults.parallelSummary(xctest: file, testing: testing, log: named).summary?.failedTests == 1)
        // The traced run: an assertion's line in the record is evidence
        let tracedFailure = SwiftPMResults.parallelSummary(xctest: file, testing: testing, log: "[1/1] Testing LibTests.HelpTests/testCountsArguments\n", record: named)
        #expect(tracedFailure.summary?.failedTests == 1)
        // A crash in the record of the traced run
        let traced = SwiftPMResults.parallelSummary(xctest: file, testing: testing, log: crash, record: "__xcmutate R 1\n")
        #expect(traced.summary?.hasCrash == true && traced.noEvidence == nil)
    }
}

/// `--runner swiftpm` on Linux: SwiftPM lists the XCTest tests with `<package>-test-runner --dump-tests-json` before
/// it runs them, and corelibs XCTest makes an object of every test class for the list. A mutant that traps in the
/// initializer of a test's stored property ends that process (#623).
@Suite("--runner swiftpm: a crash while SwiftPM lists the tests")
struct SwiftPMListingCrashTests {
    /// The end of the log of such a run (Swift 6.4, Linux; paths shortened). SwiftPM prints the compiler's lines of
    /// the manifest after its error.
    static func log(_ exit: String = "signalled(4)", indent: String = "") -> String {
        """
        [3/3] Write swift-version--1AB21518FC5DEDBE.txt
        \(indent)error: \(exit): /__w/_temp/xcmutate-work/DerivedData/SwiftPM/out/Products/Debug-linux-x86_64/SystemTests-test-runner --dump-tests-json output:
            SystemPackage/FilePathParsing.swift:43: Assertion failed
            *** Program crashed: Illegal instruction at 0x00007f2c1e8a5c2f ***
            Thread 0 "SystemTests-tes" crashed:
            0  _assertionFailure(_:_:file:line:flags:) + 303 in libswiftCore.so
            1  SystemString._hasTrailingSeparator() at /__w/_temp/xcmutate-work/src/Sources/System/FilePath/FilePathParsing.swift:43:5
        warning: 'src': /usr/bin/swift-frontend -frontend -c -primary-file /__w/_temp/xcmutate-work/src/Package.swift -target x86_64-unknown-linux-gnu
        """
    }

    static let baseline = BaselineEvidence(testCount: 425, passedTests: 425, skippedTests: 0)

    static func observation(_ summary: TestSummary?, log: String, activated: Bool = true) -> MutantObservation {
        var o = MutantObservation(key: "k", id: 221, attempt: 1, exitStatus: 1, timedOut: false, summary: summary, activated: activated,
                                  runnerErrorPattern: nil, durationSeconds: 3, timeoutSeconds: 60)
        o.driver = "swift test"
        if summary.map({ $0.failedTests == 0 }) ?? true {
            o.lastOutput = SwiftPMResults.lastOutput(log)
            o.logPath = "/work/logs/mutant-221.log"
        }
        return o
    }

    @Test func theLineOfSwiftPMIsRead() {
        #expect(SwiftPMResults.listingFailure(inLog: Self.log()) == SwiftPMResults.ListingFailure(
            signal: 4, status: nil, program: "SystemTests-test-runner", trap: "SystemPackage/FilePathParsing.swift:43: Assertion failed"))
        #expect(SwiftPMResults.listingFailure(inLog: Self.log("terminated(1)"))?.status == 1)
        #expect(SwiftPMResults.listingFailure(inLog: Self.log("terminated(1)"))?.signal == nil)
        // Without a message, Swift's line about the crash
        let bare = Self.log().replacingOccurrences(of: "    SystemPackage/FilePathParsing.swift:43: Assertion failed\n", with: "")
        #expect(SwiftPMResults.listingFailure(inLog: bare)?.trap == "*** Program crashed: Illegal instruction at 0x00007f2c1e8a5c2f ***")
        // Indented: a line of the output of a process, not SwiftPM's own
        #expect(SwiftPMResults.listingFailure(inLog: Self.log(indent: "    ")) == nil)
        // Another command than the listing
        #expect(SwiftPMResults.listingFailure(inLog: "error: signalled(11): /usr/bin/swift-frontend -frontend -c x.swift output:\n    boom\n") == nil)
        // Lines like SwiftPM's before the listing's own: another command, and no number of a signal. They are passed
        // over, and the listing's line is still read
        let other = "error: signalled(11): /usr/bin/swift-frontend -frontend -c x.swift output:\n    boom\n"
        #expect(SwiftPMResults.listingFailure(inLog: other + Self.log())?.signal == 4)
        #expect(SwiftPMResults.listingFailure(inLog: "error: signalled(x): a --dump-tests-json output:\n" + Self.log())?.signal == 4)
        // The output ends at the first line that is not indented, also an empty one: a trap message indented after it
        // belongs to something else
        let after = Self.log().replacingOccurrences(of: "    SystemPackage/FilePathParsing.swift:43: Assertion failed\n", with: "")
            .replacingOccurrences(of: "warning: 'src'", with: "\n    Other.swift:1: Fatal error: not the listing\nwarning: 'src'")
        #expect(SwiftPMResults.listingFailure(inLog: after)?.trap == "*** Program crashed: Illegal instruction at 0x00007f2c1e8a5c2f ***")
    }

    /// Unchanged by the listing: a run with only Swift Testing's result file, no XCTest's and no crash, has a summary.
    @Test func aRunWithOnlySwiftTestingsResultFileHasASummary() throws {
        let xunit = try SwiftPMRunnerTests.write(nil, SwiftPMRunnerTests.passingTesting)
        let summary = SwiftPMResults.summary(xctest: nil, crashedXCTests: [], testing: SwiftPMResults.swiftTestingFile(for: xunit), log: "")
        #expect(summary != nil && summary?.hasCrash == false && (summary?.totalTestCount ?? 0) > 0)
    }

    @Test func aCrashWhileListingIsACrash() throws {
        let xunit = try SwiftPMRunnerTests.write(nil, nil)
        let result = SwiftPMResults.parallelSummary(xctest: xunit, testing: SwiftPMResults.swiftTestingFile(for: xunit), log: Self.log())
        let summary = try #require(result.summary)
        #expect(result.noEvidence == nil)
        #expect(summary.hasCrash && summary.totalTestCount == 0)
        let verdict = Judgement.classify(Self.observation(summary, log: Self.log()), baseline: Self.baseline)
        #expect(verdict.status == .crash)
        #expect(verdict.killedBy.isEmpty)
        #expect(verdict.detail == "crashed: SystemTests-test-runner died from signal 4 while SwiftPM listed the tests (--dump-tests-json), before any test ran: SystemPackage/FilePathParsing.swift:43: Assertion failed")
        // Without the record that the switch was on: no verdict
        #expect(Judgement.classify(Self.observation(summary, log: Self.log(), activated: false), baseline: Self.baseline).status == .runnerError)
    }

    @Test func otherwiseNoVerdictAndTheDetailNamesTheListing() throws {
        let xunit = try SwiftPMRunnerTests.write(nil, nil)
        let testing = SwiftPMResults.swiftTestingFile(for: xunit)
        // exit(1) while listing: not a signal
        let exited = Self.log("terminated(1)")
        #expect(SwiftPMResults.parallelSummary(xctest: xunit, testing: testing, log: exited).summary == nil)
        let verdict = Judgement.classify(Self.observation(nil, log: exited), baseline: Self.baseline)
        #expect(verdict.status == .runnerError)
        #expect(verdict.detail == "swift test exited with status 1 and no test failures were recorded; it printed last: \"SwiftPM could not list the tests: SystemTests-test-runner --dump-tests-json exited with status 1: SystemPackage/FilePathParsing.swift:43: Assertion failed\"; log: /work/logs/mutant-221.log")
        // The line indented in the output of another process
        #expect(SwiftPMResults.parallelSummary(xctest: xunit, testing: testing, log: Self.log(indent: "    ")).summary == nil)
        // An XCTest result file: the tests ran, and the line is one that a test printed
        let ran = try SwiftPMRunnerTests.write(SwiftPMRunnerTests.passingXCTest, nil)
        let printed = SwiftPMResults.parallelSummary(xctest: ran, testing: SwiftPMResults.swiftTestingFile(for: ran), log: Self.log())
        #expect(printed.summary?.hasCrash != true)
    }
}
