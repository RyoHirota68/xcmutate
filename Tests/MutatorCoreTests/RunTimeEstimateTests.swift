import Foundation
@testable import MutatorRunner
import Testing

/// The estimate of `plan` (#417): numbers read from an earlier JSON report, refused when they are missing, contradict
/// each other or come from a run that differs from the planned one, and projected onto the planned mutants without
/// silent zeroes or double counting. Fixed numbers: no clock, no build, no process.
struct RunTimeEstimateTests {
    /// A JSON report of a package run on macOS with SwiftPM, all tests: 100 s copy and build (1 build), a 30 s baseline
    /// of 12 tests, a 30 s final baseline, and a 200 s mutant phase in which 10 of 20 mutants were executed (the
    /// others NotReached). `other`: the time of the whole run beyond those parts.
    static func report(executed: Int = 10, results: Int = 20, phase: Double? = 200, build: Double? = 90, buildCount: Int = 1,
                       final: Double = 30, other: Double = 0, startup: Double? = nil, workers: Int? = 1, mode: String = "all",
                       runner: String? = "swiftpm", platform: String = "platform macOS", root: String = "/work/Shop",
                       edit: (inout [String: Any]) -> Void = { _ in }) -> Data {
        var durations: [String: Any] = ["copySeconds": 10, "buildCount": buildCount, "baselineSeconds": 30, "finalBaselineSeconds": final,
                                        "executedMutants": executed, "generationSeconds": 2,
                                        "totalSeconds": 2 + 10 + (build ?? 0) + 30 + (phase ?? 0) + final + other]
        if let build { durations["buildSeconds"] = build }
        if let phase { durations["mutantPhaseSeconds"] = phase }
        if let workers { durations["workers"] = workers }
        if let startup {
            durations["sharedProcessChoice"] = ["used": true, "mutants": results]
            durations["sharedProcess"] = ["processes": 1, "units": 1]
            durations["breakdown"] = ["startupRunSeconds": startup, "wholeSelectionSeconds": 0, "ownTestsSeconds": 0, "recheckSeconds": 0,
                                      "controlSeconds": 0, "otherSeconds": (phase ?? 0) - startup, "finalBaselineSeconds": final]
        }
        var object: [String: Any] = [
            "tool": ["name": "xcmutate", "version": "0.22.0"], "root": root, "commit": ["sha": "0123456789abcdef0123456789abcdef01234567"],
            "results": (0..<results).map { ["status": $0 < executed ? "Killed" : "NotReached", "mutant": ["key": "k\($0)"]] },
            "durations": durations, "baseline": ["durationSeconds": 30, "testCount": 12, "reachedCount": 10, "timeoutSeconds": 60],
            "testSelection": ["mode": mode, "onlyTesting": [String](), "fallback": false, "matches": [Any]()],
            "generator": ["operators all", platform],
            // As the run writes it: --runner only when it is not xcodebuild
            "reproduction": ["mutantArguments": [String](), "projectArguments": ["--package", "."] + (runner == "swiftpm" ? ["--runner", "swiftpm"] : []), "directory": ""],
        ]
        if runner == nil { object["reproduction"] = nil }
        edit(&object)
        return try! JSONSerialization.data(withJSONObject: object)
    }

    static func planned(selected: Int = 40, runner: String = "swiftpm", platform: String? = "platform macOS", mode: String = "all",
                        sharing: String = "off", workers: Int = 1, limit: String? = nil, maxMutantsGiven: Bool = false,
                        root: String = "/work/Shop", container: RunTimeEstimate.Measured.Container? = .init(kind: "package", path: "")) -> RunTimeEstimate.Planned {
        RunTimeEstimate.Planned(root: root, container: container, runner: runner, platform: platform, selectionMode: mode, onlyTesting: [],
                                sharedProcess: sharing, workers: workers, launchDirectly: false, selected: selected, maxMutantsGiven: maxMutantsGiven,
                                timeLimit: limit.flatMap { text in TimeLimit.parse(text).map { (text, $0) } }, hasGate: true,
                                stopsWhenGateDecided: false, onLinux: false)
    }

    static func estimate(_ data: Data, _ planned: RunTimeEstimate.Planned) throws -> RunTimeEstimate.Estimate {
        let measured = try RunTimeEstimate.read(report: data)
        let (unchecked, assumptions) = try RunTimeEstimate.compatibility(of: measured, with: planned, commitInRepository: true)
        // As plan puts them together
        var estimate = RunTimeEstimate.estimate(planned: planned, measured: measured, report: "last.json", rejected: nil)
        estimate.assumptions = assumptions + estimate.assumptions + unchecked.map { "not compared with the report: \($0)" }
        return estimate
    }

    static func rejection(_ body: () throws -> Void) -> String? {
        do {
            try body()
            return nil
        } catch let rejection as RunTimeEstimate.Rejection {
            return rejection.reason
        } catch {
            return "\(error)"
        }
    }

    /// A run from a cold start: the copy and the build, both baselines and the time per executed mutant are measured;
    /// the share of executed mutants (10 of 20) gives the low end, every selected mutant executed the high end.
    @Test func aColdStartIsSetUpBaselinesAndTheTimePerExecutedMutant() throws {
        let estimate = try Self.estimate(Self.report(), Self.planned())
        #expect(estimate.source == "report" && !estimate.afterBuild)
        // 20 s per executed mutant; fixed 100 + 30 + 30 = 160 s; 40 selected: 160 + 20 × 40 × 0.5 = 560, 160 + 800 = 960
        #expect(estimate.lowSeconds == 560 && estimate.highSeconds == 960)
        #expect(estimate.components.map(\.name) == ["setup", "baseline", "finalBaseline", "mutants"])
        #expect(estimate.components.allSatisfy { $0.basis == "measured" })
        #expect(estimate.components.last?.perMutantSeconds == 20)
        #expect(estimate.mutants.executedShare == 0.5 && estimate.mutants.expectedExecuted == 20 && estimate.mutants.reportFresh == 20)
        #expect(estimate.budget == nil && estimate.howToMeasure == nil)
    }

    /// The same estimate is what init's estimate computes for the same numbers: one formula for both.
    @Test func initAndPlanShareTheArithmetic() {
        #expect(RunTimeEstimate.seconds(fixed: 240, perMutant: 18, mutants: 50, executedShare: 0.5) == 690)
    }

    /// No mutant executed: no time per mutant, and no zero in its place; the range is a floor (the fixed costs).
    @Test func noExecutedMutantGivesAFloorAndAnUnknown() throws {
        let estimate = try Self.estimate(Self.report(executed: 0, results: 5, phase: nil), Self.planned())
        #expect(estimate.lowSeconds == 160 && estimate.highSeconds == nil)
        #expect(estimate.components.last?.basis == "unknown" && estimate.components.last?.seconds == nil)
        #expect(estimate.unknowns.contains { $0.hasPrefix("the time per mutant: the report's run executed no mutant") })
        #expect(RunTimeEstimate.lines(estimate).first?.hasPrefix("Estimate: at least 3 min (from the report last.json") == true)
    }

    /// A report that was cut short: its final baseline is not there and is assumed as long as the baseline (said);
    /// the mutants not run are not counted; a report without a build is labeled after the build, not given a 0 s build.
    @Test func aPartialReportIsUsedWithWhatItMeasuredAndSaysWhatItAssumes() throws {
        let data = Self.report(build: 0, buildCount: 0, final: 0) { object in
            object["interrupted"] = true
            object["pendingKeys"] = ["p1", "p2", "p3"]
        }
        let estimate = try Self.estimate(data, Self.planned())
        #expect(estimate.afterBuild)
        #expect(estimate.components.first { $0.name == "setup" }?.seconds == nil)
        #expect(estimate.components.first { $0.name == "finalBaseline" }?.basis == "assumed")
        // 30 + 30 (assumed) fixed, 20 s per executed mutant
        #expect(estimate.lowSeconds == 460 && estimate.highSeconds == 860)
        #expect(estimate.assumptions.contains { $0.hasPrefix("the final baseline is taken to be as long as the baseline") })
        #expect(estimate.assumptions.contains { $0.hasPrefix("the report's run was cut short with 3 mutants not run") })
        #expect(estimate.unknowns.contains { $0.hasPrefix("the copy and the build") })
        #expect(RunTimeEstimate.lines(estimate).first?.contains(" after the build (from the report") == true)
    }

    /// Reused and resumed results were not executed by the report's run: they are neither executions nor mutants that
    /// could have been, so the share is of the fresh mutants. With two workers the phase's wall-clock time counts once.
    @Test func reusedResumedAndParallelWorkAreNotCountedTwice() throws {
        let data = Self.report(executed: 10, results: 20, phase: 100, workers: 2) { object in
            var results = object["results"] as! [[String: Any]]
            for index in 10..<14 { results[index]["reused"] = true; results[index]["status"] = "Killed" }
            object["results"] = results
            object["resumedCount"] = 6
        }
        let measured = try RunTimeEstimate.read(report: data)
        #expect(measured.reused == 4 && measured.resumed == 6 && measured.fresh == 10)
        #expect(measured.executedShare == 1)
        // Wall-clock time: 100 s for 10 mutants that ran on two workers
        #expect(measured.perMutantSeconds == 10)
        let estimate = try Self.estimate(data, Self.planned(workers: 2))
        #expect(estimate.lowSeconds == estimate.highSeconds && estimate.highSeconds == 160 + 10 * 40)
        #expect(estimate.assumptions.contains { $0.hasPrefix("10 of the report's results were taken over") })
        // Another number of workers measures another wall-clock time
        #expect(Self.rejection { _ = try Self.estimate(data, Self.planned(workers: 1)) } == "its mutants ran on 2 destinations, and the planned run uses 1")
    }

    /// Settings that change the time per mutant or the fixed costs refuse the report, with the reason.
    @Test func incompatibleSettingsRefuseTheReport() {
        let cases: [(Data, RunTimeEstimate.Planned, String)] = [
            (Self.report(), Self.planned(runner: "xcodebuild"), "it ran with --runner swiftpm, and the planned run with xcodebuild"),
            (Self.report(platform: "platform iOS simulator"), Self.planned(), "it ran on iOS simulator, and the planned run on macOS"),
            (Self.report(mode: "reach"), Self.planned(), "it chose the tests with --select-tests reach, and the planned run with all tests"),
            (Self.report(startup: 50), Self.planned(sharing: "off"), "its mutants ran in shared processes, and the planned run uses one process per mutant"),
            (Self.report(), Self.planned(sharing: "on"), "its mutants ran one process each, and the planned run uses shared processes"),
            (Self.report(), Self.planned(container: .init(kind: "package", path: "Shop")), "it tested --package ., and the planned run tests --package Shop"),
        ]
        for (data, planned, reason) in cases {
            #expect(Self.rejection { _ = try Self.estimate(data, planned) } == reason)
        }
        // Another directory: only another checkout of this repository (its commit is here), with the same container
        let elsewhere = Self.report(root: "/ci/build/Shop")
        let measured = try! RunTimeEstimate.read(report: elsewhere)
        #expect(Self.rejection { _ = try RunTimeEstimate.compatibility(of: measured, with: Self.planned(), commitInRepository: false) }?
            .hasPrefix("it was made in another directory (/ci/build/Shop)") == true)
        #expect(Self.rejection { _ = try RunTimeEstimate.compatibility(of: measured, with: Self.planned(), commitInRepository: true) } == nil)
        // No --runner in the reproduction: xcodebuild, which a planned SwiftPM run refuses
        #expect(try! RunTimeEstimate.read(report: Self.report(runner: "xcodebuild")).runner == "xcodebuild")
        // Not recorded (no reproduction): not compared, and said
        let unrecorded = try! RunTimeEstimate.read(report: Self.report(runner: nil))
        #expect(try! RunTimeEstimate.compatibility(of: unrecorded, with: Self.planned()).unchecked.contains("the runner (the report does not record it)"))
    }

    /// Missing or contradicting timing fields refuse the report: never read as zero.
    @Test func missingOrContradictingFieldsRefuseTheReport() {
        func refused(_ edit: @escaping (inout [String: Any]) -> Void) -> String? {
            Self.rejection { _ = try RunTimeEstimate.read(report: Self.report(edit: edit)) }
        }
        #expect(Self.rejection { _ = try RunTimeEstimate.read(report: Data("[]".utf8)) } == "it is not a JSON object")
        #expect(refused { $0["durations"] = nil }?.hasPrefix("it is not a JSON report of `xcmutate run`") == true)
        #expect(refused { $0["baseline"] = nil }?.hasPrefix("it has no `baseline`") == true)
        #expect(refused { $0["baseline"] = ["testCount": 12] } == "its `baseline` has no `durationSeconds` or `testCount`")
        #expect(refused { $0["baseline"] = ["durationSeconds": 3, "testCount": 0] } == "its baseline ran no tests")
        #expect(refused { $0["mergedShards"] = 2 }?.hasPrefix("it is a report of `merge`") == true)
        #expect(Self.rejection { _ = try RunTimeEstimate.read(report: Self.report(phase: nil)) } == "it ran 10 mutants but has no `durations.mutantPhaseSeconds`")
        #expect(Self.rejection { _ = try RunTimeEstimate.read(report: Self.report(executed: 30, results: 20)) }
            == "its numbers disagree: 30 executed mutants, but 20 results that it could have executed")
        #expect(Self.rejection { _ = try RunTimeEstimate.read(report: Self.report(phase: -5)) } == "it holds a negative, invalid or implausible time")
        #expect(refused { $0["baseline"] = ["durationSeconds": 1e300, "testCount": 12] } == "it holds a negative, invalid or implausible time")
        #expect(Self.rejection { _ = try RunTimeEstimate.read(report: Self.report(phase: 100, startup: 150) { object in
            var durations = object["durations"] as! [String: Any]
            var breakdown = durations["breakdown"] as! [String: Any]
            breakdown["otherSeconds"] = 0
            durations["breakdown"] = breakdown
            object["durations"] = durations
        }) }?.hasPrefix("its numbers disagree: the runs at the start") == true)
    }

    /// A small diff fits the limit; an over-budget diff gets a separate command with --max-mutants that says what it
    /// leaves out; a limit below the fixed costs warns and offers no sample.
    @Test func budgetsAreComparedWithTheEstimateAndNeverPromised() throws {
        let small = try Self.estimate(Self.report(), Self.planned(selected: 2, limit: "10m"))
        #expect(small.budget?.verdict == "fits" && small.budget?.bounded == nil)
        #expect(small.budget?.fullRun.hasPrefix("--time-limit 10m stops the run when the time is up") == true)

        // 160 s fixed, 20 s per mutant: (600 − 160) / 20 = 22 of the 40 selected, every mutant of the sample executed
        let over = try Self.estimate(Self.report(), Self.planned(selected: 40, limit: "10m"))
        #expect(over.budget?.verdict == "over" && over.budget?.fixedSeconds == 160)
        let bounded = try #require(over.budget?.bounded)
        #expect(bounded.maxMutants == 22 && bounded.leftOut == 18)
        #expect(bounded.explanation.contains("The other 18 are not examined") && bounded.explanation.contains("`sampling.omittedKeys`"))
        #expect(bounded.explanation.contains("The gates, --confirm-kills and the test filters stay as in the full command"))

        let tight = try Self.estimate(Self.report(), Self.planned(limit: "2m"))
        #expect(tight.budget?.verdict == "fixedCostsExceed" && tight.budget?.bounded == nil && tight.budget?.beforeMutantsSeconds == 130)
        // The final baseline comes after the mutants: a limit between 130 and 160 s leaves time for some
        #expect(try Self.estimate(Self.report(), Self.planned(limit: "150s")).budget?.verdict == "over")
        #expect(RunTimeEstimate.lines(tight).contains { $0.hasPrefix("Time limit 2m: what comes before the first mutant (2 min: the setup, the baseline") })

        // Already a sample: nothing to bound further. Without the build (unknown), never "fits"
        #expect(try Self.estimate(Self.report(), Self.planned(limit: "10m", maxMutantsGiven: true)).budget?.bounded == nil)
        let afterBuild = try Self.estimate(Self.report(build: 0, buildCount: 0), Self.planned(selected: 2, limit: "1h"))
        #expect(afterBuild.budget?.verdict == "unknown" && afterBuild.budget?.fixedSeconds == 60)
    }

    /// Without a report: the guide's range where its prerequisites are known, an upper bound after the build; else an
    /// explicit unknown with a way to measure. A budget is never "fits" from the guide.
    @Test func withoutAReportTheGuideOrAnExplicitUnknown() {
        let package = RunTimeEstimate.estimate(planned: Self.planned(selected: 10, limit: "1h"), measured: nil, report: nil, rejected: nil)
        #expect(package.source == "guide" && package.lowSeconds == 20 && package.highSeconds == 40 && package.afterBuild)
        #expect(package.budget?.verdict == "unknown")
        let app = RunTimeEstimate.estimate(planned: Self.planned(selected: 10, runner: "xcodebuild", platform: "platform iOS simulator", container: .init(kind: "project", path: "App.xcodeproj")),
                                           measured: nil, report: nil, rejected: nil)
        #expect(app.lowSeconds == 50 && app.highSeconds == 110)
        let unknown = RunTimeEstimate.estimate(planned: Self.planned(selected: 10, runner: "xcodebuild", platform: nil, container: .init(kind: "project", path: "App.xcodeproj")),
                                               measured: nil, report: "old.json", rejected: "its baseline ran no tests")
        #expect(unknown.source == "none" && unknown.lowSeconds == nil && unknown.howToMeasure?.contains("--timing-report") == true)
        #expect(unknown.unknowns.first == "the time per mutant: the destination is not known yet")
        let lines = RunTimeEstimate.lines(unknown)
        #expect(lines.first == "Estimate: unknown (no estimate; an estimate, not a promise)")
        #expect(lines.contains("  the report old.json was not used: its baseline ran no tests"))
    }

    /// The largest part of the planned run, from the report's breakdown projected onto the selected mutants, and only
    /// options that the planned runner supports.
    @Test func theLargestPartAndOptionsForThisRunner() throws {
        let estimate = try Self.estimate(Self.report(startup: 20), Self.planned(selected: 40, sharing: "auto"))
        #expect(estimate.dominant?.part == "mutants in shared processes, and starting processes")
        #expect(estimate.components.map(\.name).contains("startupRuns"))
        // 1 mutant: the build dominates; SwiftPM is offered no --package-cache, which it refuses
        let one = try Self.estimate(Self.report(), Self.planned(selected: 1))
        #expect(one.dominant?.part == "the copy and the build")
        #expect(!one.suggestions.contains { $0.option.hasPrefix("--package-cache") })
        let xcode = try Self.estimate(Self.report(runner: "xcodebuild"), Self.planned(selected: 1, runner: "xcodebuild"))
        #expect(xcode.suggestions.contains { $0.option.hasPrefix("--package-cache") })
        // Long runs of all tests (a 600 s baseline): never an option that run refuses with the planned ones
        func baselines(_ edit: (inout RunTimeEstimate.Planned) -> Void) throws -> [String] {
            var planned = Self.planned(selected: 1, runner: "xcodebuild", mode: "manual")
            edit(&planned)
            return try Self.estimate(Self.report(mode: planned.selectionMode, runner: "xcodebuild") { $0["baseline"] = ["durationSeconds": 600, "testCount": 12]
                if planned.selectionMode == "manual" { $0["testSelection"] = ["mode": "manual", "onlyTesting": ["AppTests"], "fallback": false, "matches": [Any]()] }
            }, planned).suggestions.map(\.option)
        }
        let narrowed = try baselines { $0.onlyTesting = ["AppTests"] }
        #expect(!narrowed.contains { $0.hasPrefix("--select-tests impact") } && narrowed.contains("--only-testing <target>"))
        let impact = try baselines { $0.selectionMode = "impact" }
        #expect(!impact.contains("--only-testing <target>"))
        #expect(try baselines { $0.selectionMode = "all" }.contains("--select-tests impact --impact-map <file>"))
    }
    /// The same command gives a report that the plan takes: --skip-testing alone is `manual` as the run records it;
    /// other test filters are refused in every mode that keeps them; a run that fell back (no shared process, no
    /// processes of its own, a dropped worker) is taken with an assumption.
    @Test func theSameCommandIsComparableAndOtherTestsAreNot() throws {
        func planned(mode: String, only: [String] = [], skip: [String] = [], sharing: String = "off", workers: Int = 1, launch: Bool = false) -> RunTimeEstimate.Planned {
            var planned = Self.planned(mode: mode, sharing: sharing, workers: workers)
            planned.onlyTesting = only
            planned.skipTesting = skip
            planned.launchDirectly = launch
            return planned
        }
        let skipped = Self.report(mode: "manual") { $0["testSelection"] = ["mode": "manual", "onlyTesting": [String](), "skipTesting": ["UITests"], "fallback": false, "matches": [Any]()] }
        #expect(Self.rejection { _ = try Self.estimate(skipped, planned(mode: "manual", skip: ["UITests"])) } == nil)
        #expect(Self.rejection { _ = try Self.estimate(skipped, planned(mode: "manual", skip: ["Other"])) }?.hasPrefix("it left out other tests") == true)
        let narrowed = Self.report(mode: "reach") { $0["testSelection"] = ["mode": "reach", "onlyTesting": ["SmallTests"], "fallback": false, "matches": [Any]()] }
        #expect(Self.rejection { _ = try Self.estimate(narrowed, planned(mode: "reach")) } == "it ran other tests: --only-testing SmallTests, and the planned run (none)")

        let fellBack = Self.report { $0["warnings"] = [["kind": "sharedProcessUnavailable", "message": "a UI test target"]] }
        let shared = try Self.estimate(fellBack, planned(mode: "all", sharing: "on"))
        #expect(shared.assumptions.contains { $0.hasPrefix("the report's run could not use shared processes") })
        let direct = Self.report { object in
            var durations = object["durations"] as! [String: Any]
            durations["launchDirectly"] = ["unavailable": "not an iOS simulator", "runs": 0]
            object["durations"] = durations
        }
        #expect(try Self.estimate(direct, planned(mode: "all", launch: true)).assumptions.contains { $0.hasPrefix("the report's run could not start the test processes itself") })
        #expect(Self.rejection { _ = try Self.estimate(direct, planned(mode: "all")) }?.hasPrefix("it was asked to start the test processes itself") == true)
        let dropped = Self.report(workers: 2) { $0["warnings"] = [["kind": "workerDropped", "message": "worker 3 was not used"]] }
        #expect(try Self.estimate(dropped, planned(mode: "all", workers: 3)).assumptions.contains { $0.hasPrefix("the report's run ended with 2 of its destinations") })
        #expect(Self.rejection { _ = try Self.estimate(Self.report(workers: 2), planned(mode: "all", workers: 3)) } == "its mutants ran on 2 destinations, and the planned run uses 3")
    }

    /// Time that the run spends inside its limit outside the build, the baselines and the mutant phase (worker
    /// simulators, a driver) is a fixed cost too; with --shard no bounded command is offered, since --max-mutants
    /// samples before the split.
    @Test func otherFixedTimeCountsAndAShardGetsNoBoundedCommand() throws {
        let estimate = try Self.estimate(Self.report(other: 180), Self.planned(selected: 40, limit: "10m"))
        #expect(estimate.components.first { $0.name == "other" }?.seconds == 180)
        #expect(estimate.budget?.fixedSeconds == 340 && estimate.lowSeconds == 740)
        // (600 − 340) / 20 = 13
        #expect(estimate.budget?.bounded?.maxMutants == 13)
        var shard = Self.planned(selected: 40, limit: "10m")
        shard.sharded = true
        #expect(try Self.estimate(Self.report(), shard).budget.map { $0.verdict == "over" && $0.bounded == nil } == true)
        // A limit far above every time does not overflow
        #expect(try Self.estimate(Self.report(), Self.planned(selected: 40, limit: "100000000h")).budget?.verdict == "fits")
    }
    /// The scheme, the test plan, its configurations and the build and test arguments decide which tests run: compared
    /// where the report records them, not compared (and said) where the config file's run object gave them; a
    /// container of the config file is relative to the directory the run started in.
    @Test func theOptionsThatChooseTheTestsAreCompared() throws {
        let data = Self.report(runner: "xcodebuild") { object in
            object["reproduction"] = ["mutantArguments": [String](), "directory": "ios",
                                      "projectArguments": ["--scheme", "AppUnitTests", "--destination", "platform=macOS", "--test-arg", "-parallel-testing-enabled", "--test-arg", "NO"]]
            object["settings"] = ["fromFile": ["workspace": ["value": "App.xcworkspace", "source": "config"], "testPlan": ["value": "Unit", "source": "config"]],
                                  "overriddenByCommandLine": [String]()]
        }
        let measured = try RunTimeEstimate.read(report: data)
        #expect(measured.container == .init(kind: "workspace", path: "ios/App.xcworkspace"))
        #expect(measured.projectValues["--scheme"] == ["AppUnitTests"] && measured.projectValues["--test-arg"] == ["-parallel-testing-enabled", "NO"])
        #expect(measured.projectValues["--test-plan"] == nil && measured.projectValues["--build-arg"] == [])
        var planned = Self.planned(runner: "xcodebuild", container: .init(kind: "workspace", path: "ios/App.xcworkspace"))
        planned.projectValues = ["--scheme": ["AppUnitTests"], "--test-plan": ["Unit"], "--only-test-configuration": [], "--build-arg": [],
                                 "--test-arg": ["-parallel-testing-enabled", "NO"]]
        let (unchecked, _) = try RunTimeEstimate.compatibility(of: measured, with: planned)
        #expect(unchecked.contains("--test-plan (the report took it from the config file's run object, or does not record it)"))
        planned.projectValues["--scheme"] = ["AppAllTests"]
        #expect(Self.rejection { _ = try RunTimeEstimate.compatibility(of: measured, with: planned) } == "it ran with --scheme AppUnitTests, and the planned run with AppAllTests")
        planned.projectValues["--scheme"] = ["AppUnitTests"]
        planned.projectValues["--build-arg"] = ["-quiet"]
        #expect(Self.rejection { _ = try RunTimeEstimate.compatibility(of: measured, with: planned) } == "it ran with --build-arg (none), and the planned run with -quiet")
    }

    /// The guide's range is one process per mutant: it says that a run is over a limit only when the run uses one
    /// process per mutant, never with shared processes, which usually take a fraction of it.
    @Test func theGuideIsOverALimitOnlyWithOneProcessPerMutant() {
        let shared = RunTimeEstimate.estimate(planned: Self.planned(selected: 300, sharing: "auto", limit: "10m"), measured: nil, report: nil, rejected: nil)
        #expect(shared.lowSeconds == 600 && shared.budget?.verdict == "unknown")
        let alone = RunTimeEstimate.estimate(planned: Self.planned(selected: 300, sharing: "off", limit: "10m"), measured: nil, report: nil, rejected: nil)
        #expect(alone.budget?.verdict == "over" && alone.budget?.bounded == nil)
    }
    /// The runs at the start of shared processes recur after each crash or hang: only those of the processes that
    /// every run starts are fixed, the rest stays in the time per mutant.
    @Test func sharedProcessesStartedAgainGrowWithTheMutants() throws {
        let data = Self.report(phase: 400, startup: 300) { object in
            var durations = object["durations"] as! [String: Any]
            var breakdown = durations["breakdown"] as! [String: Any]
            breakdown["startupRunProcesses"] = 5
            durations["breakdown"] = breakdown
            object["durations"] = durations
        }
        let measured = try RunTimeEstimate.read(report: data)
        #expect(measured.fixedStartupSeconds == 60)
        // (400 − 60) / 10 executed
        #expect(measured.perMutantSeconds == 34)
        let estimate = try Self.estimate(data, Self.planned(sharing: "auto"))
        #expect(estimate.components.first { $0.name == "startupRuns" }?.seconds == 60)
        #expect(estimate.assumptions.contains { $0.hasPrefix("240 s of the runs at the start of shared processes were of processes started again") })
    }

    /// The same command, where the run could not narrow by reach or found the scheme by itself, is comparable.
    @Test func aRunThatCouldNotNarrowOrFoundTheSchemeIsTheSameCommand() throws {
        let unnarrowed = Self.report(mode: "all") { $0["warnings"] = [["kind": "reachSelectionUnavailable", "message": "overlapping traces"]] }
        let estimate = try Self.estimate(unnarrowed, Self.planned(mode: "reach"))
        #expect(estimate.assumptions.contains { $0.hasPrefix("the report's run could not narrow by reach") })
        #expect(Self.rejection { _ = try Self.estimate(Self.report(mode: "all"), Self.planned(mode: "reach")) } == "it chose the tests with all tests, and the planned run with --select-tests reach")

        let measured = try RunTimeEstimate.read(report: Self.report(runner: "xcodebuild"))
        var planned = Self.planned(runner: "xcodebuild")
        planned.projectValues = ["--scheme": ["App"]]
        #expect(Self.rejection { _ = try RunTimeEstimate.compatibility(of: measured, with: planned) } == "it ran with --scheme (none), and the planned run with App")
        planned.discovered = ["--scheme"]
        #expect(Self.rejection { _ = try RunTimeEstimate.compatibility(of: measured, with: planned) } == nil)
    }
    /// A complete run whose last run without mutants served as its final baseline records 0 s for it: measured, not
    /// assumed. Only a run cut short did not get to it.
    @Test func aCompleteRunWithoutAFinalBaselineOfItsOwnTookNoTimeForIt() throws {
        let estimate = try Self.estimate(Self.report(final: 0), Self.planned())
        #expect(estimate.components.first { $0.name == "finalBaseline" }.map { $0.seconds == 0 && $0.basis == "measured" } == true)
        #expect(!estimate.assumptions.contains { $0.hasPrefix("the final baseline is taken") })
    }

    /// --shared-process auto chooses from the number of mutants: a planned run far from the report's number may choose
    /// otherwise, which is said, and the time limit is then not compared.
    @Test func autoWithAnotherNumberOfMutantsIsNotComparedWithALimit() throws {
        // The report's auto chose for 20 mutants; 200 planned
        let estimate = try Self.estimate(Self.report(startup: 20), Self.planned(selected: 200, sharing: "auto", limit: "10m"))
        #expect(estimate.unknowns.contains { $0.hasPrefix("whether the planned run uses shared processes: --shared-process auto chooses from the number of mutants, 200 here against 20") })
        #expect(estimate.budget?.verdict == "unknown" && estimate.budget?.bounded == nil)
        // A report that did not choose (one process per mutant, as asked) says nothing about auto
        #expect(try Self.estimate(Self.report(), Self.planned(selected: 40, sharing: "auto", limit: "10m")).budget?.verdict == "unknown")
        #expect(try Self.estimate(Self.report(startup: 20), Self.planned(selected: 30, sharing: "auto", limit: "10m")).budget?.verdict == "over")
    }

    /// The guide's ranges were measured on macOS, for packages and for app-hosted tests of a project or workspace.
    @Test func theGuideGivesNoRangeWhereItMeasuredNone() {
        var linux = Self.planned(selected: 10)
        linux.onLinux = true
        let none = RunTimeEstimate.estimate(planned: linux, measured: nil, report: nil, rejected: nil)
        #expect(none.source == "none" && none.unknowns.first == "the time per mutant: the agent guide has no range for Linux")
        let package = RunTimeEstimate.estimate(planned: Self.planned(selected: 10, runner: "xcodebuild", platform: "platform iOS simulator"), measured: nil, report: nil, rejected: nil)
        #expect(package.source == "none")
    }
    /// What ran counts: auto chose shared processes and could not set them up, so every mutant ran alone. And the
    /// guide's range, measured with processes that xcodebuild starts, is no lower bound for --launch-directly.
    @Test func whatRanCountsAndTheGuideIsNoBoundForProcessesOfTheTool() throws {
        let unavailable = Self.report(startup: 20) { object in
            var durations = object["durations"] as! [String: Any]
            durations["sharedProcess"] = nil
            object["durations"] = durations
            object["warnings"] = [["kind": "sharedProcessUnavailable", "message": "the setup failed"]]
        }
        #expect(try RunTimeEstimate.read(report: unavailable).sharedProcessUsed == false)
        #expect(Self.rejection { _ = try Self.estimate(unavailable, Self.planned(sharing: "off")) } == nil)
        var direct = Self.planned(selected: 300, sharing: "off", limit: "10m")
        direct.launchDirectly = true
        #expect(RunTimeEstimate.estimate(planned: direct, measured: nil, report: nil, rejected: nil).budget?.verdict == "unknown")
        // Nor for several workers or narrowed tests
        #expect(RunTimeEstimate.estimate(planned: Self.planned(selected: 300, sharing: "off", workers: 4, limit: "10m"), measured: nil, report: nil, rejected: nil).budget?.verdict == "unknown")
        #expect(RunTimeEstimate.estimate(planned: Self.planned(selected: 300, mode: "reach", sharing: "off", limit: "10m"), measured: nil, report: nil, rejected: nil).budget?.verdict == "unknown")
        // Under auto with another number of mutants, the runs at the start of shared processes are not counted before the first mutant
        let many = try Self.estimate(Self.report(startup: 60), Self.planned(selected: 2, sharing: "auto", limit: "140s"))
        #expect(many.budget?.beforeMutantsSeconds == 130 && many.budget?.verdict == "unknown")
    }
    /// Each time is counted once: runs at the start of shared processes that a run made before it fell back are taken
    /// out of the time per mutant and counted as a fixed cost. Under auto, the planned mutants are compared with the
    /// report's choice in the share that ran, and a bounded run far from that number is not offered.
    @Test func startupRunsOfAFallbackCountOnceAndAutoComparesWhatRuns() throws {
        let fellBack = Self.report(startup: 20) { object in
            object["warnings"] = [["kind": "sharedProcessUnavailable", "message": "two processes judged nothing"]]
        }
        let estimate = try Self.estimate(fellBack, Self.planned(sharing: "on"))
        // 160 fixed + 20 startup; (200 − 20) / 10 = 18 s per mutant, 40 × 0.5
        #expect(estimate.components.first { $0.name == "startupRuns" }?.seconds == 20 && estimate.lowSeconds == 180 + 18 * 20)
        // The choice was made for 20 mutants of which 10 ran (half): 40 selected is 20 expected, the same
        let choseFor10 = Self.report(startup: 20) { object in
            var durations = object["durations"] as! [String: Any]
            durations["sharedProcessChoice"] = ["used": true, "mutants": 10]
            object["durations"] = durations
        }
        let same = try Self.estimate(choseFor10, Self.planned(selected: 40, sharing: "auto", limit: "10m"))
        #expect(!same.unknowns.contains { $0.hasPrefix("whether the planned run uses shared processes") })
        // (600 − 180) / 18 = 23 mutants, about 12 of which run: near the 10 of the choice
        #expect(same.budget?.verdict == "over" && same.budget?.bounded?.maxMutants == 23)
        // (240 − 180) / 18 = 3 mutants, about 2 of which run: auto may choose otherwise for them
        let tight = try Self.estimate(choseFor10, Self.planned(selected: 40, sharing: "auto", limit: "4m"))
        #expect(tight.budget?.verdict == "over" && tight.budget?.bounded == nil)
    }
    /// Rebuilds after mutants that did not compile are not before the first mutant; a final baseline that a report
    /// does not record is assumed, never read as 0 s.
    @Test func rebuildsComeAfterTheFirstMutantAndAMissingFinalBaselineIsAssumed() throws {
        // 3 builds, 270 s in all: one at 90 s on average comes before the first mutant
        let rebuilt = try Self.estimate(Self.report(build: 270, buildCount: 3), Self.planned(limit: "3m"))
        #expect(rebuilt.components.first?.seconds == 280 && rebuilt.budget?.beforeMutantsSeconds == 130)
        #expect(rebuilt.budget?.verdict != "fixedCostsExceed")
        #expect(rebuilt.assumptions.contains { $0.hasPrefix("the report's run built 3 times") })
        let unrecorded = Self.report { object in
            var durations = object["durations"] as! [String: Any]
            durations["finalBaselineSeconds"] = nil
            object["durations"] = durations
        }
        let estimate = try Self.estimate(unrecorded, Self.planned())
        #expect(estimate.components.first { $0.name == "finalBaseline" }.map { $0.seconds == 30 && $0.basis == "assumed" } == true)
    }
    /// A resumed run whose earlier run took results over with --reuse holds them as both; and --launch-directly gets
    /// no suggestion of shared processes, which run refuses with it.
    @Test func resumedReusedResultsAndNoSharedProcessesWithLaunchDirectly() throws {
        let data = Self.report(executed: 10, results: 20) { object in
            var results = object["results"] as! [[String: Any]]
            for index in 10..<16 { results[index]["reused"] = true; results[index]["status"] = "Killed" }
            object["results"] = results
            object["resumedCount"] = 10
        }
        let measured = try RunTimeEstimate.read(report: data)
        #expect(measured.fresh == 10 && measured.executedShare == 1)
        var direct = Self.planned(selected: 40)
        direct.launchDirectly = true
        let estimate = RunTimeEstimate.estimate(planned: direct, measured: try RunTimeEstimate.read(report: Self.report()), report: nil, rejected: nil)
        #expect(!estimate.suggestions.contains { $0.option.hasPrefix("--shared-process") })
    }
}
