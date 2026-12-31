import Foundation
@testable import MutatorCore
@testable import MutatorRunner
import Testing

/// `--runner swiftpm`: what the runs of one session learn (the first run without mutants, the switch to `--parallel`,
/// the Swift Testing tests of the runs without mutants) belongs to that `RunSession` and its workers, not to the work
/// directory: two sessions of one process that use the same work directory in turn do not share it (#641).
@Suite("--runner swiftpm: the state of one session")
struct SwiftPMLineStateTests {
    static func session(_ work: URL, stop: RunStop = RunStop()) -> RunSession {
        var xcode = XcodeOptions(container: [], scheme: nil, destination: "", testPlan: nil, extraBuildArguments: [],
                                 extraTestArguments: [], onlyTesting: [], skipTesting: [], buildSettings: [])
        xcode.runner = .swiftpm
        let config = RunConfiguration(root: work.deletingLastPathComponent(), files: [], changedLines: nil, onlyKeys: [], xcode: xcode,
                                      prepareCommand: nil, workDirectory: work)
        return RunSession(config: config, stop: stop)
    }

    /// A complete Swift Testing result file with one test of each of these classes (`Module.Suite` or `Module`).
    static func testingFile(_ classnames: [String]) throws -> URL {
        let xctest = try SwiftPMRunnerTests.write("""
        <?xml version="1.0" encoding="UTF-8"?>
        <testsuites>
        <testsuite name="TestResults" errors="0" tests="0" failures="0" time="0.0">
        </testsuite>
        </testsuites>
        """, nil)
        let testing = SwiftPMResults.swiftTestingFile(for: xctest)
        let cases = classnames.enumerated().map { "<testcase classname=\"\($0.element)\" name=\"t\($0.offset)()\" time=\"0.0003\"/>" }
        try (["<testsuites>", "<testsuite name=\"TestResults\" errors=\"0\" tests=\"\(cases.count)\" failures=\"0\" skipped=\"0\" time=\"0.001\">"]
             + cases + ["</testsuite>", "</testsuites>"]).joined(separator: "\n").write(to: testing, atomically: true, encoding: .utf8)
        return testing
    }

    /// A takes its first run without mutants, falls back to `--parallel` and records a test of OldTests. B, a later
    /// session of the same work directory, starts with none of it, also after A was cut short.
    @Test func aLaterSessionOfTheSameWorkDirectoryStartsAfresh() throws {
        let work = Scratch.unique("xcmutate-line-state").appendingPathComponent("work")
        let a = Self.session(work)
        #expect(a.xcode.lineState.firstRunWithoutMutants())
        #expect(!a.xcode.lineState.firstRunWithoutMutants())
        a.xcode.lineState.parallelOnly = true
        a.xcode.lineState.addTestingTests(["OldTests": ["OldTests.Suite/t()"]])

        let b = Self.session(work)
        #expect(b.derivedData == a.derivedData)
        #expect(b.xcode.lineState !== a.xcode.lineState)
        #expect(b.xcode.lineState.firstRunWithoutMutants())
        #expect(!b.xcode.lineState.parallelOnly)
        #expect(b.xcode.lineState.testingTests.isEmpty)
        // A is still what it learnt
        #expect(a.xcode.lineState.parallelOnly)
        #expect(a.xcode.lineState.testingTests["OldTests"] == ["OldTests.Suite/t()"])

        // Again after A ends early
        let stop = RunStop()
        let early = Self.session(work, stop: stop)
        #expect(early.xcode.lineState.firstRunWithoutMutants())
        early.xcode.lineState.parallelOnly = true
        early.xcode.lineState.addTestingTests(["OldTests": ["OldTests.Suite/t()"]])
        #expect(stop.stop(.interrupted))
        let c = Self.session(work)
        #expect(c.xcode.lineState.firstRunWithoutMutants())
        #expect(!c.xcode.lineState.parallelOnly)
        #expect(c.xcode.lineState.testingTests.isEmpty)
    }

    /// The copies of the session's `Xcode` (the chosen tests, the workers with build directories of their own) share
    /// its state: a worker sees the fallback and the tests of the baseline, what workers add at the same time is kept,
    /// and narrowing for one worker leaves the common list of tests as it was.
    @Test func theWorkersOfASessionShareItsState() throws {
        let work = Scratch.unique("xcmutate-line-state").appendingPathComponent("work")
        let a = Self.session(work)
        _ = a.xcode.lineState.firstRunWithoutMutants()
        a.xcode.lineState.parallelOnly = true
        a.xcode.lineState.addTestingTests(["OldTests": ["OldTests.Suite/t()"]])
        var worker = a.xcode
        worker.scratchName = "SwiftPM-w1"
        worker.options.onlyTesting = ["OtherTests"]
        #expect(worker.lineState === a.xcode.lineState)
        #expect(worker.lineState.parallelOnly)
        #expect(!worker.lineState.firstRunWithoutMutants())
        #expect(worker.lineState.testingTests["OldTests"] == ["OldTests.Suite/t()"])

        // The states of the two copies (Sendable, unlike the session and the `Xcode` values)
        let states = [worker.lineState, a.xcode.lineState]
        DispatchQueue.concurrentPerform(iterations: 64) { index in
            states[index % 2].addTestingTests(["T\(index % 8)": ["T\(index % 8).S/t\(index)()"]])
        }
        let tests = a.xcode.lineState.testingTests
        #expect(tests.values.reduce(0) { $0 + $1.count } == 65)
        #expect(tests["OldTests"] == ["OldTests.Suite/t()"])

        // The worker that runs OtherTests only selects none of these targets; the list stays whole
        let testing = try Self.testingFile([])
        #expect(worker.testingModules(testing: testing, withoutMutants: false).isEmpty)
        #expect(a.xcode.testingModules(testing: testing, withoutMutants: false).count == 9)
        #expect(a.xcode.lineState.testingTests == tests)
    }

    /// A Swift Testing target that ran without mutants in A only is not known to B: SwiftPM's line about its process
    /// is no evidence of a crash in B's runs (the target would be missing from the result file anyway).
    @Test func aTargetOfAnEarlierSessionGivesNoAttributionInALaterOne() throws {
        let work = Scratch.unique("xcmutate-line-state").appendingPathComponent("work")
        let a = Self.session(work)
        #expect(a.xcode.testingModules(testing: try Self.testingFile(["OnlyInATests.Suite", "BTests"]), withoutMutants: true) == ["OnlyInATests", "BTests"])

        let b = Self.session(work)
        let bWithoutMutants = try Self.testingFile(["BTests"])
        #expect(b.xcode.testingModules(testing: bWithoutMutants, withoutMutants: true) == ["BTests"])

        let xctest = try SwiftPMRunnerTests.write("""
        <?xml version="1.0" encoding="UTF-8"?>
        <testsuites>
        <testsuite name="TestResults" errors="0" tests="0" failures="0" time="0.0">
        </testsuite>
        </testsuites>
        """, nil)
        let testing = SwiftPMResults.swiftTestingFile(for: xctest)
        try FileManager.default.copyItem(at: bWithoutMutants, to: testing)
        let line = "error: Process '/w/.build/x86_64-unknown-linux-gnu/debug/OnlyInATests-test-runner --skip-build --parallel -v --xunit-output /tmp/swiftpm-test-output-.H4QUH0/xunit-1-OnlyInATests.xml --testing-library swift-testing' exited with unexpected signal code 4"
        let log = "\(line)\n\u{2714} Test t0() passed after 0.001 seconds.\n"
        // What A learnt would make the line a crash; B's own knowledge does not
        let withA = SwiftPMResults.parallelSummary(xctest: xctest, testing: testing, log: log,
                                                   testingModules: a.xcode.testingModules(testing: testing, withoutMutants: false))
        #expect(withA.summary?.hasCrash == true)
        let inB = SwiftPMResults.parallelSummary(xctest: xctest, testing: testing, log: log,
                                                 testingModules: b.xcode.testingModules(testing: testing, withoutMutants: false),
                                                 knownTests: b.xcode.lineState.testingTests)
        #expect(inB.summary?.hasCrash == false)
        #expect(b.xcode.lineState.testingTests["OnlyInATests"] == nil)
    }
}
