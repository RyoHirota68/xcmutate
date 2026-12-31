import Foundation
import MutatorCore

// What a run makes of the executor's counters after the mutant phase: the statistics in the report's durations and
// test selection, the progress lines that sum them up and the warnings that come with them. `run()` reads the counters
// once into a value (`MutantPhaseTally`) and passes it to these functions, which change nothing themselves.

/// The executor's counters of the mutant phase, read at one time (`MutantExecutor.tally`).
struct MutantPhaseTally {
    var mutantSeconds = 0.0
    var executedCount = 0
    var resumedCount = 0
    var workerCount = 0
    // Shared processes
    var sharedProcesses = 0
    var sharedSeconds = 0.0
    var sharedKilled = 0
    var sharedSurvived = 0
    var sharedTimeouts = 0
    var killedInsteadOfAlone = 0
    var killedWhilePaused = 0
    var aloneCount = 0
    var directSessions = 0
    var confirmedDirectly = 0
    var pausedCount = 0
    var ungatedSessions = 0
    var narrowedGates = 0
    var launchDirectly: RunDurations.LaunchDirectlyStatistics?
    // The test selection
    var narrowedCount = 0
    var unnarrowedCount = 0
    var allSuitesCount = 0
    var recheckedSurvivors = 0
    var recheckedDetected = 0
    var recheckFailuresNotRepeated = 0
    // The confirmation of detections
    var controlRuns = 0
    var controlSeconds = 0.0
    var confirmationRuns = 0
    var unconfirmedKills = 0
    var serialConfirmations = 0
    var detectionsRunAgainstAll = 0
    var detectionsNotConfirmedByAll = 0
    var restoredStates = 0
    var restoreFallbacks: [String: Int] = [:]
    // Where the time went
    var breakdown = PhaseLedger.Breakdown()
    var firstRunCount = 0
    var firstRunDetected = 0
    var unitLaunchesSkipped = 0
    var unitFallbacks: [String: Int] = [:]
    var firstFailureSkipped: [String: Int] = [:]
    var parallelSpan: (breakdown: PhaseLedger.Breakdown, controlSeconds: Double, seconds: Double, workerSeconds: Double)?
}

extension MutantExecutor {
    /// The counters as they stand now.
    var tally: MutantPhaseTally {
        MutantPhaseTally(
            mutantSeconds: mutantSeconds, executedCount: executedCount, resumedCount: resumedCount, workerCount: workerCount,
            sharedProcesses: sharedProcesses, sharedSeconds: sharedSeconds, sharedKilled: sharedKilled, sharedSurvived: sharedSurvived,
            sharedTimeouts: sharedTimeouts, killedInsteadOfAlone: killedInsteadOfAlone, killedWhilePaused: killedWhilePaused, aloneCount: aloneCount, directSessions: directSessions,
            confirmedDirectly: confirmedDirectly, pausedCount: pausedCount, ungatedSessions: ungatedSessions, narrowedGates: narrowedGates,
            launchDirectly: launchDirectly,
            narrowedCount: narrowedCount, unnarrowedCount: unnarrowedCount, allSuitesCount: allSuitesCount,
            recheckedSurvivors: recheckedSurvivors, recheckedDetected: recheckedDetected, recheckFailuresNotRepeated: recheckFailuresNotRepeated,
            controlRuns: controlRuns, controlSeconds: controlSeconds, confirmationRuns: confirmationRuns, unconfirmedKills: unconfirmedKills,
            serialConfirmations: serialConfirmations, detectionsRunAgainstAll: detectionsRunAgainstAll,
            detectionsNotConfirmedByAll: detectionsNotConfirmedByAll, restoredStates: restoredStates, restoreFallbacks: restoreFallbacks,
            breakdown: breakdown, firstRunCount: firstRunCount, firstRunDetected: firstRunDetected, unitLaunchesSkipped: unitLaunchesSkipped,
            unitFallbacks: unitFallbacks, firstFailureSkipped: firstFailureSkipped, parallelSpan: parallelSpan)
    }
}

/// The statistics, lines and warnings of the mutant phase, from its tally.
enum MutantPhaseSummary {
    /// `--launch-directly`: what the run measured before the mutants (`given`) with the executor's runs added, unless
    /// the option was unavailable; and its line, unless it was unavailable and nothing ran.
    static func launchDirectly(_ given: RunDurations.LaunchDirectlyStatistics, executor: RunDurations.LaunchDirectlyStatistics?)
        -> (statistics: RunDurations.LaunchDirectlyStatistics, line: String?) {
        var statistics = given
        if statistics.unavailable == nil { executor.map { statistics.merge($0) } }
        guard statistics.unavailable == nil || statistics.runs > 0 else { return (statistics, nil) }
        let line = String(format: "--launch-directly: driver %.1fs, check against the baseline %@, %d runs in processes started by the tool (%.0fs; %d Killed, %d Survived, %d made again under xcodebuild%@), %d runs without mutants there",
                          statistics.driverSeconds, statistics.validationSeconds.map { String(format: "%.1fs", $0) } ?? "not made",
                          statistics.runs, statistics.runSeconds, statistics.killed, statistics.survived, statistics.fallbacks.values.reduce(0, +),
                          statistics.fallbacks.isEmpty ? "" : ": " + statistics.fallbacks.sorted { $0.key < $1.key }.map { "\($0.value) \($0.key)" }.joined(separator: ", "),
                          statistics.directControls)
        return (statistics, line)
    }

    /// The shared processes of a run that used them (without `--launch-directly`), over `units` units.
    static func sharedProcesses(_ t: MutantPhaseTally, units: Int, trustedSurvivors: Bool) -> (statistics: RunDurations.SharedProcessStatistics, line: String) {
        let statistics = RunDurations.SharedProcessStatistics(
            processes: t.sharedProcesses, seconds: t.sharedSeconds, killed: t.sharedKilled, passed: t.sharedSurvived, alone: t.aloneCount,
            trustedSurvivors: trustedSurvivors, units: units, directProcesses: t.directSessions, confirmedDirectly: t.confirmedDirectly,
            pausedAlone: t.pausedCount, withoutStartupRuns: t.ungatedSessions, narrowedStartupRuns: t.narrowedGates, timedOut: t.sharedTimeouts,
            killedInsteadOfAlone: units > 1 ? t.killedInsteadOfAlone : nil, killedWhilePaused: units > 1 ? t.killedWhilePaused : nil)
        let killedNotes = [t.killedInsteadOfAlone > 0 ? "\(t.killedInsteadOfAlone) by another target than one that could not run them" : nil,
                           t.killedWhilePaused > 0 ? "\(t.killedWhilePaused) by another target while one that reaches them was paused" : nil].compactMap { $0 }
        let line = String(format: "shared processes: %d (%.0fs in total, %d started without xcodebuild, %d without the two runs at the start), %d mutants killed there%@, %d timed out there, %d passed there%@, %d runs under xcodebuild%@",
                          t.sharedProcesses, t.sharedSeconds, t.directSessions, t.ungatedSessions, t.sharedKilled,
                          killedNotes.isEmpty ? "" : " (" + killedNotes.joined(separator: "; ") + ")",
                          t.sharedTimeouts, t.sharedSurvived,
                          trustedSurvivors ? " (not run again)" : " (\(t.confirmedDirectly) confirmed in a new process started by the tool)",
                          t.aloneCount, t.pausedCount > 0 ? " (\(t.pausedCount) of them while shared processes were paused)" : "")
        return (statistics, line)
    }

    /// `--select-tests reach` (or an impact map): the counts of narrowed mutants in the report's test selection, its
    /// line, and the warning `survivorsNotRechecked` when survivors were not run against every test.
    /// - Parameters:
    ///   - executorResults: the results that the executor gave.
    ///   - reused: the results taken over by `--reuse`; a Killed among them keeps the mark of its run.
    static func testSelection(_ t: MutantPhaseTally, selection: RunReport.TestSelection?, recheckSurvivors: Bool,
                              executorResults: [MutantResult], reused: [MutantResult])
        -> (selection: RunReport.TestSelection?, lines: [String], warning: RunWarning?) {
        var selection = selection
        var lines: [String] = []
        var warning: RunWarning?
        if selection?.mode != "impact" { selection?.mode = "reach" }
        selection?.narrowedMutants = t.narrowedCount
        selection?.unnarrowedMutants = t.unnarrowedCount
        selection?.allSuitesMutants = t.allSuitesCount
        let allSuites = t.allSuitesCount > 0 ? " (\(t.allSuitesCount) of them because the suites that reach them are all the suites)" : ""
        lines.append("tests selected by reach for \(t.narrowedCount) mutants; \(t.unnarrowedCount) were run against the whole selection\(allSuites)")
        selection?.recheckSurvivors = recheckSurvivors
        let narrowedOnly = executorResults.filter { $0.narrowedOnly == true && $0.status == .survived }.count
        let detections = executorResults + reused
        selection?.detectedNarrowedOnly = detections.filter { $0.narrowedOnly == true && $0.status.isDetected }.count
        selection?.detectedNarrowedOnlyShared = detections.filter { $0.narrowedOnly == true && $0.status.isDetected && $0.sharedProcess == true }.count
        selection?.survivedNarrowedOnly = narrowedOnly
        if narrowedOnly > 0 {
            let message = "\(narrowedOnly) mutants are reported as Survived after passing only the tests that reach them; they were not run against the other tests (--no-recheck-survivors). A test that reads state left by a test that runs the mutated code (a singleton that one suite configures and another reads) could still detect them. They are marked `narrowedOnly` in the reports; run without --no-recheck-survivors to have them run against every test."
            lines.append(message)
            warning = RunWarning(kind: "survivorsNotRechecked", message: message)
        }
        return (selection, lines, warning)
    }

    /// The lines about results taken from an earlier run's journal and about the recheck of survivors.
    static func resumeAndRecheckLines(_ t: MutantPhaseTally) -> [String] {
        var lines: [String] = []
        if t.resumedCount > 0 { lines.append("\(t.resumedCount) results taken from the journal of the earlier run") }
        if t.recheckedSurvivors > 0 {
            let notRepeated = t.recheckFailuresNotRepeated > 0
                ? "; failed there only in suites that do not reach them and passed when run again after a passing run without mutants (Survived): \(t.recheckFailuresNotRepeated)" : ""
            lines.append("recheck of survivors: \(t.recheckedSurvivors) mutants that survived the tests that reach them were run against the whole selection; detected there: \(t.recheckedDetected)" + notRepeated)
        }
        return lines
    }

    /// What `--confirm-kills restore` could not put back, for the warning `restoreFellBack`.
    struct RestoreNotes {
        var differingPasteboards: [String] = []
        var differingCalendars: [String] = []
    }

    /// The confirmation of detections: its statistics, its lines and the warning `restoreFellBack`.
    /// - Parameters:
    ///   - restore: with `--confirm-kills restore`, what the snapshot could not put back; nil without it.
    ///   - shareHintAllowed: false when `--shared-process auto` has weighed the runs without mutants already.
    static func confirmation(_ t: MutantPhaseTally, mode: KillConfirmation, recheckSurvivors: Bool, restore: RestoreNotes?,
                             shareHintAllowed: Bool, mutantPhaseSeconds: Double, sharedProcess: RunSession.SharedProcessUse)
        -> (statistics: RunDurations.ConfirmationStatistics, lines: [String], warnings: [RunWarning]) {
        let fallbacks = t.restoreFallbacks.values.reduce(0, +)
        let statistics = RunDurations.ConfirmationStatistics(
            mode: mode.rawValue, controlRuns: t.controlRuns, controlSeconds: t.controlSeconds,
            repeatedRuns: t.confirmationRuns, notConfirmed: t.unconfirmedKills, runAgainAlone: t.serialConfirmations,
            recheckedSurvivors: recheckSurvivors ? t.recheckedSurvivors : nil, recheckedDetected: recheckSurvivors ? t.recheckedDetected : nil,
            detectionsRunAgainstAll: mode == .full ? t.detectionsRunAgainstAll : nil,
            detectionsNotConfirmedByAll: mode == .full ? t.detectionsNotConfirmedByAll : nil,
            restoredStates: restore != nil ? t.restoredStates : nil, restoreFallbacks: restore != nil ? fallbacks : nil)
        var lines: [String] = []
        var warnings: [RunWarning] = []
        if let restore {
            lines.append("--confirm-kills restore: \(t.restoredStates) runs without mutants replaced by putting the snapshot back; \(fallbacks) run as with auto because it could not be done")
            if fallbacks > 0 {
                let reasons = t.restoreFallbacks.sorted { $0.value > $1.value }.prefix(5).map { "\($0.value)× \($0.key)" }.joined(separator: "; ")
                warnings.append(RunWarning(kind: "restoreFellBack", message: "--confirm-kills restore: \(fallbacks) times the snapshot could not stand for a run without mutants, and the tests were run instead: \(reasons)\(SimulatorRestore.pasteboardNote(restore.differingPasteboards))\(SimulatorRestore.calendarNote(restore.differingCalendars))"))
            }
        }
        if mode == .full, t.detectionsRunAgainstAll > 0 {
            lines.append("--confirm-kills full: \(t.detectionsRunAgainstAll) mutants that their narrowed tests detected were run against the whole selection; passed there (Survived): \(t.detectionsNotConfirmedByAll)")
        }
        if t.controlRuns + t.confirmationRuns + t.serialConfirmations > 0 {
            lines.append(String(format: "confirmation of detections (--confirm-kills %@): %d runs without mutants between mutants (%.0fs), %d mutants run a second time (%d passed then), %d detections seen in parallel run again alone",
                                mode.rawValue, t.controlRuns, t.controlSeconds, t.confirmationRuns, t.unconfirmedKills, t.serialConfirmations))
            // Not after --shared-process auto has weighed it, and not for a handful of runs
            if shareHintAllowed, t.controlRuns >= 5,
               let hint = RunSession.controlShareHint(controlSeconds: t.controlSeconds, mutantPhaseSeconds: mutantPhaseSeconds, sharedProcess: sharedProcess) {
                lines.append(hint)
            }
        }
        return (statistics, lines, warnings)
    }

    /// Where the time of the mutant phase went: the parts that are as long as runs of the tests, and the rest. Nil when
    /// the phase was not timed or no mutant was run.
    static func breakdown(_ t: MutantPhaseTally, phaseSeconds: Double?, finalBaselineSeconds: Double) -> RunDurations.Breakdown? {
        guard let phase = phaseSeconds, t.executedCount > 0 else { return nil }
        let b = t.breakdown
        // The parts are summed over the workers; `fitted` makes those of the time they ran side by side shares of it
        return RunDurations.Breakdown.fitted(RunDurations.Breakdown(
            startupRunSeconds: b.startupRunSeconds, startupRunProcesses: b.startupRunProcesses,
            wholeSelectionSeconds: b.wholeSelectionSeconds, wholeSelectionMutants: b.wholeSelectionMutants, wholeSelectionReasons: b.wholeSelectionReasons,
            wholeSelectionStopped: b.wholeSelectionStopped, firstRuns: t.firstRunCount > 0 ? t.firstRunCount : nil,
            firstRunDetected: t.firstRunCount > 0 ? t.firstRunDetected : nil,
            unitLaunchesSkipped: t.unitLaunchesSkipped > 0 ? t.unitLaunchesSkipped : nil,
            unitFallbacks: t.unitFallbacks.isEmpty ? nil : t.unitFallbacks,
            firstFailureSkipped: t.firstFailureSkipped.isEmpty ? nil : t.firstFailureSkipped,
            ownTestsSeconds: b.ownTestsSeconds, ownTestsMutants: b.ownTestsMutants, recheckSeconds: b.recheckSeconds, recheckMutants: b.recheckMutants,
            controlSeconds: t.controlSeconds, finalBaselineSeconds: finalBaselineSeconds, lostProcesses: b.lostProcesses,
            otherSeconds: 0, totalSeconds: 0), phaseSeconds: phase, parallel: t.parallelSpan.map { span in
                (RunDurations.Breakdown(startupRunSeconds: span.breakdown.startupRunSeconds, startupRunProcesses: 0, wholeSelectionSeconds: span.breakdown.wholeSelectionSeconds,
                                        wholeSelectionMutants: 0, wholeSelectionReasons: [:], ownTestsSeconds: span.breakdown.ownTestsSeconds, ownTestsMutants: 0,
                                        recheckSeconds: span.breakdown.recheckSeconds, recheckMutants: 0, controlSeconds: span.controlSeconds, finalBaselineSeconds: 0,
                                        lostProcesses: 0, otherSeconds: 0, totalSeconds: 0),
                 span.seconds, span.workerSeconds, t.workerCount)
            })
    }
}
