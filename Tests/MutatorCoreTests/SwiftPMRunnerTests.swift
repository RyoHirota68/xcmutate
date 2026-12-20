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
