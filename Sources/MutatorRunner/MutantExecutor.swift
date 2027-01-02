import Foundation
import MutatorCore

/// Runs the reached mutants: on one or several workers (one test destination each), in shared processes where that
/// is enabled and possible, and alone otherwise.
///
/// The order of work on each worker:
/// 1. A worker other than the first runs the tests once without mutants on its destination (the first launch on a
///    simulator installs the host app, which must not count against a mutant's timeout). If that run fails or runs
///    a different number of tests, the worker takes no work.
/// 2. While mutants wait for a shared process, the worker takes a share of them and runs them through every unit
///    (test-plan configuration × test target), one process per unit and more after a process was lost.
/// 3. Mutants whose tests passed there are run once more, each in a new process that the tool starts itself
///    (`SharedProcess.DirectLaunch`); only a pass with the expected number of tests and the record of the switch
///    being active counts, and it means Survived.
/// 4. Then it runs, one `xcodebuild` invocation per mutant, whatever is left: what a shared process could not
///    settle and what did not pass in step 3.
///
/// Shared processes are paused while they lose more than they gain, per unit (`SharingPause`): a mutant that crashes
/// the process or hangs it costs a new launch, a mutant that is killed there saves one. Over the last twelve of these
/// two kinds of outcome of a unit, when the losses are three or more and outnumber the gains, the unit runs no shared
/// processes until the balance has turned. The other units go on: a mutant that a paused unit reaches is Killed when
/// another unit detects it, and otherwise runs alone, one at a time. When every unit is paused, the next mutants run
/// alone, one by one.
///
/// A Timeout is provisional, with one worker as with several: the mutant is run once more after every other mutant has
/// had its run, alone on the first destination, and that result is the one reported (a destination that shares the CPU
/// with others, or a machine that something outside the run loads, is slower, and a Timeout counts as detected; #656).
/// How the executor runs the tests. The default (nil in `MutantExecutor.Inputs`) is `xcodebuild`; the tool's own tests
/// put a model of a project in its place, to exercise the order of runs without a build.
protocol MutantRunning: Sendable {
    /// One run of the tests with `mutant` on, on the destination of worker `worker`.
    func execute(_ mutant: Mutant, worker: Int, attempt: Int) throws -> (MutantObservation, log: String)
    /// The same, told the suites that the executor selected for the run (nil: the whole selection). The default
    /// ignores them.
    func execute(_ mutant: Mutant, worker: Int, attempt: Int, selected: [String]?) throws -> (MutantObservation, log: String)
    /// One run of the tests without mutants on that destination: the suites of `only`, or the whole selection (nil).
    func control(worker: Int, only: [String]?) -> (passed: Bool, failed: [String], log: String, seconds: Double)
    /// How the executor reads a run without mutants of this runner that did not pass and named no failed test.
    /// False (the default): what a model says is taken as it is, so such a run shows a failed test. True: as a run of
    /// `xcodebuild` is read, where such a run is a process that ended without a result.
    var readsLikeXcodebuild: Bool { get }
}

extension MutantRunning {
    var readsLikeXcodebuild: Bool { false }
    func execute(_ mutant: Mutant, worker: Int, attempt: Int, selected: [String]?) throws -> (MutantObservation, log: String) {
        try execute(mutant, worker: worker, attempt: attempt)
    }
}

final class MutantExecutor: @unchecked Sendable {
    struct Worker {
        var index: Int
        var xcode: Xcode
    }

    struct Inputs {
        var session: RunSession
        var config: RunConfiguration
        var journal: Journal
        var xctestrun: URL
        /// The first destination's invocation (test selection applied).
        var xcode: Xcode
        var evidence: BaselineEvidence
        var selector: ReachSelector?
        var timeout: Double
        /// Timeouts of runs whose tests are narrowed; nil: every run gets `timeout`.
        var timeouts: TimeoutPolicy?
        var baselineTimeout: Double
        var shared: SharedProcess.Setup?
        var switchCount: Int
        /// `--confirm-kills`.
        var confirmation = KillConfirmation.auto
        /// `--confirm-kills restore`: the snapshot of the destination taken before the baseline (one worker only).
        var restore: (any DestinationRestoring)? = nil
        /// Several workers run on one destination (a Mac): their test processes can collide with each other.
        var sharedDestination = false
        /// With `--select-tests reach`, unless `--no-recheck-survivors`: a mutant that survives its narrowed tests is
        /// run once more against the whole selection.
        var recheckSurvivors = false
        /// Replaces `xcodebuild` (tests of the tool).
        var runner: (any MutantRunning)?
        /// False with `--launch-directly`: `shared` holds the tool's driver, but no shared process is started; each
        /// mutant runs in a process of its own, started by the tool where it can be.
        var sharedSessions = true
        /// `--reuse`: the tests that detected each mutant (by stable key) in the run that the store keeps.
        var earlierKillers: [String: [String]] = [:]
        /// The files of the work copy after the baseline: what tests leave there later is removed after a run
        /// without mutants that does not pass (one worker only), and named in the warnings.
        var leftovers: WorkCopyLeftovers? = nil
        /// Where the lines about the work copy's cleanup and about state left behind go (`removeLeftovers`,
        /// `warnStateLeft`, `warnPossibleStateLeft`). nil prints them with the session's recorder; the tool's tests give
        /// an executor a sink of their own that records them, because the printed lines are silent in tests.
        var cleanupProgress: ProgressSink? = nil
        /// The results that were in before the executor started and that it does not run (`--reuse`: Killed taken
        /// over from an earlier run). They count for `--stop-when-gate-decided` as the final report counts them; the
        /// progress, the workers and the times are of the mutants that run.
        var settledBefore: [MutantResult] = []
        /// What a decided gate does; nil cuts the run short (the stop of `session`). The tool's tests may record the
        /// decision instead. Returns false when the run was being cut short already.
        var decideGate: (@Sendable (String) -> Bool)? = nil
        /// Where the line about a decided gate goes: nil prints it with the session's recorder; the tool's tests record it.
        var gateProgress: ProgressSink? = nil
    }

    /// Where some of the executor's progress lines go.
    ///
    /// `emit` receives the line unformatted: the sink formats it when it needs it. It is called with or without the
    /// executor's lock held, from any worker's thread, so it must be thread-safe and must not call into the executor.
    struct ProgressSink: Sendable {
        let emit: @Sendable (_ message: () -> String) -> Void

        /// Prints with `recorder`, as every other progress line of the run.
        static func printing(to recorder: ProgressRecorder) -> ProgressSink { ProgressSink { recorder.print($0()) } }
    }

    /// A progress line, to the recorder of the executor's session.
    private func progress(_ message: String) {
        inputs.session.recorder.print(message)
    }

    /// A line about the work copy's cleanup or about state left behind, to `Inputs.cleanupProgress`.
    private func cleanupProgress(_ message: @autoclosure () -> String) {
        (inputs.cleanupProgress ?? .printing(to: inputs.session.recorder)).emit(message)
    }

    private let inputs: Inputs
    /// Whether the run has been cut short (a signal, the time limit, a decided gate): the stop of the executor's session.
    private var runStop: RunStop { inputs.session.stop }
    #if DEBUG
    // The simulator comparison must exercise both workers even when installing the
    // second host takes longer than processing the entire queue on the first.
    private let comparisonStart = ProcessInfo.processInfo.environment["XCMUTATE_TEST_WAIT_FOR_WORKERS"] == "1"
        ? DispatchGroup() : nil
    #endif
    private let workers: [Worker]
    /// The number of workers (destinations) that the mutant phase started with.
    var workerCount: Int { workers.count }
    /// When a worker was dropped while the workers ran side by side.
    private var dropTimes: [Int: Date] = [:]
    /// With several workers: the breakdown and the runs without mutants as they stood when the workers were done, how
    /// long they had run side by side, and the time the workers were there for (less than workers × that time when
    /// some were dropped). What comes after (the provisional results run again alone) is serial.
    private(set) var parallelSpan: (breakdown: Breakdown, controlSeconds: Double, seconds: Double, workerSeconds: Double)?
    private let lock = NSLock()

    // State (guarded by `lock`)
    private(set) var results: [Int: MutantResult] = [:]
    /// The keys that end without a verdict (the run was cut short).
    var pending: [String] { schedule.pending }
    /// (Settable for the tests of `warnStateLeft`, which add a warning of another kind for a mutant.)
    var warnings: [RunWarning] = []
    private(set) var resumedCount = 0
    /// The mutants whose results were taken over from the journal of the earlier run (`--resume`), not run here.
    private(set) var resumedIDs: Set<Int> = []
    /// The detections of the earlier run that this run runs again (#491).
    private var rerunIDs: Set<Int> = []
    private(set) var narrowedCount = 0
    private(set) var unnarrowedCount = 0
    /// Of `unnarrowedCount`: mutants whose reaching suites are all the suites of the selection.
    private(set) var allSuitesCount = 0
    private(set) var executedCount = 0
    /// The counters of the mutant phase (#472): each counts runs or settled mutants, as `PhaseLedger` says.
    private var ledger = PhaseLedger()
    /// Runs: the time of every run of a mutant, summed over workers.
    var mutantSeconds: Double { ledger.mutantSeconds }
    /// Settled mutants: verdicts that came from a shared process with the mutant detected.
    var sharedKilled: Int { ledger.sharedKilled }
    /// Settled mutants: of `sharedKilled`, mutants that a unit could not run in its shared process (switch evaluated
    /// before the tests or unequally often) and that another unit detected; without that detection they would have run
    /// alone against all tests.
    var killedInsteadOfAlone: Int { ledger.killedInsteadOfAlone }
    /// Runs: runs in a shared process in which the mutant's tests passed (each mutant at most once).
    var sharedSurvived: Int { ledger.sharedPasses }
    /// Settled mutants: of `sharedKilled`, mutants that a paused unit reaches and that another unit detected while it
    /// was paused (#494); without that detection they would have run alone.
    var killedWhilePaused: Int { ledger.killedWhilePaused }
    private(set) var sharedProcesses = 0
    private(set) var sharedSeconds = 0.0
    /// Runs: runs of a mutant in a process of its own.
    var aloneCount: Int { ledger.aloneRuns }
    /// Settled mutants: verdicts that came from a pass in a new process started by the tool, after a pass in a shared
    /// process.
    var confirmedDirectly: Int { ledger.confirmedDirectly }
    /// Shared processes that the tool started itself, without `xcodebuild`.
    private(set) var directSessions = 0
    /// Mutants that were run alone because shared processes were paused.
    var pausedCount: Int { schedule.pausedCount }
    private(set) var sharedUnusable: String?
    /// Why the tool stopped starting test hosts itself (nil while it does, or when it never did).
    private(set) var directUnusable: String?
    /// `--launch-directly`: how the runs in processes started by the tool went (nil without the option).
    private(set) var launchDirectly: RunDurations.LaunchDirectlyStatistics?
    /// `--launch-directly`: runs in a row in processes started by the tool that ended without a result, per worker
    /// (another worker's runs between them say nothing about this worker's simulator).
    struct LaunchLosses {
        private var consecutive: [Int: Int] = [:]

        /// Counts the run of `worker` that ended with `fallback`; true at the third run in a row without a result.
        mutating func shouldDisable(worker: Int, fallback: String?) -> Bool {
            if Self.isLoss(fallback) {
                consecutive[worker, default: 0] += 1
            } else {
                consecutive[worker] = 0
            }
            return consecutive[worker, default: 0] >= 3
        }

        /// A process that ended without a result: a crash, a hang or a launch that failed.
        static func isLoss(_ fallback: String?) -> Bool { fallback == "no result" || fallback == "timeout" }

        /// Whether the process that ended without a result counts against the destination, after the run under
        /// xcodebuild gave `status`: not when the mutant crashed or hung there as well (it is the mutant's doing).
        /// `hostEnded`: xcodebuild's host ended unexpectedly in that run, whatever the verdict (a test that failed
        /// before the crash makes it a Killed; one before the switch was evaluated, a RunnerError). The mutant crashes
        /// the host there too, maybe after another test than in the driver's run: not counted either.
        static func counts(after status: MutantStatus, hostEnded: Bool = false) -> Bool { status != .crash && status != .timeout && !hostEnded }
    }

    /// Call after the run under xcodebuild that followed a process started by the tool that ended without a result.
    /// At the third such loss in a row on `worker`: with `--launch-directly`, the worker leaves its runs to
    /// xcodebuild; with shared processes, only its runs stopped at the first failing test (`launchFirstFailuresByXcodebuild`).
    private func settleLostLaunch(_ worker: Worker, reason: String, status: MutantStatus, hostEnded: Bool) {
        guard LaunchLosses.counts(after: status, hostEnded: hostEnded), !runStop.isStopped else { return }
        locked {
            guard launchLosses.shouldDisable(worker: worker.index, fallback: "no result") else { return }
            if directOnly { disableDirectLaunch(worker, reason: reason) } else { launchFirstFailuresByXcodebuild(worker, reason: reason) }
        }
    }
    private var launchLosses = LaunchLosses()
    /// With shared processes: workers whose runs stopped at the first failing test are launched by xcodebuild, after
    /// three such runs in a row in processes that the tool started ended without a result (#529).
    private var firstFailureByXcodebuild: Set<Int> = []

    /// Who starts the process of a run stopped at its first failing test: the tool with `--launch-directly`; with
    /// shared processes, whoever starts them, unless the worker's own runs of this kind were lost too often.
    static func firstFailureLauncher(directOnly: Bool, sessionLauncher: SharedProcess.Launcher, byXcodebuild: Bool) -> SharedProcess.Launcher {
        if directOnly { return .direct }
        return byXcodebuild ? .xcodebuild : sessionLauncher
    }

    /// What a run stopped at its first failing test, with shared processes, says about whether `launchLosses` should
    /// count: nil when the tool did not start its process (xcodebuild did); true when that process ended without a
    /// result (it did not launch, crashed or hung), settled by the run under xcodebuild that follows; false when it
    /// gave a result, which shows that the destination still takes such hosts. Only these runs count: a shared process
    /// that gives results says nothing about them, and the switch (`launchFirstFailuresByXcodebuild`) is about them alone.
    static func firstFailureLoss(launcher: SharedProcess.Launcher, noResult: Bool) -> Bool? {
        launcher == .direct ? noResult : nil
    }

    /// With shared processes: counts a run stopped at its first failing test (`firstFailureLoss`). A loss is not counted
    /// here but handed on in `lost`, for `settleLostLaunch` once the run under xcodebuild has said whether the mutant
    /// crashes or hangs there too; a run with a result breaks the worker's series.
    private func countFirstFailureLaunch(_ worker: Worker, launcher: SharedProcess.Launcher, noResult: Bool, outcome: SharedProcess.SessionResult,
                                         lost: inout String?) {
        guard !directOnly, let loss = Self.firstFailureLoss(launcher: launcher, noResult: noResult) else { return }
        if loss {
            lost = "three runs in a row of a mutant against all selected tests, in processes that the tool started, ended without a result, and the runs under xcodebuild that followed did not crash or hang (last: \(SharedProcess.exitDescription(outcome.exitCode)); log: \(outcome.log))"
        } else {
            locked { _ = launchLosses.shouldDisable(worker: worker.index, fallback: nil) }
        }
    }

    /// Call with the lock held. `firstFailureLauncher` for `worker`.
    private func firstFailureLauncher(_ worker: Worker) -> SharedProcess.Launcher {
        Self.firstFailureLauncher(directOnly: directOnly, sessionLauncher: sessionLauncher, byXcodebuild: firstFailureByXcodebuild.contains(worker.index))
    }

    /// Call with the lock held. With shared processes: later runs of mutants against all selected tests on `worker`
    /// are launched by xcodebuild, still stopped at the first failing test; shared processes keep their launcher.
    private func launchFirstFailuresByXcodebuild(_ worker: Worker, reason: String) {
        guard firstFailureByXcodebuild.insert(worker.index).inserted else { return }
        let on = workers.count > 1 ? " on worker \(worker.index + 1)" : ""
        let message = "the tool stops starting the test host itself for mutants that run by themselves against all selected tests\(on): xcodebuild starts those runs from here on, still stopped at the first failing test. Shared processes are not affected, nor are the results; each such mutant costs a launch by xcodebuild instead. Why: \(reason)\(reason.hasSuffix(".") ? "" : ".")"
        progress(message)
        warnings.append(RunWarning(kind: "directLaunchUnavailable", message: message))
    }
    /// With `--launch-directly`, mutants run one per process: the driver is there, shared processes are not.
    private var directOnly: Bool { inputs.shared != nil && !inputs.sharedSessions }
    /// Shared processes are in use: given, and not given up for processes started by the tool (`directOnly`).
    private var sharesProcesses: Bool { inputs.shared != nil && inputs.sharedSessions }
    /// Workers that passed the run without mutants (index 0 always).
    private(set) var liveWorkers: [Int] = [0]
    /// The queues of the mutants that are not running, and who has taken work (`Schedule` documents each set).
    private var schedule = Schedule()
    private var sessionLauncher = SharedProcess.Launcher.xcodebuild
    private var directAllowed = false
    /// Workers on whose destination the tests passed in a process started by the tool.
    private var directGate: [Int: Bool] = [:]
    /// Workers whose next run without mutants runs under xcodebuild, once: a process that the tool started there has
    /// just ended without a result, and a run without mutants in such a process might go the same way.
    private var xcodebuildControlNext: Set<Int> = []
    /// Number of tests in the first run without mutants, per unit.
    var unitTests: [Int: Int] = [:]
    /// The outcomes that cost or saved a launch, per unit, and which units are paused.
    private var pause: SharingPause
    /// Mutants given to run alone during a pause → the units whose pause their result counts for.
    private var pausedOwing: [Int: Set<Int>] = [:]
    /// Mutants that paused units left to the others → those units (#494). When another unit's process began one, the
    /// even mark of its switch may come from there only, so its next run alone, however it is queued (owed, after a
    /// crash elsewhere, deferred, or when shared processes become unusable), is against all selected tests unless every
    /// unit showed the switch even (`pausedRunReach`), decided at every such take. Not decided earlier: a run in a
    /// shared process, or its settlement there, uses the narrowed tests.
    private var leftByPaused: [Int: Set<Int>] = [:]
    /// Mutant → the units whose shared processes began it (and so marked its switch even, `markEven`).
    private var begunIn: [Int: Set<Int>] = [:]
    /// The failures of a unit's tests with a mutant on that have counted as a gain (`SharingPause.countsFailuresWhenSeen`).
    private var countedFailures: Set<SharingPause.Pair> = []
    /// Of `pausedOwing`: mutants that the units that were not paused ran in shared processes and did not detect.
    private var pausedWhileOthersShared: [Int: Bool] = [:]
    private var pauseNoted = false
    /// The tool stopped starting hosts itself because a shared process that it started could not be used.
    private(set) var directGivenUpBySession = false
    /// Per worker: which tests have passed without mutants on its destination since the last run that did not pass.
    /// (The first destination starts right after the baseline.)
    private var ledgers: [Int: ControlLedger] = [0: ControlLedger()]
    /// Per worker: the mutant of the last run that did not pass (named when the tests then fail without mutants).
    /// (Internal for the tests of `warnStateLeft`.)
    var lastNotPassed: [Int: Mutant] = [:]
    /// How often `warnStateLeft` reported a failure (as a new warning or added to one).
    private var stateLeakEvents = 0
    /// Runs without mutants that ended without a result (no failed test named, not a model's result that is taken as
    /// it is): the destination, or here the machine, may not have been able to run them (`HostLoad`).
    private(set) var runsWithoutResult = 0
    /// Per worker: the mutant whose run did not pass, when that was the last run on the destination (cleared by the
    /// next run that passes, with or without a mutant). (Internal for the tests of `warnStateLeft`.)
    var justNotPassed: [Int: Mutant] = [:]
    /// What the last removal of leftovers could not remove (one worker only).
    private var notRemovable: Set<String> = []
    /// The mutants already named in a `possibleStateLeak` warning.
    private var namedAsPossibleLeak: Set<Int> = []
    /// Per worker: the suites of the tests that failed in the last run that did not pass.
    private var lastFailedSuites: [Int: [String]] = [:]
    /// The two runs without mutants at the start of a shared process have passed for this worker, unit and launcher.
    private struct GateKey: Hashable {
        var worker: Int
        var unit: Int
        var launcher: SharedProcess.Launcher
    }
    private var gates: [GateKey: (tests: Int, seconds: Double)] = [:]
    /// Per unit: what those runs showed about the switches.
    private var classes: [Int: SharedProcess.Classes] = [:]
    /// Mutants that were put first in a new shared process once, after a run of theirs did not end in time.
    private var hangRetried: Set<Int> = []
    /// Mutants that survived the tests that reach them and were then run against the whole selection
    /// (the default with `--select-tests reach`), and how many of them the whole selection detected.
    private(set) var recheckedSurvivors = 0
    private(set) var recheckedDetected = 0
    /// Rechecks that failed only in tests of suites that do not reach the mutant and passed when run again right after the tests
    /// had passed without mutants (reported as Survived).
    private(set) var recheckFailuresNotRepeated = 0

    /// `--confirm-kills full`: mutants that their narrowed tests detected and that are run against the whole
    /// selection, how many got a result there, and how many of those passed.
    private(set) var detectionsRunAgainstAll = 0
    private(set) var detectionsNotConfirmedByAll = 0
    static let fullConfirmationNote = "detected by the tests that reach it; run against the whole selection (--confirm-kills full)"

    /// Tests that detected mutants so far (and in the run that `--reuse` keeps), for `chooseFirstSuites`.
    private var killerHints = KillerHints()
    /// The suites of the baseline (`--select-tests reach`); nil: no suites are run first.
    private let likelyKillers: LikelyKillers?
    /// Mutants whose run of the suites likely to detect them is over and did not detect them (it is made once).
    private var firstRunMade: Set<Int> = []
    /// The time of such a run, added to the time of the mutant's run against all selected tests.
    private var firstRunSeconds: [Int: Double] = [:]
    /// The same runs, by the time from the start of the run alone (the runs without mutants before them included), for
    /// the estimate of the time left.
    private var firstRunSpent: [Int: Double] = [:]
    /// Runs of the suites likely to detect a mutant, and how many of them detected it.
    private(set) var firstRunCount = 0
    private(set) var firstRunDetected = 0

    /// Call with the lock held. For a mutant that is about to run by itself against all selected tests: the suites of
    /// the tests that detected other mutants of its declaration in this run, or it in an earlier run (`--reuse`), when
    /// a run of them by themselves, first, is likely to save time (`LikelyKillers.worthRunningFirst`); nil otherwise.
    ///
    /// Only with `--select-tests reach`, where a detection by some suites run by themselves is a verdict (marked as
    /// not run against all tests). Without it a Killed means that a run of all selected tests failed, and a suite by
    /// itself can fail where all tests together pass (what another suite leaves in the process hides the mutant).
    /// Not for a run that must be against all tests (a recheck of a survivor, `--confirm-kills full`), with
    /// `--confirm-kills none` (nothing shows that the suites pass by themselves), for a provisional run of several
    /// workers, a runner other than `xcodebuild`, nor with `--no-killer-suites-first`.
    private func chooseFirstSuites(_ mutant: Mutant, worker: Worker, provisional: Bool) -> (suites: [String], tests: Int)? {
        guard inputs.config.killerSuitesFirst, inputs.runner == nil, !provisional, inputs.confirmation != .full, inputs.confirmation != .none,
              !firstRunMade.contains(mutant.id), !schedule.isRechecking(mutant.id), !schedule.isConfirmingAgainstAll(mutant.id) else { return nil }
        guard let catalog = likelyKillers else { return nil }
        let tests = killerHints.tests(for: mutant.key)
        guard !tests.isEmpty else { return nil }
        let suites = catalog.suites(ofTests: tests)
        guard !suites.isEmpty, standingAlone(suites) != false, let count = catalog.testCount(of: suites) else { return nil }
        // What the run against all tests would cost: up to its first failing test in the driver, or every test
        // (with several units, as `stopsAtFirstFailure` decides for them: one configuration, every count known)
        let stops = inputs.config.stopAtFirstFailure && inputs.shared.map { setup in
            !setup.units.contains(where: \.target.randomOrder)
                && (setup.units.count == 1 || (!directOnly && Self.unitCounts(setup, known: unitTests, total: setup.expectedTests) != nil))
        } == true
        // Not every test has passed without mutants since the last run that did not pass: a run without mutants comes
        // before the mutant's run, of those suites or of every test
        let controlDue = controlsApply && ledgers[worker.index]?.missing(for: .all) != nil
        guard catalog.worthRunningFirst(suites, startupSeconds: inputs.timeouts?.overheadSeconds ?? .infinity, stopsAtFirstFailure: stops,
                                        controlDue: controlDue) else { return nil }
        return (suites, count)
    }

    /// Call with the lock held. With `--confirm-kills full`, a detection by narrowed tests is not a verdict yet: the
    /// mutant is queued for a run against the whole selection. Returns true if it was queued (or, when the run is
    /// being cut short, listed as not run).
    private func queueFullConfirmation(_ mutant: Mutant, selected: [String]?) -> Bool {
        switch ConfirmationPolicy.afterNarrowedDetection(narrowed: selected != nil, confirmation: inputs.confirmation,
                                                         confirming: schedule.isConfirmingAgainstAll(mutant.id), interrupted: runStop.isStopped) {
        case .settle:
            return false
        case .leavePending:
            schedule.leavePending(mutant)
            return true
        case .confirmAgainstWholeSelection:
            break
        case .recheckWholeSelection, .verifyAfterControl, .deferUntilSerial:
            preconditionFailure("not a decision after a detection")
        }
        markUnnarrowed(mutant.id)
        schedule.beginFullConfirmation(mutant, note: Self.fullConfirmationNote)
        return true
    }

    // Mutants that wait for their run against the whole selection (`Schedule.recheck`) are taken when nothing else is
    // left, so that these runs follow each other: under `xcodebuild` a run of every test must come after a passing run
    // of every test without mutants, and one such run then serves all the rechecks up to the next one that fails.
    static let recheckNote = "survived the tests that reach it; run against the whole selection"

    /// Call with the lock held. Whether new processes started by the tool can be used now.
    private var directUsable: Bool { inputs.shared != nil && directAllowed && directUnusable == nil }

    /// Call with the lock held. Unless `--no-recheck-survivors`, a mutant whose narrowed tests passed is not reported
    /// yet: it is queued for a run against the whole selection, which decides. Returns true if it was queued.
    ///
    /// Narrowing by reach rests on "a test that does not run the mutated code is not affected by the mutant". That is
    /// false where a test leaves the mutant's effect in the process for a later test (a singleton that one suite
    /// configures and another reads): with every test run, the later test fails; with the mutant's own suites, nothing
    /// does.
    private func queueRecheck(_ mutant: Mutant, selected: [String]?) -> Bool {
        // When the run is being cut short (an interrupt, the time limit), the mutant has passed its narrowed tests,
        // which is half a result. It is listed as not run; reporting it as Survived would be a verdict that was not reached
        switch ConfirmationPolicy.afterNarrowedPass(narrowed: selected != nil, recheckSurvivors: inputs.recheckSurvivors,
                                                    rechecking: schedule.isRechecking(mutant.id), interrupted: runStop.isStopped) {
        case .settle:
            return false
        case .leavePending:
            schedule.leavePending(mutant)
            return true
        case .recheckWholeSelection:
            break
        case .confirmAgainstWholeSelection, .verifyAfterControl, .deferUntilSerial:
            preconditionFailure("not a decision after a pass")
        }
        remaining.rechecksBegun += 1
        markUnnarrowed(mutant.id)
        schedule.beginRecheck(mutant)
        return true
    }

    /// What a run means for the mutant, decided once for every driver (#384, step 3): the shared processes, the runs
    /// alone, and the serial runs at the end.
    enum Next: Equatable {
        /// The run is the mutant's result: the driver settles it (`settleResult`).
        case settle
        /// A Timeout, or a detection seen while workers ran side by side: one more run alone at the end decides
        /// (`Schedule.provisional`).
        case deferred
        /// A run against the whole selection decides, or the run is being cut short (`queueRecheck`,
        /// `queueFullConfirmation`).
        case queued
    }

    /// Call with the lock held. What a run of `mutant` by itself with the tests `selected` (nil: the whole selection) ran
    /// against, for `ledger` (`aloneKind(rechecking:selected:firstSuites:reason:)`).
    private func aloneKind(_ mutant: Mutant, selected: [String]?) -> PhaseLedger.Alone {
        Self.aloneKind(rechecking: schedule.isRechecking(mutant.id) || schedule.isConfirmingAgainstAll(mutant.id), selected: selected,
                       firstSuites: firstSuites(of: mutant.id)?.suites,
                       reason: sentBack[mutant.id] ?? Self.wholeSelectionReason(inputs.selector, mutant.id))
    }

    /// What a run of a mutant by itself with the tests `selected` (nil: the whole selection) ran against, for `ledger`:
    /// a run that rechecks a survivor or confirms a detection against all tests (`rechecking`) is a recheck; a run of all
    /// tests, or of the suites run first (`firstSuites`, `chooseFirstSuites`), is a run against the whole selection, for
    /// `reason`; any other run is against the mutant's own tests.
    static func aloneKind(rechecking: Bool, selected: [String]?, firstSuites: [String]?, reason: @autoclosure () -> String) -> PhaseLedger.Alone {
        if rechecking { return .recheck }
        let ranFirst = firstSuites.map { selected == $0 } == true
        guard selected == nil || ranFirst else { return .ownTests }
        return .wholeSelection(reason: reason())
    }

    /// Of a run of a mutant by itself that gave it `status` with the tests `selected` (nil: the whole selection), and
    /// whose last run stopped at its first failing test (`lastRunStopped`): whether its result keeps
    /// `stoppedAtFirstFailure` (a detection by all tests), and whether that counts as a run against the whole selection
    /// cut short (`breakdown.wholeSelectionStopped`), which a recheck or a confirmation against all tests (`rechecking`)
    /// is not.
    static func stoppedAtFirstFailure(lastRunStopped: Bool, status: MutantStatus, selected: [String]?, rechecking: Bool) -> (result: Bool, wholeSelection: Bool) {
        let stopped = lastRunStopped && status == .killed && selected == nil
        return (stopped, stopped && !rechecking)
    }

    /// Call with the lock held. A run gave the mutant `status`, with the tests `selected` (nil: the whole selection).
    /// `provisional`: workers ran side by side; `note` goes with a deferred mutant to its run alone at the end. A Timeout
    /// is deferred until then with one worker too (`ConfirmationPolicy.defersUntilSerial`).
    func conclude(_ mutant: Mutant, status: MutantStatus, selected: [String]?, provisional: Bool, note: String?) -> Next {
        if deferIfProvisional(mutant, status: status, provisional: provisional, note: note) { return .deferred }
        if status == .survived { return queueRecheck(mutant, selected: selected) ? .queued : .settle }
        if status.isDetected { return queueFullConfirmation(mutant, selected: selected) ? .queued : .settle }
        return .settle
    }

    /// Call with the lock held. `ConfirmationPolicy.defersUntilSerial`: true when the mutant was deferred.
    private func deferIfProvisional(_ mutant: Mutant, status: MutantStatus, provisional: Bool, note: String?) -> Bool {
        guard ConfirmationPolicy.defersUntilSerial(provisional: provisional, beforeSerialRuns: parallelPhase, status: status,
                                                   confirmsSerially: confirmsSerially) else { return false }
        if status != .timeout { serialConfirmations += 1 }
        schedule.deferUntilSerial(mutant, note: note)
        return true
    }

    /// Shared processes that were started without the two runs without mutants.
    private(set) var ungatedSessions = 0
    /// Settled mutants: verdicts of Timeout that came from a shared process.
    var sharedTimeouts: Int { ledger.sharedTimeouts }
    private var remaining = RemainingTime()
    /// Shared processes that are running, by worker: when each started, and how many mutants had a result then.
    /// Their time is added to `remaining.shared` only when they end; until then the estimate counts it as it stands.
    private var liveSessions: [Int: (start: Date, executedAtStart: Int)] = [:]
    /// The workers are running side by side (false while the provisional results are run again at the end). Kept apart
    /// from `schedule`: the workers read it without the lock, and it changes only after they are done.
    private var parallelPhase = true
    /// Runs of the tests without mutants between mutants (`--confirm-kills`), and their total time.
    private(set) var controlRuns = 0
    private(set) var controlSeconds = 0.0
    /// Mutants run a second time right after the tests passed without mutants, and how many passed then.
    private(set) var confirmationRuns = 0
    private(set) var unconfirmedKills = 0
    /// Warnings about a mutant's own runs that are not yet in its record: written with its result, so that `--resume`
    /// gives them back. Call with the lock held.
    private var mutantWarnings: [Int: [RunWarning]] = [:]

    /// Call with the lock held. A warning about the runs of one mutant: kept for its record too.
    private func warn(about mutant: Mutant, _ warning: RunWarning) {
        warnings.append(warning)
        mutantWarnings[mutant.id, default: []].append(warning)
    }
    /// Detected mutants that were run again alone because workers ran side by side.
    private(set) var serialConfirmations = 0
    private var stalls = 0
    private var canaryDone = false
    private var failure: Error?
    private var total = 0
    private var started = Date()

    init(inputs: Inputs, workers: [Worker]) {
        self.inputs = inputs
        self.workers = workers
        var scope = SharingPause.Scope.unit
        #if DEBUG
        // To compare the two rules on one project (#494)
        if let named = ProcessInfo.processInfo.environment["XCMUTATE_TEST_SHARING_PAUSE"].flatMap(SharingPause.Scope.init(rawValue:)) { scope = named }
        #endif
        pause = SharingPause(scope: scope, units: inputs.shared?.units.count ?? 1)
        killerHints = KillerHints(earlier: inputs.earlierKillers)
        likelyKillers = inputs.config.killerSuitesFirst ? inputs.selector.flatMap { $0.usable ? LikelyKillers(suites: $0.suites, totalTestCount: inputs.evidence.testCount) : nil } : nil
        if let shared = inputs.shared, shared.directLaunch {
            directAllowed = true
            sessionLauncher = .direct
        }
        if inputs.shared != nil, !inputs.sharedSessions { launchDirectly = RunDurations.LaunchDirectlyStatistics() }
        // Before any run of a kind was seen: a run under xcodebuild costs about a baseline run when its tests are
        // not narrowed and what the baseline spent outside the tests when they are; a new process the latter
        if let timeouts = inputs.timeouts {
            let baseline = max((timeouts.full - timeouts.constant) / max(timeouts.factor, 1), 0)
            remaining.alonePrior = inputs.selector?.usable == true ? timeouts.overheadSeconds : baseline
            // A run of every test under xcodebuild: the baseline (what it spent outside the tests included)
            remaining.aloneWholePrior = baseline
            remaining.confirmPrior = min(timeouts.overheadSeconds, baseline)
            // A run of every test: in a process started by the tool, or under xcodebuild
            remaining.recheckPrior = baseline + (inputs.shared?.directLaunch == true ? 0 : timeouts.overheadSeconds)
        }
    }

    /// What `SharingPause` saw, for the tests.
    var pauseTrace: [SharingPause.Event] { locked { pause.trace } }

    /// Call with the lock held. Every unit is paused, or one is that cannot be left out: one whose number of tests is
    /// not known yet, without which no mutant can be settled in the others. What waits for a shared process runs alone.
    var sharingPausedEverywhere: Bool {
        Self.sharingPausedEverywhere(allPaused: pause.allPaused, pausedUnits: pause.pausedUnits, unitTests: unitTests)
    }

    /// Every unit is paused (`allPaused`), or one of `pausedUnits` whose number of tests (`unitTests`) is not known yet.
    static func sharingPausedEverywhere(allPaused: Bool, pausedUnits: Set<Int>, unitTests: [Int: Int]) -> Bool {
        allPaused || pausedUnits.contains { unitTests[$0] == nil }
    }

    /// Call with the lock held. Where an outcome happened, for the trace.
    private func pauseContext(_ mutant: Mutant?, worker: Worker, launcher: SharedProcess.Launcher?) -> SharingPause.Context {
        SharingPause.Context(key: mutant?.key, worker: worker.index, launcher: launcher.map { $0 == .direct ? "tool" : "xcodebuild" },
                             seconds: Date().timeIntervalSince(started))
    }

    /// Call with the lock held. A mutant ran alone because units were paused, with `status`: while shared processes are
    /// paused, the runs alone show whether sharing would pay again (Killed counts as a gain for the units it was run
    /// for, Crash and Timeout as a loss). Counted once per run during a pause.
    func notePausedAlone(_ mutant: Mutant, status: MutantStatus, worker: Worker) {
        guard let owing = pausedOwing.removeValue(forKey: mutant.id) else { return }
        pausedWhileOthersShared[mutant.id] = nil
        let count = pause.trace.count
        if status == .killed { pause.alone(killed: true, units: owing, pauseContext(mutant, worker: worker, launcher: nil)) }
        if status == .crash || status == .timeout { pause.alone(killed: false, units: owing, pauseContext(mutant, worker: worker, launcher: nil)) }
        notePauseChange(since: count)
    }

    /// Call with the lock held. A mutant was taken to run alone during a pause: its result counts for the paused units
    /// `owing` (`notePausedAlone`); `othersShared`: the other units ran it in shared processes and did not detect it.
    func notePausedTake(_ id: Int, owing: Set<Int>, othersShared: Bool) {
        pausedOwing[id] = owing
        pausedWhileOthersShared[id] = othersShared
    }

    /// Call with the lock held. Says once per unit when a unit is paused while others go on, and when it runs shared
    /// processes again.
    private func notePauseChange(since count: Int) {
        guard let setup = inputs.shared, setup.units.count > 1, !sharingPausedEverywhere else { return }
        for event in pause.trace.dropFirst(count) {
            guard let unit = event.unit else { continue }
            let name = setup.units[unit].target.label
            if event.kind == .paused {
                progress("shared processes of \(name) are paused: crashes and hangs there cost more launches than kills save; the other units go on, and a mutant that \(name) reaches runs alone when none of them detects it")
            } else if event.kind == .resumed {
                progress("shared processes of \(name) run again")
            }
        }
    }

    /// The tests of `mutant` in one unit; nil if none of its tests are in that unit.
    private func entry(_ mutant: Mutant, unit: Int) -> SharedProcess.Entry? {
        guard let setup = inputs.shared else { return nil }
        // The driver runs a mutant only after it has seen its switch evaluated equally often in two runs without
        // mutants; one that is not goes back to a process of its own, where it is not narrowed (`markUnnarrowed`)
        guard let selection = inputs.selector?.selection(for: mutant.id, evenlyEvaluated: true) else { return SharedProcess.Entry(id: mutant.id, only: nil, tests: nil) }
        if setup.units.count == 1 {
            let only = unitSelection(selection.onlyTesting, unit: unit)?.only ?? selection.onlyTesting
            return SharedProcess.Entry(id: mutant.id, only: only, tests: selection.testCount)
        }
        guard let part = unitSelection(selection.onlyTesting, unit: unit) else { return nil }
        return SharedProcess.Entry(id: mutant.id, only: part.only, tests: part.tests)
    }

    /// For the heartbeat of the mutant phase: how many mutants have a result, how far each shared process has got
    /// (`sharedProcessHint`), and what still runs once every mutant has a result (a shared process that has not
    /// ended yet, the runs alone of the mutants seen while workers ran side by side, a run without mutants).
    func progressHint() -> String? {
        // What the lock guards is copied under it; the files are read outside it (a log of a run of many tests can be
        // tens of megabytes, and the workers wait for the lock)
        let (counted, total, sessions, again, controls) = locked { () -> (Int, Int, [(directory: URL, start: Date, mutants: Int)], (done: Int, of: Int)?, [(worker: Int, log: URL?)]) in
            var again: (done: Int, of: Int)?
            if !parallelPhase, !schedule.provisional.isEmpty {
                let ids = Set(schedule.provisional.map(\.mutant.id))
                let left = ids.filter { results[$0] == nil }.count
                if left > 0 { again = (ids.count - left, ids.count) }
            }
            return (executedCount, self.total, liveSessionDirectories.values.sorted { $0.directory.lastPathComponent < $1.directory.lastPathComponent }, again, runningControlsNow())
        }
        var hint = "\(counted) of \(total) mutants have a result"
        let allJudged = total > 0 && counted >= total
        for session in sessions {
            let eventsFile = session.directory.appendingPathComponent("events.log")
            let events = (try? String(contentsOf: eventsFile, encoding: .utf8)) ?? ""
            let lastEvent = (try? FileManager.default.attributesOfItem(atPath: eventsFile.path))?[.modificationDate] as? Date
            let text = Self.sharedProcessHint(name: session.directory.lastPathComponent, events: events, mutants: session.mutants, started: session.start,
                                              lastEvent: lastEvent, now: Date(), allJudged: allJudged) {
                ((try? String(contentsOf: session.directory.appendingPathComponent("tests.log"), encoding: .utf8)) ?? "").split(separator: "\n").count
            }
            if let text { hint += "; " + text }
        }
        if let again {
            hint += "; running again alone the mutants that timed out or were detected while \(workers.count) workers ran side by side: \(again.done) of \(again.of) done"
        }
        if let control = Self.runningControlsText(controls, workers: workers.count) { hint += "; " + control }
        return hint
    }
    /// By worker: the directory of the shared process that is running there, when it started, and how many mutants it was given.
    private var liveSessionDirectories: [Int: (directory: URL, start: Date, mutants: Int)] = [:]

    /// What the heartbeat says about one shared process, from its `events.log`; nil when there is nothing to say.
    ///
    /// The tool takes in what a shared process has found when the process ends (with several units: once every unit
    /// has run the mutant), so the count of mutants that have a result can stay at 0 for hours while the process
    /// works through its mutants (#582). This says how many of them the driver is done with (`SETTLED`, or handed
    /// back with `SKIP`), which mutant it is on, and how long ago it last wrote an event. It is only a sign of
    /// progress: the verdicts are still decided from the results when the tool collects them.
    /// - Parameter testsStarted: how many tests have started in the runs without mutants at the start (`tests.log`);
    ///   read only while the process is in those runs.
    static func sharedProcessHint(name: String, events text: String, mutants: Int, started: Date, lastEvent: Date?, now: Date,
                                  allJudged: Bool, testsStarted: () -> Int) -> String? {
        var events = SharedProcess.Events()
        for line in text.split(separator: "\n") { events.consume(String(line)) }
        if !events.classesWritten, !events.ready, !events.done {
            return "shared process \(name) is in its runs without mutants at the start (\(RunProgress.formatElapsed(now.timeIntervalSince(started))), \(testsStarted()) tests started)"
        }
        if allJudged { return "shared process \(name) has not ended yet" }
        guard !events.done, mutants > 0 else { return nil }
        let through = events.settled.union(events.skipped.keys).count
        var details: [String] = []
        if let current = events.current { details.append("mutant \(current) running") }
        if let lastEvent { details.append("last event \(RunProgress.formatElapsed(max(now.timeIntervalSince(lastEvent), 0))) ago") }
        return "shared process \(name) is done with \(through) of its \(mutants) mutants" + (details.isEmpty ? "" : " (\(details.joined(separator: "; ")))")
    }

    /// For the heartbeat of the final baseline: the run without mutants that follows the last mutant on a destination
    /// where a run did not pass (`settleDestinations`); nil when none is running.
    func settlingHint() -> String? {
        Self.runningControlsText(locked { runningControlsNow() }, workers: workers.count)
    }

    /// The runs without mutants that are running now, by worker, with the log of xcodebuild that shows their
    /// progress (nil: run in a process that the tool started, whose directory is used again by each such run, or
    /// through a model of a project in the tool's own tests).
    private var runningControls: [Int: URL?] = [:]

    /// Call with the lock held.
    private func runningControlsNow() -> [(worker: Int, log: URL?)] {
        runningControls.sorted { $0.key < $1.key }.map { ($0.key, $0.value) }
    }

    /// "a run without mutants is running (on worker 2; 12 tests ended so far)"; nil when none is. Reads the logs:
    /// call without the lock held.
    private static func runningControlsText(_ controls: [(worker: Int, log: URL?)], workers: Int) -> String? {
        guard !controls.isEmpty else { return nil }
        return controls.map { control -> String in
            var details: [String] = []
            if workers > 1 { details.append("on worker \(control.worker + 1)") }
            if let log = control.log, let progress = RunProgress.testProgress(inLogs: RunProgress.testLogs(log.path)) { details.append(progress.text("so far")) }
            return "a run without mutants is running" + (details.isEmpty ? "" : " (\(details.joined(separator: "; ")))")
        }.joined(separator: "; ")
    }

    /// Where the time of the mutant phase went (`RunDurations.Breakdown`), as measured while it ran.
    var breakdown: Breakdown { ledger.breakdown }
    typealias Breakdown = PhaseLedger.Breakdown
    /// Whether a run of `mutant` alone goes to the driver and stops at its first failing test: with shared processes
    /// (the driver works on this project), against all selected tests (or the suites run first, `chooseFirstSuites`),
    /// in one unit, not in random order, not while workers run side by side unless each has a simulator of its own
    /// (`--launch-directly`), and not for the rechecks (a survivor's run against all tests has its own path).
    ///
    /// Several units (test targets) of one configuration: against the whole selection, one process per unit, one after
    /// another (`unitCounts`), only where every unit's count is known from a run without mutants and they add up to
    /// the baseline's; the suites run first, in the process of the one unit that holds them all (`firstSuitesUnit`).
    /// Neither with `--launch-directly` (`UnitFirstFailure`).
    func stopsAtFirstFailure(planned: (xcode: Xcode, evidence: BaselineEvidence, selected: [String]?), mutant: Mutant, provisional: Bool) -> Bool {
        firstFailureRefusal(planned: planned, mutant: mutant, provisional: provisional) == nil
    }

    /// Why a run of `mutant` alone does not stop at its first failing test (`stopsAtFirstFailure`), as a key of
    /// `durations.breakdown.firstFailureSkipped`, or nil when it does. `FirstFailureSkip.narrowed`: a run against
    /// narrowed tests other than the suites run first, for which neither path is meant.
    private func firstFailureRefusal(planned: (xcode: Xcode, evidence: BaselineEvidence, selected: [String]?), mutant: Mutant,
                                     provisional: Bool) -> String? {
        typealias Skip = FirstFailureSkip
        guard Self.mayStopAtFirstFailure(selected: planned.selected, firstSuites: firstSuites(of: mutant.id)?.suites) else { return Skip.narrowed }
        guard inputs.runner == nil else { return Skip.runner }
        guard inputs.config.stopAtFirstFailure else { return Skip.disabled }
        guard let setup = inputs.shared else { return Skip.noSharedProcess }
        if setup.units.count == 1 {
            guard !provisional || (directOnly && !inputs.sharedDestination) else { return Skip.provisional }
        } else {
            guard !provisional else { return Skip.provisional }
            guard !directOnly else { return Skip.launchDirectlyUnits }
            if planned.selected == nil {
                if let refusal = Self.unitCountsRefusal(setup, known: locked { unitTests }, total: planned.evidence.testCount) {
                    return refusal
                }
            } else {
                guard let selector = inputs.selector, let selected = planned.selected else { return Skip.suitesUnknown }
                if let refusal = Self.unitHolding(selected, setup: setup, known: locked { unitTests }, expectedTests: planned.evidence.testCount,
                                                  testCount: { selector.testCount(of: $0) }).refusal {
                    return refusal
                }
            }
        }
        return locked {
            if sharedUnusable != nil { return Skip.sharedUnusable }
            if schedule.isRechecking(mutant.id) { return Skip.recheck }
            if schedule.isConfirmingAgainstAll(mutant.id) { return Skip.confirmation }
            // --launch-directly: only in a process started by the tool, while that works on this run's destination
            if directOnly, directUnusable != nil { return Skip.directUnusable }
            if setup.units.contains(where: \.target.randomOrder) {
                if !randomOrderNoted {
                    randomOrderNoted = true
                    let message = "The tests run in random order (TestExecutionOrdering = random in the .xctestrun file): a mutant run by itself against all selected tests is run to the end, not stopped at its first failing test, because the driver would run the tests in an order of its own."
                    progress(message)
                    warnings.append(RunWarning(kind: "randomTestOrder", message: message))
                }
                return Skip.randomOrder
            }
            return nil
        }
    }
    private var randomOrderNoted = false

    /// Whether a run of a mutant alone against `selected` is one that may stop at its first failing test: against all
    /// selected tests (nil), or against the suites run first for it (`firstSuites`), not against other narrowed tests.
    static func mayStopAtFirstFailure(selected: [String]?, firstSuites: [String]?) -> Bool {
        selected == nil || selected == firstSuites
    }

    /// The keys of `durations.breakdown.firstFailureSkipped`: why a mutant run alone against all selected tests, or
    /// against the suites run first, was not stopped at its first failing test (#565).
    enum FirstFailureSkip {
        /// Not counted: a run against narrowed tests, for which neither path is meant.
        static let narrowed = "narrowed"
        /// Choices of the run: a stand-in for `xcodebuild` (the tool's own tests; `--runner swiftpm` runs without
        /// shared processes, `noSharedProcess`), `--no-stop-at-first-failure`, no shared processes.
        static let runner = "runner"
        static let disabled = "disabled"
        static let noSharedProcess = "noSharedProcess"
        /// A provisional run (while workers run side by side), with several units or without its own simulator.
        static let provisional = "provisional"
        /// `--launch-directly` with several units.
        static let launchDirectlyUnits = "launchDirectlyUnits"
        /// Several units, against the whole selection (`unitCounts`).
        static let configurations = "configurations"
        static let unitOrder = "unitOrder"
        static let unitsNotCounted = "unitsNotCounted"
        static let unitCountsDisagree = "unitCountsDisagree"
        /// Several units, the suites run first (`unitHoldingAll`).
        static let suitesUnknown = "suitesUnknown"
        static let suitesInSeveralUnits = "suitesInSeveralUnits"
        static let suitesInNoUnit = "suitesInNoUnit"
        static let unitNotCounted = "unitNotCounted"
        static let suitesTestCount = "suitesTestCount"
        /// The state of the run or of the mutant.
        static let sharedUnusable = "sharedUnusable"
        static let recheck = "recheck"
        static let confirmation = "confirmation"
        static let directUnusable = "directUnusable"
        static let directLaunchFailed = "directLaunchFailed"
        /// The run went to the driver, which gave no answer: it was made again under `xcodebuild`, to the end.
        static let noAnswer = "noAnswer"
        static let randomOrder = "randomOrder"
    }

    /// Mutant id → why the run alone that gave it its result, against all selected tests (or the suites run first),
    /// was not stopped at its first failing test. A mutant whose result came from a run stopped there, from a run of
    /// narrowed tests, from a shared process or from a new process started by the tool is not in it.
    private var firstFailureSkips: [Int: String] = [:]
    /// Mutant id → the decision of its run alone under way (nil: stopped at the first failure), until that run gives
    /// it its result (`settleResult`).
    private var firstFailurePending: [Int: String?] = [:]
    /// `firstFailureSkips` by reason, for `durations.breakdown.firstFailureSkipped`.
    var firstFailureSkipped: [String: Int] {
        locked { firstFailureSkips.values.reduce(into: [:]) { $0[$1, default: 0] += 1 } }
    }

    /// The number of tests of each unit, in the order the units run, for a run of all selected tests one unit after
    /// another: nil unless there are several units of a single configuration, every unit's count is known from a run
    /// without mutants, and they add up to the tests of the baseline.
    private func unitCounts(planned: (xcode: Xcode, evidence: BaselineEvidence, selected: [String]?)) -> [Int]? {
        guard let setup = inputs.shared, planned.selected == nil else { return nil }
        return Self.unitCounts(setup, known: locked { unitTests }, total: planned.evidence.testCount)
    }

    /// With several units: the unit that holds every suite run first for `mutant` (`chooseFirstSuites`), which
    /// `planned` selects, with their identifiers without the target's name (`unitHoldingAll`).
    private func firstSuitesUnit(planned: (xcode: Xcode, evidence: BaselineEvidence, selected: [String]?), mutant: Mutant) -> UnitHolding? {
        guard let setup = inputs.shared, setup.units.count > 1, let selected = planned.selected, selected == firstSuites(of: mutant.id)?.suites,
              let selector = inputs.selector else { return nil }
        return Self.unitHoldingAll(selected, setup: setup, known: locked { unitTests },
                                   expectedTests: planned.evidence.testCount, testCount: { selector.testCount(of: $0) })
    }

    /// A unit and the `-only-testing:` identifiers of its suites without the target's name (`unitHoldingAll`).
    struct UnitHolding: Equatable {
        var unit: Int
        var only: [String]
    }

    /// The unit whose target holds every one of `selected` (`-only-testing:` identifiers, `<target>/<suite>`), and
    /// those identifiers without the target's name. nil when they are in more than one unit, when that unit's driver
    /// has not run its tests without mutants yet (no count in `known`), when their number of tests is not
    /// `expectedTests`, or when the run has several test-plan configurations (`xcodebuild` would run the suites in
    /// each of them, and the driver in one). The suites run by themselves in either launcher, so only the launcher differs from a run of
    /// them under `xcodebuild` with `-only-testing`.
    static func unitHoldingAll(_ selected: [String], setup: SharedProcess.Setup, known: [Int: Int], expectedTests: Int,
                               testCount: ([String]) -> Int?) -> UnitHolding? {
        unitHolding(selected, setup: setup, known: known, expectedTests: expectedTests, testCount: testCount).holding
    }

    /// `unitHoldingAll`, or why there is none (a key of `FirstFailureSkip`).
    static func unitHolding(_ selected: [String], setup: SharedProcess.Setup, known: [Int: Int], expectedTests: Int,
                            testCount: ([String]) -> Int?) -> (holding: UnitHolding?, refusal: String?) {
        guard setup.configurations.count == 1 else { return (nil, FirstFailureSkip.configurations) }
        for (unit, target) in setup.units.map(\.target.blueprintName).enumerated() {
            let prefix = target + "/"
            guard selected.contains(where: { $0.hasPrefix(prefix) }) else { continue }
            guard selected.allSatisfy({ $0.hasPrefix(prefix) }) else { return (nil, FirstFailureSkip.suitesInSeveralUnits) }
            guard known[unit] != nil else { return (nil, FirstFailureSkip.unitNotCounted) }
            guard testCount(selected) == expectedTests else { return (nil, FirstFailureSkip.suitesTestCount) }
            return (UnitHolding(unit: unit, only: selected.map { String($0.dropFirst(prefix.count)) }), nil)
        }
        return (nil, FirstFailureSkip.suitesInNoUnit)
    }

    /// The counts of `unitCounts` from the counts known so far (`unitTests`), without the lock. Only for units taken
    /// from the test-plan configurations of the `.xctestrun` file (each with its configuration's name), whose order is
    /// the file's and so the order in which `xcodebuild` runs them; an older file lists its targets as the keys of a
    /// dictionary, and their order is the tool's own.
    static func unitCounts(_ setup: SharedProcess.Setup, known: [Int: Int], total: Int) -> [Int]? {
        guard setup.units.count > 1, unitCountsRefusal(setup, known: known, total: total) == nil else { return nil }
        return setup.units.indices.compactMap { known[$0] }
    }

    /// Why `unitCounts` has no counts for several units (a key of `FirstFailureSkip`), or nil when it has them.
    static func unitCountsRefusal(_ setup: SharedProcess.Setup, known: [Int: Int], total: Int) -> String? {
        guard setup.configurations.count == 1 else { return FirstFailureSkip.configurations }
        guard setup.units.allSatisfy({ $0.target.configurationName != nil }) else { return FirstFailureSkip.unitOrder }
        let counts = setup.units.indices.compactMap { known[$0] }
        guard counts.count == setup.units.count else { return FirstFailureSkip.unitsNotCounted }
        guard setup.countsAgree(known), counts.reduce(0, +) == total else { return FirstFailureSkip.unitCountsDisagree }
        return nil
    }

    /// One run of `mutant` against all selected tests by the driver, with the mutant on from the start, stopped at the
    /// first failing test. Returns the observation when the driver gave an answer: every test passed (as many as in
    /// the baseline), or tests failed with the switch evaluated as active. nil: run it under xcodebuild instead.
    /// `lost`: why a process that the tool started ended without a result (a crash, a hang, a launch that failed);
    /// whether that counts against the destination is decided by the run under xcodebuild that follows (`settleLostLaunch`).
    /// `noResult`: a process that the tool started ended without a result (it did not launch, crashed or hung), so a
    /// run without mutants in such a process may not work either.
    private func runToFirstFailure(_ mutant: Mutant, worker: Worker, planned: (xcode: Xcode, evidence: BaselineEvidence, selected: [String]?),
                                   attempt: Int, lost: inout String?, noResult: inout Bool) throws -> (MutantObservation, log: String)? {
        guard let setup = inputs.shared else { return nil }
        // The suites run first (`chooseFirstSuites`) run in the unit that holds them: their `-only-testing:`
        // identifiers without the target's name
        let unit: Int
        let only: [String]?
        if setup.units.count > 1 {
            guard planned.selected != nil else {
                return try runUnitsToFirstFailure(mutant, worker: worker, planned: planned, attempt: attempt, lost: &lost, noResult: &noResult)
            }
            guard let first = firstSuitesUnit(planned: planned, mutant: mutant) else { return nil }
            (unit, only) = (first.unit, first.only)
        } else {
            let prefix = setup.units[0].target.blueprintName + "/"
            (unit, only) = (0, planned.selected.map { $0.map { $0.hasPrefix(prefix) ? String($0.dropFirst(prefix.count)) : $0 } })
        }
        let launcher = locked { firstFailureLauncher(worker) }
        // (With several units, named apart from the runs one unit after another of `runUnitsToFirstFailure`)
        let kind = setup.units.count > 1 ? "first-suites" : "first-failure"
        let suffix = setup.units.count > 1 ? "-u\(unit)" : ""
        let directory = inputs.session.sessionsDirectory.appendingPathComponent("\(kind)-w\(worker.index)\(suffix)")
        let trace = inputs.session.tracesDirectory.appendingPathComponent("\(mutant.id)-\(kind)\(suffix).trace")
        try? FileManager.default.removeItem(at: trace)
        let entry = SharedProcess.Entry(id: mutant.id, only: only, tests: only == nil ? nil : planned.evidence.testCount)
        let started = Date()
        let outcome = try SharedProcess.runSession(.single(entry, active: mutant.id, trace: trace), setup: setup, unit: unit, launcher: launcher,
                                                   expectedTests: nil, xcode: worker.xcode, directory: directory, singleTimeout: timeout(for: planned.selected))
        let seconds = Date().timeIntervalSince(started)
        if runStop.isStopped { return nil }
        let activated = Trace.read(trace).activated.contains(mutant.id)
        if launcher == .direct { giveUpAfterBackground(outcome, worker: worker, directory: directory, name: "direct-launch-\(kind)-\(mutant.id)\(suffix)") }
        if launcher == .direct, outcome.unusable != nil || outcome.ending != .done || outcome.events.single == nil { noResult = true }
        countFirstFailureLaunch(worker, launcher: launcher, noResult: noResult, outcome: outcome, lost: &lost)
        let expected = planned.evidence.testCount
        // --launch-directly: what the run showed, and why a run that gives no verdict is made again under xcodebuild
        if directOnly {
            let fallback = Self.directFallback(outcome, activated: activated, expectedTests: expected)
            locked {
                launchDirectly?.runs += 1
                if workers.count > 1 { launchDirectly?.countRun(worker: worker.index) }
                launchDirectly?.runSeconds += seconds
                if let fallback {
                    launchDirectly?.fallbacks[fallback, default: 0] += 1
                    progress("#\(mutant.id): the run in a process started by the tool gave no verdict (\(fallback)); running it under xcodebuild")
                } else if outcome.events.single?.status == "pass" {
                    launchDirectly?.survived += 1
                } else {
                    launchDirectly?.killed += 1
                }
                // Processes that end without a result again and again: the destination does not take hosts started
                // by the tool, and every mutant would pay for a run there before its run under xcodebuild. A process
                // that ended without a result is counted once the run under xcodebuild has shown whether the mutant
                // crashes or hangs there too; any other run breaks the series.
                if LaunchLosses.isLoss(fallback) {
                    lost = "three processes in a row that the tool started ended without a result, and the runs under xcodebuild that followed did not crash or hang (last: \(SharedProcess.exitDescription(outcome.exitCode)); log: \(outcome.log))"
                } else {
                    _ = launchLosses.shouldDisable(worker: worker.index, fallback: fallback)
                }
            }
            if fallback != nil {
                if outcome.unusable != nil || outcome.events.single == nil {
                    // A crash or a hang of the mutant's own run: the run under xcodebuild that follows says whether it is the mutant's
                    let kept = keepUnfinished(directory, name: "direct-first-failure-\(mutant.id)", what: "the run of mutant #\(mutant.id) in a process started by the tool",
                                              byClass: false)
                    locked { warnPossibleStateLeft(worker, what: "the run of mutant #\(mutant.id) in a process started by the tool", log: kept) }
                }
                return nil
            }
        }
        guard outcome.unusable == nil, outcome.ending == .done, let single = outcome.events.single, activated else { return nil }
        var observation: MutantObservation
        if single.status == "pass", single.tests == expected {
            let summary = TestSummary(result: "Passed", totalTestCount: expected, passedTests: expected, failedTests: 0, skippedTests: 0, expectedFailures: 0, failures: [])
            observation = MutantObservation(key: mutant.key, id: mutant.id, attempt: attempt, exitStatus: 0, timedOut: false, summary: summary,
                                            activated: true, runnerErrorPattern: nil, durationSeconds: seconds, timeoutSeconds: timeout(for: planned.selected))
        } else if single.status == "fail", !single.failed.isEmpty {
            // The run is in one unit (`stopsAtFirstFailure`): its target holds the failing test
            let failures = single.failed.map { TestSummary.Failure(test: $0, message: "failed with the mutant on; the run was stopped here",
                                                                   target: setup.units[unit].target.blueprintName, crashed: false) }
            let summary = TestSummary(result: "Failed", totalTestCount: single.tests, passedTests: max(single.tests - single.failed.count, 0),
                                      failedTests: single.failed.count, skippedTests: 0, expectedFailures: 0, failures: failures)
            observation = MutantObservation(key: mutant.key, id: mutant.id, attempt: attempt, exitStatus: 1, timedOut: false, summary: summary,
                                            activated: true, runnerErrorPattern: nil, durationSeconds: seconds, timeoutSeconds: timeout(for: planned.selected))
            observation.stoppedAtFirstFailure = true
        } else {
            return nil
        }
        observation.sharedProcess = false
        observation.directLaunch = launcher == .direct
        return (observation, outcome.log)
    }

    /// `runToFirstFailure` with several units of one configuration: one process per unit, in the order `xcodebuild`
    /// runs them, each with the mutant on from its launch and a trace of its own, until a unit's tests fail with the
    /// switch evaluated there (`UnitFirstFailure`). nil: run it under xcodebuild instead (a crash, a hang, another
    /// count, a failure without the record of the switch in that unit, an interruption).
    private func runUnitsToFirstFailure(_ mutant: Mutant, worker: Worker, planned: (xcode: Xcode, evidence: BaselineEvidence, selected: [String]?),
                                        attempt: Int, lost: inout String?, noResult: inout Bool) throws -> (MutantObservation, log: String)? {
        guard let setup = inputs.shared, let expected = unitCounts(planned: planned) else { return nil }
        let launcher = locked { firstFailureLauncher(worker) }
        let limit = timeout(for: nil)
        var runs: [UnitFirstFailure.UnitRun] = []
        var log = ""
        var last: SharedProcess.SessionResult?
        for unit in setup.units.indices {
            let directory = inputs.session.sessionsDirectory.appendingPathComponent("first-failure-w\(worker.index)-u\(unit)")
            let trace = inputs.session.tracesDirectory.appendingPathComponent("\(mutant.id)-first-failure-u\(unit).trace")
            try? FileManager.default.removeItem(at: trace)
            let entry = SharedProcess.Entry(id: mutant.id, only: nil, tests: nil)
            let started = Date()
            let outcome = try SharedProcess.runSession(.single(entry, active: mutant.id, trace: trace), setup: setup, unit: unit, launcher: launcher,
                                                       expectedTests: nil, xcode: worker.xcode, directory: directory, singleTimeout: limit)
            let seconds = Date().timeIntervalSince(started)
            if runStop.isStopped { return nil }
            // A host started by the tool that went to the background: xcodebuild starts them from here on
            if launcher == .direct { giveUpAfterBackground(outcome, worker: worker, directory: directory, name: "direct-launch-first-failure-\(mutant.id)-u\(unit)") }
            log = outcome.log
            last = outcome
            let single = outcome.events.single
            runs.append(UnitFirstFailure.UnitRun(finished: outcome.unusable == nil && outcome.ending == .done && single != nil, status: single?.status,
                                                 tests: single?.tests ?? 0, failed: single?.failed ?? [], activated: Trace.read(trace).activated.contains(mutant.id),
                                                 seconds: seconds))
            if case .next = UnitFirstFailure.step(runs[runs.count - 1], expected: expected[unit]) { continue }
            if launcher == .direct, !runs[runs.count - 1].finished { noResult = true }
            break
        }
        // One mutant counts once, whichever target ended without a result: its earlier targets that finished do not
        // break the series, since a destination that takes one target's host and not the next would never reach three
        if let outcome = last { countFirstFailureLaunch(worker, launcher: launcher, noResult: noResult, outcome: outcome, lost: &lost) }
        let verdict = UnitFirstFailure.result(runs, expected: expected, total: planned.evidence.testCount)
        var observation: MutantObservation
        switch verdict {
        case let .survived(tests, seconds):
            let summary = TestSummary(result: "Passed", totalTestCount: tests, passedTests: tests, failedTests: 0, skippedTests: 0, expectedFailures: 0, failures: [])
            observation = MutantObservation(key: mutant.key, id: mutant.id, attempt: attempt, exitStatus: 0, timedOut: false, summary: summary,
                                            activated: true, runnerErrorPattern: nil, durationSeconds: seconds, timeoutSeconds: limit)
        case let .killed(unit, tests, failed, seconds):
            let name = setup.units[unit].target.blueprintName
            let failures = failed.map { TestSummary.Failure(test: $0, message: "failed with the mutant on in \(name); the run was stopped here", target: name, crashed: false) }
            let summary = TestSummary(result: "Failed", totalTestCount: tests, passedTests: max(tests - failed.count, 0),
                                      failedTests: failed.count, skippedTests: 0, expectedFailures: 0, failures: failures)
            observation = MutantObservation(key: mutant.key, id: mutant.id, attempt: attempt, exitStatus: 1, timedOut: false, summary: summary,
                                            activated: true, runnerErrorPattern: nil, durationSeconds: seconds, timeoutSeconds: limit)
            observation.stoppedAtFirstFailure = true
            if unit + 1 < setup.units.count {
                locked { unitLaunchesSkipped += setup.units.count - unit - 1 }
            }
        case let .fallback(reason):
            progress("#\(mutant.id): the runs one test target after another gave no verdict (\(reason)); running it under xcodebuild")
            locked { unitFallbacks[reason, default: 0] += 1 }
            return nil
        }
        observation.sharedProcess = false
        observation.directLaunch = launcher == .direct
        return (observation, log)
    }
    /// Test targets that a run one target after another did not launch, because an earlier one detected the mutant.
    private(set) var unitLaunchesSkipped = 0
    /// Runs one target after another that gave no verdict and went to xcodebuild, by reason.
    private(set) var unitFallbacks: [String: Int] = [:]

    /// What the result of a mutant run alone says about shared processes: false where shared processes were on and
    /// the mutant ran outside them, nil where there were none (no shared processes, or only processes started by the
    /// tool, `--launch-directly` without sessions, where every run is alone).
    static func aloneSharedProcess(sharedProcesses: Bool, directOnly: Bool) -> Bool? {
        !sharedProcesses || directOnly ? nil : false
    }

    /// The end of a note about a run made while `workers` workers ran side by side; empty with one worker.
    static func whileWorkers(_ workers: Int) -> String {
        workers > 1 ? " while \(workers) workers were running" : ""
    }

    /// How the progress line describes the run of a mutant alone: on which worker while several run side by side, in a
    /// process that the tool started (`--launch-directly` without sessions, when the last run was one), or alone.
    static func aloneHow(workers: Int, parallelPhase: Bool, worker: Int, directOnly: Bool, lastRun: MutantObservation?, note: String?) -> String {
        (workers > 1 && parallelPhase ? "worker \(worker + 1)" : directOnly && lastRun?.directLaunch == true ? "started by the tool" : "alone")
            + (note.map { ": \($0)" } ?? "")
    }

    /// Whether the result of a mutant run alone says it came from a process started by the tool: only with
    /// `--launch-directly` without sessions, and only when the run that gave the verdict was one (not the run under
    /// xcodebuild that follows a run without a verdict). A first-failure run in a session's process started by the
    /// tool does not count: there the mutant is reported as run alone.
    static func aloneDirectLaunch(directOnly: Bool, lastRun: MutantObservation?) -> Bool? {
        directOnly && lastRun?.directLaunch == true ? true : nil
    }

    /// `--launch-directly`: why a run of a mutant against all selected tests, in a process started by the tool, gives
    /// no verdict and is made again under `xcodebuild`; nil when it gives one. It gives one only when the process
    /// ended by itself after the driver's report, the mutant's switch was recorded as evaluated while active, and
    /// either every test passed, as many as the baseline ran (Survived), or tests failed and the driver named them
    /// (Killed). A crash, a hang, a launch that failed, a run without the record of the switch, another number of
    /// tests or a failure without a named test are left to `xcodebuild`.
    static func directFallback(_ outcome: SharedProcess.SessionResult, activated: Bool, expectedTests: Int) -> String? {
        guard outcome.unusable == nil, outcome.ending == .done, let single = outcome.events.single else {
            return outcome.ending == .timedOut ? "timeout" : "no result"
        }
        guard activated else { return "not activated" }
        switch single.status {
        case "pass": return single.tests == expectedTests ? nil : "test count"
        case "fail": return single.failed.isEmpty ? "unclear failure" : nil
        default: return "unclear failure"
        }
    }

    /// Why a shared process sent a mutant back to run against all tests ("launch", "uneven").
    private var sentBack: [Int: String] = [:]

    /// Shared processes whose second run without mutants at the start ran only the suites of their mutants.
    private(set) var narrowedGates = 0

    /// The suites of every mutant of a shared process of `unit`, and their number of tests, for the second run
    /// without mutants at its start; nil when that run is to be of the whole selection: `--no-narrow-gate`, tests
    /// that are not narrowed, a mutant among them that runs the whole selection, or mutants still waiting for later
    /// shared processes. Those processes take the classes of the switches from this one, and a switch outside the
    /// suites of this process's mutants would look evaluated unequally often and run alone (#525: with chunks of 25
    /// mutants and a narrowed second run, 181 of 253 mutants of a self-mutation run ran alone instead of 13).
    private func narrowedGate(_ mutants: [Mutant], unit: Int) -> (only: [String], tests: Int)? {
        guard inputs.config.narrowGate, let selector = inputs.selector, selector.usable, !mutants.isEmpty,
              locked({ schedule.shared.isEmpty }) else { return nil }
        var union: Set<String> = []
        for mutant in mutants {
            guard let selection = selector.selection(for: mutant.id, evenlyEvaluated: true) else { return nil }
            union.formUnion(selection.onlyTesting)
        }
        guard let part = unitSelection(union.sorted(), unit: unit), let tests = part.tests else { return nil }
        return (part.only, tests)
    }

    /// Seconds allowed for one run of a mutant's narrowed tests inside a shared process of `unit` (the part that
    /// comes from the tests themselves); nil if the mutant runs the whole selection there.
    private func sessionLimit(_ mutant: Mutant, unit: Int) -> Double? {
        guard let selection = inputs.selector?.selection(for: mutant.id, evenlyEvaluated: true),
              let part = unitSelection(selection.onlyTesting, unit: unit) else { return nil }
        return inputs.timeouts?.sessionLimit(for: part.identifiers)
    }

    /// Mutants that a shared process found to be evaluated before the tests start, or not equally often in two runs
    /// without mutants: code that runs once per process, whose reach says nothing about which tests it affects.
    /// They are run against the whole selection. (A lock of its own: `plan` is called with and without `lock`.)
    private let unnarrowedLock = NSLock()
    private var unnarrowed: Set<Int> = []

    /// Mutants that a shared process started to run: their switches are evaluated equally often in every run of the tests.
    private var even: Set<Int> = []
    /// The selector's narrowed selection (`ReachSelector.selection`) of a mutant, whose switch is evaluated equally often
    /// or not.
    struct SelectorChoice {
        var selection: (onlyTesting: [String], testCount: Int)?
    }
    /// Per mutant and `even`, under `unnarrowedLock`: the selector's choice, which does not change during the run. The
    /// estimate of the time left asks for every mutant that waits, at each result (`runsAgainstWhole`).
    private var selectorChoices: [Int: [Bool: SelectorChoice]] = [:]

    private func selectorSelection(_ id: Int) -> (onlyTesting: [String], testCount: Int)? {
        let evenly = isEven(id)
        unnarrowedLock.lock()
        let known = selectorChoices[id]?[evenly]
        unnarrowedLock.unlock()
        if let known { return known.selection }
        let choice = SelectorChoice(selection: inputs.selector?.selection(for: id, evenlyEvaluated: evenly))
        unnarrowedLock.lock()
        selectorChoices[id, default: [:]][evenly] = choice
        unnarrowedLock.unlock()
        return choice.selection
    }

    /// Call with the lock held. Whether the mutant's run alone is against the whole selection (`runsAgainstWhole(narrowed:pausedReach:)`;
    /// a run of the suites that detected other mutants of its declaration first does not change that).
    private func runsAgainstWhole(_ mutant: Mutant) -> Bool {
        Self.runsAgainstWhole(narrowed: narrowedSelection(mutant) != nil, pausedReach: leftByPausedReach(mutant))
    }

    /// Its tests are not narrowed, or paused units left it to a run alone whose reach is every test (`pausedReach`: nil
    /// when paused units did not leave it). The latter is marked when a worker takes the mutant (`unnarrowedOnTake`).
    static func runsAgainstWhole(narrowed: Bool, pausedReach: PausedRunReach?) -> Bool { !narrowed || pausedReach == .all }

    /// Call with the lock held. For a mutant that paused units left to a run alone: what reaches it (`pausedRunReach`),
    /// decided again on every take. nil for any other mutant.
    private func leftByPausedReach(_ mutant: Mutant) -> PausedRunReach? {
        guard let left = leftByPaused[mutant.id], let setup = inputs.shared else { return nil }
        return Self.pausedRunReach(mutant.id, classes: classes, units: setup.units.count, owedBy: left, begunIn: begunIn[mutant.id] ?? [],
                                   reaching: reaching(mutant, units: setup.units.count))
    }

    /// The mutant that a take marks unnarrowed: one taken for a run alone (`takenAlone`) that paused units left to a
    /// run of every test.
    static func unnarrowedOnTake(_ assignment: Schedule.Assignment?, pausedReach: (Mutant) -> PausedRunReach?) -> Int? {
        guard let mutant = takenAlone(assignment), pausedReach(mutant) == .all else { return nil }
        return mutant.id
    }

    private func isEven(_ id: Int) -> Bool {
        unnarrowedLock.lock()
        defer { unnarrowedLock.unlock() }
        return even.contains(id)
    }

    private func markEven(_ ids: [Int]) {
        unnarrowedLock.lock()
        even.formUnion(ids)
        unnarrowedLock.unlock()
    }

    private func isUnnarrowed(_ id: Int) -> Bool {
        unnarrowedLock.lock()
        defer { unnarrowedLock.unlock() }
        return unnarrowed.contains(id)
    }

    private func markUnnarrowed(_ id: Int) {
        unnarrowedLock.lock()
        unnarrowed.insert(id)
        unnarrowedLock.unlock()
    }

    /// Narrowed selections (sorted suite identifiers) that were run by themselves without mutants: true if they
    /// passed, false if they do not pass without the tests that the whole selection runs before them.
    ///
    /// The baseline shows that the tests pass in a run of the whole selection. It does not show that some suites
    /// pass when only they are run: a suite can need what another suite leaves in the process (a singleton that
    /// an earlier suite configures). Run by itself such a suite fails with or without a mutant, and the failure
    /// must not be taken for a detection. (Guarded by `unnarrowedLock`: `plan` reads it.)
    private var standing: [[String]: Bool] = [:]

    /// Mutants whose run against all selected tests is preceded by a run of the suites that are likely to detect them
    /// (`chooseFirstSuites`), while that first run is going on. (Under `unnarrowedLock`: `plan` reads it.)
    private var firstRuns: [Int: (suites: [String], tests: Int)] = [:]

    private func firstSuites(of id: Int) -> (suites: [String], tests: Int)? {
        unnarrowedLock.lock()
        defer { unnarrowedLock.unlock() }
        return firstRuns[id]
    }

    private func setFirstSuites(_ id: Int, _ value: (suites: [String], tests: Int)?) {
        unnarrowedLock.lock()
        firstRuns[id] = value
        unnarrowedLock.unlock()
    }

    private func standingAlone(_ selected: [String]) -> Bool? {
        unnarrowedLock.lock()
        defer { unnarrowedLock.unlock() }
        return standing[Array(Set(selected)).sorted()]
    }

    private func noteStanding(_ selected: [String], _ value: Bool) {
        unnarrowedLock.lock()
        standing[Array(Set(selected)).sorted()] = value
        unnarrowedLock.unlock()
    }

    /// A run of these suites without mutants failed: what was remembered about combinations that hold one of them
    /// passing by themselves is dropped (it is found out again when one of them fails with a mutant).
    private func forgetStanding(of identifiers: [String]) {
        unnarrowedLock.lock()
        standing = standing.filter { entry in entry.value == false || !entry.key.contains { identifiers.contains($0) } }
        unnarrowedLock.unlock()
    }

    enum Standing: Equatable {
        /// The suites passed by themselves without mutants at the first try.
        case alone
        /// They passed after the whole selection had been run without mutants: the first failure came from state
        /// that an earlier run had left on the destination.
        case aloneAfterCleaning
        /// They do not pass by themselves: they need what other tests leave in the process.
        case dependent
    }

    /// Finds out whether the suites of a narrowed selection pass when only they are run, without mutants. Called
    /// before a failure of exactly these suites is taken as a detection, and before they are run without mutants
    /// as a check after a run that did not pass. nil: it could not be found out (interrupted, or the destination
    /// was dropped).
    private func standsAlone(_ selected: [String], worker: Worker) -> Standing? {
        let scope = ControlScope(selected: selected)
        func run() -> (passed: Bool, failed: [String], log: String, crashes: [TestSummary.Failure])? {
            let number = locked { () -> Int in controlRuns += 1; return controlRuns }
            let result = control(worker, number: number, scope: scope)
            if runStop.isStopped { return nil }
            locked {
                controlSeconds += result.seconds
                if result.passed { ledgers[worker.index, default: .unknown].controlPassed(scope) } else { ledgers[worker.index, default: .unknown].runDidNotPass() }
            }
            return (result.passed, result.failed, result.log, result.crashes)
        }
        guard let first = run() else { return nil }
        if first.passed {
            noteStanding(selected, true)
            return .alone
        }
        // Either an earlier run left something behind, or these suites need the others. Once more (what was left is
        // often gone after one run); then after the whole selection has passed without mutants; then it is the suites
        let removed = removeLeftovers()
        guard let again = run() else { return nil }
        if again.passed {
            // (A first run without a result is not evidence of state left behind: see `ensureClean`.)
            locked { if Self.standsAloneWarns(first: controlFailure(failed: first.failed), warnedSince: false) { warnStateLeft(worker, failed: first.failed, log: first.log, removed: removed, crashes: first.crashes) } }
            noteStanding(selected, true)
            return .aloneAfterCleaning
        }
        let leaksBefore = locked { stateLeakEvents }
        guard ensureClean(worker, scope: .all) else { return nil }
        guard let second = run() else { return nil }
        if second.passed {
            locked { if Self.standsAloneWarns(first: controlFailure(failed: first.failed), warnedSince: stateLeakEvents != leaksBefore) { warnStateLeft(worker, failed: first.failed, log: first.log, removed: removed, crashes: first.crashes) } }
            noteStanding(selected, true)
            return .aloneAfterCleaning
        }
        noteStanding(selected, false)
        locked {
            let tests = Self.failureWords(failed: second.failed, crashes: second.crashes)
            let message = "The tests of \(scope.identifiers?.joined(separator: ", ") ?? "") do not pass when they are run by themselves without mutants (\(tests)), although they pass in a run of the whole selection: they need what other tests leave in the process. Mutants that these suites reach are therefore run against the whole selection; no failure of these suites alone was counted as a detection. Log: \(second.log)"
            progress("tests that need other tests: " + message)
            warnings.append(RunWarning(kind: "dependentTests", message: message))
        }
        return .dependent
    }

    private func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    /// The run for a mutant: the narrowed tests (`--select-tests reach`) and the test count a passing run must have.
    func plan(_ mutant: Mutant) -> (xcode: Xcode, evidence: BaselineEvidence, selected: [String]?) {
        // Its first run: the suites that detected other mutants of its declaration, by themselves (`chooseFirstSuites`)
        if let first = firstSuites(of: mutant.id), standingAlone(first.suites) != false {
            var narrowed = inputs.xcode
            narrowed.options.onlyTesting = first.suites
            return (narrowed, BaselineEvidence(testCount: first.tests, passedTests: first.tests, skippedTests: 0), first.suites)
        }
        guard let selection = narrowedSelection(mutant) else { return (inputs.xcode, inputs.evidence, nil) }
        var narrowed = inputs.xcode
        narrowed.options.onlyTesting = selection.onlyTesting
        return (narrowed, BaselineEvidence(testCount: selection.testCount, passedTests: selection.testCount, skippedTests: 0), selection.onlyTesting)
    }

    /// The tests that reach the mutant, when its run is narrowed to them.
    private func narrowedSelection(_ mutant: Mutant) -> (onlyTesting: [String], testCount: Int)? {
        guard !isUnnarrowed(mutant.id), let selection = selectorSelection(mutant.id),
              // Suites that do not pass by themselves are not run by themselves
              standingAlone(selection.onlyTesting) != false else { return nil }
        return selection
    }

    /// Why a mutant that no shared process sent back was run against the whole selection: `selection` (no narrowing
    /// asked for), `allSuites` (its reaching suites are all suites) or `unnarrowed` (the tests that reach it are not
    /// known for certain).
    static func wholeSelectionReason(_ selector: ReachSelector?, _ id: Int) -> String {
        guard let selector else { return "selection" }
        return selector.narrowing(for: id) == .allSuites ? "allSuites" : "unnarrowed"
    }

    /// The result that the journal of the earlier run records for the mutant, if it can stand (a single RunnerError
    /// is run again).
    private func settled(_ mutant: Mutant) -> SettledMutant? {
        guard inputs.config.resume, let record = inputs.journal.settled[mutant.key], record.id == mutant.id, let last = record.last else { return nil }
        // A detection is run again from the start, as if it had no record: the earlier run may have stopped before the
        // runs without mutants that check it for state left behind (and before the final baseline), and which of them
        // covered it cannot be told from the journal (#491). It gets the checks of this run, as in a run that is not
        // stopped. A result of a run stopped in its checks after its last mutant is taken over (`checkNotRepeated`, #474)
        if Self.runsAgainOnResume(record.status, beforeChecks: inputs.journal.settledBeforeChecks.contains(mutant.key)) {
            rerunIDs.insert(mutant.id)
            return nil
        }
        // The earlier run ran this mutant against the whole selection (it had survived its narrowed tests, or could
        // not be narrowed there): the observation is compared with the whole selection here too
        if last.wholeSelection == true { markUnnarrowed(mutant.id) }
        // The verdict is judged again from the evidence: a record whose verdict this tool does not give is not taken over
        let status = Judgement.classify(last, baseline: record.evidence).status
        guard status == record.status else { return nil }
        if status == .runnerError, record.observations.count < 2 { return nil }
        // A pass in a shared process is a verdict only when survivors are trusted (the fingerprint keeps such a
        // journal from being resumed without the option; this is the second line of defence)
        if !Self.isFinal(last, status: status, trustSharedSurvivors: inputs.config.trustSharedSurvivors) { return nil }
        // While survivors are rechecked a pass of narrowed tests is half a result: the run against every test is missing
        if inputs.recheckSurvivors, status == .survived, record.selectedTests != nil { return nil }
        return record
    }

    /// Writes into an observation what its run was compared with: the narrowed suites and their number of tests.
    private func stamp(_ observation: inout MutantObservation, _ planned: (xcode: Xcode, evidence: BaselineEvidence, selected: [String]?)) {
        if planned.selected == nil, inputs.selector != nil { observation.wholeSelection = true }
        observation.selectedTests = planned.selected
        observation.expectedTests = planned.evidence.testCount
    }

    /// Whether `--resume` runs a recorded result again instead of taking it over: a detection, unless it was recorded
    /// before the checks after the last mutant started (a run stopped in them, #474). Survived, NotReached and
    /// CompileError are final: no run without mutants changes them.
    static func runsAgainOnResume(_ status: MutantStatus, beforeChecks: Bool) -> Bool {
        status.isDetected && !beforeChecks
    }

    /// Whether an observation taken from the journal can stand as the mutant's result.
    static func isFinal(_ observation: MutantObservation, status: MutantStatus, trustSharedSurvivors: Bool) -> Bool {
        if observation.sharedProcess == true, !status.isDetected { return trustSharedSurvivors }
        return true
    }

    /// Call with the lock held. The one way a run becomes a mutant's result (#384, step 3): the result is written to the
    /// journal, as one record, stored, counted in `ledger` by where its verdict came from (`settlement`), and reported on
    /// the progress output (which counts it in `executedCount`).
    /// Nothing provisional comes here: what is still to be decided is queued instead (`Schedule`).
    /// - Parameters:
    ///   - how: how it ran, for the progress line; `plain`: the line says nothing about it (one way only).
    private func settleResult(_ mutant: Mutant, _ observations: [MutantObservation], evidence: BaselineEvidence, status: MutantStatus, killedBy: [String] = [],
                        detail: String?, duration: Double, attempts: Int, selected: [String]?, sharedProcess: Bool? = nil, directLaunch: Bool? = nil,
                        stoppedAtFirstFailure: Bool? = nil, via settlement: PhaseLedger.Settlement, how: String, plain: Bool = false) throws {
        var record = SettledMutant(key: mutant.key, id: mutant.id, observations: observations, evidence: evidence, status: status, killedBy: killedBy,
                                   detail: detail, durationSeconds: duration, attempts: attempts, selectedTests: selected, sharedProcess: sharedProcess,
                                   directLaunch: directLaunch, stoppedAtFirstFailure: stoppedAtFirstFailure)
        record.warnings = mutantWarnings[mutant.id]
        try inputs.journal.record(record)
        mutantWarnings[mutant.id] = nil
        store(mutant, record)
        ledger.settled(mutant.id, via: settlement)
        // Why a result from a run alone did not come from a run stopped at its first failing test (#565)
        let decided = firstFailurePending.removeValue(forKey: mutant.id)
        if case .alone = settlement, let decided, let reason = decided, reason != FirstFailureSkip.narrowed {
            firstFailureSkips[mutant.id] = reason
        } else {
            firstFailureSkips[mutant.id] = nil
        }
        report(mutant, status, seconds: duration, how: how, plain: plain)
    }

    /// Call with the lock held. The result of a record: the one way from a record to a `MutantResult`, for a result
    /// given now and for one that `--resume` takes over.
    private func store(_ mutant: Mutant, _ record: SettledMutant) {
        store(mutant, record.status, killedBy: record.killedBy, duration: record.durationSeconds, attempts: record.attempts, detail: record.detail,
              selected: record.selectedTests, sharedProcess: record.sharedProcess, directLaunch: record.directLaunch,
              stoppedAtFirstFailure: record.stoppedAtFirstFailure)
        results[mutant.id]?.killedByInTarget = Self.inTargets(record.killedBy, record.observations.last.map { [$0] } ?? [])
        results[mutant.id]?.killedByIncomplete = Self.killedByIncomplete(record.status, record.observations)
    }

    /// What the texts of a failure outside the reach that did not repeat add when not every failed test is named (#633):
    /// where those tests are was not seen.
    static func unnamedSuitesNote(_ incomplete: Bool) -> String {
        incomplete ? "; the suites of the failed tests that are not named are not known" : ""
    }

    /// The cause that the warning of such a failure gives.
    static func reportedCause(_ incomplete: Bool, crash: Bool, leftoverPossible: Bool) -> String {
        incomplete ? unnamedFailureNotRepeated : outsideReachCause(leftoverPossible: leftoverPossible, crash: crash)
    }

    /// The cause of a failure outside the reach that did not repeat, in its detail, when every failed test is named:
    /// a test that does not always pass, what an earlier run left when no passing run without mutants came right
    /// before (the mutant's own passing run or another mutant's), or a result that differs from run to run. A test outside the reach can detect the mutant through what
    /// a test of the reach leaves in the process (#559), in an order that Swift's hashing chose (#686).
    static func outsideReachCause(leftoverPossible: Bool, crash: Bool) -> String {
        "the failure came from " + listed(["a test that does not always pass"] + (leftoverPossible ? ["state that an earlier run left behind"] : []) + [processToProcessCause] + hostCause(crash))
    }

    /// For a Crash that did not crash again: a test host that ended for another reason, which was not seen either.
    static func hostCause(_ crash: Bool) -> [String] {
        crash ? ["a test host that ended for another reason (another process stopping it, a simulator being restarted)"] : []
    }

    /// A result of the tests that differs from run to run with the mutant (#686). Swift's hashing takes a random seed in
    /// each process and varies it for each dictionary's storage, so the order of two equal dictionaries can differ in
    /// one process too.
    static let processToProcessCause = "a result of the tests that differs from run to run with the mutant, such as the order of a Set or Dictionary under Swift's random hashing, which can differ even between two dictionaries of one process"

    /// "a", "a or b", "a, b or c".
    static func listed(_ items: [String]) -> String {
        items.count < 2 ? items.joined() : items.dropLast().joined(separator: ", ") + " or " + items[items.count - 1]
    }

    /// The test that does not always pass, in the texts of a failure after the suites run first that did not repeat.
    static func flakyCause(_ incomplete: Bool) -> String {
        incomplete ? "a test that does not always pass (the suites of the failed tests that are not named are not known)"
            : "a test outside its reach that does not always pass"
    }

    /// The causes that the detail and the warning give for a failure that did not repeat right after the tests passed
    /// without mutants (after the suites run first, or when detections are confirmed): what an earlier run left; with
    /// only tests outside the reach failed, a test that does not always pass; a result of the tests that differs from
    /// run to run with the mutant, such as the order of a `Set` or a `Dictionary` under Swift's random hashing (#686),
    /// also through what a test of the reach leaves in the process for a test outside it (#559); and for a Crash, a
    /// test host that ended for another reason, which was not seen either.
    /// What an earlier run left is named only when no passing run without mutants came right before the failure.
    static func notRepeatedCauses(outsideReach: Bool, incomplete: Bool, crash: Bool, leftoverPossible: Bool) -> (detail: String, warning: String) {
        let others = (outsideReach ? [flakyCause(incomplete)] : []) + [processToProcessCause] + hostCause(crash)
        return (listed((leftoverPossible ? ["state left by an earlier run"] : []) + others),
                listed((leftoverPossible ? ["state that an earlier run left behind"] : []) + others) + " (docs/results.md, \"When a verdict changes from run to run\")")
    }

    /// Why a run whose failed tests are not all named and did not fail again is Survived (#633): no cause was seen.
    static let unnamedFailureNotRepeated = "the failure did not repeat, and whether a failed test that is not named reaches the mutant was not seen"

    /// Up to three failed tests for a message; with `incomplete` (`killedByIncomplete`, #633), that others failed
    /// without a name.
    static func failedTestsText(_ tests: [String], incomplete: Bool) -> String {
        let named = tests.prefix(3).joined(separator: ", ")
        guard incomplete else { return named }
        return named.isEmpty ? "no failed test is named" : named + ", and failed tests that are not named"
    }

    /// What the first run of a mutant gave, in a warning that its failure did not repeat: its failed tests, or, when it
    /// named none (the test process crashed or the tests timed out, #687), how it failed.
    static func firstFailureText(killedBy: [String], incomplete: Bool, status: MutantStatus, detail: String?) -> String {
        let tests = failedTestsText(killedBy, incomplete: incomplete)
        guard tests.isEmpty else { return tests }
        let how: String
        switch status {
        case .crash: how = "the test process crashed"
        case .timeout: how = "the tests timed out"
        default: how = "no failed test is named"
        }
        guard let detail, !detail.isEmpty else { return how }
        // The detail's own word for the crash is not said twice
        let said = ["crashed: ", "Crash: "].first { detail.hasPrefix($0) }.map { String(detail.dropFirst($0.count)) } ?? detail
        return how + ": " + said
    }

    /// True for a Killed whose run that decided (the last of the observations, which `killedBy` comes from) did not
    /// name every failed test (#633); nil otherwise.
    static func killedByIncomplete(_ status: MutantStatus, _ observations: [MutantObservation]) -> Bool? {
        status == .killed && observations.last?.summary?.failuresIncomplete != nil ? true : nil
    }

    /// `killedBy` with the target of each test, from the failures of the given observations (the run that gave the
    /// verdict, whose summary `killedBy` comes from): a test that failed in two targets is listed in each. Nil unless
    /// every failure of each test names its target.
    static func inTargets(_ killedBy: [String], _ observations: [MutantObservation]) -> [String]? {
        guard !killedBy.isEmpty else { return nil }
        // Each failure's test with its target, or nil when it names none (a name that already holds its target is kept)
        var targets: [String: Set<String?>] = [:]
        // The failures that `killedBy` comes from (`TestSummary.detection`): after a crash, only those of the crash
        for failure in observations.flatMap({ summary in summary.summary.map { $0.hasCrash ? $0.failures.filter(\.isCrash) : $0.failures } ?? [] }) {
            targets[failure.test, default: []].insert(failure.target.map { failure.targetInTest == true ? failure.test : "\($0)/\(failure.test)" })
        }
        var named: [String] = []
        for test in killedBy {
            guard let found = targets[test], !found.isEmpty, !found.contains(nil) else { return nil }
            named += found.compactMap { $0 }.sorted()
        }
        return named
    }

    /// The most mutants given to one shared process. Confirmations and rechecks of survivors run between chunks, so
    /// a smaller chunk gives survivors their verdicts earlier (#525: on the fixture the first Survived came after about
    /// 30 s instead of about 120 s, with chunks of 200, and the run took as long).
    static let sharedChunk = 25

    /// The mutants given to one shared process: an equal share of all mutants per worker (workers still installing
    /// the host app will want theirs), and at most `sharedChunk`.
    static func chunk(mutants total: Int, workers: Int) -> Int {
        min(Int((Double(total) / Double(max(workers, 1))).rounded(.up)), sharedChunk)
    }

    /// What `Schedule.next` is told when a worker asks for work: shared processes are usable while no reason against
    /// them is known (`sharedUnusable`); `pausedEverywhere`: every unit is paused, or one whose test count is not
    /// known yet; otherwise `pausedUnits` run no shared processes (#494).
    static func conditions(sharedUnusable: String?, pausedEverywhere: Bool, pausedUnits: Set<Int> = [], mutants total: Int, workers: Int,
                           directUsable: Bool) -> Schedule.Conditions {
        Schedule.Conditions(sharingUsable: sharedUnusable == nil, sharingPaused: pausedEverywhere, pausedUnits: pausedEverywhere ? [] : pausedUnits,
                            chunk: chunk(mutants: total, workers: workers), directUsable: directUsable)
    }

    /// Call with the lock held.
    private func store(_ mutant: Mutant, _ status: MutantStatus, killedBy: [String] = [], duration: Double? = nil, attempts: Int = 0,
                       detail: String? = nil, selected: [String]? = nil, sharedProcess: Bool? = nil, directLaunch: Bool? = nil,
                       ran: Bool = true, stoppedAtFirstFailure: Bool? = nil) {
        var result = MutantResult(mutant: mutant, status: status, killedBy: killedBy, durationSeconds: duration, attempts: attempts, detail: detail)
        result.stoppedAtFirstFailure = stoppedAtFirstFailure
        result.sharedProcess = sharedProcess
        result.directLaunch = directLaunch
        // `ran` false: no run gave the result (`Schedule.close`), so it counts neither towards the selection nor as a recheck
        if inputs.selector != nil, ran {
            if selected == nil {
                unnarrowedCount += 1
                if inputs.selector?.narrowing(for: mutant.id) == .allSuites { allSuitesCount += 1 }
            } else {
                narrowedCount += 1
            }
            result.selectedTests = selected
            result.coveredBy = inputs.selector?.reach.tests[mutant.id]
            // The verdict rests on the tests that reach the mutant alone: a pass that was not run against the others
            // (--no-recheck-survivors), or a detection that the whole selection was not asked about
            if selected != nil, status == .survived || status.isDetected { result.narrowedOnly = true }
        }
        // A recheck is counted when its run has given the mutant a result, not when it was queued
        if schedule.isRechecking(mutant.id) {
            if ran { recheckedSurvivors += 1 }
        } else {
            remaining.firstVerdicts += 1
        }
        if status.isDetected { killerHints.noteDetection(key: mutant.key, tests: killedBy) }
        results[mutant.id] = result
    }

    /// Call with the lock held. Takes back the result that `store` gave the mutant, and what it and `report` counted
    /// for it, when the mutant runs again elsewhere (its RunnerError came from a destination that was then given up).
    private func forget(_ mutant: Mutant) {
        guard let result = results.removeValue(forKey: mutant.id) else { return }
        executedCount -= 1
        ledger.unsettled(mutant.id)
        firstFailureSkips[mutant.id] = nil
        if inputs.selector != nil {
            if result.selectedTests == nil {
                unnarrowedCount -= 1
                if inputs.selector?.narrowing(for: mutant.id) == .allSuites { allSuitesCount -= 1 }
            } else {
                narrowedCount -= 1
            }
        }
        if schedule.isRechecking(mutant.id) { recheckedSurvivors -= 1 } else { remaining.firstVerdicts -= 1 }
    }

    /// Call with the lock held. `--stop-when-gate-decided`: once the gates' result cannot change, the run is cut
    /// short as by the time limit (the report covers what has a result; `--resume` can go on).
    /// The results from before the executor (`Inputs.settledBefore`) count as well, from a tally made once in `run`.
    /// Once no mutant is left to run, nothing is decided here: there is nothing to save, and a decision would cut short
    /// what follows the last mutant (the final run without mutants) and mark a whole run as stopped early. The final
    /// report's gate decides.
    private func checkGate() {
        guard let gate = inputs.config.stopWhenGateDecided, gateDecision == nil, !runStop.isStopped else { return }
        let pending = max(total - executedCount, 0)
        guard pending > 0 else { return }
        var tally = settledTally
        for result in results.values { tally.add(result, accepted: acceptedKeys) }
        guard let reason = gate.decided(tally: tally, pending: pending) else { return }
        gateDecision = reason
        if (inputs.decideGate ?? runStop.decideGate)(reason) {
            (inputs.gateProgress ?? .printing(to: inputs.session.recorder)).emit { "the gate's result is decided (\(reason)); stopping child processes and writing the results so far (--stop-when-gate-decided)" }
        }
    }

    /// Call with the lock held. `--stop-when-gate-decided`: how the gate was decided in this run; nil while it is open.
    private(set) var gateDecision: String?

    /// The results of `Inputs.settledBefore` that are not among the mutants given to `run`, each mutant once.
    private var settledTally = Gate.Tally()

    /// Call with the lock held.
    private lazy var acceptedKeys: Set<String> = inputs.config.accepted.keys

    private func report(_ mutant: Mutant, _ status: MutantStatus, seconds: Double, how: String, plain: Bool = false) {
        executedCount += 1
        // One worker and no shared process: there is only one way a mutant can have been run
        // An undetected mutant that is in the accepted file is reported as Accepted at the end: said here too, so
        // that the line does not read as if the acceptance had no effect
        let shown = status.isUndetected && acceptedKeys.contains(mutant.key) ? "\(status.rawValue) (accepted)" : status.rawValue
        let estimate = remainingEstimate()
        progress(String(format: "[%d/%d] #%d %@ %@:%d %@ (%.1fs, %@%@)", executedCount, total,
                        mutant.id, mutant.operator.rawValue, mutant.file, mutant.start.line, shown, seconds, plain ? "" : how + ", ",
                        RemainingTime.format(estimate, formatDuration: RunSession.formatDuration)))
        inputs.session.recorder.mutant(index: executedCount, total: total, mutant: mutant, status: status, seconds: seconds, how: plain ? "" : how, remaining: estimate)
        checkGate()
    }

    /// Call with the lock held. What the mutants without a result still cost, by the kind of run each of them needs.
    private func remainingEstimate() -> RemainingTime.Estimate {
        let waiting = Self.waitingCounts(total: total, executed: executedCount, waiting: schedule.waiting,
                                         sharedGiven: inputs.shared != nil, directOnly: directOnly)
        let (counts, whole) = Self.aloneWaiting(waiting, sharing: sharesProcesses,
                                                waitingAlone: schedule.waitingAlone, shared: schedule.shared, confirm: schedule.confirm,
                                                rechecks: schedule.waitingRechecks,
                                                held: schedule.heldAlone, settled: { results[$0] != nil },
                                                rechecking: { schedule.isRechecking($0) }, whole: { runsAgainstWhole($0) })
        var remaining = remaining
        // A shared process that is still running: its time so far (the start of the process and the runs without
        // mutants included) for the mutants that have had a result since it started. Without this, the estimate
        // during the first process rests on the runs of the mutants alone, which can be a fraction of a second each
        // ("roughly 0s left" while most of the time was still to come).
        if !liveSessions.isEmpty {
            let now = Date()
            for live in liveSessions.values {
                let settled = (executedCount - live.executedAtStart) / liveSessions.count
                if settled > 0 { remaining.shared.add(now.timeIntervalSince(live.start), count: settled) }
            }
        }
        // Before a run against every test was seen in a new process: what such a process costs for narrowed tests,
        // plus the time the whole selection took inside a shared process (the baseline's time holds xcodebuild's)
        if directUsable, let whole = gates.values.map(\.seconds).max() {
            remaining.recheckPrior = (remaining.confirm.average ?? remaining.confirmPrior) + whole
        }
        return remaining.estimate(waitingShared: counts.shared, waitingConfirm: counts.confirm, waitingAlone: counts.alone, waitingAloneWhole: whole,
                                  waitingRecheck: counts.recheck, controlShare: controlShare(),
                                  workers: Self.estimateWorkers(live: liveWorkers.count, dropped: schedule.dropped.count))
    }

    typealias WaitingCounts = (shared: Int, confirm: Int, alone: Int, recheck: Int)

    /// The counts of `waitingCounts` with the mutants that workers run alone now (`held`: those of them without a result
    /// that are not queued again, each once; a held mutant that is rechecked counts as a recheck), and how many of the
    /// runs alone are against the whole selection (`whole`): of the mutants queued for a run alone (and, while shared
    /// processes are not in use, of those that wait for a shared process or a new process, which run alone then) and of
    /// the held ones that are not rechecked. `rechecks`: the mutants queued for a recheck (`Schedule.waitingRechecks`).
    static func aloneWaiting(_ counts: WaitingCounts, sharing: Bool, waitingAlone: [Mutant], shared: [Mutant],
                             confirm: [Mutant], rechecks: [Mutant] = [], held: [Mutant], settled: (Int) -> Bool,
                             rechecking: (Int) -> Bool, whole: (Mutant) -> Bool) -> (counts: WaitingCounts, whole: Int) {
        let queued = waitingAlone + (sharing ? [] : shared + confirm)
        var seen = Set((queued + rechecks).map(\.id))
        let taken = held.filter { !settled($0.id) && seen.insert($0.id).inserted }
        let running = taken.filter { !rechecking($0.id) }
        var counts = counts
        // `waitingCounts` counts a held mutant with those that wait for a shared process (with shared processes) or
        // for a run alone (without them)
        let rechecksRunning = min(taken.count - running.count, sharing ? counts.shared : counts.alone)
        counts.recheck += rechecksRunning
        if sharing {
            let moved = min(running.count, counts.shared - rechecksRunning)
            counts.shared -= rechecksRunning + moved
            counts.alone += moved
        } else {
            counts.alone -= rechecksRunning
        }
        return (counts, (queued + running).filter(whole).count)
    }

    /// Call with the lock held. The share of runs alone that a run without mutants follows (`RemainingTime.controlShare`),
    /// with runs without mutants between mutants; none without.
    private func controlShare() -> Double { controlsApply ? remaining.controlShare : 0 }

    /// Call with the lock held. A mutant that went through a shared process now waits for a run alone.
    private func countSharedThenAlone(_ mutant: Mutant) {
        remaining.sharedThenAlone += 1
        if runsAgainstWhole(mutant) { remaining.sharedThenAloneWhole += 1 }
    }

    /// The mutants without a result (of `total`, `executed` have one) by the run that each still needs, for the
    /// estimate of the time left. Those queued for a run against the whole selection, a run in a new process and a run
    /// alone count first, each at most what is left; while shared processes are in use (given, and not given up for
    /// processes started by the tool: `directOnly`) the rest is in, or waits for, one, and otherwise the rest runs alone.
    static func waitingCounts(total: Int, executed: Int, waiting: (recheck: Int, confirm: Int, alone: Int), sharedGiven: Bool,
                              directOnly: Bool) -> (shared: Int, confirm: Int, alone: Int, recheck: Int) {
        let left = max(total - executed, 0)
        let recheck = min(waiting.recheck, left)
        let confirm = min(waiting.confirm, left - recheck)
        let alone = min(waiting.alone, left - recheck - confirm)
        guard sharedGiven, !directOnly else { return (0, confirm, left - recheck, recheck) }
        return (left - recheck - confirm - alone, confirm, alone, recheck)
    }

    /// The workers that the estimate divides the time left by: those still working, and at least one.
    static func estimateWorkers(live: Int, dropped: Int) -> Int { max(live - dropped, 1) }

    /// Runs `active` (the mutants that compiled). Mutants not in `reached` become NotReached.
    func run(active: [Mutant], reached: Set<Int>) throws {
        var toRun: [Mutant] = []
        for mutant in active {
            guard reached.contains(mutant.id) else {
                results[mutant.id] = MutantResult(mutant: mutant, status: .notReached, killedBy: [], durationSeconds: nil, attempts: 0, detail: nil)
                continue
            }
            if let earlier = settled(mutant) {
                store(mutant, earlier)
                // The warnings that the earlier run gave about the mutant's runs (they are in its report, not in its result)
                warnings.append(contentsOf: earlier.warnings ?? [])
                resumedCount += 1
                resumedIDs.insert(mutant.id)
                continue
            }
            toRun.append(mutant)
        }
        // The detections that are run again after the mutants without a result, so that each resumed part of a run
        // that a time limit cuts short gets further (#491)
        toRun = toRun.filter { !rerunIDs.contains($0.id) } + toRun.filter { rerunIDs.contains($0.id) }
        total = toRun.count
        started = Date()
        let given = Set(active.map(\.id))
        locked {
            settledTally = Gate.Tally(inputs.settledBefore.filter { !given.contains($0.mutant.id) }, accepted: acceptedKeys)
            checkGate()
            // Under the lock: the heartbeat reads the schedule
            schedule.start(toRun, sharedProcesses: sharesProcesses)
        }

        #if DEBUG
        for worker in workers where worker.index > 0 { comparisonStart?.enter() }
        #endif
        let group = DispatchGroup()
        for worker in workers {
            group.enter()
            Thread.detachNewThread { [self] in
                defer { group.leave() }
                do {
                    try work(worker)
                } catch {
                    locked { if failure == nil { failure = error } }
                }
            }
        }
        group.wait()
        if let failure { throw failure }
        locked {
            if let warning = Self.moreInFirstRunWarning(sentBack: sentBack, classes: classes, mutants: toRun) { warnings.append(warning) }
        }

        // Results that need one more run (Timeouts, and detections seen while several workers were running): alone, on the
        // first destination that is left
        locked { parallelPhase = false }
        if workers.count > 1 {
            let end = Date()
            let seconds = end.timeIntervalSince(started)
            let workerSeconds = workers.reduce(0.0) { $0 + (dropTimes[$1.index] ?? end).timeIntervalSince(started) }
            locked { parallelSpan = (breakdown, controlSeconds, seconds, workerSeconds) }
        }
        if !schedule.provisional.isEmpty, !runStop.isStopped {
            locked { schedule.beginSerialPhase() }
            // One at a time, on the first destination that is left (the next one when it is dropped): the runs alone
            // of the provisional results, and what they queue (a run again, a recheck against the whole selection).
            // Nothing else takes from the queues now
            var prepared: Set<Int> = []
            // (Only a worker that is used: one whose tests did not pass without mutants at the start never ran a mutant)
            while !runStop.isStopped, let worker = locked({ workers.first { liveWorkers.contains($0.index) && !schedule.isDropped($0.index) } }) {
                if prepared.insert(worker.index).inserted, inputs.sharedDestination {
                    // Nothing is known about what the parallel runs left behind on a destination that they shared
                    locked { ledgers[worker.index, default: .unknown].runDidNotPass() }
                }
                guard try performNext(worker, provisional: false) else { break }
            }
        }
        // Whatever was handed back when the last worker was dropped is in the queues. Under the lock: the heartbeat
        // reads the results
        locked {
            // Interrupted: what still waits is pending. Otherwise the rest gets no verdict: no destination is left on
            // which the tests pass without mutants, or no run alone at the end gave a result
            for (mutant, why) in schedule.close(interrupted: runStop.isStopped, settled: { results[$0] != nil }) {
                store(mutant, .runnerError, detail: Self.unrunDetail(why), ran: false)
            }
        }
        if let reason = sharedUnusable {
            warnings.append(RunWarning(kind: "sharedProcessUnavailable", message: RunSession.sharedProcessUnavailableMessage(reason, byDefault: inputs.config.sharedProcessByDefault)))
        }
    }

    private func work(_ worker: Worker) throws {
        if worker.index > 0 {
            locked { schedule.hold() }
            let ok = warmUp(worker)
            locked {
                schedule.finish()
                if ok {
                    liveWorkers.append(worker.index)
                    ledgers[worker.index] = ControlLedger()
                }
            }
            #if DEBUG
            comparisonStart?.leave()
            #endif
            guard ok else { return }
        }
        #if DEBUG
        comparisonStart?.wait()
        #endif
        while true {
            if runStop.isStopped || locked({ failure != nil || schedule.isDropped(worker.index) }) { return }
            if try performNext(worker, provisional: workers.count > 1) { continue }
            // Another worker may still hand over mutants that its shared process could not settle
            if locked({ schedule.othersMayHandBack }) {
                usleep(100_000)
                continue
            }
            return
        }
    }

    /// Runs what `takeNext` gave. `provisional`: workers run side by side, so a detection may be decided later.
    private func perform(_ assignment: Schedule.Assignment, worker: Worker, provisional: Bool) throws {
        switch Self.route(assignment) {
        case let .shared(chunk):
            try runShared(chunk, worker: worker)
        case let .confirm(mutant):
            try runConfirm(mutant, worker: worker)
        case let .alone(mutant, note, paused):
            // During a pause the note says which units were paused, and whether the others ran it (`pausedNote`)
            try runAlone(mutant, note: Self.aloneNote(note, paused: paused, pausedNote: pausedNote(mutant)), worker: worker, provisional: provisional,
                         paused: paused)
        }
    }

    /// The note of a run alone: during a pause, the one that says which units were paused (`pausedNote`).
    static func aloneNote(_ note: String?, paused: Bool, pausedNote: @autoclosure () -> String) -> String? {
        paused ? pausedNote() : note
    }

    /// How `perform` runs an assignment of `Schedule.next`.
    enum Route: Equatable {
        case shared([Int])
        /// In a new process that the tool starts.
        case confirm(Int)
        /// `paused`: shared processes are paused, and the run shows whether sharing would pay again.
        case alone(Int, note: String?, paused: Bool)
    }

    enum RoutedRun {
        case shared([Mutant])
        case confirm(Mutant)
        case alone(Mutant, note: String?, paused: Bool)

        var route: Route {
            switch self {
            case let .shared(chunk): return .shared(chunk.map(\.id))
            case let .confirm(mutant): return .confirm(mutant.id)
            case let .alone(mutant, note, paused): return .alone(mutant.id, note: note, paused: paused)
            }
        }
    }

    /// The run that an assignment gets: a recheck goes to a new process when one can be started, and otherwise runs
    /// alone under `xcodebuild`; a mutant that waits for a shared process while sharing is paused runs alone.
    static func route(_ assignment: Schedule.Assignment) -> RoutedRun {
        switch assignment {
        case let .shared(chunk):
            return .shared(chunk)
        case let .paused(mutant, _):
            return .alone(mutant, note: "shared processes are paused", paused: true)
        case let .confirm(mutant):
            return .confirm(mutant)
        case let .alone(mutant, note):
            return .alone(mutant, note: note, paused: false)
        case let .recheck(mutant, direct):
            return direct ? .confirm(mutant) : .alone(mutant, note: recheckNote, paused: false)
        }
    }

    /// Call with the lock held. The run on `worker` did not give the mutant's result: it runs again first. When the
    /// worker was just given up (its destination did not get clean), that says nothing about the mutant and is not
    /// counted towards `Schedule.serialPutBackLimit`.
    private func setBack(_ mutant: Mutant, note: String?, worker: Worker) {
        if schedule.isDropped(worker.index) {
            schedule.runNext(mutant, note: note, interrupted: runStop.isStopped)
        } else {
            schedule.runAgain(mutant, note: note, interrupted: runStop.isStopped)
        }
    }

    /// The detail of a mutant that ends without a verdict (`Schedule.close`).
    static func unrunDetail(_ why: Schedule.Unrun) -> String {
        switch why {
        case .noDestination:
            return "not run: the tests no longer pass without mutants on any destination of this run (see the workerDropped warning)"
        case .putBackLimit:
            return "not run to a verdict: after the workers were done, it had to be run again more than \(Schedule.serialPutBackLimit) times without a result (its tests did not pass by themselves without mutants, a run was stopped before its tests, or the destination was not clean before it)"
        }
    }

    /// The note of a run alone during a pause: the paused units when others go on.
    private func pausedNote(_ mutant: Mutant) -> String {
        locked {
            guard let setup = inputs.shared, setup.units.count > 1, pausedWhileOthersShared[mutant.id] == true, let owing = pausedOwing[mutant.id] else { return "shared processes are paused" }
            let names = owing.sorted().map { setup.units[$0].target.label }
            return "shared processes of \(names.joined(separator: ", ")) are paused, and the other units did not detect it"
        }
    }

    /// The tests once without mutants on a worker's destination.
    private func warmUp(_ worker: Worker) -> Bool {
        if let runner = inputs.runner {
            let ok = runner.control(worker: worker.index, only: nil).passed
            if !ok { locked { warnings.append(RunWarning(kind: "workerDropped", message: "worker \(worker.index + 1) was not used: the tests did not pass there without mutants")) } }
            return ok
        }
        let session = inputs.session
        let log = session.logsDirectory.appendingPathComponent("worker-\(worker.index)-baseline.log")
        let bundle = session.resultsDirectory.appendingPathComponent("worker-\(worker.index)-baseline.xcresult")
        progress("worker \(worker.index + 1): running the tests once without mutants on \(worker.xcode.placeDescription)...")
        guard let outcome = try? worker.xcode.testWithoutBuilding(xctestrun: inputs.xctestrun, environment: [:], resultBundle: bundle, log: log,
                                                                  timeout: inputs.baselineTimeout) else { return false }
        let summary = TestSummary.load(bundle, interruptedBy: runStop)
        try? FileManager.default.removeItem(at: bundle)
        if runStop.isStopped { return false }
        guard outcome.status == 0, !outcome.timedOut, let summary, summary.failedTests == 0, summary.totalTestCount == inputs.evidence.testCount else {
            let message = "worker \(worker.index + 1) (\(worker.xcode.placeDescription)) was not used: the tests did not pass there without mutants, or \(summary?.totalTestCount ?? 0) tests ran instead of \(inputs.evidence.testCount). Log: \(log.path)"
            progress(message)
            locked { warnings.append(RunWarning(kind: "workerDropped", message: message)) }
            return false
        }
        progress(String(format: "worker %d ready (%.1fs)", worker.index + 1, outcome.duration))
        return true
    }

    /// Call with the lock held. The units whose tests reach `mutant`.
    private func reaching(_ mutant: Mutant, units: Int) -> Set<Int> {
        Set((0..<units).filter { entry(mutant, unit: $0) != nil })
    }

    /// The mutant of an assignment that runs it alone (a run alone, or one while shared processes are paused): such
    /// a take decides again whether a mutant that a paused unit left keeps its narrowed tests.
    static func takenAlone(_ assignment: Schedule.Assignment?) -> Mutant? {
        switch assignment {
        case let .alone(mutant, _)?, let .paused(mutant, _)?: return mutant
        default: return nil
        }
    }

    /// The next work for a worker (`Schedule.next` keeps the order), with what taking it changes outside the queues.
    /// Takes the next run for the worker and performs it; false when there is nothing to take. The schedule counts
    /// what the worker took as running until it is finished (`Schedule.heldAlone`).
    private func performNext(_ worker: Worker, provisional: Bool) throws -> Bool {
        guard let assignment = takeNext(worker: worker.index) else { return false }
        defer { locked { schedule.finish(worker: worker.index) } }
        try perform(assignment, worker: worker, provisional: provisional)
        return true
    }

    private func takeNext(worker: Int) -> Schedule.Assignment? {
        locked {
            let everywhere = sharingPausedEverywhere
            let conditions = Self.conditions(sharedUnusable: sharedUnusable, pausedEverywhere: everywhere, pausedUnits: pause.pausedUnits,
                                             mutants: total, workers: workers.count, directUsable: directUsable)
            let assignment = schedule.next(conditions, worker: worker)
            // Decided again on every take (the entry stays): a run put back without a result is taken again, and what
            // the units showed may have changed since
            if let id = Self.unnarrowedOnTake(assignment, pausedReach: leftByPausedReach) { markUnnarrowed(id) }
            if case let .paused(mutant, sentBackBeforePause) = assignment {
                // While shared processes are paused: the next mutant that waits for one, to be run alone. The units
                // whose pause it counts for: those it owes, or (every unit paused) those whose tests reach it
                // Only the units paused now: one that owed it may share again since
                let owed = schedule.takeOwing(mutant.id)
                var owing = owed.intersection(pause.pausedUnits)
                // Whether the other units ran it and did not detect it (what the note of its run says)
                let othersShared = !everywhere && !owing.isEmpty
                if owing.isEmpty, let setup = inputs.shared {
                    owing = Set(setup.units.indices.filter { pause.isPaused($0) && entry(mutant, unit: $0) != nil })
                    // No paused unit reaches it: with every unit paused, its result counts for all of them (as with one
                    // window for the run); otherwise for none, since no paused unit would have run it
                    if owing.isEmpty, pause.allPaused { owing = pause.pausedUnits }
                }
                notePausedTake(mutant.id, owing: owing, othersShared: othersShared)
                if everywhere, !pauseNoted {
                    pauseNoted = true
                    progress("shared processes are paused: crashes and hangs cost more launches than kills save; the next mutants run alone until that changes")
                }
                // A unit sent it back before the other units had run it: what reaches it is not known for certain
                if sentBackBeforePause { markUnnarrowed(mutant.id) }
                // What the two runs without mutants of an earlier process showed holds for a run alone too: a switch that
                // is evaluated equally often in every run of the tests is narrowed to the tests that reach it, also when
                // that is one test (otherwise the run alone would be a run of every test, with the limit of one)
                if let setup = inputs.shared {
                    switch Self.pausedRunReach(mutant.id, classes: classes, units: setup.units.count, owedBy: owed, begunIn: begunIn[mutant.id] ?? [],
                                               reaching: reaching(mutant, units: setup.units.count)) {
                    case .even: markEven([mutant.id])
                    case .all: markUnnarrowed(mutant.id)
                    case .asPlanned: break
                    }
                }
            }
            return assignment
        }
    }

    enum AfterSendingBack: Equatable {
        /// No unit sent the mutant back.
        case notSentBack
        /// Units that have not run it yet may still detect it.
        case wait
        /// Another unit detected it, as confirmed as any detection in a shared process: that is the verdict.
        case detected
        /// Run alone against all tests: no other unit detected it, or one of them could not judge it (a crash, a
        /// hang, an unclear result).
        case alone
    }

    /// What happens to a mutant that the units `sentBackBy` did not run in their shared processes because its switch is
    /// evaluated there before the tests start or unequally often in two runs without mutants. Those units say nothing
    /// for or against a detection elsewhere. `verdicts`: what each unit that has been run said (unit → verdict).
    static func afterSendingBack(_ verdicts: [Int: SharedProcess.Verdict], sentBackBy: Set<Int>, units: Int) -> AfterSendingBack {
        guard !sentBackBy.isEmpty else { return .notSentBack }
        let othersClear = verdicts.allSatisfy { unit, verdict in
            if sentBackBy.contains(unit) { return true }
            switch verdict {
            case .killed, .survived, .unreached: return true
            case .timedOut, .alone, .notRun: return false
            }
        }
        guard othersClear else { return .alone }
        if verdicts.count < units { return .wait }
        return verdicts.values.contains { if case .killed = $0 { return true } else { return false } } ? .detected : .alone
    }

    /// What a detection by one unit says about the units that could not run the mutant: their names and why.
    static func sentBackNote(_ units: [(name: String, reason: String)]) -> String {
        let parts = units.map { unit -> String in
            let why = unit.reason == "launch" ? "its switch is evaluated there before the tests start" : "its switch was evaluated there unequally often in two runs without mutants"
            return "\(unit.name) did not run it (\(why))"
        }
        return parts.joined(separator: "; ") + "; detected by the tests of another target, so it was not run alone against all tests"
    }

    /// The mutants that went to a process of their own because their switch was evaluated more often in the first run
    /// without mutants than in the second (`Classes.moreInFirstRun`), with what may cause it and what the project can
    /// do. Nothing about the verdicts: those mutants were run alone, as every mutant with uneven counts is.
    static func moreInFirstRunWarning(sentBack: [Int: String], classes: [Int: SharedProcess.Classes], mutants: [Mutant]) -> RunWarning? {
        let marked = classes.values.reduce(into: Set<Int>()) { $0.formUnion($1.moreInFirstRun) }
        let found = mutants.filter { sentBack[$0.id] == "uneven" && marked.contains($0.id) }
        guard !found.isEmpty else { return nil }
        var places: [String] = []
        for mutant in found {
            let place = "\(mutant.file):\(mutant.start.line)"
            if !places.contains(place) { places.append(place) }
        }
        let count = found.count == 1 ? "1 mutant was" : "\(found.count) mutants were"
        return RunWarning(kind: "moreInFirstRun", message: "\(count) run alone against all selected tests because the first run without mutants evaluated their switches more often than the second did (\(places.prefix(3).joined(separator: ", "))\(places.count > 3 ? ", …" : "")). In an app-hosted test target, the app's first rendering of its screen does this when the screen calls this code: the app draws it the first time the tests let its main run loop turn, which is in the first run. If the unit tests do not need the screen, a root view that shows nothing while tests run lets these mutants run in shared processes (docs/speed.md, section \"A host app that draws its screen\"). A value computed once per process from code that the tests also call looks the same; that needs the run alone.")
    }

    /// Whether the runs without mutants of earlier shared processes showed the switch to be evaluated equally often
    /// in every run of the tests: every unit has been looked at, none saw it evaluated before the tests or unevenly,
    /// and at least one saw it evaluated at all.
    /// What a run alone during a pause may be narrowed to (#494).
    enum PausedRunReach: Equatable { case even, all, asPlanned }

    /// A mutant run alone during a pause: `.even` when every unit's earlier process showed its switch evaluated
    /// equally often (narrowed to the tests that reach it, also one test). Otherwise, for a mutant that paused units
    /// did not run (`owedBy`): `.all` when a unit showed the switch uneven or evaluated at launch (that outweighs an
    /// earlier begin or even mark); as planned when no shared process began it (`begunIn`) or when every unit whose
    /// tests reach it (`reaching`) began it or showed its switch even; `.all` otherwise, since the even mark may come
    /// from some of those units only. As planned when it is owed by none.
    static func pausedRunReach(_ id: Int, classes: [Int: SharedProcess.Classes], units: Int, owedBy: Set<Int>, begunIn: Set<Int>,
                               reaching: Set<Int>) -> PausedRunReach {
        if isKnownEven(id, classes: classes, units: units) { return .even }
        if owedBy.isEmpty { return .asPlanned }
        if classes.values.contains(where: { $0.launch.contains(id) || $0.uneven.contains(id) }) { return .all }
        if begunIn.isEmpty { return .asPlanned }
        return reaching.allSatisfy { begunIn.contains($0) || classes[$0]?.even.contains(id) == true } ? .asPlanned : .all
    }

    static func isKnownEven(_ id: Int, classes: [Int: SharedProcess.Classes], units: Int) -> Bool {
        classes.count == units
            && classes.values.allSatisfy { !$0.launch.contains(id) && !$0.uneven.contains(id) }
            && classes.values.contains { $0.even.contains(id) }
    }

    /// A process started by the tool ended without a result (the verdict then comes from another run, so nothing in
    /// the report says that it happened): the same files as for a process that makes the tool stop starting hosts
    /// are kept under `logs/<name>`, and the progress output says where.
    /// - Parameter byClass: false when the mutant may well be what ended the process (`--launch-directly`, where the
    ///   process ran this mutant only): such ends are not counted towards `hostEndsInTests`.
    @discardableResult
    private func keepUnfinished(_ directory: URL, name: String, what: String, byClass: Bool = true) -> String {
        let kept = SharedProcess.keepEvidence(sessionDirectory: directory, logs: inputs.session.logsDirectory, name: name, interruptedBy: runStop)
        progress("note: \(what) ended without a result in a process started by the tool; the verdict comes from the run that follows. \(kept.note)")
        guard byClass else { return kept.directory.path }
        // The class of the test that had started last. When processes end in the same class again and again, it is
        // most likely that class's tests that end the process (a crash in the tests' own code, or data on disk
        // that they read), and the warning says so instead of leaving a row of notes
        let started = ((try? String(contentsOf: kept.directory.appendingPathComponent("tests.log"), encoding: .utf8)) ?? "").split(separator: "\n")
        if let last = started.last {
            let name = last.hasPrefix("-[") ? String(last.dropFirst(2).split(separator: " ").first ?? "") : String(last.split(separator: "/").first ?? last)
            locked {
                unfinishedIn[name, default: []].append(kept.directory.path)
                let places = unfinishedIn[name] ?? []
                guard places.count >= 2 else { return }
                warnings.removeAll { $0.kind == "hostEndsInTests" && $0.message.contains(" while a test of \(name) was the last ") }
                warnings.append(RunWarning(kind: "hostEndsInTests", message: "\(places.count) processes started by the tool ended without a result while a test of \(name) was the last that had started. The mutants are not what they have in common (the runs were made again and the verdicts stand): look for a crash in these tests themselves or in what they set up and tear down, and for data on disk that an earlier run left and that these tests read (a new process does not clear the app's files, database or settings). The records, with the crash reports that were found: \(places.joined(separator: ", "))"))
            }
        }
        return kept.directory.path
    }

    /// The directories kept for processes that ended without a result, by the class of the test that had started last.
    private var unfinishedIn: [String: [String]] = [:]

    /// One run without mutants that did not pass, for the warning that gives a destination up: the tests that
    /// failed, or, for a run without a result, the test that was running when it ended (from the log of xcodebuild,
    /// or from `tests.log` of a process started by the tool).
    static func describe(failedControl result: ControlResult) -> String {
        let time = String(format: "%.0f s", result.seconds)
        if !result.crashes.isEmpty || result.failed.contains("?") {
            return "after \(time), " + failureWords(failed: result.failed, crashes: result.crashes)
        }
        if !result.failed.isEmpty {
            return "\(result.failed.count) test\(result.failed.count == 1 ? "" : "s") failed after \(time) (\(result.failed.prefix(3).joined(separator: ", "))\(result.failed.count > 3 ? ", …" : ""))"
        }
        var running: [String] = []
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: result.log, isDirectory: &isDirectory) {
            if isDirectory.boolValue {
                let started = ((try? String(contentsOfFile: result.log + "/tests.log", encoding: .utf8)) ?? "").split(separator: "\n")
                running = started.last.map { [String($0)] } ?? []
            } else if let text = try? String(contentsOfFile: result.log, encoding: .utf8) {
                running = LogWatch.runningTests(in: text)
            }
        }
        let where_ = running.isEmpty ? "" : "; running when it ended: " + running.prefix(3).joined(separator: ", ")
        return "no result after \(time) (the tests did not finish, or the test process ended)\(where_)"
    }

    /// A failure that a runner wrote for a crash of the test process, for the words of the warnings: the same
    /// evidence as the verdicts (`TestSummary.Failure.isCrash`), never an assertion whose message holds the word
    /// "crash" ("… - crash count") without anything having crashed (#640).
    static func isCrashOfTheProcess(_ failure: TestSummary.Failure) -> Bool { failure.isCrash }

    /// A run without mutants that did not pass, in words for a warning: the tests that failed, or that the test
    /// process crashed, with the test that was running when that is known. A failure that names no test (`"?"`) is
    /// said in words.
    static func failureWords(failed: [String], crashes: [TestSummary.Failure]) -> String {
        var seen = Set<String>()
        let named = failed.filter { $0 != "?" && seen.insert($0).inserted }
        if crashes.isEmpty {
            if !named.isEmpty { return named.prefix(3).joined(separator: ", ") }
            return failed.isEmpty ? "no result" : "a failure that names no test"
        }
        let crashed = Array(Set(crashes.filter(\.namesATest).map(\.test))).sorted()
        var words = "the test process crashed"
        if !crashed.isEmpty { words += " in " + crashed.prefix(3).joined(separator: ", ") + (crashed.count > 3 ? ", …" : "") }
        // What the runner read about the crash (the tests that were running, the signal), without its "crashed: "
        // Its first line: a result bundle's text of a crash goes on with stack frames
        if let first = crashes.first?.message.split(whereSeparator: \.isNewline).first.map(String.init), !first.isEmpty {
            var detail = first.hasPrefix("crashed: ") ? String(first.dropFirst("crashed: ".count)) : first
            if detail.count > 300 { detail = String(detail.prefix(300)) + "…" }
            words += ": " + detail
        }
        // The tests that failed besides the crash (an entry of the crash itself, such as the host's, is not one)
        let ofTheCrash = Set(crashes.map(\.test))
        let others = named.filter { !ofTheCrash.contains($0) }
        if !others.isEmpty { words += "; tests that failed as well: " + others.prefix(3).joined(separator: ", ") + (others.count > 3 ? ", …" : "") }
        return words
    }

    /// A picture of the simulator's screen, taken when its destination is given up: a system dialog over the app (a
    /// permission request) stops tests whatever the mutant, and nothing in a log shows it. nil if the destination
    /// is not a simulator or no picture could be taken.
    private func screenshot(_ worker: Worker) -> String? {
        guard inputs.runner == nil,
              let udid = worker.xcode.simulatorUDID ?? SimulatorCheck.simulator(forDestination: worker.xcode.options.destination, interruptedBy: runStop)?.udid else { return nil }
        let file = inputs.session.logsDirectory.appendingPathComponent("worker-\(worker.index)-dropped-screen.png")
        try? FileManager.default.removeItem(at: file)
        guard let result = try? Subprocess.capture(["xcrun", "simctl", "io", udid, "screenshot", file.path], timeout: 30, interruptedBy: nil),
              result.status == 0, FileManager.default.fileExists(atPath: file.path) else { return nil }
        return file.path
    }

    /// The text added to the reason why hosts are no longer started by the tool: where the evidence of the process
    /// that failed is kept. (The session directory is used again by the next process.)
    static func keepEvidence(of outcome: SharedProcess.SessionResult, directory: URL, logs: URL, number: Int, interruptedBy stop: RunStop?) -> String {
        let kept = SharedProcess.keepEvidence(sessionDirectory: directory, logs: logs, name: "direct-launch-\(number)", interruptedBy: stop)
        return ". " + kept.note
    }

    /// `reason` with the paths of the session directory replaced by those of the copies that are kept.
    static func reasonWithEvidence(_ reason: String, of outcome: SharedProcess.SessionResult, directory: URL, logs: URL, number: Int,
                                   interruptedBy stop: RunStop?) -> String {
        reasonWithEvidence(reason, of: outcome, directory: directory, logs: logs, name: "direct-launch-\(number)", interruptedBy: stop)
    }

    static func reasonWithEvidence(_ reason: String, of outcome: SharedProcess.SessionResult, directory: URL, logs: URL, name: String,
                                   interruptedBy stop: RunStop?) -> String {
        let kept = SharedProcess.keepEvidence(sessionDirectory: directory, logs: logs, name: name, interruptedBy: stop)
        return reason.replacingOccurrences(of: directory.path, with: kept.directory.path) + ". " + kept.note
    }

    /// The reason to stop starting hosts after a run in a host started by the tool, outside the shared processes
    /// (whose own handling gives up on any `unusable`): a host whose app stayed in the background. The next one would
    /// go the same way. nil for any other outcome, which says nothing about later hosts.
    static func backgroundGiveUpReason(_ outcome: SharedProcess.SessionResult) -> String? {
        outcome.stoppedInBackground ? outcome.unusable : nil
    }

    /// Gives up starting hosts after `outcome` when `backgroundGiveUpReason` says so. The evidence is kept under
    /// `name`, which is the run's own: several workers can get here at once, and only the first gives up.
    private func giveUpAfterBackground(_ outcome: SharedProcess.SessionResult, worker: Worker? = nil, directory: URL, name: String) {
        guard let reason = Self.backgroundGiveUpReason(outcome), locked({ directUnusable == nil }) else { return }
        let text = Self.reasonWithEvidence(reason, of: outcome, directory: directory, logs: inputs.session.logsDirectory, name: name, interruptedBy: runStop)
        locked {
            if let worker { disableDirectLaunch(worker, reason: text) }
            else { giveUpDirectLaunch(text) }
        }
    }

    /// Call with the lock held. A failed control on one simulator says nothing about the others.
    private func disableDirectLaunch(_ worker: Worker, reason: String) {
        guard directOnly, workers.count > 1 else { giveUpDirectLaunch(reason); return }
        directGate[worker.index] = false
        let message = "--launch-directly: worker \(worker.index + 1) will use xcodebuild. \(reason)"
        warnings.append(RunWarning(kind: "directLaunchUnavailable", message: message))
        progress(message)
    }

    /// Call with the lock held. The tool stops starting test hosts itself; `xcodebuild` starts them from here on.
    private func giveUpDirectLaunch(_ reason: String) {
        guard directUnusable == nil else { return }
        directUnusable = reason
        sessionLauncher = .xcodebuild
        if launchDirectly != nil {
            launchDirectly?.unavailable = reason
            let message = "--launch-directly: the tool stops starting the test host itself, so every later mutant runs under xcodebuild. The results are not affected; each mutant costs a launch by xcodebuild instead. Why: \(reason)\(reason.hasSuffix(".") ? "" : ".")"
            progress(message)
            warnings.append(RunWarning(kind: "directLaunchUnavailable", message: message))
            return
        }
        schedule.abandonDirectLaunch()
        let message = "xcmutate could not start the test host itself, so xcodebuild starts it from here on. The results are not affected; each later shared process, and each mutant that passes in one, costs a launch by xcodebuild instead (seconds each). Why: \(reason)\(reason.hasSuffix(".") || reason.hasSuffix("|") ? "" : ".")"
        progress(message)
        warnings.append(RunWarning(kind: "directLaunchUnavailable", message: message))
    }

    // MARK: The tests without mutants, between mutants

    /// Several workers on one destination disturb each other, so a run without mutants proves nothing there while
    /// they run side by side; what they detect is run again alone at the end instead.
    private var controlsApply: Bool {
        inputs.confirmation != .none && !(inputs.sharedDestination && workers.count > 1 && parallelPhase)
    }

    /// Detected results seen while workers run side by side are decided by one more run alone at the end.
    private var confirmsSerially: Bool {
        workers.count > 1 && parallelPhase && inputs.confirmation != .none && (inputs.sharedDestination || inputs.confirmation == .all)
    }

    /// Call with the lock held, after a run with a mutant on `worker`'s destination.
    /// - Parameter failed: the tests that failed in a run that did not pass, as the report names them.
    private func noteRun(_ worker: Worker, passed: Bool, mutant: Mutant?, failed: [String] = []) {
        if passed {
            justNotPassed[worker.index] = nil
            ledgers[worker.index, default: .unknown].mutantRunPassed()
        } else {
            ledgers[worker.index, default: .unknown].runDidNotPass()
            if let mutant { lastNotPassed[worker.index] = mutant }
            justNotPassed[worker.index] = mutant
            lastFailedSuites[worker.index] = inputs.selector?.suiteIdentifiers(ofFailedTests: failed) ?? []
        }
    }

    /// Call with the lock held. A run alone ended: `noteRun`, and the share of runs alone that a run without mutants
    /// follows (`RemainingTime.controlShare`): every run that did not pass, also one whose result waits or that is repeated.
    private func noteAloneRun(_ worker: Worker, passed: Bool, mutant: Mutant, failed: [String] = []) {
        noteRun(worker, passed: passed, mutant: mutant, failed: failed)
        remaining.ranAlone(passed: passed)
    }

    /// The timeout of one run of these suites (nil: the whole selection) in a process of its own.
    private func timeout(for selected: [String]?) -> Double {
        inputs.timeouts?.timeout(for: selected) ?? inputs.timeout
    }

    /// The part of a narrowed selection that one unit runs: the tests without the target's name, and their number.
    /// nil if none of the suites are in that unit.
    private func unitSelection(_ identifiers: [String], unit: Int) -> (only: [String], tests: Int?, identifiers: [String])? {
        guard let setup = inputs.shared else { return nil }
        let prefix = setup.units[unit].target.blueprintName + "/"
        if setup.units.count == 1 {
            return (identifiers.map { $0.hasPrefix(prefix) ? String($0.dropFirst(prefix.count)) : $0 }, inputs.selector?.testCount(of: identifiers), identifiers)
        }
        let own = identifiers.filter { $0.hasPrefix(prefix) }
        guard !own.isEmpty, let tests = inputs.selector?.testCount(of: own) else { return nil }
        return (own.map { String($0.dropFirst(prefix.count)) }, tests, own)
    }

    /// One run without mutants on `worker`'s destination, of the whole selection or of some suites.
    /// A run without mutants: whether it passed, the tests that failed (`"?"` for a failure that names no test), its
    /// log, how long it took, and the failures that were crashes of the test process (`TestSummary.Failure.isCrash`),
    /// for the words of the warnings.
    typealias ControlResult = (passed: Bool, failed: [String], log: String, seconds: Double, crashes: [TestSummary.Failure])

    private func control(_ worker: Worker, number: Int, scope: ControlScope) -> ControlResult {
        let only = scope.identifiers
        locked { runningControls[worker.index] = .some(nil) }
        defer { locked { runningControls[worker.index] = nil } }
        if let runner = inputs.runner {
            let result = runner.control(worker: worker.index, only: only)
            return (result.passed, result.failed, result.log, result.seconds, [])
        }
        let session = inputs.session
        let limit = timeout(for: only)
        // In a process that the tool starts itself, where that is known to work on this destination (much faster)
        if let setup = inputs.shared, locked({ directUnusable == nil && directGate[worker.index] == true && xcodebuildControlNext.remove(worker.index) == nil }) {
            locked { launchDirectly?.directControls += 1 }
            let start = Date()
            var counts: [Int: Int] = [:]
            var failed: [String] = []
            var log = ""
            var complete = true
            for unit in setup.units.indices {
                var entry = SharedProcess.Entry(id: -1, only: nil, tests: nil)
                if let only {
                    // None of these suites are in this unit: nothing to run there
                    guard let part = unitSelection(only, unit: unit) else { continue }
                    entry = SharedProcess.Entry(id: -1, only: part.only, tests: part.tests)
                }
                let directory = session.sessionsDirectory.appendingPathComponent("between-w\(worker.index)-\(unit)")
                guard let outcome = try? SharedProcess.runSession(.single(entry, active: nil, trace: nil), setup: setup,
                                                                  unit: unit, launcher: .direct, expectedTests: nil, xcode: worker.xcode, directory: directory,
                                                                  singleTimeout: limit) else {
                    complete = false
                    break
                }
                guard outcome.unusable == nil, let single = outcome.events.single else {
                    // The process ended without a result: what it left is kept (the directory is used again)
                    if !runStop.isStopped { log = keepUnfinished(directory, name: "direct-between-w\(worker.index)-\(number)", what: "a run without mutants") }
                    complete = false
                    break
                }
                log = outcome.log
                counts[unit] = single.tests
                failed += single.failed
                if single.status != "pass" { complete = false }
                if let tests = entry.tests, single.tests != tests { complete = false }
            }
            let known = locked { unitTests }
            let countsFit = only != nil ? !counts.isEmpty : setup.countsAgree(counts) && (known.count != counts.count || known == counts)
            return (complete && failed.isEmpty && countsFit, failed, log, Date().timeIntervalSince(start), [])
        }
        let log = session.logsDirectory.appendingPathComponent("between-w\(worker.index)-\(number).log")
        let bundle = session.resultsDirectory.appendingPathComponent("between-w\(worker.index).xcresult")
        locked { runningControls[worker.index] = log }
        var xcode = worker.xcode
        var expected = inputs.evidence.testCount
        if let only, let tests = inputs.selector?.testCount(of: only) {
            xcode.options.onlyTesting = only
            expected = tests
        }
        guard let outcome = try? xcode.testWithoutBuilding(xctestrun: inputs.xctestrun, environment: [:], resultBundle: bundle, log: log,
                                                           timeout: limit) else { return (false, [], log.path, 0, []) }
        let summary = outcome.timedOut ? nil : TestSummary.load(bundle, interruptedBy: runStop)
        try? FileManager.default.removeItem(at: bundle)
        let passed = outcome.status == 0 && !outcome.timedOut && summary?.failedTests == 0 && summary?.totalTestCount == expected
        if passed { try? FileManager.default.removeItem(at: log) }
        return (passed, summary?.failures.map(\.test) ?? [], log.path, outcome.duration, passed ? [] : summary?.failures.filter(Self.isCrashOfTheProcess) ?? [])
    }

    /// The run without mutants that is due on `worker`'s destination before a run of `wanted`; nil if none is.
    /// Call with the lock held.
    /// - Parameter forced: the destination is in doubt (a RunnerError): one run is due whatever is known.
    private func dueControl(_ worker: Worker, wanted: ControlScope?, forced: Bool) -> ControlScope? {
        var due = controlsApply ? wanted.flatMap { ledgers[worker.index, default: .unknown].missing(for: $0) } : nil
        if due == nil, forced { due = wanted ?? .all }
        guard case let .only(identifiers) = due else { return due }
        // With them, the suites of the tests that the last run that did not pass saw failing: when that run left
        // something behind, they are where it shows first, and the warning then names the mutant that caused it
        let all = Array(Set(identifiers + (lastFailedSuites[worker.index] ?? []))).sorted()
        // A suite whose number of tests is not known cannot be checked: the whole selection then
        return inputs.runner != nil || inputs.selector?.testCount(of: all) != nil ? .only(all) : .all
    }

    /// After a run without mutants that did not pass: removes what appeared in the work copy since the baseline, so
    /// that the next run starts where the baseline passed. Only with one worker: with several, a test of another
    /// worker may be writing there at this moment, and removing its files could fail it. The verdicts do not rest on
    /// this: the next run without mutants still has to pass. Returns what was removed. Call without the lock held.
    private func removeLeftovers() -> [String] {
        guard let leftovers = inputs.leftovers, workers.count == 1 else { return [] }
        let (removed, failed) = leftovers.removeAppeared()
        if !removed.isEmpty { cleanupProgress("removed what tests left in the work copy since the baseline: \(WorkCopyLeftovers.describe(removed))") }
        if !failed.isEmpty { cleanupProgress("could not remove what tests left in the work copy: \(WorkCopyLeftovers.describe(failed))") }
        locked { notRemovable = Set(failed) }
        return removed
    }

    /// What appeared in the work copy since the baseline and is there now (nil: not known).
    private func leftoversStillThere() -> [String]? { inputs.leftovers?.appeared() }

    /// Where a run took place, for a warning about it: nothing when there is one worker.
    static func workerPlace(_ worker: Worker, of count: Int) -> String {
        count > 1 ? " on worker \(worker.index + 1) (\(worker.xcode.placeDescription))" : ""
    }

    /// What a run without mutants that did not pass showed, for the warnings about state left behind.
    struct ControlFailure: Equatable {
        /// The run named a test that failed.
        var namesAFailedTest: Bool
        /// A model runner gave the result and what it says is taken as it is (`MutantRunning.readsLikeXcodebuild`
        /// false): the run shows a failed test even when it names none.
        var takenAsItIs: Bool

        /// A test is known to have failed: evidence of state left behind. A run of `xcodebuild` without a result is
        /// not (the destination may not have been ready: a host that was stopped a moment ago is still going down).
        var showsAFailedTest: Bool { namesAFailedTest || takenAsItIs }
    }

    /// The warning that a run without mutants that did not pass gets.
    enum LeakWarning: Equatable {
        /// `stateLeak`: a test failed: the run before it left state behind, or the test does not always pass.
        case stateLeak
        /// `possibleStateLeak`: the run ended without a result directly after a run that did not pass. Said as a
        /// possibility; nothing is blamed and no verdict rests on it.
        case possibleStateLeak
        case none
    }

    /// A model runner gives the results, and what it says is taken as it is (`MutantRunning.readsLikeXcodebuild`).
    private var resultsTakenAsTheyAre: Bool { inputs.runner.map { !$0.readsLikeXcodebuild } ?? false }

    /// How a run without mutants that did not pass is read for the warnings.
    private func controlFailure(failed: [String]) -> ControlFailure {
        ControlFailure(namesAFailedTest: !failed.isEmpty, takenAsItIs: resultsTakenAsTheyAre)
    }

    /// `ensureClean`: the warning for a run without mutants that did not pass. Only the first attempt warns (the next
    /// ones follow a run without mutants, not a mutant's run). A run made because the last run was a RunnerError
    /// (`healthCheck`) warns about state left behind only where runs without mutants apply (not with
    /// `--confirm-kills none`).
    static func leakWarning(_ failure: ControlFailure, attempt: Int, healthCheck: Bool, controlsApply: Bool) -> LeakWarning {
        guard attempt == 1 else { return .none }
        if !healthCheck || controlsApply, failure.showsAFailedTest { return .stateLeak }
        // Without a result, but directly after a mutant's run that did not pass: said as a possibility (not for what a
        // model says, which is taken as it is)
        if !failure.namesAFailedTest, !failure.takenAsItIs { return .possibleStateLeak }
        return .none
    }

    /// `standsAlone`: the suites failed by themselves without mutants (`first`) and passed later. That names state left
    /// behind when the first failure showed a failed test, unless a `stateLeak` warning was given for it since (by the
    /// runs without mutants in between).
    static func standsAloneWarns(first: ControlFailure, warnedSince: Bool) -> Bool {
        first.showsAFailedTest && !warnedSince
    }

    /// Call with the lock held. The tests failed without mutants after a run that did not pass: a `stateLeak` warning
    /// that names the mutant of that run, or, when that mutant's run is still the last one on this destination and a
    /// warning names it already, one more sentence in that warning. (Internal for its tests.)
    func warnStateLeft(_ worker: Worker, failed: [String], log: String, removed: [String] = [], crashes: [TestSummary.Failure] = []) {
        let result = (failed: failed, log: log)
        let culprit = lastNotPassed[worker.index]
        let place = Self.workerPlace(worker, of: workers.count)
        let tests = Self.failureWords(failed: failed, crashes: crashes)
        // A mutant that a warning names already, whose run is the last one on this destination (its run was made
        // again, as for a crash): that warning gets this failure too, rather than a second one like it. A failure after
        // other runs is a warning of its own
        stateLeakEvents += 1
        if let culprit, justNotPassed[worker.index]?.key == culprit.key,
           let index = warnings.lastIndex(where: { $0.kind == "stateLeak" && $0.key == culprit.key }) {
            var again = " The tests failed once more without mutants after a run of this mutant\(place) (\(tests))."
            if !removed.isEmpty { again += " Removed before the next run: \(WorkCopyLeftovers.describe(removed))." }
            again += " Log: \(result.log)"
            warnings[index].message += again
            cleanupProgress("state left behind, again:" + again)
            return
        }
        var message = "After the run of \(culprit.map { "mutant #\($0.id) (\($0.file):\($0.start.line), \($0.key))" } ?? "a mutant"), the tests failed once without mutants\(place) (\(tests))."
        if crashes.isEmpty {
            message += " Either that run left state behind (a file, UserDefaults, a database) that fails a test by itself, or a test named here does not always pass (random inputs, the time, the order of tests); the tool cannot tell which. The tests were run again without mutants until they passed before the next mutant, so that this failure is not counted as a detection. If the test creates state, make it remove what it creates, also when it fails; if it passes and fails without a change, make its result the same in every run."
        } else {
            // A crash without mutants says little about the run before it: a test that crashes now and then (memory
            // that it corrupts, a race, a fault in the runtime) gives the same picture as state that makes a test crash
            message += " A test that crashes now and then whatever the mutant (memory that it corrupts, a race, a fault in the runtime or a library) is as likely a cause as state that that run left behind (a file, UserDefaults, a database) and that makes a test crash; the tool cannot tell which. The tests were run again without mutants until they passed before the next mutant, so that this failure is not counted as a detection. To find a test that crashes now and then, run the tests without mutants several times and read the logs of the crashes; if a test creates state, make it remove what it creates, also when it fails."
        }
        if !removed.isEmpty {
            message += " Files that had appeared in the work copy since the baseline were removed before the next run: \(WorkCopyLeftovers.describe(removed))."
        } else if let left = leftoversStillThere(), !left.isEmpty {
            // Only what was seen: with several workers nothing is removed; with one, a removal was tried after the run
            // that failed, and a file is either one that it could not remove or one that appeared after it
            if workers.count > 1 {
                message += " Files that appeared in the work copy since the baseline: \(WorkCopyLeftovers.describe(left)) (not removed: \(workers.count) workers use the work copy)."
            } else {
                let failed = left.filter { notRemovable.contains($0) }
                let later = left.filter { !notRemovable.contains($0) }
                if !failed.isEmpty { message += " Files that appeared in the work copy since the baseline could not be removed: \(WorkCopyLeftovers.describe(failed))." }
                if !later.isEmpty { message += " Files appeared in the work copy after the last removal and are there: \(WorkCopyLeftovers.describe(later))." }
            }
        }
        message += " Log: \(result.log)"
        cleanupProgress("state left behind: " + message)
        warnings.append(RunWarning(kind: "stateLeak", message: message, key: culprit?.key))
    }

    /// The warning for a destination that is given up. The mutants are not the cause here (the tests fail without
    /// them, three times in a row), so the text says what the runs showed and where to look.
    static func droppedMessage(who: String, destination: String, attempts: Int, notPassed: [String], logs: [String], screenshot: String?, isSimulator: Bool,
                               leftovers: (removed: [String], still: [String]) = ([], []), machine: String? = nil) -> String {
        var message = "\(who) (\(destination)) was not used any further: the tests did not pass without mutants in \(attempts) runs in a row after a mutant's run"
        if !notPassed.isEmpty { message += " (" + notPassed.joined(separator: "; ") + ")" }
        message += ". The mutants that were left were not run (RunnerError) and are not in the score."
        if !leftovers.removed.isEmpty { message += " Files that had appeared in the work copy since the baseline were removed between these runs: \(WorkCopyLeftovers.describe(leftovers.removed))." }
        if !leftovers.still.isEmpty { message += " Files that appeared in the work copy since the baseline and are still there: \(WorkCopyLeftovers.describe(leftovers.still)); a test that finds them may be what fails." }
        message += logs.isEmpty ? " No log of these runs was kept." : " Logs: " + logs.joined(separator: ", ") + "."
        if let screenshot { message += " The simulator's screen at that moment: \(screenshot)." }
        if let machine { message += " " + machine }
        if isSimulator {
            message += " What to check: whether a system dialog is on the simulator's screen (a permission request for the camera, notifications, the location or the like stops the tests whatever the mutant; grant it beforehand with `xcrun simctl privacy <UDID> grant <service> <bundle id>`), whether the simulator is still booted, and whether the tests pass there when run by hand."
        } else {
            message += " What to check: whether the tests pass there when run by hand, and what the logs say about the tests named above."
        }
        return message
    }

    /// Call with the lock held. A process ended without a result directly after a mutant's run that did not pass.
    /// That can be the destination (a host that is still going down), and it can be what the mutant's run left on
    /// disk: a new process does not clear the app's data (files, a database, settings), and a test that reads them
    /// can end the next process. Not known which, so the
    /// warning says it as a possibility, once per mutant; nothing is blamed and no verdict rests on it.
    private func warnPossibleStateLeft(_ worker: Worker, what: String, log: String, machine: String? = HostLoad.read()?.sentence) {
        guard !resultsTakenAsTheyAre, let culprit = justNotPassed[worker.index], namedAsPossibleLeak.insert(culprit.id).inserted else { return }
        let place = Self.workerPlace(worker, of: workers.count)
        let message = "Directly after the run of mutant #\(culprit.id) (\(culprit.file):\(culprit.start.line), \(culprit.key)), in which the tests did not pass, \(what) ended without a result\(place). The mutant's run may have left state behind that a new process does not clear: data of the app on disk (files, a database, settings), which a test of the next process then trips over. It may also be the destination (a host that had not gone down yet). The run was made again, so no verdict depends on it; if this warning comes often, make the tests set up and remove the data they use."
            + (machine.map { " " + $0 } ?? "") + " Record: \(log.isEmpty ? "none" : log)"
        cleanupProgress("possibly state left behind: " + message)
        warnings.append(RunWarning(kind: "possibleStateLeak", message: message, key: culprit.key))
    }

    /// Before a run of the tests of `wanted` with a mutant: those of them that have not passed without mutants on
    /// this destination since the last run that did not pass are run without mutants until they pass (three times
    /// at most). `wanted` nil: nothing is needed for the run that follows (only a destination in doubt is checked).
    /// Returns false if the worker cannot go on: the tests did not pass (the worker is dropped), or the tool was
    /// interrupted.
    /// `--confirm-kills restore`: runs without mutants replaced by putting the snapshot back, and why it was not done.
    private(set) var restoredStates = 0
    /// `restoreCalendarNotPassed` was given (once per run).
    private var warnedCalendarNotPassed = false
    private(set) var restoreFallbacks: [String: Int] = [:]

    private func ensureClean(_ worker: Worker, scope wanted: ControlScope?, allowRestore: Bool = true) -> Bool {
        // After a RunnerError the destination itself is in doubt, whatever --confirm-kills says: a destination that
        // stopped working fails every mutant within seconds and would take most of the queue from the healthy workers
        let healthCheck = locked { schedule.lastRunnerError[worker.index] != nil }
        let attempts = 3
        var lastLog = ""
        var notPassed: [String] = []
        var logs: [String] = []
        var removedBetween: [String] = []
        /// Suites failed by themselves without mutants: the next attempt runs every test (what was left behind may be
        /// something that only another suite removes).
        var widen = false
        /// `--confirm-kills restore` found a calendar of holidays that the system added after the snapshot: every test
        /// is run, and the calendar becomes part of the snapshot once that run passes.
        var calendarPending = false
        for attempt in 1...attempts {
            // A failing run without mutants puts every test in doubt again: the next attempt covers all of `wanted`
            guard var scope = locked({ dueControl(worker, wanted: wanted, forced: healthCheck && schedule.lastRunnerError[worker.index] != nil) }) else { return true }
            if widen { scope = .all }
            // `--confirm-kills restore`: the destination back in the state from which the baseline passed, instead of
            // a run that shows that what the last run left fails nothing. Not after a RunnerError (the destination
            // itself is in doubt then, and only a run shows that it works), and not for the final baseline.
            if allowRestore, attempt == 1, !healthCheck, worker.index == 0, let restore = inputs.restore {
                let start = Date()
                let problem = restore.putBack()
                let restored: Bool = locked {
                    controlSeconds += Date().timeIntervalSince(start)
                    if let problem {
                        restoreFallbacks[problem, default: 0] += 1
                        return false
                    }
                    restoredStates += 1
                    justNotPassed[worker.index] = nil
                    ledgers[worker.index, default: .unknown].controlPassed(.all)
                    return true
                }
                if restored { return true }
                if problem == SimulatorRestore.calendarAddedReason {
                    calendarPending = true
                    widen = true
                    scope = .all
                }
            }
            let number = locked { () -> Int in controlRuns += 1; return controlRuns }
            let result = control(worker, number: number, scope: scope)
            if runStop.isStopped { return false }
            lastLog = result.log
            var removed: [String] = []
            if !result.passed {
                notPassed.append("run \(notPassed.count + 1): " + Self.describe(failedControl: result))
                if !result.log.isEmpty, !logs.contains(result.log) { logs.append(result.log) }
                // What a test left in the work copy goes before the next try
                removed = removeLeftovers()
                removedBetween.append(contentsOf: removed)
            }
            let stop: Bool = locked {
                controlSeconds += result.seconds
                if result.passed {
                    justNotPassed[worker.index] = nil
                    ledgers[worker.index, default: .unknown].controlPassed(scope)
                    // Only the run right after the copy was put back starts from the state that later restores give
                    if calendarPending, attempt == 1, scope == .all { inputs.restore?.adoptPendingCalendar() }
                    // These suites pass by themselves: a later failure of exactly them needs no further check
                    if let identifiers = scope.identifiers { noteStanding(identifiers, true) }
                    schedule.lastRunnerError[worker.index] = nil
                    lastFailedSuites[worker.index] = nil
                    return true
                }
                ledgers[worker.index, default: .unknown].runDidNotPass()
                if !controlFailure(failed: result.failed).showsAFailedTest { runsWithoutResult += 1 }
                // A run without a result (no test is known to have failed) is not evidence of state left behind: the
                // destination was not ready (a host that was stopped a moment ago is still going down). It is run
                // again like any other; the warning is for a test that failed (`leakWarning`)
                // After the copy was put back, a calendar of holidays was the only difference the comparison saw. A
                // failure of that run may come from that calendar or from what the last mutant left outside what is
                // compared: `restoreCalendarNotPassed` says both, and the calendar is not taken (a run without a result, as when the host was
                // still going down, is run again like any other)
                let afterPutBack = calendarPending && attempt == 1 && controlFailure(failed: result.failed).showsAFailedTest
                if afterPutBack {
                    // From here on as with auto: the next attempts run the tests that are due, not every test
                    inputs.restore?.refusePendingCalendar()
                    calendarPending = false
                    widen = false
                }
                if afterPutBack, !warnedCalendarNotPassed {
                    warnedCalendarNotPassed = true
                    let culprit = justNotPassed[worker.index].map { " (of mutant #\($0.id), \($0.file):\($0.start.line), \($0.key))" } ?? ""
                    let message = "--confirm-kills restore: after the snapshot was put back, the tests without mutants did not pass: \(Self.describe(failedControl: result)). The only difference from the snapshot that the comparison saw was a calendar of holidays that the system added after it. The cause may be that calendar (a test that depends on the simulator's calendars), state that the last run\(culprit) left and the copy neither puts back nor compares, or a test that does not give the same result from the same state. The calendar is not taken into the snapshot for the rest of the run, and while it is there, the runs without mutants after failing runs are made as with auto. The system adds that calendar to a new simulator after its first boot: a snapshot taken on a simulator that has had it for a while avoids this"
                    cleanupProgress(message)
                    warnings.append(RunWarning(kind: "restoreCalendarNotPassed", message: message))
                }
                // That warning names the last mutant as one possible cause; `stateLeak` would state it as the cause
                switch afterPutBack ? .none : Self.leakWarning(controlFailure(failed: result.failed), attempt: attempt, healthCheck: healthCheck, controlsApply: controlsApply) {
                case .stateLeak: warnStateLeft(worker, failed: result.failed, log: result.log, removed: removed, crashes: result.crashes)
                case .possibleStateLeak: warnPossibleStateLeft(worker, what: "a run of the tests without mutants", log: result.log)
                case .none: break
                }
                if let identifiers = scope.identifiers {
                    // Whatever was known about these suites passing by themselves is in doubt again; and before the
                    // destination is given up, every test is run once (it removes what a single suite cannot)
                    forgetStanding(of: identifiers)
                    widen = true
                }
                return false
            }
            // Whatever else of `wanted` is due is run by the next turn of the loop (nothing, as a rule)
            if stop, locked({ dueControl(worker, wanted: wanted, forced: false) }) == nil { return true }
        }
        if locked({ dueControl(worker, wanted: wanted, forced: schedule.lastRunnerError[worker.index] != nil) }) == nil { return true }
        _ = lastLog
        let picture = screenshot(worker)
        let still = leftoversStillThere() ?? []
        // On Linux: the load and the memory of the machine (a crash handler of the host can take both)
        let machine = HostLoad.read()?.sentence
        locked {
            let othersLeft = workers.contains { $0.index != worker.index && !schedule.isDropped($0.index) }
            let handedBack = schedule.drop(worker: worker.index, othersLeft: othersLeft)
            liveWorkers.removeAll { $0 == worker.index }
            if parallelPhase { dropTimes[worker.index] = Date() }
            let message = Self.droppedMessage(who: workers.count > 1 ? "Worker \(worker.index + 1)" : worker.xcode.options.runner == .swiftpm ? "This machine" : "The destination",
                                              destination: worker.xcode.placeDescription,
                                              attempts: attempts, notPassed: notPassed, logs: logs, screenshot: picture,
                                              isSimulator: worker.xcode.options.destination.contains("Simulator") || picture != nil,
                                              leftovers: (removedBetween, still), machine: machine)
            progress(message)
            warnings.append(RunWarning(kind: "workerDropped", message: message))
            // A RunnerError that this destination produced just before says nothing about the mutant: another worker runs it
            if let item = handedBack { forget(item.mutant) }
        }
        return false
    }

    /// After the last mutant: on every destination where a run did not pass and the whole selection has not passed
    /// without mutants since, it is run without mutants (as before a mutant that runs every test). Returns the workers on
    /// which the last run now is a passing run of the whole selection without mutants; the final baseline has
    /// nothing to add there.
    func settleDestinations() -> Set<Int> {
        guard !runStop.isStopped else { return [] }
        for worker in workers where locked({ liveWorkers.contains(worker.index) }) { _ = ensureClean(worker, scope: .all, allowRestore: false) }
        return locked { Set(liveWorkers.filter { ledgers[$0]?.isDirectlyAfterControl(of: .all) == true && ledgers[$0]?.missing(for: .all) == nil }) }
    }

    // MARK: Shared processes

    /// Runs `chunk` through every unit. A mutant is settled when every unit has a verdict for it.
    private func runShared(_ chunk: [Mutant], worker: Worker) throws {
        guard let setup = inputs.shared else { return }
        let units = setup.units
        var verdicts: [Int: [Int: SharedProcess.Verdict]] = [:]
        // Recorded, or handed to another queue
        var settled: Set<Int> = []
        /// Mutant → the units that did not run it because its switch is evaluated there before the tests start or
        /// unequally often in two runs without mutants ("launch", "uneven"). With several units the others still run
        /// it: a detection there that is confirmed as any other stands; otherwise it is run alone against all tests.
        var sentBackBy: [Int: [Int: String]] = [:]
        /// Mutant → the units that did not run it because they were paused while the others went on (#494). As for a
        /// unit that sent it back, a detection by another unit stands; otherwise it goes back to wait, owed by them.
        var pausedBy: [Int: Set<Int>] = [:]
        /// Mutants that the units that ran them did not detect and that paused units still owe: they wait again.
        var owedBack: [Int: Set<Int>] = [:]

        /// Call with the lock held. Unit `unit` is paused: the mutants of `todo` that it has not judged are left to the
        /// other units.
        func leaveToOthers(_ todo: [Mutant], unit: Int) {
            // What an earlier process of the unit showed holds while it is paused: a mutant whose switch is evaluated
            // there before the tests or unequally often is sent back, as it would have been, and runs against all
            // selected tests unless another unit detects it
            classify(todo, unit: unit)
            for mutant in todo where verdicts[mutant.id]?[unit] == nil {
                verdicts[mutant.id, default: [:]][unit] = .alone("shared processes of \(units[unit].target.label) are paused")
                pausedBy[mutant.id, default: []].insert(unit)
                // The units that run it mark its switch even in their own processes only: its next run alone is
                // against all selected tests unless every unit showed the switch even (`takeNext`)
                leftByPaused[mutant.id, default: []].insert(unit)
            }
        }

        /// Call with the lock held. Takes over what a process says about the mutants of `todo` in unit `unit`.
        func absorb(_ events: SharedProcess.Events, ending: SharedProcess.Ending?, unit: Int, todo: [Mutant], hang: SharedProcess.Hang? = nil) {
            markEven(events.begun)
            for id in events.begun { begunIn[id, default: []].insert(unit) }
            for mutant in todo where verdicts[mutant.id]?[unit] == nil {
                let verdict = SharedProcess.verdict(for: mutant.id, events: events, ending: ending ?? .exited, confirmation: setup.confirmation, hang: hang)
                if let reason = events.skipped[mutant.id], reason == "launch" || reason == "uneven" {
                    // With several units it is run against all tests only if no other unit detects it (`settle`)
                    if units.count == 1 { markUnnarrowed(mutant.id) } else { sentBackBy[mutant.id, default: [:]][unit] = reason }
                    sentBack[mutant.id] = reason
                }
                switch verdict {
                case .notRun:
                    continue
                case .alone:
                    // Whether a started mutant goes back to a process of its own is known only when the process has ended
                    // (or when the driver said so: SKIP, an END that cannot be trusted)
                    guard ending != nil || events.skipped[mutant.id] != nil || events.ended[mutant.id] != nil && events.current != mutant.id else { continue }
                    // Its run did not end in time, but other runs came between it and the last passing run without
                    // mutants: once more, as the first mutant of the next process, where its tests are run without
                    // mutants right before it. (A run under xcodebuild would wait for a whole timeout again.)
                    if let ending, SharedProcess.hangNeedsCleanRun(mutant.id, events: events, ending: ending, hang: hang), hangRetried.insert(mutant.id).inserted {
                        continue
                    }
                case .killed, .survived, .unreached, .timedOut:
                    break
                }
                verdicts[mutant.id, default: [:]][unit] = verdict
                // The unit's tests failed with the mutant on, after they had passed without mutants in the same process:
                // a launch saved, counted now rather than when the other units have run it too. Not while workers run
                // side by side, where such a failure is decided by one more run alone at the end
                // Once per mutant and unit: a mutant that goes back unsettled and runs there again is not a second gain
                if case .killed = verdict, pause.countsFailuresWhenSeen, !confirmsSerially, countedFailures.insert(SharingPause.Pair(mutant: mutant.id, unit: unit)).inserted {
                    let count = pause.trace.count
                    pause.detected(units: [unit], pauseContext(mutant, worker: worker, launcher: nil))
                    notePauseChange(since: count)
                }
            }
        }

        /// Call with the lock held. The verdicts that are known without a process: what the two runs without mutants
        /// of an earlier process of the unit showed about the switches of `todo`.
        func classify(_ todo: [Mutant], unit: Int) {
            guard let known = classes[unit] else { return }
            var events = SharedProcess.Events()
            for mutant in todo where verdicts[mutant.id]?[unit] == nil {
                if let reason = known.skipReason(mutant.id) { events.skipped[mutant.id] = reason }
            }
            absorb(events, ending: nil, unit: unit, todo: todo)
        }

        /// Call with the lock held. Settles the mutants that have a verdict in every unit, or that one unit sent
        /// to a process of their own.
        func settle(session index: Int) throws {
            for mutant in chunk where !settled.contains(mutant.id) && owedBack[mutant.id] == nil {
                let own = verdicts[mutant.id] ?? [:]
                let pausedHere = pausedBy[mutant.id] ?? []
                let alone = own.sorted { $0.key < $1.key }.compactMap { item -> String? in
                    if case let .alone(reason) = item.value, !pausedHere.contains(item.key) { return reason }
                    return nil
                }.first
                // Units that could not run it (its switch is evaluated there before the tests or unequally often),
                // and paused units, say nothing against a detection by another unit: the other units are run first
                let sentBackHere = sentBackBy[mutant.id] ?? [:]
                var detectedElsewhere = false
                switch Self.afterSendingBack(own, sentBackBy: Set(sentBackHere.keys).union(pausedHere), units: units.count) {
                case .notSentBack: break
                case .wait: continue
                case .detected: detectedElsewhere = true
                case .alone: if !sentBackHere.isEmpty { markUnnarrowed(mutant.id) }
                }
                if let alone, !detectedElsewhere {
                    settled.insert(mutant.id)
                    remaining.throughShared += 1
                    countSharedThenAlone(mutant)
                    schedule.queueAlone(mutant, note: alone)
                    continue
                }
                let hung = own.sorted { $0.key < $1.key }.compactMap { item -> (seconds: Double, limit: Double)? in
                    if case let .timedOut(seconds, limit) = item.value { return (seconds, limit) }
                    return nil
                }.first
                if let hung {
                    // The tests of one unit did not end with the mutant on: detected, whatever the other units say
                    settled.insert(mutant.id)
                    remaining.throughShared += 1
                    canaryDone = true
                    let planned = plan(mutant)
                    ledger.ran(.shared(.timedOut), seconds: hung.seconds)
                    // A destination that shares the CPU with others, or a machine that something else loads, is slower:
                    // decided by one more run alone at the end (#656)
                    guard conclude(mutant, status: .timeout, selected: planned.selected, provisional: workers.count > 1 && parallelPhase,
                                   note: "did not finish in time in a shared process" + Self.whileWorkers(workers.count)) == .settle else { continue }
                    var observation = MutantObservation(key: mutant.key, id: mutant.id, attempt: 1, exitStatus: -1, timedOut: true, summary: nil,
                                                        activated: true, runnerErrorPattern: nil, durationSeconds: hung.seconds, timeoutSeconds: hung.limit)
                    observation.sharedProcess = true
                    stamp(&observation, planned)
                    let judged = Judgement.classify(observation, baseline: planned.evidence)
                    try settleResult(mutant, [observation], evidence: planned.evidence, status: judged.status,
                               detail: (judged.detail.map { $0 + " " } ?? "") + "in a shared process, directly after the same tests had passed there without mutants",
                               duration: hung.seconds, attempts: 1, selected: planned.selected, sharedProcess: true,
                               via: .shared(.timedOut, insteadOfAlone: false), how: "shared process \(index)")
                    continue
                }
                if !pausedHere.isEmpty, !detectedElsewhere {
                    // Not detected by the units that ran it: the paused units still owe their part
                    owedBack[mutant.id] = pausedHere
                    continue
                }
                guard own.count == units.count, unitTests.count == units.count, setup.countsAgree(unitTests) else { continue }
                settled.insert(mutant.id)
                var failed: [String] = []
                // The units' targets of each failing test
                var failedIn: [String: [String]] = [:]
                var seconds = 0.0
                var killed = false
                var reached = false
                // The tests that the units which ran it ran with the mutant on (not those of a unit that sent it back
                // or was paused)
                var ranTests = 0
                for unit in units.indices {
                    switch own[unit] {
                    case let .killed(names, count, time):
                        killed = true
                        reached = true
                        seconds += time
                        ranTests += count
                        for name in names {
                            if !failed.contains(name) { failed.append(name) }
                            let target = units[unit].target.blueprintName
                            if failedIn[name, default: []].contains(target) == false { failedIn[name, default: []].append(target) }
                        }
                    case let .survived(count, time):
                        reached = true
                        seconds += time
                        ranTests += count
                    default:
                        break
                    }
                }
                remaining.throughShared += 1
                guard reached else {
                    countSharedThenAlone(mutant)
                    schedule.queueAlone(mutant, note: "its switch was not evaluated when the tests ran in the shared process")
                    continue
                }
                canaryDone = true
                let planned = plan(mutant)
                let tests = planned.evidence.testCount
                ledger.ran(.shared(killed ? .detected : .passed), seconds: seconds)
                if killed {
                    let next = conclude(mutant, status: .killed, selected: planned.selected, provisional: workers.count > 1 && parallelPhase,
                                        note: "failed in a shared process while \(workers.count) workers were running")
                    if !pausedHere.isEmpty, !confirmsSerially {
                        // The paused units count the run alone it saved as a gain, whatever comes next for the mutant
                        // (not while every detection waits for the serial runs: no unit's own failures count then)
                        let count = pause.trace.count
                        pause.detectedElsewhere(units: pausedHere.intersection(pause.pausedUnits), pauseContext(mutant, worker: worker, launcher: nil))
                        notePauseChange(since: count)
                    }
                    if next == .deferred {
                        // Workers share the destination, or every detection is to be confirmed alone: not final here.
                        // A unit sent it back, so what reaches it is not known for certain: that run is against all tests
                        if !sentBackHere.isEmpty { markUnnarrowed(mutant.id) }
                        continue
                    }
                    if !pause.countsFailuresWhenSeen {
                        let killing = Set(units.indices.filter { if case .killed? = own[$0] { return true } else { return false } })
                        pause.detected(units: killing, pauseContext(mutant, worker: worker, launcher: nil))
                    }
                    if next == .queued { continue }
                    // The tests of the units that did not run it are not counted as passed: they did not run
                    let notRun = max(tests - ranTests, 0)
                    let summary = TestSummary(result: "Failed", totalTestCount: tests, passedTests: max(tests - failed.count - notRun, 0), failedTests: max(failed.count, 1),
                                              skippedTests: notRun, expectedFailures: 0,
                                              failures: failed.flatMap { name in
                                                  (failedIn[name] ?? []).map { TestSummary.Failure(test: name, message: "failed with the mutant on in a shared process", target: $0, crashed: false) }
                                              })
                    var observation = MutantObservation(key: mutant.key, id: mutant.id, attempt: 1, exitStatus: 65, timedOut: false, summary: summary,
                                                        activated: true, runnerErrorPattern: nil, durationSeconds: seconds, timeoutSeconds: inputs.timeout)
                    observation.sharedProcess = true
                    stamp(&observation, planned)
                    let judged = Judgement.classify(observation, baseline: planned.evidence)
                    var detail = judged.detail
                    var how = "shared process \(index)"
                    if !pausedHere.isEmpty {
                        // Without this detection it would have run alone (counted as `killedWhilePaused` when it settles)
                        let names = pausedHere.sorted().map { units[$0].target.label }.joined(separator: ", ")
                        let note = "shared processes of \(names) were paused (crashes and hangs there cost more launches than kills saved), so their tests did not run with this mutant; detected by the tests of another target"
                        detail = (detail.map { $0 + "; " } ?? "") + note
                        how += "; " + note
                    }
                    if !sentBackHere.isEmpty {
                        // Without this detection it would have been run alone against all tests (counted as
                        // `killedInsteadOfAlone` when it settles)
                        sentBack[mutant.id] = nil
                        // The configuration only where the units have more than one
                        let named = Set(units.map(\.target.configurationName)).count > 1
                        let note = Self.sentBackNote(sentBackHere.sorted { $0.key < $1.key }.map { (named ? units[$0.key].target.label : units[$0.key].target.blueprintName, $0.value) })
                        detail = (detail.map { $0 + "; " } ?? "") + note
                        how += "; " + note
                    }
                    try settleResult(mutant, [observation], evidence: planned.evidence, status: judged.status, killedBy: judged.killedBy, detail: detail,
                               duration: seconds, attempts: 1, selected: planned.selected, sharedProcess: true,
                               via: .shared(.detected, insteadOfAlone: !sentBackHere.isEmpty, whilePaused: !pausedHere.isEmpty), how: how)
                    continue
                }
                // Passed its narrowed tests: the run against every test is also the run in a new process
                if conclude(mutant, status: .survived, selected: planned.selected, provisional: false, note: nil) != .settle { continue }
                guard inputs.config.trustSharedSurvivors else {
                    if directAllowed, directUnusable == nil {
                        remaining.sharedThenConfirm += 1
                        schedule.queueConfirm(mutant)
                    } else {
                        countSharedThenAlone(mutant)
                        schedule.queueAlone(mutant, note: nil)
                    }
                    continue
                }
                let summary = TestSummary(result: "Passed", totalTestCount: tests, passedTests: tests, failedTests: 0,
                                          skippedTests: 0, expectedFailures: 0, failures: [])
                var observation = MutantObservation(key: mutant.key, id: mutant.id, attempt: 1, exitStatus: 0, timedOut: false, summary: summary,
                                                    activated: true, runnerErrorPattern: nil, durationSeconds: seconds, timeoutSeconds: inputs.timeout)
                observation.sharedProcess = true
                stamp(&observation, planned)
                let judged = Judgement.classify(observation, baseline: planned.evidence)
                try settleResult(mutant, [observation], evidence: planned.evidence, status: judged.status,
                           detail: "passed in a shared process; not run again alone (--trust-shared-survivors)", duration: seconds, attempts: 1,
                           selected: planned.selected, sharedProcess: true,
                           via: .shared(.passed, insteadOfAlone: false), how: "shared process \(index), not confirmed")
            }
        }

        var paused = false
        unitLoop: for unit in units.indices {
            var todo: [Mutant] = []
            // Every unit paused: what is left waits, one by one alone. This unit paused while others go on: they judge
            // what it reaches without it
            let (everywhere, unitPaused) = locked { () -> (Bool, Bool) in
                for mutant in chunk where !settled.contains(mutant.id) && owedBack[mutant.id] == nil {
                    if entry(mutant, unit: unit) == nil {
                        // None of the mutant's tests are in this unit: nothing here can detect it
                        verdicts[mutant.id, default: [:]][unit] = .unreached
                    } else {
                        todo.append(mutant)
                    }
                }
                return (sharingPausedEverywhere, pause.isPaused(unit))
            }
            if everywhere {
                paused = true
                break unitLoop
            }
            if unitPaused {
                try locked {
                    leaveToOthers(todo, unit: unit)
                    if unit == units.count - 1 { try settle(session: sharedProcesses) }
                }
                continue
            }
            var stalled = 0
            // A unit without work still has to say how many tests it runs: the counts of all units are compared with the baseline
            var needsCount = todo.isEmpty && units.count > 1 && locked({ unitTests[unit] == nil })
            /// The last process stopped because the first mutant's tests did not pass in it without mutants.
            var precheckFailed = false
            while !todo.isEmpty || needsCount {
                if runStop.isStopped || locked({ sharedUnusable != nil || failure != nil }) { break unitLoop }
                // Another worker may have paused this unit, or every unit, since the last process
                let (pausedNow, everywhereNow) = locked { (pause.isPaused(unit), sharingPausedEverywhere) }
                if everywhereNow {
                    paused = true
                    break unitLoop
                }
                if pausedNow {
                    try locked {
                        leaveToOthers(todo, unit: unit)
                        todo = []
                        needsCount = false
                        try settle(session: sharedProcesses)
                    }
                    break
                }
                let (launcher, gate) = try locked { () -> (SharedProcess.Launcher, SharedProcess.Gate) in
                    let launcher = sessionLauncher
                    guard let known = gates[GateKey(worker: worker.index, unit: unit, launcher: launcher)], classes[unit] != nil else { return (launcher, .full) }
                    // What the two runs without mutants of an earlier process showed needs no process
                    classify(todo, unit: unit)
                    try settle(session: sharedProcesses)
                    todo.removeAll { verdicts[$0.id]?[unit] != nil }
                    return (launcher, .known(tests: known.tests, seconds: known.seconds))
                }
                if todo.isEmpty, !needsCount { break }
                // The two runs without mutants at the start of a shared process must not meet what an earlier run left
                // behind: the whole selection must have passed since. A process that does not make them starts with the
                // first mutant's tests without mutants, inside the process; only when those failed there are they
                // run before the next process, which is what tells state on the destination from a process gone wrong.
                var before: ControlScope? = .all
                if gate != .full { before = precheckFailed ? todo.first.map { ControlScope(selected: plan($0).selected) } : nil }
                let sessionStart = Date()
                guard ensureClean(worker, scope: before) else { break unitLoop }
                let (index, expected) = locked { () -> (Int, Int?) in
                    liveSessions[worker.index] = (sessionStart, executedCount)
                    sharedProcesses += 1
                    if launcher == .direct { directSessions += 1 }
                    if gate != .full { ungatedSessions += 1 }
                    return (sharedProcesses, gate != .full ? nil : (units.count == 1 ? setup.expectedTests : unitTests[unit]))
                }
                let directory = inputs.session.sessionsDirectory.appendingPathComponent("\(index)")
                let entries = SharedProcess.groupedByTests(todo.compactMap { entry($0, unit: unit) })
                locked { liveSessionDirectories[worker.index] = (directory, Date(), entries.count) }
                let narrowedGate = gate == .full ? self.narrowedGate(todo, unit: unit) : nil
                if let narrowedGate {
                    locked {
                        narrowedGates += 1
                        progress("shared process \(index): the second run without mutants at its start runs the \(narrowedGate.tests) tests of the \(narrowedGate.only.count) suite\(narrowedGate.only.count == 1 ? "" : "s") that its mutants reach (the first runs all \(units.count == 1 ? setup.expectedTests : unitTests[unit] ?? setup.expectedTests) selected tests\(units.count == 1 ? "" : " of the configuration"); --no-narrow-gate makes both runs of all)")
                    }
                }
                var limits: [Int: Double] = [:]
                for mutant in todo { limits[mutant.id] = sessionLimit(mutant, unit: unit) }
                let isLastUnit = unit == units.count - 1
                let outcome = try SharedProcess.runSession(.session(entries), setup: setup, unit: unit, launcher: launcher, expectedTests: expected,
                                                           xcode: worker.xcode, directory: directory, gate: gate, limits: limits,
                                                           narrowedGate: narrowedGate) { events in
                    // Final verdicts are recorded while the process is still running the other mutants
                    guard isLastUnit, events.gatePassed else { return }
                    if gate == .full {
                        guard let tests = events.controls[1]?.tests, expected == nil || tests == expected else { return }
                        try locked {
                            unitTests[unit] = tests
                            guard unitTests.count == units.count, setup.countsAgree(unitTests) else { return }
                            absorb(events, ending: nil, unit: unit, todo: todo)
                            try settle(session: index)
                        }
                    } else {
                        try locked {
                            absorb(events, ending: nil, unit: unit, todo: todo)
                            try settle(session: index)
                        }
                    }
                }
                try locked {
                    liveSessions[worker.index] = nil
                    liveSessionDirectories[worker.index] = nil
                    sharedSeconds += outcome.duration
                    // Failing runs inside the process, a crash or a hang may have left something on the destination
                    let events = outcome.events
                    let allPassed = outcome.ending == .done && events.stop == nil && events.ended.values.allSatisfy { $0.status == "pass" }
                    noteRun(worker, passed: allPassed, mutant: events.begun.last.flatMap { id in chunk.first { $0.id == id } },
                            failed: events.ended.values.flatMap(\.failed))
                    precheckFailed = events.stop == "precheck"
                    if let reason = outcome.unusable {
                        if launcher == .direct {
                            // Not a statement about shared processes: try again with xcodebuild as the launcher
                            let judged = events.gatePassed
                            if !judged {
                                sharedProcesses -= 1
                                directSessions -= 1
                            }
                            giveUpDirectLaunch(Self.reasonWithEvidence(reason, of: outcome, directory: directory, logs: inputs.session.logsDirectory, number: index, interruptedBy: runStop))
                            directGivenUpBySession = true
                            // A process that was lost after it had judged mutants (it went to the background): what it
                            // settled stands, and the rest is handled as after any lost process (below), under xcodebuild
                            if !judged { return }
                        } else {
                            sharedUnusable = reason
                            // The same happens under xcodebuild: it was not about who starts the host
                            if directGivenUpBySession { warnings.removeAll { $0.kind == "directLaunchUnavailable" } }
                            return
                        }
                    }
                    if gate == .full {
                        if let tests = outcome.events.controls[1]?.tests { unitTests[unit] = tests }
                        guard setup.countsAgree(unitTests) else {
                            sharedUnusable = "the tests that the driver ran in the units of a configuration do not add up to the \(setup.expectedTests) tests of the baseline"
                            return
                        }
                        if launcher == .direct { directGate[worker.index] = true }
                        // Later processes of this unit on this destination do not make the two runs again
                        if let found = outcome.classes, let first = events.controls[1], let second = events.controls[2], events.controlsPassed {
                            gates[GateKey(worker: worker.index, unit: unit, launcher: launcher)] = (first.tests, max(first.seconds, second.seconds))
                            classes[unit, default: SharedProcess.Classes()].merge(found)
                        }
                    }
                    needsCount = false
                    absorb(outcome.events, ending: outcome.ending, unit: unit, todo: todo, hang: outcome.hang)
                    try settle(session: index)
                    let before = todo.count
                    todo.removeAll { verdicts[$0.id]?[unit] != nil }
                    // A mutant whose run did not end in time and that gets one more run: first in the next process
                    if let hung = outcome.hang?.id, let position = todo.firstIndex(where: { $0.id == hung }), position > 0 {
                        todo.insert(todo.remove(at: position), at: 0)
                    }
                    remaining.shared.add(Date().timeIntervalSince(sessionStart), count: before - todo.count)
                    if gate == .full, let first = events.controls[1] {
                        ledger.startupRuns(seconds: first.seconds + (events.controls[2]?.seconds ?? 0))
                    }
                    if outcome.ending == .exited || outcome.ending == .timedOut {
                        ledger.lostProcess()
                        // The process was lost to a crash or a hang
                        let count = pause.trace.count
                        let lostWith = events.current.flatMap { id in chunk.first { $0.id == id } }
                        pause.lost(unit: unit, pauseContext(lostWith, worker: worker, launcher: launcher))
                        notePauseChange(since: count)
                        if sharingPausedEverywhere {
                            paused = true
                        } else if pause.isPaused(unit) {
                            // The other units judge what is left here
                            leaveToOthers(todo, unit: unit)
                            todo = []
                            try settle(session: index)
                        }
                    }
                    if before > 0, todo.count == before, outcome.ending != .interrupted {
                        // Processes that settle nothing would repeat forever
                        stalled += 1
                        if stalled >= 2 { sharedUnusable = "two shared processes in a row ended without judging a mutant (log: \(outcome.log))" }
                    } else {
                        stalled = 0
                    }
                }
                if paused { break unitLoop }
            }
            // The last unit may have had no work: settle with what the earlier units said
            if unit == units.count - 1 { try locked { try settle(session: sharedProcesses) } }
        }
        locked {
            var rest = chunk.filter { !settled.contains($0.id) }
            if let reason = sharedUnusable {
                // Sent back by a unit, waiting for the others that were not run: against all tests, as without the wait
                for mutant in rest {
                    guard let first = sentBackBy[mutant.id]?.sorted(by: { $0.key < $1.key }).first, case let .alone(reason)? = verdicts[mutant.id]?[first.key] else { continue }
                    markUnnarrowed(mutant.id)
                    remaining.throughShared += 1
                    countSharedThenAlone(mutant)
                    schedule.queueAlone(mutant, note: reason)
                }
                rest.removeAll { sentBackBy[$0.id] != nil }
                if !rest.isEmpty || !schedule.shared.isEmpty {
                    progress("shared processes cannot be used (\(reason)); running every mutant in a process of its own")
                }
                for mutant in schedule.abandonSharing(rest: rest) { markUnnarrowed(mutant.id) }
            } else {
                // Interrupted (reported as pending), or paused (taken one by one). A mutant that paused units owe goes
                // first, to run alone while they are paused; one that a unit sent back goes last: by then shared
                // processes may run again, and another unit may detect it there
                let owed = rest.compactMap { mutant in owedBack[mutant.id].map { (mutant: mutant, units: $0) } }
                rest.removeAll { owedBack[$0.id] != nil }
                let sentBackHere = rest.filter { sentBackBy[$0.id] != nil }
                rest.removeAll { sentBackBy[$0.id] != nil }
                schedule.returnFromShared(rest: rest, sentBack: sentBackHere, owed: owed)
            }
        }
    }

    // MARK: A new process per survivor, started by the tool

    /// Whether the tests pass, as many as in the baseline, in processes that the tool starts itself on this
    /// worker's destination. Checked once per worker, with a run without mutants in every unit.
    private func directLaunchWorks(_ worker: Worker) throws -> Bool {
        guard let setup = inputs.shared else { return false }
        if let known = locked({ directUnusable != nil ? false : directGate[worker.index] }) { return known }
        let validationStart = Date()
        defer {
            let seconds = Date().timeIntervalSince(validationStart)
            locked {
                let total = (launchDirectly?.validationSeconds ?? 0) + seconds
                launchDirectly?.validationSeconds = total
            }
        }
        var counts: [Int: Int] = [:]
        var problem: String?
        for unit in setup.units.indices {
            let directory = inputs.session.sessionsDirectory.appendingPathComponent("control-w\(worker.index)-\(unit)")
            let outcome = try SharedProcess.runSession(.single(SharedProcess.Entry(id: -1, only: nil, tests: nil), active: nil, trace: nil), setup: setup, unit: unit,
                                                       launcher: .direct, expectedTests: nil, xcode: worker.xcode, directory: directory, singleTimeout: inputs.timeout)
            if runStop.isStopped { return false }
            guard outcome.unusable == nil, let single = outcome.events.single, single.status == "pass" else {
                let how = outcome.events.single.map { "\($0.status)\($0.failed.isEmpty ? "" : ": " + $0.failed.prefix(3).joined(separator: ", "))" }
                    ?? (outcome.ending == .timedOut ? "they did not finish in \(Int(inputs.timeout))s" : "the process ended before they had finished, \(SharedProcess.exitDescription(outcome.exitCode))")
                problem = Self.reasonWithEvidence(outcome.unusable ?? "the tests of \(setup.units[unit].target.label) did not pass without mutants in a process started by the tool (\(how); log: \(outcome.log))",
                                                  of: outcome, directory: directory, logs: inputs.session.logsDirectory, name: "direct-launch-control-w\(worker.index)", interruptedBy: runStop)
                break
            }
            counts[unit] = single.tests
        }
        if problem == nil {
            let known = locked { unitTests }
            if !setup.countsAgree(counts) || (known.count == counts.count && known != counts) {
                problem = "a process started by the tool ran \(counts.sorted { $0.key < $1.key }.map { String($0.value) }.joined(separator: " + ")) tests; the baseline ran \(setup.expectedTests)"
            }
        }
        locked {
            directGate[worker.index] = problem == nil
            if let problem { disableDirectLaunch(worker, reason: problem) }
        }
        return problem == nil
    }

    /// Runs a mutant whose tests passed in the shared processes once more, in a new process per unit with the
    /// mutant on from the start. A pass in every unit is Survived; anything else is decided by `xcodebuild`.
    private func runConfirm(_ mutant: Mutant, worker: Worker) throws {
        guard let setup = inputs.shared else { return }
        // A mutant that survived its narrowed tests: this run is against the whole selection
        let whole = locked { schedule.isRechecking(mutant.id) }
        guard try directLaunchWorks(worker) else {
            locked { if runStop.isStopped { schedule.leavePending(mutant) } else { schedule.queueAlone(mutant, note: whole ? Self.recheckNote : nil) } }
            return
        }
        // A pass in the new process is the only result taken from it, and what an earlier run left on the destination
        // does not make tests pass: no run without mutants is needed before it. (A run that does not pass there goes
        // to xcodebuild, and before that run the mutant's tests are run without mutants.) Only a destination in doubt
        // is checked.
        guard ensureClean(worker, scope: nil) else {
            locked { schedule.confirmAgain(mutant, interrupted: runStop.isStopped) }
            return
        }
        let planned = plan(mutant)
        let trace = inputs.session.tracesDirectory.appendingPathComponent("\(mutant.id)-direct.trace")
        try? FileManager.default.removeItem(at: trace)
        let start = Date()
        var problem: String?
        for unit in setup.units.indices {
            guard let entry = whole ? SharedProcess.Entry(id: mutant.id, only: nil, tests: nil) : entry(mutant, unit: unit) else { continue }
            let expected = entry.tests ?? (setup.units.count == 1 ? setup.expectedTests : locked { unitTests[unit] })
            let directory = inputs.session.sessionsDirectory.appendingPathComponent("confirm-\(mutant.id)-\(unit)")
            let outcome = try SharedProcess.runSession(.single(entry, active: mutant.id, trace: trace), setup: setup, unit: unit, launcher: .direct,
                                                       expectedTests: nil, xcode: worker.xcode, directory: directory, singleTimeout: timeout(for: planned.selected))
            if runStop.isStopped {
                locked { schedule.leavePending(mutant) }
                return
            }
            guard outcome.unusable == nil, let single = outcome.events.single else {
                problem = outcome.ending == .timedOut ? "the tests did not finish in time" : "the process ended without a result"
                // The next host started by the tool would go the same way: xcodebuild starts them from here on
                giveUpAfterBackground(outcome, directory: directory, name: "direct-launch-confirm-\(mutant.id)-\(unit)")
                let kept = keepUnfinished(directory, name: "direct-confirm-\(mutant.id)-\(unit)", what: "the run of mutant #\(mutant.id) in a new process")
                locked { warnPossibleStateLeft(worker, what: "the run of mutant #\(mutant.id) in a new process", log: kept) }
                try? FileManager.default.removeItem(at: directory)
                break
            }
            guard single.status == "pass" else {
                problem = "the tests did not pass"
                break
            }
            guard single.tests == expected else {
                problem = "\(single.tests) tests ran, \(expected.map(String.init) ?? "an unknown number") were expected"
                break
            }
            try? FileManager.default.removeItem(at: directory)
        }
        let seconds = Date().timeIntervalSince(start)
        if problem == nil, !Trace.read(trace).activated.contains(mutant.id) {
            problem = "the switch was not recorded as evaluated while active"
        }
        try locked {
            noteRun(worker, passed: problem == nil, mutant: mutant)
            // A run that ended without a pass is a run too: the mutant goes on to a run alone
            ledger.ran(.newProcess(wholeSelection: whole), seconds: seconds)
            if whole {
                remaining.recheck.add(seconds)
            } else {
                remaining.confirm.add(seconds)
                remaining.confirmed += 1
            }
            if let problem {
                if !whole {
                    remaining.confirmThenAlone += 1
                    if runsAgainstWhole(mutant) { remaining.confirmThenAloneWhole += 1 }
                }
                schedule.queueAlone(mutant, note: (whole ? Self.recheckNote + "; " : "") + "in a new process started by the tool, \(problem)")
                return
            }
            let tests = planned.evidence.testCount
            let summary = TestSummary(result: "Passed", totalTestCount: tests, passedTests: tests, failedTests: 0, skippedTests: 0, expectedFailures: 0, failures: [])
            var observation = MutantObservation(key: mutant.key, id: mutant.id, attempt: 1, exitStatus: 0, timedOut: false, summary: summary,
                                                activated: true, runnerErrorPattern: nil, durationSeconds: seconds, timeoutSeconds: inputs.timeout)
            observation.sharedProcess = false
            observation.directLaunch = true
            stamp(&observation, planned)
            let judged = Judgement.classify(observation, baseline: planned.evidence)
            try settleResult(mutant, [observation], evidence: planned.evidence, status: judged.status, killedBy: judged.killedBy, detail: judged.detail,
                       duration: seconds, attempts: 1, selected: planned.selected, sharedProcess: false, directLaunch: true, via: .newProcess,
                       how: (workers.count > 1 ? "worker \(worker.index + 1), " : "") + (whole ? "new process, every test" : "new process"))
        }
    }

    // MARK: One process per mutant

    private func runAlone(_ mutant: Mutant, note: String?, worker: Worker, provisional: Bool, paused: Bool) throws {
        let aloneStart = Date()
        // A mutant that is to run against all selected tests runs first the suites that detected other mutants of its
        // declaration, by themselves, when that is likely to save time (`plan` then gives those suites)
        if plan(mutant).selected == nil {
            setFirstSuites(mutant.id, locked { chooseFirstSuites(mutant, worker: worker, provisional: provisional) })
        }
        defer { setFirstSuites(mutant.id, nil) }
        var planned = plan(mutant)
        // Before these suites are run without mutants as a check for state left behind: do they pass by themselves at
        // all? (A check that fails for that reason would be taken for state left behind, three times, and the
        // destination would be given up.)
        if inputs.confirmation != .none, let selected = planned.selected, standingAlone(selected) == nil,
           locked({ dueControl(worker, wanted: ControlScope(selected: selected), forced: false) }) != nil {
            guard standsAlone(selected, worker: worker) != nil else {
                locked { setBack(mutant, note: note, worker: worker) }
                return
            }
            planned = plan(mutant)
        }
        // The kind of run for the estimate, now that its tests are chosen: every test, or the suites run first of a
        // mutant that would run them all (what paused units left was decided when the mutant was taken)
        let wholeRun = narrowedSelection(mutant) == nil
        let scope = ControlScope(selected: planned.selected)
        // The mutant's tests must have passed without mutants on this destination before it is judged there
        guard ensureClean(worker, scope: scope) else {
            locked { setBack(mutant, note: note, worker: worker) }
            return
        }
        var runXcode = worker.xcode
        runXcode.options.onlyTesting = planned.xcode.options.onlyTesting
        var attempt = 0
        var outcome: RunSession.Evaluation?
        /// Whether the last run came directly after a passing run without mutants.
        var cleanAtRun = true
        /// A run that was stopped before its first test has been repeated.
        var startRepeated = false
        /// The time of the run that a limit stopped and that was then made again: part of what the mutant cost (it was
        /// left out, and a mutant stopped twice by a limit of 46 s was reported with 51.7 s).
        var stoppedRunSeconds = 0.0
        /// The observations of this call, written to the journal when the mutant gets its result from them.
        var observed: [MutantObservation] = []
        /// Sets the mutant back to run again. A run of this call that already had an outcome (`outcome`) is counted
        /// as a run (#472): it was made, although it gives no result.
        func setBackAfterRun() {
            locked {
                if let outcome { ledger.ran(.alone(aloneKind(mutant, selected: planned.selected)), seconds: outcome.duration) }
                setBack(mutant, note: note, worker: worker)
            }
        }
        // A run of all selected tests goes to the driver and stops at its first failing test, as long as the driver
        // gives an answer (a pass of every test, or failing tests); anything else is run under xcodebuild as before
        var refusal = firstFailureRefusal(planned: planned, mutant: mutant, provisional: provisional)
        var stopEarly = refusal == nil
        // --launch-directly: no verdict comes from a process started by the tool before such a process has run the
        // tests without mutants on this destination, all passing and as many as the baseline (once per run)
        if stopEarly, directOnly {
            stopEarly = try directLaunchWorks(worker)
            if runStop.isStopped {
                locked { schedule.leavePending(mutant) }
                return
            }
            if !stopEarly { refusal = FirstFailureSkip.directLaunchFailed }
        }
        // Why it was not stopped at its first failing test, for the report (#565): counted when this run gives the
        // mutant its result (`settleResult`), not when it is set back or left pending
        locked { firstFailurePending[mutant.id] = .some(refusal) }
        /// Runs the mutant until it has a result that is not a RunnerError (twice at most). False: stop here.
        func observe() throws -> Bool {
            var tries = 0
            repeat {
                attempt += 1
                tries += 1
                // A RunnerError is run once more; what the first run left in the work copy goes first
                if tries > 1 { _ = removeLeftovers() }
                var cleanBefore = locked { ledgers[worker.index]?.isDirectlyAfterControl(of: scope) == true }
                // With --launch-directly: why the run in a process started by the tool ended without a result, settled by
                // the run under xcodebuild that follows (`settleLostLaunch`)
                var lost: String?
                var early: (MutantObservation, log: String)?
                if stopEarly {
                    var noResult = false
                    early = try runToFirstFailure(mutant, worker: worker, planned: planned, attempt: attempt, lost: &lost, noResult: &noResult)
                    if early == nil {
                        stopEarly = false
                        // The driver gave no answer (a crash, a hang, a launch that failed, another count): the run
                        // goes to xcodebuild, to the end (#565)
                        if !runStop.isStopped { locked { firstFailurePending[mutant.id] = .some(FirstFailureSkip.noAnswer) } }
                        // Interrupted, or the time limit was reached: nothing more runs for this mutant
                        if runStop.isStopped {
                            locked { schedule.leavePending(mutant) }
                            return false
                        }
                        // That run gave no answer; when its process crashed, what its tests left in the work copy
                        // would fail the run under xcodebuild that follows, without the mutant
                        _ = removeLeftovers()
                        // The mutant ran on the destination without a pass to show for it (a failure, a crash, a hang,
                        // another count), and may have left state there: the tests pass again without mutants before
                        // the run under xcodebuild, whatever --confirm-kills says, so that a failure there is the
                        // mutant's and comes directly after such a run
                        // A process started by the tool that ended without a result (it did not launch, crashed or
                        // hung): the run without mutants below runs under xcodebuild, so that it gives a result even if
                        // the destination no longer takes such processes. Whether direct launch is given up is decided
                        // as before (`settleLostLaunch`, `giveUpAfterBackground`)
                        if lost != nil || noResult { locked { _ = xcodebuildControlNext.insert(worker.index) } }
                        locked { noteAloneRun(worker, passed: false, mutant: mutant) }
                        let clean = ensureClean(worker, scope: scope)
                        locked { _ = xcodebuildControlNext.remove(worker.index) }
                        guard clean else {
                            setBackAfterRun()
                            return false
                        }
                        cleanBefore = locked { ledgers[worker.index]?.isDirectlyAfterControl(of: scope) == true }
                    }
                }
                func once() throws -> (MutantObservation, log: String) {
                    if let taken = early {
                        early = nil
                        return taken
                    }
                    let run = try inputs.runner?.execute(mutant, worker: worker.index, attempt: attempt, selected: planned.selected)
                        ?? inputs.session.execute(mutant, xcode: runXcode, xctestrun: inputs.xctestrun, timeout: timeout(for: planned.selected), attempt: attempt,
                                                  watch: inputs.timeouts?.watch(for: planned.selected))
                    if let reason = lost {
                        lost = nil
                        settleLostLaunch(worker, reason: reason, status: Judgement.classify(run.0, baseline: planned.evidence).status, hostEnded: run.0.crashedIn != nil)
                    }
                    return run
                }
                var run = try once()
                // Stopped because no test had started in time: once more before it counts. A host that is slow to start
                // (a busy machine, a simulator that was restarted) would otherwise be a Timeout, which is a detection,
                // for every mutant that is evaluated while the host starts; a start that the mutant hangs repeats.
                if run.0.stoppedBeforeTests == true || run.0.stoppedInTest == true, !startRepeated, !runStop.isStopped {
                    startRepeated = true
                    progress("#\(mutant.id): \(run.0.stoppedInTest == true ? "one test did not end within the time allowed for a single test" : "no test had started when the limit for starting the host was reached"); running it once more before that counts")
                    locked { noteAloneRun(worker, passed: false, mutant: mutant) }
                    guard ensureClean(worker, scope: scope) else {
                        setBackAfterRun()
                        return false
                    }
                    attempt += 1
                    stoppedRunSeconds = run.0.durationSeconds
                    let first = run.0
                    run = try once()
                    // Stopped by the same limit again: the detail says that the time is that of both runs
                    if (run.0.stoppedBeforeTests == true && first.stoppedBeforeTests == true) || (run.0.stoppedInTest == true && first.stoppedInTest == true),
                       let note = run.0.limitNote {
                        run.0.limitNote = note + String(format: "; stopped twice by this limit (%.1f s and %.1f s)", first.durationSeconds, run.0.durationSeconds)
                    }
                }
                var observation = run.0
                let log = run.log
                stamp(&observation, planned)
                // A run stopped by an interrupt is not a result of the mutant
                if runStop.isStopped {
                    locked { schedule.leavePending(mutant) }
                    return false
                }
                let judged = Judgement.classify(observation, baseline: planned.evidence)
                // After a crash of Swift Testing's process, the tests that were running stand with the failed ones in
                // choosing the suites of the next run without mutants (a name without its suite chooses none)
                let suspects = judged.status == .crash ? observation.summary?.runningAtCrash ?? [] : []
                locked { noteAloneRun(worker, passed: judged.status == .survived || judged.status == .notActivated, mutant: mutant, failed: judged.killedBy + suspects) }
                let deferred = locked { () -> Bool in
                    let kind = aloneKind(mutant, selected: planned.selected)
                    guard deferIfProvisional(mutant, status: judged.status, provisional: provisional, note: note) else { return false }
                    // Decided by the serial runs at the end, as the units' own failures then: not counted for the pause
                    pausedOwing[mutant.id] = nil
                    pausedWhileOthersShared[mutant.id] = nil
                    // A run with an outcome, which the serial runs at the end decide: counted as a run (#472). The time of
                    // a run of the suites run first stays with the run that gives the result
                    ledger.ran(.alone(kind), seconds: (outcome?.duration ?? 0) + observation.durationSeconds + stoppedRunSeconds)
                    return true
                }
                if deferred {
                    let why = judged.status == .timeout ? "timed out" : "was detected (\(judged.status.rawValue))"
                    progress("#\(mutant.id) \(why)\(Self.whileWorkers(workers.count)); it will be run again alone at the end")
                    return false
                }
                // Not written to the journal yet: whether this run is the mutant's result is decided further down (do
                // the suites pass by themselves, does a crash repeat, does the whole selection agree), and `--resume`
                // takes the last observation of the journal as the verdict
                stamp(&observation, planned)
                observed.append(observation)
                outcome = RunSession.Evaluation(status: judged.status, killedBy: judged.killedBy, killedByIncomplete: judged.killedByIncomplete,
                                                duration: (outcome?.duration ?? 0) + observation.durationSeconds + stoppedRunSeconds,
                                                activated: observation.activated, detail: judged.detail, log: log)
                stoppedRunSeconds = 0
                cleanAtRun = cleanBefore
            } while outcome?.status == .runnerError && tries < 2
            return true
        }
        guard try observe() else { return }
        // A failure of narrowed tests is a detection only if those suites pass by themselves without the mutant. The
        // baseline does not show that: it ran them after everything that the whole selection runs before them.
        // (--confirm-kills none: a failing run counts as it is.)
        if inputs.confirmation != .none, let selected = planned.selected, outcome?.status.isDetected == true, standingAlone(selected) == nil {
            let standing = standsAlone(selected, worker: worker)
            if standing != .alone {
                // Not known yet, or the failure may have had another cause (state left behind, suites that need
                // others): the run is not a result. The mutant is run again, against what `plan` now says.
                setBackAfterRun()
                return
            }
        }
        // --confirm-kills all: a failing run that did not come directly after a passing run without mutants is
        // repeated after one. (With `auto`, the run before it was a mutant whose tests passed.)
        // A Crash is repeated in the same way whenever detections are confirmed: a test host that dies has many causes
        // besides the mutant (another process stopping the app on a shared simulator, a simulator being restarted),
        // crashes are few, and Crash is the one verdict that is given although the number of tests differs.
        // A run against all selected tests that failed only in suites that do not reach the mutant is repeated too,
        // whatever sent the mutant there: the recheck of a survivor, or a run alone (`uneven`, `unnarrowed`, `launch`;
        // not the run of --confirm-kills full:
        // `repeatsFailureOutsideReach`). A test outside the reach can detect the mutant through state that a test of the
        // reach leaves in the process (code that runs once per process), and that repeats; a test that does not always
        // pass (one that measures time on a loaded machine) does not (#559).
        let (rechecking, confirmingAgainstAll) = locked { (schedule.isRechecking(mutant.id), schedule.isConfirmingAgainstAll(mutant.id)) }
        let outsideReach = ConfirmationPolicy.repeatsFailureOutsideReach(
            narrowed: planned.selected != nil, confirmingAgainstAll: confirmingAgainstAll,
            // (A failed test that is not named may be outside the reach too, #633)
            failedOnlyOutsideReach: outcome.map {
                inputs.selector?.failedOnlyOutsideReach(of: mutant.id, failed: $0.killedBy, othersUnnamed: $0.killedByIncomplete) == true
            } == true)
        // The mutant passed a run of some of the tests before this run of all of them: its narrowed tests (this is the
        // recheck), or the suites run first
        let afterOwnRun = locked {
            ConfirmationPolicy.followsOwnPassingRun(narrowed: planned.selected != nil, rechecking: schedule.isRechecking(mutant.id),
                                                    passedSuitesRunFirst: firstRunMade.contains(mutant.id))
        }
        let repeatAfterControl = ConfirmationPolicy.repeatsAfterControl(controlsApply: controlsApply, status: outcome?.status, confirmation: inputs.confirmation,
                                                                        cleanAtRun: cleanAtRun, failedOnlyOutsideReach: outsideReach, afterOwnPassingRun: afterOwnRun)
        // What an earlier run left (the mutant's own passing run, or another one) can have caused this failure: no passing
        // run without mutants came right before (taken before the repeat, which comes right after one)
        let ownLeftoverPossible = afterOwnRun && !cleanAtRun
        // Any earlier run's leftover, the mutant's own or another mutant's (#686); after a put-back of
        // --confirm-kills restore too, which does not put back everything (verification.md)
        let leftoverPossible = !cleanAtRun || inputs.restore != nil
        if repeatAfterControl, let first = outcome {
            guard ensureClean(worker, scope: scope) else {
                setBackAfterRun()
                return
            }
            guard try observe() else { return }
            locked {
                confirmationRuns += 1
                if let second = outcome {
                    if second.status.isDetected {
                        outcome?.detail = (second.detail.map { $0 + "; " } ?? "") + "confirmed: failed again right after the tests had passed without mutants"
                    } else if second.status == .survived,
                              ConfirmationPolicy.tellsFailureOutsideReach(repeated: outsideReach, rechecking: rechecking, afterOwnPassingRun: ownLeftoverPossible) {
                        unconfirmedKills += 1
                        if rechecking { recheckFailuresNotRepeated += 1 }
                        let tests = Self.failedTestsText(first.killedBy, incomplete: first.killedByIncomplete)
                        // Failed tests that are not named: where they are was not seen (#633)
                        let outside = first.killedByIncomplete ? "no failed test that is named is in a suite that reaches it"
                            : "only tests of suites that do not reach it failed"
                        let unknown = Self.unnamedSuitesNote(first.killedByIncomplete)
                        let clean = inputs.restore != nil ? "the tests had passed without mutants or the destination had been put back (--confirm-kills restore)"
                            : "the tests had passed without mutants"
                        let passedOwn = rechecking ? "passed the tests that reach it; " : ""
                        // A recheck with no passing run without mutants right before it: an earlier run (its narrowed
                        // run, or another mutant's) may have left what the test outside the reach failed on, which was
                        // not seen either way
                        // With failed tests that are not named, one of them may reach the mutant: no cause is stated (#633)
                        let cause = first.killedByIncomplete ? Self.unnamedFailureNotRepeated
                            : Self.outsideReachCause(leftoverPossible: leftoverPossible, crash: first.status == .crash)
                        let reported = Self.reportedCause(first.killedByIncomplete, crash: first.status == .crash, leftoverPossible: leftoverPossible)
                        outcome?.detail = "\(passedOwn)against the whole selection, \(outside) (\(tests); \(first.detail ?? first.status.rawValue))\(unknown), and the run right after \(clean) passed: \(cause)"
                        let ran = rechecking ? "passed the tests that reach it, and in its run against the whole selection"
                            : "was run against the whole selection, and"
                        warn(about: mutant, RunWarning(kind: "unconfirmedKill", message: "Mutant #\(mutant.id) (\(mutant.file):\(mutant.start.line)) \(ran) \(outside) (\(tests))\(unknown). Run again right after \(clean), it passed. It is reported as Survived; \(reported).", key: mutant.key))
                    } else if second.status == .survived, firstSuites(of: mutant.id).map({ planned.selected == $0.suites }) != true {
                        // (After a run of the suites run first, the mutant goes on to the run of all tests, which decides)
                        unconfirmedKills += 1
                        // Only tests outside the reach failed, after the mutant passed the suites run first: what an earlier
                        // run left is one cause, a test that does not always pass is the other, and neither was seen
                        // A failed test that is not named may be in a suite that reaches it (#633)
                        let causes = Self.notRepeatedCauses(outsideReach: outsideReach, incomplete: first.killedByIncomplete, crash: first.status == .crash,
                                                            leftoverPossible: leftoverPossible)
                        outcome?.detail = "the first run failed (\(first.detail ?? first.status.rawValue)), the run right after the tests had passed without mutants passed: the first failure came from \(causes.detail)"
                        warn(about: mutant, RunWarning(kind: "unconfirmedKill", message: "Mutant #\(mutant.id) (\(mutant.file):\(mutant.start.line)) failed the tests once (\(Self.firstFailureText(killedBy: first.killedBy, incomplete: first.killedByIncomplete, status: first.status, detail: first.detail))) and passed when run again right after the tests had passed without mutants. It is reported as Survived; the first failure came from \(causes.warning).", key: mutant.key))
                    }
                }
            }
        }
        guard var outcome else { return }
        // A run of the suites likely to detect the mutant: a detection there is its result (the suites passed by
        // themselves without mutants, as for any narrowed run); anything else is not, and the mutant runs against all
        // selected tests, as it would have without this run
        let ranFirst = firstSuites(of: mutant.id).map { planned.selected == $0.suites } == true
        if ranFirst, let first = firstSuites(of: mutant.id) {
            let detected = outcome.status.isDetected
            let seconds = outcome.duration
            locked {
                firstRunCount += 1
                if detected {
                    firstRunDetected += 1
                } else {
                    firstRunMade.insert(mutant.id)
                    firstRunSeconds[mutant.id, default: 0] += seconds
                    firstRunSpent[mutant.id, default: 0] += Date().timeIntervalSince(aloneStart)
                    // Not a run without a result: the run against all selected tests comes next
                    schedule.runNext(mutant, note: note, interrupted: runStop.isStopped)
                }
            }
            guard detected else { return }
            let which = first.suites.count == 1 ? "the suite of tests that detected it or other mutants of its declaration before, run first by itself"
                : "the \(first.suites.count) suites of tests that detected it or other mutants of its declaration before, run first by themselves"
            outcome.detail = (outcome.detail.map { $0 + "; " } ?? "") + "detected by \(which); not run against all selected tests"
        }
        if let earlier = locked({ firstRunSeconds.removeValue(forKey: mutant.id) }) { outcome.duration += earlier }
        try locked {
            ledger.ran(.alone(aloneKind(mutant, selected: planned.selected)), seconds: outcome.duration)
            // With the run of the suites run first, and the runs without mutants before each
            let spent = Date().timeIntervalSince(aloneStart) + (firstRunSpent.removeValue(forKey: mutant.id) ?? 0)
            if schedule.isRechecking(mutant.id) {
                remaining.recheck.add(spent)
            } else if wholeRun {
                remaining.aloneWhole.add(spent)
            } else {
                remaining.alone.add(spent)
            }
            // Counted before `conclude`: a detection queued for another run (`--confirm-kills full`) is a gain all the same
            // Also when the run was queued again after a run of the suites run first or a set-back: the units it is owed to
            // say whether it counts (`pausedOwing`), not how this run was taken
            notePausedAlone(mutant, status: outcome.status, worker: worker)
            // (Not deferred here: a provisional run was deferred as soon as it was judged)
            guard conclude(mutant, status: outcome.status, selected: planned.selected, provisional: false, note: note) == .settle else { return }
            var outcome = outcome
            if schedule.isConfirmingAgainstAll(mutant.id), planned.selected == nil, outcome.status != .runnerError {
                detectionsRunAgainstAll += 1
                if outcome.status == .survived {
                    detectionsNotConfirmedByAll += 1
                    outcome.detail = "the tests that reach it failed with the mutant, and the whole selection passed: what other tests leave in the process hides the mutant's effect from them (--confirm-kills full)"
                } else if outcome.status.isDetected {
                    outcome.detail = (outcome.detail.map { $0 + "; " } ?? "") + "confirmed by the whole selection"
                }
            }
            if schedule.isRechecking(mutant.id), planned.selected == nil, outcome.status.isDetected {
                recheckedDetected += 1
                outcome.detail = "passed the tests that reach it and was detected by the whole selection (\(outcome.detail ?? outcome.status.rawValue)): a test leaves the mutant's effect in the process for a test that does not run the mutated code"
            }
            schedule.lastRunnerError[worker.index] = outcome.status == .runnerError ? (mutant, note) : nil
            let (stopped, stoppedWholeSelection) = Self.stoppedAtFirstFailure(
                lastRunStopped: observed.last?.stoppedAtFirstFailure == true, status: outcome.status, selected: planned.selected,
                rechecking: schedule.isRechecking(mutant.id) || schedule.isConfirmingAgainstAll(mutant.id))
            // Now the runs are the mutant's result: written to the journal together, as one record
            try settleResult(mutant, observed, evidence: planned.evidence, status: outcome.status, killedBy: outcome.killedBy, detail: outcome.detail,
                             duration: outcome.duration, attempts: attempt, selected: planned.selected,
                             sharedProcess: Self.aloneSharedProcess(sharedProcesses: inputs.shared != nil, directOnly: directOnly),
                             directLaunch: Self.aloneDirectLaunch(directOnly: directOnly, lastRun: observed.last), stoppedAtFirstFailure: stopped ? true : nil,
                             via: .alone(stoppedWholeSelection: stoppedWholeSelection),
                             how: Self.aloneHow(workers: workers.count, parallelPhase: parallelPhase, worker: worker.index, directOnly: directOnly,
                                                lastRun: observed.last, note: note),
                             plain: (inputs.shared == nil || (directOnly && observed.last?.directLaunch != true)) && workers.count == 1)
            // Canary: the first mutant run alone must produce a record of being evaluated as active.
            // A timeout or an infrastructure error may have stopped before the tests started, so the next one is used then.
            if !canaryDone, outcome.status != .timeout, outcome.status != .runnerError {
                canaryDone = true
                if outcome.status == .notActivated || !outcome.activated {
                    throw RunError.stage("canary", "mutant #\(mutant.id) was reached in the baseline but no activation was recorded when enabled; either TEST_RUNNER_\(inputs.session.names.active) does not reach the test process, or the path of a test depends on something that differs from the baseline's run (random values, the time, which tests ran before it, as with narrowed tests or a shared process) and this run did not reach the code; the tool cannot tell which, and a later run that gets past this check does not tell either", log: outcome.log)
                }
            }
        }
    }
}
