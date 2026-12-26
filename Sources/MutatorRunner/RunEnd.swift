import Foundation

/// How the required work of a run ended (#474): every mutant has a result and every destination's check for state
/// left by earlier runs reached its outcome, or the run was stopped, and in which phase. The journal's record, the
/// report's flags and whether the run's results may be kept for `--reuse` all come from this one value.
struct RunEnd: Equatable {
    /// Where the run was stopped.
    enum Phase: String, Codable, Sendable {
        /// Before every mutant had a result (`pendingKeys` lists the rest).
        case mutants
        /// After the last mutant, while the destinations were brought back to a state without mutants.
        case settlingDestinations
        /// After the last mutant, during a final baseline.
        case finalBaseline
    }

    enum Outcome: Equatable {
        /// Every required check reached its outcome; `stateLeak`: a final baseline failed or ran another number of tests.
        case completed(stateLeak: Bool)
        /// Stopped in `phase`. `unchecked`: the workers whose check for state left by earlier runs has no outcome (none
        /// for `.mutants`, where `--resume` runs the rest under the existing rules).
        case stopped(Phase, unchecked: [Int])
    }

    var outcome: Outcome

    static func completed(stateLeak: Bool) -> RunEnd { RunEnd(outcome: .completed(stateLeak: stateLeak)) }
    static func stopped(_ phase: Phase, unchecked: [Int] = []) -> RunEnd { RunEnd(outcome: .stopped(phase, unchecked: unchecked)) }

    /// The journal is marked finished: `--resume` refuses it, and default work directories no longer keep it.
    var writesFinished: Bool { if case .completed = outcome { true } else { false } }
    /// The report's `interrupted`.
    var interrupted: Bool { !writesFinished }
    /// The check that was stopped after the last mutant (the report's `stoppedCheck`), nil otherwise.
    var stoppedCheck: Phase? {
        if case .stopped(let phase, _) = outcome, phase != .mutants { phase } else { nil }
    }
    /// The workers whose check has no outcome, recorded in the journal for `--resume`.
    var uncheckedWorkers: [Int] { if case .stopped(_, let unchecked) = outcome { unchecked } else { [] } }
    /// What this run detected may be kept for `--reuse`: only after every check passed. (A warning `stateLeak` of a
    /// check during the mutants keeps them out as well; `RunSession` looks at those.)
    var allowsReuse: Bool { outcome == .completed(stateLeak: false) }

    /// What a final baseline gave.
    enum FinalCheck: Equatable {
        case passed
        /// It failed or ran another number of tests.
        case stateLeak
        /// The run was stopped before its result was known: it says nothing about state left behind.
        case stopped
    }

    /// The part of a run after its mutants, with its steps given as functions: the order of the steps and where a stop
    /// is noticed are decided here, and the tests drive it without a destination.
    ///
    /// - Parameters:
    ///   - stopped: the run was stopped by the end of the mutant phase.
    ///   - pending: the number of mutants without a result. A stop with none left counts as a stop in the check
    ///     that was to follow: the destinations were not settled.
    ///   - workers: the workers that are still in use, in order.
    ///   - isStopped: whether the run has been stopped (a signal, the time limit, a decided gate).
    ///   - settle: brings the destinations back to a state without mutants; returns the workers whose last run was a
    ///     passing run without mutants, which need no final baseline, and the workers still in use after it (settling
    ///     can give up a worker).
    ///   - beforeFinalBaselines: called with the workers that get one, before the first.
    ///   - finalBaseline: runs the final baseline on a worker.
    ///   - onStop: called once, when the stop is noticed, with the phase.
    static func finish(stopped: Bool, pending: Int, workers: [Int], isStopped: () -> Bool,
                       settle: () -> (settled: Set<Int>, workers: [Int]),
                       beforeFinalBaselines: ([Int]) -> Void, finalBaseline: (Int) throws -> FinalCheck,
                       onStop: (Phase) -> Void) rethrows -> RunEnd {
        if stopped, pending > 0 {
            onStop(.mutants)
            return .stopped(.mutants)
        }
        // A stop during settling leaves no outcome that can be trusted for any destination
        guard !stopped else {
            onStop(.settlingDestinations)
            return .stopped(.settlingDestinations, unchecked: workers)
        }
        let (settled, remaining) = settle()
        if isStopped() {
            onStop(.settlingDestinations)
            return .stopped(.settlingDestinations, unchecked: workers.filter(remaining.contains))
        }
        let unsettled = remaining.filter { !settled.contains($0) }
        if !unsettled.isEmpty { beforeFinalBaselines(unsettled) }
        var leaked = false
        for (position, index) in unsettled.enumerated() {
            // A stop between two final baselines leaves the rest without one; a final baseline that ended with its
            // result is that worker's outcome, whenever the stop came after it
            let check: FinalCheck = isStopped() ? .stopped : try finalBaseline(index)
            if check == .stopped {
                onStop(.finalBaseline)
                return .stopped(.finalBaseline, unchecked: Array(unsettled[position...]))
            }
            leaked = leaked || check == .stateLeak
        }
        return .completed(stateLeak: leaked)
    }

    /// The workers of an earlier run continued with `--resume` whose check for state left behind cannot be repeated:
    /// every worker that the journal records as unchecked. A resumed run does not test what the earlier run left: it
    /// makes the work copy anew (files that tests left there are gone), the simulators that the tool made for workers
    /// are deleted when a run ends, and any destination may have run other work in between. A baseline that passes in
    /// the resumed run therefore says nothing about the state that the earlier run's last mutants left.
    static func checksNotRepeatable(recorded: [[Int]]) -> [Int] {
        Set(recorded.joined()).sorted()
    }
}
