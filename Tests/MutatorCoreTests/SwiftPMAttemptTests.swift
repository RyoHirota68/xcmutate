import Foundation
@testable import MutatorCore
@testable import MutatorRunner
import Testing

/// `--runner swiftpm`: each finished attempt of `swift test` loads its log, record and result files once, and its
/// summary, suites, reason without evidence and the tests it learns are read from that one view (#645).
@Suite("--runner swiftpm: one attempt read once")
struct SwiftPMAttemptTests {
    /// Counts the loads of each file.
    final class CountingReader: SwiftPMInputReader, @unchecked Sendable {
        private let lock = NSLock()
        private var counts: [String: Int] = [:]
        func load(_ url: URL) -> Data? {
            lock.lock(); counts[url.standardizedFileURL.path, default: 0] += 1; lock.unlock()
            return FileManager.default.contents(atPath: url.path)
        }
        var loads: [String: Int] { lock.lock(); defer { lock.unlock() }; return counts }
    }

    /// One attempt's files in a directory of their own: `tests.xml`, `tests-swift-testing.xml` and `test.log`.
    struct Files {
        var directory: URL
        var xctest: URL { directory.appendingPathComponent("tests.xml") }
        var testing: URL { SwiftPMResults.swiftTestingFile(for: xctest) }
        var log: URL { directory.appendingPathComponent("test.log") }
        var summary: TestSummary? {
            FileManager.default.contents(atPath: directory.appendingPathComponent(SwiftPMResults.summaryFileName).path)
                .flatMap { try? JSONDecoder().decode(TestSummary.self, from: $0) }
        }
        var suites: [TestSuiteInfo]? {
            FileManager.default.contents(atPath: directory.appendingPathComponent(SwiftPMResults.suitesFileName).path)
                .flatMap { try? JSONDecoder().decode([TestSuiteInfo].self, from: $0) }
        }
        var logText: String { (try? String(contentsOf: log, encoding: .utf8)) ?? "" }

        init(xctest: String?, testing: String?, log: String) throws {
            directory = try SwiftPMRunnerTests.write(xctest, testing).deletingLastPathComponent()
            try log.write(to: self.log, atomically: true, encoding: .utf8)
        }
    }

    static func xcode(_ reader: SwiftPMInputReader) -> Xcode {
        var xcode = SwiftPMLineStateTests.session(Scratch.unique("xcmutate-attempt").appendingPathComponent("work")).xcode
        xcode.inputReader = reader
        return xcode
    }

    /// Finishes the attempt of these files as a run with `--parallel`, and checks that no input was loaded twice.
    @discardableResult
    static func finish(_ files: Files, xcode: Xcode, reader: CountingReader, withoutMutants: Bool = false) -> String {
        let text = xcode.finishParallelAttempt(xctest: files.xctest, testing: files.testing, resultBundle: files.directory, log: files.log,
                                               withoutMutants: withoutMutants)
        let mine = reader.loads.filter { $0.key.hasPrefix(files.directory.standardizedFileURL.path) }
        #expect(mine.values.allSatisfy { $0 == 1 }, "loads: \(mine)")
        #expect(mine[files.log.standardizedFileURL.path] == 1)
        return text
    }

    /// The log of a run with `--parallel -v` in which both XCTest tests of `passingXCTest` ran to their end. `inFirst`:
    /// what the first test printed.
    static func parallelLog(inFirst: String = "") -> String {
        "[1/2] Testing LogicKitTests.SubtotalTests/testSubtotalMultipliesAndAdds\n[2/2] Testing LogicKitTests.SubtotalTests/testTaxCountsTaxableLinesOnly\n"
            + SwiftPMUnfinishedTests.output("Test Case '-[LogicKitTests.SubtotalTests testSubtotalMultipliesAndAdds]' started.\n" + inFirst
                                            + "Test Case '-[LogicKitTests.SubtotalTests testSubtotalMultipliesAndAdds]' passed (0.001 seconds).") + "\n"
            + SwiftPMUnfinishedTests.output("Test Case '-[LogicKitTests.SubtotalTests testTaxCountsTaxableLinesOnly]' started.\n"
                                            + "Test Case '-[LogicKitTests.SubtotalTests testTaxCountsTaxableLinesOnly]' passed (0.001 seconds).") + "\n"
    }

    @Test func aPassingRunWritesItsSummaryAndSuitesAndLearnsItsSwiftTestingTests() throws {
        let reader = CountingReader()
        let xcode = Self.xcode(reader)
        let files = try Files(xctest: SwiftPMRunnerTests.passingXCTest, testing: SwiftPMRunnerTests.passingTesting, log: Self.parallelLog())
        let text = Self.finish(files, xcode: xcode, reader: reader, withoutMutants: true)
        #expect(text == Self.parallelLog())
        let summary = try #require(files.summary)
        #expect(summary.result == "Passed" && summary.totalTestCount == 3 && summary.failedTests == 0)
        #expect(files.suites?.map(\.identifier) == ["SubtotalTests", "DiscountTests"])
        #expect(xcode.lineState.testingTests == ["LogicKitTests": ["LogicKitTests.DiscountTests/discountSteps(subtotal:expected:)"]])
        // The same, as the files read on their own give it
        #expect(summary == SwiftPMResults.parallelSummary(xctest: files.xctest, testing: files.testing, log: Self.parallelLog(),
                                                          testingModules: ["LogicKitTests"], knownTests: xcode.lineState.testingTests).summary)
        // A run with a mutant learns nothing
        let later = try Files(xctest: SwiftPMRunnerTests.passingXCTest,
                              testing: SwiftPMRunnerTests.passingTesting.replacingOccurrences(of: "DiscountTests", with: "OtherTests"), log: Self.parallelLog())
        Self.finish(later, xcode: xcode, reader: reader)
        #expect(xcode.lineState.testingTests["LogicKitTests"]?.count == 1)
    }

    @Test func aMissingXCTestFileIsLoadedOnceAndTheSwiftTestingFileDecides() throws {
        let reader = CountingReader()
        let files = try Files(xctest: nil, testing: SwiftPMRunnerTests.passingTesting, log: "")
        Self.finish(files, xcode: Self.xcode(reader), reader: reader)
        #expect(reader.loads[files.xctest.standardizedFileURL.path] == 1)
        #expect(files.summary?.totalTestCount == 1)
        #expect(files.suites?.map(\.identifier) == ["DiscountTests"])
    }

    @Test func aCrashLineThatAPassingTestPrintedIsNoCrash() throws {
        let reader = CountingReader()
        let printed = "error: Process '/usr/bin/xctest -XCTest LogicKitTests.SubtotalTests/testSubtotalMultipliesAndAdds /tmp/LogicKitPackageTests.xctest' exited with unexpected signal code 11\n"
        let files = try Files(xctest: SwiftPMRunnerTests.passingXCTest, testing: SwiftPMRunnerTests.passingTesting, log: Self.parallelLog(inFirst: printed))
        Self.finish(files, xcode: Self.xcode(reader), reader: reader)
        let summary = try #require(files.summary)
        #expect(!summary.hasCrash && summary.failedTests == 0 && summary.totalTestCount == 3)
    }

    @Test func anUnfinishedTestWritesItsReasonIntoTheLogAndNoSummary() throws {
        let reader = CountingReader()
        let xunit = SwiftPMUnfinishedTests.xunit.replacingOccurrences(of: "FAILURE_A", with: "").replacingOccurrences(of: "FAILURE_B", with: "")
        let log = SwiftPMUnfinishedTests.progressOfTwo
            + SwiftPMUnfinishedTests.output("Test Case '-[ToolTests.ParserTests testHelp]' started.") + "\n"
            + SwiftPMUnfinishedTests.output("Test Case '-[CoreTests.ParserTests testHelp]' started.\nerror: a name is needed", ended: false) + "\n"
        let files = try Files(xctest: xunit, testing: nil, log: log)
        let text = Self.finish(files, xcode: Self.xcode(reader), reader: reader)
        #expect(files.summary == nil)
        #expect(files.logText == text)
        #expect(text.hasPrefix(log))
        #expect(text.dropFirst(log.count).hasPrefix("\(Xcode.unreadableNote) (the process of ParserTests/testHelp() ended before the test did, without a signal"))
        #expect(text.contains("it printed last: \"error: a name is needed\"; log: \(files.log.path)\n"))
        // The suites are written all the same, as before
        #expect(files.suites?.map(\.bundle) == ["ToolTests", "CoreTests"])
    }

    /// The path without a summary read Swift Testing's file up to six times; it is loaded once, and the reason is the
    /// one that the summary was read with.
    @Test func anIncompleteSwiftTestingFileWithCountsThatDifferWritesItsReasonOnce() throws {
        let reader = CountingReader()
        let log = SwiftTestingIncompleteFileTests.macLog.replacingOccurrences(of: "✘ Test run with 8 tests", with: "✘ Test run with 9 tests")
        let files = try Files(xctest: nil, testing: SwiftTestingIncompleteFileTests.macFile, log: log)
        let xcode = Self.xcode(reader)
        xcode.lineState.addTestingTests(SwiftTestingIncompleteFileTests.macKnown)
        let text = Self.finish(files, xcode: xcode, reader: reader, withoutMutants: true)
        #expect(files.summary == nil)
        #expect(text.hasSuffix("xcmutate: Swift Testing's result file is incomplete, and its lines that the run ended count 9 tests, its headers 8; no verdict without it; log: \(files.log.path)\n"))
        #expect(files.logText == text)
        // A cut file teaches nothing
        #expect(xcode.lineState.testingTests == SwiftTestingIncompleteFileTests.macKnown)
    }

    @Test func aTargetCutAtANULIsRebuiltWithTheTestsThatTheSessionKnows() throws {
        let reader = CountingReader()
        let files = try Files(xctest: nil, testing: SwiftTestingIncompleteFileTests.linuxFile, log: SwiftTestingIncompleteFileTests.linuxLog)
        let xcode = Self.xcode(reader)
        xcode.lineState.addTestingTests(SwiftTestingIncompleteFileTests.linuxKnown)
        Self.finish(files, xcode: xcode, reader: reader)
        let summary = try #require(files.summary)
        #expect(summary.totalTestCount == 8 && summary.skippedTests == 1 && summary.failedTests == 4)
        #expect(Set(summary.failures.map(\.test)) == ["OtherTests/otherFail()", "EscTests/aFails()", "EscTests/escapesNUL()", "S/nulToo()"])
        // Without what the session knows, aFails() and escapesNUL() cannot be named
        let alone = try Files(xctest: nil, testing: SwiftTestingIncompleteFileTests.linuxFile, log: SwiftTestingIncompleteFileTests.linuxLog)
        Self.finish(alone, xcode: Self.xcode(reader), reader: reader)
        #expect(alone.summary?.failuresIncomplete != nil)
    }

    @Test func aSignalWhileSwiftPMListsTheTestsIsACrashWithoutResultFiles() throws {
        let reader = CountingReader()
        let files = try Files(xctest: nil, testing: nil, log: SwiftPMListingCrashTests.log())
        Self.finish(files, xcode: Self.xcode(reader), reader: reader)
        #expect(reader.loads[files.testing.standardizedFileURL.path] == 1)
        let summary = try #require(files.summary)
        #expect(summary.hasCrash)
        #expect(summary.failures.first?.message.contains("while SwiftPM listed the tests") == true)
        #expect(files.suites == [])
    }

    /// The Swift Testing target that a run without mutants learnt makes SwiftPM's line about its process a crash in
    /// a later attempt: what one attempt learns reaches the next through the session, and nothing else does.
    @Test func whatARunWithoutMutantsLearnsDecidesTheCrashLinesOfTheNextAttempt() throws {
        let reader = CountingReader()
        let xcode = Self.xcode(reader)
        let emptyXCTest = """
        <?xml version="1.0" encoding="UTF-8"?>
        <testsuites>
        <testsuite name="TestResults" errors="0" tests="0" failures="0" time="0.0">
        </testsuite>
        </testsuites>
        """
        let both = try String(contentsOf: SwiftPMLineStateTests.testingFile(["OnlyInATests.Suite", "BTests"]), encoding: .utf8)
        let onlyB = try String(contentsOf: SwiftPMLineStateTests.testingFile(["BTests"]), encoding: .utf8)
        let line = "error: Process '/w/.build/x86_64-unknown-linux-gnu/debug/OnlyInATests-test-runner --skip-build --parallel -v --xunit-output /tmp/swiftpm-test-output-.H4QUH0/xunit-1-OnlyInATests.xml --testing-library swift-testing' exited with unexpected signal code 4"
        let log = "\(line)\n\u{2714} Test t0() passed after 0.001 seconds.\n"
        // Before the session knows OnlyInATests, the line is one that a test printed
        let before = try Files(xctest: emptyXCTest, testing: onlyB, log: log)
        Self.finish(before, xcode: xcode, reader: reader)
        #expect(before.summary?.hasCrash == false)
        Self.finish(try Files(xctest: emptyXCTest, testing: both, log: ""), xcode: xcode, reader: reader, withoutMutants: true)
        let after = try Files(xctest: emptyXCTest, testing: onlyB, log: log)
        Self.finish(after, xcode: xcode, reader: reader)
        #expect(after.summary?.hasCrash == true)
        // --skip-testing of that target leaves it out of the targets that this run selects
        var skipping = xcode
        skipping.options.skipTesting = ["OnlyInATests"]
        let skipped = try Files(xctest: emptyXCTest, testing: onlyB, log: log)
        Self.finish(skipped, xcode: skipping, reader: reader)
        #expect(skipped.summary?.hasCrash == false)
    }

    /// A run that reads XCTest's lines: one load of the log and of Swift Testing's file, and the same summary, reason
    /// and suites as the readings of each of them.
    @Test func aRunInOneProcessIsReadFromOneLoadOfEachFile() throws {
        let cases: [(log: String, testing: String?, known: [String: Set<String>])] = [
            // Passed, with Swift Testing's file
            (SwiftPMConsoleTests.macOS(SwiftPMConsoleTests.twoPassed), SwiftPMRunnerTests.passingTesting, [:]),
            // An XCTest test that did not end: the process crashed in it
            (SwiftPMConsoleTests.macOS("Test Case '-[ProbeTests.ATests test1Pass]' started.\nTest Case '-[ProbeTests.ATests test1Pass]' passed (0.000 seconds).\nTest Case '-[ProbeTests.ATests test2Crash]' started.").components(separatedBy: "\nTest Suite 'ATests'").first ?? "", nil, [:]),
            // Swift Testing's file cut at a NUL, rebuilt and with counts that differ
            (SwiftPMConsoleTests.macOS(SwiftPMConsoleTests.twoPassed) + "\n" + SwiftTestingIncompleteFileTests.macLog, SwiftTestingIncompleteFileTests.macFile, SwiftTestingIncompleteFileTests.macKnown),
            (SwiftPMConsoleTests.macOS(SwiftPMConsoleTests.twoPassed) + "\n" + SwiftTestingIncompleteFileTests.macLog.replacingOccurrences(of: "with 8 tests", with: "with 9 tests"),
             SwiftTestingIncompleteFileTests.macFile, SwiftTestingIncompleteFileTests.macKnown),
        ]
        for (log, testing, known) in cases {
            let reader = CountingReader()
            let files = try Files(xctest: nil, testing: testing, log: log)
            let attempt = SwiftPMAttempt(logFile: files.log, xctest: nil, testing: files.testing, reader: reader)
            let result = SwiftPMResults.readSerial(attempt, withoutMutants: false, knownTests: known)
            #expect(reader.loads.values.allSatisfy { $0 == 1 } && reader.loads.count == 2, "loads: \(reader.loads)")
            let console = SwiftPMResults.readConsole(log)
            #expect(result.summary == SwiftPMResults.summary(console: console, testing: files.testing, log: log, knownTests: known))
            if case .noEvidence(let why) = SwiftPMResults.swiftTesting(files.testing, log: log, knownTests: known), result.summary == nil {
                #expect(result.noEvidence == .swiftTesting(why))
            } else {
                #expect(result.noEvidence == nil)
            }
            if case .complete(let read, _) = console {
                #expect(result.suites == SwiftPMResults.suites(read + (FileManager.default.contents(atPath: files.testing.path).flatMap(SwiftPMResults.cases) ?? [])))
            } else {
                #expect(result.suites == nil)
            }
        }
    }

    /// A run in one process learns the tests of Swift Testing's complete file only without mutants.
    @Test func aRunInOneProcessLearnsItsSwiftTestingTestsOnlyWithoutMutants() throws {
        let log = SwiftPMConsoleTests.macOS(SwiftPMConsoleTests.twoPassed)
        let files = try Files(xctest: nil, testing: SwiftPMRunnerTests.passingTesting, log: log)
        let attempt = SwiftPMAttempt(logFile: files.log, xctest: nil, testing: files.testing, reader: CountingReader())
        let learned = SwiftPMResults.readSerial(attempt, withoutMutants: true, knownTests: [:]).learnedTests
        #expect(!learned.isEmpty)
        #expect(learned == SwiftPMResults.testsOfCompleteFile(attempt))
        #expect(SwiftPMResults.readSerial(attempt, withoutMutants: false, knownTests: [:]).learnedTests.isEmpty)
    }

    /// Without Swift Testing's result file, SwiftPM's line about a Swift Testing process that died stays in the lines
    /// read for crashes, whatever target it names: no file tells that the target ran to its end.
    @Test func withoutSwiftTestingsFileItsCrashLineStays() {
        let line = "error: Process '/w/.build/x86_64-unknown-linux-gnu/debug/OtherTests-test-runner --skip-build --parallel -v --xunit-output /tmp/swiftpm-test-output-.H4QUH0/xunit-1-OtherTests.xml --testing-library swift-testing' exited with unexpected signal code 4"
        let attempt = SwiftPMAttempt(log: "\(line)\n", xctest: nil, testing: nil)
        #expect(!attempt.testingClosed)
        #expect(SwiftPMResults.withoutCrashLinesOfPassedTests(attempt, cases: [], testingModules: []).contains(line))
    }

    /// The lines read for crashes are the log's own lines, empty ones included, less the crash lines that it drops: a
    /// log without such a line comes back as it is.
    @Test func aLogWithoutCrashLinesIsReadForCrashesAsItIs() {
        let log = "[1/2] Testing A.B/test1\n\nTest Case '-[A.B test1]' passed (0.001 seconds).\n\n"
        let attempt = SwiftPMAttempt(log: log, xctest: nil, testing: nil)
        #expect(SwiftPMResults.withoutCrashLinesOfPassedTests(attempt, cases: [], testingModules: []) == log)
    }

    /// The line that an attempt adds to its log starts a line of its own, and an empty log gets no empty line first.
    @Test func theLineAddedToTheLogStartsALineOfItsOwn() throws {
        for (text, expected) in [("", "L\n"), ("a", "a\nL\n"), ("a\n", "a\nL\n")] {
            let log = Scratch.unique("xcmutate-append").appendingPathComponent("test.log")
            try FileManager.default.createDirectory(at: log.deletingLastPathComponent(), withIntermediateDirectories: true)
            try text.write(to: log, atomically: true, encoding: .utf8)
            #expect(Xcode.append("L\n", to: log, text: text) == expected)
            #expect(try String(contentsOf: log, encoding: .utf8) == expected)
        }
    }
}
