import Foundation
@testable import MutatorCore
@testable import MutatorRunner
import Testing

/// Decisions of `MutantExecutor` that only runs with shared processes reach: the unit tests run the executor without
/// them (`shared: nil`), so these are tested where they are made.
@Suite("Decisions on the paths of shared processes")
struct SharedPathDecisionTests {
    private func m(_ id: Int) -> Mutant { ConfigJournalAndReportTests.mutant(id) }

    @Test func eachAssignmentGetsItsRun() {
        #expect(MutantExecutor.route(.shared([m(0), m(1)])).route == .shared([0, 1]))
        #expect(MutantExecutor.route(.confirm(m(2))).route == .confirm(2))
        // While shared processes are paused, their runs alone show whether sharing pays again; other runs alone do not
        #expect(MutantExecutor.route(.paused(m(3), sentBackBeforePause: false)).route == .alone(3, note: "shared processes are paused", paused: true))
        #expect(MutantExecutor.route(.alone(m(4), note: "n")).route == .alone(4, note: "n", paused: false))
        // A recheck goes to a new process when one can be started, and otherwise runs alone under xcodebuild
        #expect(MutantExecutor.route(.recheck(m(5), direct: true)).route == .confirm(5))
        #expect(MutantExecutor.route(.recheck(m(6), direct: false)).route == .alone(6, note: MutantExecutor.recheckNote, paused: false))
    }

    @Test func theEstimateCountsEachMutantLeftOnce() {
        let waiting = (recheck: 1, confirm: 2, alone: 3)
        // Each queue counts at most what is left after the queues before it
        let full = MutantExecutor.waitingCounts(total: 8, executed: 3, waiting: (recheck: 1, confirm: 1, alone: 10), sharedGiven: true, directOnly: false)
        #expect(full == (shared: 0, confirm: 1, alone: 3, recheck: 1))
        let some = MutantExecutor.waitingCounts(total: 12, executed: 2, waiting: waiting, sharedGiven: true, directOnly: false)
        #expect(some == (shared: 4, confirm: 2, alone: 3, recheck: 1))
        // Without shared processes, or once they were given up for processes started by the tool, everything but the
        // rechecks runs alone
        let none = (shared: 0, confirm: 2, alone: 9, recheck: 1)
        #expect(MutantExecutor.waitingCounts(total: 12, executed: 2, waiting: waiting, sharedGiven: false, directOnly: false) == none)
        #expect(MutantExecutor.waitingCounts(total: 12, executed: 2, waiting: waiting, sharedGiven: true, directOnly: true) == none)
        #expect(MutantExecutor.waitingCounts(total: 12, executed: 2, waiting: waiting, sharedGiven: false, directOnly: true) == none)
        // Nothing is left once every mutant has a result, even if more results than mutants were counted
        let done = MutantExecutor.waitingCounts(total: 4, executed: 5, waiting: waiting, sharedGiven: true, directOnly: false)
        #expect(done == (shared: 0, confirm: 0, alone: 0, recheck: 0))
    }

    @Test func theEstimateDividesByTheWorkersStillWorking() {
        #expect(MutantExecutor.estimateWorkers(live: 2, dropped: 0) == 2)
        #expect(MutantExecutor.estimateWorkers(live: 3, dropped: 1) == 2)
        #expect(MutantExecutor.estimateWorkers(live: 2, dropped: 2) == 1)
    }

    @Test func theProgressLineSaysHowAMutantRanAlone() {
        func lastRun(direct: Bool?) -> MutantObservation {
            var observation = MutantObservation(key: m(0).key, id: 0, attempt: 1, exitStatus: 0, timedOut: false, summary: nil, activated: true,
                                                runnerErrorPattern: nil, durationSeconds: 0.1, timeoutSeconds: 60)
            observation.directLaunch = direct
            return observation
        }
        func how(workers: Int = 1, parallel: Bool = true, directOnly: Bool = false, lastRunDirect: Bool? = false, note: String? = nil) -> String {
            MutantExecutor.aloneHow(workers: workers, parallelPhase: parallel, worker: 1, directOnly: directOnly,
                                    lastRun: lastRunDirect.map { lastRun(direct: $0) }, note: note)
        }
        #expect(how(workers: 2) == "worker 2")
        #expect(how(workers: 1) == "alone")
        #expect(how(workers: 2, parallel: false) == "alone")
        #expect(how(directOnly: true, lastRunDirect: true) == "started by the tool")
        // A run under xcodebuild after one started by the tool, a run that does not say, no run, and a process started
        // by the tool for a session
        #expect(how(directOnly: true, lastRunDirect: false) == "alone")
        #expect(MutantExecutor.aloneHow(workers: 1, parallelPhase: true, worker: 0, directOnly: true, lastRun: lastRun(direct: nil), note: nil) == "alone")
        #expect(how(directOnly: true, lastRunDirect: nil) == "alone")
        #expect(how(directOnly: false, lastRunDirect: true) == "alone")
        #expect(how(note: "n") == "alone: n")
    }

    /// A note about a provisional result names the workers only when several ran side by side: with one worker a
    /// Timeout is run again at the end too (#656), and "while 1 workers were running" would say nothing true.
    @Test func theNoteOfAProvisionalResultNamesSeveralWorkersOnly() {
        #expect(MutantExecutor.whileWorkers(1) == "")
        #expect(MutantExecutor.whileWorkers(2) == " while 2 workers were running")
        #expect(MutantExecutor.whileWorkers(3) == " while 3 workers were running")
    }

    private func executor(workers: Int, confirmation: KillConfirmation, in directory: URL, shared: SharedProcess.Setup? = nil,
                          recorder: ProgressRecorder = .process) throws -> MutantExecutor {
        let xcode = XcodeOptions(container: [], scheme: "S", destination: "platform=macOS", testPlan: nil, extraBuildArguments: [],
                                 extraTestArguments: [], onlyTesting: [], skipTesting: [], buildSettings: [])
        let config = RunConfiguration(root: directory, files: [], changedLines: nil, onlyKeys: [], xcode: xcode, prepareCommand: nil,
                                      workDirectory: directory.appendingPathComponent("work"))
        let journal = Journal(url: directory.appendingPathComponent("journal.jsonl"))
        try journal.start(fingerprint: "test")
        let project = ControlRunTests.Project()
        let invocation = Xcode(options: xcode, derivedData: directory)
        return MutantExecutor(
            inputs: .init(session: RunSession(config: config, stop: project.stop, progress: recorder), config: config, journal: journal, xctestrun: directory.appendingPathComponent("none.xctestrun"),
                          xcode: invocation, evidence: BaselineEvidence(testCount: 4, passedTests: 4, skippedTests: 0), selector: project.selector, timeout: 60,
                          baselineTimeout: 60, shared: shared, switchCount: 1, confirmation: confirmation, restore: nil, sharedDestination: false,
                          recheckSurvivors: false, runner: project, leftovers: nil, cleanupProgress: nil),
            workers: (0..<workers).map { MutantExecutor.Worker(index: $0, xcode: invocation) })
    }

    /// A detection that a shared process gives while workers run side by side is decided by a run alone at the end when
    /// detections are confirmed one at a time (`--confirm-kills all`); outside that, it stands.
    @Test func aProvisionalDetectionIsDeferredToTheSerialRuns() throws {
        try withTemporaryDirectory { directory in
            let two = try executor(workers: 2, confirmation: .all, in: directory)
            #expect(two.conclude(m(0), status: .killed, selected: ["A"], provisional: true, note: nil) == .deferred)
            #expect(two.conclude(m(1), status: .killed, selected: ["A"], provisional: false, note: nil) == .settle)
            let other = directory.appendingPathComponent("one")
            try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
            let one = try executor(workers: 1, confirmation: .all, in: other)
            #expect(one.conclude(m(2), status: .killed, selected: ["A"], provisional: true, note: nil) == .settle)
        }
    }

    /// Only a run alone (also one while shared processes are paused) decides again whether a mutant that a paused unit
    /// left keeps its narrowed tests.
    @Test func runsAloneAreTheTakesThatDecideTheNarrowingOfAPausedUnitsMutant() {
        #expect(MutantExecutor.takenAlone(.alone(m(1), note: nil))?.id == 1)
        #expect(MutantExecutor.takenAlone(.paused(m(2), sentBackBeforePause: false))?.id == 2)
        #expect(MutantExecutor.takenAlone(.shared([m(3)])) == nil)
        #expect(MutantExecutor.takenAlone(.confirm(m(4))) == nil)
        #expect(MutantExecutor.takenAlone(.recheck(m(5), direct: false)) == nil)
        #expect(MutantExecutor.takenAlone(nil) == nil)
    }

    /// A run alone that paused units left to every test is marked unnarrowed when a worker takes it; one whose reach is
    /// even or as planned, or that paused units did not leave, is not; nor is anything but a run alone (#616).
    @Test func aTakeMarksUnnarrowedWhatPausedUnitsLeftToEveryTest() {
        let reach: [Int: MutantExecutor.PausedRunReach] = [1: .all, 2: .all, 3: .even, 4: .asPlanned, 6: .all]
        let pausedReach: (Mutant) -> MutantExecutor.PausedRunReach? = { reach[$0.id] }
        #expect(MutantExecutor.unnarrowedOnTake(.alone(m(1), note: nil), pausedReach: pausedReach) == 1)
        #expect(MutantExecutor.unnarrowedOnTake(.paused(m(2), sentBackBeforePause: false), pausedReach: pausedReach) == 2)
        #expect(MutantExecutor.unnarrowedOnTake(.alone(m(3), note: nil), pausedReach: pausedReach) == nil)
        #expect(MutantExecutor.unnarrowedOnTake(.alone(m(4), note: nil), pausedReach: pausedReach) == nil)
        #expect(MutantExecutor.unnarrowedOnTake(.alone(m(5), note: nil), pausedReach: pausedReach) == nil)
        #expect(MutantExecutor.unnarrowedOnTake(.shared([m(6)]), pausedReach: pausedReach) == nil)
        #expect(MutantExecutor.unnarrowedOnTake(nil, pausedReach: pausedReach) == nil)
    }

    /// For the estimate of the time left, a mutant waiting for a run alone runs against the whole selection when its
    /// tests are not narrowed, or when paused units left it to every test, before a worker takes it (#616).
    @Test func theEstimateCountsWhatPausedUnitsLeftToEveryTestAsAWholeSelectionRun() {
        #expect(MutantExecutor.runsAgainstWhole(narrowed: false, pausedReach: nil))
        #expect(MutantExecutor.runsAgainstWhole(narrowed: false, pausedReach: .asPlanned))
        #expect(MutantExecutor.runsAgainstWhole(narrowed: true, pausedReach: .all))
        #expect(!MutantExecutor.runsAgainstWhole(narrowed: true, pausedReach: nil))
        #expect(!MutantExecutor.runsAgainstWhole(narrowed: true, pausedReach: .even))
        #expect(!MutantExecutor.runsAgainstWhole(narrowed: true, pausedReach: .asPlanned))
    }

    /// A run alone during a pause counts once for the units it was taken for: Killed as a gain, Crash or Timeout as a
    /// loss, other results not at all; a run that was not taken during a pause does not count.
    @Test func aRunAloneDuringAPauseCountsOnceForTheUnitsItWasTakenFor() throws {
        try withTemporaryDirectory { directory in
            let executor = try executor(workers: 1, confirmation: .auto, in: directory)
            let xcode = XcodeOptions(container: [], scheme: "S", destination: "platform=macOS", testPlan: nil, extraBuildArguments: [],
                                     extraTestArguments: [], onlyTesting: [], skipTesting: [], buildSettings: [])
            let worker = MutantExecutor.Worker(index: 0, xcode: Xcode(options: xcode, derivedData: directory))
            executor.notePausedAlone(m(0), status: .killed, worker: worker)
            #expect(executor.pauseTrace.isEmpty)
            executor.notePausedTake(1, owing: [0], othersShared: false)
            executor.notePausedAlone(m(1), status: .killed, worker: worker)
            #expect(executor.pauseTrace.map(\.kind) == [.aloneDetected])
            // Counted once: a second result of the same run says nothing more
            executor.notePausedAlone(m(1), status: .crash, worker: worker)
            #expect(executor.pauseTrace.count == 1)
            for (id, status) in [(2, MutantStatus.crash), (3, .timeout), (4, .survived)] {
                executor.notePausedTake(id, owing: [0], othersShared: false)
                executor.notePausedAlone(m(id), status: status, worker: worker)
            }
            #expect(executor.pauseTrace.map(\.kind) == [.aloneDetected, .aloneLost, .aloneLost])
            #expect(executor.pauseTrace.allSatisfy { $0.unit == 0 })
        }
    }

    /// The note of a run alone during a pause is the one that names the paused units; other runs keep theirs.
    @Test func aRunAloneDuringAPauseSaysWhichUnitsWerePaused() {
        #expect(MutantExecutor.aloneNote("n", paused: true, pausedNote: "paused") == "paused")
        #expect(MutantExecutor.aloneNote("n", paused: false, pausedNote: "paused") == "n")
        #expect(MutantExecutor.aloneNote(nil, paused: false, pausedNote: "paused") == nil)
    }

    /// With two units, a unit whose runs alone crash is paused while the other goes on, and the progress output says
    /// so once; nothing waits everywhere while the other unit's test count is known.
    @Test func aUnitPausedByItsRunsAloneIsNamedInTheProgress() throws {
        try withTemporaryDirectory { directory in
            let printed = ProgressRecorderTests.Printed()
            let recorder = ProgressRecorderTests.recorder(ProgressRecorderTests.Clock(), printed)
            let setup = UnitsAndDirectLaunchTests.setup([UnitsAndDirectLaunchTests.target("A", configuration: nil),
                                                         UnitsAndDirectLaunchTests.target("B", configuration: nil)], expectedTests: 4)
            let executor = try executor(workers: 1, confirmation: .auto, in: directory, shared: setup, recorder: recorder)
            #expect(!executor.sharingPausedEverywhere)
            executor.unitTests = [0: 2, 1: 2]
            let xcode = XcodeOptions(container: [], scheme: "S", destination: "platform=macOS", testPlan: nil, extraBuildArguments: [],
                                     extraTestArguments: [], onlyTesting: [], skipTesting: [], buildSettings: [])
            let worker = MutantExecutor.Worker(index: 0, xcode: Xcode(options: xcode, derivedData: directory))
            for id in 0..<3 {
                executor.notePausedTake(id, owing: [1], othersShared: true)
                executor.notePausedAlone(m(id), status: .crash, worker: worker)
            }
            #expect(!executor.sharingPausedEverywhere)
            let paused = printed.lines.filter { $0.contains("shared processes of B are paused") }
            #expect(paused.count == 1, "\(printed.lines)")
            #expect(!printed.lines.contains { $0.contains("shared processes of A") })
            // Runs alone that are Killed turn the balance: the unit runs shared processes again, said once, after the pause
            #expect(!printed.lines.contains { $0.contains("run again") }, "\(printed.lines)")
            for id in 3..<6 {
                executor.notePausedTake(id, owing: [1], othersShared: true)
                executor.notePausedAlone(m(id), status: .killed, worker: worker)
            }
            let again = printed.lines.filter { $0.contains("shared processes of B run again") }
            #expect(again.count == 1, "\(printed.lines)")
            #expect(printed.lines.firstIndex { $0.contains("shared processes of B are paused") }! < printed.lines.firstIndex { $0.contains("shared processes of B run again") }!)
            #expect(!printed.lines.contains { $0.contains("shared processes of A") })
        }
    }

    /// With one unit, its pause is the pause of the whole run, and so is the end of it: no line names the unit.
    @Test func theOneUnitOfARunIsNotNamedWhenItIsPausedOrRunsSharedProcessesAgain() throws {
        try withTemporaryDirectory { directory in
            let printed = ProgressRecorderTests.Printed()
            let recorder = ProgressRecorderTests.recorder(ProgressRecorderTests.Clock(), printed)
            let setup = UnitsAndDirectLaunchTests.setup([UnitsAndDirectLaunchTests.target("A", configuration: nil)], expectedTests: 2)
            let executor = try executor(workers: 1, confirmation: .auto, in: directory, shared: setup, recorder: recorder)
            executor.unitTests = [0: 2]
            let xcode = XcodeOptions(container: [], scheme: "S", destination: "platform=macOS", testPlan: nil, extraBuildArguments: [],
                                     extraTestArguments: [], onlyTesting: [], skipTesting: [], buildSettings: [])
            let worker = MutantExecutor.Worker(index: 0, xcode: Xcode(options: xcode, derivedData: directory))
            func alone(_ ids: Range<Int>, _ status: MutantStatus) {
                for id in ids {
                    executor.notePausedTake(id, owing: [0], othersShared: false)
                    executor.notePausedAlone(m(id), status: status, worker: worker)
                }
            }
            // Paused, and then running shared processes again
            alone(0..<3, .crash)
            #expect(executor.sharingPausedEverywhere)
            alone(3..<6, .killed)
            #expect(!executor.sharingPausedEverywhere)
            #expect(!printed.lines.contains { $0.contains("shared processes of") }, "\(printed.lines)")
        }
    }

    /// Direct launch is given up through a shared process only when one ends that way; before that, a warning that
    /// direct launch is unavailable for another reason is kept when shared processes turn out unusable.
    @Test func noSharedProcessHasGivenUpDirectLaunchAtTheStart() throws {
        try withTemporaryDirectory { directory in
            let fresh = try executor(workers: 1, confirmation: .auto, in: directory)
            #expect(fresh.directGivenUpBySession == false)
        }
    }
}
