import Foundation
@testable import MutatorCore
@testable import MutatorRunner
import Testing

/// `--runner swiftpm`: the results of `swift test` read as the summary that the verdicts use. The texts are those
/// that `swift test --parallel --xunit-output` wrote with Swift 6.4.2 (paths shortened).
@Suite("--runner swiftpm: reading swift test")
struct SwiftPMRunnerTests {
    static func write(_ xctest: String?, _ testing: String?) throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("xcmutate-swiftpm-\(UUID().uuidString)")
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
        #expect(summary.failures.contains(.init(test: "SubtotalTests/testTaxCountsTaxableLinesOnly()", message: "XCTAssertEqual failed: (\"0\") is not equal to (\"30\")")))
        #expect(summary.failures.contains(.init(test: "DiscountTests/discountSteps(subtotal:expected:)", message: "Expectation failed: Pricing.discount(for: subtotal) == expected")))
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

    /// The summary goes through the result directory, where the verdict code reads summaries.
    @Test func theSummaryIsLoadedFromTheResultDirectory() throws {
        let xunit = try Self.write(Self.passingXCTest, Self.passingTesting)
        let summary = try #require(SwiftPMResults.summary(xunit: xunit, log: ""))
        try JSONEncoder().encode(summary).write(to: xunit.deletingLastPathComponent().appendingPathComponent(SwiftPMResults.summaryFileName))
        #expect(TestSummary.load(xunit.deletingLastPathComponent()) == summary)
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
        #expect(simulator.0 == 64 && simulator.1.contains("runs the tests on this Mac"))
    }
}

/// `--only-testing` / `--skip-testing` with `--runner swiftpm`: the identifiers of `-only-testing:` as SwiftPM's patterns.
@Suite("--runner swiftpm: test filters")
struct SwiftPMFilterTests {
    @Test func identifiersBecomePatterns() throws {
        #expect(Xcode.swiftTestPattern(for: "LogicKitTests") == #"^LogicKitTests\."#)
        #expect(Xcode.swiftTestPattern(for: "LogicKitTests/SubtotalTests") == #"^LogicKitTests\.SubtotalTests(/|\(|$)"#)
        #expect(Xcode.swiftTestPattern(for: "LogicKitTests/SubtotalTests/testTax()") == #"^LogicKitTests\.SubtotalTests/testTax(\(|$)"#)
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
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("xcmutate-suites-\(UUID().uuidString)")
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
            let root = fm.temporaryDirectory.appendingPathComponent("xcmutate-products-\(UUID().uuidString)")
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
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("xcmutate-console-\(UUID().uuidString)")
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
