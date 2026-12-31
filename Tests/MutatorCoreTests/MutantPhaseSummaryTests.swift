import Foundation
@testable import MutatorCore
@testable import MutatorRunner
import Testing

/// What a run makes of the executor's counters after the mutant phase (`MutantPhaseSummary`): the statistics, the
/// progress lines and the warnings, from fixed counters.
@Suite struct MutantPhaseSummaryTests {
    static func result(_ id: Int, _ status: MutantStatus, narrowedOnly: Bool? = nil, shared: Bool? = nil, reused: Bool? = nil) -> MutantResult {
        var result = FinalReportTests.result(id, status)
        result.narrowedOnly = narrowedOnly
        result.sharedProcess = shared
        result.reused = reused
        return result
    }

    // MARK: - --launch-directly

    @Test func theRunsOfLaunchDirectlyAreAddedToWhatTheRunMeasuredBefore() {
        var given = RunDurations.LaunchDirectlyStatistics()
        given.driverSeconds = 2.25
        given.validationSeconds = 1.5
        var executor = RunDurations.LaunchDirectlyStatistics()
        executor.runs = 4
        executor.runSeconds = 30.4
        executor.killed = 2
        executor.survived = 1
        executor.fallbacks = ["noResult": 1, "crash": 2]
        executor.directControls = 3
        let summary = MutantPhaseSummary.launchDirectly(given, executor: executor)
        #expect(summary.statistics.runs == 4)
        #expect(summary.statistics.driverSeconds == 2.25)
        #expect(summary.line == "--launch-directly: driver 2.2s, check against the baseline 1.5s, 4 runs in processes started by the tool (30s; 2 Killed, 1 Survived, 3 made again under xcodebuild: 2 crash, 1 noResult), 3 runs without mutants there")

        // Nothing made again, and no check against the baseline
        let plain = MutantPhaseSummary.launchDirectly(RunDurations.LaunchDirectlyStatistics(), executor: nil)
        #expect(plain.line == "--launch-directly: driver 0.0s, check against the baseline not made, 0 runs in processes started by the tool (0s; 0 Killed, 0 Survived, 0 made again under xcodebuild), 0 runs without mutants there")
    }

    @Test func launchDirectlyThatWasUnavailableKeepsItsOwnCountsAndHasALineOnlyAfterRuns() {
        var given = RunDurations.LaunchDirectlyStatistics()
        given.unavailable = "the driver did not compile"
        var executor = RunDurations.LaunchDirectlyStatistics()
        executor.runs = 2
        let unavailable = MutantPhaseSummary.launchDirectly(given, executor: executor)
        #expect(unavailable.statistics == given)
        #expect(unavailable.line == nil)

        // Stopped after runs: the line still sums them up
        var stopped = given
        stopped.runs = 1
        let afterRuns = MutantPhaseSummary.launchDirectly(stopped, executor: executor)
        #expect(afterRuns.statistics.runs == 1)
        #expect(afterRuns.line?.contains(", 1 runs in processes started by the tool") == true)
    }

    // MARK: - Shared processes

    @Test func theSharedProcessesOfOneUnit() {
        var t = MutantPhaseTally()
        t.sharedProcesses = 3
        t.sharedSeconds = 120.4
        t.sharedKilled = 7
        t.sharedSurvived = 2
        t.sharedTimeouts = 1
        t.killedInsteadOfAlone = 0
        t.aloneCount = 4
        t.directSessions = 2
        t.confirmedDirectly = 2
        t.ungatedSessions = 1
        t.narrowedGates = 2
        let summary = MutantPhaseSummary.sharedProcesses(t, units: 1, trustedSurvivors: false)
        let s = summary.statistics
        #expect([s.processes, s.killed, s.passed, s.alone] as [Int] == [3, 7, 2, 4])
        #expect(s.seconds == 120.4)
        #expect(!s.trustedSurvivors)
        #expect(s.units == 1 && s.directProcesses == 2 && s.confirmedDirectly == 2 && s.pausedAlone == 0)
        #expect(s.withoutStartupRuns == 1 && s.narrowedStartupRuns == 2 && s.timedOut == 1)
        #expect(s.killedInsteadOfAlone == nil && s.killedWhilePaused == nil)
        #expect(summary.line == "shared processes: 3 (120s in total, 2 started without xcodebuild, 1 without the two runs at the start), 7 mutants killed there, 1 timed out there, 2 passed there (2 confirmed in a new process started by the tool), 4 runs under xcodebuild")
    }

    @Test func theSharedProcessesOfSeveralUnitsWithTrustedSurvivorsAndPauses() {
        var t = MutantPhaseTally()
        t.sharedProcesses = 2
        t.sharedKilled = 5
        t.killedInsteadOfAlone = 2
        t.aloneCount = 6
        t.pausedCount = 3
        let summary = MutantPhaseSummary.sharedProcesses(t, units: 2, trustedSurvivors: true)
        #expect(summary.statistics.trustedSurvivors)
        #expect(summary.statistics.units == 2)
        #expect(summary.statistics.killedInsteadOfAlone == 2)
        #expect(summary.statistics.killedWhilePaused == 0)
        #expect(summary.statistics.pausedAlone == 3)
        #expect(summary.line == "shared processes: 2 (0s in total, 0 started without xcodebuild, 0 without the two runs at the start), 5 mutants killed there (2 by another target than one that could not run them), 0 timed out there, 0 passed there (not run again), 6 runs under xcodebuild (3 of them while shared processes were paused)")
    }

    @Test func theKillsByAnotherTargetAreNamedTogether() {
        var t = MutantPhaseTally()
        t.sharedKilled = 6
        t.killedWhilePaused = 1
        let paused = MutantPhaseSummary.sharedProcesses(t, units: 3, trustedSurvivors: true)
        #expect(paused.statistics.killedWhilePaused == 1)
        #expect(paused.statistics.killedInsteadOfAlone == 0)
        #expect(paused.line.contains(", 6 mutants killed there (1 by another target while one that reaches them was paused), "))
        t.killedInsteadOfAlone = 2
        let both = MutantPhaseSummary.sharedProcesses(t, units: 3, trustedSurvivors: true)
        #expect(both.line.contains(", 6 mutants killed there (2 by another target than one that could not run them; 1 by another target while one that reaches them was paused), "))
    }

    // MARK: - The test selection

    @Test func theTestSelectionCountsTheNarrowedMutantsAndTheirDetections() throws {
        var t = MutantPhaseTally()
        t.narrowedCount = 5
        t.unnarrowedCount = 2
        t.allSuitesCount = 0
        let selection = RunReport.TestSelection(mode: "auto", fallback: false, onlyTesting: [], matches: [])
        let executorResults = [
            Self.result(0, .killed, narrowedOnly: true, shared: true),
            Self.result(1, .killed, narrowedOnly: true),
            Self.result(2, .crash, narrowedOnly: true, shared: true),
            Self.result(3, .killed, narrowedOnly: false, shared: true),
            Self.result(4, .survived),
        ]
        // A Survived taken over by --reuse is not a detection, also when its run was in a shared process
        let reused = [Self.result(5, .killed, narrowedOnly: true, shared: true, reused: true), Self.result(6, .survived, narrowedOnly: true, reused: true),
                      Self.result(7, .survived, narrowedOnly: true, shared: true, reused: true)]
        let summary = MutantPhaseSummary.testSelection(t, selection: selection, recheckSurvivors: true, executorResults: executorResults, reused: reused)
        let s = try #require(summary.selection)
        #expect(s.mode == "reach")
        #expect(s.narrowedMutants == 5 && s.unnarrowedMutants == 2 && s.allSuitesMutants == 0)
        #expect(s.recheckSurvivors == true)
        #expect(s.detectedNarrowedOnly == 4)
        #expect(s.detectedNarrowedOnlyShared == 3)
        #expect(s.survivedNarrowedOnly == 0)
        #expect(summary.lines == ["tests selected by reach for 5 mutants; 2 were run against the whole selection"])
        #expect(summary.warning == nil)
    }

    @Test func survivorsOfTheirNarrowedTestsAloneAreWarnedAbout() throws {
        var t = MutantPhaseTally()
        t.narrowedCount = 3
        t.unnarrowedCount = 4
        t.allSuitesCount = 4
        let selection = RunReport.TestSelection(mode: "impact", fallback: false, onlyTesting: [], matches: [])
        let executorResults = [Self.result(0, .survived, narrowedOnly: true), Self.result(1, .survived, narrowedOnly: true), Self.result(2, .killed, narrowedOnly: true)]
        let summary = MutantPhaseSummary.testSelection(t, selection: selection, recheckSurvivors: false, executorResults: executorResults, reused: [])
        let s = try #require(summary.selection)
        #expect(s.mode == "impact")
        #expect(s.recheckSurvivors == false)
        #expect(s.survivedNarrowedOnly == 2)
        #expect(s.detectedNarrowedOnly == 1)
        let message = "2 mutants are reported as Survived after passing only the tests that reach them; they were not run against the other tests (--no-recheck-survivors). A test that reads state left by a test that runs the mutated code (a singleton that one suite configures and another reads) could still detect them. They are marked `narrowedOnly` in the reports; run without --no-recheck-survivors to have them run against every test."
        #expect(summary.lines == [
            "tests selected by reach for 3 mutants; 4 were run against the whole selection (4 of them because the suites that reach them are all the suites)",
            message,
        ])
        #expect(summary.warning == RunWarning(kind: "survivorsNotRechecked", message: message))
    }

    @Test func aRunWithoutARecordOfItsSelectionStillSaysHowItNarrowed() {
        var t = MutantPhaseTally()
        t.narrowedCount = 1
        let summary = MutantPhaseSummary.testSelection(t, selection: nil, recheckSurvivors: true, executorResults: [], reused: [])
        #expect(summary.selection == nil)
        #expect(summary.lines == ["tests selected by reach for 1 mutants; 0 were run against the whole selection"])
    }

    @Test func theLinesAboutAResumeAndTheRecheckOfSurvivors() {
        #expect(MutantPhaseSummary.resumeAndRecheckLines(MutantPhaseTally()).isEmpty)
        var t = MutantPhaseTally()
        t.resumedCount = 3
        t.recheckedSurvivors = 4
        t.recheckedDetected = 1
        #expect(MutantPhaseSummary.resumeAndRecheckLines(t) == [
            "3 results taken from the journal of the earlier run",
            "recheck of survivors: 4 mutants that survived the tests that reach them were run against the whole selection; detected there: 1",
        ])
        t.resumedCount = 0
        t.recheckFailuresNotRepeated = 2
        #expect(MutantPhaseSummary.resumeAndRecheckLines(t) == [
            "recheck of survivors: 4 mutants that survived the tests that reach them were run against the whole selection; detected there: 1; failed there only in suites that do not reach them and passed when run again after a passing run without mutants (Survived): 2",
        ])
    }

    // MARK: - The confirmation of detections

    @Test func theConfirmationOfAutoWithoutRunsHasNoLine() {
        var t = MutantPhaseTally()
        t.recheckedSurvivors = 2
        t.recheckedDetected = 1
        t.detectionsRunAgainstAll = 3
        t.restoredStates = 4
        let summary = MutantPhaseSummary.confirmation(t, mode: .auto, recheckSurvivors: false, restore: nil, shareHintAllowed: true,
                                                      mutantPhaseSeconds: 100, sharedProcess: .notUsed)
        let s = summary.statistics
        #expect(s.mode == "auto")
        #expect([s.controlRuns, s.repeatedRuns, s.notConfirmed, s.runAgainAlone] as [Int] == [0, 0, 0, 0])
        #expect(s.recheckedSurvivors == nil && s.recheckedDetected == nil)
        #expect(s.detectionsRunAgainstAll == nil && s.detectionsNotConfirmedByAll == nil)
        #expect(s.restoredStates == nil && s.restoreFallbacks == nil)
        #expect(summary.lines.isEmpty)
        #expect(summary.warnings.isEmpty)
    }

    @Test func theConfirmationOfFullCountsTheRunsAgainstTheWholeSelection() {
        var t = MutantPhaseTally()
        t.controlRuns = 2
        t.controlSeconds = 30.4
        t.confirmationRuns = 1
        t.unconfirmedKills = 1
        t.serialConfirmations = 3
        t.recheckedSurvivors = 2
        t.recheckedDetected = 1
        t.detectionsRunAgainstAll = 3
        t.detectionsNotConfirmedByAll = 1
        let summary = MutantPhaseSummary.confirmation(t, mode: .full, recheckSurvivors: true, restore: nil, shareHintAllowed: true,
                                                      mutantPhaseSeconds: 100, sharedProcess: .used)
        let s = summary.statistics
        #expect(s.mode == "full")
        #expect([s.controlRuns, s.repeatedRuns, s.notConfirmed, s.runAgainAlone] as [Int] == [2, 1, 1, 3])
        #expect(s.controlSeconds == 30.4)
        #expect(s.recheckedSurvivors == 2 && s.recheckedDetected == 1)
        #expect(s.detectionsRunAgainstAll == 3 && s.detectionsNotConfirmedByAll == 1)
        #expect(summary.lines == [
            "--confirm-kills full: 3 mutants that their narrowed tests detected were run against the whole selection; passed there (Survived): 1",
            "confirmation of detections (--confirm-kills full): 2 runs without mutants between mutants (30s), 1 mutants run a second time (1 passed then), 3 detections seen in parallel run again alone",
        ])
        #expect(summary.warnings.isEmpty)

        // No detection run against the whole selection: no line about it
        t.detectionsRunAgainstAll = 0
        t.detectionsNotConfirmedByAll = 0
        let none = MutantPhaseSummary.confirmation(t, mode: .full, recheckSurvivors: true, restore: nil, shareHintAllowed: true,
                                                   mutantPhaseSeconds: 100, sharedProcess: .used)
        #expect(none.statistics.detectionsRunAgainstAll == 0)
        #expect(none.lines == [
            "confirmation of detections (--confirm-kills full): 2 runs without mutants between mutants (30s), 1 mutants run a second time (1 passed then), 3 detections seen in parallel run again alone",
        ])
    }

    @Test func theConfirmationByRestoreSaysWhatItCouldNotPutBack() {
        var t = MutantPhaseTally()
        t.restoredStates = 9
        t.restoreFallbacks = ["a": 1, "b": 6, "c": 2, "d": 3, "e": 5, "f": 4]
        let notes = MutantPhaseSummary.RestoreNotes(differingPasteboards: ["text"], differingCalendars: ["week starts Monday"])
        let summary = MutantPhaseSummary.confirmation(t, mode: .restore, recheckSurvivors: false, restore: notes, shareHintAllowed: true,
                                                      mutantPhaseSeconds: 100, sharedProcess: .notUsed)
        #expect(summary.statistics.restoredStates == 9)
        #expect(summary.statistics.restoreFallbacks == 21)
        #expect(summary.lines == ["--confirm-kills restore: 9 runs without mutants replaced by putting the snapshot back; 21 run as with auto because it could not be done"])
        #expect(summary.warnings == [RunWarning(kind: "restoreFellBack", message: "--confirm-kills restore: 21 times the snapshot could not stand for a run without mutants, and the tests were run instead: 6× b; 5× e; 4× f; 3× d; 2× c. The pasteboard when it still differed after it was read again: text. The Calendar when it differed: week starts Monday")])

        // Every run without mutants replaced: no warning
        t.restoreFallbacks = [:]
        let clean = MutantPhaseSummary.confirmation(t, mode: .restore, recheckSurvivors: false, restore: .init(), shareHintAllowed: true,
                                                    mutantPhaseSeconds: 100, sharedProcess: .notUsed)
        #expect(clean.statistics.restoreFallbacks == 0)
        #expect(clean.lines == ["--confirm-kills restore: 9 runs without mutants replaced by putting the snapshot back; 0 run as with auto because it could not be done"])
        #expect(clean.warnings.isEmpty)
    }

    /// With one process per mutant, the runs without mutants that take a large share of the phase get a hint, after
    /// at least five of them and unless `--shared-process auto` weighed them already.
    @Test func manyRunsWithoutMutantsGetTheHintAboutSharedProcesses() {
        var t = MutantPhaseTally()
        t.controlRuns = 5
        t.controlSeconds = 40
        func lines(_ t: MutantPhaseTally, allowed: Bool = true, shared: RunSession.SharedProcessUse = .notUsed) -> [String] {
            MutantPhaseSummary.confirmation(t, mode: .auto, recheckSurvivors: false, restore: nil, shareHintAllowed: allowed,
                                            mutantPhaseSeconds: 100, sharedProcess: shared).lines
        }
        let hint = RunSession.controlShareHint(controlSeconds: 40, mutantPhaseSeconds: 100, sharedProcess: .notUsed)
        #expect(hint != nil)
        #expect(lines(t) == ["confirmation of detections (--confirm-kills auto): 5 runs without mutants between mutants (40s), 0 mutants run a second time (0 passed then), 0 detections seen in parallel run again alone", hint!])
        #expect(lines(t, allowed: false).count == 1)
        #expect(lines(t, shared: .used).count == 1)
        var fewer = t
        fewer.controlRuns = 4
        #expect(lines(fewer).count == 1)
        // A repeated run or a serial confirmation alone is enough for the line
        var repeated = MutantPhaseTally()
        repeated.confirmationRuns = 1
        #expect(lines(repeated).count == 1)
        var serial = MutantPhaseTally()
        serial.serialConfirmations = 1
        #expect(lines(serial).count == 1)
    }

    /// The hint names `--shared-process` only where it can be used: not off macOS, which has no `xctest` agent, and not
    /// after `--shared-process` was given and could not be used. The share of the phase is said in every case.
    @Test func theHintNamesSharedProcessesOnlyWhereTheyCanBeUsed() {
        let share = "the runs without mutants took 39% of the mutant phase: with one process per mutant, every run that does not pass is followed by one, so that state it left on the destination is not taken for a detection of the next mutant."
        func hint(_ use: RunSession.SharedProcessUse) -> String? {
            RunSession.controlShareHint(controlSeconds: 39, mutantPhaseSeconds: 100, sharedProcess: use)
        }
        #expect(hint(.notUsed) == share + " With --shared-process these runs are made inside the test process (docs/speed.md).")
        #expect(hint(.notOnThisPlatform) == share + " Shared processes, which make these runs inside the test process, are not available off macOS: they need Xcode's xctest agent.")
        #expect(hint(.unavailable) == share + " Shared processes, which make these runs inside the test process, could not be used in this run (the warning sharedProcessUnavailable says why).")
        #expect(hint(.used) == nil)
        for use in [RunSession.SharedProcessUse.notUsed, .notOnThisPlatform, .unavailable] {
            #expect(RunSession.controlShareHint(controlSeconds: 29, mutantPhaseSeconds: 100, sharedProcess: use) == nil)
            #expect(RunSession.controlShareHint(controlSeconds: 30, mutantPhaseSeconds: 100, sharedProcess: use) != nil)
            #expect(RunSession.controlShareHint(controlSeconds: 1, mutantPhaseSeconds: 0, sharedProcess: use) == nil)
        }
        // How a run arrives at each: a setup of the driver wins; off macOS nothing else is asked; on macOS the mode on
        #expect(RunSession.SharedProcessUse.of(requested: false, set: true, onMacOS: true) == .used)
        #expect(RunSession.SharedProcessUse.of(requested: true, set: true, onMacOS: false) == .used)
        #expect(RunSession.SharedProcessUse.of(requested: false, set: false, onMacOS: false) == .notOnThisPlatform)
        #expect(RunSession.SharedProcessUse.of(requested: true, set: false, onMacOS: false) == .notOnThisPlatform)
        #expect(RunSession.SharedProcessUse.of(requested: false, set: false, onMacOS: true) == .notUsed)
        #expect(RunSession.SharedProcessUse.of(requested: true, set: false, onMacOS: true) == .unavailable)
        #if os(macOS)
        #expect(RunSession.SharedProcessUse.onMacOS)
        #else
        #expect(!RunSession.SharedProcessUse.onMacOS)
        #endif
    }

    // MARK: - Where the time went

    @Test func noBreakdownWithoutAMeasuredPhaseOrARunMutant() {
        var t = MutantPhaseTally()
        #expect(MutantPhaseSummary.breakdown(t, phaseSeconds: 10, finalBaselineSeconds: 0) == nil)
        t.executedCount = 1
        #expect(MutantPhaseSummary.breakdown(t, phaseSeconds: nil, finalBaselineSeconds: 0) == nil)
        #expect(MutantPhaseSummary.breakdown(t, phaseSeconds: 10, finalBaselineSeconds: 0) != nil)
    }

    @Test func theBreakdownOfOneWorkerTakesThePartsAsMeasured() throws {
        var t = MutantPhaseTally()
        t.executedCount = 4
        t.breakdown.startupRunSeconds = 10
        t.breakdown.startupRunProcesses = 2
        t.breakdown.wholeSelectionSeconds = 20
        t.breakdown.wholeSelectionMutants = 3
        t.breakdown.wholeSelectionReasons = ["notNarrowed": 3]
        t.breakdown.wholeSelectionStopped = 1
        t.breakdown.ownTestsSeconds = 15
        t.breakdown.ownTestsMutants = 5
        t.breakdown.recheckSeconds = 5
        t.breakdown.recheckMutants = 1
        t.breakdown.lostProcesses = 1
        t.controlSeconds = 8
        let b = try #require(MutantPhaseSummary.breakdown(t, phaseSeconds: 100, finalBaselineSeconds: 6))
        #expect([b.startupRunSeconds, b.wholeSelectionSeconds, b.ownTestsSeconds, b.recheckSeconds, b.controlSeconds] == [10, 20, 15, 5, 8])
        #expect([b.startupRunProcesses, b.wholeSelectionMutants, b.wholeSelectionStopped, b.ownTestsMutants, b.recheckMutants, b.lostProcesses] as [Int] == [2, 3, 1, 5, 1, 1])
        #expect(b.wholeSelectionReasons == ["notNarrowed": 3])
        #expect(b.finalBaselineSeconds == 6)
        #expect(b.totalSeconds == 106)
        #expect(b.otherSeconds == 42)
        #expect(b.workers == nil)
        #expect(b.firstRuns == nil && b.firstRunDetected == nil)
        #expect(b.unitLaunchesSkipped == nil && b.unitFallbacks == nil && b.firstFailureSkipped == nil)
    }

    @Test func theBreakdownKeepsTheCountsOfFirstRunsAndUnitsWhenThereAreAny() throws {
        var t = MutantPhaseTally()
        t.executedCount = 2
        t.firstRunCount = 3
        t.firstRunDetected = 2
        t.unitLaunchesSkipped = 1
        t.unitFallbacks = ["noResult": 2]
        t.firstFailureSkipped = ["parallel": 1]
        let b = try #require(MutantPhaseSummary.breakdown(t, phaseSeconds: 10, finalBaselineSeconds: 0))
        #expect(b.firstRuns == 3 && b.firstRunDetected == 2)
        #expect(b.unitLaunchesSkipped == 1)
        #expect(b.unitFallbacks == ["noResult": 2])
        #expect(b.firstFailureSkipped == ["parallel": 1])
    }

    /// Several workers: the parts of the time they ran side by side become shares of it.
    @Test func theBreakdownOfSeveralWorkersSharesTheTimeTheyRanSideBySide() throws {
        var t = MutantPhaseTally()
        t.executedCount = 4
        t.workerCount = 2
        t.breakdown.ownTestsSeconds = 80
        t.controlSeconds = 20
        var side = PhaseLedger.Breakdown()
        side.ownTestsSeconds = 80
        t.parallelSpan = (breakdown: side, controlSeconds: 20, seconds: 60, workerSeconds: 120)
        let b = try #require(MutantPhaseSummary.breakdown(t, phaseSeconds: 60, finalBaselineSeconds: 0))
        #expect(b.workers == 2)
        #expect(b.ownTestsSeconds == 40)
        #expect(b.controlSeconds == 10)
        #expect(b.otherSeconds == 10)
    }
}
