import Foundation
@testable import MutatorCore
@testable import MutatorRunner
import Testing

/// The next step at the end of a run (#483): synthetic reports with fixed times, the exact evidence and step of each
/// rule, and silence where the report gives nothing to act on.
@Suite struct NextStepTests {
    static func mutant(_ id: Int) -> Mutant {
        Mutant(id: id, key: "App/Cart.swift::Cart.total()::boundary::\(id)", operator: .boundary, file: "App/Cart.swift", enclosingDecl: "Cart.total()",
               region: ByteRange(start: 10, end: 15), point: ByteRange(start: 12, end: 13),
               start: SourcePosition(line: 3, column: 14), end: SourcePosition(line: 3, column: 15),
               original: ">", replacement: ">=", originalExpression: "a > b", mutatedExpression: "a >= b",
               regionLines: LineSpan(start: 3, end: 3), scope: MutantScope(id: "Cart.total()", lines: LineSpan(start: 2, end: 5)))
    }

    /// A complete run of `total` seconds: the copy, the build, a 10 s baseline, the mutant phase of `phase` seconds and
    /// a 10 s final baseline. `executed` mutants ran (half Killed, half Survived), one more was NotReached. The parts of
    /// the breakdown are as given; the rest of the phase is `otherSeconds`.
    static func report(total: Double = 240, copy: Double = 2, build: Double = 20, buildCount: Int = 1, phase: Double = 200,
                       executed: Int = 40, mode: String = "all", whole: Double = 0, wholeMutants: Int = 0, reasons: [String: Int] = [:],
                       own: Double = 0, recheck: Double = 0, recheckMutants: Int = 0, workers: Int? = nil) -> RunReport {
        var durations = RunDurations()
        durations.copySeconds = copy
        durations.buildSeconds = build
        durations.buildCount = buildCount
        durations.baselineSeconds = 10
        durations.finalBaselineSeconds = 10
        durations.mutantPhaseSeconds = executed > 0 ? phase : nil
        durations.executedMutants = executed
        durations.totalSeconds = total
        durations.workers = workers
        if executed > 0 {
            let parts = whole + own + recheck
            durations.breakdown = RunDurations.Breakdown(
                startupRunSeconds: 0, startupRunProcesses: 0, wholeSelectionSeconds: whole, wholeSelectionMutants: wholeMutants,
                wholeSelectionReasons: reasons, ownTestsSeconds: own, ownTestsMutants: own > 0 ? executed : 0, recheckSeconds: recheck,
                recheckMutants: recheckMutants, controlSeconds: 0, finalBaselineSeconds: 10, lostProcesses: 0,
                otherSeconds: max(phase - parts, 0), totalSeconds: phase + 10, workers: workers)
        }
        var results = (0..<executed).map { id in
            MutantResult(mutant: mutant(id), status: id % 2 == 0 ? .killed : .survived, killedBy: id % 2 == 0 ? ["T/t()"] : [],
                         durationSeconds: 1, attempts: 1, detail: nil)
        }
        results.append(MutantResult(mutant: mutant(executed), status: .notReached, killedBy: [], durationSeconds: 0, attempts: 0, detail: nil))
        var report = RunReport(scope: "diff", root: "/repo", files: ["App/Cart.swift"], skippedFiles: [:],
                               baseline: RunReport.Baseline(durationSeconds: 10, testCount: 120, reachedCount: executed, timeoutSeconds: 60),
                               durations: durations, results: results, ignored: [], warnings: [])
        report.testSelection = RunReport.TestSelection(mode: mode, fallback: false, onlyTesting: mode == "manual" ? ["AppTests"] : [], matches: [])
        return report
    }

    static let macOS = NextStep.Requested(runner: "xcodebuild", onLinux: false, selectionGiven: false, profile: nil)

    static func shared(_ report: inout RunReport, processes: Int = 1) {
        report.durations.sharedProcess = RunDurations.SharedProcessStatistics(processes: processes, seconds: 100, killed: 10, passed: 10, alone: 2, trustedSurvivors: false)
    }

    /// Every rule that can propose an option proposes `--select-tests reach`, and only over a selection that was not chosen.
    static func checkOption(_ step: NextStep?, _ report: RunReport) {
        guard let option = step?.option else { return }
        #expect(option == "--select-tests reach")
        #expect(["all", "manual"].contains(report.testSelection?.mode ?? ""))
    }

    // MARK: The cases of the issue

    @Test func aBuildThatTakesMostOfTheRunPointsToTheWorkDirectory() {
        let report = Self.report(total: 300, copy: 10, build: 190, phase: 80, whole: 70, wholeMutants: 40, reasons: ["selection": 40])
        let step = NextStep.decide(report, Self.macOS)
        #expect(step == NextStep(rule: .build, evidence: "The copy and the build took 3m20s of the run's 5m00s.",
                                 step: "The work directory keeps the build between runs: keep it (on a CI runner, cache it), and the next run of this repository builds only what changed.",
                                 link: "docs/speed.md#7-reuse-the-work-directory"))
        // Rebuilds after mutants that did not compile are counted and said
        let rebuilt = Self.report(total: 300, copy: 10, build: 190, buildCount: 3, phase: 80)
        #expect(NextStep.decide(rebuilt, Self.macOS)?.evidence == "The copy and the builds took 3m20s of the run's 5m00s.")
        #expect(NextStep.decide(rebuilt, Self.macOS)?.step.hasPrefix("2 of the 3 builds were rebuilds after mutants that did not compile were left out (the CompileError results). ") == true)
    }

    @Test func noNarrowingRequestedProposesReachOnTheSameCommand() {
        var report = Self.report(total: 240, whole: 180, wholeMutants: 40, reasons: ["selection": 40])
        Self.shared(&report)
        let step = NextStep.decide(report, Self.macOS)
        #expect(step == NextStep(rule: .selection,
                                 evidence: "Mutants run alone against all selected tests took 3m00s of the run's 4m00s (40 mutants). No test selection was requested.",
                                 step: "Try `--select-tests reach` on this same command, and keep it only when its report has the same mutant keys with the same verdicts as this one and took less time.",
                                 option: "--select-tests reach", link: "docs/speed.md#3-run-only-the-tests-that-matter"))
        // One process per mutant: reach may narrow nothing there, and the step says so
        let alone = NextStep.decide(Self.report(total: 240, whole: 180, wholeMutants: 40, reasons: ["selection": 40]), Self.macOS)
        #expect(alone?.step.hasSuffix("took less time. Without shared processes a mutant that only one test reaches is not narrowed, so the run may not be shorter.") == true)
        #expect(alone?.option == "--select-tests reach")
        // --only-testing alone narrows nothing per mutant either
        #expect(NextStep.decide(Self.report(total: 240, mode: "manual", whole: 180, wholeMutants: 40, reasons: ["selection": 40]), Self.macOS)?.option == "--select-tests reach")
    }

    @Test func effectiveReachGivesNoStep() {
        // Narrowed mutants in shared processes: the rest of the phase, which no rule reads
        var report = Self.report(total: 400, phase: 360, mode: "reach", whole: 20, wholeMutants: 2, reasons: ["launch": 2], own: 10, recheck: 40, recheckMutants: 8)
        Self.shared(&report)
        #expect(NextStep.decide(report, Self.macOS) == nil)
    }

    @Test func mutantsThatEverySuiteReachesAreExplained() {
        let report = Self.report(total: 240, mode: "reach", whole: 150, wholeMutants: 12, reasons: ["allSuites": 9, "launch": 3])
        let step = NextStep.decide(report, Self.macOS)
        #expect(step?.rule == "allSuites")
        #expect(step?.evidence == "Mutants run alone against all selected tests took 2m30s of the run's 4m00s (12 mutants). 9 of them are reached by every suite of the selection.")
        #expect(step?.step == "Narrowing a mutant to the suites that reach it gives the whole selection when every suite reaches it, so no option of the run makes these shorter.")
        #expect(step?.option == nil)
    }

    @Test func startupCodeIsExplained() {
        var report = Self.report(total: 240, mode: "reach", whole: 150, wholeMutants: 5, reasons: ["launch": 5])
        Self.shared(&report)
        let step = NextStep.decide(report, Self.macOS)
        #expect(step?.rule == "launch")
        #expect(step?.evidence == "Mutants run alone against all selected tests took 2m30s of the run's 4m00s (5 mutants). All of them are evaluated before the tests start (code that runs when the test process starts).")
        #expect(step?.option == nil)
        #expect(step?.link == "docs/speed.md#code-that-runs-once-per-process")
        // The other reasons of the breakdown
        #expect(NextStep.decide(Self.report(total: 240, mode: "reach", whole: 150, wholeMutants: 5, reasons: ["uneven": 4, "launch": 1]), Self.macOS)?.rule == "uneven")
        #expect(NextStep.decide(Self.report(total: 240, mode: "reach", whole: 150, wholeMutants: 5, reasons: ["unnarrowed": 5]), Self.macOS)?.evidence
            == "Mutants run alone against all selected tests took 2m30s of the run's 4m00s (5 mutants). For all of them the tests that reach them were not known for certain.")
        // No reason recorded: nothing to explain
        #expect(NextStep.decide(Self.report(total: 240, mode: "reach", whole: 150, wholeMutants: 5), Self.macOS) == nil)
    }

    @Test func sharedProcessesThatAutoDeclinedAreExplained() {
        var report = Self.report(total: 240, phase: 200, mode: "reach", own: 120)
        report.durations.sharedProcessChoice = RunDurations.SharedProcessChoice(
            used: false, mutants: 3, launchSeconds: 5, startupRunSeconds: 20, secondRunSeconds: nil, units: 1,
            reason: "one process per mutant: with 3 mutants, two runs of all tests at the start cost more than the launches they save.")
        let step = NextStep.decide(report, Self.macOS)
        #expect(step == NextStep(rule: .sharedDeclined,
                                 evidence: "The mutant phase took 3m20s of the run's 4m00s, one process per mutant, as `--shared-process auto` chose for 3 mutants: one process per mutant: with 3 mutants, two runs of all tests at the start cost more than the launches they save.",
                                 step: "That choice is made again in every run from its number of mutants and the baseline's times; no other mode is suggested.",
                                 link: "docs/speed.md#letting-the-tool-decide---shared-process-auto"))
        // Chosen and used: nothing
        var used = report
        used.durations.sharedProcessChoice?.used = true
        Self.shared(&used)
        #expect(NextStep.decide(used, Self.macOS) == nil)
    }

    @Test func sharedProcessesThatCouldNotStartUseTheWarning() {
        var report = Self.report(total: 240, phase: 200, mode: "reach", own: 120)
        report.durations.sharedProcessChoice = RunDurations.SharedProcessChoice(used: true, mutants: 40, launchSeconds: 5, startupRunSeconds: 20,
                                                                                secondRunSeconds: nil, units: 1, reason: "shared processes")
        let message = "Shared processes (the default, --shared-process auto) were not used: the tests did not pass twice in one process. Every mutant was run in a process of its own."
        report.warnings = [RunWarning(kind: "sharedProcessUnavailable", message: message)]
        let step = NextStep.decide(report, Self.macOS)
        #expect(step == NextStep(rule: .sharedUnavailable,
                                 evidence: "The mutant phase took 3m20s of the run's 4m00s, one process per mutant: shared processes could not be used.",
                                 step: "The warning sharedProcessUnavailable says why: " + message,
                                 link: "docs/speed.md#tests-that-can-run-twice-in-one-process"))
    }

    @Test func expensiveRechecksAreExplainedWithoutWeakeningThem() {
        var report = Self.report(total: 300, phase: 260, mode: "reach", recheck: 200, recheckMutants: 6)
        Self.shared(&report)
        let step = NextStep.decide(report, Self.macOS)
        #expect(step?.rule == "recheck")
        #expect(step?.evidence == "Rechecks of survivors against all selected tests took 3m20s of the run's 5m00s (6 mutants).")
        #expect(step?.option == nil)
        #expect(step?.step.contains("--no-recheck-survivors") == false)
    }

    @Test func parallelWorkersUseTheElapsedShareAndSuggestNoMoreWorkers() {
        // With two workers the breakdown's parts are already shares of the elapsed time: they are used as they are
        let report = Self.report(total: 240, whole: 150, wholeMutants: 40, reasons: ["selection": 40], workers: 2)
        let step = NextStep.decide(report, Self.macOS)
        #expect(step?.evidence == "Mutants run alone against all selected tests took 2m30s of the run's 4m00s (2 workers side by side: their part is a share of the elapsed time) (40 mutants). No test selection was requested.")
        #expect(step?.option == "--select-tests reach")
        #expect(step?.step.contains("--workers") == false)
        // Below half of the elapsed time: nothing, whatever the time summed over the workers would be
        #expect(NextStep.decide(Self.report(total: 240, whole: 110, wholeMutants: 40, reasons: ["selection": 40], workers: 2), Self.macOS) == nil)
    }

    @Test func linuxWithSwiftPMSaysThatReachIsNotThere() {
        var report = Self.report(total: 240, whole: 180, wholeMutants: 40, reasons: ["selection": 40])
        report.testSelection?.reachUnavailable = true
        let linux = NextStep.Requested(runner: "swiftpm", onLinux: true, selectionGiven: false, profile: nil)
        let step = NextStep.decide(report, linux)
        #expect(step?.rule == "reachUnavailable")
        #expect(step?.option == nil)
        #expect(step?.step == "`--select-tests reach` is not available on Linux, so every mutant runs all selected tests there; no option of the run narrows them.")
    }

    // MARK: Chosen settings, unreliable and incomplete runs

    @Test func aSelectionThatWasChosenIsKept() {
        let report = Self.report(total: 240, whole: 180, wholeMutants: 40, reasons: ["selection": 40])
        // A profile that init wrote without selectTests (#482)
        let profile = NextStep.decide(report, NextStep.Requested(runner: "xcodebuild", onLinux: false, selectionGiven: false, profile: "pr"))
        #expect(profile?.rule == "selectionChosen")
        #expect(profile?.option == nil)
        #expect(profile?.evidence.hasSuffix("Every mutant ran all selected tests, as the profile pr chose.") == true)
        // --select-tests none on the command line, or selectTests in the config file
        let given = NextStep.decide(report, NextStep.Requested(runner: "xcodebuild", onLinux: false, selectionGiven: true, profile: nil))
        #expect(given?.rule == "selectionChosen")
        #expect(given?.option == nil)
        // Reach asked for but not attributable: not suggested again
        var unattributed = report
        unattributed.warnings = [RunWarning(kind: "reachSelectionUnavailable", message: "--select-tests reach: …")]
        #expect(NextStep.decide(unattributed, Self.macOS)?.rule == "reachUnavailable")
        #expect(NextStep.decide(unattributed, Self.macOS)?.option == nil)
        // The tests that --select-tests auto chose: no other mode over it
        #expect(NextStep.decide(Self.report(total: 240, mode: "auto", whole: 180, wholeMutants: 40, reasons: ["selection": 40]), Self.macOS) == nil)
    }

    @Test func incompleteAndUnsettledRunsComeFirst() {
        var cut = Self.report(total: 3600, copy: 10, build: 3000, phase: 500, whole: 400, wholeMutants: 40, reasons: ["selection": 40])
        cut.interrupted = true
        cut.timeLimitReached = true
        cut.pendingKeys = ["a", "b", "c"]
        let step = NextStep.decide(cut, Self.macOS)
        #expect(step == NextStep(rule: .incomplete, evidence: "The run was cut short by its time limit with 3 of 44 mutants not run.",
                                 step: "Its times are of part of the run, so no speed change is suggested from them. `--resume` on the same command continues it.",
                                 link: "docs/usage.md#interrupting-and-resuming"))
        // Cut short once the gate's result was known: nothing to continue or to speed up
        var decided = cut
        decided.timeLimitReached = nil
        decided.gateDecidedEarly = true
        #expect(NextStep.decide(decided, Self.macOS) == nil)
        // A mutant without a verdict: settled first, before any speed change
        var unsettled = Self.report(total: 240, whole: 180, wholeMutants: 40, reasons: ["selection": 40])
        unsettled.results[1].status = .runnerError
        let first = NextStep.decide(unsettled, Self.macOS)
        #expect(first?.rule == "unsettled")
        #expect(first?.evidence == "1 mutants could not be evaluated (RunnerError / NotActivated).")
        #expect(first?.option == nil)
    }

    @Test func shortRunsAndPartsBelowHalfGiveNoStep() {
        #expect(NextStep.decide(Self.report(total: 119, build: 20, phase: 80, whole: 70, wholeMutants: 40, reasons: ["selection": 40]), Self.macOS) == nil)
        #expect(NextStep.decide(Self.report(total: 240, whole: 119, wholeMutants: 40, reasons: ["selection": 40]), Self.macOS) == nil)
        #expect(NextStep.decide(Self.report(total: 240, whole: 120, wholeMutants: 40, reasons: ["selection": 40]), Self.macOS)?.rule == "selection")
    }

    @Test func reportsWhoseTimesAreNotOfOneWholeRunGiveNoStep() {
        let base = Self.report(total: 240, whole: 180, wholeMutants: 40, reasons: ["selection": 40])
        var merged = base
        merged.mergedShards = 2
        #expect(NextStep.decide(merged, Self.macOS) == nil)
        var shard = base
        shard.shard = RunReport.Shard(index: 1, count: 2, candidates: 80, candidatesDigest: "x")
        #expect(NextStep.decide(shard, Self.macOS) == nil)
        var resumed = base
        resumed.resumedCount = 10
        #expect(NextStep.decide(resumed, Self.macOS) == nil)
        // Nothing ran: no baseline (the run had no mutants), or no test in it
        var empty = Self.report(total: 240, executed: 0)
        empty.baseline = nil
        #expect(NextStep.decide(empty, Self.macOS) == nil)
        var noTests = base
        noTests.baseline?.testCount = 0
        #expect(NextStep.decide(noTests, Self.macOS) == nil)
        // A reused Killed is not an execution, and the rest still measures the run
        var reused = base
        reused.results[0].reused = true
        reused.durations.executedMutants = 39
        #expect(NextStep.decide(reused, Self.macOS)?.rule == "selection")
        // Every result reused: the breakdown's parts measure no mutant of this run
        var allReused = base
        for index in allReused.results.indices { allReused.results[index].reused = true }
        allReused.durations.executedMutants = 0
        #expect(NextStep.decide(allReused, Self.macOS) == nil)
    }

    @Test func noRuleProposesAnythingButReachOverAnUnchosenSelection() {
        let reports: [RunReport] = [
            Self.report(total: 300, copy: 10, build: 190, phase: 80),
            Self.report(total: 240, whole: 180, wholeMutants: 40, reasons: ["selection": 40]),
            Self.report(total: 240, mode: "reach", whole: 150, wholeMutants: 12, reasons: ["allSuites": 12]),
            Self.report(total: 300, phase: 260, mode: "reach", recheck: 200, recheckMutants: 6),
            Self.report(total: 240, phase: 200, mode: "reach", own: 120),
        ]
        for report in reports {
            for requested in [Self.macOS, NextStep.Requested(runner: "swiftpm", onLinux: true, selectionGiven: false, profile: nil),
                              NextStep.Requested(runner: "xcodebuild", onLinux: false, selectionGiven: true, profile: "pr")] {
                let step = NextStep.decide(report, requested)
                Self.checkOption(step, report)
                if requested.selectionGiven || requested.onLinux { #expect(step?.option == nil) }
                // One step at most, and never a whole command to run instead
                #expect(step.map { !$0.step.contains("xcmutate run") } ?? true)
            }
        }
    }

    @Test func theBoundariesOfTheRulesAndOfTheirWording() {
        // A run of exactly the minimum is long enough
        #expect(NextStep.decide(Self.report(total: 120, build: 20, phase: 80, whole: 70, wholeMutants: 40, reasons: ["selection": 40]), Self.macOS)?.rule == "selection")
        // One worker is not said
        var one = Self.report(total: 240, whole: 180, wholeMutants: 40, reasons: ["selection": 40], workers: 1)
        Self.shared(&one)
        #expect(NextStep.decide(one, Self.macOS)?.evidence == "Mutants run alone against all selected tests took 3m00s of the run's 4m00s (40 mutants). No test selection was requested.")
        // A report that says reach was not there, read on macOS
        var unavailable = Self.report(total: 240, whole: 180, wholeMutants: 40, reasons: ["selection": 40])
        unavailable.testSelection?.reachUnavailable = true
        #expect(NextStep.decide(unavailable, Self.macOS)?.rule == "reachUnavailable")
        // The comment above a profile is pointed to only when a profile chose
        let report = Self.report(total: 240, whole: 180, wholeMutants: 40, reasons: ["selection": 40])
        #expect(NextStep.decide(report, NextStep.Requested(runner: "xcodebuild", onLinux: false, selectionGiven: false, profile: "pr"))?.step
            == "No other selection is suggested over it; the comment that `init` wrote above the profile says why it was chosen.")
        #expect(NextStep.decide(report, NextStep.Requested(runner: "xcodebuild", onLinux: false, selectionGiven: true, profile: nil))?.step
            == "No other selection is suggested over it.")
        // The first line of what was not examined starts the evidence as a sentence
        var unsettled = report
        unsettled.checksNotRepeated = ["iPhone"]
        #expect(NextStep.decide(unsettled, Self.macOS)?.evidence.hasPrefix("The check for state left by earlier runs on iPhone") == true)
    }

    @Test func durationsAreWrittenInTheLargestUnitThatFits() {
        #expect(NextStep.duration(59.4) == "59s")
        #expect(NextStep.duration(60) == "1m00s")
        #expect(NextStep.duration(3599) == "59m59s")
        #expect(NextStep.duration(3600) == "1h00m")
        #expect(NextStep.duration(7384) == "2h03m")
    }

    @Test func theRequestIsReadFromTheConfiguration() {
        let xcode = XcodeOptions(container: [], scheme: "S", destination: "platform=macOS", testPlan: nil, extraBuildArguments: [],
                                 extraTestArguments: [], onlyTesting: [], skipTesting: [], buildSettings: [])
        var config = RunConfiguration(root: URL(fileURLWithPath: "/repo"), files: [], changedLines: nil, onlyKeys: [], xcode: xcode, prepareCommand: nil,
                                      workDirectory: URL(fileURLWithPath: "/repo/work"))
        // Nothing given
        #expect(NextStep.Requested(config: config) == NextStep.Requested(runner: "xcodebuild", onLinux: NextStep.Requested.runsOnLinux, selectionGiven: false, profile: nil))
        #if os(macOS)
        #expect(NextStep.Requested.runsOnLinux == false)
        #else
        #expect(NextStep.Requested.runsOnLinux == true)
        #endif
        // On the command line
        config.selectTestsGiven = true
        #expect(NextStep.Requested(config: config).selectionGiven)
        // In the config file, with a profile that sets something else
        config.selectTestsGiven = false
        config.settings = RunReport.Settings(file: "xcmutate.yml", profile: "pr", fromFile: ["scheme": .init(value: "S", source: "profile pr")], overriddenByCommandLine: [])
        #expect(NextStep.Requested(config: config) == NextStep.Requested(runner: "xcodebuild", onLinux: NextStep.Requested.runsOnLinux, selectionGiven: false, profile: "pr"))
        config.settings?.fromFile["selectTests"] = .init(value: "none", source: "config")
        #expect(NextStep.Requested(config: config).selectionGiven)
    }

    // MARK: Reports

    @Test func theTextReportAndTheJobSummaryShowTheSameStep() throws {
        var report = Self.report(total: 240, whole: 180, wholeMutants: 40, reasons: ["selection": 40])
        report.nextStep = NextStep.decide(report, Self.macOS)
        let step = try #require(report.nextStep)
        let text = TextReport.render(report)
        let markdown = MarkdownReport.render(report)
        #expect(text.contains("  next step: \(step.evidence) \(step.step) (docs/speed.md#3-run-only-the-tests-that-matter)"))
        #expect(markdown.contains("\n\n**Next step:** \(step.evidence) \(step.step) ([speed.md#3-run-only-the-tests-that-matter](https://github.com/RyoHirota68/xcmutate/blob/main/docs/speed.md#3-run-only-the-tests-that-matter))"))
        // The pull-request comment stays with the findings
        #expect(!CommentReport.render(report).contains(step.step))
        // Without a step, neither says anything about one
        report.nextStep = nil
        #expect(!TextReport.render(report).contains("next step:"))
        #expect(!MarkdownReport.render(report).contains("Next step"))
    }

    @Test func theJSONReportCarriesTheStepAndOldReportsReadWithoutIt() throws {
        var report = Self.report(total: 240, whole: 180, wholeMutants: 40, reasons: ["selection": 40])
        report.nextStep = NextStep.decide(report, Self.macOS)
        let data = try JSONEncoder().encode(JSONReport(report: report))
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let field = try #require(object["nextStep"] as? [String: Any])
        #expect(field["rule"] as? String == "selection")
        #expect(field["option"] as? String == "--select-tests reach")
        #expect(try JSONDecoder().decode(RunReport.self, from: data).nextStep == report.nextStep)
        // A report of an earlier version has no such field
        var old = object
        old["nextStep"] = nil
        let decoded = try JSONDecoder().decode(RunReport.self, from: JSONSerialization.data(withJSONObject: old))
        #expect(decoded.nextStep == nil)
        #expect(!TextReport.render(decoded).contains("next step:"))
    }

    @Test func everyLinkNamesAHeadingOfItsDocument() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let links = ["docs/speed.md#7-reuse-the-work-directory", "docs/speed.md#3-run-only-the-tests-that-matter", "docs/speed.md#where-the-time-of-your-run-went",
                     "docs/speed.md#code-that-runs-once-per-process", "docs/speed.md#what-the-recheck-of-survivors-costs",
                     "docs/speed.md#tests-that-can-run-twice-in-one-process", "docs/speed.md#letting-the-tool-decide---shared-process-auto",
                     "docs/usage.md#interrupting-and-resuming", "docs/results.md"]
        let source = try String(contentsOf: root.appendingPathComponent("Sources/MutatorRunner/NextStep.swift"), encoding: .utf8)
        let used = Set(source.components(separatedBy: "link: \"").dropFirst().map { String($0.prefix { $0 != "\"" }) })
        #expect(used == Set(links))
        for link in links {
            let parts = link.split(separator: "#", maxSplits: 1).map(String.init)
            let text = try String(contentsOf: root.appendingPathComponent(parts[0]), encoding: .utf8)
            guard parts.count == 2 else { continue }
            let anchors = text.split(separator: "\n").filter { $0.hasPrefix("#") }.map { line -> String in
                let title = line.drop { $0 == "#" }.trimmingCharacters(in: .whitespaces).lowercased()
                return String(title.compactMap { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" ? $0 : $0 == " " ? "-" : nil })
            }
            #expect(anchors.contains(parts[1]), "\(link)")
        }
    }
}
