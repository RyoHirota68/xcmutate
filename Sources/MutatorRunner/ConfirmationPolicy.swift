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
    /// - it was the recheck of a survivor and only tests of suites that do not reach the mutant failed.
    static func repeatsAfterControl(controlsApply: Bool, status: MutantStatus?, confirmation: KillConfirmation, cleanAtRun: Bool,
                                    failedOnlyOutsideReach: Bool) -> Bool {
        guard controlsApply, let status, status.isDetected else { return false }
        return (confirmation == .all && !cleanAtRun) || status == .crash || failedOnlyOutsideReach
    }

    /// A run made while workers ran side by side (`provisional`) that timed out, or that detected the mutant where
    /// detections are confirmed serially (`confirmsSerially`), is decided by one more run alone at the end.
    static func defersUntilSerial(provisional: Bool, status: MutantStatus, confirmsSerially: Bool) -> Bool {
        provisional && (status == .timeout || (status.isDetected && confirmsSerially))
    }
}
