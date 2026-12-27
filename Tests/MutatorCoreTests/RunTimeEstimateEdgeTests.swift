import Foundation
@testable import MutatorRunner
import Testing

/// The edges of the estimate of `plan` (#417): each condition of reading a report, comparing it with the planned run,
/// projecting it, advising and judging a time limit, at the value where it turns, and the exact text of `plan`.
struct RunTimeEstimateEdgeTests {
    typealias Measured = RunTimeEstimate.Measured

    static func measured(executed: Int = 10, results: Int = 20, phase: Double? = 200) -> Measured {
        Measured(baselineSeconds: 30, testCount: 12, mutantPhaseSeconds: phase, executedMutants: executed, results: results)
    }

    static func read(_ data: Data) throws -> Measured { try RunTimeEstimate.read(report: data) }

    /// The report of `RunTimeEstimateTests.report` with `durations` edited.
    static func report(executed: Int = 10, results: Int = 20, phase: Double? = 200, startup: Double? = nil, workers: Int? = 1,
                       durations: @escaping (inout [String: Any]) -> Void = { _ in }, edit: @escaping (inout [String: Any]) -> Void = { _ in }) -> Data {
        RunTimeEstimateTests.report(executed: executed, results: results, phase: phase, startup: startup, workers: workers) { object in
            var values = object["durations"] as! [String: Any]
            durations(&values)
            object["durations"] = values
            edit(&object)
        }
    }

    // MARK: Measured

    @Test func whatAMeasuredRunLeavesOutIsNotThere() {
        var measured = Self.measured(executed: 0, results: 0, phase: 10)
        #expect(!measured.launchDirectlyRequested && !measured.launchDirectly && !measured.interrupted)
        // No executed mutant: no time per mutant, also with a phase; no fresh mutant: no share
        #expect(measured.perMutantSeconds == nil)
        #expect(measured.fresh == 0 && measured.executedShare == nil)
        // One build: the setup is what comes before the first mutant
        measured.setupSeconds = 100
        measured.buildSeconds = 90
        measured.buildCount = 1
        #expect(measured.setupFloorSeconds == 100)

        // Results taken over by both --reuse and --resume count once, at the larger of the two
        var both = Self.measured(executed: 14, results: 20, phase: 100)
        both.reused = 8
        both.resumed = 4
        #expect(both.fresh == 12)
    }

    // MARK: Reading a report

    /// A run that executed no mutant: whatever its phase and its runs at the start of shared processes, none of them
    /// is a time of mutants, and it ran on no worker.
    @Test func aRunWithoutExecutedMutantsMeasuredNoPhase() throws {
        let measured = try Self.read(Self.report(executed: 0, results: 5, phase: 1, startup: 10, workers: 2))
        #expect(measured.mutantPhaseSeconds == nil && measured.startupSeconds == 0 && measured.fixedStartupSeconds == 0)
        #expect(measured.workers == nil && measured.parts.isEmpty)
    }

    /// The runs at the start of the processes that every run starts: one per unit and worker.
    @Test func theProcessesThatEveryRunStartsArePerUnitAndWorker() throws {
        let measured = try Self.read(Self.report(startup: 20, workers: 2, durations: { durations in
            durations["sharedProcess"] = ["processes": 8, "units": 2]
            var breakdown = durations["breakdown"] as! [String: Any]
            breakdown["startupRunProcesses"] = 8
            durations["breakdown"] = breakdown
        }))
        #expect(measured.startupSeconds == 20 && measured.fixedStartupSeconds == 10)
    }

    /// When the report started no more processes than every run starts, their runs are taken as measured, not scaled
    /// by a ratio of 1 (0.1 × 3 / 3 is not 0.1 in floating point).
    @Test func noMoreProcessesThanEveryRunStartsKeepTheirTimeAsMeasured() throws {
        let measured = try Self.read(Self.report(startup: 0.1, workers: 3, durations: { durations in
            durations["sharedProcess"] = ["processes": 3, "units": 1]
            var breakdown = durations["breakdown"] as! [String: Any]
            breakdown["startupRunProcesses"] = 3
            durations["breakdown"] = breakdown
        }))
        #expect(measured.fixedStartupSeconds == 0.1)
    }

    /// Either an interruption or mutants left pending make a run cut short: its final baseline of 0 s is not a time.
    @Test func eitherSignOfARunCutShortLeavesTheFinalBaselineUnknown() throws {
        let interrupted = try Self.read(RunTimeEstimateTests.report(final: 0) { $0["interrupted"] = true })
        let pending = try Self.read(RunTimeEstimateTests.report(final: 0) { $0["pendingKeys"] = ["p"] })
        let complete = try Self.read(RunTimeEstimateTests.report(final: 0))
        #expect(interrupted.finalBaselineSeconds == nil && pending.finalBaselineSeconds == nil && complete.finalBaselineSeconds == 0)
    }

    /// Shared processes count as used only when chosen, set up, and not reported unavailable.
    @Test(arguments: [(true, 0, [String](), false), (false, 1, [], false), (true, 1, ["sharedProcessUnavailable"], false), (true, 1, [], true)])
    func sharedProcessesCountAsUsedWhenTheyRan(used: Bool, processes: Int, warnings: [String], expected: Bool) throws {
        let data = Self.report(startup: 20, durations: { durations in
            durations["sharedProcessChoice"] = ["used": used, "mutants": 20]
            durations["sharedProcess"] = ["processes": processes, "units": 1]
        }, edit: { $0["warnings"] = warnings.map { ["kind": $0] } })
        #expect(try Self.read(data).sharedProcessUsed == expected)
    }

    @Test func launchingDirectlyIsAskedForByItsDurationsOrItsWarning() throws {
        let plain = try Self.read(Self.report())
        #expect(!plain.launchDirectlyRequested && !plain.launchDirectly)
        let unavailable = try Self.read(Self.report(edit: { $0["warnings"] = [["kind": "launchDirectlyUnavailable"]] }))
        #expect(unavailable.launchDirectlyRequested && !unavailable.launchDirectly)
    }

    @Test func aTotalTimeOfZeroGivesNoOtherTime() throws {
        #expect(try Self.read(Self.report(durations: { $0["totalSeconds"] = 0 })).otherFixedSeconds == nil)
    }

    /// The numbers at the edge of what is refused: a week is still a time, no result at all is still a report, and runs
    /// at the start of shared processes may exceed the phase by a second (rounding); not the other way round.
    @Test func theEdgesOfWhatIsRefused() throws {
        _ = try Self.read(Self.report(phase: RunTimeEstimate.maximumSeconds))
        _ = try Self.read(Self.report(executed: 0, results: 0, phase: nil))
        // A run without executed mutants is not compared with its phase
        _ = try Self.read(Self.report(executed: 0, results: 5, phase: 1, startup: 10))
        let rounded = Self.report(phase: 100, startup: 101, durations: { durations in
            var breakdown = durations["breakdown"] as! [String: Any]
            breakdown["otherSeconds"] = 0
            durations["breakdown"] = breakdown
        })
        #expect(try Self.read(rounded).startupSeconds == 101)

        let negative = RunTimeEstimateTests.rejection { _ = try Self.read(Self.report(executed: -1)) }
        #expect(negative?.hasPrefix("its numbers disagree: -1 executed mutants") == true)
        // Five results taken over with --reuse leave 15 that could have been executed, not 17
        let reused = Self.report(executed: 17, edit: { object in
            object["results"] = (0..<20).map { ["status": "Killed", "mutant": ["key": "k\($0)"], "reused": $0 < 5] as [String: Any] }
        })
        #expect(RunTimeEstimateTests.rejection { _ = try Self.read(reused) }?.hasPrefix("its numbers disagree: 17 executed mutants") == true)
    }

    // MARK: What a report records of the command

    @Test func theProjectArgumentsAreReadInEveryForm() {
        let object: [String: Any] = ["reproduction": [
            "projectArguments": ["--keep-warnings-as-errors", "--scheme", "App", "--test-plan=Fast", "--workspace", "W.xcworkspace", "--project", "A.xcodeproj", "--build-arg"],
            "directory": "",
        ]]
        let (container, runner, values) = RunTimeEstimate.recorded(object)
        #expect(container == .init(kind: "workspace", path: "W.xcworkspace") && runner == "xcodebuild")
        #expect(values == ["--scheme": ["App"], "--test-plan": ["Fast"], "--only-test-configuration": [], "--build-arg": [], "--test-arg": []])

        // An option on the command line is recorded although the config file has it as well
        let both: [String: Any] = ["reproduction": ["projectArguments": ["--scheme", "App"], "directory": ""],
                                   "settings": ["fromFile": ["scheme": ["value": "Other", "source": "run"]]]]
        #expect(RunTimeEstimate.recorded(both).2["--scheme"] == ["App"])
    }

    @Test func aRelativePathSkipsItsCurrentDirectories() {
        #expect(RunTimeEstimate.relative("./a/../b", in: "x") == "x/b")
    }

    // MARK: Comparing with the planned run

    static func compare(_ measured: Measured, _ planned: RunTimeEstimate.Planned, commit: Bool? = true) throws -> (unchecked: [String], assumptions: [String]) {
        try RunTimeEstimate.compatibility(of: measured, with: planned, commitInRepository: commit)
    }

    static let lastAssumption = "the machine, the tests' durations, --confirm-kills and the recheck of survivors are taken to be as in the report's run (it does not record all of them)"

    @Test func anotherCheckoutIsUsedOnlyWhenItsCommitAndProjectAreKnown() throws {
        var other = try Self.read(Self.report())
        other.root = "/elsewhere/Shop"
        #expect(try Self.compare(other, RunTimeEstimateTests.planned()).assumptions.first
            == "the report was made in another checkout (/elsewhere/Shop) whose commit is in this repository, with the same package")
        #expect(RunTimeEstimateTests.rejection { _ = try Self.compare(other, RunTimeEstimateTests.planned(), commit: false) }
            == "it was made in another directory (/elsewhere/Shop), and nothing in it shows that it tested this project (its commit is not in this repository)")
        other.container = nil
        #expect(RunTimeEstimateTests.rejection { _ = try Self.compare(other, RunTimeEstimateTests.planned()) }
            == "it was made in another directory (/elsewhere/Shop), and nothing in it shows that it tested this project (it does not record its workspace, project or package)")
    }

    @Test func whatCouldNotBeComparedIsListed() throws {
        let measured = try Self.read(Self.report())
        let same = try Self.compare(measured, RunTimeEstimateTests.planned())
        #expect(same.unchecked.isEmpty && same.assumptions == [Self.lastAssumption])

        var unrecorded = measured
        unrecorded.root = nil
        unrecorded.container = nil
        #expect(try Self.compare(unrecorded, RunTimeEstimateTests.planned()).unchecked
            == ["the project (the report has no `root`)", "the workspace, project or package (the report does not record it)"])

        for platform in [nil, "platform unknown"] {
            #expect(try Self.compare(measured, RunTimeEstimateTests.planned(platform: platform)).unchecked == ["the destination (the planned run's is not known yet)"])
        }

        var noted = measured
        noted.projectValues = ["--scheme": ["App"], "--test-plan": []]
        #expect(try Self.compare(noted, RunTimeEstimateTests.planned()).unchecked == ["--scheme (the planned run's is not known yet)"])

        var unsaid = measured
        unsaid.sharedProcessUsed = nil
        #expect(try Self.compare(unsaid, RunTimeEstimateTests.planned()).unchecked == ["whether the mutants ran in shared processes (the report does not say)"])
        unsaid.executedMutants = 0
        #expect(try Self.compare(unsaid, RunTimeEstimateTests.planned()).unchecked.isEmpty)
    }

    @Test func everyProjectOptionIsCompared() throws {
        let measured = try Self.read(Self.report())
        // The scheme is not known yet; the test plan still differs
        var planned = RunTimeEstimateTests.planned()
        planned.projectValues = ["--test-plan": ["Fast"]]
        #expect(RunTimeEstimateTests.rejection { _ = try Self.compare(measured, planned) } == "it ran with --test-plan (none), and the planned run with Fast")
        // A scheme that plan found matches a report without one, not a report with another
        var other = measured
        other.projectValues["--scheme"] = ["Other"]
        var discovered = RunTimeEstimateTests.planned()
        discovered.projectValues = ["--scheme": ["App"]]
        discovered.discovered = ["--scheme"]
        #expect(RunTimeEstimateTests.rejection { _ = try Self.compare(other, discovered) } == "it ran with --scheme Other, and the planned run with App")
    }

    @Test func howTheTestsAreChosenAndRun() throws {
        let measured = try Self.read(Self.report())
        var manual = measured
        manual.selectionMode = "manual"
        manual.warningKinds = ["reachSelectionUnavailable"]
        #expect(try Self.compare(manual, RunTimeEstimateTests.planned(mode: "reach")).assumptions.first?.hasPrefix("the report's run could not narrow by reach") == true)

        var skipped = measured
        skipped.skipTesting = ["UITests"]
        #expect(RunTimeEstimateTests.rejection { _ = try Self.compare(skipped, RunTimeEstimateTests.planned()) }
            == "it left out other tests: --skip-testing UITests, and the planned run (none)")

        // Shared processes planned: a report without executed mutants, or one that used them, is no contradiction
        var none = measured
        none.executedMutants = 0
        _ = try Self.compare(none, RunTimeEstimateTests.planned(sharing: "on"))
        var used = measured
        used.sharedProcessUsed = true
        _ = try Self.compare(used, RunTimeEstimateTests.planned(sharing: "on"))

        for (wasUsed, word) in [(true, "used"), (false, "did not use")] {
            var auto = measured
            auto.sharedProcessUsed = wasUsed
            #expect(try Self.compare(auto, RunTimeEstimateTests.planned(sharing: "auto")).assumptions.first
                == "--shared-process auto decides after the baseline; the report's run \(word) shared processes, and this run is taken to choose the same")
        }

        // --launch-directly matters only for a report whose mutants ran
        var direct = none
        direct.launchDirectlyRequested = true
        _ = try Self.compare(direct, RunTimeEstimateTests.planned())
    }

    // MARK: --shared-process auto

    @Test func autoChoosesOtherwiseOnlyFarFromTheReportsCount() {
        let planned = RunTimeEstimateTests.planned(selected: 40, sharing: "auto")
        var none = Self.measured(executed: 0)
        none.sharedProcessUsed = false
        #expect(!RunTimeEstimate.autoMayChooseOtherwise(none, planned))
        var zero = Self.measured()
        zero.choiceMutants = 0
        #expect(!RunTimeEstimate.autoMayChooseOtherwise(zero, planned))
        // 40 selected at the report's share of 10 / 20: 20 expected, exactly half of 40
        var half = Self.measured()
        half.choiceMutants = 40
        #expect(!RunTimeEstimate.autoMayChooseOtherwise(half, planned))
    }

    // MARK: The estimate from a report

    static func fromReport(_ data: Data, _ planned: RunTimeEstimate.Planned = RunTimeEstimateTests.planned()) throws -> RunTimeEstimate.Estimate {
        RunTimeEstimate.estimate(planned: planned, measured: try Self.read(data), report: "last.json", rejected: nil)
    }

    @Test func theAssumptionsAndUnknownsOfAPlainReport() throws {
        let estimate = try Self.fromReport(Self.report())
        #expect(estimate.assumptions == [
            "20.0 s per executed mutant (wall-clock time of the report's mutant phase, without the runs at the start of the shared processes that every run starts, divided by its 10 executed mutants)",
            "the low end executes 50% of the selected mutants, as the report's run executed 10 of its 20 fresh mutants (the others were NotReached or did not compile); the high end executes all of them",
        ])
        #expect(estimate.unknowns == ["mutants that do not compile, the tests' reach, and results that --reuse or --resume would keep in the planned run: counted after the build"])

        // Every fresh mutant executed: no low end of its own
        #expect(try !Self.fromReport(Self.report(executed: 20)).assumptions.contains { $0.hasPrefix("the low end") })
        #expect(try Self.fromReport(Self.report(executed: 3)).assumptions.contains { $0.hasPrefix("the report's run executed only 3 mutants") })
        // A second of other time counts
        let other = try Self.fromReport(RunTimeEstimateTests.report(other: 1))
        #expect(other.components.first { $0.name == "other" }?.seconds == 1)
        #expect(other.assumptions.contains { $0.hasPrefix("other: what the report's run spent outside") })
        // Either sign of a run cut short is said
        #expect(try Self.fromReport(Self.report(edit: { $0["interrupted"] = true })).assumptions.contains("the report's run was cut short with 0 mutants not run: the times are of the mutants that ran"))
        #expect(try Self.fromReport(Self.report(edit: { $0["pendingKeys"] = ["p"] })).assumptions.contains("the report's run was cut short with 1 mutant not run: the times are of the mutants that ran"))
        // The runs at the start of the only shared process are all fixed: none started again
        #expect(try !Self.fromReport(Self.report(startup: 20)).assumptions.contains { $0.contains("started again") })
    }

    @Test func runsAtTheStartOfSharedProcessesCountOnlyWithExecutedMutants() {
        let planned = RunTimeEstimateTests.planned()
        var notRun = Self.measured(executed: 0, phase: nil)
        notRun.fixedStartupSeconds = 5
        #expect(!RunTimeEstimate.fromReport(notRun, planned: planned).components.contains { $0.name == "startupRuns" })
        var restartedOnly = Self.measured()
        restartedOnly.startupSeconds = 5
        #expect(!RunTimeEstimate.fromReport(restartedOnly, planned: planned).assumptions.contains { $0.contains("started again") })
    }

    // MARK: The guide

    @Test func theGuidesRangesAndTheirPrerequisites() {
        var swiftpm = RunTimeEstimateTests.planned(platform: nil, container: nil)
        swiftpm.runner = "swiftpm"
        #expect(RunTimeEstimate.guideRange(swiftpm).map { [$0.low, $0.high] } == [2, 4])
        let package = RunTimeEstimateTests.planned(runner: "xcodebuild")
        #expect(RunTimeEstimate.guideRange(package).map { [$0.low, $0.high] } == [2, 4])
        let workspace = RunTimeEstimateTests.planned(runner: "xcodebuild", platform: "platform iOS simulator", container: .init(kind: "workspace", path: "App.xcworkspace"))
        #expect(RunTimeEstimate.guideRange(workspace).map { [$0.low, $0.high] } == [5, 11])
        // A project on macOS under xcodebuild is neither a package nor hosted on a simulator
        let macOSProject = RunTimeEstimateTests.planned(runner: "xcodebuild", container: .init(kind: "project", path: "App.xcodeproj"))
        #expect(RunTimeEstimate.guideRange(macOSProject) == nil)
        let none = RunTimeEstimate.fromGuide(RunTimeEstimateTests.planned(runner: "xcodebuild", platform: nil))
        #expect(none.source == "none" && none.afterBuild)
    }

    // MARK: Advice

    static func dominant(_ measured: Measured, _ planned: RunTimeEstimate.Planned = RunTimeEstimateTests.planned(), mutants: Double?, final: Double? = nil)
        -> (part: String?, options: [String]) {
        let (dominant, suggestions) = RunTimeEstimate.advice(measured, planned: planned, mutantSeconds: mutants, finalBaseline: final ?? measured.baselineSeconds)
        return (dominant?.part, suggestions.map(\.option))
    }

    @Test func theLargestPartIsFoundAmongEveryPart() {
        var startup = Self.measured()
        startup.baselineSeconds = 10
        startup.startupSeconds = 100
        startup.fixedStartupSeconds = 100
        #expect(Self.dominant(startup, mutants: 50) == ("runs at the start of shared processes", ["--shared-process auto"]))

        var restarted = Self.measured()
        restarted.baselineSeconds = 10
        restarted.startupSeconds = 300
        #expect(Self.dominant(restarted, mutants: 100).part == "shared processes started again after a crash or a hang")

        // A breakdown of 0 s: the mutants as one part
        var zero = Self.measured()
        zero.baselineSeconds = 10
        zero.parts = [.init(name: "mutants run alone against all tests", seconds: 0)]
        #expect(Self.dominant(zero, mutants: 100).part == "the mutants")

        // Of two equal parts, the first
        var tie = Self.measured()
        tie.baselineSeconds = 10
        tie.setupSeconds = 40
        #expect(Self.dominant(tie, RunTimeEstimateTests.planned(runner: "xcodebuild"), mutants: nil, final: 30)
            == ("the copy and the build", ["(none)", "--package-cache <SourcePackages>"]))
    }

    @Test func optionsForTheMutantsDependOnThePlannedRun() {
        let measured = Self.measured()
        let mutants = 1000.0
        #expect(Self.dominant(measured, RunTimeEstimateTests.planned(mode: "all"), mutants: mutants).options == ["--shared-process auto", "--select-tests reach"])
        #expect(Self.dominant(measured, RunTimeEstimateTests.planned(mode: "manual"), mutants: mutants).options == ["--shared-process auto", "--select-tests reach"])
        #expect(Self.dominant(measured, RunTimeEstimateTests.planned(mode: "reach"), mutants: mutants).options == ["--shared-process auto"])
        #expect(Self.dominant(measured, RunTimeEstimateTests.planned(sharing: "auto"), mutants: mutants).options == ["--select-tests reach"])
        var direct = RunTimeEstimateTests.planned()
        direct.launchDirectly = true
        #expect(Self.dominant(measured, direct, mutants: mutants).options == ["--select-tests reach"])
        var linux = RunTimeEstimateTests.planned()
        linux.onLinux = true
        #expect(Self.dominant(measured, linux, mutants: mutants).options.isEmpty)
    }

    @Test func optionsForChecksBetweenMutantsAndForTheBaselines() {
        var controls = Self.measured()
        controls.sharedProcessUsed = true
        controls.parts = [.init(name: "runs without mutants between mutants", seconds: 100)]
        let simulator = RunTimeEstimateTests.planned(runner: "xcodebuild", platform: "platform iOS simulator", sharing: "on")
        #expect(Self.dominant(controls, simulator, mutants: 100) == ("runs without mutants between mutants", ["--confirm-kills restore"]))
        // Shared processes are suggested only on macOS, when neither the report's run nor the planned run uses them
        var unshared = controls
        unshared.sharedProcessUsed = false
        #expect(Self.dominant(unshared, RunTimeEstimateTests.planned(sharing: "off"), mutants: 100).options == ["--shared-process"])
        #expect(Self.dominant(unshared, RunTimeEstimateTests.planned(sharing: "on"), mutants: 100).options.isEmpty)
        var linux = RunTimeEstimateTests.planned(sharing: "off")
        linux.onLinux = true
        #expect(Self.dominant(unshared, linux, mutants: 100).options.isEmpty)

        var baselines = Self.measured()
        baselines.baselineSeconds = 100
        #expect(Self.dominant(baselines, mutants: 10) == ("the baselines", ["--stop-when-gate-decided", "--only-testing <target>"]))
        var decided = RunTimeEstimateTests.planned()
        decided.stopsWhenGateDecided = true
        #expect(Self.dominant(baselines, decided, mutants: 10).options == ["--only-testing <target>"])
        var ungated = RunTimeEstimateTests.planned()
        ungated.hasGate = false
        #expect(Self.dominant(baselines, ungated, mutants: 10).options == ["--only-testing <target>"])
    }

    // MARK: --time-limit

    @Test func theVerdictsAtTheirEdges() throws {
        // A sample runs in an order of its own
        let sampled = try Self.fromReport(Self.report(), RunTimeEstimateTests.planned(limit: "1h", maxMutantsGiven: true))
        #expect(sampled.budget?.fullRun.hasSuffix("with --max-mutants, the sample runs in an order that alternates between the files") == true)
        // The setup (90 s: a build of 80 s and a copy of 10 s) and the 30 s baseline take the whole limit
        let exhausted = try Self.fromReport(RunTimeEstimateTests.report(build: 80), RunTimeEstimateTests.planned(limit: "120s"))
        #expect(exhausted.budget?.verdict == "fixedCostsExceed")
        // A report without a build is over when its low end is, whatever the workers
        let unbuilt = try Self.fromReport(RunTimeEstimateTests.report(build: nil, buildCount: 0), RunTimeEstimateTests.planned(workers: 2, limit: "5m"))
        #expect(unbuilt.budget?.verdict == "over")
        // 960 s at most fit 16 minutes
        #expect(try Self.fromReport(Self.report(), RunTimeEstimateTests.planned(limit: "16m")).budget?.verdict == "fits")
    }

    @Test func theBoundedCommandAtItsEdges() throws {
        // Room for one mutant: 20 s after the fixed 160 s
        let one = try Self.fromReport(Self.report(), RunTimeEstimateTests.planned(limit: "180s")).budget
        #expect(one?.verdict == "over" && one?.bounded?.maxMutants == 1 && one?.bounded?.leftOut == 39)
        // No time per mutant: no bounded command, even when the limit is below the fixed costs
        let free = try Self.fromReport(Self.report(phase: 0), RunTimeEstimateTests.planned(limit: "150s")).budget
        #expect(free?.verdict == "over" && free?.bounded == nil)
        // Every mutant fits exactly: nothing to leave out
        let all = try Self.fromReport(Self.report(executed: 20), RunTimeEstimateTests.planned(limit: "560s")).budget
        #expect(all?.verdict == "over" && all?.bounded == nil)
    }

    // MARK: Text

    @Test func durationsAtTheirEdges() {
        #expect(RunTimeEstimate.duration(30) == "30 s")
        #expect(RunTimeEstimate.duration(90) == "2 min")
        #expect(RunTimeEstimate.duration(3590) == "1 h 00 min")
    }

    @Test func theTextOfAnEstimate() throws {
        #expect(RunTimeEstimate.lines(try Self.fromReport(Self.report())).first == "Estimate: 9 min to 16 min (from the report last.json; an estimate, not a promise)")
        let estimate = RunTimeEstimate.Estimate(
            source: "report", report: "last.json", rejected: nil, lowSeconds: 100, highSeconds: 100, afterBuild: false,
            components: [.init(name: "setup", seconds: 100, basis: "measured"), .init(name: "finalBaseline", seconds: 30, basis: "assumed"),
                         .init(name: "mutants", seconds: nil, basis: "guide"), .init(name: "other", seconds: nil, basis: "unknown")],
            mutants: .init(selected: 40), assumptions: [], unknowns: [], howToMeasure: "measure it",
            dominant: .init(part: "the baselines", seconds: 60, share: 0.5), suggestions: [.init(option: "--x", reason: "y")],
            budget: .init(limit: "1h", limitSeconds: 3600, fixedSeconds: nil, beforeMutantsSeconds: nil, verdict: "fits", fullRun: "full", bounded: nil))
        #expect(RunTimeEstimate.lines(estimate) == [
            "Estimate: about 2 min (from the report last.json; an estimate, not a promise)",
            "  setup: 2 min",
            "  finalBaseline: 30 s (assumed)",
            "  mutants: 40 selected mutants at the guide's range",
            "  other: unknown (unknown)",
            "  to know: measure it",
            "  largest part of the estimated run: the baselines, 60 s (50%)",
            "    --x: y",
            "Time limit 1h: the estimate is within it",
            "  full",
        ])
    }
}
