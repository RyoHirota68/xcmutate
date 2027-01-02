import Foundation
@testable import MutatorCore
@testable import MutatorRunner
import Testing

/// The order of runs in `MutantExecutor`, with a model of a project in place of `xcodebuild`:
/// state that a run leaves behind, workers on one destination, a worker that stops working.
@Suite(.serialized) struct ExecutorTests {
    /// A project with three tests and state that survives from one test process to the next.
    final class Model: MutantRunning, @unchecked Sendable {
        enum Behaviour {
            /// The tests pass with this mutant on.
            case passes
            /// A test fails with this mutant on.
            case fails
            /// A test fails with this mutant on and is cut short before it removes its file.
            case failsAndLeavesState
            /// The tests pass, but the mutant removed the code that cleans up: state is left.
            case passesAndLeavesState
            /// The tests pass, unless another worker's process is running at the same time (a fixed resource).
            case failsWhenNotAlone
            /// The test host dies with this mutant on, every time.
            case crashes
            /// The test host dies during the first run of this mutant only (something else stopped it).
            case crashesOnce
            /// As `crashesOnce`, but the crash names no test: the process ended while tests were running (#687).
            case crashesOnceNamingNoTest
            /// A test fails with this mutant on and leaves state that fails the next two runs without mutants.
            case failsAndLeavesLastingState
            /// The test host dies with this mutant on, every time, and leaves state that fails the next run without mutants.
            case crashesAndLeavesState
            /// The run cannot be made at all: an error that ends the mutant phase (the runner throws it).
            case throwsAnError
        }

        let lock = NSLock()
        var behaviours: [Int: Behaviour] = [:]
        /// Per worker: state on the destination that fails one test of the next run, which then removes it.
        var leftover: [Int: Bool] = [:]
        /// Per worker: how many more runs without mutants a lasting state fails.
        var lasting: [Int: Int] = [:]
        /// Workers whose destination has stopped working: every run there is an infrastructure error.
        var broken: Set<Int> = []
        var running = 0
        /// What ran, in order: `m3` a mutant, `c` the tests without mutants; `@1` on worker 1.
        var log: [String] = []
        var sharedDestination = false
        /// A run (as in `log`) during which the run's stop is set, as an interrupt would set it while that run goes on.
        var stopDuring: (run: String, stop: RunStop)?

        /// Call with `lock` held, after the run is in `log`.
        private func stopIfAsked() {
            if let stopDuring, log.last == stopDuring.run { stopDuring.stop.stop(.interrupted) }
        }

        private func summary(failed: Bool, crashed: Bool = false, namingNoTest: Bool = false) -> TestSummary {
            // A crash ends the process: fewer tests ran than in the baseline
            if crashed, namingNoTest {
                return TestSummary(result: "Failed", totalTestCount: 2, passedTests: 1, failedTests: 1, skippedTests: 0, expectedFailures: 0,
                                   failures: [.init(test: "?", message: "crashed: the process exited with an unexpected signal while 2 of its tests were running (a(), b())",
                                                    target: nil, crashed: true)])
            }
            if crashed {
                return TestSummary(result: "Failed", totalTestCount: 2, passedTests: 1, failedTests: 1, skippedTests: 0, expectedFailures: 0,
                                   failures: [.init(test: "LeakTests/testAudit()", message: "Crash: xctest at f()")])
            }
            return TestSummary(result: failed ? "Failed" : "Passed", totalTestCount: 3, passedTests: failed ? 2 : 3, failedTests: failed ? 1 : 0, skippedTests: 0,
                               expectedFailures: 0, failures: failed ? [.init(test: "LeakTests/testAudit()", message: "XCTAssertEqual failed")] : [])
        }
        var crashedOnce: Set<Int> = []

        private func place(_ worker: Int) -> Int { sharedDestination ? 0 : worker }

        /// The executor that runs this model, for `hints`.
        weak var executor: MutantExecutor?
        /// What the heartbeat would say as each run starts, as in `log` with the hints after a colon: the mutant
        /// phase's hint, then " | " and the final baseline's hint ("-": none).
        var hints: [String] = []

        /// Workers whose destination stops working once the serial runs at the end have begun (as the heartbeat says).
        var breakInSerialRuns: Set<Int> = []

        /// Call without `lock` held.
        private func noteHint(_ run: String) {
            guard let executor else { return }
            let hint = "\(run): \(executor.progressHint() ?? "-") | \(executor.settlingHint() ?? "-")"
            lock.lock()
            hints.append(hint)
            if hint.contains("running again alone the mutants") { broken.formUnion(breakInSerialRuns) }
            lock.unlock()
        }

        func execute(_ mutant: Mutant, worker: Int, attempt: Int) throws -> (MutantObservation, log: String) {
            noteHint("m\(mutant.id)" + (worker == 0 ? "" : "@\(worker)"))
            lock.lock()
            running += 1
            let alone = running == 1
            lock.unlock()
            usleep(20_000)
            lock.lock()
            defer { running -= 1; lock.unlock() }
            log.append("m\(mutant.id)" + (worker == 0 ? "" : "@\(worker)"))
            stopIfAsked()
            if broken.contains(worker) {
                return (MutantObservation(key: mutant.key, id: mutant.id, attempt: attempt, exitStatus: 70, timedOut: false, summary: nil, activated: false,
                                          runnerErrorPattern: "Unable to boot", durationSeconds: 0.1, timeoutSeconds: 60), "log")
            }
            var failed = false
            if leftover[place(worker)] == true {
                failed = true
                leftover[place(worker)] = false
            }
            switch behaviours[mutant.id] ?? .passes {
            case .passes: break
            case .fails: failed = true
            case .failsAndLeavesState:
                failed = true
                leftover[place(worker)] = true
            case .passesAndLeavesState: leftover[place(worker)] = true
            case .failsAndLeavesLastingState:
                failed = true
                lasting[place(worker)] = 2
            case .crashesAndLeavesState:
                lasting[place(worker)] = 1
                return (MutantObservation(key: mutant.key, id: mutant.id, attempt: attempt, exitStatus: 65, timedOut: false, summary: summary(failed: true, crashed: true),
                                          activated: true, runnerErrorPattern: nil, durationSeconds: 0.1, timeoutSeconds: 60), "log")
            case .failsWhenNotAlone: if !alone { failed = true }
            case .throwsAnError: throw CocoaError(.fileWriteUnknown)
            case .crashes, .crashesOnce, .crashesOnceNamingNoTest:
                if behaviours[mutant.id] == .crashes || crashedOnce.insert(mutant.id).inserted {
                    let namingNoTest = behaviours[mutant.id] == .crashesOnceNamingNoTest
                    return (MutantObservation(key: mutant.key, id: mutant.id, attempt: attempt, exitStatus: 65, timedOut: false,
                                              summary: summary(failed: true, crashed: true, namingNoTest: namingNoTest),
                                              activated: true, runnerErrorPattern: nil, durationSeconds: 0.1, timeoutSeconds: 60), "log")
                }
            }
            return (MutantObservation(key: mutant.key, id: mutant.id, attempt: attempt, exitStatus: failed ? 65 : 0, timedOut: false, summary: summary(failed: failed),
                                      activated: true, runnerErrorPattern: nil, durationSeconds: 0.1, timeoutSeconds: 60), "log")
        }

        func control(worker: Int, only: [String]?) -> (passed: Bool, failed: [String], log: String, seconds: Double) {
            noteHint("c" + (worker == 0 ? "" : "@\(worker)"))
            lock.lock()
            defer { lock.unlock() }
            log.append("c" + (worker == 0 ? "" : "@\(worker)"))
            stopIfAsked()
            if broken.contains(worker) { return (false, [], "log", 0.1) }
            if let runs = lasting[place(worker)], runs > 0 {
                lasting[place(worker)] = runs - 1
                return (false, ["LeakTests/testAudit()"], "log-\(log.count)", 0.1)
            }
            if leftover[place(worker)] == true {
                leftover[place(worker)] = false
                return (false, ["LeakTests/testAudit()"], "log", 0.1)
            }
            return (true, [], "log", 0.1)
        }
    }

    private func run(_ model: Model, mutants count: Int, workers: Int = 1, confirmation: KillConfirmation = .auto,
                     stop: RunStop = RunStop(), progress: ProgressRecorder = .process, in directory: URL) throws -> MutantExecutor {
        let xcode = XcodeOptions(container: [], scheme: "S", destination: "platform=macOS", testPlan: nil, extraBuildArguments: [],
                                 extraTestArguments: [], onlyTesting: [], skipTesting: [], buildSettings: [])
        let config = RunConfiguration(root: directory, files: [], changedLines: nil, onlyKeys: [], xcode: xcode, prepareCommand: nil,
                                      workDirectory: directory.appendingPathComponent("work"))
        let session = RunSession(config: config, stop: stop, progress: progress)
        let journal = Journal(url: directory.appendingPathComponent("journal-\(UUID().uuidString).jsonl"))
        try journal.start(fingerprint: "test")
        let invocation = Xcode(options: xcode, derivedData: directory)
        let executor = MutantExecutor(
            inputs: .init(session: session, config: config, journal: journal, xctestrun: directory.appendingPathComponent("none.xctestrun"), xcode: invocation,
                          evidence: BaselineEvidence(testCount: 3, passedTests: 3, skippedTests: 0), selector: nil, timeout: 60, baselineTimeout: 60,
                          shared: nil, switchCount: count, confirmation: confirmation, sharedDestination: model.sharedDestination, runner: model),
            workers: (0..<workers).map { MutantExecutor.Worker(index: $0, xcode: invocation) })
        let mutants = (0..<count).map { ConfigJournalAndReportTests.mutant($0) }
        model.executor = executor
        try executor.run(active: mutants, reached: Set(0..<count))
        journal.close()
        return executor
    }

    private func statuses(_ executor: MutantExecutor) -> [MutantStatus?] {
        (0..<executor.results.count).map { executor.results[$0]?.status }
    }

    /// Every mutant's result goes into the progress file of the session's recorder, with how it was run only when
    /// there was more than one way (here: several workers).
    @Test func eachResultIsWrittenIntoTheSessionsProgressFile() throws {
        try withTemporaryDirectory { directory in
            for workers in [1, 2] {
                let model = Model()
                model.behaviours = [0: .fails, 1: .passes]
                let recorder = ProgressRecorder(heartbeat: .manual)
                let url = directory.appendingPathComponent("progress-\(workers).jsonl")
                try recorder.open(url, append: false)
                _ = try run(model, mutants: 2, workers: workers, progress: recorder, in: directory)
                recorder.finish(exitCode: 0)
                let mutants = try ProgressRecorderTests.events(url).filter { $0["event"] as? String == "mutant" }
                #expect(Set(mutants.compactMap { $0["key"] as? String }) == Set((0..<2).map { ConfigJournalAndReportTests.mutant($0).key }))
                let how = mutants.compactMap { $0["how"] as? String }
                #expect(how.count == 2)
                #expect(workers == 1 ? how.allSatisfy(\.isEmpty) : how.allSatisfy { $0.hasPrefix("worker ") }, "\(how)")
            }
        }
    }

    /// Without shared processes every mutant left waits for a run alone: once enough of those were measured, the time
    /// left that goes with each result rests on them alone, and no time for confirmations or rechecks that nothing
    /// waits for makes it a rough one.
    @Test func theTimeLeftRestsOnTheRunsAloneOnceEnoughWereMeasured() throws {
        try withTemporaryDirectory { directory in
            let model = Model()
            let recorder = ProgressRecorder(heartbeat: .manual)
            let url = directory.appendingPathComponent("progress.jsonl")
            try recorder.open(url, append: false)
            let executor = try run(model, mutants: 6, progress: recorder, in: directory)
            recorder.finish(exitCode: 0)
            #expect(statuses(executor) == Array(repeating: .survived, count: 6))
            let mutants = try ProgressRecorderTests.events(url).filter { $0["event"] as? String == "mutant" }
            let reliable = mutants.map { $0["remainingReliable"] as? Bool }
            #expect(reliable.count == 6)
            // Before the third result fewer runs alone than `RemainingTime.enough` were measured
            #expect(reliable.dropFirst(RemainingTime.enough - 1).allSatisfy { $0 == true }, "\(reliable)")
        }
    }

    /// The run of mutant 0 leaves a file behind; the test that meets it fails once and removes it.
    @Test func stateLeftByAFailingRunIsNotCountedAsADetection() throws {
        try withTemporaryDirectory { directory in
            let model = Model()
            model.behaviours = [0: .failsAndLeavesState, 1: .passes, 2: .fails, 3: .passes]
            let executor = try run(model, mutants: 4, in: directory)
            #expect(statuses(executor) == [.killed, .survived, .killed, .survived])
            // After each run that did not pass, the tests without mutants; a second time after the one that failed
            #expect(model.log == ["m0", "c", "c", "m1", "m2", "c", "m3"])
            #expect(executor.controlRuns == 3)
            let leaks = executor.warnings.filter { $0.kind == "stateLeak" }
            #expect(leaks.count == 1)
            #expect(leaks.first?.key == ConfigJournalAndReportTests.mutant(0).key)
            #expect(leaks.first?.message.contains("LeakTests/testAudit()") == true)
        }
    }

    /// The run is stopped (an interrupt, the time limit) while a mutant's tests run: what that run saw is not a result
    /// of the mutant, which is left as not run, and nothing runs after it, not even the run without mutants that the
    /// failed run would otherwise call for after the last mutant.
    @Test func aRunStoppedDuringAMutantIsNotAResult() throws {
        try withTemporaryDirectory { directory in
            let model = Model()
            model.behaviours = [0: .passes, 1: .passes, 2: .fails, 3: .passes]
            let stop = RunStop()
            model.stopDuring = ("m2", stop)
            let executor = try run(model, mutants: 4, stop: stop, in: directory)
            #expect((0..<4).map { executor.results[$0]?.status } == [.survived, .survived, nil, nil])
            #expect(executor.pending.contains(ConfigJournalAndReportTests.mutant(2).key))
            #expect(model.log == ["m0", "m1", "m2"])
            #expect(executor.settleDestinations().isEmpty)
            #expect(model.log == ["m0", "m1", "m2"])
        }
    }

    /// The run is stopped during the run without mutants that must pass before the next mutant: that mutant is left
    /// as not run, the run without mutants is not tried a second time, and none runs after the last mutant either.
    @Test func aRunStoppedDuringARunWithoutMutantsLeavesTheNextMutantNotRun() throws {
        try withTemporaryDirectory { directory in
            let model = Model()
            model.behaviours = [0: .failsAndLeavesState, 1: .passes, 2: .fails, 3: .passes]
            let stop = RunStop()
            model.stopDuring = ("c", stop)
            let executor = try run(model, mutants: 4, stop: stop, in: directory)
            #expect((0..<4).map { executor.results[$0]?.status } == [.killed, nil, nil, nil])
            #expect(executor.pending.contains(ConfigJournalAndReportTests.mutant(1).key))
            #expect(model.log == ["m0", "c"])
            // The destination has not passed without mutants since mutant 0, but the run is over: nothing more runs
            #expect(executor.settleDestinations().isEmpty)
            #expect(model.log == ["m0", "c"])
        }
    }

    /// An error on one worker ends the mutant phase: the other worker takes no more mutants once it has finished the
    /// one it is running, and the error is what the run ends with.
    @Test func anErrorOnOneWorkerStopsTheOthers() throws {
        try withTemporaryDirectory { directory in
            let model = Model()
            model.behaviours = [0: .throwsAnError]
            #expect(throws: CocoaError.self) { _ = try run(model, mutants: 40, workers: 2, in: directory) }
            // Each run takes 20 ms: the other worker would run the other 39 mutants without the error's stop
            let runs = model.log.filter { $0.hasPrefix("m") }
            #expect(runs.count < 10, "\(runs)")
        }
    }

    /// State that fails two runs without mutants in a row after the same mutant: one warning names the mutant.
    @Test func stateThatFailsTwiceIsOneWarning() throws {
        try withTemporaryDirectory { directory in
            let model = Model()
            model.behaviours = [0: .failsAndLeavesLastingState, 1: .passes]
            let executor = try run(model, mutants: 2, in: directory)
            let leaks = executor.warnings.filter { $0.kind == "stateLeak" }
            #expect(leaks.count == 1)
            #expect(leaks.first?.key == ConfigJournalAndReportTests.mutant(0).key)
            #expect(statuses(executor) == [.killed, .survived])
        }
    }

    /// A mutant that leaves state each time it runs, run again to confirm its kill: the tests fail without mutants
    /// after each run. One warning names the mutant, and says that it happened once more, with the second log.
    @Test func aMutantThatLeavesStateTwiceIsNamedOnce() throws {
        try withTemporaryDirectory { directory in
            let model = Model()
            model.behaviours = [0: .crashesAndLeavesState, 1: .passes]
            let executor = try run(model, mutants: 2, in: directory)
            let leaks = executor.warnings.filter { $0.kind == "stateLeak" }
            #expect(leaks.count == 1)
            #expect(leaks.first?.message.contains("The tests failed once more without mutants after a run of this mutant") == true)
        }
    }

    /// The same project without the confirmation: mutant 1 is reported as Killed by the file of mutant 0.
    @Test func withoutConfirmationTheLeftoverKillsTheNextMutant() throws {
        try withTemporaryDirectory { directory in
            let model = Model()
            model.behaviours = [0: .failsAndLeavesState, 1: .passes]
            let executor = try run(model, mutants: 2, confirmation: .none, in: directory)
            #expect(statuses(executor) == [.killed, .killed])
            #expect(model.log == ["m0", "m1"])
            #expect(executor.controlRuns == 0)
        }
    }

    /// The state is still there after the last mutant: the run without mutants that follows reports it, and stands in
    /// for the final baseline on that destination.
    @Test func theLastRunIsFollowedByARunWithoutMutants() throws {
        try withTemporaryDirectory { directory in
            let model = Model()
            model.behaviours = [0: .passes, 1: .failsAndLeavesState]
            let executor = try run(model, mutants: 2, in: directory)
            #expect(model.log == ["m0", "m1"])
            #expect(executor.settleDestinations() == [0])
            #expect(model.log == ["m0", "m1", "c", "c"])
            #expect(executor.warnings.filter { $0.kind == "stateLeak" }.count == 1)
            // A run whose last mutant passed has no such run: the final baseline is still to be run
            let other = Model()
            other.behaviours = [0: .fails, 1: .passes]
            let second = try run(other, mutants: 2, in: directory)
            #expect(second.settleDestinations().isEmpty)
            #expect(other.log == ["m0", "c", "m1"])
        }
    }

    /// Once every mutant has a result, the heartbeat says what still runs instead of only "2 of 2 mutants have a
    /// result": the run without mutants after the last mutant, and the runs alone of the mutants that several workers
    /// side by side detected.
    @Test func theHeartbeatSaysWhatRunsAfterTheLastResult() throws {
        try withTemporaryDirectory { directory in
            let model = Model()
            model.behaviours = [0: .passes, 1: .failsAndLeavesState]
            let executor = try run(model, mutants: 2, in: directory)
            #expect(model.hints == ["m0: 0 of 2 mutants have a result | -", "m1: 1 of 2 mutants have a result | -"])
            #expect(executor.settleDestinations() == [0])
            #expect(model.hints.dropFirst(2) == [
                "c: 2 of 2 mutants have a result; a run without mutants is running | a run without mutants is running",
                "c: 2 of 2 mutants have a result; a run without mutants is running | a run without mutants is running",
            ])
            // Nothing runs any more
            #expect(executor.progressHint() == "2 of 2 mutants have a result")
            #expect(executor.settlingHint() == nil)

            // Three workers on one destination: what failed while they ran side by side is run again alone at the end
            let crowded = Model()
            crowded.sharedDestination = true
            crowded.behaviours = Dictionary(uniqueKeysWithValues: (0..<6).map { ($0, Model.Behaviour.failsWhenNotAlone) })
            let parallel = try run(crowded, mutants: 6, workers: 3, in: directory)
            #expect(statuses(parallel) == Array(repeating: .survived, count: 6))
            let again = crowded.hints.filter { $0.contains("running again alone the mutants that timed out or were detected while 3 workers ran side by side: ") }
            try #require(!again.isEmpty)
            #expect(again.first?.contains("side by side: 0 of ") == true)
            // The count of those done goes up as they are run
            let done = again.compactMap { hint in hint.range(of: "side by side: ").flatMap { Int(hint[$0.upperBound...].prefix { $0.isNumber }) } }
            #expect(done == done.sorted())
            #expect(crowded.hints.contains { $0.hasPrefix("c: ") && $0.contains("a run without mutants is running (on worker 1)") })
        }
    }

    /// The final baseline under xcodebuild: the worker, when there are several, and the tests that ended so far.
    @Test func theFinalBaselineHintNamesTheWorkerAndTheTests() throws {
        try withTemporaryDirectory { directory in
            let log = directory.appendingPathComponent("baseline-final-w1.log")
            try "Test Case '-[A.B test1]' started.\nTest Case '-[A.B test1]' passed (0.001 seconds).\n".write(to: log, atomically: true, encoding: .utf8)
            #expect(RunSession.finalBaselineHint(log: log, worker: 1) == "on worker 2; 1 test ended so far")
            #expect(RunSession.finalBaselineHint(log: log, worker: nil) == "1 test ended so far")
            let missing = directory.appendingPathComponent("baseline-final.log")
            #expect(RunSession.finalBaselineHint(log: missing, worker: nil) == nil)
            #expect(RunSession.finalBaselineHint(log: missing, worker: 2) == "on worker 3")
        }
    }

    /// A mutant whose tests pass removes the clean-up: `auto` trusts the state after a passing run, `all` does not.
    @Test func confirmAllRepeatsAFailureThatFollowsAPassingMutant() throws {
        try withTemporaryDirectory { directory in
            let auto = Model()
            auto.behaviours = [0: .passesAndLeavesState, 1: .passes, 2: .fails]
            let trusting = try run(auto, mutants: 3, in: directory)
            // The limit of `auto` (documented): mutant 1 is reported as Killed by what mutant 0 left
            #expect(statuses(trusting) == [.survived, .killed, .killed])

            let all = Model()
            all.behaviours = [0: .passesAndLeavesState, 1: .passes, 2: .fails]
            let strict = try run(all, mutants: 3, confirmation: .all, in: directory)
            #expect(statuses(strict) == [.survived, .survived, .killed])
            // m1 fails on the leftover, the tests pass without mutants, m1 passes; m2 fails directly after m1 passed,
            // so it is repeated after a run without mutants too
            #expect(all.log == ["m0", "m1", "c", "m1", "m2", "c", "m2"])
            #expect(strict.confirmationRuns == 2)
            #expect(strict.unconfirmedKills == 1)
            #expect(strict.warnings.filter { $0.kind == "unconfirmedKill" }.map(\.key) == [ConfigJournalAndReportTests.mutant(1).key])
            // No test failed outside a reach (there is none): the leftover is named, and a result that differs from
            // run to run with the mutant (#686)
            let hashing = "a result of the tests that differs from run to run with the mutant, such as the order of a Set or Dictionary under Swift's random hashing, which can differ even between two dictionaries of one process"
            #expect(strict.results[1]?.detail?.hasSuffix("passed: the first failure came from state left by an earlier run or \(hashing)") == true,
                    "\(strict.results[1]?.detail ?? "")")
            #expect(strict.warnings.first { $0.kind == "unconfirmedKill" }?.message.hasSuffix("the first failure came from state that an earlier run left behind or \(hashing) (docs/results.md, \"When a verdict changes from run to run\").") == true,
                    "\(strict.warnings.first { $0.kind == "unconfirmedKill" }?.message ?? "")")
            // Only tests outside the reach failed: a test that does not always pass too, and the order of the hashing
            // still, since a test outside the reach can detect the mutant through what a test of the reach left in
            // the process (#559)
            #expect(MutantExecutor.notRepeatedCauses(outsideReach: true, incomplete: false, crash: false, leftoverPossible: true).detail
                == "state left by an earlier run, a test outside its reach that does not always pass or \(hashing)")
            // A Crash that did not crash again: a test host that ended for another reason was not seen either
            let crash = MutantExecutor.notRepeatedCauses(outsideReach: false, incomplete: false, crash: true, leftoverPossible: true)
            #expect(crash.detail == "state left by an earlier run, \(hashing) or a test host that ended for another reason (another process stopping it, a simulator being restarted)")
            #expect(crash.warning.hasPrefix("state that an earlier run left behind, \(hashing) or a test host that ended"))
            // Right after a passing run without mutants (a Crash is repeated also then), nothing was left: not named
            #expect(MutantExecutor.notRepeatedCauses(outsideReach: false, incomplete: false, crash: true, leftoverPossible: false).detail
                == "\(hashing) or a test host that ended for another reason (another process stopping it, a simulator being restarted)")
            // so too for a Crash outside the reach that did not crash again, in its detail and its warning
            let host = "a test host that ended for another reason (another process stopping it, a simulator being restarted)"
            #expect(MutantExecutor.outsideReachCause(leftoverPossible: false, crash: true) == "the failure came from a test that does not always pass, \(hashing) or \(host)")
            #expect(MutantExecutor.outsideReachCause(leftoverPossible: true, crash: false) == "the failure came from a test that does not always pass, state that an earlier run left behind or \(hashing)")
            #expect(MutantExecutor.reportedCause(false, crash: true, leftoverPossible: true).hasSuffix("\(hashing) or \(host)"))
            // The warning and the detail name the same causes
            #expect(MutantExecutor.reportedCause(false, crash: false, leftoverPossible: false) == MutantExecutor.outsideReachCause(leftoverPossible: false, crash: false))
            #expect(MutantExecutor.listed([]) == "" && MutantExecutor.listed(["a"]) == "a" && MutantExecutor.listed(["a", "b"]) == "a or b")
            #expect(strict.results[2]?.detail?.contains("confirmed") == true)
            #expect(strict.results[2]?.attempts == 2)
        }
    }

    /// A Crash is a verdict only when the test host dies again after the tests have passed without mutants.
    @Test func aCrashIsRunAgain() throws {
        try withTemporaryDirectory { directory in
            let model = Model()
            model.behaviours = [0: .crashes, 1: .crashesOnce, 2: .passes]
            let executor = try run(model, mutants: 3, in: directory)
            #expect(statuses(executor) == [.crash, .survived, .survived])
            #expect(model.log == ["m0", "c", "m0", "c", "m1", "c", "m1", "m2"])
            #expect(executor.results[0]?.attempts == 2)
            #expect(executor.results[0]?.detail?.contains("confirmed") == true)
            #expect(executor.warnings.filter { $0.kind == "unconfirmedKill" }.map(\.key) == [ConfigJournalAndReportTests.mutant(1).key])
            // The warning names the test that failed in the crash
            #expect(executor.warnings.first { $0.kind == "unconfirmedKill" }?.message.contains("failed the tests once (LeakTests/testAudit()) and passed") == true)
            // Not with --confirm-kills none
            let old = Model()
            old.behaviours = [0: .crashesOnce]
            #expect(statuses(try run(old, mutants: 1, confirmation: .none, in: directory)) == [.crash])
        }
    }

    /// A first run that crashed without naming a test, and that passed when run again: the warning says that the test
    /// process crashed and what was read about it, not empty parentheses (#687). The verdict is as for any crash once.
    @Test func aCrashOnceThatNamesNoTestIsSaidInTheWarning() throws {
        try withTemporaryDirectory { directory in
            let model = Model()
            model.behaviours = [0: .crashesOnceNamingNoTest]
            let executor = try run(model, mutants: 1, in: directory)
            #expect(statuses(executor) == [.survived])
            let message = executor.warnings.first { $0.kind == "unconfirmedKill" }?.message ?? ""
            #expect(!message.contains("once ()"), "\(message)")
            #expect(message.contains("failed the tests once (the test process crashed: the process exited with an unexpected signal while 2 of its tests were running (a(), b())) and passed when run again"),
                    "\(message)")
        }
    }

    /// The words for a first run that named no failed test (#687), and the failed tests when it named some.
    @Test func theFirstFailureIsSaidWithoutATest() {
        #expect(MutantExecutor.firstFailureText(killedBy: ["A/a()", "A/b()"], incomplete: false, status: .crash, detail: "Crash: x") == "A/a(), A/b()")
        #expect(MutantExecutor.firstFailureText(killedBy: [], incomplete: false, status: .crash, detail: "crashed: the process exited with signal 11")
                == "the test process crashed: the process exited with signal 11")
        #expect(MutantExecutor.firstFailureText(killedBy: [], incomplete: false, status: .crash, detail: "Crash: the test host ended unexpectedly")
                == "the test process crashed: the test host ended unexpectedly")
        #expect(MutantExecutor.firstFailureText(killedBy: [], incomplete: false, status: .crash, detail: nil) == "the test process crashed")
        #expect(MutantExecutor.firstFailureText(killedBy: [], incomplete: false, status: .timeout, detail: "exceeded 60s") == "the tests timed out: exceeded 60s")
        #expect(MutantExecutor.firstFailureText(killedBy: [], incomplete: false, status: .killed, detail: "") == "no failed test is named")
        // Failed tests that are not named keep their own words
        #expect(MutantExecutor.firstFailureText(killedBy: [], incomplete: true, status: .killed, detail: "x") == "no failed test is named")
    }

    /// Workers that share one Mac: a test fails because two test processes run at the same time.
    @Test func detectionsSeenWhileWorkersShareADestinationAreRunAgainAlone() throws {
        try withTemporaryDirectory { directory in
            let model = Model()
            model.sharedDestination = true
            model.behaviours = Dictionary(uniqueKeysWithValues: (0..<8).map { ($0, Model.Behaviour.failsWhenNotAlone) })
            model.behaviours[7] = .fails
            let executor = try run(model, mutants: 8, workers: 3, in: directory)
            #expect(statuses(executor) == [.survived, .survived, .survived, .survived, .survived, .survived, .survived, .killed])
            #expect(executor.serialConfirmations >= 1)

            // With --confirm-kills none: the collisions are reported as detections
            let old = Model()
            old.sharedDestination = true
            old.behaviours = model.behaviours
            let unconfirmed = try run(old, mutants: 8, workers: 3, confirmation: .none, in: directory)
            #expect(statuses(unconfirmed).contains(.killed))
            #expect(statuses(unconfirmed).filter { $0 == .killed }.count > 1)
        }
    }

    /// Workers on one destination: a detection seen side by side says on the progress output that it will be run again
    /// alone, and its result there says it ran alone, while a result of the runs side by side names its worker.
    @Test func theProgressOutputSaysWhichRunsWereSideBySideAndWhichAlone() throws {
        try withTemporaryDirectory { directory in
            let model = Model()
            model.sharedDestination = true
            model.behaviours = [0: .fails, 1: .passes]
            let recorder = ProgressRecorder(heartbeat: .manual)
            let url = directory.appendingPathComponent("progress.jsonl")
            try recorder.open(url, append: false)
            let executor = try run(model, mutants: 2, workers: 2, progress: recorder, in: directory)
            recorder.finish(exitCode: 0)
            #expect(statuses(executor) == [.killed, .survived])
            let events = try ProgressRecorderTests.events(url)
            let messages = events.filter { $0["event"] as? String == "message" }.compactMap { $0["text"] as? String }
            #expect(messages.contains { $0.hasPrefix("#0 was detected (Killed) while 2 workers were running; it will be run again alone at the end") },
                    "\(messages)")
            let how = Dictionary(events.filter { $0["event"] as? String == "mutant" }.compactMap { event in
                (event["id"] as? Int).flatMap { id in (event["how"] as? String).map { (id, $0) } }
            }, uniquingKeysWith: { _, last in last })
            #expect(how[0]?.hasPrefix("alone") == true, "\(how)")
            #expect(how[1]?.hasPrefix("worker ") == true, "\(how)")
        }
    }

    /// Workers on one destination: the serial runs at the end start with a run without mutants on each worker they
    /// use (nothing is known about what the runs side by side left there), and a mutant set back because that worker
    /// was then given up is not counted towards `Schedule.serialPutBackLimit` (#466). Here the serial runs give up
    /// four workers in turn before the fifth gives the verdict.
    @Test func theSerialRunsCheckEachWorkerFirstAndDoNotCountItsDropAgainstTheMutant() throws {
        try withTemporaryDirectory { directory in
            let model = Model()
            model.sharedDestination = true
            model.behaviours = [0: .fails]
            model.breakInSerialRuns = [0, 1, 2, 3]
            let executor = try run(model, mutants: 3, workers: 5, in: directory)
            #expect(statuses(executor) == [.killed, .survived, .survived], "\(executor.results.mapValues { $0.detail ?? "" }) \(model.log)")
            #expect(executor.warnings.filter { $0.kind == "workerDropped" }.count == 4)
            // The serial runs: three failed runs without mutants on each worker given up, which runs no mutant there;
            // then the fifth worker is checked and runs mutant 0 (its second run in all)
            #expect(Array(model.log.suffix(14)) == ["c", "c", "c", "c@1", "c@1", "c@1", "c@2", "c@2", "c@2", "c@3", "c@3", "c@3", "c@4", "m0@4"], "\(model.log)")
            #expect(model.log.filter { $0.hasPrefix("m0") }.count == 2, "\(model.log)")
        }
    }

    /// A destination stops working in the middle of a run. It must not turn the rest of the queue into RunnerError.
    @Test func aWorkerThatStopsWorkingIsDroppedAndItsMutantRunElsewhere() throws {
        for confirmation in [KillConfirmation.auto, .none] {
            try withTemporaryDirectory { directory in
                let model = Model()
                model.behaviours = [3: .fails]
                let lock = NSLock()
                // Worker 1 passes its first run without mutants and then breaks
                final class Breaking: MutantRunning, @unchecked Sendable {
                    let model: Model
                    var controls = 0
                    let lock: NSLock
                    /// Worker 1's runs of mutants wait until worker 2 has started one: on a busy machine worker 2's
                    /// thread may start after worker 1 has taken every mutant, and it would never run one (#526).
                    let firstRun = NSCondition()
                    var worker2Ran = false
                    init(_ model: Model, _ lock: NSLock) { self.model = model; self.lock = lock }
                    func execute(_ mutant: Mutant, worker: Int, attempt: Int) throws -> (MutantObservation, log: String) {
                        firstRun.lock()
                        if worker == 1 {
                            worker2Ran = true
                            firstRun.broadcast()
                        } else {
                            // A limit, so that a worker 2 that never runs a mutant fails the test instead of hanging it:
                            // once it is reached, no run waits any more
                            let deadline = Date().addingTimeInterval(60)
                            while !worker2Ran {
                                if !firstRun.wait(until: deadline) { worker2Ran = true }
                            }
                        }
                        firstRun.unlock()
                        return try model.execute(mutant, worker: worker, attempt: attempt)
                    }
                    func control(worker: Int, only: [String]?) -> (passed: Bool, failed: [String], log: String, seconds: Double) {
                        let result = model.control(worker: worker, only: only)
                        if worker == 1 {
                            lock.lock()
                            controls += 1
                            if controls == 1 { model.lock.lock(); model.broken.insert(1); model.lock.unlock() }
                            lock.unlock()
                        }
                        return result
                    }
                }
                let runner = Breaking(model, lock)
                let xcode = XcodeOptions(container: [], scheme: "S", destination: "id=A", testPlan: nil, extraBuildArguments: [],
                                         extraTestArguments: [], onlyTesting: [], skipTesting: [], buildSettings: [])
                let config = RunConfiguration(root: directory, files: [], changedLines: nil, onlyKeys: [], xcode: xcode, prepareCommand: nil,
                                              workDirectory: directory.appendingPathComponent("work"))
                let journal = Journal(url: directory.appendingPathComponent("journal.jsonl"))
                try journal.start(fingerprint: "test")
                let invocation = Xcode(options: xcode, derivedData: directory)
                let executor = MutantExecutor(
                    inputs: .init(session: RunSession(config: config), config: config, journal: journal, xctestrun: directory.appendingPathComponent("none.xctestrun"),
                                  xcode: invocation, evidence: BaselineEvidence(testCount: 3, passedTests: 3, skippedTests: 0), selector: nil, timeout: 60,
                                  baselineTimeout: 60, shared: nil, switchCount: 12, confirmation: confirmation, sharedDestination: false, runner: runner),
                    workers: [0, 1].map { MutantExecutor.Worker(index: $0, xcode: invocation) })
                try executor.run(active: (0..<12).map { ConfigJournalAndReportTests.mutant($0) }, reached: Set(0..<12))
                journal.close()
                let results = (0..<12).map { executor.results[$0]?.status }
                #expect(results.allSatisfy { $0 == .survived || $0 == .killed }, "\(confirmation): \(results)")
                #expect(results[3] == .killed)
                #expect(executor.warnings.contains { $0.kind == "workerDropped" })
                #expect(executor.liveWorkers == [0])
                // The broken worker ran one mutant (twice, the usual retry) and was then checked and dropped
                #expect(model.log.filter { $0.hasPrefix("m") && $0.hasSuffix("@1") }.count == 2, "\(model.log)")
            }
        }
    }

    /// The tests never pass again without mutants on the only destination: the rest of the mutants gets no verdict.
    @Test func whenNoDestinationIsLeftTheRestIsNotJudged() throws {
        try withTemporaryDirectory { directory in
            final class Stuck: MutantRunning, @unchecked Sendable {
                func execute(_ mutant: Mutant, worker: Int, attempt: Int) throws -> (MutantObservation, log: String) {
                    let summary = TestSummary(result: "Failed", totalTestCount: 3, passedTests: 2, failedTests: 1, skippedTests: 0, expectedFailures: 0,
                                              failures: [.init(test: "T/t()", message: "failed")])
                    return (MutantObservation(key: mutant.key, id: mutant.id, attempt: attempt, exitStatus: 65, timedOut: false, summary: summary, activated: true,
                                              runnerErrorPattern: nil, durationSeconds: 0.1, timeoutSeconds: 60), "log")
                }
                func control(worker: Int, only: [String]?) -> (passed: Bool, failed: [String], log: String, seconds: Double) { (false, ["T/t()"], "log", 0.1) }
            }
            let xcode = XcodeOptions(container: [], scheme: "S", destination: "id=A", testPlan: nil, extraBuildArguments: [],
                                     extraTestArguments: [], onlyTesting: [], skipTesting: [], buildSettings: [])
            let config = RunConfiguration(root: directory, files: [], changedLines: nil, onlyKeys: [], xcode: xcode, prepareCommand: nil,
                                          workDirectory: directory.appendingPathComponent("work"))
            let journal = Journal(url: directory.appendingPathComponent("journal.jsonl"))
            try journal.start(fingerprint: "test")
            let invocation = Xcode(options: xcode, derivedData: directory)
            let executor = MutantExecutor(
                inputs: .init(session: RunSession(config: config), config: config, journal: journal, xctestrun: directory.appendingPathComponent("none.xctestrun"),
                              xcode: invocation, evidence: BaselineEvidence(testCount: 3, passedTests: 3, skippedTests: 0), selector: nil, timeout: 60,
                              baselineTimeout: 60, shared: nil, switchCount: 3, confirmation: .auto, sharedDestination: false, runner: Stuck()),
                workers: [MutantExecutor.Worker(index: 0, xcode: invocation)])
            try executor.run(active: (0..<3).map { ConfigJournalAndReportTests.mutant($0) }, reached: [0, 1, 2])
            journal.close()
            // The first failure came directly after the baseline and stands; nothing after it can be judged
            #expect((0..<3).map { executor.results[$0]?.status } == [.killed, .runnerError, .runnerError])
            #expect(executor.results[1]?.detail?.contains("no longer pass without mutants") == true)
            #expect(executor.warnings.contains { $0.kind == "stateLeak" })
            #expect(executor.warnings.contains { $0.kind == "workerDropped" })
            #expect(executor.pending.isEmpty)
        }
    }

    // MARK: --stop-when-gate-decided with results from before the executor (#373)

    /// What one run with `--stop-when-gate-decided` gave: the gate's decision as the executor took it, the runs that had
    /// been made by then, and the report and exit code that the run ends with.
    struct GateRun {
        var decision: String?
        /// The model's log when the gate was decided: what had run by then.
        var ranBeforeDecision: [String]?
        var report: RunReport
        var failures: [Gate.Failure]
        var log: [String]
        /// The executor's line about the decided gate, as it printed it.
        var progress: [String]
    }

    /// Mutants 0 ..< `count`: those in `settled` are in before the executor starts (as `--reuse` or a CompileError leaves
    /// them), the rest is given to the executor; of those, the ones in `resumed` take their verdict from the journal of
    /// the run being resumed (true: a test failed), and the others in `reached` run with `behaviours`. With `stop`, the
    /// gate is decided as the run goes; the decision is recorded and does not cut the run short, so that the report of
    /// the whole run is there to compare with. The report and the gates are made as `RunSession` and `run` make them
    /// for a run that the decision cut short: the mutants that had not run are left out. With `runStop`, nothing is
    /// recorded: the decision cuts short the session whose stop that is, as in the tool.
    private func gateRun(_ gate: Gate, count: Int, settled: [Int: MutantStatus], reached: Set<Int>, behaviours: [Int: Model.Behaviour],
                         resumed: [Int: Bool] = [:], resumedRunnerErrors: [Int: Int] = [:], accepted: Set<Int> = [], stop: Bool = true,
                         interruptedAlready: Bool = false, runStop: RunStop? = nil, in directory: URL) throws -> GateRun {
        let model = Model()
        model.behaviours = behaviours
        let xcode = XcodeOptions(container: [], scheme: "S", destination: "platform=macOS", testPlan: nil, extraBuildArguments: [],
                                 extraTestArguments: [], onlyTesting: [], skipTesting: [], buildSettings: [])
        var config = RunConfiguration(root: directory, files: [], changedLines: nil, onlyKeys: [], xcode: xcode, prepareCommand: nil,
                                      workDirectory: directory.appendingPathComponent("work"))
        config.stopWhenGateDecided = stop ? gate : nil
        config.resume = !resumed.isEmpty || !resumedRunnerErrors.isEmpty
        let mutants = (0..<count).map { ConfigJournalAndReportTests.mutant($0) }
        config.accepted = AcceptedFile(accepted: accepted.sorted().map { AcceptedFile.Entry(key: mutants[$0].key, reason: "known", location: nil, acceptedAt: "2026-12-01") })
        let before = settled.sorted { $0.key < $1.key }.map { id, status -> MutantResult in
            var result = MutantResult(mutant: mutants[id], status: status, killedBy: status == .killed ? ["T/t()"] : [], durationSeconds: nil, attempts: 0, detail: nil)
            if status == .killed { result.reused = true }
            return result
        }
        final class Decisions: @unchecked Sendable {
            let lock = NSLock()
            var first: (reason: String, log: [String])?
            var progress: [String] = []
        }
        let decisions = Decisions()
        let journal = Journal(url: directory.appendingPathComponent("journal-\(UUID().uuidString).jsonl"))
        try journal.start(fingerprint: "test")
        for (id, failed) in resumed.sorted(by: { $0.key < $1.key }) {
            let summary = TestSummary(result: failed ? "Failed" : "Passed", totalTestCount: 3, passedTests: failed ? 2 : 3, failedTests: failed ? 1 : 0,
                                      skippedTests: 0, expectedFailures: 0, failures: failed ? [.init(test: "T/t()", message: "failed")] : [])
            try journal.record(ConfigJournalAndReportTests.settled(MutantObservation(key: mutants[id].key, id: id, attempt: 1, exitStatus: failed ? 65 : 0,
                                                                                    timedOut: false, summary: summary, activated: true, runnerErrorPattern: nil,
                                                                                    durationSeconds: 0.1, timeoutSeconds: 60)))
        }
        // A mutant whose runs in the journal all ended as RunnerError (the simulator did not boot), as many times as given
        for (id, runs) in resumedRunnerErrors.sorted(by: { $0.key < $1.key }) {
            let observations = (1...runs).map { attempt in
                MutantObservation(key: mutants[id].key, id: id, attempt: attempt, exitStatus: 70, timedOut: false, summary: nil, activated: false,
                                  runnerErrorPattern: "Unable to boot", durationSeconds: 0.1, timeoutSeconds: 60)
            }
            let evidence = BaselineEvidence(testCount: 3, passedTests: 3, skippedTests: 0)
            let judged = Judgement.classify(observations[runs - 1], baseline: evidence)
            #expect(judged.status == .runnerError)
            try journal.record(SettledMutant(key: mutants[id].key, id: id, observations: observations, evidence: evidence, status: judged.status,
                                             killedBy: judged.killedBy, detail: judged.detail, durationSeconds: 0.1, attempts: runs, selectedTests: nil))
        }
        let invocation = Xcode(options: xcode, derivedData: directory)
        let record: @Sendable (String) -> Bool = { [model] reason in
            model.lock.lock()
            let log = model.log
            model.lock.unlock()
            decisions.lock.lock()
            defer { decisions.lock.unlock() }
            if decisions.first == nil { decisions.first = (reason, log) }
            // An interrupt that came first keeps the run's reason, as `RunStop.decideGate` does
            return !interruptedAlready
        }
        let executor = MutantExecutor(
            inputs: .init(session: RunSession(config: config, stop: runStop ?? RunStop()), config: config, journal: journal,
                          xctestrun: directory.appendingPathComponent("none.xctestrun"),
                          xcode: invocation, evidence: BaselineEvidence(testCount: 3, passedTests: 3, skippedTests: 0), selector: nil, timeout: 60,
                          baselineTimeout: 60, shared: nil, switchCount: count, confirmation: .auto, sharedDestination: false, runner: model,
                          settledBefore: before,
                          decideGate: runStop == nil ? record : nil,
                          gateProgress: MutantExecutor.ProgressSink { message in
                              decisions.lock.lock()
                              defer { decisions.lock.unlock() }
                              decisions.progress.append(message())
                          }),
            workers: [MutantExecutor.Worker(index: 0, xcode: invocation)])
        let settledIDs = Set(settled.keys)
        try executor.run(active: mutants.filter { !settledIDs.contains($0.id) }, reached: reached)
        journal.close()
        // The results as `RunSession` puts them together; with a decision, only those that were in when it was taken
        var results: [Int: MutantResult] = Dictionary(uniqueKeysWithValues: before.map { ($0.mutant.id, $0) })
        func ran(_ log: [String]) -> Set<Int> { Set(log.compactMap { $0.hasPrefix("m") ? Int($0.dropFirst()) : nil }) }
        let ranThen = decisions.first.map { ran($0.log) }
        let ranEver = ran(model.log)
        // What did not run (NotReached, resumed) was in before the decision
        for (id, result) in executor.results where ranThen == nil || !ranEver.contains(id) || ranThen?.contains(id) == true {
            results[id] = result
        }
        // Accepted gaps are reported as Accepted at the end
        for id in accepted where results[id]?.status.isUndetected == true { results[id]?.status = .accepted }
        var report = RunReport(scope: "files", root: directory.path, files: ["App/Cart.swift"], skippedFiles: [:], baseline: nil,
                               durations: RunDurations(), results: mutants.compactMap { results[$0.id] }, ignored: [], warnings: [])
        report.interrupted = decisions.first != nil && results.count < count
        report.pendingKeys = mutants.filter { results[$0.id] == nil }.map(\.key)
        report.resumedCount = executor.resumedCount
        return GateRun(decision: executor.gateDecision, ranBeforeDecision: decisions.first?.log, report: report,
                       failures: gate.evaluate(report), log: model.log, progress: decisions.progress)
    }

    /// Three Killed taken over from an earlier run, one NotReached, one to run: the score lies between 3/5 and 4/5, so
    /// `--fail-under 70` is open until the last mutant has run. The executor alone (1 NotReached, 1 to come) would have
    /// taken it for a failure before that run, and the report of the three reused and the NotReached would have passed.
    @Test func reusedKillsCountBeforeTheGateIsDecidedEarly() throws {
        for (behaviour, passes) in [(Model.Behaviour.passes, false), (.fails, true)] {
            try withTemporaryDirectory { directory in
                let reused: [Int: MutantStatus] = [0: .killed, 1: .killed, 2: .killed]
                let early = try gateRun(Gate(failUnder: 70), count: 5, settled: reused, reached: [4], behaviours: [4: behaviour], in: directory)
                let whole = try gateRun(Gate(failUnder: 70), count: 5, settled: reused, reached: [4], behaviours: [4: behaviour], stop: false, in: directory)
                // Not decided before mutant 4 ran: nothing is left to stop, so the gate is left to the end of the run
                #expect(early.ranBeforeDecision == nil, "\(behaviour): \(early.decision ?? "")")
                #expect(early.decision == nil)
                #expect(early.log.filter { $0.hasPrefix("m") } == ["m4"])
                // The same report and exit code as the run without early stopping
                #expect(early.report.pendingKeys.isEmpty && whole.report.pendingKeys.isEmpty)
                #expect(early.report.score == whole.report.score)
                #expect(early.report.score == (passes ? 0.8 : 0.6))
                #expect(early.failures == whole.failures)
                #expect(Gate.exit(of: early.failures)?.code == (passes ? nil : ExitCodes.belowThreshold))
            }
        }
    }

    /// Without a recorder, a decided gate cuts short the executor's own session (#383): its stop says why, the mutant
    /// after the decision is not run, and the stop of another session is left as it was.
    @Test func aDecidedGateCutsShortOnlyItsOwnRun() throws {
        try withTemporaryDirectory { directory in
            let own = RunStop()
            let other = RunStop()
            let run = try gateRun(Gate(failUnder: 70), count: 6, settled: [0: .killed, 1: .killed, 2: .killed], reached: [3, 4, 5],
                                  behaviours: [3: .passes, 4: .passes, 5: .fails], runStop: own, in: directory)
            #expect(run.decision?.hasPrefix("fails: --fail-under, the score cannot reach 70.0%") == true, "\(run.decision ?? "")")
            #expect(own.reason == run.decision.map { .gateDecided($0) })
            #expect(own.isStopped && !own.timeLimitReached)
            #expect(run.log.filter { $0.hasPrefix("m") } == ["m3", "m4"])
            #expect(run.report.pendingKeys == [ConfigJournalAndReportTests.mutant(5).key])
            #expect(run.progress.count == 1)
            #expect(other.reason == nil)
            // A run after it, in the same process, starts without a reason and runs every mutant
            let next = RunStop()
            let again = try gateRun(Gate(failUnder: 70), count: 6, settled: [0: .killed, 1: .killed, 2: .killed], reached: [3, 4, 5],
                                    behaviours: [3: .passes, 4: .passes, 5: .fails], stop: false, runStop: next, in: directory)
            #expect(next.reason == nil)
            #expect(again.log.filter { $0.hasPrefix("m") } == ["m3", "m4", "m5"])
            #expect(again.report.pendingKeys.isEmpty)
        }
    }

    /// The same population when the gate is decided while mutants are still to come: the reused Killed count, each once.
    @Test func aGateDecidedEarlyCountsWhatWasInBeforeTheExecutor() throws {
        try withTemporaryDirectory { directory in
            // 3 reused Killed, 3 to run (the first two survive). After two Survived: at most 4/6 = 66.7% < 70: decided as
            // failing, with mutant 5 not run. The executor alone would have decided after the first Survived (at most 2/3)
            let failing = try gateRun(Gate(failUnder: 70), count: 6, settled: [0: .killed, 1: .killed, 2: .killed], reached: [3, 4, 5],
                                      behaviours: [3: .passes, 4: .passes, 5: .fails], in: directory)
            #expect(failing.decision?.hasPrefix("fails: --fail-under, the score cannot reach 70.0% (at most 66.7% with 1 mutants still to come)") == true, "\(failing.decision ?? "")")
            #expect(failing.ranBeforeDecision == ["m3", "m4"])
            #expect(failing.report.pendingKeys == [ConfigJournalAndReportTests.mutant(5).key])
            #expect(failing.report.score == 0.6)
            #expect(Gate.exit(of: failing.failures)?.code == ExitCodes.belowThreshold)
            // A pass: 3 reused Killed and a Killed of the executor, 2 to come: at least 4/6 = 66.7% >= 60
            let passing = try gateRun(Gate(failUnder: 60), count: 6, settled: [0: .killed, 1: .killed, 2: .killed], reached: [3, 4, 5],
                                      behaviours: [3: .fails, 4: .passes, 5: .passes], in: directory)
            #expect(passing.decision?.hasPrefix("passes: --fail-under, the score stays at 60.0% or more (at least 66.7% with 2 mutants still to come)") == true, "\(passing.decision ?? "")")
            #expect(passing.ranBeforeDecision == ["m3"])
            #expect(passing.report.score == 1)
            #expect(passing.failures.isEmpty)
            // An exact threshold: 3 reused Killed, 1 Survived, 1 to come. At least 3/5 = 60%: passes at 60 at once
            let exact = try gateRun(Gate(failUnder: 60), count: 5, settled: [0: .killed, 1: .killed, 2: .killed, 3: .survived], reached: [4],
                                    behaviours: [4: .passes], in: directory)
            #expect(exact.decision?.hasPrefix("passes: --fail-under, the score stays at 60.0% or more (at least 60.0% with 1 mutants still to come)") == true, "\(exact.decision ?? "")")
            #expect(exact.ranBeforeDecision == [])
            // An accepted gap (here a NotReached) does not count: 3 of at most 4
            let accepted = try gateRun(Gate(failUnder: 75), count: 5, settled: [0: .killed, 1: .killed, 2: .killed], reached: [4],
                                       behaviours: [4: .passes], accepted: [3], in: directory)
            #expect(accepted.decision?.hasPrefix("passes: --fail-under, the score stays at 75.0% or more (at least 75.0% with 1 mutants still to come)") == true, "\(accepted.decision ?? "")")
            // Resumed and reused together: 2 reused Killed, from the journal 1 Killed and 1 Survived. The Killed of the
            // journal is run again after the others (#491), so 3 are to run. Open at first (at least 2/6, at most 5/6)
            // and after a Killed (at least 3/6); after the next Killed at least 4/6 = 66.7% >= 60, with 1 still to come
            // (the Killed of the journal). Without the reused Killed it would still be open (at least 2/4)
            let resumed = try gateRun(Gate(failUnder: 60), count: 6, settled: [0: .killed, 1: .killed], reached: [2, 3, 4, 5],
                                      behaviours: [2: .fails, 4: .fails, 5: .fails], resumed: [2: true, 3: false], in: directory)
            #expect(resumed.decision?.hasPrefix("passes: --fail-under, the score stays at 60.0% or more (at least 66.7% with 1 mutants still to come)") == true, "\(resumed.decision ?? "")")
            #expect(resumed.ranBeforeDecision == ["m4", "c", "m5"])
            #expect(resumed.report.resumedCount == 1)
            #expect(resumed.report.results.map(\.mutant.id) == [0, 1, 3, 4, 5])
            #expect(resumed.report.score == 0.8)
            #expect(resumed.failures.isEmpty)
            // --fail-on-survived: a gap that was in before the executor decides it before anything runs
            let survived = try gateRun(Gate(failOnSurvived: true), count: 3, settled: [0: .killed, 1: .survived], reached: [2],
                                       behaviours: [2: .fails], in: directory)
            #expect(survived.decision?.hasPrefix("fails: --fail-on-survived, App/Cart.swift:3 boundary is Survived") == true, "\(survived.decision ?? "")")
            #expect(survived.ranBeforeDecision == [])
        }
    }

    /// The line about a decided gate is printed once, by the executor that cut the run short; when the run was being
    /// interrupted already, the gate is decided all the same and the interrupt's line stands alone.
    @Test func theLineAboutADecidedGateComesFromTheRunItCutShort() throws {
        try withTemporaryDirectory { directory in
            for interrupted in [false, true] {
                let run = try gateRun(Gate(failUnder: 70), count: 6, settled: [0: .killed, 1: .killed, 2: .killed], reached: [3, 4, 5],
                                      behaviours: [3: .passes, 4: .passes, 5: .fails], interruptedAlready: interrupted, in: directory)
                let reason = try #require(run.decision)
                #expect(reason.hasPrefix("fails: --fail-under"))
                #expect(run.progress == (interrupted ? [] : [
                    "the gate's result is decided (\(reason)); stopping child processes and writing the results so far (--stop-when-gate-decided)",
                ]))
            }
        }
    }

    /// Everything was in before the executor (every reached mutant reused): nothing is left to run, so nothing is cut
    /// short, and the gate is the final report's.
    @Test func whenEverythingWasReusedTheGateIsLeftToTheEnd() throws {
        try withTemporaryDirectory { directory in
            let run = try gateRun(Gate(failUnder: 70), count: 4, settled: [0: .killed, 1: .killed, 2: .killed], reached: [], behaviours: [:], in: directory)
            #expect(run.decision == nil)
            #expect(run.log.isEmpty)
            #expect(run.report.score == 0.75)
            #expect(run.failures.isEmpty)
        }
    }
}

/// The survivor of the self-mutation of #399, run again before 0.23.0 (#551).
extension ExecutorTests {
    /// A resumed run takes over a RunnerError only when the journal holds two runs of the mutant that ended so: one
    /// alone may have been the simulator's, and the mutant runs again.
    @Test func aResumedRunRunsAgainAMutantWithASingleRunnerError() throws {
        try withTemporaryDirectory { directory in
            let run = try gateRun(Gate(failUnder: 0), count: 2, settled: [:], reached: [0, 1], behaviours: [0: .fails, 1: .fails],
                                  resumedRunnerErrors: [0: 1, 1: 2], stop: false, in: directory)
            #expect(run.log.contains("m0"))
            #expect(!run.log.contains("m1"))
            #expect(run.report.resumedCount == 1)
            #expect(run.report.results.map(\.status) == [.killed, .runnerError])
        }
    }
}
