import Foundation
@testable import MutatorCore
@testable import MutatorRunner
import Testing

/// The stages after the mutants (`RunFinish.swift`): the final baseline, the run that records infection, the store of
/// `--reuse` and the accepted mutants, on the session and the fake of `PreparationStageTests`.
extension PreparationStageTests {
    private func result(_ mutant: Mutant, _ status: MutantStatus) -> MutantResult {
        MutantResult(mutant: mutant, status: status, killedBy: status.isDetected ? ["T/testA()"] : [], durationSeconds: 1, attempts: 1, detail: nil)
    }

    // MARK: - The final baseline

    /// A final baseline that passes with the tests of the baseline: no warning, the time of its run, and its log named
    /// after its worker.
    @Test func aFinalBaselineThatPassesLeavesNoWarning() throws {
        try withSession { session, _ in
            let fake = Fake(session: session)
            for (index, numbered) in [(0, false), (2, true)] {
                var started: (log: URL, worker: Int?)?
                let final = try session.finalBaseline(worker: index, xcode: session.xcode, xctestrun: fake.xctestrunFiles.chosen!, expectedTests: 3,
                                                      numbered: numbered, runner: fake) { started = ($0, $1) }
                #expect(final.check == .passed && final.warning == nil && final.seconds == 10)
                #expect(started?.log.lastPathComponent == (index == 0 ? "baseline-final.log" : "baseline-final-w2.log"))
                #expect(started?.worker == (numbered ? index : nil))
                #expect(fake.environments.last == [:])
            }
        }
    }

    /// Failing tests, a timeout, a run without results, or another number of tests: state left by earlier runs.
    @Test func aFinalBaselineThatDoesNotPassIsAStateLeak() throws {
        try withSession { session, _ in
            let fake = Fake(session: session)
            func check(_ expectedTests: Int = 3) throws -> FinalBaselineResult {
                try session.finalBaseline(worker: 0, xcode: session.xcode, xctestrun: fake.xctestrunFiles.chosen!, expectedTests: expectedTests,
                                          numbered: false, runner: fake) { _, _ in }
            }
            let log = session.logsDirectory.appendingPathComponent("baseline-final.log").path
            fake.summary = Fake.passed(3, failed: 1)
            var final = try check()
            #expect(final.check == .stateLeak)
            #expect(final.warning?.kind == "stateLeak")
            #expect(final.warning?.message == "The baseline failed when run again after all mutants (T/testA()). State left by earlier runs (UserDefaults, files, databases) or flaky tests may have affected the results. Log: \(log)")
            // A crash that names no test (#629): said in words, with a test that crashes now and then as a cause
            fake.summary = TestSummary(result: "Failed", totalTestCount: 3, passedTests: 2, failedTests: 1, skippedTests: 0, expectedFailures: 0,
                                       failures: [.init(test: "?", message: "crashed: a test process exited with an unexpected signal")])
            final = try check()
            #expect(final.check == .stateLeak)
            #expect(final.warning?.message == "The baseline failed when run again after all mutants (the test process crashed: a test process exited with an unexpected signal). A test that crashes now and then whatever the mutant is as likely a cause as state left by earlier runs (UserDefaults, files, databases); either may have affected the results. Log: \(log)")
            fake.summary = nil
            final = try check()
            #expect(final.check == .stateLeak && final.warning?.message.contains("after all mutants (unknown)") == true)
            fake.summary = Fake.passed(3)
            fake.outcome = ProcessOutcome(status: 0, timedOut: true, duration: 10)
            #expect(try check().check == .stateLeak)
            fake.outcome = ProcessOutcome(status: 65, timedOut: false, duration: 10)
            #expect(try check().check == .stateLeak)
            fake.outcome = ProcessOutcome(status: 0, timedOut: false, duration: 10)
            final = try check(4)
            #expect(final.check == .stateLeak)
            #expect(final.warning?.message == "The baseline ran 3 tests when run again after all mutants; the first baseline ran 4. The set of tests is not stable, so the results may not be comparable. Log: \(log)")
        }
    }

    /// A stop during the run or while its result is read: the final baseline says nothing about state left behind.
    @Test func aFinalBaselineThatTheStopEndsSaysNothing() throws {
        for duringRead in [false, true] {
            let stop = RunStop()
            try withSession(stop: stop) { session, _ in
                let fake = Fake(session: session)
                fake.summary = Fake.passed(3, failed: 1)
                if duringRead { fake.duringSummary = { stop.stop(.interrupted) } } else { fake.duringTests = { stop.stop(.interrupted) } }
                let final = try session.finalBaseline(worker: 0, xcode: session.xcode, xctestrun: fake.xctestrunFiles.chosen!, expectedTests: 3,
                                                      numbered: false, runner: fake) { _, _ in }
                #expect(final.check == .stopped && final.warning == nil && final.seconds == 10)
                // A run that the stop ended has no result worth reading
                #expect(fake.summariesRead == (duringRead ? 1 : 0))
            }
        }
    }

    // MARK: - Infection

    /// Without observed survivors, after an interrupt, or with `--time-limit`, the run that compares the values is not made.
    @Test func theInfectionRunIsMadeOnlyForObservedSurvivorsOfAWholeRun() throws {
        for (survivors, interrupted, limited) in [([Int](), false, false), ([0], true, false), ([0], false, true)] {
            try withSession({ $0.timeLimit = limited ? 600 : nil }) { session, _ in
                let fake = Fake(session: session)
                let pass = session.infectionPass(observedSurvivors: survivors, interrupted: interrupted, selector: nil, xcode: session.xcode,
                                                 xctestrun: fake.xctestrunFiles.chosen!, baselineSeconds: 10, runner: fake)
                #expect(pass == nil)
                #expect(fake.environments.isEmpty)
            }
        }
    }

    /// The run reads what the switches recorded: which survivors had another value. With a selection by reach, it
    /// runs only the suites that reach them.
    @Test func theInfectionRunRecordsWhichSurvivorsHadAnotherValue() throws {
        let recording = try Recording()
        try withSession(progress: recording.recorder) { session, _ in
            let fake = Fake(session: session)
            fake.duringTests = {
                let path = fake.environments.last?["TEST_RUNNER_\(session.names.infection)"] ?? ""
                try? "E 0\nI 0\nE 1\nS 1\n".write(toFile: path, atomically: true, encoding: .utf8)
            }
            var reach = TestReach()
            reach.reached = [0, 1]
            reach.suites = [0: ["A"], 1: ["A"]]
            reach.tests = [0: ["A/one()", "A/two()"], 1: ["A/one()", "A/two()"]]
            let selector = ReachSelector(reach: reach, suites: [TestSuiteInfo(bundle: "T", name: "A", identifier: "A", testCount: 2, seconds: 1),
                                                               TestSuiteInfo(bundle: "T", name: "B", identifier: "B", testCount: 2, seconds: 1)], totalTestCount: 4)
            var xcodes: [Xcode] = []
            let runner = RecordingXcode(fake: fake) { xcodes.append($0) }
            let pass = try #require(session.infectionPass(observedSurvivors: [0, 1], interrupted: false, selector: selector, xcode: session.xcode,
                                                          xctestrun: fake.xctestrunFiles.chosen!, baselineSeconds: 10, runner: runner))
            #expect(pass.record?.infected == [0])
            #expect(pass.record?.observed == [0, 1])
            #expect(pass.warning == nil && pass.infectedBy.isEmpty)
            #expect(xcodes.map(\.options.onlyTesting) == [["T/A"]])
            #expect(fake.environments.count == 1 && fake.environments[0]["TEST_RUNNER_\(session.names.trace)"] == nil)
            #expect(recording.phases == ["infection"])
            #expect(recording.printed.lines.contains("infection: running the 1 suites that reach them once more without mutants, comparing the mutated values of 2 Survived..."))
            #expect(recording.printed.lines.contains("infection: 10.0s; of 2 Survived compared, 1 never had another value, 1 had one"))
        }
    }

    /// A run that does not pass (failing tests, no test, a timeout, an error of its own) leaves the survivors without
    /// infection, and says so.
    @Test func anInfectionRunThatDoesNotPassIsAWarning() throws {
        for failure in ["tests", "none", "timeout", "status", "summary"] {
            try withSession { session, _ in
                let fake = Fake(session: session)
                switch failure {
                case "tests": fake.summary = Fake.passed(3, failed: 1)
                case "none": fake.summary = Fake.passed(0)
                case "timeout": fake.outcome = ProcessOutcome(status: 0, timedOut: true, duration: 10)
                case "status": fake.outcome = ProcessOutcome(status: 65, timedOut: false, duration: 10)
                default: fake.summary = nil
                }
                let pass = try #require(session.infectionPass(observedSurvivors: [0], interrupted: false, selector: nil, xcode: session.xcode,
                                                              xctestrun: fake.xctestrunFiles.chosen!, baselineSeconds: 10, runner: fake))
                #expect(pass.record == nil)
                let log = session.logsDirectory.appendingPathComponent("infection.log").path
                #expect(pass.warning == RunWarning(kind: "infectionCheckDropped", message: "The run that compares the mutated values of the Survived did not pass\(failure == "timeout" ? " (timed out)" : ""); they are reported without telling whether the tests changed the mutated value. The verdicts are not affected. Log: \(log)"),
                        "\(failure)")
            }
        }
    }

    /// With `--select-tests reach` the run traces its tests, and the test that saw another value is named. A traced run
    /// that does not pass is made again without the trace, which names no test; not after a timeout.
    @Test func aTracedInfectionRunNamesTheTestAndIsMadeAgainWithoutTheTraceWhenItFails() throws {
        for (tracedPasses, timedOut) in [(true, false), (false, false), (false, true)] {
            let recording = try Recording()
            try withSession({ $0.selectTestsByReach = true; $0.keepResultBundles = true }, progress: recording.recorder) { session, _ in
                let fake = Fake(session: session)
                let m = Instrumenter.testTraceMarker
                fake.trace = ["\(m) P 100", "Test Case '-[App.CalcTests testA]' started.", "\(m) I 0 100",
                              "Test Case '-[App.CalcTests testA]' passed (0.001 seconds).",
                              "Test Suite 'Selected tests' passed at 2026-12-24 01:00:00.001."].joined(separator: "\n")
                fake.duringTests = {
                    let environment = fake.environments.last ?? [:]
                    try? "E 0\nI 0\n".write(toFile: environment["TEST_RUNNER_\(session.names.infection)"] ?? "", atomically: true, encoding: .utf8)
                    let traced = environment["TEST_RUNNER_\(session.names.trace)"] != nil
                    fake.outcome = ProcessOutcome(status: traced && !tracedPasses ? 65 : 0, timedOut: traced && timedOut, duration: 10)
                }
                let pass = try #require(session.infectionPass(observedSurvivors: [0], interrupted: false, selector: nil, xcode: session.xcode,
                                                              xctestrun: fake.xctestrunFiles.chosen!, baselineSeconds: 10, runner: fake))
                #expect(fake.environments.first?["TEST_RUNNER_\(session.names.testTrace)"] == "1")
                let traced = session.logsDirectory.appendingPathComponent("infection-traced.log")
                if tracedPasses {
                    #expect(fake.environments.count == 1)
                    #expect(pass.infectedBy == [0: "CalcTests/testA"])
                    #expect(recording.printed.lines.contains { $0.hasPrefix("infection: the test that saw the other value is known for 1 of them (trace: ") })
                } else if timedOut {
                    #expect(fake.environments.count == 1)
                    #expect(pass.record == nil && pass.warning?.message.contains("(timed out)") == true)
                } else {
                    #expect(fake.environments.count == 2 && fake.environments[1]["TEST_RUNNER_\(session.names.trace)"] == nil)
                    #expect(pass.record?.infected == [0] && pass.infectedBy.isEmpty && pass.warning == nil)
                    #expect(FileManager.default.fileExists(atPath: traced.path))
                    #expect(recording.printed.lines.contains("infection: the run with the trace of the tests did not pass (log: \(traced.path)); running it again without that trace, so no test is named"))
                }
            }
        }
    }

    /// A survivor that the selection by reach cannot narrow makes the run take every selected test.
    @Test func anInfectionRunTakesEveryTestWhenASurvivorHasNoSelection() throws {
        try withSession { session, _ in
            let fake = Fake(session: session)
            var reach = TestReach()
            reach.reached = [0, 1]
            reach.suites = [0: ["A"]]
            reach.tests = [0: ["A/one()", "A/two()"]]
            let selector = ReachSelector(reach: reach, suites: [TestSuiteInfo(bundle: "T", name: "A", identifier: "A", testCount: 2, seconds: 1),
                                                               TestSuiteInfo(bundle: "T", name: "B", identifier: "B", testCount: 2, seconds: 1)], totalTestCount: 4)
            var xcodes: [Xcode] = []
            let runner = RecordingXcode(fake: fake) { xcodes.append($0) }
            _ = session.infectionPass(observedSurvivors: [0, 1], interrupted: false, selector: selector, xcode: session.xcode,
                                      xctestrun: fake.xctestrunFiles.chosen!, baselineSeconds: 10, runner: runner)
            #expect(xcodes.count == 1 && xcodes[0].options.onlyTesting == session.xcode.options.onlyTesting)
        }
    }

    /// With `--runner swiftpm` the run does not trace its tests, even with `--select-tests reach`.
    @Test func anInfectionRunWithSwiftPMIsNotTraced() throws {
        try withSession({ $0.selectTestsByReach = true }) { session, _ in
            let fake = Fake(session: session)
            var xcode = session.xcode
            xcode.options.runner = .swiftpm
            _ = session.infectionPass(observedSurvivors: [0], interrupted: false, selector: nil, xcode: xcode,
                                      xctestrun: fake.xctestrunFiles.chosen!, baselineSeconds: 10, runner: fake)
            #expect(fake.environments.count == 1)
            #expect(fake.environments[0]["TEST_RUNNER_\(session.names.trace)"] == nil && fake.environments[0]["TEST_RUNNER_\(session.names.testTrace)"] == nil)
        }
    }

    /// What an earlier run left in the record, the trace, the traced log and the result bundle is not read as this
    /// run's: the record starts empty (and exists, since the helper only appends to it), the trace starts empty, the
    /// traced log is replaced, and the result bundle is removed unless the bundles are kept.
    @Test func anInfectionRunReadsNothingThatAnEarlierRunLeft() throws {
        for keep in [false, true] {
            try withSession({ $0.selectTestsByReach = true; $0.keepResultBundles = keep }) { session, _ in
                let fake = Fake(session: session)
                let m = Instrumenter.testTraceMarker
                let record = session.tracesDirectory.appendingPathComponent("infection")
                let trace = session.tracesDirectory.appendingPathComponent("infection.trace")
                let tracedLog = session.logsDirectory.appendingPathComponent("infection-traced.log")
                let bundle = session.resultsDirectory.appendingPathComponent("infection.xcresult")
                try "E 1\nI 1\n".write(to: record, atomically: true, encoding: .utf8)
                try ["\(m) P 100", "Test Case '-[App.OldTests testOld]' started.", "\(m) I 0 100"].joined(separator: "\n").write(to: trace, atomically: true, encoding: .utf8)
                try "an earlier traced run\n".write(to: tracedLog, atomically: true, encoding: .utf8)
                fake.appendsTrace = true
                fake.trace = "\n"
                fake.testLog = "this run\n"
                fake.duringTests = {
                    let environment = fake.environments.last ?? [:]
                    let path = environment["TEST_RUNNER_\(session.names.infection)"] ?? ""
                    #expect(FileManager.default.fileExists(atPath: path))
                    if let handle = FileHandle(forWritingAtPath: path) { handle.seekToEndOfFile(); handle.write(Data("E 0\nI 0\n".utf8)); try? handle.close() }
                    try? FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
                    // The traced run fails, so that it is made again without the trace
                    fake.outcome = ProcessOutcome(status: environment["TEST_RUNNER_\(session.names.trace)"] != nil ? 65 : 0, timedOut: false, duration: 10)
                }
                let pass = try #require(session.infectionPass(observedSurvivors: [0, 1], interrupted: false, selector: nil, xcode: session.xcode,
                                                              xctestrun: fake.xctestrunFiles.chosen!, baselineSeconds: 10, runner: fake))
                #expect(pass.record?.infected == [0] && pass.record?.observed == [0])
                #expect(try String(contentsOf: tracedLog, encoding: .utf8) == "this run\n")
                #expect(FileManager.default.fileExists(atPath: bundle.path) == keep)
            }
        }
    }

    /// The trace of an earlier run names no test of this one.
    @Test func aTracedInfectionRunDoesNotNameATestOfAnEarlierTrace() throws {
        try withSession({ $0.selectTestsByReach = true }) { session, _ in
            let fake = Fake(session: session)
            let m = Instrumenter.testTraceMarker
            let trace = session.tracesDirectory.appendingPathComponent("infection.trace")
            try ["\(m) P 100", "Test Case '-[App.OldTests testOld]' started.", "\(m) I 0 100",
                 "Test Case '-[App.OldTests testOld]' passed (0.001 seconds).", ""].joined(separator: "\n").write(to: trace, atomically: true, encoding: .utf8)
            fake.appendsTrace = true
            fake.trace = ""
            fake.duringTests = {
                try? "E 0\nI 0\n".write(toFile: fake.environments.last?["TEST_RUNNER_\(session.names.infection)"] ?? "", atomically: true, encoding: .utf8)
            }
            let pass = try #require(session.infectionPass(observedSurvivors: [0], interrupted: false, selector: nil, xcode: session.xcode,
                                                          xctestrun: fake.xctestrunFiles.chosen!, baselineSeconds: 10, runner: fake))
            #expect(pass.record?.infected == [0])
            #expect(pass.infectedBy.isEmpty)
        }
    }

    // MARK: - The store of --reuse

    /// What this run detected is kept only after every check passed, with the toolchain known and no warning
    /// `stateLeak`; a store that cannot be written is a warning.
    @Test func theStoreOfReuseIsWrittenOnlyAfterEveryCheckPassed() throws {
        // The test that killed the mutant is declared in the repository, so the store can name its files
        try withSession({ $0.reuse = true }, others: ["Tests/TTests.swift": "import XCTest\nfinal class T: XCTestCase { func testA() {} }\n"]) { session, selection in
            let state = ReuseState.scan(root: session.config.root, interruptedBy: nil)
            let results = [result(selection.selected[0], .killed), result(selection.selected[1], .survived)]
            let declarations = Dictionary(uniqueKeysWithValues: selection.selected.map { ($0.key, Reuse.declarationHash(source: selection.sources[$0.file] ?? "", mutant: $0)) })
            func store(state: ReuseState? = state, environment: String = "toolchain", allowed: Bool = true, checksNotRepeated: [String] = [],
                       warnings: [RunWarning] = []) -> (storedCount: Int?, warning: RunWarning?) {
                session.storeForReuse(state: state, environment: environment, store: nil, declarations: declarations, results: results, commit: nil,
                                      allowed: allowed, checksNotRepeated: checksNotRepeated, warnings: warnings)
            }
            var unlisted = state
            unlisted.unlisted = "git ls-files failed"
            let refused = [store(state: nil), store(state: unlisted), store(environment: ""), store(allowed: false), store(checksNotRepeated: ["worker 1"]),
                           store(warnings: [RunWarning(kind: "stateLeak", message: "")])]
            #expect(refused.allSatisfy { $0.storedCount == nil && $0.warning == nil })
            #expect(!FileManager.default.fileExists(atPath: session.reuseStoreURL.path))
            let kept = store(warnings: [RunWarning(kind: "timeLimit", message: "")])
            #expect(kept.storedCount == 1 && kept.warning == nil)
            #expect(ReuseStore.load(session.reuseStoreURL)?.entries.count == 1)
            try FileManager.default.removeItem(at: session.reuseStoreURL)
            try FileManager.default.createDirectory(at: session.reuseStoreURL.appendingPathComponent("taken"), withIntermediateDirectories: true)
            let failed = store()
            #expect(failed.storedCount == nil)
            #expect(failed.warning?.kind == "reuseStore")
            #expect(failed.warning?.message.hasPrefix("The results for --reuse could not be written to \(session.reuseStoreURL.path): ") == true)
        }
        try withSession { session, selection in
            let kept = session.storeForReuse(state: ReuseState.scan(root: session.config.root, interruptedBy: nil), environment: "toolchain", store: nil,
                                             declarations: [selection.selected[0].key: "hash"], results: [result(selection.selected[0], .killed)], commit: nil, allowed: true,
                                             checksNotRepeated: [], warnings: [])
            #expect(kept.storedCount == nil && kept.warning == nil)
        }
    }

    // MARK: - Accepted mutants

    /// An accepted mutant that is not detected becomes Accepted; one that is detected is a warning; an entry without
    /// a mutant is stale unless its operator is off or its file was not scanned.
    @Test func acceptedMutantsAreAcceptedWarnedOrStale() throws {
        var keys: [String] = []
        try withSession({ config in
            let entries = ["Calc.swift::gone::boundary::0000000000000000", "Gone.swift::f::boundary::0000000000000000",
                           "Calc.swift::gone::no-such-operator::0000000000000000", "Calc.swift::gone::min-max::0000000000000000",
                           "Skipped.swift::f::boundary::0000000000000000", "Unscanned.swift::f::boundary::0000000000000000"]
            config.generatorOptions.operators.remove(.minMax)
            config.accepted = AcceptedFile(accepted: entries.map { .init(key: $0, reason: "test", location: nil, acceptedAt: "2026-12-27") })
            config.files.append("Skipped.swift")
        }, others: ["Skipped.swift": "func f() {}\n", "Unscanned.swift": "func f() {}\n"]) { session, selection in
            let m = selection.selected
            keys = [m[0].key, m[1].key, m[2].key]
            var config = session.config
            config.accepted.accepted += keys.map { .init(key: $0, reason: "test", location: nil, acceptedAt: "2026-12-27") }
            let withMore = RunSession(config: config, stop: RunStop(), progress: .process)
            let results = [m[0].id: result(m[0], .survived), m[1].id: result(m[1], .killed), m[2].id: result(m[2], .notReached), m[3].id: result(m[3], .survived)]
            let outcome = withMore.acceptance(of: results, allKeys: selection.allKeys, skipped: ["Skipped.swift": "not Swift"])
            #expect(Set(outcome.acceptedIDs) == [m[0].id, m[2].id])
            #expect(outcome.acceptance?.killed == [m[1].key])
            // (An operator that this version does not know is no reason to keep an entry)
            #expect(outcome.acceptance?.stale == ["Calc.swift::gone::boundary::0000000000000000", "Calc.swift::gone::no-such-operator::0000000000000000",
                                                  "Gone.swift::f::boundary::0000000000000000"])
            #expect(outcome.warnings.map(\.kind) == ["acceptedButKilled", "staleAccepted", "staleAccepted", "staleAccepted"])
            #expect(outcome.warnings.first?.key == m[1].key)
            #expect(outcome.warnings.first?.message == "accepted mutant is detected now; remove it from \(AcceptedFile.defaultName)")
            #expect(outcome.warnings.last?.message == "accepted mutant no longer exists; remove it from \(AcceptedFile.defaultName)")
        }
        #expect(keys.count == 3)
        try withSession { session, selection in
            let outcome = session.acceptance(of: [:], allKeys: selection.allKeys, skipped: [:])
            #expect(outcome.acceptedIDs.isEmpty && outcome.acceptance == nil && outcome.warnings.isEmpty)
        }
    }
}

/// A runner that passes everything to the fake and tells which `Xcode` each run of the tests was given.
struct RecordingXcode: PreparationRunner {
    let fake: PreparationStageTests.Fake
    let tested: (Xcode) -> Void

    func buildForTesting(resultBundle: URL, log: URL) throws -> ProcessOutcome { try fake.buildForTesting(resultBundle: resultBundle, log: log) }
    func xctestrun(since: Date) -> (chosen: URL?, others: [URL]) { fake.xctestrun(since: since) }
    func testWithoutBuilding(_ xcode: Xcode, xctestrun: URL, environment: [String: String], resultBundle: URL, log: URL,
                             timeout: TimeInterval?, watch: LogWatch?) throws -> ProcessOutcome {
        tested(xcode)
        return try fake.testWithoutBuilding(xcode, xctestrun: xctestrun, environment: environment, resultBundle: resultBundle, log: log, timeout: timeout, watch: watch)
    }
    func summary(of bundle: URL) -> TestSummary? { fake.summary(of: bundle) }
}
