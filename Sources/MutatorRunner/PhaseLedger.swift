/// The counters of the mutant phase, recorded at two transitions (#472).
///
/// Each counter is of one of two kinds:
/// - **Runs** (`ran`): a run of one mutant that ended with an outcome, whatever happens next. The mutant may get its
///   result from it, be queued for another run (a recheck, `--confirm-kills full`, a confirmation, a run alone after a
///   shared process), be deferred to the serial runs at the end, or be set back to run again. A run cut short by a stop
///   (an interrupt, the time limit, a decided gate) has no outcome: it is not recorded, and the mutant is reported as
///   not run.
/// - **Settled mutants** (`settled`): counted once, when the mutant's result is written (`settleResult`), by where its
///   verdict came from. `unsettled` takes such a count back when the result is forgotten and the mutant runs again.
///
/// A value without locks: `MutantExecutor` keeps it under its own lock. The drivers record transitions here and change
/// no counter themselves.
struct PhaseLedger {
    /// What a run in a shared process ended with.
    enum Outcome: Equatable, Sendable {
        case detected, passed, timedOut
    }

    /// What a run of a mutant in a process of its own ran against.
    enum Alone: Equatable, Sendable {
        /// Its own narrowed tests.
        case ownTests
        /// Every selected test, other than a recheck, for the reason that the breakdown gives (or the suites that
        /// detected mutants of its declaration before, run first: their time is part of this run).
        case wholeSelection(reason: String)
        /// Every selected test, because it passed its narrowed tests or for `--confirm-kills full`.
        case recheck
    }

    /// How one run of a mutant ran.
    enum Run: Equatable, Sendable {
        /// In a shared process, with the other mutants of its batch.
        case shared(Outcome)
        /// In a new process started by the tool, to confirm a pass in a shared process; `wholeSelection`: against
        /// every selected test, as the recheck of a survivor of its narrowed tests.
        case newProcess(wholeSelection: Bool)
        /// In a process of its own (under `xcodebuild`, or started by the tool with `--launch-directly`). A repeat
        /// after a run without result, a repeat after a run without mutants, and a run one test target after another
        /// are part of the same run.
        case alone(Alone)
    }

    /// Where a mutant's verdict came from.
    enum Settlement: Equatable, Sendable {
        /// A shared process; `insteadOfAlone`: a unit could not run the mutant and another unit detected it;
        /// `whilePaused`: a unit that reaches it was paused (#494) and another unit detected it.
        case shared(Outcome, insteadOfAlone: Bool, whilePaused: Bool = false)
        /// A pass in a new process started by the tool.
        case newProcess
        /// A run of its own; `stoppedWholeSelection`: against all selected tests, other than a recheck, and stopped at
        /// its first failing test.
        case alone(stoppedWholeSelection: Bool)
    }

    /// Where the time of the mutant phase went (`RunDurations.Breakdown`), as measured while it ran.
    struct Breakdown: Equatable, Sendable {
        /// Processes: the two runs without mutants at the start of shared processes.
        var startupRunSeconds = 0.0
        var startupRunProcesses = 0
        /// Runs alone against every selected test, other than rechecks, and the reasons for them.
        var wholeSelectionSeconds = 0.0
        var wholeSelectionMutants = 0
        var wholeSelectionReasons: [String: Int] = [:]
        /// Settled mutants: of the runs above, those Killed by a run stopped at its first failing test.
        var wholeSelectionStopped = 0
        /// Runs alone against their own narrowed tests.
        var ownTestsSeconds = 0.0
        var ownTestsMutants = 0
        /// Runs against every selected test as a recheck or for `--confirm-kills full`: alone, or in a new process.
        var recheckSeconds = 0.0
        var recheckMutants = 0
        /// Processes: shared processes lost to a crash or a hang.
        var lostProcesses = 0
    }

    // Runs

    /// Time of every run of a mutant, summed over workers.
    private(set) var mutantSeconds = 0.0
    /// Runs of a mutant in a process of its own.
    private(set) var aloneRuns = 0
    /// Runs in a shared process in which the mutant's tests passed. A mutant ends with an outcome in a shared process
    /// at most once, so this is also the number of such mutants.
    private(set) var sharedPasses = 0
    private(set) var breakdown = Breakdown()

    // Settled mutants

    /// Verdicts that came from a shared process with the mutant detected.
    private(set) var sharedKilled = 0
    /// Of `sharedKilled`: mutants that a unit could not run in its shared process and that another unit detected.
    private(set) var killedInsteadOfAlone = 0
    /// Of `sharedKilled`: mutants that a paused unit reaches and that another unit detected while it was paused.
    private(set) var killedWhilePaused = 0
    /// Verdicts of Timeout that came from a shared process.
    private(set) var sharedTimeouts = 0
    /// Verdicts that came from a pass in a new process started by the tool.
    private(set) var confirmedDirectly = 0
    /// What each settled mutant was counted under, so that `unsettled` takes back exactly that.
    private var settlements: [Int: Settlement] = [:]

    /// A run of a mutant ended with an outcome (before its next step is decided).
    mutating func ran(_ run: Run, seconds: Double) {
        mutantSeconds += seconds
        switch run {
        case let .shared(outcome):
            if outcome == .passed { sharedPasses += 1 }
        case let .newProcess(wholeSelection):
            if wholeSelection {
                breakdown.recheckSeconds += seconds
                breakdown.recheckMutants += 1
            }
        case let .alone(against):
            aloneRuns += 1
            switch against {
            case .ownTests:
                breakdown.ownTestsSeconds += seconds
                breakdown.ownTestsMutants += 1
            case let .wholeSelection(reason):
                breakdown.wholeSelectionSeconds += seconds
                breakdown.wholeSelectionMutants += 1
                breakdown.wholeSelectionReasons[reason, default: 0] += 1
            case .recheck:
                breakdown.recheckSeconds += seconds
                breakdown.recheckMutants += 1
            }
        }
    }

    /// The result of mutant `id` was written, with its verdict from `settlement`.
    mutating func settled(_ id: Int, via settlement: Settlement) {
        if let earlier = settlements[id] { count(earlier, by: -1) }
        settlements[id] = settlement
        count(settlement, by: 1)
    }

    /// The result of mutant `id` was forgotten (it runs again elsewhere): its settled counts are taken back. Its runs
    /// stay counted; they were made.
    mutating func unsettled(_ id: Int) {
        guard let settlement = settlements.removeValue(forKey: id) else { return }
        count(settlement, by: -1)
    }

    /// A shared process made the two runs without mutants at its start, in `seconds`.
    mutating func startupRuns(seconds: Double) {
        breakdown.startupRunSeconds += seconds
        breakdown.startupRunProcesses += 1
    }

    /// A shared process was lost to a crash or a hang.
    mutating func lostProcess() {
        breakdown.lostProcesses += 1
    }

    private mutating func count(_ settlement: Settlement, by step: Int) {
        switch settlement {
        case let .shared(.detected, insteadOfAlone, whilePaused):
            sharedKilled += step
            if insteadOfAlone { killedInsteadOfAlone += step }
            if whilePaused { killedWhilePaused += step }
        case .shared(.timedOut, _, _):
            sharedTimeouts += step
        case .shared(.passed, _, _):
            break
        case .newProcess:
            confirmedDirectly += step
        case let .alone(stoppedWholeSelection):
            if stoppedWholeSelection { breakdown.wholeSelectionStopped += step }
        }
    }
}
