/// What happens to a mutant after one of its runs, before that run is taken as its result (#384, step 1).
///
/// `Judgement.classify` decides what one observation means, and `ControlLedger` holds the runs without mutants that
/// show a clean destination. These functions decide the next action from those and from the run's conditions. They
/// are pure: `MutantExecutor` asks them and then changes its queues itself, under its lock.
enum ConfirmationPolicy {
    enum Decision: Equatable, Sendable {
        /// The run is the mutant's result.
        case settle
        /// The run is being cut short (an interrupt, the time limit): half a result is not a verdict, and the mutant
        /// is listed as not run.
        case leavePending
        /// It passed the tests that reach it: one more run against the whole selection decides (unless
        /// `--no-recheck-survivors`).
        case recheckWholeSelection
        /// It was detected by narrowed tests: with `--confirm-kills full` a run against the whole selection decides.
        case confirmAgainstWholeSelection
        /// The run is repeated right after the tests passed without mutants.
        case verifyAfterControl
        /// Seen while workers ran side by side: one more run alone at the end decides.
        case deferUntilSerial
    }

    /// A mutant whose narrowed tests passed.
    /// - Parameters:
    ///   - narrowed: the run had a selection of suites (not the whole selection).
    ///   - rechecking: the mutant was queued for its run against the whole selection before.
    static func afterNarrowedPass(narrowed: Bool, recheckSurvivors: Bool, rechecking: Bool, interrupted: Bool) -> Decision {
        guard recheckSurvivors, narrowed, !rechecking else { return .settle }
        return interrupted ? .leavePending : .recheckWholeSelection
    }

    /// A mutant that narrowed tests detected (or that timed out in a shared process).
    /// - Parameter confirming: the mutant was queued for its run against the whole selection before.
    static func afterNarrowedDetection(narrowed: Bool, confirmation: KillConfirmation, confirming: Bool, interrupted: Bool) -> Decision {
        guard confirmation == .full, narrowed, !confirming else { return .settle }
        return interrupted ? .leavePending : .confirmAgainstWholeSelection
    }

    /// A run alone that detected the mutant, on a destination where the runs without mutants count
    /// (`controlsApply`). It is repeated after a passing run without mutants when:
    /// - `--confirm-kills all` and the run did not come right after one (`cleanAtRun` false);
    /// - it crashed (a test host dies for many reasons besides the mutant, and Crash is given although the number of
    ///   tests differs);
    /// - it was a run against all selected tests (the recheck of a survivor, or a run alone for another reason) and
    ///   only tests of suites that do not reach the mutant failed (`repeatsFailureOutsideReach`, #559);
    /// - it was the run against all selected tests of a mutant that passed a run of some of them just before (the
    ///   recheck of a survivor of its narrowed tests, or the run after the suites run first: `afterOwnPassingRun`),
    ///   and it did not come right after a passing run without mutants. The mutant's own passing run may have left
    ///   state on the destination that fails a test which ran before it in a run of all tests: a test that writes a
    ///   file and removes it only when the mutated code says so, while a test of an earlier suite fails on the file.
    ///   A single run of all tests never shows that failure (#535).
    static func repeatsAfterControl(controlsApply: Bool, status: MutantStatus?, confirmation: KillConfirmation, cleanAtRun: Bool,
                                    failedOnlyOutsideReach: Bool, afterOwnPassingRun: Bool = false) -> Bool {
        guard controlsApply, let status, status.isDetected else { return false }
        return ((confirmation == .all || afterOwnPassingRun) && !cleanAtRun) || status == .crash || failedOnlyOutsideReach
    }

    /// Whether a failure of a run only in suites that do not reach the mutant is repeated after a passing run without
    /// mutants (`failedOnlyOutsideReach` of `repeatsAfterControl`): a run against all selected tests (`narrowed`
    /// false), the recheck of a survivor or a run alone for another reason (#559). Not the run of `--confirm-kills full`
    /// after a detection by narrowed tests (`confirmingAgainstAll`): that run decides by itself. Not a mutant that a
    /// shared process saw evaluated before the tests started (`evaluatedAtLaunch`): what it set is there for every
    /// suite, so no failure is outside its reach. The recheck of a survivor is repeated even so (`rechecking`), as it was
    /// before #559: the launch may have been seen in another unit than the one whose suites failed.
    static func repeatsFailureOutsideReach(narrowed: Bool, confirmingAgainstAll: Bool, evaluatedAtLaunch: Bool = false, rechecking: Bool = false,
                                           failedOnlyOutsideReach: Bool) -> Bool {
        !narrowed && !confirmingAgainstAll && (rechecking || !evaluatedAtLaunch) && failedOnlyOutsideReach
    }

    /// Whether a failure outside the reach that passed when repeated (`repeatsFailureOutsideReach`) is told as such. Not
    /// after the mutant passed the suites run first, by themselves, with no passing run without mutants since
    /// (`afterOwnPassingRun` without `rechecking`): what an earlier run left behind is a cause too, and the mutant is told
    /// as a failure that came from state left by an earlier run or from a test that does not always pass (the fixture
    /// LeftoverAfterSuitesFirst).
    static func tellsFailureOutsideReach(repeated: Bool, rechecking: Bool, afterOwnPassingRun: Bool) -> Bool {
        repeated && (rechecking || !afterOwnPassingRun)
    }

    /// Whether a run follows the same mutant's passing run of some of the tests (`afterOwnPassingRun` of
    /// `repeatsAfterControl`): a run against all selected tests (`narrowed` false) that is the recheck of a survivor of
    /// its narrowed tests, or that comes after the suites run first, which passed (`passedSuitesRunFirst`).
    static func followsOwnPassingRun(narrowed: Bool, rechecking: Bool, passedSuitesRunFirst: Bool) -> Bool {
        !narrowed && (rechecking || passedSuitesRunFirst)
    }

    /// A run made while workers ran side by side (`provisional`) that timed out, or that detected the mutant where
    /// detections are confirmed serially (`confirmsSerially`), is decided by one more run alone at the end.
    static func defersUntilSerial(provisional: Bool, status: MutantStatus, confirmsSerially: Bool) -> Bool {
        provisional && (status == .timeout || (status.isDetected && confirmsSerially))
    }
}
