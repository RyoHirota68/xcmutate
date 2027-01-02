import Foundation
@testable import MutatorCore
@testable import MutatorRunner
import Testing

/// What a run costs in a project whose whole test run is long.
@Suite("Runs without mutants, shared-process restarts, hangs, estimates")
struct ControlRunTests {
    // MARK: Which tests have passed without mutants

    @Test func theLedgerAsksOnlyForTestsNotShownToPassSinceTheLastRunThatDidNotPass() {
        var ledger = ControlLedger()
        // Right after the baseline: nothing is due, and a run that starts now comes directly after a passing run
        #expect(ledger.missing(for: .all) == nil)
        #expect(ledger.missing(for: .only(["T/A"])) == nil)
        #expect(ledger.isDirectlyAfterControl(of: .only(["T/A"])))

        ledger.runDidNotPass()
        #expect(ledger.missing(for: .all) == .all)
        #expect(ledger.missing(for: .only(["T/A", "T/B"])) == .only(["T/A", "T/B"]))
        #expect(!ledger.isDirectlyAfterControl(of: .only(["T/A"])))

        ledger.controlPassed(.only(["T/A"]))
        #expect(ledger.missing(for: .only(["T/A"])) == nil)
        // B has not passed since: a mutant that runs B needs it, and only it
        #expect(ledger.missing(for: .only(["T/A", "T/B"])) == .only(["T/B"]))
        #expect(ledger.missing(for: .all) == .all)
        #expect(ledger.isDirectlyAfterControl(of: .only(["T/A"])))
        #expect(!ledger.isDirectlyAfterControl(of: .only(["T/A", "T/B"])))

        // A passing run with a mutant takes nothing back, but the next run no longer follows a run without mutants
        ledger.mutantRunPassed()
        #expect(ledger.missing(for: .only(["T/A"])) == nil)
        #expect(!ledger.isDirectlyAfterControl(of: .only(["T/A"])))

        ledger.controlPassed(.only(["T/B"]))
        #expect(ledger.missing(for: .only(["T/A", "T/B"])) == nil)
        // Two suites are not the whole selection
        #expect(ledger.missing(for: .all) == .all)

        ledger.controlPassed(.all)
        #expect(ledger.missing(for: .all) == nil)
        #expect(ledger.isDirectlyAfterControl(of: .only(["T/C"])))

        // Every run that does not pass starts over
        ledger.runDidNotPass()
        #expect(ledger.missing(for: .only(["T/A"])) == .only(["T/A"]))
        #expect(ControlLedger.unknown.missing(for: .all) == .all)
    }

    @Test func aScopeCoversWhatItContains() {
        #expect(ControlScope(selected: nil) == .all)
        #expect(ControlScope(selected: ["T/B", "T/A", "T/B"]) == .only(["T/A", "T/B"]))
        #expect(ControlScope.all.covers(.only(["T/A"])))
        #expect(!ControlScope.only(["T/A"]).covers(.all))
        #expect(ControlScope.only(["T/A", "T/B"]).covers(.only(["T/B"])))
        #expect(!ControlScope.only(["T/A"]).covers(.only(["T/A", "T/B"])))
    }

    // MARK: The order of runs with narrowed tests

    /// A project with two suites of two tests each. Each mutant is reached by the tests of one suite. State that a
    /// run leaves on the destination fails one test of suite B the next time that test runs, which removes it.
    final class Project: MutantRunning, @unchecked Sendable {
        enum Behaviour {
            case passes, fails, failsAndLeavesStateForB, hangs, failsOnlyWhenEveryTestRuns, startsSlowlyOnce, neverStarts, failsOnlyWhenNarrowed, failsOnceWhenEveryTestRuns
            /// The host ends in a test of the mutant's suite while B/two() is running too (as Swift Testing reports it).
            case crashesWhileBRuns
            /// The tests pass, but the switch was not evaluated as active.
            case notActivated
            /// xcodebuild ends without a test result (RunnerError), and the next run without mutants fails once.
            case runnerErrorThenControlFails
            /// The tests pass, and the run leaves a file in `leftoversRoot`.
            case passesAndLeavesAFile
            /// The first run of the mutant fails (a test that does not always pass, on a loaded destination); every
            /// later run passes.
            case failsTheFirstTimeOnly
            /// The first run of the mutant ends without a test result (RunnerError); every later run fails.
            case runnerErrorThenFails
            /// The first run is stopped because one test did not end in the time allowed for a single test (a busy
            /// machine); every later run passes.
            case oneTestStopsOnce
            /// Every run is stopped because one test does not end (the mutant makes it hang).
            case oneTestNeverEnds
            /// The first run goes past the limit of the whole run (a machine that something else loads); every later
            /// run passes.
            case hangsOnce
        }
        /// How often each mutant was run.
        var runs: [Int: Int] = [:]
        /// Every run of a mutant, in order, with the worker that ran it.
        var runsByWorker: [(worker: Int, mutant: Int)] = []
        let lock = NSLock()
        var behaviours: [Int: Behaviour] = [:]
        var suites: [Int: String] = [:]
        /// Mutants that the tests of both suites reach: narrowing to them is the whole selection.
        var everySuite: Set<Int> = []
        /// Mutants of `suites` that one test only reached (A/one()): code that may run once per process, so the mutant
        /// is not narrowed and runs against every test, though its reach is known.
        var reachedByOneTest: Set<Int> = []
        /// Where `passesAndLeavesAFile` and `leavesInTheWorkCopy` write.
        var leftoversRoot: URL?
        /// What each run of a mutant leaves in `leftoversRoot`, whatever its behaviour: a file, or (not removable) a
        /// directory with a file in it that the run makes read-only, so that the directory cannot be removed.
        var leavesInTheWorkCopy: [Int: (name: String, removable: Bool)] = [:]
        /// Each run without mutants that passes writes this file into `leftoversRoot`.
        var passingControlsLeave: String?
        /// The next run without mutants fails (A/one()).
        var failNextControl = false
        var leftoverForB = false
        /// What a run leaves for B is removed only by a run in which suite A runs too (A cleans up, B does not).
        var onlyARemovesTheLeftover = false
        var recheck = false
        /// A run of every test that fails reports that it stopped at its first failing test (as the runs of the shared
        /// process's driver and of the tool's own launches do).
        var stopsAtFirstFailure = false
        /// A run is narrowed as the executor selected it, instead of by how often the mutant was run (the second run
        /// taken for the recheck or the full confirmation).
        var followsSelection = false
        /// `--confirm-kills full`: the second run of a mutant that its suite detected is not narrowed.
        var fullConfirmation = false
        /// Suite B passes only in a process in which suite A has run before it.
        var bNeedsA = false
        /// How often suite B was run by itself without mutants and failed. After the third time the executor knows
        /// that B needs the others and runs B's mutants against every test (the model is not told the selection).
        var bAloneFailures = 0
        /// The runs without mutants that fail name no test that failed (a process that ended without a result).
        var controlFailuresNameNoTest = false
        /// The runs without mutants with these numbers (from 1) fail naming no test, whatever `controlFailuresNameNoTest` says.
        var controlsWithoutAResult: Set<Int> = []
        /// No run without mutants passes (the destination stopped working).
        var controlsStopPassing = false
        /// On this worker, only the first run without mutants (the one before it is used) passes.
        var workerThatStopsWorking: Int?
        /// This worker stops working (its runs without mutants fail) once it has made the second run of a mutant.
        var workerThatStopsAtASecondRun: Int?
        /// After the first run of this mutant, no run without mutants passes.
        var everythingStopsAfter: Int?
        /// The runs of mutants on the other workers wait until this worker has made its first run of a mutant, so that it
        /// runs one while the workers run side by side however the threads are scheduled (on a busy machine its thread
        /// may start after the other workers have taken every mutant).
        var othersWaitForAFirstRunOn: Int?
        /// The runs of mutants on this worker wait this long first (after `othersWaitForAFirstRunOn`), so that the other
        /// workers are done with their runs and have found nothing more to take while it still holds its mutant.
        var slowRunsOn: (worker: Int, seconds: Double)?
        private let firstRun = NSCondition()
        private var ranOn: Set<Int> = []
        /// The tests do not pass without mutants on this worker at the start: it is not used.
        var workerNotUsed: Int?
        /// On this worker a run of the whole selection ends without a result (RunnerError), and from then on its runs
        /// without mutants fail.
        var workerThatLosesARunOfEveryTest: Int?
        /// The run of a mutant during which the run's `stop` is pulled (the time limit is reached): its first run that
        /// `when` accepts, given the mutant, how often it has run, and its selection.
        var stopWhen: ((_ mutant: Int, _ run: Int, _ selected: [String]?) -> Bool)?
        /// The mutant whose run pulled the stop (the first, when `stopWhen` accepts more than one run).
        var stoppedDuring: Int?
        private var workerControls: [Int: Int] = [:]
        /// The runs without mutants with these numbers (from 1) fail, whatever else happens (A/one(), or no test with
        /// `controlFailuresNameNoTest`).
        var controlsThatFail: Set<Int> = []
        private var controlCount = 0
        /// Read as `xcodebuild` is: a run without mutants that fails without naming a test has no result.
        var readsLikeXcodebuild = false
        var log: [String] = []
        /// The run is stopped (as by Ctrl-C) once a run with a mutant logged as this has ended.
        var interruptAfter: String?
        /// The run is stopped (as by Ctrl-C) during the run without mutants with this number in the log (from 1).
        var interruptDuringControl: Int?
        let stop = RunStop()
        var journal: URL?
        var flakedOnce: Set<Int> = []

        static let infos = [TestSuiteInfo(bundle: "T", name: "A", identifier: "A", testCount: 2, seconds: 1),
                            TestSuiteInfo(bundle: "T", name: "B", identifier: "B", testCount: 2, seconds: 2)]

        var selector: ReachSelector {
            var reach = TestReach()
            for (id, suite) in suites {
                reach.reached.insert(id)
                reach.suites[id] = [suite]
                reach.tests[id] = reachedByOneTest.contains(id) ? ["\(suite)/one()"] : ["\(suite)/one()", "\(suite)/two()"]
            }
            for id in everySuite {
                reach.reached.insert(id)
                reach.suites[id] = ["A", "B"]
                reach.tests[id] = ["A/one()", "B/one()"]
            }
            return ReachSelector(reach: reach, suites: Self.infos, totalTestCount: 4)
        }

        private func observation(_ mutant: Mutant, attempt: Int, failed: String?, tests: Int) -> MutantObservation {
            let summary = TestSummary(result: failed == nil ? "Passed" : "Failed", totalTestCount: tests, passedTests: failed == nil ? tests : tests - 1,
                                      failedTests: failed == nil ? 0 : 1, skippedTests: 0, expectedFailures: 0,
                                      failures: failed.map { [.init(test: $0, message: "XCTAssertEqual failed")] } ?? [])
            return MutantObservation(key: mutant.key, id: mutant.id, attempt: attempt, exitStatus: failed == nil ? 0 : 65, timedOut: false, summary: summary,
                                     activated: true, runnerErrorPattern: nil, durationSeconds: 0.1, timeoutSeconds: 60)
        }

        func execute(_ mutant: Mutant, worker: Int, attempt: Int) throws -> (MutantObservation, log: String) {
            try execute(mutant, worker: worker, attempt: attempt, selected: [])
        }

        func execute(_ mutant: Mutant, worker: Int, attempt: Int, selected: [String]?) throws -> (MutantObservation, log: String) {
            if let first = othersWaitForAFirstRunOn {
                firstRun.lock()
                if worker == first {
                    ranOn.insert(worker)
                    firstRun.broadcast()
                } else {
                    // A limit, so that a worker that never runs a mutant fails the test instead of hanging it: once it is
                    // reached, no run waits any more
                    let deadline = Date().addingTimeInterval(60)
                    while !ranOn.contains(first) {
                        if !firstRun.wait(until: deadline) { ranOn.insert(first) }
                    }
                }
                firstRun.unlock()
            }
            if let slow = slowRunsOn, slow.worker == worker { Thread.sleep(forTimeInterval: slow.seconds) }
            lock.lock()
            defer { lock.unlock() }
            // The run is narrowed to the mutant's suite; a mutant without one runs all four tests
            var suite = suites[mutant.id]
            runs[mutant.id, default: 0] += 1
            runsByWorker.append((worker, mutant.id))
            if worker == workerThatStopsAtASecondRun, runs[mutant.id] == 2 { workerThatStopsWorking = worker }
            if mutant.id == everythingStopsAfter { controlsStopPassing = true }
            if let stopWhen, stopWhen(mutant.id, runs[mutant.id, default: 0], selected) {
                _ = stop.reachTimeLimit()
                log.append("stop")
                if stoppedDuring == nil { stoppedDuring = mutant.id }
            }
            if worker == workerThatLosesARunOfEveryTest, followsSelection, selected == nil {
                workerThatStopsWorking = worker
                log.append("m\(mutant.id):lost")
                return (MutantObservation(key: mutant.key, id: mutant.id, attempt: attempt, exitStatus: 1, timedOut: false, summary: nil, activated: true,
                                          runnerErrorPattern: nil, durationSeconds: 0.1, timeoutSeconds: 60), "log")
            }
            if followsSelection {
                if selected == nil { suite = nil }
            } else {
                // The second run of a mutant that survived its suite is the recheck: it is not narrowed (nor is a repeat of it)
                if recheck, runs[mutant.id, default: 0] >= 2 { suite = nil }
                if fullConfirmation, runs[mutant.id] == 2 { suite = nil }
            }
            if bNeedsA, suite == "B", bAloneFailures >= 3 { suite = nil }
            log.append("m\(mutant.id)" + (suite == nil && suites[mutant.id] != nil ? ":all" : ""))
            defer { if log.last == interruptAfter { _ = stop.interrupt() } }
            if let leftoversRoot, let left = leavesInTheWorkCopy[mutant.id] {
                let path = leftoversRoot.appendingPathComponent(left.name)
                if left.removable {
                    FileManager.default.createFile(atPath: path.path, contents: Data())
                } else if !FileManager.default.fileExists(atPath: path.path) {
                    try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
                    FileManager.default.createFile(atPath: path.appendingPathComponent("inside").path, contents: Data())
                    try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: path.path)
                }
            }
            var failed: String?
            if bNeedsA, suite == "B" { failed = "B/one()" }
            if leftoverForB, suite == nil || suite == "B" {
                failed = "B/two()"
                if !onlyARemovesTheLeftover || suite == nil { leftoverForB = false }
            }
            switch behaviours[mutant.id] ?? .passes {
            case .passes: break
            case .fails: failed = "\(suite ?? "A")/one()"
            case .failsOnlyWhenEveryTestRuns: if suite == nil { failed = "B/one()" }
            // A test of suite B that does not always pass (it measures time): it fails in the first run of every test
            case .failsOnceWhenEveryTestRuns: if suite == nil, !flakedOnce.contains(mutant.id) { flakedOnce.insert(mutant.id); failed = "B/one()" }
            case .failsOnlyWhenNarrowed: if suite != nil { failed = "\(suite ?? "A")/one()" }
            case .failsAndLeavesStateForB:
                failed = "\(suite ?? "A")/one()"
                leftoverForB = true
            case .startsSlowlyOnce, .neverStarts:
                if behaviours[mutant.id] == .neverStarts || runs[mutant.id] == 1 {
                    var stopped = MutantObservation(key: mutant.key, id: mutant.id, attempt: attempt, exitStatus: -1, timedOut: true, summary: nil, activated: true,
                                                    runnerErrorPattern: nil, durationSeconds: 0.1, timeoutSeconds: 60)
                    stopped.stoppedBeforeTests = true
                    return (stopped, "log")
                }
            case .oneTestStopsOnce, .oneTestNeverEnds:
                if behaviours[mutant.id] == .oneTestNeverEnds || runs[mutant.id] == 1 {
                    var stopped = MutantObservation(key: mutant.key, id: mutant.id, attempt: attempt, exitStatus: -1, timedOut: true, summary: nil, activated: true,
                                                    runnerErrorPattern: nil, durationSeconds: 0.1, timeoutSeconds: 60)
                    stopped.stoppedInTest = true
                    return (stopped, "log")
                }
            case .crashesWhileBRuns:
                var summary = TestSummary(result: "Failed", totalTestCount: 2, passedTests: 1, failedTests: 1, skippedTests: 0, expectedFailures: 0,
                                          failures: [.init(test: "\(suite ?? "A")/one()", message: "Crash: the test host crashed")])
                summary.runningAtCrash = ["B/two()"]
                return (MutantObservation(key: mutant.key, id: mutant.id, attempt: attempt, exitStatus: 65, timedOut: false, summary: summary, activated: true,
                                          runnerErrorPattern: nil, durationSeconds: 0.1, timeoutSeconds: 60), "log")
            case .notActivated:
                var inactive = observation(mutant, attempt: attempt, failed: nil, tests: suite == nil ? 4 : 2)
                inactive.activated = false
                return (inactive, "log")
            case .runnerErrorThenControlFails:
                failNextControl = true
                return (MutantObservation(key: mutant.key, id: mutant.id, attempt: attempt, exitStatus: 1, timedOut: false, summary: nil, activated: true,
                                          runnerErrorPattern: nil, durationSeconds: 0.1, timeoutSeconds: 60), "log")
            case .failsTheFirstTimeOnly:
                if runs[mutant.id] == 1 { failed = "\(suite ?? "A")/one()" }
            case .runnerErrorThenFails:
                if runs[mutant.id] == 1 {
                    return (MutantObservation(key: mutant.key, id: mutant.id, attempt: attempt, exitStatus: 1, timedOut: false, summary: nil, activated: true,
                                              runnerErrorPattern: nil, durationSeconds: 0.1, timeoutSeconds: 60), "log")
                }
                failed = "\(suite ?? "A")/one()"
            case .passesAndLeavesAFile:
                if let leftoversRoot { FileManager.default.createFile(atPath: leftoversRoot.appendingPathComponent("m\(mutant.id).out").path, contents: Data()) }
            case .hangsOnce where runs[mutant.id] != 1:
                break
            case .hangs, .hangsOnce:
                return (MutantObservation(key: mutant.key, id: mutant.id, attempt: attempt, exitStatus: -1, timedOut: true, summary: nil, activated: true,
                                          runnerErrorPattern: nil, durationSeconds: 0.1, timeoutSeconds: 60), "log")
            }
            var observed = observation(mutant, attempt: attempt, failed: failed, tests: suite == nil ? 4 : 2)
            if stopsAtFirstFailure, suite == nil, failed != nil { observed.stoppedAtFirstFailure = true }
            return (observed, "log")
        }

        func control(worker: Int, only: [String]?) -> (passed: Bool, failed: [String], log: String, seconds: Double) {
            lock.lock()
            defer { lock.unlock() }
            workerControls[worker, default: 0] += 1
            if worker == workerNotUsed { return (false, ["A/one()"], "log", 0.1) }
            if worker == workerThatStopsWorking, workerControls[worker, default: 0] > 1 { return (false, ["A/one()"], "log", 0.1) }
            // The runs that make a worker usable are not in the log: when they happen depends on the other workers
            if workerControls[worker] == 1, worker > 0 { return (true, [], "log", 0.1) }
            log.append("c" + (only.map { ":" + $0.joined(separator: "+") } ?? ""))
            controlCount += 1
            if controlCount == interruptDuringControl { _ = stop.interrupt() }
            if controlsStopPassing { return (false, ["A/one()"], "log", 0.1) }
            if failNextControl || controlsThatFail.contains(controlCount) {
                failNextControl = false
                return (false, controlFailuresNameNoTest ? [] : ["A/one()"], "log", 0.1)
            }
            if controlsWithoutAResult.contains(controlCount) { return (false, [], "log", 0.1) }
            let failedTest = controlFailuresNameNoTest ? [] : ["B/two()"]
            if bNeedsA, let only, only.contains("T/B"), !only.contains("T/A") {
                bAloneFailures += 1
                return (false, ["B/one()"], "log", 0.1)
            }
            if leftoverForB, onlyARemovesTheLeftover {
                // A removes it before B runs; B by itself fails on it and leaves it
                if only == nil || only?.contains("T/A") == true { leftoverForB = false } else if only?.contains("T/B") == true { return (false, failedTest, "log", 0.1) }
            }
            if leftoverForB, only == nil || only?.contains("T/B") == true {
                leftoverForB = false
                return (false, failedTest, "log", 0.1)
            }
            if let leftoversRoot, let passingControlsLeave {
                FileManager.default.createFile(atPath: leftoversRoot.appendingPathComponent(passingControlsLeave).path, contents: Data())
            }
            return (true, [], "log", 0.1)
        }
    }

    private func run(_ project: Project, mutants count: Int, confirmation: KillConfirmation = .auto, resuming earlier: URL? = nil,
                     runner: TestRunner = .xcodebuild, destination: String = "platform=macOS", restore: (any DestinationRestoring)? = nil,
                     leftovers: WorkCopyLeftovers? = nil, progress: MutantExecutor.ProgressSink? = nil, trustSharedSurvivors: Bool = false,
                     workers: Int = 1, recorder: ProgressRecorder = .process, timeouts: TimeoutPolicy? = nil, in directory: URL) throws -> MutantExecutor {
        var xcode = XcodeOptions(container: [], scheme: "S", destination: destination, testPlan: nil, extraBuildArguments: [],
                                 extraTestArguments: [], onlyTesting: [], skipTesting: [], buildSettings: [])
        xcode.runner = runner
        var config = RunConfiguration(root: directory, files: [], changedLines: nil, onlyKeys: [], xcode: xcode, prepareCommand: nil,
                                      workDirectory: directory.appendingPathComponent("work"))
        config.trustSharedSurvivors = trustSharedSurvivors
        let journal = Journal(url: earlier ?? directory.appendingPathComponent("journal-\(UUID().uuidString).jsonl"))
        if earlier != nil {
            config.resume = true
            journal.load()
        } else {
            try journal.start(fingerprint: "test")
        }
        project.journal = journal.url
        let invocation = Xcode(options: xcode, derivedData: directory)
        var inputs = MutantExecutor.Inputs(session: RunSession(config: config, stop: project.stop, progress: recorder), config: config, journal: journal, xctestrun: directory.appendingPathComponent("none.xctestrun"),
                          xcode: invocation, evidence: BaselineEvidence(testCount: 4, passedTests: 4, skippedTests: 0), selector: project.selector, timeout: 60,
                          baselineTimeout: 60, shared: nil, switchCount: count, confirmation: confirmation, restore: restore, sharedDestination: false,
                          recheckSurvivors: project.recheck, runner: project, leftovers: leftovers, cleanupProgress: progress)
        inputs.timeouts = timeouts
        let executor = MutantExecutor(
            inputs: inputs,
            workers: (0..<workers).map { MutantExecutor.Worker(index: $0, xcode: invocation) })
        try executor.run(active: (0..<count).map { ConfigJournalAndReportTests.mutant($0) }, reached: Set(0..<count))
        journal.close()
        return executor
    }

    /// The decisions after a run (`ConfirmationPolicy`, #384): for each behaviour of one narrowed mutant, each
    /// `--confirm-kills` and the recheck of survivors on and off, the verdict and the sequence of runs with and
    /// without mutants, as `Project` answers them. Written from the executor before the decisions were taken out of
    /// it; a change here is a change of behaviour, not of structure.
    static let decisionBehaviours: [(String, Project.Behaviour)] = [
        ("passes", .passes), ("fails", .fails), ("failsOnlyWhenEveryTestRuns", .failsOnlyWhenEveryTestRuns),
        ("failsOnlyWhenNarrowed", .failsOnlyWhenNarrowed), ("failsOnceWhenEveryTestRuns", .failsOnceWhenEveryTestRuns),
        ("crashesWhileBRuns", .crashesWhileBRuns), ("hangs", .hangs)
    ]

    func decisionTable(in directory: URL) throws -> [String] {
        var lines: [String] = []
        for (name, behaviour) in Self.decisionBehaviours {
            for confirmation in KillConfirmation.allCases where confirmation != .restore {
                for recheck in [false, true] {
                    let project = Project()
                    project.recheck = recheck
                    project.fullConfirmation = confirmation == .full
                    project.suites = [0: "A"]
                    project.behaviours = [0: behaviour]
                    let status: String
                    do {
                        let executor = try run(project, mutants: 1, confirmation: confirmation, in: directory)
                        status = executor.results[0]?.status.rawValue ?? "pending:\(executor.pending.count)"
                    } catch {
                        status = "error"
                    }
                    lines.append("\(name) \(confirmation.rawValue) recheck=\(recheck): \(status) \(project.log.joined(separator: " "))")
                }
            }
        }
        return lines
    }

    @Test func decisionsAfterARunAreUnchanged() throws {
        try withTemporaryDirectory { directory in
            let lines = try decisionTable(in: directory)
            if let path = ProcessInfo.processInfo.environment["XCMUTATE_WRITE_DECISION_TABLE"] {
                try lines.joined(separator: "\n").write(toFile: path, atomically: true, encoding: .utf8)
            }
            #expect(lines == Self.expectedDecisions)
        }
    }

    static let expectedDecisions: [String] = [
        "passes auto recheck=false: Survived m0",
        "passes auto recheck=true: Survived m0 m0:all",
        "passes all recheck=false: Survived m0",
        "passes all recheck=true: Survived m0 m0:all",
        "passes none recheck=false: Survived m0",
        "passes none recheck=true: Survived m0 m0:all",
        "passes full recheck=false: Survived m0",
        "passes full recheck=true: Survived m0 m0:all",
        "fails auto recheck=false: Killed m0 c:T/A",
        "fails auto recheck=true: Killed m0 c:T/A",
        "fails all recheck=false: Killed m0 c:T/A",
        "fails all recheck=true: Killed m0 c:T/A",
        "fails none recheck=false: Killed m0",
        "fails none recheck=true: Killed m0",
        "fails full recheck=false: Killed m0 c:T/A c m0:all",
        "fails full recheck=true: Killed m0 c:T/A c m0:all",
        "failsOnlyWhenEveryTestRuns auto recheck=false: Survived m0",
        "failsOnlyWhenEveryTestRuns auto recheck=true: Killed m0 m0:all c m0:all",
        "failsOnlyWhenEveryTestRuns all recheck=false: Survived m0",
        "failsOnlyWhenEveryTestRuns all recheck=true: Killed m0 m0:all c m0:all",
        "failsOnlyWhenEveryTestRuns none recheck=false: Survived m0",
        "failsOnlyWhenEveryTestRuns none recheck=true: Killed m0 m0:all",
        "failsOnlyWhenEveryTestRuns full recheck=false: Survived m0",
        "failsOnlyWhenEveryTestRuns full recheck=true: Killed m0 m0:all c m0:all",
        "failsOnlyWhenNarrowed auto recheck=false: Killed m0 c:T/A",
        "failsOnlyWhenNarrowed auto recheck=true: Killed m0 c:T/A",
        "failsOnlyWhenNarrowed all recheck=false: Killed m0 c:T/A",
        "failsOnlyWhenNarrowed all recheck=true: Killed m0 c:T/A",
        "failsOnlyWhenNarrowed none recheck=false: Killed m0",
        "failsOnlyWhenNarrowed none recheck=true: Killed m0",
        "failsOnlyWhenNarrowed full recheck=false: Survived m0 c:T/A c m0:all",
        "failsOnlyWhenNarrowed full recheck=true: Survived m0 c:T/A c m0:all",
        "failsOnceWhenEveryTestRuns auto recheck=false: Survived m0",
        "failsOnceWhenEveryTestRuns auto recheck=true: Survived m0 m0:all c m0:all",
        "failsOnceWhenEveryTestRuns all recheck=false: Survived m0",
        "failsOnceWhenEveryTestRuns all recheck=true: Survived m0 m0:all c m0:all",
        "failsOnceWhenEveryTestRuns none recheck=false: Survived m0",
        "failsOnceWhenEveryTestRuns none recheck=true: Killed m0 m0:all",
        "failsOnceWhenEveryTestRuns full recheck=false: Survived m0",
        "failsOnceWhenEveryTestRuns full recheck=true: Survived m0 m0:all c m0:all",
        "crashesWhileBRuns auto recheck=false: Crash m0 c:T/A m0",
        "crashesWhileBRuns auto recheck=true: Crash m0 c:T/A m0:all",
        "crashesWhileBRuns all recheck=false: Crash m0 c:T/A m0",
        "crashesWhileBRuns all recheck=true: Crash m0 c:T/A m0:all",
        "crashesWhileBRuns none recheck=false: Crash m0",
        "crashesWhileBRuns none recheck=true: Crash m0",
        "crashesWhileBRuns full recheck=false: Crash m0 c:T/A m0:all c m0 c m0",
        "crashesWhileBRuns full recheck=true: Crash m0 c:T/A m0:all c m0:all c m0:all",
        // A Timeout is run once more, alone, after the other mutants (#656)
        "hangs auto recheck=false: Timeout m0 c:T/A m0",
        "hangs auto recheck=true: Timeout m0 c:T/A m0:all",
        "hangs all recheck=false: Timeout m0 c:T/A m0",
        "hangs all recheck=true: Timeout m0 c:T/A m0:all",
        "hangs none recheck=false: Timeout m0 m0",
        "hangs none recheck=true: Timeout m0 m0:all",
        "hangs full recheck=false: Timeout m0 c:T/A m0:all c m0",
        "hangs full recheck=true: Timeout m0 c:T/A m0:all c m0:all",
    ]

    /// A restore whose put-backs give the reasons of `reasons`, one per put-back (nil once they are used up).
    final class FakeRestore: DestinationRestoring, @unchecked Sendable {
        var reasons: [String?]
        var calls: [String] = []
        init(_ reasons: [String?]) { self.reasons = reasons }
        func putBack() -> String? {
            calls.append("putBack")
            return reasons.isEmpty ? nil : reasons.removeFirst()
        }
        func adoptPendingCalendar() { calls.append("adopt") }
        func refusePendingCalendar() { calls.append("refuse") }
    }

    /// --confirm-kills restore: a put-back that found only a calendar of holidays that the system added counts as a
    /// fallback, every test is run without mutants, and the calendar is taken into the snapshot when that run passes.
    /// (As in `aRecheckThatFailsOnlyOutsideTheReachIsRepeated`: the recheck of mutant 0 fails once outside its reach,
    /// and every test is run without mutants before it is repeated. Mutant 1 survives, so that this is the only run
    /// without mutants.)
    @Test func aCalendarOfHolidaysAddedByTheSystemIsTakenAfterAllTheTestsPass() throws {
        func project() -> Project {
            let project = Project()
            project.recheck = true
            project.suites = [0: "A", 1: "B"]
            project.behaviours = [0: .failsOnceWhenEveryTestRuns, 1: .passes]
            return project
        }
        try withTemporaryDirectory { directory in
            let calendar = project()
            let restore = FakeRestore([SimulatorRestore.calendarAddedReason])
            let executor = try run(calendar, mutants: 2, restore: restore, in: directory)
            #expect((0..<2).map { executor.results[$0]?.status } == [.survived, .survived])
            #expect(calendar.log == ["m0", "m1", "m0:all", "c", "m0:all", "m1:all"], "\(calendar.log)")
            #expect(restore.calls == ["putBack", "adopt"])
            #expect(executor.restoreFallbacks == [SimulatorRestore.calendarAddedReason: 1])
            #expect(!executor.warnings.contains { $0.kind == "restoreCalendarNotPassed" })

            // Another reason: nothing is taken
            let other = project()
            let differs = FakeRestore(["what the copy does not cover differs from the snapshot: Calendar"])
            _ = try run(other, mutants: 2, restore: differs, in: directory)
            #expect(other.log == calendar.log, "\(other.log)")
            #expect(differs.calls == ["putBack"])

            // When tests fail in that run, the calendar is refused, the warning names the possible causes with the
            // last mutant (and no stateLeak states it as the cause), once
            let failing = project()
            failing.controlsThatFail = [1]
            let refused = FakeRestore([SimulatorRestore.calendarAddedReason])
            let failed = try run(failing, mutants: 2, restore: refused, in: directory)
            #expect(refused.calls == ["putBack", "refuse"], "\(failing.log)")
            let warning = try #require(failed.warnings.first { $0.kind == "restoreCalendarNotPassed" })
            #expect(warning.message.contains("A/one()") && warning.message.contains("of mutant #0"), "\(warning.message)")
            #expect(!failed.warnings.contains { $0.kind == "stateLeak" })
            #expect(failed.warnings.filter { $0.kind == "restoreCalendarNotPassed" }.count == 1)
        }
    }

    /// --confirm-kills restore, after a put-back that found only a calendar of holidays that the system added, before a
    /// mutant whose run is narrowed to suite B (mutant 2: mutant 0 was killed by suite B, which then passed by itself
    /// without mutants, and mutant 1, reached by no suite, was killed by every test; the put-back before mutant 1 found
    /// nothing). The first run without mutants runs every test. When it ends without a
    /// result, the calendar is neither refused nor taken (that run says nothing, and a later attempt starts from what
    /// the run before it left), and the next attempt still runs every test, also when that one fails a test. When tests
    /// fail in the first run, the calendar is refused, and the next attempt runs only what is due, as with auto.
    @Test func aRunWithoutAResultAfterACalendarOfHolidaysNeitherTakesNorRefusesIt() throws {
        func project(_ configure: (Project) -> Void) -> Project {
            let project = Project()
            project.readsLikeXcodebuild = true
            project.suites = [0: "B", 2: "B"]
            project.behaviours = [0: .fails, 1: .fails, 2: .passes]
            configure(project)
            return project
        }
        try withTemporaryDirectory { directory in
            // Without a result, then a pass
            let noResult = project { $0.controlsWithoutAResult = [2] }
            let pending = FakeRestore([nil, SimulatorRestore.calendarAddedReason])
            let first = try run(noResult, mutants: 3, restore: pending, in: directory)
            #expect(noResult.log == ["m0", "c:T/B", "m1", "c", "c", "m2"], "\(noResult.log)")
            #expect(pending.calls == ["putBack", "putBack"])
            #expect(!first.warnings.contains { $0.kind == "restoreCalendarNotPassed" })

            // Without a result, then a failed test: not the run right after the put-back, so the calendar is not refused
            let thenFails = project {
                $0.controlsWithoutAResult = [2]
                $0.controlsThatFail = [3]
            }
            let stillPending = FakeRestore([nil, SimulatorRestore.calendarAddedReason])
            let second = try run(thenFails, mutants: 3, restore: stillPending, in: directory)
            #expect(thenFails.log.prefix(5) == ["m0", "c:T/B", "m1", "c", "c"], "\(thenFails.log)")
            #expect(stillPending.calls == ["putBack", "putBack"])
            #expect(!second.warnings.contains { $0.kind == "restoreCalendarNotPassed" })

            // A failed test in the run right after the put-back: refused, and then only what is due (with the suite of
            // the test that failed)
            let failing = project { $0.controlsThatFail = [2] }
            let refused = FakeRestore([nil, SimulatorRestore.calendarAddedReason])
            _ = try run(failing, mutants: 3, restore: refused, in: directory)
            #expect(refused.calls == ["putBack", "putBack", "refuse"])
            #expect(failing.log == ["m0", "c:T/B", "m1", "c", "c:T/A+T/B", "m2"], "\(failing.log)")
        }
    }

    /// The recheck of survivors (the default with --select-tests reach): a mutant that passes the suite that reaches it is run against every test before it is
    /// reported. Mutant 0 is detected only by a test of another suite (through state that its own suite's test leaves
    /// in the process); mutant 1 survives every test; mutant 2 is killed by its own suite and needs no second run.
    @Test func survivorsOfNarrowedTestsAreRunAgainstEveryTest() throws {
        try withTemporaryDirectory { directory in
            let project = Project()
            project.recheck = true
            project.suites = [0: "A", 1: "A", 2: "A"]
            project.behaviours = [0: .failsOnlyWhenEveryTestRuns, 1: .passes, 2: .fails]
            let executor = try run(project, mutants: 3, in: directory)
            #expect((0..<3).map { executor.results[$0]?.status } == [.killed, .survived, .killed])
            // The runs against every test come after all the narrowed runs. Every test is run without mutants before
            // the first of them (the run of mutant 2 did not pass) and again after the one that fails
            // (After mutant 2 failed its suite, the suite is run by itself once.)
            // Mutant 0 failed only in a suite that does not reach it: it is run once more after a passing run without
            // mutants, and fails again
            #expect(project.log == ["m0", "m1", "m2", "c:T/A", "c", "m0:all", "c", "m0:all", "c", "m1:all"])
            #expect(executor.recheckedSurvivors == 2)
            // Mutants 0 and 1 got their verdict from every test; mutant 2 was killed by its own suite, and says so
            #expect((0..<3).map { executor.results[$0]?.narrowedOnly } == [nil, nil, true])
            #expect(executor.recheckedDetected == 1)
            #expect(executor.results[0]?.detail?.contains("detected by the whole selection") == true)
            #expect(executor.results[0]?.selectedTests == nil)
            #expect(executor.results[2]?.selectedTests == ["T/A"])

            // Without the option the first mutant is reported as it left its own suite
            let plain = Project()
            plain.suites = project.suites
            plain.behaviours = project.behaviours
            let narrowed = try run(plain, mutants: 3, in: directory)
            #expect((0..<3).map { narrowed.results[$0]?.status } == [.survived, .survived, .killed])
            #expect(plain.log == ["m0", "m1", "m2", "c:T/A"])
            #expect(narrowed.recheckedSurvivors == 0)
            // … and both survivors say that they were not run against all tests; the mutant that was killed does not
            #expect((0..<3).map { narrowed.results[$0]?.narrowedOnly } == [true, true, true])
        }
    }

    /// A mutant that is run against every test without being a recheck (one test reached it: code that may run once
    /// per process, `unnarrowed`) and that fails only in a suite that does not reach it is repeated after a passing run
    /// without mutants, as a recheck is (#559). A test that does not always pass fails once: the mutant is Survived. A
    /// test outside the reach that detects the mutant (through state kept in the process) fails again: Killed.
    @Test func aRunOfEveryTestThatFailsOnlyOutsideTheReachIsRepeated() throws {
        try withTemporaryDirectory { directory in
            func project() -> Project {
                let project = Project()
                project.followsSelection = true
                project.suites = [0: "A", 1: "A"]
                project.reachedByOneTest = [0, 1]
                project.behaviours = [0: .failsOnceWhenEveryTestRuns, 1: .failsOnlyWhenEveryTestRuns]
                return project
            }
            let flaky = project()
            let executor = try run(flaky, mutants: 2, in: directory)
            #expect((0..<2).map { executor.results[$0]?.status } == [.survived, .killed])
            #expect(flaky.log == ["m0:all", "c", "m0:all", "m1:all", "c", "m1:all"], "\(flaky.log)")
            #expect(executor.unnarrowedCount == 2 && executor.recheckedSurvivors == 0)
            #expect(executor.confirmationRuns == 2 && executor.unconfirmedKills == 1)
            // Not counted as a recheck, and its texts do not say that it passed tests that reach it
            #expect(executor.recheckFailuresNotRepeated == 0)
            let detail = executor.results[0]?.detail ?? ""
            #expect(detail.hasPrefix("against the whole selection, only tests of suites that do not reach it failed (B/one()"), "\(detail)")
            // No run of its own came before: the mutant did not cause the failure
            #expect(detail.hasSuffix("passed: the failure came from a test that does not always pass or a result of the tests that differs from run to run with the mutant, such as the order of a Set or Dictionary under Swift's random hashing, which can differ even between two dictionaries of one process"), "\(detail)")
            let warning = executor.warnings.first { $0.kind == "unconfirmedKill" }
            #expect(warning?.key == ConfigJournalAndReportTests.mutant(0).key)
            #expect(warning?.message.contains("was run against the whole selection, and only tests of suites that do not reach it failed (B/one())") == true,
                    "\(warning?.message ?? "")")
            // Every failed test is named: nothing is said of tests that are not, and the warning gives the usual causes
            #expect(warning?.message.hasSuffix("(B/one()). Run again right after the tests had passed without mutants, it passed. It is reported as Survived; the failure came from a test that does not always pass or a result of the tests that differs from run to run with the mutant, such as the order of a Set or Dictionary under Swift's random hashing, which can differ even between two dictionaries of one process.") == true,
                    "\(warning?.message ?? "")")
            #expect(executor.results[0]?.attempts == 2)
            #expect(executor.results[1]?.detail?.contains("confirmed: failed again right after the tests had passed without mutants") == true)

            // Right after another mutant's passing run, not after one without mutants: what that mutant may have left
            // behind is named as a cause too (#686)
            let afterOther = project()
            afterOther.behaviours = [0: .passes, 1: .failsOnceWhenEveryTestRuns]
            let other = try run(afterOther, mutants: 2, in: directory)
            #expect((0..<2).map { other.results[$0]?.status } == [.survived, .survived])
            #expect(afterOther.log == ["m0:all", "m1:all", "c", "m1:all"], "\(afterOther.log)")
            #expect(other.results[1]?.detail?.hasSuffix("passed: the failure came from a test that does not always pass, state that an earlier run left behind or a result of the tests that differs from run to run with the mutant, such as the order of a Set or Dictionary under Swift's random hashing, which can differ even between two dictionaries of one process") == true, "\(other.results[1]?.detail ?? "")")

            // --confirm-kills none: the failure counts as it is
            let plain = project()
            let unconfirmed = try run(plain, mutants: 2, confirmation: .none, in: directory)
            #expect((0..<2).map { unconfirmed.results[$0]?.status } == [.killed, .killed])
            #expect(unconfirmed.confirmationRuns == 0)
        }
    }

    /// A test of a suite that does not reach the mutant, and that does not always pass, fails in the recheck of a survivor. The run is
    /// repeated after a passing run without mutants; it passes, and the mutant is Survived. A test of the reach that
    /// fails in the recheck is a detection when it fails again after a passing run without mutants (the recheck of
    /// mutant 1 comes right after the passing recheck of mutant 0, not after such a run: #535), and one outside the
    /// reach is a detection at once without the confirmation.
    @Test func aRecheckThatFailsOnlyOutsideTheReachIsRepeated() throws {
        try withTemporaryDirectory { directory in
            let project = Project()
            project.recheck = true
            project.suites = [0: "A", 1: "B"]
            project.behaviours = [0: .failsOnceWhenEveryTestRuns, 1: .failsOnlyWhenEveryTestRuns]
            let executor = try run(project, mutants: 2, in: directory)
            // Mutant 0 is reached by suite A: B/one() is outside its reach. Mutant 1 is reached by suite B: B/one()
            // reaches it, and its failure, repeated after a passing run without mutants, is a detection
            #expect((0..<2).map { executor.results[$0]?.status } == [.survived, .killed])
            #expect(project.log == ["m0", "m1", "m0:all", "c", "m0:all", "m1:all", "c", "m1:all"])
            #expect(executor.recheckedSurvivors == 2)
            #expect(executor.recheckedDetected == 1)
            #expect(executor.recheckFailuresNotRepeated == 1)
            #expect(executor.confirmationRuns == 2)
            #expect(executor.unconfirmedKills == 1)
            #expect(executor.results[0]?.detail?.hasPrefix("passed the tests that reach it; against the whole selection, only tests of suites that do not reach it failed (B/one()") == true,
                    "\(executor.results[0]?.detail ?? "")")
            #expect(executor.warnings.first { $0.kind == "unconfirmedKill" }?.message.contains("passed the tests that reach it, and in its run against the whole selection only tests") == true)
            #expect(executor.results[0]?.attempts == 2)
            #expect(executor.results[0]?.selectedTests == nil)
            #expect(executor.warnings.filter { $0.kind == "unconfirmedKill" }.map(\.key) == [ConfigJournalAndReportTests.mutant(0).key])
            #expect(executor.results[0]?.detail?.contains("and the run right after the tests had passed without mutants passed") == true)
            // No passing run without mutants came right before the recheck (mutant 1's narrowed run did): what an
            // earlier run left is a cause too, and the detail names both
            #expect(executor.results[0]?.detail?.hasSuffix("the failure came from a test that does not always pass, state that an earlier run left behind or a result of the tests that differs from run to run with the mutant, such as the order of a Set or Dictionary under Swift's random hashing, which can differ even between two dictionaries of one process") == true,
                    "\(executor.results[0]?.detail ?? "")")

            // A recheck right after a passing run without mutants (mutant 1 failed its suite, so every test is run
            // without mutants first): nothing an earlier run left can explain the failure, and the detail says so
            let afterControl = Project()
            afterControl.recheck = true
            afterControl.suites = [0: "A", 1: "A"]
            afterControl.behaviours = [0: .failsOnceWhenEveryTestRuns, 1: .fails]
            let rechecked = try run(afterControl, mutants: 2, in: directory)
            #expect((0..<2).map { rechecked.results[$0]?.status } == [.survived, .killed])
            #expect(afterControl.log == ["m0", "m1", "c:T/A", "c", "m0:all", "c", "m0:all"], "\(afterControl.log)")
            #expect(rechecked.results[0]?.detail?.hasSuffix("passed: the failure came from a test that does not always pass or a result of the tests that differs from run to run with the mutant, such as the order of a Set or Dictionary under Swift's random hashing, which can differ even between two dictionaries of one process") == true, "\(rechecked.results[0]?.detail ?? "")")

            // --confirm-kills restore: the texts say that the destination may have been put back instead. (The snapshot
            // of a simulator that does not exist cannot be put back: the tests are run without mutants as with auto.)
            let restoring = Project()
            restoring.recheck = true
            restoring.suites = project.suites
            restoring.behaviours = project.behaviours
            let restore = SimulatorRestore(udid: "xcmutate-tests-no-such-simulator", bundleIdentifier: "dev.example.App",
                                           directory: directory.appendingPathComponent("snapshot"))
            let restored = try run(restoring, mutants: 2, restore: restore, in: directory)
            #expect((0..<2).map { restored.results[$0]?.status } == [.survived, .killed])
            #expect(restoring.log == project.log)
            #expect(restored.restoredStates == 0 && restored.restoreFallbacks.values.reduce(0, +) == 2, "\(restored.restoreFallbacks)")
            let clean = "the tests had passed without mutants or the destination had been put back (--confirm-kills restore)"
            #expect(restored.results[0]?.detail?.contains("and the run right after \(clean) passed") == true, "\(restored.results[0]?.detail ?? "")")
            #expect(restored.warnings.first { $0.kind == "unconfirmedKill" }?.message.contains("Run again right after \(clean), it passed.") == true)

            // --confirm-kills restore right after a passing run without mutants: a put-back does not put back
            // everything (verification.md), so what an earlier run left is a cause even then (#686)
            let restoringAfterControl = Project()
            restoringAfterControl.recheck = true
            restoringAfterControl.suites = afterControl.suites
            restoringAfterControl.behaviours = afterControl.behaviours
            let restoredAfterControl = try run(restoringAfterControl, mutants: 2, restore: restore, in: directory)
            #expect((0..<2).map { restoredAfterControl.results[$0]?.status } == [.survived, .killed])
            #expect(restoringAfterControl.log == afterControl.log, "\(restoringAfterControl.log)")
            #expect(restoredAfterControl.results[0]?.detail?.hasSuffix("passed: the failure came from a test that does not always pass, state that an earlier run left behind or a result of the tests that differs from run to run with the mutant, such as the order of a Set or Dictionary under Swift's random hashing, which can differ even between two dictionaries of one process") == true, "\(restoredAfterControl.results[0]?.detail ?? "")")

            // --confirm-kills none: the failure counts as it is
            let plain = Project()
            plain.recheck = true
            plain.suites = project.suites
            plain.behaviours = project.behaviours
            let unconfirmed = try run(plain, mutants: 2, confirmation: .none, in: directory)
            #expect((0..<2).map { unconfirmed.results[$0]?.status } == [.killed, .killed])
            #expect(plain.log == ["m0", "m1", "m0:all", "m1:all"])
        }
    }

    @Test func failuresOutsideTheReachAreToldBySuite() {
        var reach = TestReach()
        // Switch 0: reached by an XCTest suite; switch 1: by a Swift Testing suite with a display name, whose test the
        // log names by its display name too
        reach.suites = [0: ["ObservableTakeTest"], 1: ["Pricing"], 2: ["Unknown"], 4: ["PriceTests"], 5: ["Free"]]
        reach.tests = [0: ["ObservableTakeTest/testTake_Complete_After", "ObservableTakeTest/testTake_Zero"], 1: ["Pricing/Adds tax"], 2: ["Unknown/a"]]
        let selector = ReachSelector(reach: reach, suites: [
            TestSuiteInfo(bundle: "T", name: "ObservableTakeTest", identifier: "ObservableTakeTest", testCount: 2, seconds: 1),
            TestSuiteInfo(bundle: "T", name: "ObservableThrottleTest", identifier: "ObservableThrottleTest", testCount: 1, seconds: 1),
            TestSuiteInfo(bundle: "T", name: "Pricing", identifier: "PriceTests", testCount: 1, seconds: 1),
            TestSuiteInfo(bundle: "T", name: "Free", identifier: "", testCount: 1, seconds: 1),
        ], totalTestCount: 5)
        #expect(selector.failedOnlyOutsideReach(of: 0, failed: ["ObservableThrottleTest/test_ThrottleTimeSpan()"]))
        #expect(!selector.failedOnlyOutsideReach(of: 0, failed: ["ObservableTakeTest/testTake_Complete_After()"]))
        // A test of a suite of the reach that did not itself reach the switch is not outside either
        #expect(!selector.failedOnlyOutsideReach(of: 0, failed: ["ObservableTakeTest/testOther()"]))
        // One failure in the reach is enough
        #expect(!selector.failedOnlyOutsideReach(of: 0, failed: ["ObservableThrottleTest/test_ThrottleTimeSpan()", "ObservableTakeTest/testTake_Zero()"]))
        // The report names the Swift Testing test by its function, the reach by its display name: the same suite
        #expect(!selector.failedOnlyOutsideReach(of: 1, failed: ["PriceTests/addsTax()"]))
        #expect(selector.failedOnlyOutsideReach(of: 1, failed: ["ObservableThrottleTest/test_ThrottleTimeSpan()"]))
        // Nothing to compare: not outside
        #expect(!selector.failedOnlyOutsideReach(of: 0, failed: []))
        // Other failed tests that are not named may be outside the reach as well (#633): only the named ones decide
        #expect(selector.failedOnlyOutsideReach(of: 0, failed: [], othersUnnamed: true))
        #expect(selector.failedOnlyOutsideReach(of: 0, failed: ["ObservableThrottleTest/test_ThrottleTimeSpan()"], othersUnnamed: true))
        #expect(!selector.failedOnlyOutsideReach(of: 0, failed: ["ObservableTakeTest/testTake_Complete_After()"], othersUnnamed: true))
        #expect(!selector.failedOnlyOutsideReach(of: 0, failed: ["a test host crash"]))
        #expect(!selector.failedOnlyOutsideReach(of: 0, failed: ["NotASuite/testA()"]))
        #expect(!selector.failedOnlyOutsideReach(of: 0, failed: ["Module.ObservableThrottleTest/test_ThrottleTimeSpan()"]))
        #expect(!selector.failedOnlyOutsideReach(of: 2, failed: ["ObservableThrottleTest/test_ThrottleTimeSpan()"]))
        #expect(!selector.failedOnlyOutsideReach(of: 3, failed: ["ObservableThrottleTest/test_ThrottleTimeSpan()"]))
        // The reach may name a suite by its identifier
        #expect(selector.failedOnlyOutsideReach(of: 4, failed: ["ObservableThrottleTest/test_ThrottleTimeSpan()"]))
        // A suite of the reach without an identifier cannot be told apart
        #expect(!selector.failedOnlyOutsideReach(of: 5, failed: ["ObservableThrottleTest/test_ThrottleTimeSpan()"]))
        // A failure that is not named Suite/test is not known to be outside
        #expect(!selector.failedOnlyOutsideReach(of: 0, failed: ["ObservableThrottleTest"]))
        // A switch also evaluated outside every test (at launch): what it set is there for every suite, none is outside (#559)
        var atLaunch = reach
        atLaunch.outside = [0]
        let launched = ReachSelector(reach: atLaunch, suites: selector.suites, totalTestCount: 5)
        #expect(!launched.failedOnlyOutsideReach(of: 0, failed: ["ObservableThrottleTest/test_ThrottleTimeSpan()"]))
        #expect(launched.failedOnlyOutsideReach(of: 1, failed: ["ObservableThrottleTest/test_ThrottleTimeSpan()"]))
        // A reach that cannot narrow (tests overlapped in the trace): which suite ran a switch is not known
        var overlapped = reach
        overlapped.reliable = false
        let unknown = ReachSelector(reach: overlapped, suites: selector.suites, totalTestCount: 5)
        #expect(!unknown.failedOnlyOutsideReach(of: 1, failed: ["ObservableThrottleTest/test_ThrottleTimeSpan()"]))
    }

    /// A suite that passes in a run of all tests and fails when it is run by itself (it needs what
    /// another suite leaves in the process) fails with or without a mutant when a run is narrowed to it. That
    /// failure is not a detection: before it counts, the suite is run by itself without mutants; when it fails
    /// there too, also after a run of every test, its mutants are run against every test. Nothing is blamed on a
    /// mutant, and the destination is not given up.
    @Test func aSuiteThatNeedsAnotherSuiteDoesNotKillByItself() throws {
        try withTemporaryDirectory { directory in
            let project = Project()
            project.bNeedsA = true
            project.suites = [0: "B", 1: "B", 2: "A"]
            project.behaviours = [0: .passes, 1: .fails, 2: .fails]
            let executor = try run(project, mutants: 3, in: directory)
            // Mutant 0 survives every test; mutant 1 is killed by a test of B in a run of every test; mutant 2 by its own suite
            #expect((0..<3).map { executor.results[$0]?.status } == [.survived, .killed, .killed])
            // m0 narrowed to B fails; B by itself without mutants fails, twice; every test passes; B by itself fails
            // again: B needs the others. m0 and m1 are then run against every test (after a run of every test
            // without mutants, since the last run did not pass). m1 fails, in A/one(), a suite that does not reach
            // it: that run is repeated after a passing run of every test without mutants, and fails again (#559).
            // Before m2, its suite A is run without mutants and passes by itself, so m2's failure needs no further check
            #expect(project.log == ["m0", "c:T/B", "c:T/B", "c", "c:T/B", "c", "m0:all", "m1:all", "c", "m1:all", "c:T/A", "m2"])
            #expect(executor.warnings.map(\.kind) == ["dependentTests"])
            #expect(executor.warnings.first?.message.contains("T/B") == true)
            #expect(executor.results[0]?.selectedTests == nil)
            #expect(executor.results[2]?.selectedTests == ["T/A"])
        }
    }

    /// What a mutant's run leaves behind may be something that
    /// only another suite removes. The suites of the next mutant then fail by themselves however often they are
    /// run; before the destination is given up, every test is run once without mutants. Nothing is a RunnerError.
    @Test func whatOnlyAnotherSuiteRemovesIsRemovedByARunOfEveryTest() throws {
        try withTemporaryDirectory { directory in
            let project = Project()
            project.onlyARemovesTheLeftover = true
            project.suites = [0: "B", 1: "B", 2: "B"]
            project.behaviours = [0: .failsAndLeavesStateForB, 1: .passes, 2: .passes]
            let executor = try run(project, mutants: 3, in: directory)
            #expect((0..<3).map { executor.results[$0]?.status } == [.killed, .survived, .survived])
            #expect(!executor.warnings.contains { $0.kind == "workerDropped" || $0.kind == "dependentTests" })
            #expect(executor.warnings.contains { $0.kind == "stateLeak" })
            // m0 fails and leaves the state. Is B able to pass by itself? Twice no (the state), then every test (A
            // removes the state), then yes. m0 once more: it fails again, and now that counts. Before m1, B by
            // itself fails on the state; every test removes it; m1 and m2 pass
            #expect(project.log == ["m0", "c:T/B", "c:T/B", "c", "c:T/B", "m0", "c:T/B", "c", "m1", "m2"])
            // The first failures of B by itself are named when B passes by itself after the run of every test; the
            // failure before m1 follows the second run of m0 and goes into the same warning
            let leaks = executor.warnings.filter { $0.kind == "stateLeak" }
            #expect(leaks.count == 1)
            #expect(leaks.first?.key == ConfigJournalAndReportTests.mutant(0).key)
            #expect(leaks.first?.message.hasPrefix("After the run of mutant #0") == true)
            #expect(leaks.first?.message.contains("the tests failed once without mutants (B/two())") == true)
            #expect(leaks.first?.message.contains("The tests failed once more without mutants after a run of this mutant (B/two())") == true,
                    "\(leaks.map(\.message))")
        }
    }

    /// The same, with runs without mutants that fail without naming a test (a process that ended without a result):
    /// what a model runner says is taken as it is, so the warning is the same, with "no result" for the tests.
    @Test func runsWithoutAResultThatPassByThemselvesAfterEveryTestAreNamedToo() throws {
        try withTemporaryDirectory { directory in
            let project = Project()
            project.onlyARemovesTheLeftover = true
            project.controlFailuresNameNoTest = true
            project.suites = [0: "B", 1: "B", 2: "B"]
            project.behaviours = [0: .failsAndLeavesStateForB, 1: .passes, 2: .passes]
            let executor = try run(project, mutants: 3, in: directory)
            // m0 leaves the state; B by itself ends without a result twice; every test removes it; B passes by itself:
            // that is the first warning. m0 once more leaves it; before m1, B fails again and every test removes it:
            // the warning of m0 gets that failure too
            #expect((0..<3).map { executor.results[$0]?.status } == [.killed, .survived, .survived])
            #expect(project.log == ["m0", "c:T/B", "c:T/B", "c", "c:T/B", "m0", "c:T/B", "c", "m1", "m2"])
            let leaks = executor.warnings.filter { $0.kind == "stateLeak" }
            #expect(leaks.count == 1)
            #expect(leaks.first?.message.contains("the tests failed once without mutants (no result)") == true)
            #expect(leaks.first?.message.contains("The tests failed once more without mutants after a run of this mutant (no result)") == true,
                    "\(leaks.map(\.message))")
            #expect(!executor.warnings.contains { $0.kind == "workerDropped" || $0.kind == "dependentTests" })
        }
    }

    /// A destination where the tests no longer pass without mutants is given up, and the warning says which one: the
    /// destination of xcodebuild, or this machine for `--runner swiftpm`.
    @Test func theWarningAboutAGivenUpDestinationNamesIt() throws {
        for (runner, who) in [(TestRunner.xcodebuild, "The destination (platform=macOS)"), (.swiftpm, "This machine (swift test")] {
            try withTemporaryDirectory { directory in
                let project = Project()
                project.controlsStopPassing = true
                project.suites = [0: "A", 1: "A"]
                project.behaviours = [0: .fails, 1: .passes]
                let executor = try run(project, mutants: 2, runner: runner, in: directory)
                let dropped = executor.warnings.filter { $0.kind == "workerDropped" }
                #expect(dropped.count == 1)
                #expect(dropped.first?.message.hasPrefix(who) == true, "\(dropped.map(\.message))")
                #expect(dropped.first?.message.contains("was not used any further: the tests did not pass without mutants in 3 runs in a row") == true)
            }
        }
    }

    // MARK: Scheduling (#384, step 2)

    /// (Not `notActivated`: a run without activation that comes first stops the run at the canary, and with several
    /// workers which mutant comes first depends on the order in which they take them.)
    static let schedulingBehaviours: [Project.Behaviour] = [.passes, .fails, .failsOnlyWhenEveryTestRuns, .hangs, .crashesWhileBRuns]

    /// A project of one mutant per behaviour of `schedulingBehaviours` (twice), on suite A or B in turn.
    private func schedulingProject(recheck: Bool, confirmation: KillConfirmation) -> Project {
        let project = Project()
        project.recheck = recheck
        project.fullConfirmation = confirmation == .full
        for (index, behaviour) in (Self.schedulingBehaviours + Self.schedulingBehaviours).enumerated() {
            project.suites[index] = index % 2 == 0 ? "A" : "B"
            project.behaviours[index] = behaviour
        }
        return project
    }

    /// Every mutant ends in one result or one pending key, never both: the verdicts of each mutant, then the keys that
    /// are pending.
    private func outcome(_ executor: MutantExecutor, mutants: Int) -> [String] {
        let pending = Set(executor.pending)
        #expect(pending.count == executor.pending.count, "a key is pending twice: \(executor.pending)")
        return (0..<mutants).map { id in
            let key = ConfigJournalAndReportTests.mutant(id).key
            let result = executor.results[id]
            #expect(result == nil || !pending.contains(key), "#\(id): a result and a pending key")
            #expect(result != nil || pending.contains(key), "#\(id): neither a result nor a pending key")
            return result?.status.rawValue ?? "pending"
        }
    }

    /// Two workers give each mutant the verdict that one gives (on destinations of their own, whatever the order in
    /// which they take the mutants), with the recheck of survivors on and off and every `--confirm-kills` but
    /// `restore`.
    @Test func twoWorkersGiveTheVerdictsOfOne() throws {
        let count = Self.schedulingBehaviours.count * 2
        for confirmation in KillConfirmation.allCases where confirmation != .restore {
            for recheck in [false, true] {
                try withTemporaryDirectory { directory in
                    let one = try run(schedulingProject(recheck: recheck, confirmation: confirmation), mutants: count, confirmation: confirmation, in: directory)
                    let two = try run(schedulingProject(recheck: recheck, confirmation: confirmation), mutants: count, confirmation: confirmation, workers: 2,
                                      in: directory)
                    let label = "\(confirmation.rawValue) recheck=\(recheck)"
                    #expect(outcome(two, mutants: count) == outcome(one, mutants: count), "\(label)")
                    #expect(one.pending.isEmpty && two.pending.isEmpty, "\(label)")
                    #expect(two.executedCount == one.executedCount, "\(label)")
                    #expect(two.recheckedSurvivors == one.recheckedSurvivors, "\(label)")
                    #expect(two.recheckedDetected == one.recheckedDetected, "\(label)")
                }
            }
        }
    }

    /// The runs of a mutant in the fake runner's log (each takes 0.1 s).
    private func mutantRuns(_ project: Project) -> Int { project.log.filter { $0.hasPrefix("m") }.count }

    /// The counters of runs (#472) against the fake runner's log, without shared processes: every run of a mutant adds
    /// its time to `mutantSeconds`, whatever came next (a result, a recheck, a deferral to the serial runs), and each
    /// run alone is in one part of the breakdown.
    private func expectRunCountersMatchTheLog(_ executor: MutantExecutor, _ project: Project, _ label: String) {
        #expect(abs(executor.mutantSeconds - 0.1 * Double(mutantRuns(project))) < 1e-9, "\(label): \(executor.mutantSeconds) s, \(project.log)")
        let b = executor.breakdown
        #expect(b.ownTestsMutants + b.wholeSelectionMutants + b.recheckMutants == executor.aloneCount, "\(label)")
        #expect(abs(b.ownTestsSeconds + b.wholeSelectionSeconds + b.recheckSeconds - executor.mutantSeconds) < 1e-9, "\(label)")
        #expect(executor.sharedKilled == 0 && executor.sharedSurvived == 0 && executor.confirmedDirectly == 0, "\(label)")
        // Why they were not stopped at the first failure (#565): with the fake runner, once for each mutant whose result
        // came from a run alone against every test; a run set back or deferred adds nothing, nor a narrowed result
        let fromAll = executor.results.values.filter { $0.selectedTests == nil }.count
        #expect(executor.firstFailureSkipped == (fromAll > 0 ? ["runner": fromAll] : [:]), "\(label): \(executor.firstFailureSkipped)")
    }

    /// A narrowed survivor that is rechecked is two runs alone, one against its own tests and one against all, and one
    /// settled mutant, with one worker and with two (#472).
    @Test func aRecheckedSurvivorIsTwoRunsAndOneResult() throws {
        for workers in [1, 2] {
            try withTemporaryDirectory { directory in
                let project = Project()
                project.recheck = true
                project.suites = [0: "A"]
                project.behaviours = [0: .passes]
                let executor = try run(project, mutants: 1, workers: workers, in: directory)
                #expect(project.log == ["m0", "m0:all"], "workers=\(workers)")
                #expect(executor.results[0]?.status == .survived)
                #expect(executor.executedCount == 1)
                #expect(executor.aloneCount == 2)
                #expect(executor.breakdown.ownTestsMutants == 1 && executor.breakdown.recheckMutants == 1 && executor.breakdown.wholeSelectionMutants == 0)
                expectRunCountersMatchTheLog(executor, project, "workers=\(workers)")
            }
        }
    }

    /// The runs that recheck survivors against the whole selection are timed as rechecks, and the runs against the
    /// mutants' own tests as runs alone: the time left that goes with each result of a recheck rests on the rechecks
    /// measured so far, and only from `RemainingTime.enough` of them on is it more than a rough one.
    @Test func theTimeLeftForRechecksRestsOnTheRechecksMeasured() throws {
        try withTemporaryDirectory { directory in
            let project = Project()
            project.recheck = true
            project.suites = [0: "A", 1: "A", 2: "A", 3: "A"]
            let recorder = ProgressRecorder(heartbeat: .manual)
            let url = directory.appendingPathComponent("progress.jsonl")
            try recorder.open(url, append: false)
            let executor = try run(project, mutants: 4, recorder: recorder, in: directory)
            recorder.finish(exitCode: 0)
            #expect(project.log == ["m0", "m1", "m2", "m3", "m0:all", "m1:all", "m2:all", "m3:all"])
            #expect((0..<4).allSatisfy { executor.results[$0]?.status == .survived })
            let reliable = try ProgressRecorderTests.events(url).filter { $0["event"] as? String == "mutant" }.map { $0["remainingReliable"] as? Bool }
            // After one and two rechecks the others still waiting are timed roughly; after three, and with none left, not
            #expect(reliable == [false, false, true, true])
        }
    }

    /// Without shared processes, a mutant that another worker is still running will run alone too: the time left counts
    /// it as such, so once enough runs alone were measured the time left that goes with each result is a reliable one
    /// even while worker 2 is in the middle of a run.
    @Test func theTimeLeftCountsAMutantInAnotherWorkersHandsAsARunAlone() throws {
        try withTemporaryDirectory { directory in
            let project = Project()
            project.slowRunsOn = (worker: 1, seconds: 0.5)
            let recorder = ProgressRecorder(heartbeat: .manual)
            let url = directory.appendingPathComponent("progress.jsonl")
            try recorder.open(url, append: false)
            let executor = try run(project, mutants: 8, workers: 2, recorder: recorder, in: directory)
            recorder.finish(exitCode: 0)
            #expect((0..<8).allSatisfy { executor.results[$0]?.status == .survived }, "\(project.log)")
            let reliable = try ProgressRecorderTests.events(url).filter { $0["event"] as? String == "mutant" }.map { $0["remainingReliable"] as? Bool }
            #expect(reliable.count == 8)
            #expect(reliable.dropFirst(RemainingTime.enough).allSatisfy { $0 == true }, "\(reliable) \(project.log)")
        }
    }

    /// A detection by every test that stopped at its first failing test is counted in `wholeSelectionStopped` when its
    /// result is settled; a recheck or a confirmation against every test that stops there keeps the flag on its result
    /// but is not counted, and neither is a survivor (#472).
    @Test func aStoppedRunOfEveryTestIsCountedWhenItsResultIsSettled() throws {
        try withTemporaryDirectory { directory in
            let project = Project()
            project.recheck = true
            project.stopsAtFirstFailure = true
            project.suites = [1: "A"]
            project.behaviours = [0: .fails, 1: .failsOnlyWhenEveryTestRuns, 2: .passes]
            let executor = try run(project, mutants: 3, in: directory)
            #expect(executor.results[0]?.status == .killed && executor.results[0]?.stoppedAtFirstFailure == true, "\(project.log)")
            #expect(executor.results[1]?.status == .killed && executor.results[1]?.stoppedAtFirstFailure == true, "\(project.log)")
            #expect(executor.results[2]?.status == .survived && executor.results[2]?.stoppedAtFirstFailure == nil, "\(project.log)")
            #expect(executor.breakdown.wholeSelectionStopped == 1, "\(project.log)")
            expectRunCountersMatchTheLog(executor, project, "\(project.log)")
            // Why runs against every test were not stopped at their first failing test by the tool's driver (#565): the
            // fake runner is a runner of its own, which decides that first. One count per mutant: the narrowed run of
            // mutant 1 is not counted, and its recheck against every test is its one count
            #expect(executor.firstFailureSkipped == ["runner": 3], "\(executor.firstFailureSkipped) \(project.log)")
        }
        // Nor is the run against every test that confirms a narrowed detection (`--confirm-kills full`)
        try withTemporaryDirectory { directory in
            let project = Project()
            project.fullConfirmation = true
            project.followsSelection = true
            project.stopsAtFirstFailure = true
            project.suites = [0: "A"]
            project.behaviours = [0: .fails]
            let executor = try run(project, mutants: 1, confirmation: .full, in: directory)
            #expect(project.log.filter { $0.hasPrefix("m") } == ["m0", "m0:all"], "\(project.log)")
            #expect(executor.results[0]?.status == .killed && executor.results[0]?.stoppedAtFirstFailure == true, "\(project.log)")
            #expect(executor.breakdown.wholeSelectionStopped == 0, "\(project.log)")
            #expect(executor.firstFailureSkipped == ["runner": 1], "\(executor.firstFailureSkipped) \(project.log)")
        }
    }

    /// A narrowed detection that the whole selection reports as Survived (`--confirm-kills full`): two runs alone (the
    /// detection, then the run against all), one settled mutant, with one worker and with two (#472).
    @Test func aDetectionThatTheWholeSelectionDoesNotConfirmCountsEveryRun() throws {
        for workers in [1, 2] {
            try withTemporaryDirectory { directory in
                let project = Project()
                project.fullConfirmation = true
                project.followsSelection = true
                project.suites = [0: "A"]
                project.behaviours = [0: .failsOnlyWhenNarrowed]
                let executor = try run(project, mutants: 1, confirmation: .full, workers: workers, in: directory)
                let label = "workers=\(workers): \(project.log)"
                #expect(executor.results[0]?.status == .survived, "\(label)")
                #expect(executor.detectionsNotConfirmedByAll == 1, "\(label)")
                #expect(executor.executedCount == 1)
                #expect(executor.aloneCount == mutantRuns(project), "\(label)")
                #expect(executor.breakdown.recheckMutants == 1, "\(label)")
                #expect(executor.aloneCount == 2 && executor.breakdown.ownTestsMutants == 1, "\(label)")
                expectRunCountersMatchTheLog(executor, project, label)
            }
        }
    }

    /// A detection made while two workers ran side by side is deferred to the serial runs at the end (`--confirm-kills
    /// all`). That run is counted as a run alone, with its time, on top of the runs that one worker makes (#472).
    @Test func aRunDeferredToTheSerialRunsIsCounted() throws {
        try withTemporaryDirectory { directory in
            func project() -> Project {
                let project = Project()
                project.suites = [0: "A", 1: "B", 2: "A", 3: "B"]
                project.behaviours = [0: .fails, 1: .fails, 2: .fails, 3: .fails]
                return project
            }
            let oneProject = project()
            let one = try run(oneProject, mutants: 4, confirmation: .all, in: directory)
            let twoProject = project()
            let two = try run(twoProject, mutants: 4, confirmation: .all, workers: 2, in: directory)
            let label = "\(oneProject.log) / \(twoProject.log)"
            #expect(two.serialConfirmations > 0, "\(label)")
            #expect(two.executedCount == one.executedCount && two.executedCount == 4)
            #expect(two.aloneCount == one.aloneCount + two.serialConfirmations, "\(label)")
            #expect(abs(two.mutantSeconds - one.mutantSeconds - 0.1 * Double(two.serialConfirmations)) < 1e-9, "\(label)")
            expectRunCountersMatchTheLog(one, oneProject, "one worker")
            expectRunCountersMatchTheLog(two, twoProject, "two workers")
        }
    }

    /// One worker and two give the same settled counters and verdicts. The run counters of each match its own runs, and
    /// two workers make every kind of run that one makes (#472). How many runs that is can differ either way: a failure
    /// that does not come directly after a passing run of the tests without mutants is repeated, and with Timeouts run
    /// again at the end with one worker as with several (#656), what comes directly before a run depends on the order in
    /// which the workers finish.
    @Test func twoWorkersCountTheRunsTheyMakeAndTheResultsOfOne() throws {
        let count = Self.schedulingBehaviours.count * 2
        for confirmation in KillConfirmation.allCases where confirmation != .restore {
            for recheck in [false, true] {
                try withTemporaryDirectory { directory in
                    let oneProject = schedulingProject(recheck: recheck, confirmation: confirmation)
                    let one = try run(oneProject, mutants: count, confirmation: confirmation, in: directory)
                    let twoProject = schedulingProject(recheck: recheck, confirmation: confirmation)
                    let two = try run(twoProject, mutants: count, confirmation: confirmation, workers: 2, in: directory)
                    let label = "\(confirmation.rawValue) recheck=\(recheck)"
                    expectRunCountersMatchTheLog(one, oneProject, label + ", one worker")
                    expectRunCountersMatchTheLog(two, twoProject, label + ", two workers")
                    #expect(two.executedCount == one.executedCount, "\(label)")
                    #expect(two.breakdown.wholeSelectionStopped == one.breakdown.wholeSelectionStopped, "\(label)")
                    #expect(two.aloneCount >= one.aloneCount, "\(label)")
                    #expect((0..<count).map { two.results[$0]?.status } == (0..<count).map { one.results[$0]?.status }, "\(label)")
                    let runsOf = { (project: Project) in Set(project.log.filter { $0.hasPrefix("m") }) }
                    #expect(runsOf(twoProject).isSuperset(of: runsOf(oneProject)), "\(label): \(oneProject.log) / \(twoProject.log)")
                }
            }
        }
    }

    /// A worker whose destination stops working is dropped; what it held or would have run goes to the worker that is
    /// left, and every mutant still gets the verdict that one worker gives. (Without the recheck of survivors: `Project`
    /// takes the second run of a mutant for the recheck, and a run made again elsewhere would be one.)
    @Test func whatADroppedWorkerHeldRunsOnTheWorkerThatIsLeft() throws {
        let count = Self.schedulingBehaviours.count * 2
        for confirmation in [KillConfirmation.auto, .all, .none] {
            try withTemporaryDirectory { directory in
                let one = try run(schedulingProject(recheck: false, confirmation: confirmation), mutants: count, confirmation: confirmation, in: directory)
                let project = schedulingProject(recheck: false, confirmation: confirmation)
                project.workerThatStopsWorking = 1
                let two = try run(project, mutants: count, confirmation: confirmation, workers: 2, in: directory)
                #expect(outcome(two, mutants: count) == outcome(one, mutants: count), "\(confirmation.rawValue): \(project.log)")
                #expect(two.pending.isEmpty)
                // Worker 1 was given up if it ever needed a run without mutants (it usually does; when it does not,
                // worker 0 took the work that needed one)
                #expect(two.warnings.filter { $0.kind == "workerDropped" }.count <= 1)
                #expect(two.liveWorkers.contains(0))
            }
        }
    }

    /// A worker with nothing to take waits while another still holds a mutant: when that worker is dropped and hands
    /// its mutant on, the waiting worker runs it. (A worker that returned instead would leave it without a verdict.)
    @Test func anIdleWorkerWaitsForWhatAnotherMayHandOn() throws {
        try withTemporaryDirectory { directory in
            let project = Project()
            project.suites = [0: "A", 1: "A"]
            // Each mutant's first run stops before its tests (it runs again after a run without mutants); later runs
            // pass. Worker 0 needs no run without mutants first, so it takes a mutant at once and holds it until worker
            // 1 runs the other; it is then done, and idle for a second while worker 1's run goes on. Worker 1's run
            // without mutants after it fails: worker 1 is dropped and hands its mutant on.
            project.behaviours = [0: .startsSlowlyOnce, 1: .startsSlowlyOnce]
            project.othersWaitForAFirstRunOn = 1
            project.slowRunsOn = (worker: 1, seconds: 1)
            project.workerThatStopsWorking = 1
            let executor = try run(project, mutants: 2, workers: 2, in: directory)
            #expect(outcome(executor, mutants: 2) == ["Survived", "Survived"], "\(project.log)")
            // The mutant that worker 1 held was run again on worker 0
            #expect(project.runsByWorker.last?.worker == 0, "\(project.runsByWorker)")
            #expect(executor.warnings.contains { $0.kind == "workerDropped" }, "\(executor.warnings.map(\.kind)) \(project.runsByWorker) \(project.log)")
        }
    }

    /// When the last destination stops working, every mutant without a result ends as a RunnerError that says why,
    /// and none is pending or counted twice.
    @Test func whenTheLastWorkerIsDroppedEveryMutantEndsOnce() throws {
        let count = Self.schedulingBehaviours.count * 2
        for workers in [1, 2] {
            try withTemporaryDirectory { directory in
                let project = schedulingProject(recheck: true, confirmation: .auto)
                project.controlsStopPassing = true
                if workers == 2 { project.workerThatStopsWorking = 1 }
                let executor = try run(project, mutants: count, workers: workers, in: directory)
                let statuses = outcome(executor, mutants: count)
                #expect(!statuses.contains("pending"), "\(workers): \(statuses)")
                #expect(executor.results.count == count)
                let notRun = executor.results.values.filter { $0.detail?.hasPrefix("not run: the tests no longer pass without mutants") == true }
                #expect(!notRun.isEmpty, "\(workers)")
                #expect(notRun.allSatisfy { $0.status == .runnerError })
            }
        }
    }

    /// The last worker to be dropped keeps the RunnerError of the run just before (no worker is left to run it again).
    /// A worker that is dropped while another is left hands it on. The mutants that never ran get no verdict and are
    /// not counted as narrowed or unnarrowed runs, nor is the run handed on (#466).
    @Test func theLastWorkerDroppedKeepsItsRunnerError() throws {
        for workers in [1, 2] {
            try withTemporaryDirectory { directory in
                let project = Project()
                for id in 0..<4 {
                    project.suites[id] = "A"
                    project.behaviours[id] = .runnerErrorThenControlFails
                }
                // Every run without mutants after the first fails: each worker is dropped after its first RunnerError
                project.controlsThatFail = Set(2...300)
                let executor = try run(project, mutants: 4, workers: workers, in: directory)
                let statuses = outcome(executor, mutants: 4)
                #expect(statuses.allSatisfy { $0 == "RunnerError" }, "\(workers): \(statuses)")
                let notRun = executor.results.values.filter { $0.detail?.hasPrefix("not run: the tests no longer pass without mutants") == true }
                let kept = executor.results.filter { $0.value.detail?.hasPrefix("not run") != true }
                #expect(kept.count == 1, "\(workers): \(executor.results.mapValues { $0.detail ?? "" })")
                // The one kept is the last run of the worker dropped last (the warnings come in the order of the drops)
                let last = executor.warnings.last { $0.kind == "workerDropped" }?.message ?? ""
                let worker = workers == 1 ? 0 : (0..<workers).first { last.hasPrefix("Worker \($0 + 1) ") } ?? -1
                #expect(kept.keys.sorted() == [project.runsByWorker.last { $0.worker == worker }?.mutant ?? -1], "\(workers): \(last)")
                if workers == 1 { #expect(kept.keys.sorted() == [0]) }
                #expect(executor.narrowedCount + executor.unnarrowedCount == 4 - notRun.count, "\(workers)")
            }
        }
    }

    /// A RunnerError handed on by a dropped worker is taken back from the count it was in: the narrowed runs, or the
    /// runs against the whole selection and, of those, the ones of mutants that every suite reaches (#466).
    @Test(arguments: [false, true]) func aRunHandedOnIsTakenBackFromItsOwnCount(everySuite: Bool) throws {
        try withTemporaryDirectory { directory in
            let project = Project()
            for id in 0..<4 {
                if everySuite { project.everySuite.insert(id) } else { project.suites[id] = "A" }
                project.behaviours[id] = .runnerErrorThenControlFails
            }
            // Every run without mutants after the first fails: worker 1 or 2 is dropped after its first RunnerError and
            // hands that mutant to the other
            project.controlsThatFail = Set(2...300)
            let executor = try run(project, mutants: 4, workers: 2, in: directory)
            #expect(executor.warnings.filter { $0.kind == "workerDropped" }.count == 2)
            let ran = 4 - executor.results.values.filter { $0.detail?.hasPrefix("not run: the tests no longer pass without mutants") == true }.count
            #expect(ran >= 1)
            #expect(executor.narrowedCount == (everySuite ? 0 : ran), "\(everySuite)")
            #expect(executor.unnarrowedCount == (everySuite ? ran : 0), "\(everySuite)")
            #expect(executor.allSuitesCount == (everySuite ? ran : 0), "\(everySuite)")
        }
    }

    // MARK: The serial runs at the end (#466)

    /// Two workers with `--confirm-kills all`: a detection seen while they run side by side is run again alone at the
    /// end. When that run passes the mutant's own tests, the recheck against the whole selection that it queues is
    /// run, and gives the verdict (it used to stay queued and end as a RunnerError that said no destination was left).
    @Test func aRecheckQueuedByTheSerialRunsIsRun() throws {
        try withTemporaryDirectory { directory in
            let project = Project()
            project.recheck = true
            project.followsSelection = true
            for id in 0..<4 {
                project.suites[id] = id % 2 == 0 ? "A" : "B"
                project.behaviours[id] = .failsTheFirstTimeOnly
            }
            let executor = try run(project, mutants: 4, confirmation: .all, workers: 2, in: directory)
            for id in 0..<4 {
                let result = executor.results[id]
                #expect(result?.status == .survived, "#\(id): \(result?.status.rawValue ?? "none") \(result?.detail ?? "") \(project.log)")
                #expect(result?.detail?.hasPrefix("not run") != true)
            }
            #expect(executor.pending.isEmpty)
            #expect(executor.recheckedSurvivors == 4)
            #expect(executor.serialConfirmations == 4)
        }
    }

    /// A mutant whose run side by side ends without a result and is detected when run once more is deferred to the
    /// serial runs (`--confirm-kills all`), like a detection at the first try: the RunnerError of the first try is not
    /// settled as its result.
    @Test func aDetectionAtTheSecondTryIsDeferredToTheSerialRuns() throws {
        try withTemporaryDirectory { directory in
            let project = Project()
            project.behaviours = [0: .runnerErrorThenFails]
            let executor = try run(project, mutants: 1, confirmation: .all, workers: 2, in: directory)
            #expect(executor.results[0]?.status == .killed, "\(executor.results[0]?.detail ?? "") \(project.log)")
            #expect(executor.serialConfirmations == 1, "\(project.log)")
            // Settled once, by the serial run
            #expect(executor.executedCount == 1, "\(project.log)")
            #expect(project.log.filter { $0 == "m0" }.count == 3, "\(project.log)")
            #expect(executor.pending.isEmpty)
        }
    }

    /// When the destination of the serial runs stops working, they go on on another worker that is left (they used
    /// to stop, and the rest ended as RunnerErrors that said no destination was left).
    @Test func theSerialRunsGoOnOnAnotherWorker() throws {
        try withTemporaryDirectory { directory in
            let project = Project()
            project.recheck = true
            project.followsSelection = true
            for id in 0..<4 {
                project.suites[id] = id % 2 == 0 ? "A" : "B"
                project.behaviours[id] = .failsTheFirstTimeOnly
            }
            // The serial runs start on worker 1 (index 0), which stops working at its first run there. It must have run a
            // mutant side by side with worker 2: otherwise nothing is due before its serial runs (its tests passed without
            // mutants at the start, and every mutant it runs then passes), no run without mutants fails, and it is never
            // given up (#526)
            project.workerThatStopsAtASecondRun = 0
            project.othersWaitForAFirstRunOn = 0
            let executor = try run(project, mutants: 4, confirmation: .all, workers: 2, in: directory)
            #expect(executor.warnings.filter { $0.kind == "workerDropped" }.count == 1, "\(project.log)")
            for id in 0..<4 {
                let result = executor.results[id]
                #expect(result?.status == .survived, "#\(id): \(result?.status.rawValue ?? "none") \(result?.detail ?? "") \(project.log)")
            }
            #expect(executor.pending.isEmpty)
        }
    }

    /// The serial runs never move to a worker that was not used because its tests did not pass without mutants at the
    /// start: when theirs stops working, the rest gets no verdict.
    @Test func theSerialRunsDoNotMoveToAWorkerThatWasNotUsed() throws {
        try withTemporaryDirectory { directory in
            let project = Project()
            project.recheck = true
            project.followsSelection = true
            for id in 0..<4 {
                project.suites[id] = id % 2 == 0 ? "A" : "B"
                project.behaviours[id] = .failsTheFirstTimeOnly
            }
            project.workerNotUsed = 1
            project.workerThatStopsAtASecondRun = 0
            let executor = try run(project, mutants: 4, confirmation: .all, workers: 2, in: directory)
            // One warning that worker 2 was not used, one that worker 1 was given up; none that worker 2 was given up
            let dropped = executor.warnings.filter { $0.kind == "workerDropped" }.map(\.message)
            #expect(dropped.count == 2, "\(dropped)")
            #expect(dropped.filter { $0.contains("worker 2 was not used") }.count == 1, "\(dropped)")
            #expect(executor.pending.isEmpty)
            #expect(executor.results.count == 4)
            #expect(executor.results.values.contains { $0.detail?.hasPrefix("not run: the tests no longer pass") == true }, "\(project.log)")
        }
    }

    /// A recheck in the serial runs that ends as a RunnerError on a destination that is then given up runs again on
    /// another worker, and is counted once.
    @Test func aRecheckHandedToAnotherWorkerIsCountedOnce() throws {
        try withTemporaryDirectory { directory in
            let project = Project()
            project.recheck = true
            project.followsSelection = true
            for id in 0..<4 {
                project.suites[id] = id % 2 == 0 ? "A" : "B"
                project.behaviours[id] = .failsTheFirstTimeOnly
            }
            project.workerThatLosesARunOfEveryTest = 0
            project.othersWaitForAFirstRunOn = 0
            let executor = try run(project, mutants: 4, confirmation: .all, workers: 2, in: directory)
            #expect(project.log.contains { $0.hasSuffix(":lost") }, "\(project.log)")
            #expect(executor.results.values.allSatisfy { $0.status == .survived }, "\(executor.results.mapValues { "\($0.status.rawValue) \($0.detail ?? "")" }) \(project.log)")
            #expect(executor.recheckedSurvivors == 4)
            #expect(executor.executedCount == 4)
            #expect(executor.narrowedCount + executor.unnarrowedCount == 4)
        }
    }

    /// Rechecks that never ran because the last destination stopped working are not counted as rechecks (they end as
    /// RunnerErrors that say why).
    @Test func rechecksThatDidNotRunAreNotCounted() throws {
        try withTemporaryDirectory { directory in
            let project = Project()
            project.recheck = true
            project.followsSelection = true
            project.suites = [0: "A", 1: "B", 2: "A", 3: "A"]
            // 0 and 1 survive their suites and wait for their rechecks. 2 fails, and from then on no run without
            // mutants passes (the check that its suite passes by itself is one): the destination is given up
            project.behaviours = [0: .passes, 1: .passes, 2: .fails, 3: .passes]
            project.everythingStopsAfter = 2
            let executor = try run(project, mutants: 4, in: directory)
            for id in 0..<4 {
                #expect(executor.results[id]?.status == .runnerError, "#\(id) \(project.log)")
                #expect(executor.results[id]?.detail?.hasPrefix("not run: the tests no longer pass") == true)
            }
            #expect(executor.recheckedSurvivors == 0)
        }
    }

    // MARK: Cut short during a handoff (#384, step 3)

    /// Where the run is cut short: during the first run of a mutant while the workers run side by side, during a
    /// recheck against the whole selection, and during a provisional result's run alone at the end.
    static let stopPoints: [(String, @Sendable (Int, Int, [String]?) -> Bool)] = [
        ("first run of #3", { mutant, run, _ in mutant == 3 && run == 1 }),
        ("a recheck", { _, _, selected in selected == nil }),
        ("a serial run", { _, run, selected in run == 2 && selected != nil })
    ]

    /// Cut short anywhere, with one worker or two: every mutant ends in exactly one result or one pending key, the
    /// journal holds exactly the results (no provisional result and nothing pending reaches it), and a mutant that was
    /// running is pending.
    @Test func cutShortEveryMutantEndsOnceAndOnlyResultsReachTheJournal() throws {
        for (label, when) in Self.stopPoints {
            for workers in [1, 2] {
                try withTemporaryDirectory { directory in
                    let project = Project()
                    project.recheck = true
                    project.followsSelection = true
                    let behaviours: [Project.Behaviour] = [.failsTheFirstTimeOnly, .passes, .fails, .failsTheFirstTimeOnly, .passes, .failsTheFirstTimeOnly]
                    for (id, behaviour) in behaviours.enumerated() {
                        project.suites[id] = id % 2 == 0 ? "A" : "B"
                        project.behaviours[id] = behaviour
                    }
                    project.stopWhen = when
                    let executor = try run(project, mutants: behaviours.count, confirmation: .all, workers: workers, in: directory)
                    let name = "\(label), \(workers) worker(s): \(project.log)"
                    let statuses = outcome(executor, mutants: behaviours.count)
                    guard project.log.contains("stop") else {
                        // (One worker never makes a provisional result, so it has no serial run to stop)
                        #expect(label == "a serial run" && workers == 1, "\(name)")
                        return
                    }
                    #expect(project.stop.isStopped)
                    let stopped = try #require(project.stoppedDuring)
                    // The run that the stop cut short is not a result, whichever run it was
                    #expect(statuses[stopped] == "pending", "#\(stopped) \(statuses) \(name)")
                    let journal = Journal(url: try #require(project.journal))
                    _ = journal.load()
                    let recorded = Set(journal.settled.keys)
                    let given = Set(executor.results.values.map(\.mutant.key))
                    #expect(recorded == given, "\(name)")
                    #expect(recorded.isDisjoint(with: executor.pending), "\(name)")
                }
            }
        }
    }

    /// The warning about a given-up destination tells what to check on a simulator only for a simulator.
    @Test func onlyASimulatorGetsTheChecksForASimulator() throws {
        for (destination, simulator) in [("platform=macOS", false), ("platform=iOS Simulator,name=Any", true)] {
            try withTemporaryDirectory { directory in
                let project = Project()
                project.controlsStopPassing = true
                project.suites = [0: "A", 1: "A"]
                project.behaviours = [0: .fails, 1: .passes]
                let executor = try run(project, mutants: 2, destination: destination, in: directory)
                let message = executor.warnings.first { $0.kind == "workerDropped" }?.message ?? ""
                #expect(message.contains("What to check: whether a system dialog is on the simulator's screen") == simulator, "\(destination): \(message)")
                #expect(message.contains("What to check: whether the tests pass there when run by hand, and what the logs say") == !simulator, "\(destination): \(message)")
            }
        }
    }

    /// The report counts the mutants that were run against the whole selection, and of those, the ones whose reaching
    /// suites are all the suites (the others: tests not known).
    @Test func mutantsRunAgainstTheWholeSelectionAreCountedByReason() throws {
        try withTemporaryDirectory { directory in
            let project = Project()
            // Mutant 0: narrowed to A. Mutant 1: reached by both suites. Mutants 2 and 3: no test known to reach them
            project.suites = [0: "A"]
            project.everySuite = [1]
            let executor = try run(project, mutants: 4, in: directory)
            #expect((0..<4).map { executor.results[$0]?.status } == [.survived, .survived, .survived, .survived])
            #expect((0..<4).map { executor.results[$0]?.selectedTests } == [["T/A"], nil, nil, nil])
            #expect(executor.narrowedCount == 1)
            #expect(executor.unnarrowedCount == 3)
            #expect(executor.allSuitesCount == 1)
        }
    }

    /// After a crash, the tests that were running when the host ended stand with the failed one in choosing what the
    /// run without mutants before the repeat covers: what the crash left behind may show in them first.
    @Test func theTestsRunningAtACrashAreRunWithoutMutantsBeforeItIsRepeated() throws {
        try withTemporaryDirectory { directory in
            let project = Project()
            project.suites = [0: "A", 1: "A"]
            project.behaviours = [0: .fails, 1: .crashesWhileBRuns]
            let executor = try run(project, mutants: 2, in: directory)
            #expect((0..<2).map { executor.results[$0]?.status } == [.killed, .crash])
            // m0 fails; A passes by itself. m1 crashes in A while B/two() runs: before m1 is run again, A and B are
            // run without mutants
            #expect(project.log == ["m0", "c:T/A", "m1", "c:T/A+T/B", "m1"])
        }
    }

    /// A run in which the switch was not evaluated as active passed: the next mutant needs no run without mutants
    /// before it. (The first mutant is the canary, which must be activated.)
    @Test func aRunThatDidNotActivateTheMutantCountsAsPassing() throws {
        try withTemporaryDirectory { directory in
            let project = Project()
            project.suites = [0: "A", 1: "A", 2: "A"]
            project.behaviours = [1: .notActivated]
            let executor = try run(project, mutants: 3, in: directory)
            #expect((0..<3).map { executor.results[$0]?.status } == [.survived, .notActivated, .survived])
            #expect(project.log == ["m0", "m1", "m2"])
        }
    }

    /// After a RunnerError the next mutant's tests are run without mutants whatever --confirm-kills says. When that run
    /// fails, the mutant of the RunnerError is named as having left state behind only where runs without mutants
    /// apply: with `--confirm-kills none` the run only checks that the destination works.
    @Test func aRunWithoutMutantsAfterARunnerErrorWarnsOnlyWhereSuchRunsApply() throws {
        for confirmation in [KillConfirmation.auto, .none] {
            try withTemporaryDirectory { directory in
                let project = Project()
                project.suites = [0: "A", 1: "A", 2: "A"]
                project.behaviours = [0: .fails, 1: .runnerErrorThenControlFails]
                let executor = try run(project, mutants: 3, confirmation: confirmation, in: directory)
                #expect((0..<3).map { executor.results[$0]?.status } == [.killed, .runnerError, .survived])
                // m0 fails (with auto, A then passes by itself, so that is known before m2). m1 twice: a RunnerError
                // is run once more. Before m2, A without mutants fails once, then every test passes
                let expected = confirmation == .none ? ["m0", "m1", "m1", "c:T/A", "c", "m2"] : ["m0", "c:T/A", "m1", "m1", "c:T/A", "c", "m2"]
                #expect(project.log == expected, "\(confirmation)")
                let leaks = executor.warnings.filter { $0.kind == "stateLeak" }
                #expect(leaks.map(\.key) == (confirmation == .none ? [] : [ConfigJournalAndReportTests.mutant(1).key]), "\(confirmation): \(leaks.map(\.message))")
            }
        }
    }

    /// The suites fail by themselves without mutants, without naming a test, and pass at the next try: a model runner's
    /// failure is taken as it is, so that is named as state left behind, and the failure before the next mutant goes
    /// into the same warning.
    @Test func suitesThatPassByThemselvesAtTheSecondTryNameTheStateLeftBehind() throws {
        try withTemporaryDirectory { directory in
            let project = Project()
            project.controlFailuresNameNoTest = true
            project.suites = [0: "B", 1: "B"]
            project.behaviours = [0: .failsAndLeavesStateForB]
            let executor = try run(project, mutants: 2, in: directory)
            #expect((0..<2).map { executor.results[$0]?.status } == [.killed, .survived])
            // m0 fails and leaves the state; B by itself fails on it (which removes it), then passes. m0 once more;
            // before m1, B fails on the state again, and every test is run without mutants
            #expect(project.log == ["m0", "c:T/B", "c:T/B", "m0", "c:T/B", "c", "m1"])
            let leaks = executor.warnings.filter { $0.kind == "stateLeak" }
            #expect(leaks.count == 1)
            #expect(leaks.first?.message.contains("the tests failed once without mutants (no result)") == true)
            #expect(leaks.first?.message.contains("The tests failed once more without mutants after a run of this mutant (no result)") == true,
                    "\(leaks.map(\.message))")
        }
    }

    // MARK: A run without mutants without a result versus a failed test

    typealias Failure = MutantExecutor.ControlFailure

    /// The four ways a run without mutants that did not pass is read: by the test it names, and by whether a model's
    /// result is taken as it is. Only a named test, or a model's word, shows a failed test.
    static let failures: [(failure: Failure, showsAFailedTest: Bool)] = [
        (Failure(namesAFailedTest: true, takenAsItIs: false), true),   // xcodebuild, a test failed
        (Failure(namesAFailedTest: false, takenAsItIs: false), false), // xcodebuild, no result
        (Failure(namesAFailedTest: true, takenAsItIs: true), true),    // a model, a test failed
        (Failure(namesAFailedTest: false, takenAsItIs: true), true),   // a model, no test named: taken as it is
    ]

    /// A model runner that does not say otherwise keeps the contract of the models: what it says is taken as it is.
    @Test func aModelIsTakenAsItIsUnlessItSaysOtherwise() {
        struct Plain: MutantRunning {
            func execute(_ mutant: Mutant, worker: Int, attempt: Int) throws -> (MutantObservation, log: String) { throw CocoaError(.featureUnsupported) }
            func control(worker: Int, only: [String]?) -> (passed: Bool, failed: [String], log: String, seconds: Double) { (true, [], "", 0) }
        }
        #expect(!Plain().readsLikeXcodebuild)
    }

    @Test func onlyANamedTestOrAModelsWordShowsAFailedTest() {
        for (failure, shows) in Self.failures { #expect(failure.showsAFailedTest == shows, "\(failure)") }
    }

    /// `ensureClean`: which warning a run without mutants that did not pass gets, for each reading of the run, at the
    /// first attempt and at a later one, after a mutant's run or after a RunnerError (`healthCheck`), with and without
    /// runs without mutants applying (`--confirm-kills none`).
    @Test func theWarningOfARunWithoutMutantsDependsOnWhatItShowed() {
        typealias W = MutantExecutor.LeakWarning
        // Per reading (in the order of `failures`): attempt 1 after a mutant's run; after a RunnerError where runs
        // without mutants apply; after a RunnerError where they do not
        let expected: [(afterMutant: W, healthApplies: W, healthNone: W)] = [
            (.stateLeak, .stateLeak, .none),
            (.possibleStateLeak, .possibleStateLeak, .possibleStateLeak),
            (.stateLeak, .stateLeak, .none),
            (.stateLeak, .stateLeak, .none),
        ]
        for ((failure, _), row) in zip(Self.failures, expected) {
            for controlsApply in [true, false] {
                #expect(MutantExecutor.leakWarning(failure, attempt: 1, healthCheck: false, controlsApply: controlsApply) == row.afterMutant, "\(failure) \(controlsApply)")
            }
            #expect(MutantExecutor.leakWarning(failure, attempt: 1, healthCheck: true, controlsApply: true) == row.healthApplies, "\(failure)")
            #expect(MutantExecutor.leakWarning(failure, attempt: 1, healthCheck: true, controlsApply: false) == row.healthNone, "\(failure)")
            // A later attempt follows a run without mutants, not a mutant's run: no warning
            for attempt in [2, 3] {
                for (health, apply) in [(false, false), (false, true), (true, false), (true, true)] {
                    #expect(MutantExecutor.leakWarning(failure, attempt: attempt, healthCheck: health, controlsApply: apply) == .none, "\(failure) \(attempt)")
                }
            }
        }
    }

    /// `standsAlone`: the suites' first failure by themselves names state left behind when it showed a failed test,
    /// and not a second time when a `stateLeak` warning was given since.
    @Test func suitesThatPassLaterNameTheStateOnlyForAFailedTest() {
        for (failure, shows) in Self.failures {
            #expect(MutantExecutor.standsAloneWarns(first: failure, warnedSince: false) == shows, "\(failure)")
            #expect(!MutantExecutor.standsAloneWarns(first: failure, warnedSince: true), "\(failure)")
        }
    }

    /// The warnings of a run: kind and mutant, in order.
    private func leakWarnings(_ executor: MutantExecutor) -> [String] {
        executor.warnings.filter { $0.kind == "stateLeak" || $0.kind == "possibleStateLeak" }
            .map { "\($0.kind) \($0.key.flatMap { key in (0..<4).first { ConfigJournalAndReportTests.mutant($0).key == key } }.map { "m\($0)" } ?? "-")" }
    }

    /// The readings of the runs without mutants that fail in a model project: whether they name a test, and whether
    /// the model is read as `xcodebuild` is.
    static let readings: [(named: Bool, xcodebuild: Bool)] = [(true, true), (false, true), (true, false), (false, false)]

    /// The suites fail by themselves without mutants and pass at the second try (`standsAlone`, before the whole
    /// selection runs); before the next mutant they fail by themselves once more (`ensureClean`). Read as
    /// `xcodebuild` is, a failure without a named test is not evidence: it is said once as a possibility, after
    /// the failing run of mutant 0.
    @Test func suitesThatPassAtTheSecondTryNameStateOnlyForAFailedTest() throws {
        for (named, xcodebuild) in Self.readings {
            try withTemporaryDirectory { directory in
                let project = Project()
                project.controlFailuresNameNoTest = !named
                project.readsLikeXcodebuild = xcodebuild
                project.suites = [0: "B", 1: "B"]
                project.behaviours = [0: .failsAndLeavesStateForB]
                let executor = try run(project, mutants: 2, in: directory)
                #expect((0..<2).map { executor.results[$0]?.status } == [.killed, .survived])
                #expect(project.log == ["m0", "c:T/B", "c:T/B", "m0", "c:T/B", "c", "m1"])
                let evidence = named || !xcodebuild
                #expect(leakWarnings(executor) == [evidence ? "stateLeak m0" : "possibleStateLeak m0"], "named \(named), xcodebuild \(xcodebuild)")
                // Only a run without mutants before a mutant (`ensureClean`) that showed no failed test counts as a run
                // without a result (for the warning hostCrashHandler): the one after mutant 0's second run
                #expect(executor.runsWithoutResult == (evidence ? 0 : 1), "named \(named), xcodebuild \(xcodebuild)")
                if !evidence {
                    // The record of the run is named at the end ("none" only when there is none)
                    #expect(executor.warnings.first { $0.kind == "possibleStateLeak" }?.message.hasSuffix(" Record: log") == true)
                }
                if evidence {
                    #expect(executor.warnings.first { $0.kind == "stateLeak" }?.message.contains("The tests failed once more without mutants after a run of this mutant") == true)
                }
            }
        }
    }

    /// The same where the suites pass by themselves only after the whole selection has passed without mutants
    /// (`standsAlone`, after `ensureClean` of every test). With `failsTheWholeSelection`, that run of every test fails
    /// once too: when that failure gave a `stateLeak` warning, the suites passing later add no second one.
    @Test func suitesThatPassAfterEveryTestNameStateOnlyForAFailedTest() throws {
        for failsTheWholeSelection in [false, true] {
            for (named, xcodebuild) in Self.readings {
                try withTemporaryDirectory { directory in
                    let project = Project()
                    project.onlyARemovesTheLeftover = true
                    project.controlFailuresNameNoTest = !named
                    project.readsLikeXcodebuild = xcodebuild
                    if failsTheWholeSelection { project.controlsThatFail = [3] }
                    project.suites = [0: "B", 1: "B", 2: "B"]
                    project.behaviours = [0: .failsAndLeavesStateForB, 1: .passes, 2: .passes]
                    let executor = try run(project, mutants: 3, in: directory)
                    let label = "named \(named), xcodebuild \(xcodebuild), the whole selection fails \(failsTheWholeSelection)"
                    #expect((0..<3).map { executor.results[$0]?.status } == [.killed, .survived, .survived], "\(label)")
                    #expect(project.log == ["m0", "c:T/B", "c:T/B", "c"] + (failsTheWholeSelection ? ["c"] : []) + ["c:T/B", "m0", "c:T/B", "c", "m1", "m2"], "\(label)")
                    let evidence = named || !xcodebuild
                    #expect(leakWarnings(executor) == [evidence ? "stateLeak m0" : "possibleStateLeak m0"], "\(label): \(executor.warnings.map(\.message))")
                    let leak = executor.warnings.first { $0.kind == "stateLeak" }?.message ?? ""
                    if evidence {
                        // The warning is given before the second run of mutant 0: by the failing run of every test, or
                        // else by the suites passing later. The failure before mutant 1 is added to it
                        let failed = failsTheWholeSelection ? (named ? "A/one()" : "no result") : (named ? "B/two()" : "no result")
                        #expect(leak.contains("the tests failed once without mutants (\(failed))"), "\(label): \(leak)")
                        #expect(leak.contains("The tests failed once more without mutants after a run of this mutant"), "\(label): \(leak)")
                    }
                    #expect(!executor.warnings.contains { $0.kind == "workerDropped" || $0.kind == "dependentTests" }, "\(label)")
                }
            }
        }
    }

    /// After a RunnerError, the run without mutants fails once. Where runs without mutants apply, a failed test there
    /// names the mutant of the RunnerError; with `--confirm-kills none` it does not. Read as `xcodebuild` is, a run
    /// without a named test is said as a possibility either way.
    @Test func aRunWithoutMutantsAfterARunnerErrorNamesStateOnlyForAFailedTest() throws {
        for confirmation in [KillConfirmation.auto, .none] {
            for (named, xcodebuild) in Self.readings {
                try withTemporaryDirectory { directory in
                    let project = Project()
                    project.controlFailuresNameNoTest = !named
                    project.readsLikeXcodebuild = xcodebuild
                    project.suites = [0: "A", 1: "A", 2: "A"]
                    project.behaviours = [0: .fails, 1: .runnerErrorThenControlFails]
                    let executor = try run(project, mutants: 3, confirmation: confirmation, in: directory)
                    let label = "\(confirmation), named \(named), xcodebuild \(xcodebuild)"
                    #expect((0..<3).map { executor.results[$0]?.status } == [.killed, .runnerError, .survived], "\(label)")
                    let expected: [String]
                    if named || !xcodebuild { expected = confirmation == .none ? [] : ["stateLeak m1"] } else { expected = ["possibleStateLeak m1"] }
                    #expect(leakWarnings(executor) == expected, "\(label): \(executor.warnings.map(\.message))")
                }
            }
        }
    }

    /// Files that a passing run left in the work copy stay: they are removed after a run without mutants that did not
    /// pass, and before a RunnerError is run again, not before every run.
    @Test func filesThatAPassingRunLeftAreNotRemovedBeforeTheNextRun() throws {
        try withTemporaryDirectory { directory in
            let copy = directory.appendingPathComponent("copy")
            try FileManager.default.createDirectory(at: copy, withIntermediateDirectories: true)
            let project = Project()
            project.leftoversRoot = copy
            project.suites = [0: "A", 1: "A"]
            project.behaviours = [0: .passesAndLeavesAFile]
            let executor = try run(project, mutants: 2, leftovers: WorkCopyLeftovers.snapshot(copy), in: directory)
            #expect((0..<2).map { executor.results[$0]?.status } == [.survived, .survived])
            #expect(FileManager.default.fileExists(atPath: copy.appendingPathComponent("m0.out").path))
        }
    }

    /// Records the lines of one executor about the work copy's cleanup and about state left behind
    /// (`Inputs.cleanupProgress`). Its own lock: the executor calls it from any worker, with or without its lock held.
    final class CleanupRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var lines: [String] = []
        var sink: MutantExecutor.ProgressSink {
            MutantExecutor.ProgressSink { [self] message in
                let line = message()
                lock.withLock { lines.append(line) }
            }
        }
        var messages: [String] { lock.withLock { lines } }
        /// How many lines start with `prefix`.
        func count(_ prefix: String) -> Int { messages.filter { $0.hasPrefix(prefix) }.count }
    }

    /// Mutant 0 fails, leaves state that fails suite B once without mutants and leaves `left` in the work copy;
    /// mutant 1 passes. The run of mutant 0 is made twice: its first failure is followed by one of B by itself.
    /// With `passingControlsLeave`, each run without mutants that passes writes that file into the work copy.
    private func runLeavingState(_ left: (name: String, removable: Bool)?, passingControlsLeave: String? = nil, recorder: CleanupRecorder,
                                 in directory: URL) throws -> MutantExecutor {
        let copy = directory.appendingPathComponent("copy")
        try FileManager.default.createDirectory(at: copy, withIntermediateDirectories: true)
        let project = Project()
        project.leftoversRoot = copy
        project.passingControlsLeave = passingControlsLeave
        project.suites = [0: "B", 1: "B"]
        project.behaviours = [0: .failsAndLeavesStateForB]
        if let left { project.leavesInTheWorkCopy = [0: left] }
        // A directory made read-only must be writable again before the temporary directory can be removed
        defer { if let left, !left.removable { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: copy.appendingPathComponent(left.name).path) } }
        var leftovers = WorkCopyLeftovers.snapshot(copy)
        // A user who is root removes the read-only directory anyway (as in the Linux container of CI): there the
        // removal of it fails as the permissions make it fail for anyone else
        if let left, !left.removable, getuid() == 0 {
            leftovers.remove = { url in
                if url.lastPathComponent == left.name { throw CocoaError(.fileWriteNoPermission) }
                try FileManager.default.removeItem(at: url)
            }
        }
        let executor = try run(project, mutants: 2, leftovers: leftovers, progress: recorder.sink, in: directory)
        #expect((0..<2).map { executor.results[$0]?.status } == [.killed, .survived])
        #expect(project.log == ["m0", "c:T/B", "c:T/B", "m0", "c:T/B", "c", "m1"])
        return executor
    }

    static let removedLine = "removed what tests left in the work copy since the baseline: "
    static let notRemovedLine = "could not remove what tests left in the work copy: "
    static let stateLine = "state left behind: "
    static let againLine = "state left behind, again:"

    /// What the tests left in the work copy is removed after each run without mutants that did not pass, and each
    /// removal is said, with what was removed. The warnings say it too, the second time in the warning of the first.
    @Test func removedLeftoversAreSaid() throws {
        try withTemporaryDirectory { directory in
            let recorder = CleanupRecorder()
            let executor = try runLeavingState(("m0.out", true), recorder: recorder, in: directory)
            let lines = recorder.messages
            #expect(lines.map { $0.prefix(Self.removedLine.count) == Self.removedLine ? "removed" : $0.hasPrefix(Self.againLine) ? "again" : $0.hasPrefix(Self.stateLine) ? "state" : $0 }
                    == ["removed", "state", "removed", "again"], "\(lines)")
            #expect(lines.filter { $0.hasPrefix(Self.removedLine) } == [Self.removedLine + "m0.out", Self.removedLine + "m0.out"])
            #expect(lines.first { $0.hasPrefix(Self.stateLine) }?.contains("were removed before the next run: m0.out.") == true)
            #expect(lines.first { $0.hasPrefix(Self.againLine) }?.contains("Removed before the next run: m0.out.") == true)
            // The lines say what the warning says
            let leak = executor.warnings.filter { $0.kind == "stateLeak" }
            #expect(leak.count == 1)
            #expect(leak.first.map { $0.message.hasPrefix(String(lines[1].dropFirst(Self.stateLine.count))) && $0.message.hasSuffix(String(lines[3].dropFirst(Self.againLine.count))) } == true)
            #expect(recorder.count(Self.notRemovedLine) == 0)
        }
    }

    /// What cannot be removed is said too, with its path, and the warning says that it is still there and why.
    @Test func leftoversThatCannotBeRemovedAreSaid() throws {
        try withTemporaryDirectory { directory in
            let recorder = CleanupRecorder()
            let executor = try runLeavingState(("m0.d", false), recorder: recorder, in: directory)
            #expect(recorder.messages.filter { $0.hasPrefix(Self.notRemovedLine) } == [Self.notRemovedLine + "m0.d", Self.notRemovedLine + "m0.d"],
                    "\(recorder.messages)")
            #expect(recorder.count(Self.removedLine) == 0)
            #expect(recorder.count(Self.stateLine) == 1 && recorder.count(Self.againLine) == 1)
            let message = executor.warnings.first { $0.kind == "stateLeak" }?.message ?? ""
            #expect(message.contains("Files that appeared in the work copy since the baseline could not be removed: m0.d."), "\(message)")
            #expect(!message.contains("after the last removal"), "\(message)")
        }
    }

    /// A file that a run without mutants wrote after the removal (the run that passed): the warning says that it
    /// appeared after the last removal, not that it could not be removed.
    @Test func whatAppearedAfterTheRemovalIsNotSaidToBeUnremovable() throws {
        try withTemporaryDirectory { directory in
            let recorder = CleanupRecorder()
            let executor = try runLeavingState(nil, passingControlsLeave: "cache.db", recorder: recorder, in: directory)
            let message = executor.warnings.first { $0.kind == "stateLeak" }?.message ?? ""
            #expect(message.contains("Files appeared in the work copy after the last removal and are there: cache.db."), "\(message)")
            #expect(!message.contains("could not be removed"), "\(message)")
            #expect(recorder.count(Self.notRemovedLine) == 0, "\(recorder.messages)")
        }
    }

    /// Nothing in the work copy: no line about a removal, and the warnings name no file.
    @Test func noLineWhenNothingIsLeftInTheWorkCopy() throws {
        try withTemporaryDirectory { directory in
            let recorder = CleanupRecorder()
            let executor = try runLeavingState(nil, recorder: recorder, in: directory)
            #expect(recorder.count(Self.removedLine) == 0 && recorder.count(Self.notRemovedLine) == 0, "\(recorder.messages)")
            #expect(recorder.count(Self.stateLine) == 1 && recorder.count(Self.againLine) == 1)
            #expect(!recorder.messages.contains { $0.contains("work copy since the baseline") })
            #expect(executor.warnings.filter { $0.kind == "stateLeak" }.count == 1)
        }
    }

    /// Two executors that run at the same time each get only their own lines: what each removed or could not remove.
    @Test func executorsRunningAtTheSameTimeGetTheirOwnLines() throws {
        let cases: [(name: String, removable: Bool)] = [("first.out", true), ("second.d", false)]
        let recorders = cases.map { _ in CleanupRecorder() }
        // What went wrong on either thread, as lines of a recorder (which has a lock)
        let failures = CleanupRecorder()
        DispatchQueue.concurrentPerform(iterations: cases.count) { index in
            do {
                try withTemporaryDirectory { directory in _ = try runLeavingState(cases[index], recorder: recorders[index], in: directory) }
            } catch {
                failures.sink.emit { "\(error)" }
            }
        }
        #expect(failures.messages.isEmpty)
        #expect(recorders[0].messages.filter { $0.hasPrefix(Self.removedLine) } == [Self.removedLine + "first.out", Self.removedLine + "first.out"])
        #expect(recorders[1].messages.filter { $0.hasPrefix(Self.notRemovedLine) } == [Self.notRemovedLine + "second.d", Self.notRemovedLine + "second.d"])
        for (index, recorder) in recorders.enumerated() {
            #expect(recorder.messages.count == 4, "\(recorder.messages)")
            #expect(recorder.count(Self.stateLine) == 1 && recorder.count(Self.againLine) == 1)
            #expect(!recorder.messages.contains { $0.contains(cases[1 - index].name) }, "\(recorder.messages)")
        }
    }

    /// What another suite leaves in the process can hide a mutant's effect: the suites that
    /// reach the mutant fail by themselves, and a run of all tests passes. A detection by narrowed tests says so
    /// (`narrowedOnly`), and `--confirm-kills full` runs it against every test, which decides.
    @Test func aDetectionByNarrowedTestsCanBeConfirmedByEveryTest() throws {
        try withTemporaryDirectory { directory in
            let project = Project()
            project.suites = [0: "A", 1: "A", 2: "A"]
            project.behaviours = [0: .failsOnlyWhenNarrowed, 1: .fails, 2: .passes]
            let plain = try run(project, mutants: 3, in: directory)
            #expect((0..<3).map { plain.results[$0]?.status } == [.killed, .killed, .survived])
            #expect((0..<3).map { plain.results[$0]?.narrowedOnly } == [true, true, true])

            let confirming = Project()
            confirming.fullConfirmation = true
            confirming.suites = project.suites
            confirming.behaviours = project.behaviours
            let executor = try run(confirming, mutants: 3, confirmation: .full, in: directory)
            #expect((0..<3).map { executor.results[$0]?.status } == [.survived, .killed, .survived])
            #expect(executor.results[0]?.detail?.contains("the whole selection passed") == true)
            #expect(executor.results[1]?.detail?.contains("confirmed by the whole selection") == true)
            // Neither verdict rests on narrowed tests any more; the survivor of narrowed tests does (no recheck here)
            #expect((0..<3).map { executor.results[$0]?.narrowedOnly } == [nil, nil, true])
            #expect(executor.detectionsRunAgainstAll == 2)
            #expect(executor.detectionsNotConfirmedByAll == 1)
            #expect(confirming.runs == [0: 2, 1: 2, 2: 1])
        }
    }

    /// `--reuse` across the two runs above: the Killed of the plain run rest on narrowed tests, so a later run with
    /// `--confirm-kills full` does not take them over. Its mutants are run, and the results, score and selection
    /// metadata equal those of a run of `full` with nothing stored. A later plain run takes them over as they were.
    @Test func aNarrowedKillStoredForReuseDoesNotBypassFullConfirmation() throws {
        try withTemporaryDirectory { directory in
            let suites = [0: "A", 1: "A", 2: "A"]
            let behaviours: [Int: Project.Behaviour] = [0: .failsOnlyWhenNarrowed, 1: .fails, 2: .passes]
            func project(full: Bool) -> Project {
                let project = Project()
                project.fullConfirmation = full
                project.suites = suites
                project.behaviours = behaviours
                return project
            }
            let mutants = (0..<3).map { ConfigJournalAndReportTests.mutant($0) }
            let declarations = Dictionary(uniqueKeysWithValues: mutants.map { ($0.key, "d\($0.id)") })
            let state = ReuseState.scan(paths: ["App/Cart.swift", "AppTests/A.swift"]) { path in
                Data((path == "App/Cart.swift" ? "struct Cart {}\n" : "import Testing\n@Suite struct A {\n    @Test func one() {}\n    @Test func two() {}\n}\n").utf8)
            }
            let baselineTests: Set<String> = ["A/one()", "A/two()"]
            func results(_ executor: MutantExecutor) -> [MutantResult] { (0..<3).compactMap { executor.results[$0] } }

            let plain = try run(project(full: false), mutants: 3, in: directory)
            let store = Reuse.updated(nil, environment: "env", state: state, results: results(plain), declarations: declarations,
                                      commit: nil, confirmation: .auto)
            #expect(store.entries.keys.sorted() == [mutants[0].key, mutants[1].key])
            #expect(store.entries.values.allSatisfy { $0.narrowedOnly == true && $0.confirmation == .auto })

            // Warm: `full` with the plain run's store; nothing is taken over, every mutant runs
            let decision = Reuse.decide(store: store, environment: "env", state: state, declarations: declarations,
                                        baselineTests: baselineTests, confirmation: .full)
            #expect(decision.refusal == nil)
            #expect(decision.reusable.isEmpty)
            #expect(decision.unconfirmed == [mutants[0].key, mutants[1].key])
            #expect(Reuse.replay(decision, store: store, mutants: mutants).isEmpty)
            let warmProject = project(full: true)
            let warm = try run(warmProject, mutants: 3, confirmation: .full, in: directory)
            #expect(warmProject.runs == [0: 2, 1: 2, 2: 1])
            // Cold: `full` with nothing stored
            let coldFull = try run(project(full: true), mutants: 3, confirmation: .full, in: directory)
            for (a, b) in zip(results(warm), results(coldFull)) {
                #expect(a.status == b.status && a.killedBy == b.killedBy && a.narrowedOnly == b.narrowedOnly
                        && a.selectedTests == b.selectedTests && a.reused == b.reused, "\(a.mutant.id)")
            }
            #expect(results(warm).map(\.status) == [.survived, .killed, .survived])
            #expect(RunReport.score(results(warm), reachedOnly: false) == RunReport.score(results(coldFull), reachedOnly: false))
            #expect(RunReport.score(results(warm), reachedOnly: false) == 1.0 / 3.0)

            // The store after the warm run: mutant 0 has no entry any more, mutant 1 one of `full`
            let after = Reuse.updated(store, environment: "env", state: state, results: results(warm), declarations: declarations,
                                      commit: nil, confirmation: .full)
            #expect(after.entries.keys.sorted() == [mutants[1].key])
            #expect(after.entries[mutants[1].key]?.confirmation == .full)
            #expect(after.entries[mutants[1].key]?.narrowedOnly == nil)
            let again = Reuse.decide(store: after, environment: "env", state: state, declarations: declarations,
                                     baselineTests: baselineTests, confirmation: .full)
            #expect(again.reusable.keys.sorted() == [mutants[1].key])

            // A plain run takes the plain run's Killed over, still marked as detected by narrowed tests alone
            let plainAgain = Reuse.decide(store: store, environment: "env", state: state, declarations: declarations,
                                          baselineTests: baselineTests, confirmation: .auto)
            let replayed = Reuse.replay(plainAgain, store: store, mutants: mutants)
            #expect(replayed.map(\.mutant.id) == [0, 1])
            for result in replayed {
                let original = try #require(plain.results[result.mutant.id])
                #expect(result.status == original.status && result.narrowedOnly == original.narrowedOnly
                        && result.selectedTests == original.selectedTests && result.killedBy == original.killedBy)
            }
        }
    }

    /// The same check when the failure of the narrowed tests was real: the suite passes by itself, so the detection
    /// stands and nothing is run again; the next failure of the same suites needs no check.
    @Test func aSuiteThatStandsAloneIsCheckedOnce() throws {
        try withTemporaryDirectory { directory in
            let project = Project()
            project.suites = [0: "A", 1: "A"]
            project.behaviours = [0: .fails, 1: .fails]
            let executor = try run(project, mutants: 2, in: directory)
            #expect((0..<2).map { executor.results[$0]?.status } == [.killed, .killed])
            #expect(project.log == ["m0", "c:T/A", "m1"])
            #expect(executor.warnings.isEmpty)
        }
    }

    /// A run that is stopped because no test had started in time is repeated once: a host that
    /// was slow to start once is not a Timeout (a detection); a start that the mutant hangs is, the second time.
    @Test func aRunThatWasStoppedBeforeItsFirstTestIsRepeatedOnce() throws {
        try withTemporaryDirectory { directory in
            let project = Project()
            project.behaviours = [0: .startsSlowlyOnce, 1: .neverStarts]
            let executor = try run(project, mutants: 2, in: directory)
            #expect((0..<2).map { executor.results[$0]?.status } == [.survived, .timeout])
            // Each first run is followed by a run without mutants (it did not pass) and one more run of the mutant. The
            // Timeout is run again alone at the end, where it is repeated once too (#656)
            #expect(project.log == ["m0", "c", "m0", "m1", "c", "m1", "c", "m1", "c", "m1"])
            #expect(executor.results[0]?.attempts == 2)
            // The time of a mutant that was stopped twice is that of both runs (the first was left out)
            #expect(abs((executor.results[1]?.durationSeconds ?? 0) - 0.2) < 0.001)
        }
    }

    /// A run that is stopped because one test did not end in the time allowed for a single test is repeated once, as
    /// one stopped before its first test: a test that was slow once on a busy machine is not a Timeout (a detection);
    /// a test that the mutant hangs is, the second time.
    @Test func aRunStoppedInATestIsRepeatedOnce() throws {
        try withTemporaryDirectory { directory in
            let project = Project()
            project.behaviours = [0: .oneTestStopsOnce, 1: .oneTestNeverEnds]
            let executor = try run(project, mutants: 2, in: directory)
            #expect((0..<2).map { executor.results[$0]?.status } == [.survived, .timeout])
            #expect(project.log == ["m0", "c", "m0", "m1", "c", "m1", "c", "m1", "c", "m1"])
            #expect(executor.results[0]?.attempts == 2)
        }
    }

    /// #656: with one worker a Timeout is provisional too. The mutant is run once more, alone, after the other mutants,
    /// and that run decides: a run that was slow only once (a loaded machine) is not a Timeout, which would count as a
    /// detection.
    @Test func aTimeoutWithOneWorkerIsRunAgainAtTheEnd() throws {
        try withTemporaryDirectory { directory in
            let project = Project()
            project.behaviours = [0: .hangsOnce, 1: .passes, 2: .hangs]
            let executor = try run(project, mutants: 3, in: directory)
            #expect((0..<3).map { executor.results[$0]?.status } == [.survived, .survived, .timeout])
            // Each Timeout is followed by a run without mutants; the runs again come after every other mutant's run
            #expect(project.log == ["m0", "c", "m1", "m2", "c", "m0", "m2"])
            #expect(project.runs == [0: 2, 1: 1, 2: 2])
        }
    }

    /// #656: a run that is interrupted before the run again at the end leaves the provisional Timeout without a
    /// verdict (pending), as with several workers; the first run alone does not make it a Timeout.
    @Test func aTimeoutWithOneWorkerIsPendingWhenTheRunStopsFirst() throws {
        try withTemporaryDirectory { directory in
            let project = Project()
            project.behaviours = [0: .hangs, 1: .passes, 2: .passes]
            // (The run of m2 is interrupted too, so it is no result either)
            project.interruptAfter = "m2"
            let executor = try run(project, mutants: 3, in: directory)
            #expect((0..<3).map { executor.results[$0]?.status } == [nil, .survived, nil])
            #expect(Set(executor.pending) == Set([0, 2].map { ConfigJournalAndReportTests.mutant($0).key }))
            #expect(project.log == ["m0", "c", "m1", "m2"])
        }
    }

    /// The run is stopped (an interrupt) while the mutant's suite runs by itself without mutants, after it failed with
    /// the mutant: whether the suite passes by itself is not known, so the failure is not a result, and the mutant is
    /// left as not run.
    @Test func aRunStoppedWhileTheSuitesRunByThemselvesLeavesTheMutantNotRun() throws {
        try withTemporaryDirectory { directory in
            let project = Project()
            project.suites = [0: "A", 1: "A"]
            project.behaviours = [0: .fails, 1: .fails]
            project.interruptDuringControl = 1
            let executor = try run(project, mutants: 2, in: directory)
            #expect((0..<2).map { executor.results[$0]?.status } == [nil, nil])
            #expect(executor.pending.contains(ConfigJournalAndReportTests.mutant(0).key))
            #expect(project.log == ["m0", "c:T/A"])
        }
    }

    /// Rechecks that pass follow each other without a run without mutants between them: one such run serves them all.
    @Test func rechecksThatPassShareOneRunWithoutMutants() throws {
        try withTemporaryDirectory { directory in
            let project = Project()
            project.recheck = true
            project.suites = [0: "A", 1: "B", 2: "A", 3: "A"]
            project.behaviours = [0: .passes, 1: .passes, 2: .fails, 3: .passes]
            let executor = try run(project, mutants: 4, in: directory)
            #expect((0..<4).map { executor.results[$0]?.status } == [.survived, .survived, .killed, .survived])
            #expect(project.log == ["m0", "m1", "m2", "c:T/A", "m3", "c", "m0:all", "m1:all", "m3:all"])
            #expect(executor.recheckedDetected == 0)
        }
    }

    /// --resume: the result of a run against every test is taken over as such (it is not compared with the number of
    /// tests of the narrowed selection), and a mutant whose narrowed tests passed but whose run against every test is
    /// missing is run again. A detection is run again from the start (#491), here its recheck too.
    @Test func resumeTakesOverRechecksAndRepeatsHalfResults() throws {
        try withTemporaryDirectory { directory in
            let project = Project()
            project.recheck = true
            project.suites = [0: "A", 1: "A"]
            project.behaviours = [0: .failsOnlyWhenEveryTestRuns, 1: .passes]
            _ = try run(project, mutants: 2, in: directory)
            let journal = try #require(project.journal)

            let again = Project()
            again.recheck = true
            again.suites = project.suites
            again.behaviours = project.behaviours
            let resumed = try run(again, mutants: 2, resuming: journal, in: directory)
            #expect((0..<2).map { resumed.results[$0]?.status } == [.killed, .survived])
            #expect(again.log == ["m0", "m0:all", "c", "m0:all"])
            #expect(resumed.resumedCount == 1)
            // Mutant 1 was taken over, not run here (the warning hostCrashHandler counts only the mutants run here)
            #expect(resumed.resumedIDs == [1])
            #expect(resumed.results[1]?.selectedTests == nil)
            #expect(resumed.results[1]?.narrowedOnly == nil)

            // A journal written without the recheck holds only the pass of the narrowed tests for both mutants:
            // with the recheck on, both are run again (the fingerprint keeps the tool from mixing the two; this is
            // the second line of defence)
            let plain = Project()
            plain.suites = project.suites
            plain.behaviours = project.behaviours
            _ = try run(plain, mutants: 2, in: directory)
            let half = Project()
            half.recheck = true
            half.suites = project.suites
            half.behaviours = project.behaviours
            let completed = try run(half, mutants: 2, resuming: try #require(plain.journal), in: directory)
            #expect(completed.resumedCount == 0)
            #expect(completed.resumedIDs.isEmpty)
            #expect((0..<2).map { completed.results[$0]?.status } == [.killed, .survived])
        }
    }

    /// What the result of a mutant run alone says about how it ran, which the journal keeps for `--resume`:
    /// `sharedProcess` false only where shared processes were on with sessions, `directLaunch` true only with
    /// `--launch-directly` without sessions and a verdict from a process started by the tool.
    @Test func aRunAloneSaysHowItRan() throws {
        #expect(MutantExecutor.aloneSharedProcess(sharedProcesses: false, directOnly: false) == nil)
        #expect(MutantExecutor.aloneSharedProcess(sharedProcesses: true, directOnly: false) == false)
        #expect(MutantExecutor.aloneSharedProcess(sharedProcesses: true, directOnly: true) == nil)
        #expect(MutantExecutor.aloneSharedProcess(sharedProcesses: false, directOnly: true) == nil)

        func lastRun(direct: Bool?) -> MutantObservation {
            var observation = MutantObservation(key: ConfigJournalAndReportTests.mutant(0).key, id: 0, attempt: 1, exitStatus: 0, timedOut: false,
                                                summary: nil, activated: true, runnerErrorPattern: nil, durationSeconds: 0.1, timeoutSeconds: 60)
            observation.directLaunch = direct
            return observation
        }
        #expect(MutantExecutor.aloneDirectLaunch(directOnly: true, lastRun: lastRun(direct: true)) == true)
        // The run under xcodebuild after a run without a verdict in a process started by the tool
        #expect(MutantExecutor.aloneDirectLaunch(directOnly: true, lastRun: lastRun(direct: false)) == nil)
        #expect(MutantExecutor.aloneDirectLaunch(directOnly: true, lastRun: lastRun(direct: nil)) == nil)
        #expect(MutantExecutor.aloneDirectLaunch(directOnly: true, lastRun: nil) == nil)
        // A first-failure run in a process that a session's launcher started directly, with sessions on
        #expect(MutantExecutor.aloneDirectLaunch(directOnly: false, lastRun: lastRun(direct: true)) == nil)
        #expect(MutantExecutor.aloneDirectLaunch(directOnly: false, lastRun: lastRun(direct: nil)) == nil)

        // Without shared processes, a result and the same result taken over by --resume say neither
        try withTemporaryDirectory { directory in
            let project = Project()
            project.suites = [0: "A", 1: "B"]
            project.behaviours = [0: .fails, 1: .passes]
            let whole = try run(project, mutants: 2, in: directory)
            let same = Project()
            same.suites = project.suites
            same.behaviours = project.behaviours
            let resumed = try run(same, mutants: 2, resuming: try #require(project.journal), in: directory)
            // The Killed is run again (#491), the Survived taken over
            #expect(resumed.resumedCount == 1)
            #expect(same.log == ["m0", "c:T/A"])
            for executor in [whole, resumed] {
                #expect((0..<2).map { executor.results[$0]?.status } == [.killed, .survived])
                #expect((0..<2).map { executor.results[$0]?.sharedProcess } == [nil, nil])
                #expect((0..<2).map { executor.results[$0]?.directLaunch } == [nil, nil])
            }
        }
    }

    /// What `--resume` must give back for a mutant as the run that was not interrupted gave it (the time may differ).
    private func expectSameResults(_ resumed: MutantExecutor, _ whole: MutantExecutor, _ ids: Range<Int>,
                                   sourceLocation: SourceLocation = #_sourceLocation) {
        for id in ids {
            let a = resumed.results[id], b = whole.results[id]
            #expect(a?.status == b?.status, "#\(id)", sourceLocation: sourceLocation)
            #expect(a?.killedBy == b?.killedBy, "#\(id)", sourceLocation: sourceLocation)
            #expect(a?.selectedTests == b?.selectedTests, "#\(id)", sourceLocation: sourceLocation)
            #expect(a?.narrowedOnly == b?.narrowedOnly, "#\(id)", sourceLocation: sourceLocation)
            #expect(a?.stoppedAtFirstFailure == b?.stoppedAtFirstFailure, "#\(id)", sourceLocation: sourceLocation)
            #expect(a?.attempts == b?.attempts, "#\(id)", sourceLocation: sourceLocation)
            #expect(a?.detail == b?.detail, "#\(id)", sourceLocation: sourceLocation)
            #expect(a?.sharedProcess == b?.sharedProcess, "#\(id)", sourceLocation: sourceLocation)
            #expect(a?.directLaunch == b?.directLaunch, "#\(id)", sourceLocation: sourceLocation)
        }
    }

    /// The text and JSON reports of a run's results (the parts that come from the results).
    private func reports(_ executor: MutantExecutor, _ ids: Range<Int>) throws -> (text: String, json: [[String: String]]) {
        var report = RunReport(scope: "all", root: "/r", files: ["F.swift"], skippedFiles: [:], baseline: nil, durations: RunDurations(),
                               results: ids.compactMap { executor.results[$0] }, ignored: [], warnings: [])
        report.durations.executedMutants = ids.count
        let object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(JSONReport(report: report))) as? [String: Any]
        let mutants = (object?["mutants"] as? [[String: Any]] ?? []).map { mutant in
            // The time is not compared: a result taken over keeps it, a run made again has its own
            mutant.filter { $0.key != "durationSeconds" }.mapValues { "\($0)" }
        }
        let text = TextReport.render(report).split(separator: "\n").filter { !$0.contains("s per mutant") && !$0.contains("duration") }.joined(separator: "\n")
        return (text, mutants)
    }

    /// A mutant's result is one line of the journal, with every run it rests on. A recheck that fails only in a test
    /// outside the reach (one that does not always pass) and passes when run again is Survived; `--resume` from the
    /// whole journal gives the same, and from a journal whose last line was cut off (between the two runs, in the
    /// middle, or before the line) the mutant is run again and is not taken for Killed by its first failure. The
    /// result of another mutant that was recorded before stays.
    @Test func resumeRestoresAMutantFromItsWholeRecordOnly() throws {
        try withTemporaryDirectory { directory in
            func project() -> Project {
                let project = Project()
                project.recheck = true
                project.suites = [0: "B", 1: "A"]
                project.behaviours = [0: .passes, 1: .failsOnceWhenEveryTestRuns]
                return project
            }
            let first = project()
            let whole = try run(first, mutants: 2, in: directory)
            #expect((0..<2).map { whole.results[$0]?.status } == [.survived, .survived])
            #expect(whole.results[1]?.attempts == 2)
            let url = try #require(first.journal)
            let lines = try String(contentsOf: url, encoding: .utf8).split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
            // The header, then one line per mutant (no line for a run that was not a result: the narrowed passes)
            #expect(lines.count == 4 && lines[3].isEmpty, "\(lines)")
            let last = lines[2]
            let recorded = try JSONDecoder().decode(JournalLine.self, from: Data(last.utf8)).settled
            #expect(recorded?.key == ConfigJournalAndReportTests.mutant(1).key)
            #expect(recorded?.observations.map { $0.summary?.failedTests } == [1, 0])
            #expect(recorded?.attempts == 2)

            // The whole journal: both results are taken over, as they were
            let again = project()
            let resumed = try run(again, mutants: 2, resuming: url, in: directory)
            #expect(again.log == [])
            #expect(resumed.resumedCount == 2)
            expectSameResults(resumed, whole, 0..<2)
            // The warning about the failure that was not repeated is in the report again
            let unconfirmed = whole.warnings.filter { $0.kind == "unconfirmedKill" }
            #expect(unconfirmed.map(\.key) == [ConfigJournalAndReportTests.mutant(1).key])
            #expect(resumed.warnings.filter { $0.kind == "unconfirmedKill" } == unconfirmed)
            #expect(recorded?.warnings == unconfirmed)
            let (resumedText, resumedJSON) = try reports(resumed, 0..<2)
            let (wholeText, wholeJSON) = try reports(whole, 0..<2)
            #expect(resumedText == wholeText)
            #expect(resumedJSON == wholeJSON)

            // The last line cut: after the first run of the mutant (before the second begins), in the middle of the
            // line, and before the line
            let second = try #require(last.range(of: #"{"activated""#, range: last.range(of: #"{"activated""#)!.upperBound..<last.endIndex))
            let cuts = [String(last[..<second.lowerBound]), String(last.prefix(last.count / 2)), ""]
            for cut in cuts {
                let damaged = directory.appendingPathComponent("damaged-\(UUID().uuidString).jsonl")
                try (lines[0...1].joined(separator: "\n") + "\n" + cut).write(to: damaged, atomically: true, encoding: .utf8)
                let reloaded = Journal(url: damaged)
                #expect(reloaded.load())
                #expect(Set(reloaded.settled.keys) == [ConfigJournalAndReportTests.mutant(0).key])
                let rerun = project()
                let continued = try run(rerun, mutants: 2, resuming: damaged, in: directory)
                // Mutant 0 is taken over; mutant 1 runs again, from its narrowed tests, and is Survived again
                #expect(continued.resumedCount == 1)
                #expect(rerun.log == ["m1", "m1:all", "c", "m1:all"], "\(rerun.log)")
                expectSameResults(continued, whole, 0..<2)
                #expect(continued.warnings.filter { $0.kind == "unconfirmedKill" } == unconfirmed)
            }

            // A journal of the earlier form (one observation per line) holding the first failure alone: no result is
            // taken from it
            let older = directory.appendingPathComponent("older.jsonl")
            let failure = try #require(recorded?.observations.first)
            let encoder = JSONEncoder()
            let line = try String(decoding: encoder.encode(JournalLine(observation: failure)), as: UTF8.self)
            try (lines[0] + "\n" + line + "\n").write(to: older, atomically: true, encoding: .utf8)
            let reloaded = Journal(url: older)
            #expect(reloaded.load())
            #expect(reloaded.hasOlderObservations)
            #expect(reloaded.settled.isEmpty)
            // It is still the record of a run that did not finish (`--resume` finds it, and then refuses it with the reason)
            #expect(reloaded.recordedCount == 1)
            let fresh = project()
            let fromOlder = try run(fresh, mutants: 2, resuming: older, in: directory)
            #expect(fromOlder.resumedCount == 0)
            #expect(fromOlder.results[1]?.status == .survived)
        }
    }

    /// Whole and narrowed runs, a detection confirmed after a run without mutants, a RunnerError that was run again
    /// and a run that was stopped before its first test and repeated: `--resume` gives each result back with the same
    /// fields, and the text and JSON reports agree. The detections are run again (#491) and give the same results.
    @Test func resumeGivesBackTheSameResultsAndReports() throws {
        try withTemporaryDirectory { directory in
            func project() -> Project {
                let project = Project()
                project.suites = [0: "A", 1: "A", 3: "B", 4: "B"]
                project.everySuite = [2]
                project.behaviours = [0: .fails, 1: .passes, 2: .fails, 3: .runnerErrorThenControlFails, 4: .startsSlowlyOnce]
                return project
            }
            let first = project()
            let whole = try run(first, mutants: 5, confirmation: .all, in: directory)
            #expect(whole.results[0]?.narrowedOnly == true)
            #expect(whole.results[2]?.selectedTests == nil)
            #expect(whole.results[3]?.status == .runnerError)
            #expect(whole.results[3]?.attempts == 2)
            #expect(whole.results[4]?.attempts == 2)
            let again = project()
            let resumed = try run(again, mutants: 5, confirmation: .all, resuming: try #require(first.journal), in: directory)
            #expect(again.log == ["m0", "c:T/A", "c", "m2"])
            #expect(resumed.resumedCount == 3)
            expectSameResults(resumed, whole, 0..<5)
            let (resumedText, resumedJSON) = try reports(resumed, 0..<5)
            let (wholeText, wholeJSON) = try reports(whole, 0..<5)
            #expect(resumedText == wholeText)
            #expect(resumedJSON == wholeJSON)
        }
    }

    /// #491: `--resume` runs every detection of the earlier run again from the start (its checks for state left behind
    /// may not have run before the stop), and takes over the Survived. The detection run again may get another verdict.
    /// With `--confirm-kills none` too: the final baseline, which the stopped run did not reach, is its check.
    @Test func resumeRunsEveryDetectionAgain() throws {
        #expect([MutantStatus.killed, .crash, .timeout].allSatisfy { MutantExecutor.runsAgainOnResume($0, beforeChecks: false) })
        // A result of a run stopped in its checks after its last mutant (#474): taken over, with `checkNotRepeated`
        #expect(![MutantStatus.killed, .crash, .timeout].contains { MutantExecutor.runsAgainOnResume($0, beforeChecks: true) })
        #expect(![MutantStatus.survived, .notReached, .compileError].contains { MutantExecutor.runsAgainOnResume($0, beforeChecks: false) })
        try withTemporaryDirectory { directory in
            func project(_ first: Project.Behaviour = .fails, interruptAfter: String? = nil) -> Project {
                let project = Project()
                project.everySuite = [0, 1, 2, 3]
                project.behaviours = [0: first, 1: .passes, 2: .passes, 3: .passes]
                project.interruptAfter = interruptAfter
                return project
            }
            func stopped(confirmation: KillConfirmation = .auto) throws -> URL {
                // (The run of m2 that the stop cut short has no result)
                let earlier = project(interruptAfter: "m2")
                let executor = try run(earlier, mutants: 4, confirmation: confirmation, in: directory)
                #expect(executor.results[0]?.status == .killed && executor.results[1]?.status == .survived && executor.results[2] == nil)
                return try #require(earlier.journal)
            }
            // The same verdict: the Killed is run again (with its check), the Survived is taken over
            let same = project()
            let resumed = try run(same, mutants: 4, resuming: try stopped(), in: directory)
            // (After the mutants without a result; its check comes with the settling of the destinations)
            #expect(same.log == ["m2", "m3", "m0"])
            #expect(resumed.resumedCount == 1)
            #expect((0..<4).map { resumed.results[$0]?.status } == [.killed, .survived, .survived, .survived])
            // Another verdict: what killed the mutant was state left behind, or a flaky test; the resumed run says so
            let other = project(.passes)
            let changed = try run(other, mutants: 4, resuming: try stopped(), in: directory)
            #expect(other.log == ["m2", "m3", "m0"])
            #expect((0..<4).map { changed.results[$0]?.status } == [.survived, .survived, .survived, .survived])
            #expect(changed.results[0]?.killedBy.isEmpty == true)
            // Stopped again before the detection's run (it comes after the mutants without a result): it is pending
            let again = project(interruptAfter: "m3")
            let cut = try run(again, mutants: 4, resuming: try stopped(), in: directory)
            #expect(again.log == ["m2", "m3"])
            #expect(cut.results[0] == nil && cut.results[1]?.status == .survived)
            #expect(cut.pending.contains(ConfigJournalAndReportTests.mutant(0).key))

            // --confirm-kills none: run again too, and here it survives
            let plain = project(.passes)
            let continued = try run(plain, mutants: 4, confirmation: .none, resuming: try stopped(confirmation: .none), in: directory)
            #expect(plain.log == ["m2", "m3", "m0"])
            #expect(continued.resumedCount == 1)
            #expect(continued.results[0]?.status == .survived)
        }
    }

    /// #491: a survivor that waits for its run against every test (the recheck of #373) has no result in the journal:
    /// when the run stops, it is pending, and `--resume` runs it from the start (its narrowed run, then the recheck).
    /// A detection whose verdict waits for a run without mutants (the suites by themselves) is pending the same way.
    @Test func resultsThatWaitForARunAreNotWrittenBeforeIt() throws {
        try withTemporaryDirectory { directory in
            let waiting = Project()
            waiting.recheck = true
            waiting.suites = [0: "A", 1: "A"]
            waiting.behaviours = [0: .failsOnlyWhenEveryTestRuns, 1: .passes]
            waiting.interruptAfter = "m1"
            let first = try run(waiting, mutants: 2, in: directory)
            #expect(waiting.log == ["m0", "m1"])
            #expect(first.results[0] == nil && first.results[1] == nil)
            #expect(Set(first.pending) == Set((0..<2).map { ConfigJournalAndReportTests.mutant($0).key }))
            let journal = try #require(waiting.journal)
            let written = Journal(url: journal)
            #expect(written.load())
            #expect(written.settled.isEmpty)
            let again = Project()
            again.recheck = true
            again.suites = waiting.suites
            again.behaviours = waiting.behaviours
            let resumed = try run(again, mutants: 2, resuming: journal, in: directory)
            #expect(resumed.resumedCount == 0)
            // (The failure of the recheck is outside the reach of m0, so it is repeated after a run without mutants)
            #expect(again.log == ["m0", "m1", "m0:all", "c", "m0:all", "c", "m1:all"])
            #expect((0..<2).map { resumed.results[$0]?.status } == [.killed, .survived])

            // A failure of narrowed tests waits for them to pass by themselves without the mutant
            let deciding = Project()
            deciding.suites = [0: "A", 1: "A"]
            deciding.behaviours = [0: .fails, 1: .passes]
            deciding.interruptAfter = "m0"
            let stopped = try run(deciding, mutants: 2, in: directory)
            #expect(stopped.results[0] == nil)
            #expect(stopped.pending.contains(ConfigJournalAndReportTests.mutant(0).key))
            let reread = Journal(url: try #require(deciding.journal))
            #expect(reread.load())
            #expect(reread.settled.isEmpty)
        }
    }

    /// The fields of a result that `Judgement` does not give are taken from the record: a Killed from a run of all
    /// selected tests that stopped at its first failing test keeps `stoppedAtFirstFailure` (the report counts such
    /// results), and a pass in a shared process stays one. A record whose verdict the observations do not give, and
    /// a pass in a shared process without --trust-shared-survivors, are not taken over. (The journal of a run stopped in
    /// its checks after its last mutant, whose Killed are taken over: #474, #491)
    @Test func resumeKeepsWhatTheRecordSaysBesideTheVerdict() throws {
        try withTemporaryDirectory { directory in
            let evidence = BaselineEvidence(testCount: 4, passedTests: 4, skippedTests: 0)
            func observation(_ id: Int, failed: String?) -> MutantObservation {
                let summary = TestSummary(result: failed == nil ? "Passed" : "Failed", totalTestCount: failed == nil ? 4 : 2, passedTests: failed == nil ? 4 : 1,
                                          failedTests: failed == nil ? 0 : 1, skippedTests: 0, expectedFailures: 0,
                                          failures: failed.map { [.init(test: $0, message: "failed")] } ?? [])
                var observation = MutantObservation(key: ConfigJournalAndReportTests.mutant(id).key, id: id, attempt: 1, exitStatus: failed == nil ? 0 : 65,
                                                    timedOut: false, summary: summary, activated: true, runnerErrorPattern: nil, durationSeconds: 0.1,
                                                    timeoutSeconds: 60)
                observation.expectedTests = 4
                observation.wholeSelection = true
                return observation
            }
            var stopped = observation(0, failed: "A/one()")
            stopped.stoppedAtFirstFailure = true
            stopped.sharedProcess = false
            var passed = observation(1, failed: nil)
            passed.sharedProcess = true
            let url = directory.appendingPathComponent("made.jsonl")
            func write(_ records: [SettledMutant]) throws {
                let journal = Journal(url: url)
                try journal.start(fingerprint: "test")
                for record in records { try journal.record(record) }
                try journal.record(checksStarted: [0])
                journal.close()
            }
            let records = [
                SettledMutant(key: stopped.key, id: 0, observations: [stopped], evidence: evidence, status: .killed, killedBy: ["A/one()"],
                              detail: nil, durationSeconds: 0.1, attempts: 1, selectedTests: nil, sharedProcess: false, stoppedAtFirstFailure: true),
                SettledMutant(key: passed.key, id: 1, observations: [passed], evidence: evidence, status: .survived, killedBy: [],
                              detail: "passed in a shared process; not run again alone (--trust-shared-survivors)", durationSeconds: 0.1, attempts: 1,
                              selectedTests: nil, sharedProcess: true),
                // Recorded as Killed, but its observation passed
                SettledMutant(key: ConfigJournalAndReportTests.mutant(2).key, id: 2, observations: [observation(2, failed: nil)], evidence: evidence,
                              status: .killed, killedBy: ["A/one()"], detail: nil, durationSeconds: 0.1, attempts: 1, selectedTests: nil),
            ]
            try write(records)
            let trusting = Project()
            let resumed = try run(trusting, mutants: 3, resuming: url, trustSharedSurvivors: true, in: directory)
            #expect(resumed.resumedCount == 2)
            #expect(trusting.log == ["m2"])
            #expect(resumed.results[0]?.status == .killed)
            #expect(resumed.results[0]?.stoppedAtFirstFailure == true)
            #expect(resumed.results[0]?.sharedProcess == false)
            #expect(resumed.results[1]?.status == .survived)
            #expect(resumed.results[1]?.sharedProcess == true)
            #expect(resumed.results[1]?.detail == records[1].detail)
            #expect(resumed.results[2]?.status == .survived)
            let text = try reports(resumed, 0..<3).text
            #expect(text.contains("stopped at the first failing test: 1 Killed"), "\(text)")

            try write(records)
            let plain = Project()
            let untrusted = try run(plain, mutants: 3, resuming: url, in: directory)
            #expect(untrusted.resumedCount == 1)
            #expect(plain.log == ["m1", "m2"])
        }
    }

    /// The estimate of the time left counts the runs against every test: those that wait, and the share of the
    /// mutants without a verdict that will survive their narrowed tests if things go on as they have.
    @Test func theEstimateCountsTheRechecks() {
        var time = RemainingTime()
        time.recheckPrior = 30
        time.alone.add(20, count: 10)
        // Nothing has survived its narrowed tests yet: no recheck is expected
        time.firstVerdicts = 10
        #expect(time.estimate(waitingShared: 0, waitingConfirm: 0, waitingAlone: 10, workers: 1).seconds == 20)
        // Four of ten did: of the ten that are left, four more will; six wait already
        time.firstVerdicts = 6
        time.rechecksBegun = 4
        let guessed = time.estimate(waitingShared: 0, waitingConfirm: 0, waitingAlone: 10, waitingRecheck: 6, workers: 1)
        #expect(guessed.seconds == 20 + 10 * 30)
        #expect(!guessed.reliable)
        time.recheck.add(120, count: 3)
        let measured = time.estimate(waitingShared: 0, waitingConfirm: 0, waitingAlone: 10, waitingRecheck: 6, workers: 1)
        #expect(measured.seconds == 20 + 10 * 40)
        #expect(measured.reliable)
    }

    /// After a run that did not pass, only the next mutant's tests are run without mutants, and tests that have
    /// passed since are not run again.
    @Test func theRunWithoutMutantsCoversTheNextMutantsTestsOnly() throws {
        try withTemporaryDirectory { directory in
            let project = Project()
            project.suites = [0: "A", 1: "A", 2: "A", 3: "B", 4: "B"]
            project.behaviours = [0: .fails, 1: .passes, 2: .passes, 3: .passes, 4: .fails]
            let executor = try run(project, mutants: 5, in: directory)
            #expect((0..<5).map { executor.results[$0]?.status } == [.killed, .survived, .survived, .survived, .killed])
            // A once after m0; nothing before m2 (A has passed since); B before the first mutant that runs B
            #expect(project.log == ["m0", "c:T/A", "m1", "m2", "c:T/B", "m3", "m4"])
            #expect(executor.controlRuns == 2)
            #expect(executor.results[1]?.selectedTests == ["T/A"])
            // After the last mutant the whole selection is run once without mutants, in place of the final baseline
            #expect(executor.settleDestinations() == [0])
            #expect(project.log.last == "c")
        }
    }

    /// The property that the run of the whole selection gave, kept test by test: state that the run of mutant 0 left
    /// fails a test of *another* suite. The run without mutants before mutant 1 does not meet it (it runs suite A).
    /// Mutant 2 runs suite B: suite B has not passed without mutants since mutant 0, so it is run first, fails on
    /// the state, and passes when run again. Mutant 2 is not reported as Killed by what mutant 0 left.
    @Test func stateThatFailsATestOutsideTheNextMutantsTestsIsStillNotADetection() throws {
        try withTemporaryDirectory { directory in
            let project = Project()
            project.suites = [0: "A", 1: "A", 2: "B"]
            project.behaviours = [0: .failsAndLeavesStateForB, 1: .passes, 2: .passes]
            let executor = try run(project, mutants: 3, in: directory)
            #expect((0..<3).map { executor.results[$0]?.status } == [.killed, .survived, .survived])
            #expect(project.log == ["m0", "c:T/A", "m1", "c:T/B", "c:T/B", "m2"])
            let leaks = executor.warnings.filter { $0.kind == "stateLeak" }
            #expect(leaks.count == 1)
            // The mutant of the last run that did not pass is named
            #expect(leaks.first?.key == ConfigJournalAndReportTests.mutant(0).key)
            #expect(leaks.first?.message.contains("B/two()") == true)
        }
    }

    /// The same project with --confirm-kills none: the state is counted as a detection of mutant 2 (what the option means).
    @Test func withoutConfirmationTheStateIsCounted() throws {
        try withTemporaryDirectory { directory in
            let project = Project()
            project.suites = [0: "A", 1: "A", 2: "B"]
            project.behaviours = [0: .failsAndLeavesStateForB, 1: .passes, 2: .passes]
            let executor = try run(project, mutants: 3, confirmation: .none, in: directory)
            #expect((0..<3).map { executor.results[$0]?.status } == [.killed, .survived, .killed])
            #expect(project.log == ["m0", "m1", "m2"])
        }
    }

    /// A mutant that is not narrowed runs every test, so every test must have passed without mutants before it; a
    /// failing run without mutants puts all tests in doubt again.
    @Test func aMutantThatRunsEveryTestNeedsTheWholeSelection() throws {
        try withTemporaryDirectory { directory in
            let project = Project()
            project.suites = [0: "A", 2: "A"]
            project.behaviours = [0: .failsAndLeavesStateForB, 1: .passes, 2: .passes]
            let executor = try run(project, mutants: 3, in: directory)
            #expect((0..<3).map { executor.results[$0]?.status } == [.killed, .survived, .survived])
            // Before m1 the whole selection: it fails on the state once, then passes. A after that needs no run
            // (First, A by itself: m0's failure of narrowed tests counts only if they pass alone.)
            #expect(project.log == ["m0", "c:T/A", "c", "c", "m1", "m2"])
            #expect(executor.results[1]?.selectedTests == nil)
        }
    }

    /// --confirm-kills all: a failing run is repeated unless it came directly after a passing run of its own tests
    /// without mutants; a run of another suite in between does not count.
    @Test func confirmAllLooksAtTheMutantsOwnTests() throws {
        try withTemporaryDirectory { directory in
            let project = Project()
            project.suites = [0: "A", 1: "B", 2: "B"]
            project.behaviours = [0: .fails, 1: .fails, 2: .fails]
            let executor = try run(project, mutants: 3, confirmation: .all, in: directory)
            #expect((0..<3).map { executor.results[$0]?.status } == [.killed, .killed, .killed])
            // m0 comes directly after the baseline. m1 comes directly after a run of B without mutants (with it, the
            // suite of the test that m0 failed), and so does m2: neither is repeated
            // (After m0 failed, its suite A is run by itself once: a failure of narrowed tests counts only if they pass alone.)
            #expect(project.log == ["m0", "c:T/A", "c:T/B", "m1", "c:T/B", "m2"])
            #expect(executor.confirmationRuns == 0)
        }
    }

    @Test func failedTestsAreMappedToTheirSuites() {
        let selector = ReachSelector(reach: TestReach(), suites: Project.infos + [TestSuiteInfo(bundle: "U", name: "Shown name", identifier: "C", testCount: 1, seconds: 0.5)],
                                     totalTestCount: 5)
        #expect(selector.suiteIdentifiers(ofFailedTests: ["A/one()", "B/two()", "A/two()"]) == ["T/A", "T/B"])
        #expect(selector.suiteIdentifiers(ofFailedTests: ["Shown name/x()", "C/y()", "Unknown/z()", ""]) == ["U/C"])
        #expect(selector.suiteSeconds == ["T/A": 1, "T/B": 2, "U/C": 0.5])
        // One test without a time: no timeout is narrowed
        let partial = ReachSelector(reach: TestReach(), suites: [TestSuiteInfo(bundle: "T", name: "A", identifier: "A", testCount: 2, seconds: nil)], totalTestCount: 2)
        #expect(partial.suiteSeconds == nil)
    }

    // MARK: Timeouts

    @Test func theTimeoutOfNarrowedTestsComesFromTheirOwnTime() {
        // A baseline of 90 s, 80 s of which are tests; the suite of a mutant took 0.5 s
        let policy = TimeoutPolicy.make(baselineSeconds: 90, suiteSeconds: ["T/A": 0.5, "T/B": 79.5], factor: 3, constant: 30)
        #expect(policy.full == 300)
        #expect(policy.overheadSeconds == 10)
        // (10 s outside the tests + 0.5 s) × 3 + 30 s
        #expect(policy.timeout(for: ["T/A"]) == 61.5)
        #expect(policy.timeout(for: nil) == 300)
        // Never more than a run of everything
        #expect(policy.timeout(for: ["T/A", "T/B"]) == 300)
        // A suite that is not known: the whole timeout
        #expect(policy.timeout(for: ["T/Z"]) == 300)
        #expect(policy.sessionLimit(for: ["T/A"]) == 11.5)
        #expect(policy.sessionLimit(for: nil) == nil)
        // Without times of the tests nothing is narrowed
        let plain = TimeoutPolicy.make(baselineSeconds: 90, suiteSeconds: nil, factor: 3, constant: 30)
        #expect(plain.timeout(for: ["T/A"]) == 300)
        #expect(plain.sessionLimit(for: ["T/A"]) == nil)
    }

    @Test func durationsOfTheResultBundleAreRead() {
        #expect(TestSuiteInfo.seconds("0,0012s") == 0.0012)
        #expect(TestSuiteInfo.seconds("1.5s") == 1.5)
        #expect(TestSuiteInfo.seconds("2m 3s") == 123)
        #expect(TestSuiteInfo.seconds("1h 2m 3s") == 3723)
        #expect(TestSuiteInfo.seconds("soon") == nil)
        #expect(TestSuiteInfo.seconds("") == nil)
        let json: [String: Any] = ["testNodes": [["nodeType": "Unit test bundle", "name": "T", "children": [
            ["nodeType": "Test Suite", "name": "A", "children": [
                ["nodeType": "Test Case", "nodeIdentifier": "A/one()", "duration": "0,5s", "durationInSeconds": 0.5],
                ["nodeType": "Test Case", "nodeIdentifier": "A/two()", "duration": "1,5s"],
            ]],
            ["nodeType": "Test Suite", "name": "B", "children": [["nodeType": "Test Case", "nodeIdentifier": "B/one()"]]],
        ]]]]
        let suites = TestSuiteInfo.parse(json)
        #expect(suites.map(\.seconds) == [2.0, nil])
    }

    // MARK: Shared processes: what a later process takes from the first

    @Test func classesOfTheFirstProcessDecideWithoutARun() {
        var classes = SharedProcess.Classes.parse("launch 6 7\nuneven 30\neven 0 1 2\n")
        #expect(classes.launch == [6, 7])
        #expect(classes.skipReason(6) == "launch")
        #expect(classes.skipReason(30) == "uneven")
        #expect(classes.skipReason(1) == nil)
        #expect(classes.skipReason(99) == "unreached")
        // Another process disagrees about 2: it is no longer treated as evaluated equally often
        classes.merge(SharedProcess.Classes.parse("launch\nuneven 2\neven 0 1 3\n"))
        #expect(classes.skipReason(2) == "uneven")
        #expect(classes.even == [0, 1, 3])
        #expect(SharedProcess.Classes.parse("") == SharedProcess.Classes())
    }

    @Test func eventsOfAProcessWithoutTheTwoRuns() {
        let events = SharedProcessTests.events("""
        HELLO 77 1
        READY
        SKIP 6 launch
        PRE 3 ok 2 0.4
        BEGIN 3 1
        END 3 fail 1 2 0.1\tA/one()
        CHECK 3 ok 2 0.1
        DIRECT 3
        SETTLED 3
        BEGIN 4 1
        END 4 pass 1 2 0.1
        SETTLED 4
        BEGIN 5 0
        """)
        #expect(events.ready)
        #expect(!events.controlsPassed)
        #expect(events.gatePassed)
        #expect(events.pre == [3: "ok"])
        #expect(events.cleanAtBegin == [3, 4])
        #expect(events.begun == [3, 4, 5])
        #expect(SharedProcess.verdict(for: 3, events: events, ending: .exited) == .killed(failed: ["A/one()"], tests: 2, seconds: 0.1))
        #expect(SharedProcess.verdict(for: 4, events: events, ending: .exited) == .survived(tests: 2, seconds: 0.1))
        // The older form of BEGIN (no flag) is read as "not directly after a run without mutants"
        #expect(SharedProcessTests.events("HELLO 1 0\nBEGIN 9\n").cleanAtBegin.isEmpty)
        // The two runs: CLASSES after the second
        let gate = SharedProcessTests.events("HELLO 1 0\nCONTROL 1 ok 4 1.0\nCONTROL 2 ok 4 1.1\nCLASSES\n")
        #expect(gate.classesWritten)
        #expect(gate.gatePassed)
    }

    // MARK: A run that does not end

    @Test func aHangDirectlyAfterAPassingRunWithoutMutantsIsATimeout() {
        func isAlone(_ verdict: SharedProcess.Verdict) -> Bool { if case .alone = verdict { true } else { false } }
        let direct = SharedProcessTests.events("HELLO 1 0\nCONTROL 1 ok 4 1.0\nCONTROL 2 ok 4 1.1\nCLASSES\nBEGIN 3 1\n")
        let hang = SharedProcess.Hang(id: 3, activations: 2, seconds: 13.4, limit: 13.3)
        #expect(SharedProcess.verdict(for: 3, events: direct, ending: .timedOut, hang: hang) == .timedOut(seconds: 13.4, limit: 13.3))
        #expect(!SharedProcess.hangNeedsCleanRun(3, events: direct, ending: .timedOut, hang: hang))
        // Not while the process is still running, and not when it died
        #expect(isAlone(SharedProcess.verdict(for: 3, events: direct, ending: .exited, hang: hang)))
        // The switch was never evaluated in the run that did not end: nothing says that the mutant caused it
        #expect(isAlone(SharedProcess.verdict(for: 3, events: direct, ending: .timedOut, hang: SharedProcess.Hang(id: 3, activations: 0, seconds: 13.4, limit: 13.3))))
        // The shared region names another mutant, or none was read
        #expect(isAlone(SharedProcess.verdict(for: 3, events: direct, ending: .timedOut, hang: SharedProcess.Hang(id: 4, activations: 2, seconds: 13.4, limit: 13.3))))
        #expect(isAlone(SharedProcess.verdict(for: 3, events: direct, ending: .timedOut, hang: nil)))

        // Another mutant's passing run came in between: no verdict here; the mutant is put first in the next process
        let later = SharedProcessTests.events("HELLO 1 0\nCONTROL 1 ok 4 1.0\nCONTROL 2 ok 4 1.1\nBEGIN 2 1\nEND 2 pass 1 4 1.0\nSETTLED 2\nBEGIN 3 0\n")
        #expect(isAlone(SharedProcess.verdict(for: 3, events: later, ending: .timedOut, hang: hang)))
        #expect(SharedProcess.hangNeedsCleanRun(3, events: later, ending: .timedOut, hang: hang))
        #expect(!SharedProcess.hangNeedsCleanRun(2, events: later, ending: .timedOut, hang: hang))

        // The run with the mutant ended; what does not end is the run without it afterwards: not the mutant's hang
        let inCheck = SharedProcessTests.events("HELLO 1 0\nCONTROL 1 ok 4 1.0\nCONTROL 2 ok 4 1.1\nBEGIN 3 1\nEND 3 fail 1 4 1.0\tA/one()\n")
        #expect(isAlone(SharedProcess.verdict(for: 3, events: inCheck, ending: .timedOut, hang: hang)))
        #expect(!SharedProcess.hangNeedsCleanRun(3, events: inCheck, ending: .timedOut, hang: hang))
    }

    @Test func aTimeoutFromASharedProcessIsJudgedAndFinal() {
        var observation = MutantObservation(key: "k", id: 3, attempt: 1, exitStatus: -1, timedOut: true, summary: nil, activated: true,
                                            runnerErrorPattern: nil, durationSeconds: 13.4, timeoutSeconds: 13.3)
        observation.sharedProcess = true
        let judged = Judgement.classify(observation, baseline: BaselineEvidence(testCount: 2, passedTests: 2, skippedTests: 0))
        #expect(judged.status == .timeout)
        #expect(judged.detail == "exceeded 13s")
        // Taken over by --resume as it is
        #expect(MutantExecutor.isFinal(observation, status: judged.status, trustSharedSurvivors: false))
    }

    @Test func howAProcessEndedIsSaid() {
        #expect(SharedProcess.exitDescription(nil) == "the process was still running")
        #expect(SharedProcess.exitDescription(3) == "exit status 3")
        #expect(SharedProcess.exitDescription(137) == "the process was ended by signal 9")
        // `simctl launch` ends with 0 whatever the app did
        #expect(SharedProcess.exitDescription(0, viaSimctl: true) == "the app ended; simctl does not say how")
        #expect(SharedProcess.exitDescription(2, viaSimctl: true) == "simctl launch exit status 2")
    }

    // MARK: What a failed start leaves behind

    @Test func theLaunchRecordShowsValuesOnlyOfKnownVariables() {
        let unit = SharedProcess.Target(blueprintName: "AppTests", moduleName: "AppTests", bundlePath: "/p/App.app/PlugIns/AppTests.xctest", only: [], skip: [],
                                        configurationName: "ja", hostPath: "/p/App.app", hostBundleIdentifier: "dev.example.App", isAppHosted: true)
        let text = SharedProcess.launchDescription(
            arguments: ["/usr/bin/xcrun", "simctl", "launch", "--console", "UDID", "dev.example.App"],
            environment: ["SIMCTL_CHILD_API_TOKEN": "secret", "SIMCTL_CHILD_XCMUTATE_SESSION": "/w/shared-process/1",
                          "SIMCTL_CHILD_DYLD_INSERT_LIBRARIES": "/w/libDriver.dylib", "SIMCTL_CHILD_XCTestBundlePath": "/p/x.xctest"],
            unit: unit)
        #expect(text.contains("unit: ja / AppTests"))
        #expect(text.contains("  simctl\n"))
        #expect(text.contains("  SIMCTL_CHILD_API_TOKEN\n"))
        #expect(!text.contains("secret"))
        #expect(text.contains("SIMCTL_CHILD_XCMUTATE_SESSION=/w/shared-process/1"))
        #expect(text.contains("SIMCTL_CHILD_DYLD_INSERT_LIBRARIES=/w/libDriver.dylib"))
        #expect(text.contains("SIMCTL_CHILD_XCTestBundlePath=/p/x.xctest"))
    }

    @Test func evidenceOfAFailedStartIsCopiedToTheLogs() throws {
        try withTemporaryDirectory { directory in
            let session = directory.appendingPathComponent("shared-process/1")
            let logs = directory.appendingPathComponent("logs")
            try FileManager.default.createDirectory(at: session, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
            try "first line\n\n  the app says why  \nlast line\n".write(to: session.appendingPathComponent("host.log"), atomically: true, encoding: .utf8)
            try "command".write(to: session.appendingPathComponent("launch.txt"), atomically: true, encoding: .utf8)
            try "HELLO 1 0\n".write(to: session.appendingPathComponent("events.log"), atomically: true, encoding: .utf8)
            let kept = SharedProcess.keepEvidence(sessionDirectory: session, logs: logs, name: "direct-launch-1", interruptedBy: nil)
            // The session directory is used again by the next process; the copies are not
            try FileManager.default.removeItem(at: session)
            #expect(kept.directory.path == logs.appendingPathComponent("direct-launch-1").path)
            for file in ["host.log", "launch.txt", "events.log"] {
                #expect(FileManager.default.fileExists(atPath: kept.directory.appendingPathComponent(file).path))
            }
            #expect(kept.note.contains(kept.directory.path))
            #expect(kept.note.contains("The last lines the host wrote: first line | the app says why | last line."))
            #expect(kept.note.contains("the first lines of \(kept.directory.appendingPathComponent("host.log").path)"))
            // A host that wrote nothing
            let empty = directory.appendingPathComponent("shared-process/2")
            try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
            #expect(SharedProcess.keepEvidence(sessionDirectory: empty, logs: logs, name: "direct-launch-2", interruptedBy: nil).note.contains("The host wrote nothing."))
        }
    }

    /// A test target without a host app: the tool starts the `xctest` agent with its driver bundle, and when the agent
    /// cannot load the bundle it writes the reason first and then its whole environment. The warning showed the last
    /// three lines, a part of that environment ("I really don't know what this means"). The output is what the agent of
    /// Xcode 27.2 wrote on an iOS 27.2 simulator for a bundle that is not there.
    @Test func theWarningQuotesWhyTheAgentStoppedAndNotItsEnvironment() throws {
        let output = """
        Usage: xctest [-XCTest <TestClassOne/testMethodA>(,...)] <path to test bundle>

        Failure: No test bundle found at path `/w/shared-process/driver-1/XCMutateSharedProcess.xctest`.

        Displaying process arguments and environment for debugging purposes:
        Arguments: (
            "/Applications/Xcode.app/Contents/Developer/Platforms/iPhoneSimulator.platform/Developer/Library/Xcode/Agents/xctest",
            "-XCTest",
            "XCMutateSharedProcess/testRunMutants",
            "/w/shared-process/driver-1/XCMutateSharedProcess.xctest"
        )
        Environment: {
            HOME = "/Users/USER/Library/Developer/CoreSimulator/Devices/AAAAAAAA-0000-0000-0000-000000000001/data";
            "__XPC_DYLD_FRAMEWORK_PATH" = "/w/DerivedData/Build/Products/Debug-iphonesimulator";
            "__XPC_DYLD_LIBRARY_PATH" = "/w/DerivedData/Build/Products/Debug-iphonesimulator";
        }
        """
        let reason = SharedProcess.hostReason(inOutput: output)
        #expect(reason.chosen)
        #expect(reason.lines == ["Failure: No test bundle found at path `/w/shared-process/driver-1/XCMutateSharedProcess.xctest`.",
                                 "Usage: xctest [-XCTest <TestClassOne/testMethodA>(,...)] <path to test bundle>"])
        // The dynamic loader
        let dyld = "dyld[4711]: Library not loaded: @rpath/Kit.framework/Kit\n  Referenced from: <UUID> /w/Tests.xctest/Tests\n  Reason: tried: '/w/Kit.framework/Kit' (no such file)\n"
        #expect(SharedProcess.hostReason(inOutput: dyld).lines == ["dyld[4711]: Library not loaded: @rpath/Kit.framework/Kit", "Reason: tried: '/w/Kit.framework/Kit' (no such file)"])
        // Nothing known: the last lines, said as such
        #expect(SharedProcess.hostReason(inOutput: "a\nb\nc\nd\n") == (["b", "c", "d"], false))

        try withTemporaryDirectory { directory in
            let session = directory.appendingPathComponent("shared-process/1")
            let logs = directory.appendingPathComponent("logs")
            try FileManager.default.createDirectory(at: session, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
            try output.write(to: session.appendingPathComponent("host.log"), atomically: true, encoding: .utf8)
            try "command".write(to: session.appendingPathComponent("launch.txt"), atomically: true, encoding: .utf8)
            let note = SharedProcess.keepEvidence(sessionDirectory: session, logs: logs, name: "direct-launch-1", interruptedBy: nil).note
            #expect(note.hasPrefix("What the host said: Failure: No test bundle found at path"))
            #expect(!note.contains("__XPC_DYLD"))
        }
    }

    // MARK: The time that is left

    @Test func theEstimateCountsWhatIsLeftByTheRunItNeeds() {
        var time = RemainingTime()
        // Nothing seen yet: a lower bound of nothing
        #expect(time.estimate(waitingShared: 100, waitingConfirm: 0, waitingAlone: 0, workers: 1) == RemainingTime.Estimate(seconds: 0, reliable: false))

        // 100 mutants went through shared processes in 50 s; 20 of them need a new process, 5 a run under xcodebuild
        time.shared.add(50, count: 100)
        time.throughShared = 100
        time.sharedThenConfirm = 20
        time.sharedThenAlone = 5
        // The cheap ones are done; what waits are 20 new processes and 5 runs under xcodebuild, none seen yet
        let early = time.estimate(waitingShared: 0, waitingConfirm: 20, waitingAlone: 5, workers: 1)
        #expect(early.seconds == 0)
        #expect(!early.reliable)
        #expect(RemainingTime.format(early, formatDuration: RunSession.formatDuration) == "roughly 0s left")
        // With what the baseline says about a launch (8 s) and a run of everything (40 s), the guess is not zero
        time.confirmPrior = 8
        time.alonePrior = 40
        let guessed = time.estimate(waitingShared: 0, waitingConfirm: 20, waitingAlone: 5, workers: 1)
        #expect(guessed == RemainingTime.Estimate(seconds: 360, reliable: false))
        #expect(RemainingTime.format(guessed, formatDuration: RunSession.formatDuration) == "roughly 6m00s left")

        // Three of each seen: 4 s per new process, 60 s per run under xcodebuild (a timeout among them)
        time.confirm.add(12, count: 3)
        time.confirmed = 3
        time.alone.add(180, count: 3)
        let later = time.estimate(waitingShared: 0, waitingConfirm: 17, waitingAlone: 2, workers: 1)
        #expect(later == RemainingTime.Estimate(seconds: 188, reliable: true))
        #expect(RemainingTime.format(later, formatDuration: RunSession.formatDuration) == "about 3m08s left")

        // Mutants still waiting for a shared process bring their share of new processes and runs under xcodebuild
        let mixed = time.estimate(waitingShared: 100, waitingConfirm: 0, waitingAlone: 0, workers: 1)
        #expect(mixed.seconds == 430)
        #expect(mixed.reliable)
        // Two destinations at work
        #expect(time.estimate(waitingShared: 100, waitingConfirm: 0, waitingAlone: 0, workers: 2).seconds == 215)

        // One process per mutant: the average of the runs so far, the runs without mutants included
        var plain = RemainingTime()
        plain.alone.add(30, count: 2)
        #expect(plain.estimate(waitingShared: 0, waitingConfirm: 0, waitingAlone: 10, workers: 1) == RemainingTime.Estimate(seconds: 150, reliable: false))
        plain.alone.add(15)
        #expect(plain.estimate(waitingShared: 0, waitingConfirm: 0, waitingAlone: 10, workers: 1) == RemainingTime.Estimate(seconds: 150, reliable: true))
    }

    /// Runs alone against the whole selection cost about a run of every test, not what a run of narrowed tests costs;
    /// with runs without mutants between mutants, a run without mutants of the same tests follows each one that did
    /// not pass (#616: a run said "roughly 2h left" for five hours).
    @Test func theEstimateCountsRunsAloneAgainstTheWholeSelectionAndTheRunsWithoutMutantsAfterThem() {
        var time = RemainingTime()
        time.alonePrior = 10
        time.aloneWholePrior = 150
        // 2 of 5 runs alone are against the whole selection, none seen yet
        let guessed = time.estimate(waitingShared: 0, waitingConfirm: 0, waitingAlone: 5, waitingAloneWhole: 2, workers: 1)
        // Typed apart: the Linux compiler gives up on the arithmetic inside #expect
        let guess: Double = 3 * 10 + 2 * 150
        #expect(guessed == RemainingTime.Estimate(seconds: guess, reliable: false))
        // Every run alone so far detected its mutant: each is followed by a run without mutants of its tests
        let withEveryControl = time.estimate(waitingShared: 0, waitingConfirm: 0, waitingAlone: 5, waitingAloneWhole: 2, controlShare: 1, workers: 1)
        #expect(withEveryControl.seconds == 2 * guess)
        let withHalfTheControls = time.estimate(waitingShared: 0, waitingConfirm: 0, waitingAlone: 5, waitingAloneWhole: 2, controlShare: 0.5, workers: 1)
        #expect(withHalfTheControls.seconds == 1.5 * guess)
        // No more than the runs alone are against the whole selection
        #expect(time.estimate(waitingShared: 0, waitingConfirm: 0, waitingAlone: 1, waitingAloneWhole: 3, workers: 1).seconds == 150)

        // Seen often enough, each kind costs what it cost so far: the runs without mutants after them are in that time
        time.alone.add(60, count: 3)
        time.aloneWhole.add(600, count: 3)
        let measured = time.estimate(waitingShared: 0, waitingConfirm: 0, waitingAlone: 5, waitingAloneWhole: 2, controlShare: 1, workers: 1)
        let measuredSeconds: Double = 3 * 20 + 2 * 200
        #expect(measured == RemainingTime.Estimate(seconds: measuredSeconds, reliable: true))

        // Mutants still in shared processes bring their share of runs alone against the whole selection: of 10 that
        // went through one, 4 then ran alone, 3 of them against the whole selection
        time.shared.add(10, count: 10)
        time.throughShared = 10
        time.sharedThenAlone = 4
        time.sharedThenAloneWhole = 3
        let fromShared = time.estimate(waitingShared: 10, waitingConfirm: 0, waitingAlone: 0, workers: 1)
        let fromSharedSeconds: Double = 10 * 1 + 1 * 20 + 3 * 200
        #expect(fromShared.seconds == fromSharedSeconds)
        #expect(fromShared.reliable)

        // And those that wait for a new process: of 10 run in one, 5 then ran alone, 2 of them against the whole selection
        time.confirm.add(30, count: 3)
        time.confirmed = 10
        time.confirmThenAlone = 5
        time.confirmThenAloneWhole = 2
        let fromConfirm = time.estimate(waitingShared: 0, waitingConfirm: 10, waitingAlone: 0, workers: 1)
        let fromConfirmSeconds: Double = 10 * 10 + 3 * 20 + 2 * 200
        #expect(fromConfirm == RemainingTime.Estimate(seconds: fromConfirmSeconds, reliable: true))
    }

    /// The share of runs alone that a run without mutants follows: the runs alone so far that did not pass (not the
    /// detections in shared processes, which no such run follows), and all of them before the first.
    @Test func theShareOfRunsFollowedByARunWithoutMutants() {
        var time = RemainingTime()
        #expect(time.controlShare == 1)
        time.ranAlone(passed: false)
        time.ranAlone(passed: true)
        time.ranAlone(passed: false)
        time.ranAlone(passed: false)
        #expect(time.controlShare == 0.75)
        #expect(time.aloneRuns == 4)
    }

    /// A baseline of 100 s, 10 s of it outside the tests: a run alone against narrowed tests is guessed at 10 s, one
    /// against the whole selection at 100 s, until three of each kind were seen.
    static let estimateTimeouts = TimeoutPolicy.make(baselineSeconds: 100, suiteSeconds: ["A": 60, "B": 30], factor: 1, constant: 0)

    /// The time left after each result, by the kind of each run alone that is left: mutants 0, 1, 2 and 4 run against
    /// the whole selection (one test reached them), 3 and 5 against suite A. After three runs of a kind, what they cost
    /// (next to nothing here) stands for that kind; before, the guess (#616).
    @Test func theTimeLeftCountsEachRunAloneByWhatItRuns() throws {
        try withTemporaryDirectory { directory in
            let project = Project()
            project.followsSelection = true
            project.suites = [0: "A", 1: "A", 2: "A", 3: "A", 4: "A", 5: "A"]
            project.reachedByOneTest = [0, 1, 2, 4]
            project.behaviours = Dictionary(uniqueKeysWithValues: (0..<6).map { ($0, .passes) })
            let recorder = ProgressRecorder(heartbeat: .manual)
            let url = directory.appendingPathComponent("progress.jsonl")
            try recorder.open(url, append: false)
            let executor = try run(project, mutants: 6, recorder: recorder, timeouts: Self.estimateTimeouts, in: directory)
            recorder.finish(exitCode: 0)
            #expect((0..<6).allSatisfy { executor.results[$0]?.status == .survived }, "\((0..<6).map { executor.results[$0]?.status.rawValue ?? "-" }) \(project.log)")
            let left = try ProgressRecorderTests.events(url).filter { $0["event"] as? String == "mutant" }.map { $0["remainingSeconds"] as? Int }
            // 3 whole and 2 narrowed are left; then 2 and 2; then the whole runs were seen three times
            #expect(left == [320, 220, 20, 10, 10, 0], "\(left) \(project.log)")
        }
    }

    /// With runs without mutants between mutants, the guess for a run alone counts the run without mutants that
    /// follows it when it does not pass, by the share of runs alone so far that did not pass; without them, it does not.
    @Test func theTimeLeftCountsTheRunsWithoutMutantsAfterRunsAloneThatDidNotPass() throws {
        for (confirmation, expected) in [(KillConfirmation.auto, 240), (.none, 120)] {
            try withTemporaryDirectory { directory in
                let project = Project()
                project.followsSelection = true
                project.suites = [0: "A", 1: "A", 2: "A", 3: "A"]
                project.reachedByOneTest = [3]
                project.behaviours = [0: .fails, 1: .passes, 2: .passes, 3: .passes]
                let recorder = ProgressRecorder(heartbeat: .manual)
                let url = directory.appendingPathComponent("progress.jsonl")
                try recorder.open(url, append: false)
                _ = try run(project, mutants: 4, confirmation: confirmation, recorder: recorder, timeouts: Self.estimateTimeouts, in: directory)
                recorder.finish(exitCode: 0)
                let left = try ProgressRecorderTests.events(url).filter { $0["event"] as? String == "mutant" }.map { $0["remainingSeconds"] as? Int }
                // After the detection of mutant 0: two narrowed runs and one of every test are left
                #expect(left.first == expected, "\(confirmation) \(left) \(project.log)")
            }
        }
    }

    /// What the estimate counts as runs alone: with shared processes, a mutant that a worker runs alone now moves from
    /// those that wait for a shared process; without them, every queue runs alone. A held mutant that is rechecked
    /// counts as a recheck; one that has a result or is queued again is not counted.
    @Test func theRunsAloneThatTheEstimateCounts() {
        let m = (0..<8).map(NextStepTests.mutant)
        let whole: (Mutant) -> Bool = { [0, 2, 4, 6].contains($0.id) }
        let counts: MutantExecutor.WaitingCounts = (shared: 5, confirm: 1, alone: 2, recheck: 1)
        // Shared processes: alone 1 queued (0), held 2 (whole) and 3; 4 has a result, 5 is rechecked, 1 is queued
        let sharing = MutantExecutor.aloneWaiting(counts, sharing: true, waitingAlone: [m[0], m[1]], shared: [m[6]], confirm: [m[7]],
                                                  held: [m[2], m[3], m[4], m[5], m[1]], settled: { $0 == 4 }, rechecking: { $0 == 5 }, whole: whole)
        #expect(sharing.counts == (shared: 2, confirm: 1, alone: 4, recheck: 2))
        #expect(sharing.whole == 2)
        // A rechecked mutant that is queued for its recheck again counts there already
        let requeued = MutantExecutor.aloneWaiting(counts, sharing: true, waitingAlone: [], shared: [], confirm: [], rechecks: [m[5]],
                                                   held: [m[5]], settled: { _ in false }, rechecking: { $0 == 5 }, whole: whole)
        #expect(requeued.counts == counts)
        // No more move than wait for a shared process
        let few = MutantExecutor.aloneWaiting((shared: 1, confirm: 0, alone: 0, recheck: 0), sharing: true, waitingAlone: [],
                                              shared: [], confirm: [], held: [m[2], m[3]], settled: { _ in false }, rechecking: { _ in false }, whole: whole)
        #expect(few.counts == (shared: 0, confirm: 0, alone: 1, recheck: 0))
        let fewRechecks = MutantExecutor.aloneWaiting((shared: 1, confirm: 0, alone: 0, recheck: 0), sharing: true, waitingAlone: [],
                                                      shared: [], confirm: [], held: [m[2], m[5]], settled: { _ in false }, rechecking: { $0 == 5 },
                                                      whole: whole)
        #expect(fewRechecks.counts == (shared: 0, confirm: 0, alone: 0, recheck: 1))
        // A mutant held by two workers (one of them set it back) counts once
        let twice = MutantExecutor.aloneWaiting((shared: 3, confirm: 0, alone: 0, recheck: 0), sharing: true, waitingAlone: [],
                                                shared: [], confirm: [], held: [m[2], m[2]], settled: { _ in false }, rechecking: { _ in false }, whole: whole)
        #expect(twice.counts == (shared: 2, confirm: 0, alone: 1, recheck: 0))
        #expect(twice.whole == 1)
        // Without shared processes, or given up for processes started by the tool: the queues for a shared process and a
        // new process run alone too, and the rechecked held mutant (5) moves from the runs alone to the rechecks
        do {
            let alone = MutantExecutor.aloneWaiting(counts, sharing: false, waitingAlone: [m[0], m[1]], shared: [m[6]],
                                                    confirm: [m[7]], held: [m[2], m[3], m[4], m[5], m[1]], settled: { $0 == 4 }, rechecking: { $0 == 5 },
                                                    whole: whole)
            #expect(alone.counts == (shared: 5, confirm: 1, alone: 1, recheck: 2))
            #expect(alone.whole == 3)
        }
    }

    /// The mutants that the estimate counts as waiting for a run alone: not those queued for a recheck, and the
    /// provisional results until the serial runs, where they are queued alone.
    @Test func theMutantsThatWaitForARunAlone() {
        var schedule = Schedule()
        let mutants = (1...5).map(NextStepTests.mutant)
        schedule.start(Array(mutants.prefix(2)), sharedProcesses: false)
        schedule.queueAlone(mutants[2], note: nil)
        schedule.beginRecheck(mutants[2])
        schedule.deferUntilSerial(mutants[3], note: nil)
        #expect(schedule.waitingAlone.map(\.id) == [1, 2, 4])
        #expect(schedule.waitingAlone.count == schedule.waiting.alone)
        // Mutant 3 is counted twice as a recheck, as `waiting.recheck` counts it: queued for its recheck and alone
        #expect(schedule.waitingRechecks.map(\.id) == [3, 3])
        #expect(schedule.waitingRechecks.count == schedule.waiting.recheck)
        schedule.beginSerialPhase()
        #expect(schedule.waitingAlone.map(\.id).sorted() == [1, 2, 4])
        #expect(schedule.waitingAlone.count == schedule.waiting.alone)
    }

    // MARK: Declarations that exist for the tests

    @Test func namePatternsOfDeclarations() {
        #expect(DeclarationPatterns.matches("resetForTesting", pattern: "*ForTesting"))
        #expect(DeclarationPatterns.matches("ForTesting", pattern: "*ForTesting"))
        #expect(!DeclarationPatterns.matches("resetForTestingNow", pattern: "*ForTesting"))
        #expect(DeclarationPatterns.matches("_resetCache", pattern: "_reset*"))
        #expect(!DeclarationPatterns.matches("reset", pattern: "_reset*"))
        #expect(DeclarationPatterns.matches("makeStubForTests", pattern: "make*For*"))
        #expect(!DeclarationPatterns.matches("makeStub", pattern: "make*For*"))
        // Without `*` the whole name must be equal
        #expect(DeclarationPatterns.matches("debugDump", pattern: "debugDump"))
        #expect(!DeclarationPatterns.matches("debugDumpAll", pattern: "debugDump"))
        #expect(DeclarationPatterns.matches("anything", pattern: "*"))
        // The parameter list is not part of the name; any enclosing declaration counts
        #expect(DeclarationPatterns.excludes(["Session", "resetForTesting(keeping:)"], patterns: ["*ForTesting"]))
        #expect(DeclarationPatterns.excludes(["TestingHooks", "apply()"], patterns: ["TestingHooks"]))
        #expect(!DeclarationPatterns.excludes(["Session", "add(_:)"], patterns: ["*ForTesting", ""]))
        #expect(!DeclarationPatterns.excludes(["Session", "resetForTesting()"], patterns: []))
    }

    @Test func declarationsNamedInTheConfigAreNotMutated() throws {
        let source = """
        struct Session {
            var count = 0
            mutating func add(_ n: Int) { if n > 0 { count += n } }
            #if DEBUG
            mutating func resetForTesting() { if count > 0 { count = 0 } }
            static func _resetShared(_ session: inout Session) { if session.count > 1 { session.count = 0 } }
            #endif
        }
        """
        let all = MutantGenerator().generate(source: source, filePath: "Session.swift")
        #expect(Set(all.mutants.map(\.enclosingDecl)) == ["Session.add(_:)", "Session.resetForTesting()", "Session._resetShared(_:)"])

        try withTemporaryDirectory { directory in
            let file = directory.appendingPathComponent("xcmutate.config.json")
            try #"{"excludeDeclarations": ["*ForTesting", "_reset*"]}"#.write(to: file, atomically: true, encoding: .utf8)
            let config = try MutatorConfig.load(file)
            #expect(config.loadWarnings.isEmpty)
            let options = try config.generatorOptions(extraArid: [], extraDisabled: [], maxSwitches: nil)
            let narrowed = MutantGenerator(options: options).generate(source: source, filePath: "Session.swift")
            #expect(Set(narrowed.mutants.map(\.enclosingDecl)) == ["Session.add(_:)"])
            // What was left out is listed, with the reason
            let left = narrowed.ignored.filter { $0.reason == .excludedDeclaration }
            #expect(Set(left.map(\.enclosingDecl)) == ["Session.resetForTesting()", "Session._resetShared(_:)"])
            #expect(left.count == all.mutants.count - narrowed.mutants.count + all.ignored.filter { $0.enclosingDecl != "Session.add(_:)" }.count)
        }
    }

    // MARK: Gaps that the run of the tool on itself found in this stage's code

    /// A journal says whether the run that wrote it reached its end; a run that replaces the journal of an unfinished
    /// run says so. What a run records is also there to read without loading the file again.
    @Test func theJournalKnowsWhetherItsRunFinished() throws {
        try withTemporaryDirectory { directory in
            let url = directory.appendingPathComponent("observations.jsonl")
            let journal = Journal(url: url)
            #expect(!journal.finished)
            try journal.start(fingerprint: "f")
            let observation = MutantObservation(key: "k", id: 1, attempt: 1, exitStatus: 0, timedOut: false, summary: nil, activated: true,
                                                runnerErrorPattern: nil, durationSeconds: 1, timeoutSeconds: 60)
            try journal.record(ConfigJournalAndReportTests.settled(observation))
            #expect(journal.settled["k"]?.observations.count == 1)
            journal.close()

            // Stopped before the end: the marker is not there
            let unfinished = Journal(url: url)
            #expect(unfinished.load())
            #expect(!unfinished.finished)
            #expect(unfinished.settled["k"]?.observations.count == 1)

            // The same run, continued to its end
            let continued = Journal(url: url)
            #expect(continued.load())
            try continued.recordFinished()
            #expect(continued.finished)
            continued.close()
            let finished = Journal(url: url)
            #expect(finished.load())
            #expect(finished.finished)

            // A new run in the same place starts unfinished
            try finished.start(fingerprint: "g")
            #expect(!finished.finished)
            finished.close()
            let restarted = Journal(url: url)
            #expect(restarted.load())
            #expect(!restarted.finished)
            #expect(restarted.settled.isEmpty)
        }
    }

    /// The estimate is not called reliable while fewer than three mutants have come out of a shared process: the
    /// shares of survivors and of runs under xcodebuild among them are not known yet.
    @Test func theEstimateNeedsThreeMutantsThroughASharedProcess() {
        var time = RemainingTime()
        time.shared.add(9, count: 3)
        time.throughShared = 2
        #expect(!time.estimate(waitingShared: 10, waitingConfirm: 0, waitingAlone: 0, workers: 1).reliable)
        time.throughShared = 3
        #expect(time.estimate(waitingShared: 10, waitingConfirm: 0, waitingAlone: 0, workers: 1).reliable)
        // Nothing waits for a shared process: what went through them does not matter
        time.throughShared = 0
        #expect(time.estimate(waitingShared: 0, waitingConfirm: 0, waitingAlone: 0, workers: 1).reliable)
    }

    /// In a git repository the names of untracked files are part of the state that --resume compares, not only
    /// their contents.
    @Test func theNamesOfUntrackedFilesAreInTheRepositoryState() throws {
        try withTemporaryDirectory { directory in
            func git(_ arguments: [String]) throws {
                let result = try Subprocess.capture(["git", "-C", directory.path, "-c", "user.name=t", "-c", "user.email=t@example.com"] + arguments, timeout: 60, interruptedBy: nil)
                #expect(result.status == 0, "git \(arguments.joined(separator: " ")): \(result.output)")
            }
            try git(["init", "-q"])
            try "tracked".write(to: directory.appendingPathComponent("Tracked.swift"), atomically: true, encoding: .utf8)
            try git(["add", "Tracked.swift"])
            try git(["commit", "-q", "-m", "one"])
            try "same".write(to: directory.appendingPathComponent("A.swift"), atomically: true, encoding: .utf8)
            let before = RunFingerprint.repositoryState(directory, interruptedBy: nil)
            try FileManager.default.moveItem(at: directory.appendingPathComponent("A.swift"), to: directory.appendingPathComponent("B.swift"))
            #expect(RunFingerprint.repositoryState(directory, interruptedBy: nil) != before)
            try FileManager.default.moveItem(at: directory.appendingPathComponent("B.swift"), to: directory.appendingPathComponent("A.swift"))
            #expect(RunFingerprint.repositoryState(directory, interruptedBy: nil) == before)
        }
    }

    /// A failure with a crash marker from a shared process is Killed by the shared branch also when there is no
    /// baseline to compare the number of tests with (the general branch would call it a Crash).
    @Test func theSharedBranchJudgesWithoutABaselineToo() {
        let summary = TestSummary(result: "Failed", totalTestCount: 3, passedTests: 2, failedTests: 1, skippedTests: 0, expectedFailures: 0,
                                  failures: [.init(test: "T/t()", message: "Crash: App at f()")])
        var observation = MutantObservation(key: "k", id: 1, attempt: 1, exitStatus: 65, timedOut: false, summary: summary, activated: true,
                                            runnerErrorPattern: nil, durationSeconds: 1, timeoutSeconds: 60)
        observation.sharedProcess = true
        let judged = Judgement.classify(observation, baseline: nil)
        #expect(judged.status == .killed)
        #expect(judged.detail == "T/t() failed in a shared process")
    }

    /// The lines of a hunk are counted, so that an added line whose text starts with `++ ` is not read as the header
    /// of another file. An earlier test used a line with one `+` too many, which no parser
    /// would take for a header, so the counting was not tested outside the slow command-line tests.
    @Test func hunkLinesAreCountedAndNotReadAsHeaders() {
        let added = """
        --- a/A.swift
        +++ b/A.swift
        @@ -1,0 +2,3 @@
        +42
        +++ b/Other.swift
        +last
        @@ -20 +30,2 @@
        -old
        +new
        +x
        """
        #expect(DiffFilter.parseUnifiedDiff(added) == ["A.swift": [2...4, 30...31]])

        // After the removed lines of a hunk, and after the note that git prints for a file without a final line
        // break, the added lines are still lines of the hunk
        let replaced = """
        --- a/A.swift
        +++ b/A.swift
        @@ -3 +3,2 @@
        -a
        \\ No newline at end of file
        +++ b/Other.swift
        +c
        @@ -9 +10 @@
        -p
        +q
        """
        #expect(DiffFilter.parseUnifiedDiff(replaced) == ["A.swift": [3...4, 10...10]])

        // The note after the last line of a hunk, and a file that git calls binary, do not end the reading
        let several = """
        --- a/A.swift
        +++ b/A.swift
        @@ -3 +3 @@
        -a
        +b
        \\ No newline at end of file
        Binary files a/Bin.swift and b/Bin.swift differ
        --- a/C.swift
        +++ b/C.swift
        @@ -1 +1 @@
        -x
        +y
        """
        #expect(DiffFilter.parseUnifiedDiff(several) == ["A.swift": [3...3], "Bin.swift": [1...Int.max], "C.swift": [1...1]])
    }

    @Test func everyEscapeOfAQuotedPathIsRead() {
        #expect(DiffFilter.unquote("\"\"") == "")
        #expect(DiffFilter.unquote("\"") == "\"")
        #expect(DiffFilter.unquote(#""a\nb\rc\ad\be\ff\vg""#) == "a\nb\rc\u{07}d\u{08}e\u{0C}f\u{0B}g")
    }
}
