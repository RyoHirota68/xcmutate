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
        let shared = try run(["run", "--package", ".", "--runner", "swiftpm", "--shared-process", "--select-tests", "reach"])
        #expect(shared.0 == 64 && shared.1.contains("does not support --shared-process, --select-tests yet"))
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
