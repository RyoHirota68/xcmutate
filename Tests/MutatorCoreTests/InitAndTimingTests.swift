import Foundation
import Testing
@testable import MutatorCore
@testable import MutatorRunner

/// `xcmutate init` (what it chooses and where it puts things), the worker simulators' privacy settings, the time
/// breakdown with several workers, and a host started by the tool that goes to the background.
@Suite("init, workers, breakdown, background")
struct InitAndTimingTests {
    static func facts(simulator: Bool = true) -> ProjectSetup.Facts {
        var facts = ProjectSetup.Facts(container: ("project", "App.xcodeproj"), scheme: "App", destination: simulator ? "id=0000-AAAA" : "platform=macOS", isSimulator: simulator)
        facts.cores = 16
        facts.memoryGB = 64
        facts.impactMap = (".build/xcmutate/impact.json", "in .build, which git ignores")
        return facts
    }

    /// A trial that judged `mutants` mutants, `executed` of them Killed and the others NotReached. `processes`: the
    /// shared processes it started (trial 2 shows with them that shared processes ran).
    static func trial(seconds: Double, startup: Double = 0, executed: Int = 10, mutants: Int = 10, baseline: Double = 60, processes: Int = 1) -> ProjectSetup.Trial {
        var trial = ProjectSetup.Trial(exitCode: 0)
        for index in 0..<mutants { trial.statuses["k\(index)"] = index < executed ? "Killed" : "NotReached" }
        trial.results = trial.statuses
        trial.sharedProcesses = processes
        trial.testCount = 100
        trial.baselineSeconds = baseline
        trial.finalBaselineSeconds = baseline
        trial.phaseSeconds = seconds
        trial.startupSeconds = startup
        trial.executed = executed
        trial.mutants = mutants
        trial.secondsPerMutant = executed > 0 ? max(seconds - startup, 0) / Double(executed) : nil
        return trial
    }

    static let fastOptions = ["--select-tests", "reach", "--shared-process"]

    /// A faster mode that was slower in the trial is not chosen, even with the same verdicts (on an app the faster
    /// modes took 215.9 s against 140 s and were chosen); the runs without mutants at the start of a shared process
    /// do not count against it, because they are paid once per process.
    @Test func aPackageWithSeveralProductsTakesItsPackageScheme() {
        // A package with several products: only <name>-Package has the test targets
        let schemes = ["Layout", "Layout-Dynamic", "Layout-Package"]
        #expect(ProjectSetup.preferredScheme(schemes, name: "Layout", kind: "package") == "Layout-Package")
        // One product and no <name>-Package: the product's scheme
        #expect(ProjectSetup.preferredScheme(["Layout", "Helper"], name: "Layout", kind: "package") == "Layout")
        // A workspace or project keeps the scheme named after it first
        #expect(ProjectSetup.preferredScheme(["App", "App-Package"], name: "App", kind: "workspace") == "App")
        #expect(ProjectSetup.preferredScheme(["App-Package", "Other"], name: "App", kind: "project") == "App-Package")
        #expect(ProjectSetup.preferredScheme(["Other", "More"], name: "App", kind: "package") == nil)
    }

    @Test func aSchemeWithoutUnitTestsNamesTheOtherSchemes() {
        var facts = ProjectSetup.Facts(container: ("package", "."), scheme: "Layout", destination: "platform=macOS", isSimulator: false)
        facts.otherSchemes = ["Layout-Dynamic", "Layout-Package"]
        let message = ProjectSetup.noUnitTestTargetMessage(facts)
        #expect(message == "the scheme Layout has no unit-test target; the package also has the schemes Layout-Package, Layout-Dynamic. Name a scheme whose test action has unit tests with --scheme")
        // UI tests are mentioned only when the scheme has UI test targets
        #expect(!message.contains("UI test"))
        facts.uiTargets = ["LayoutUITests"]
        facts.otherSchemes = []
        #expect(ProjectSetup.noUnitTestTargetMessage(facts) == "the scheme Layout has no unit-test target (only UI test targets: LayoutUITests; UI tests are not supported). Name a scheme whose test action has unit tests with --scheme")
        // A build that fails because the scheme has no test action names the other schemes too
        facts.otherSchemes = ["Layout-Package"]
        let failed = ProjectSetup.buildFailure(log: "xcodebuild: error: Scheme Layout is not currently configured for the test action.\n", logPath: "/tmp/build.log", facts: facts)
        #expect(failed.contains("\n  The scheme Layout has no test action; the package also has the schemes Layout-Package. Name a scheme whose test action has unit tests with --scheme"))
        #expect(!ProjectSetup.buildFailure(log: "error: something else\n", logPath: "/tmp/build.log", facts: facts).contains("no test action"))
    }

    @Test func aFasterModeThatWasSlowerInTheTrialIsNotChosen() {
        let plain = Self.trial(seconds: 140)
        let slower = ProjectSetup.recommend(facts: Self.facts(), plain: plain, fast: Self.trial(seconds: 215.9), fastOptions: Self.fastOptions)
        #expect(slower.profiles["pr"]?["sharedProcess"] == nil && slower.profiles["nightly"]?["sharedProcess"] == nil)
        // Written out as false: without the key a run would use shared processes where it expects them to save time
        #expect(slower.run["sharedProcess"] as? Bool == false && slower.reasons.contains { $0.hasPrefix("sharedProcess: one process per mutant (--shared-process off): the trial with") })
        #expect(slower.reasons.contains { $0.contains("was not faster: 21.6 s per mutant against 14.0 s") })
        // 215.9 s of which 120 s are the two runs at the start of the process: 9.6 s per mutant
        let faster = ProjectSetup.recommend(facts: Self.facts(), plain: plain, fast: Self.trial(seconds: 215.9, startup: 120), fastOptions: Self.fastOptions)
        #expect(faster.profiles["pr"]?["sharedProcess"] as? String == "auto" && faster.profiles["nightly"]?["sharedProcess"] as? Bool == true)
        #expect(faster.run["sharedProcess"] == nil)
        // No mutant run: nothing shows it to be faster
        let none = ProjectSetup.recommend(facts: Self.facts(), plain: Self.trial(seconds: 0, executed: 0), fast: Self.trial(seconds: 0, executed: 0), fastOptions: Self.fastOptions)
        #expect(none.profiles["nightly"]?["sharedProcess"] == nil && none.run["sharedProcess"] as? Bool == false)
    }

    /// The estimate counts what does not grow with the number of mutants once, and the time per mutant only for the
    /// share of mutants that were run (50 mutants were estimated at 183 minutes; 33 took 22).
    @Test func theEstimateSeparatesFixedCostsFromTheCostPerMutant() {
        // 10 of 20 mutants run, 300 s of which 120 s at the start of the process: 18 s each; 60 + 60 + 120 s fixed
        let estimate = ProjectSetup.estimate(plain: Self.trial(seconds: 400), fast: Self.trial(seconds: 300, startup: 120, executed: 10, mutants: 20), mutants: 50, measuredWith: "the trial with --select-tests reach --shared-process")
        // 240 + 18 × 50 × 0.5 = 690 s
        #expect(estimate.hasPrefix("a pull request with 50 mutants: roughly 12 minutes after the build"))
        #expect(estimate.contains("(measured in the trial with --select-tests reach --shared-process. In it 10 of 20 mutants were run, 18.0 s each; 240 s do not depend on the number of mutants"))
        #expect(ProjectSetup.estimate(plain: Self.trial(seconds: 0, executed: 0), fast: nil, mutants: 50, measuredWith: "").hasPrefix("no estimate"))
    }

    /// The estimate comes from the trial that ran as the written pr profile: trial 2 when the faster modes are
    /// written, trial 3 (one process per mutant with --select-tests reach) when its selection is kept, and trial 1
    /// when every mutant runs all tests. Before, it came from trial 1 while the profiles selected by reach: on a project
    /// with about 1,500 tests it was twice the time that the written profile took.
    @Test func theEstimateComesFromATrialThatRunsAsTheWrittenProfile() {
        #expect(ProjectSetup.reachOptions == ["--select-tests", "reach", "--shared-process", "off"])
        var differing = Self.trial(seconds: 50)
        differing.statuses["k0"] = "Survived"
        differing.results["k0"] = "Survived"
        let plain = Self.trial(seconds: 400, baseline: 70)
        // Not written (other verdicts): from trial 3, its baseline included
        let reach = Self.trial(seconds: 200, baseline: 60)
        let notWritten = ProjectSetup.recommend(facts: Self.facts(), plain: plain, fast: differing, fastOptions: Self.fastOptions, reach: reach)
        #expect(notWritten.run["sharedProcess"] as? Bool == false && notWritten.profiles["pr"]?["selectTests"] as? String == "reach")
        #expect(notWritten.estimate.contains("(measured in the trial with --select-tests reach --shared-process off, as the profiles run. In it 10 of 10 mutants were run, 20.0 s each; 120 s do not depend"))
        // Trial 3 did not complete, or there was none: every mutant runs all tests, and the estimate is trial 1's
        let failed = ProjectSetup.recommend(facts: Self.facts(), plain: plain, fast: differing, fastOptions: Self.fastOptions, reach: ProjectSetup.Trial(exitCode: 1))
        #expect(failed.profiles["pr"]?["selectTests"] == nil)
        #expect(failed.estimate.contains("(measured in the trial with --shared-process off, every mutant against all tests, as the profiles run. In it 10 of 10 mutants were run, 40.0 s each;"))
        #expect(ProjectSetup.recommend(facts: Self.facts(), plain: plain, fast: differing, fastOptions: Self.fastOptions).choice.hasSuffix("--select-tests reach is not used: there was no trial with --select-tests reach and one process per mutant"))
        // Without a trial 3 because trial 1 ran no mutant, or gave no time per mutant: said as such
        #expect(ProjectSetup.reachChoice(plain: Self.trial(seconds: 0, executed: 0), reach: nil).reason == "no mutant of trial 1 was run, so there was no trial with --select-tests reach and one process per mutant")
        #expect(!ProjectSetup.reachChoice(plain: plain, reach: nil).kept)
        // As fast as all tests is not faster
        let even = ProjectSetup.reachChoice(plain: Self.trial(seconds: 100), reach: Self.trial(seconds: 100))
        #expect(!even.kept && even.reason.contains("gave the same verdicts but was not faster: 10.0 s per mutant against 10.0 s"))
        var untimed = plain
        untimed.secondsPerMutant = nil
        #expect(ProjectSetup.reachChoice(plain: untimed, reach: nil).reason == "trial 1 gave no time per mutant, so there was no trial with --select-tests reach and one process per mutant")
        // Written: trial 2's, whatever trial 3 gave
        let written = ProjectSetup.recommend(facts: Self.facts(), plain: plain, fast: Self.trial(seconds: 50), fastOptions: Self.fastOptions, reach: reach)
        #expect(written.profiles["pr"]?["sharedProcess"] as? String == "auto")
        #expect(written.estimate.contains("(measured in the trial with --select-tests reach --shared-process. In it 10 of 10 mutants were run, 5.0 s each;"))
        // On Linux the profiles run every mutant against all tests, as trial 1 did
        var linuxFacts = Self.facts(simulator: false)
        linuxFacts.onLinux = true
        let linux = ProjectSetup.recommend(facts: linuxFacts, plain: plain, fast: nil, fastOptions: [])
        #expect(linux.profiles["pr"]?["selectTests"] == nil && linux.estimate.contains("(measured in the trial with --shared-process off, as the profiles run on Linux. In it"))
        // There is no trial 3 on Linux, and its absence is not given as the reason
        #expect(!linux.reasons.contains { $0.contains("--select-tests reach is not used") || $0.hasPrefix("nightly.tests:") })
    }

    /// Two trials are compared on the whole sample (#482): before, only the keys that both judged were compared, so a
    /// mutant that became CompileError in trial 2 dropped out and the rest could still "agree".
    @Test func twoTrialsAreComparedOnTheWholeSample() {
        typealias C = ProjectSetup.Comparison
        func trial(_ results: [String: String], tests: Int = 100, exit: Int32 = 0) -> ProjectSetup.Trial {
            var trial = ProjectSetup.Trial(exitCode: exit)
            trial.results = results
            trial.statuses = results.filter { !ProjectSetup.unjudged.contains($0.value) }
            trial.testCount = tests
            return trial
        }
        func compare(_ a: ProjectSetup.Trial, _ b: ProjectSetup.Trial) -> C { ProjectSetup.compare(reference: a, candidate: b, name: "the trial with X") }
        let reference = trial(["a": "Killed", "b": "Survived", "c": "NotReached"])
        // Identical keys and results
        #expect(compare(reference, reference) == .agreed(compared: 3, run: 2))
        // Disjoint sets, and one key missing
        #expect(compare(reference, trial(["x": "Killed", "y": "Killed", "z": "Killed"])) == .rejected("the trial with X did not have the same sample: 3 mutants of trial 1 are not in its report and 3 of its report are not in trial 1's (first: a)"))
        #expect(compare(reference, trial(["a": "Killed", "b": "Survived"])) == .rejected("the trial with X did not have the same sample: 1 mutant of trial 1 is not in its report and 0 of its report are not in trial 1's (first: c)"))
        // One key became CompileError: a difference, not a key to leave out
        #expect(compare(reference, trial(["a": "Killed", "b": "CompileError", "c": "NotReached"])) == .rejected("the trial with X gave other results than one process per mutant for 1 of 3 mutants (first: b, CompileError against Survived)"))
        // The same unjudged results in both are left out of the count, not out of the comparison
        let withIgnored = trial(["a": "Killed", "b": "Survived", "c": "NotReached", "d": "Ignored", "e": "CompileError"])
        #expect(compare(withIgnored, withIgnored) == .agreed(compared: 3, run: 2))
        #expect(compare(withIgnored, trial(["a": "Killed", "b": "Survived", "c": "NotReached", "d": "Ignored", "e": "RunnerError"])) == .rejected("the trial with X gave other results than one process per mutant for 1 of 5 mutants (first: e, RunnerError against CompileError)"))
        // Another number of tests in the baseline
        #expect(compare(reference, trial(["a": "Killed", "b": "Survived", "c": "NotReached"], tests: 90)) == .rejected("the baseline of the trial with X ran 90 tests against 100 in trial 1"))
        // One changed verdict
        #expect(compare(reference, trial(["a": "Survived", "b": "Survived", "c": "NotReached"])) == .rejected("the trial with X gave other results than one process per mutant for 1 of 3 mutants (first: a, Survived against Killed)"))
        // No mutant run: nothing to compare
        let unreached = trial(["a": "NotReached", "b": "Ignored"])
        #expect(compare(unreached, unreached) == .rejected("no mutant of the sample was run in the trials (1 judged, all NotReached; 1 not judged), so no verdict could be compared"))
        // Exit code 3 (survivors) is a completed trial
        #expect(compare(trial(["a": "Killed", "b": "Survived", "c": "NotReached"], exit: 3), reference) == .agreed(compared: 3, run: 2))
        // A trial that did not complete, ran no test, or has a report that cannot be trusted
        #expect(compare(reference, trial([:], exit: 1)) == .rejected("the trial with X did not complete (exit code 1)"))
        #expect(compare(trial([:], tests: 0), reference) == .rejected("trial 1 (one process per mutant) ran no test in its baseline"))
        var duplicated = reference
        duplicated.duplicateKeys = ["a"]
        #expect(compare(reference, duplicated) == .rejected("the report of the trial with X lists 1 mutant more than once (first: a)"))
        var unreadable = reference
        unreadable.unreadableResults = 2
        #expect(compare(unreadable, reference) == .rejected("the report of trial 1 (one process per mutant) has 2 results without a key or a status"))
    }

    /// A trial cut short by Ctrl-C decides nothing: init stops before it chooses or writes (#482), instead of writing
    /// the slower settings that an incomplete trial would leave.
    @Test func anInterruptedTrialStopsInitBeforeItWrites() throws {
        try ProjectSetup.notStopped(nil, after: "trial 3")
        let stop = RunStop()
        try ProjectSetup.notStopped(stop, after: "trial 3")
        stop.stop(.interrupted)
        #expect(throws: ProjectSetup.Failure.self) { try ProjectSetup.notStopped(stop, after: "trial 3") }
        do {
            try ProjectSetup.notStopped(stop, after: "trial 2")
        } catch {
            #expect("\(error)" == "[trial 2] interrupted; nothing was written")
        }
    }

    /// --confirm-kills restore is written only when the trial put the simulator back and never fell back to a run
    /// without mutants: a trial that never needed to put it back shows nothing (#482).
    @Test func restoreIsWrittenOnlyWhenTheTrialPutTheSimulatorBack() {
        var facts = Self.facts()
        facts.appHosted = true
        let options = Self.fastOptions + ["--confirm-kills", "restore"]
        func written(restored: Int?, fallbacks: Int?, unavailable: Bool = false) -> ProjectSetup.Recommendation {
            var fast = Self.trial(seconds: 50)
            fast.restoredStates = restored
            fast.restoreFallbacks = fallbacks
            if unavailable { fast.warnings["restoreUnavailable"] = "no snapshot" }
            return ProjectSetup.recommend(facts: facts, plain: Self.trial(seconds: 100), fast: fast, fastOptions: options)
        }
        let success = written(restored: 4, fallbacks: 0)
        #expect(success.profiles["pr"]?["confirmKills"] as? String == "restore")
        #expect(success.reasons.contains { $0.hasPrefix("pr.confirmKills: the simulator is put back instead of a run without mutants after a detection; the trial put it back 4 times and never fell back") })
        #expect(success.choice.hasPrefix("--select-tests reach with shared processes and --confirm-kills restore, as in trial 2: the same verdicts as trial 1 for the 10 judged mutants of the sample (10 of them run); the times are trial 2's"))
        // What the trials did not measure names restore only when it is written
        #expect(success.reasons.contains { $0.hasPrefix("pr.sharedProcess:") && $0.hasSuffix("that combination with selectTests reach and confirmKills restore was not measured by the trials") })
        #expect(written(restored: 0, fallbacks: 0).reasons.contains { $0.hasPrefix("pr.sharedProcess:") && $0.hasSuffix("that combination with selectTests reach was not measured by the trials") })
        for (restored, fallbacks, unavailable, reason) in [
            (0, 0, false, "the trial did not put the simulator back once (no detection needed it), so it was not shown to work here"),
            (nil, nil, false, "the report of the trial has no count of states put back, so putting the simulator back was not shown to work here"),
            (3, 1, false, "the trial ran 1 run without mutants instead of putting the simulator back"),
            (3, 0, true, "putting the simulator back was not available in the trial: no snapshot"),
        ] as [(Int?, Int?, Bool, String)] {
            let other = written(restored: restored, fallbacks: fallbacks, unavailable: unavailable)
            if let restored, restored > 0 {
                // Its time came partly from putting the simulator back, which the profiles would not do: shared
                // processes are not shown to be faster without it
                #expect(other.profiles["pr"]?["confirmKills"] == nil && other.run["sharedProcess"] as? Bool == false, "\(reason)")
                #expect(other.reasons.contains("sharedProcess: one process per mutant (--shared-process off): the trial with --select-tests reach --shared-process --confirm-kills restore was faster with \(restored) states put back instead of runs without mutants, but restore is not used (\(reason)), so its time does not show shared processes to be faster without it"), "\(reason)")
                continue
            }
            // No state put back: the time is that of shared processes alone, which stay
            #expect(other.profiles["pr"]?["confirmKills"] == nil && other.profiles["pr"]?["sharedProcess"] as? String == "auto", "\(reason)")
            #expect(other.reasons.contains { $0 == "pr.confirmKills: the default (auto): putting the simulator back could not be shown to stand for a run without mutants in the trial (\(reason))" }, "\(reason)")
            #expect(other.choice.hasSuffix("; --confirm-kills restore is not used: \(reason)"), "\(reason)")
        }
        // A trial 2 that started no shared process does not show them to work
        let none = ProjectSetup.recommend(facts: facts, plain: Self.trial(seconds: 100), fast: Self.trial(seconds: 50, processes: 0), fastOptions: options)
        #expect(none.run["sharedProcess"] as? Bool == false && none.reasons.contains { $0.contains("started no shared process, so it did not show them to work here") })
    }

    /// When trial 2 is not used, trial 3 decides whether the profiles keep --select-tests reach (#482): kept when it
    /// gave the same verdicts as trial 1 in less time per mutant; otherwise every mutant runs all tests, as in trial 1,
    /// and no impact map is written. The file, the estimate and the reason say the same.
    @Test func trialThreeDecidesTheSelectionWhenTrialTwoIsNotUsed() throws {
        var facts = Self.facts()
        facts.defaultBranch = "origin/main"
        let plain = Self.trial(seconds: 400)
        var rejected = Self.trial(seconds: 50)
        rejected.statuses["k0"] = "Survived"
        rejected.results["k0"] = "Survived"
        var otherVerdict = Self.trial(seconds: 200)
        otherVerdict.statuses["k1"] = "Survived"
        otherVerdict.results["k1"] = "Survived"
        let firstRejection = "the trial with --select-tests reach --shared-process gave other results than one process per mutant for 1 of 10 mutants (first: k0, Survived against Killed)"
        let cases: [(name: String, reach: ProjectSetup.Trial, kept: Bool, estimate: String, reason: String)] = [
            ("faster", Self.trial(seconds: 200), true, "the trial with --select-tests reach --shared-process off, as the profiles run. In it 10 of 10 mutants were run, 20.0 s each",
             "the same verdicts as trial 1 for the 10 judged mutants of the sample (10 of them run), and 20.0 s per mutant against 40.0 s against all tests"),
            ("slower", Self.trial(seconds: 500), false, "the trial with --shared-process off, every mutant against all tests, as the profiles run. In it 10 of 10 mutants were run, 40.0 s each",
             "the trial with --select-tests reach --shared-process off gave the same verdicts but was not faster: 50.0 s per mutant against 40.0 s against all tests"),
            ("other verdict", otherVerdict, false, "the trial with --shared-process off, every mutant against all tests, as the profiles run",
             "the trial with --select-tests reach --shared-process off gave other results than one process per mutant for 1 of 10 mutants (first: k1, Survived against Killed)"),
            ("failed", ProjectSetup.Trial(exitCode: 65), false, "the trial with --shared-process off, every mutant against all tests, as the profiles run",
             "the trial with --select-tests reach --shared-process off did not complete (exit code 65)"),
        ]
        for c in cases {
            let recommendation = ProjectSetup.recommend(facts: facts, plain: plain, fast: rejected, fastOptions: Self.fastOptions, reach: c.reach)
            let pr = recommendation.profiles["pr"] ?? [:], nightly = recommendation.profiles["nightly"] ?? [:]
            #expect(recommendation.run["sharedProcess"] as? Bool == false && pr["sharedProcess"] == nil, "\(c.name)")
            #expect(recommendation.estimate.contains("(measured in \(c.estimate)"), "\(c.name): \(recommendation.estimate)")
            if c.kept {
                #expect(pr["selectTests"] as? String == "reach" && nightly["selectTests"] as? String == "reach" && nightly["writeImpactMap"] as? String == ".build/xcmutate/impact.json", "\(c.name)")
                #expect(recommendation.reasons.contains { $0.hasPrefix("pr.selectTests: each mutant runs the suites that reached it") && $0.hasSuffix("; trial 3 with --select-tests reach --shared-process off showed it here: \(c.reason)") }, "\(c.name)")
                #expect(recommendation.choice == "--select-tests reach with one process per mutant, as in trial 3: the same verdicts as trial 1 for the 10 judged mutants of the sample (10 of them run); the times are trial 3's. Trial 2 is not used: \(firstRejection)")
            } else {
                #expect(pr["selectTests"] == nil && nightly["selectTests"] == nil && nightly["writeImpactMap"] == nil, "\(c.name)")
                #expect(recommendation.reasons.contains("pr.tests: every mutant runs all tests, as in trial 1 (one process per mutant): --select-tests reach is not used, because \(c.reason)"), "\(c.name)")
                #expect(recommendation.reasons.contains { $0.hasPrefix("nightly.writeImpactMap: not written: the map comes from a run with selectTests reach") }, "\(c.name)")
                #expect(recommendation.choice == "every mutant against all tests with one process per mutant, as in trial 1; the times are trial 1's. Trial 2 is not used: \(firstRejection). --select-tests reach is not used: \(c.reason)", "\(c.name)")
            }
            // The file says the choice and reads back as the values; the JSON file holds the same
            try withTemporaryDirectory { directory in
                let yaml = directory.appendingPathComponent("xcmutate.yml")
                let text = try ProjectSetup.output(recommendation, target: yaml, legacy: nil).text
                #expect(text.contains("Chosen:") && text.contains("Estimate: a pull request with 50 mutants"), "\(c.name)")
                let read = try ConfigFile.yamlValue(text) as? [String: Any] ?? [:]
                #expect(ProjectSetup.sameValue(read["profiles"] ?? [:], ProjectSetup.withoutExplanations(recommendation.profiles)), "\(c.name)")
                let json = try ProjectSetup.output(recommendation, target: directory.appendingPathComponent("xcmutate.json"), legacy: nil).text
                let object = try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any] ?? [:]
                let jsonPR = (object["profiles"] as? [String: Any])?["pr"] as? [String: Any] ?? [:]
                #expect((jsonPR["selectTests"] as? String == "reach") == c.kept, "\(c.name)")
            }
        }
    }

    /// The trial's numbers come from its JSON report: the runs at the start of shared processes are taken out of the
    /// time per mutant.
    @Test func theTrialReadsTheTimePerMutantWithoutTheStartOfSharedProcesses() {
        let report: [String: Any] = [
            "results": [["mutant": ["key": "a"], "status": "Killed"], ["mutant": ["key": "b"], "status": "NotReached"], ["mutant": ["key": "c"], "status": "RunnerError"]],
            "baseline": ["testCount": 12, "durationSeconds": 30.0],
            "durations": ["mutantPhaseSeconds": 100.0, "executedMutants": 2, "finalBaselineSeconds": 31.0, "breakdown": ["startupRunSeconds": 60.0]],
        ]
        let trial = ProjectSetup.read(report: report, into: ProjectSetup.Trial(exitCode: 0))
        #expect(trial.secondsPerMutant == 20 && trial.startupSeconds == 60 && trial.executed == 2 && trial.mutants == 3 && trial.finalBaselineSeconds == 31)
        #expect(trial.statuses == ["a": "Killed", "b": "NotReached"])
        // Every result is kept for the comparison, the unjudged ones too; no shared process in this report
        #expect(trial.results == ["a": "Killed", "b": "NotReached", "c": "RunnerError"] && trial.sharedProcesses == 0)
        #expect(trial.duplicateKeys.isEmpty && trial.unreadableResults == 0)
        // A key listed twice has no one verdict; a result without a key or a status is counted
        let doubtful: [String: Any] = [
            "results": [["mutant": ["key": "a"], "status": "Killed"], ["mutant": ["key": "a"], "status": "Survived"], ["mutant": ["key": "b"]], ["status": "Killed"]],
            "durations": ["mutantPhaseSeconds": 10.0, "executedMutants": 1, "sharedProcess": ["processes": 2]],
        ]
        let read = ProjectSetup.read(report: doubtful, into: ProjectSetup.Trial(exitCode: 0))
        #expect(read.duplicateKeys == ["a"] && read.statuses.isEmpty && read.unreadableResults == 2 && read.sharedProcesses == 2)
    }

    /// A value of --only-testing or --skip-testing that matched no test of trial 1 is shown, each one, because init
    /// writes the values into `run`; other warnings are not.
    @Test func filterValuesThatMatchedNoTestAreShown() {
        let report: [String: Any] = [
            "warnings": [
                ["kind": "testFilterUnmatched", "message": "--skip-testing AppTests/Nope left no test out: no suite Nope of AppTests ran in the baseline"],
                ["kind": "stateLeak", "message": "other"],
                ["kind": "testFilterUnmatched", "message": "--only-testing AppTest selected no test: AppTest is not a test target of the run"],
            ],
        ]
        let trial = ProjectSetup.read(report: report, into: ProjectSetup.Trial(exitCode: 0))
        #expect(trial.testFilterFindings.count == 2)
        var facts = Self.facts()
        facts.skipTesting = ["AppTests/Nope"]
        let lines = ProjectSetup.testFilterLines(trial, facts: facts)
        #expect(lines.count == 3)
        #expect(lines[0] == "  warning: --skip-testing AppTests/Nope left no test out: no suite Nope of AppTests ran in the baseline")
        #expect(lines[1].contains("init writes these values into `run`"))
        // A value that init chose itself (a unit-test target, beside UI test targets) is named, without the advice
        #expect(lines[2] == "  warning: --only-testing AppTest selected no test: AppTest is not a test target of the run (a test target that init chose; it is written into `run` with the others)")
        let chosenOnly = ProjectSetup.testFilterLines(trial, facts: Self.facts())
        #expect(chosenOnly.count == 2 && !chosenOnly.contains { $0.contains("correct them") })
        #expect(ProjectSetup.testFilterLines(ProjectSetup.Trial(exitCode: 0), facts: facts).isEmpty)
    }

    /// The sample is taken near the code being worked on: the files given, the directory of --path, or the current
    /// directory below the root; tests are left out as a run leaves them out. Only at the root is it the whole repository.
    @Test func theSampleIsTakenFromTheFilesOrTheDirectoryGiven() throws {
        try withTemporaryDirectory { root in
            let fm = FileManager.default
            for (path, text) in [("App/Cart/Cart.swift", "struct Cart {}"), ("App/Cart/Price.swift", "struct Price {}"), ("App/Other.swift", "struct Other {}"),
                                 ("AppTests/CartTests.swift", "import XCTest"), ("App/Cart/README.md", "x")] {
                let url = root.appendingPathComponent(path)
                try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try text.write(to: url, atomically: true, encoding: .utf8)
            }
            _ = runProcess("/usr/bin/git", ["-C", root.path, "init", "-q"])
            _ = runProcess("/usr/bin/git", ["-C", root.path, "add", "-A"])
            func options(cwd: URL, files: [String] = [], path: String? = nil) -> ProjectSetup.Options {
                var options = ProjectSetup.Options(root: root, configFile: root.appendingPathComponent("c.json"), executable: "x", cwd: cwd)
                options.files = files
                options.path = path
                return options
            }
            #expect(try ProjectSetup.sampleFiles(options(cwd: root), exclude: []).files.isEmpty)
            #expect(try ProjectSetup.sampleFiles(options(cwd: root, path: "App/Cart"), exclude: []).files == ["App/Cart/Cart.swift", "App/Cart/Price.swift"])
            #expect(try ProjectSetup.sampleFiles(options(cwd: root, path: "App/Cart"), exclude: ["**/Price.swift"]).files == ["App/Cart/Cart.swift"])
            #expect(try ProjectSetup.sampleFiles(options(cwd: root.appendingPathComponent("App")), exclude: []).files == ["App/Cart/Cart.swift", "App/Cart/Price.swift", "App/Other.swift"])
            #expect(try ProjectSetup.sampleFiles(options(cwd: root.appendingPathComponent("App"), files: ["Other.swift"]), exclude: []).files == ["App/Other.swift"])
            #expect(throws: ProjectSetup.Failure.self) { try ProjectSetup.sampleFiles(options(cwd: root, path: "AppTests"), exclude: []) }
            #expect(throws: ProjectSetup.Failure.self) { try ProjectSetup.sampleFiles(options(cwd: root, files: ["/elsewhere/A.swift"]), exclude: []) }

            // A package below the root, from the root (#481): its files, counted and taken by each trial without
            // --root as run --package takes them; the files given and --path stay as they were, with a note for the
            // files outside the package; a package without a file to mutate stops, never takes the others
            let package = try ProjectSetup.sampleFiles(options(cwd: root), exclude: [], package: "App/Cart")
            #expect(package == ProjectSetup.Sample(files: [], scope: "the 2 Swift files of the package App/Cart, as a run with --package from the root takes them", narrowedToPackage: true))
            #expect(try ProjectSetup.sampleFiles(options(cwd: root), exclude: ["**/Price.swift"], package: "App/Cart").scope.hasPrefix("the 1 Swift file of the package App/Cart"))
            #expect(try ProjectSetup.sampleFiles(options(cwd: root), exclude: [], package: ".") == ProjectSetup.Sample(files: [], scope: "the whole repository (give Swift files or --path <directory> to take it from the code you work on)"))
            let given = try ProjectSetup.sampleFiles(options(cwd: root, files: ["App/Other.swift", "App/Cart/Cart.swift"]), exclude: [], package: "App/Cart")
            #expect(given.files == ["App/Other.swift", "App/Cart/Cart.swift"] && !given.narrowedToPackage)
            #expect(given.scope == "the files given (2); 1 of them outside the package App/Cart, which the trials build and test: they are mutated only if they are built with it, and reached only if its tests use them")
            let below = try ProjectSetup.sampleFiles(options(cwd: root, path: "App"), exclude: [], package: "App/Cart")
            #expect(below.files == ["App/Cart/Cart.swift", "App/Cart/Price.swift", "App/Other.swift"])
            #expect(below.scope.hasSuffix("; 1 of them outside the package App/Cart, which the trials build and test: they are mutated only if they are built with it, and reached only if its tests use them"))
            #expect(try ProjectSetup.sampleFiles(options(cwd: root, path: "App/Cart"), exclude: [], package: "App/Cart").scope == "the 2 Swift files below App/Cart")
            #expect(try ProjectSetup.sampleFiles(options(cwd: root, files: ["App/Other.swift"]), exclude: [], package: "App/Cart").scope.hasSuffix("; 1 of them outside the package App/Cart, which the trials build and test: they are mutated only if they are built with it, and reached only if its tests use them"))
            #expect(try ProjectSetup.sampleFiles(options(cwd: root, files: ["App/Cart/Cart.swift"]), exclude: [], package: "App/Cart").scope == "the files given (1)")
            #expect(try ProjectSetup.sampleFiles(options(cwd: root, path: "."), exclude: [], package: "App/Cart") == ProjectSetup.Sample(files: [], scope: "the whole repository"))
            // A stop that has not been asked for changes nothing; an interrupt during the listing stops init as such
            var waiting = options(cwd: root, path: "App/Cart")
            waiting.stop = RunStop()
            #expect(try ProjectSetup.sampleFiles(waiting, exclude: []).files == ["App/Cart/Cart.swift", "App/Cart/Price.swift"])
            let stopped = RunStop()
            _ = stopped.stop(.interrupted)
            var interrupted = options(cwd: root, path: "App/Cart")
            interrupted.stop = stopped
            #expect {
                try ProjectSetup.sampleFiles(interrupted, exclude: [])
            } throws: { error in
                "\(error)".contains("interrupted while listing the files below App/Cart")
            }
            #expect {
                try ProjectSetup.sampleFiles(options(cwd: root), exclude: [], package: "AppTests")
            } throws: { error in
                "\(error)".contains("the package AppTests has no Swift file that a run would mutate") && "\(error)".contains("do not take the other packages")
            }

            // Started outside the root (init --root): the commands it suggests have --root, which takes the whole
            // repository, so the sample does too
            let outside = try ProjectSetup.sampleFiles(options(cwd: fm.temporaryDirectory), exclude: [], package: "App/Cart")
            #expect(!outside.narrowedToPackage && outside.files.isEmpty && outside.scope.hasPrefix("the whole repository"))

            // A test file outside the package, in a directory named like a test target, makes the package below it
            // test code for the run and for the sample alike: nothing to mutate, which stops init
            for (path, text) in [("IntegrationTests/Mock/Sources/Mock/Server.swift", "func serve() -> Int { 1 }"), ("IntegrationTests/LoginTests.swift", "import XCTest")] {
                let url = root.appendingPathComponent(path)
                try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try text.write(to: url, atomically: true, encoding: .utf8)
            }
            _ = runProcess("/usr/bin/git", ["-C", root.path, "add", "-A"])
            let listing = (runProcess("/usr/bin/git", ["-C", root.path, "ls-files", "-z", "*.swift"])?.output ?? "").split(separator: "\0").map(String.init)
            #expect(FileSelector.select(paths: listing) { try? String(contentsOf: root.appendingPathComponent($0), encoding: .utf8) }.narrowed(to: "IntegrationTests/Mock").included.isEmpty)
            #expect {
                try ProjectSetup.sampleFiles(options(cwd: root), exclude: [], package: "IntegrationTests/Mock")
            } throws: { error in
                "\(error)".contains("the package IntegrationTests/Mock has no Swift file that a run would mutate")
            }

            // A valid UTF-8 name that holds U+FFFD itself is an ordinary file
            let mark = root.appendingPathComponent("App/Cart/Mark\u{FFFD}.swift")
            try "func mark() -> Int { 1 }".write(to: mark, atomically: true, encoding: .utf8)
            _ = runProcess("/usr/bin/git", ["-C", root.path, "add", "-A"])
            #expect(try ProjectSetup.sampleFiles(options(cwd: root), exclude: [], package: "App/Cart").scope.hasPrefix("the 3 Swift files of the package App/Cart"))
            try fm.removeItem(at: mark)
            _ = runProcess("/usr/bin/git", ["-C", root.path, "add", "-A"])

            // A file that git knows but that is gone from the disk: left out of the files given and named; the
            // package, whose files the trials take themselves, stops init with what to do about it
            let gone = root.appendingPathComponent("App/Cart/Gone.swift")
            try "func gone() -> Int { 1 }".write(to: gone, atomically: true, encoding: .utf8)
            _ = runProcess("/usr/bin/git", ["-C", root.path, "add", "-A"])
            try fm.removeItem(at: gone)
            #expect(try ProjectSetup.sampleFiles(options(cwd: root, path: "App/Cart"), exclude: []) == ProjectSetup.Sample(files: ["App/Cart/Cart.swift", "App/Cart/Price.swift"], scope: "the 2 Swift files below App/Cart; 1 Swift file that git lists but that is not on disk left out (App/Cart/Gone.swift)"))
            #expect {
                try ProjectSetup.sampleFiles(options(cwd: root), exclude: [], package: "App/Cart")
            } throws: { error in
                "\(error)".contains("the package App/Cart has 1 Swift file that git lists but that is not on disk (App/Cart/Gone.swift)") && !"\(error)".contains("UTF-8")
            }
            // Up to three of them are all named; a fourth is only counted
            let more = ["Gone2", "Gone3", "Gone4"].map { root.appendingPathComponent("App/Cart/\($0).swift") }
            try "func gone() -> Int { 1 }".write(to: gone, atomically: true, encoding: .utf8)
            for file in more.prefix(2) { try "func gone() -> Int { 1 }".write(to: file, atomically: true, encoding: .utf8) }
            _ = runProcess("/usr/bin/git", ["-C", root.path, "add", "-A"])
            for file in [gone] + more.prefix(2) { try fm.removeItem(at: file) }
            let three = "3 Swift files that git lists but that are not on disk left out (App/Cart/Gone.swift, App/Cart/Gone2.swift, App/Cart/Gone3.swift)"
            #expect(try ProjectSetup.sampleFiles(options(cwd: root, path: "App/Cart"), exclude: []).scope == "the 2 Swift files below App/Cart; \(three)")
            #expect {
                try ProjectSetup.sampleFiles(options(cwd: root), exclude: [], package: "App/Cart")
            } throws: { error in
                "\(error)".contains("has 3 Swift files that git lists but that are not on disk (App/Cart/Gone.swift, App/Cart/Gone2.swift, App/Cart/Gone3.swift), which")
            }
            try "func gone() -> Int { 1 }".write(to: more[2], atomically: true, encoding: .utf8)
            _ = runProcess("/usr/bin/git", ["-C", root.path, "add", "App/Cart/Gone4.swift"])
            try fm.removeItem(at: more[2])
            #expect(try ProjectSetup.sampleFiles(options(cwd: root, path: "App/Cart"), exclude: []).scope.hasSuffix("4 Swift files that git lists but that are not on disk left out (App/Cart/Gone.swift, App/Cart/Gone2.swift, App/Cart/Gone3.swift, ...)"))
            #expect {
                try ProjectSetup.sampleFiles(options(cwd: root), exclude: [], package: "App/Cart")
            } throws: { error in
                "\(error)".contains("has 4 Swift files that git lists but that are not on disk (App/Cart/Gone.swift, App/Cart/Gone2.swift, App/Cart/Gone3.swift, ...), which")
            }
            _ = runProcess("/usr/bin/git", ["-C", root.path, "add", "-A"])

            // A file name that is not UTF-8 does not empty the listing: the files given to the trials leave it out and
            // count it; the package, whose files the trials take themselves, stops init (where the file system takes
            // such a name: APFS refuses it, ext4 takes it)
            let prefix: [UInt8] = Array((root.path + "/App/Cart/Caf").utf8)
            let suffix: [UInt8] = Array(".swift".utf8)
            var bytes: [UInt8] = prefix
            bytes.append(0xE9)
            bytes.append(contentsOf: suffix)
            bytes.append(0)
            let made = bytes.withUnsafeMutableBufferPointer { buffer in
                buffer.baseAddress!.withMemoryRebound(to: CChar.self, capacity: buffer.count) { creat($0, 0o644) }
            }
            #if os(Linux)
            // Linux file systems take any bytes but "/" and NUL in a name: the branch below must run there, since
            // macOS cannot reach it
            #expect(made >= 0)
            #endif
            if made >= 0 {
                close(made)
                _ = runProcess("/usr/bin/git", ["-C", root.path, "add", "-A"])
                #expect {
                    try ProjectSetup.sampleFiles(options(cwd: root), exclude: [], package: "App/Cart")
                } throws: { error in
                    "\(error)".contains("the package App/Cart has 1 Swift file whose name is not UTF-8")
                }
                #expect(try ProjectSetup.sampleFiles(options(cwd: root, path: "App/Cart"), exclude: []) == ProjectSetup.Sample(files: ["App/Cart/Cart.swift", "App/Cart/Price.swift"], scope: "the 2 Swift files below App/Cart; 1 Swift file whose name is not UTF-8 left out (init cannot name them to a run)"))
                _ = bytes.withUnsafeBufferPointer { buffer in buffer.baseAddress!.withMemoryRebound(to: CChar.self, capacity: buffer.count) { unlink($0) } }
                _ = runProcess("/usr/bin/git", ["-C", root.path, "add", "-A"])
            }

            // A directory whose name holds a pattern character is a literal path for git
            for (path, text) in [("Kits/Kit[v2]/Sources/Kit/Kit.swift", "func kit() -> Int { 1 }")] {
                let url = root.appendingPathComponent(path)
                try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try text.write(to: url, atomically: true, encoding: .utf8)
            }
            _ = runProcess("/usr/bin/git", ["-C", root.path, "add", "-A"])
            #expect(try ProjectSetup.sampleFiles(options(cwd: root), exclude: [], package: "Kits/Kit[v2]").scope.hasPrefix("the 1 Swift file of the package Kits/Kit[v2]"))
            #expect(try ProjectSetup.sampleFiles(options(cwd: root, path: "Kits/Kit[v2]"), exclude: []).files == ["Kits/Kit[v2]/Sources/Kit/Kit.swift"])

            // The trials choose with the same arguments: no --root when the sample is the package's
            let facts = ProjectSetup.Facts(container: ("package", "App/Cart"), scheme: "", destination: "platform=macOS", isSimulator: false)
            #expect(ProjectSetup.trialSelection(options(cwd: root), facts: facts, sample: package) == ["--package", "App/Cart"])
            #expect(ProjectSetup.trialSelection(options(cwd: root), facts: facts, sample: given) == ["--root", root.path, "--package", "App/Cart"])
        }
    }

    /// When git cannot list the package's files (here: no repository), init says so; it never reads the failure as a
    /// package without a file to mutate.
    @Test func aListingThatGitDidNotGiveIsNotAnEmptyPackage() throws {
        try withTemporaryDirectory { root in
            let file = root.appendingPathComponent("Packages/Shop/Sources/Shop/Cart.swift")
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try "func total() -> Int { 1 }".write(to: file, atomically: true, encoding: .utf8)
            let options = ProjectSetup.Options(root: root, configFile: root.appendingPathComponent("c.json"), executable: "x", cwd: root)
            // Only outside a repository (a temporary directory inside a checkout has the checkout's root instead)
            guard runProcess("/usr/bin/git", ["-C", root.path, "rev-parse", "--show-toplevel"])?.status != 0 else { return }
            #expect {
                try ProjectSetup.sampleFiles(options, exclude: [], package: "Packages/Shop")
            } throws: { error in
                let text = "\(error)"
                // git's own words follow, without the line break that ends them
                return text.contains("git ls-files could not list the files below Packages/Shop (it ended with status ") && !text.contains("has no Swift file")
                    && text.contains(" git said: fatal: ") && !text.hasSuffix("\n")
            }
        }
    }

    /// Workers are recommended only when the simulator's privacy settings could be given to another simulator; the
    /// worker simulators of a run get them (a permission dialog there stopped shared processes, and a nightly run with
    /// workers took 1944 s instead of less).
    @Test func workersAreRecommendedOnlyWhenThePrivacySettingsCanBeCopied() {
        var facts = Self.facts()
        let plain = Self.trial(seconds: 140)
        #expect(ProjectSetup.recommend(facts: facts, plain: plain, fast: nil, fastOptions: []).profiles["nightly"]?["workers"] as? Int == 4)
        facts.workerPrivacyProblem = "kTCCServiceCamera for com.example.app (not a service that simctl privacy can set)"
        let without = ProjectSetup.recommend(facts: facts, plain: plain, fast: nil, fastOptions: [])
        #expect(without.profiles["nightly"]?["workers"] == nil)
        #expect(without.reasons.contains { $0.hasPrefix("nightly.workers: one simulator") && $0.contains("kTCCServiceCamera") })
        // The rows of the TCC database: allowed is a grant, denied a revoke, other apps and other values are left
        let rows = "kTCCServiceAll|com.example.app|2\nkTCCServicePhotos|com.example.app|0\nkTCCServiceCamera|com.example.app|2\nkTCCServicePhotos|com.example.app|3\nkTCCServiceAll|com.other|2\n"
        let privacy = SimulatorWorkers.privacy(tccRows: rows, bundles: ["com.example.app"])
        #expect(privacy.actions == [["grant", "all", "com.example.app"], ["revoke", "photos", "com.example.app"]])
        #expect(privacy.notCopied == ["kTCCServiceCamera for com.example.app", "kTCCServicePhotos for com.example.app"])
    }

    /// The destination is written by the simulator's name and OS version, which other Macs can resolve, when that names
    /// the one simulator; runtimes with more after the version (`iOS-27-2-iPhone19-4`) are read too.
    @Test func theDestinationIsWrittenByNameWhenTheNameIsUnique() throws {
        let json = #"""
        {"devices": {
          "com.apple.CoreSimulator.SimRuntime.iOS-27-2-iPhone19-4": [
            {"udid": "AAAA", "name": "iPhone Duo", "state": "Booted", "isAvailable": true},
            {"udid": "BBBB", "name": "Twin", "state": "Shutdown", "isAvailable": true},
            {"udid": "CCCC", "name": "Twin", "state": "Shutdown", "isAvailable": true}],
          "com.apple.CoreSimulator.SimRuntime.iOS-26-5": [
            {"udid": "DDDD", "name": "iPhone Duo", "state": "Shutdown", "isAvailable": true}]
        }}
        """#
        let data = Data(json.utf8)
        #expect(SimulatorCheck.runtimeVersion("com.apple.CoreSimulator.SimRuntime.iOS-27-2-iPhone19-4") == "27.2")
        #expect(SimulatorCheck.runtimeVersion("com.apple.CoreSimulator.SimRuntime.iOS-18-0") == "18.0")
        #expect(SimulatorCheck.destinationByName(udid: "AAAA", simctlJSON: data) == "platform=iOS Simulator,name=iPhone Duo,OS=27.2")
        #expect(SimulatorCheck.destinationByName(udid: "DDDD", simctlJSON: data) == "platform=iOS Simulator,name=iPhone Duo,OS=26.5")
        #expect(SimulatorCheck.destinationByName(udid: "BBBB", simctlJSON: data) == nil)
        var facts = Self.facts()
        facts.fileDestination = "platform=iOS Simulator,name=iPhone Duo,OS=27.2"
        let recommendation = ProjectSetup.recommend(facts: facts, plain: Self.trial(seconds: 10), fast: nil, fastOptions: [])
        #expect(recommendation.run["destination"] as? String == "platform=iOS Simulator,name=iPhone Duo,OS=27.2")
    }

    /// --build-arg, --package-cache and --work-dir given to init are written into `run`, and the config file hands a
    /// value that starts with `-` to the parser as `--build-arg=<value>`; `~/` in a path is the home directory.
    @Test func buildArgumentsPackageCacheAndWorkDirAreWrittenAndRead() throws {
        var facts = Self.facts()
        facts.buildArguments = ["-quiet", "OTHER_SWIFT_FLAGS=-DCI"]
        facts.packageCache = "../SourcePackages"
        facts.workDir = ".build/mutation"
        let run = ProjectSetup.recommend(facts: facts, plain: Self.trial(seconds: 10), fast: nil, fastOptions: []).run
        #expect(run["buildArg"] as? [String] == ["-quiet", "OTHER_SWIFT_FLAGS=-DCI"] && run["packageCache"] as? String == "../SourcePackages" && run["workDir"] as? String == ".build/mutation")
        try withTemporaryDirectory { directory in
            let file = directory.appendingPathComponent("config.json")
            try #"{"run": {"buildArg": ["-quiet", "A=B"], "workDir": "~/w", "writeImpactMap": "~/Library/Caches/xcmutate/impact-App.json"}}"#.write(to: file, atomically: true, encoding: .utf8)
            let expansion = try RunProfile.expand(configAt: file, profile: nil, given: ["run"])
            let home = FileManager.default.homeDirectoryForCurrentUser.path
            #expect(expansion.arguments == ["--build-arg=-quiet", "--build-arg", "A=B", "--work-dir", home + "/w", "--write-impact-map", home + "/Library/Caches/xcmutate/impact-App.json"])
            #expect(try RunProfile.expand(configAt: file, profile: nil, given: ["run", "--build-arg=-x"]).overridden == ["buildArg"])
        }
    }

    /// A relative path in the config file is relative to the file's directory (the root), wherever the run is started:
    /// a run from a subdirectory used `App/.build`, and `../w` pointed elsewhere. init writes the paths given to it
    /// relative to that directory.
    @Test func relativePathsOfTheConfigFileAreRelativeToItsDirectory() throws {
        try withTemporaryDirectory { directory in
            let root = directory.appendingPathComponent("repo")
            try FileManager.default.createDirectory(at: root.appendingPathComponent("App"), withIntermediateDirectories: true)
            let file = root.appendingPathComponent("xcmutate.config.json")
            try #"{"run": {"workDir": ".build/mutation", "packageCache": "../SourcePackages", "scheme": "App"}, "profiles": {"nightly": {"writeImpactMap": "/abs/impact.json"}}}"#.write(to: file, atomically: true, encoding: .utf8)
            let expansion = try RunProfile.expand(configAt: file, profile: "nightly", given: ["run"])
            let base = file.deletingLastPathComponent().standardizedFileURL.path
            let parent = file.deletingLastPathComponent().deletingLastPathComponent().standardizedFileURL.path
            #expect(expansion.arguments == ["--package-cache", parent + "/SourcePackages", "--scheme", "App", "--work-dir", base + "/.build/mutation", "--write-impact-map", "/abs/impact.json"])
            // init started in App/ with --work-dir ../.build/m and --package-cache ../../cache
            var options = ProjectSetup.Options(root: root, configFile: file, executable: "x", cwd: root.appendingPathComponent("App"))
            options.workDir = "../.build/m"
            #expect(ProjectSetup.forFile("../.build/m", options) == ".build/m")
            #expect(ProjectSetup.forFile("../../cache", options) == "../cache")
            #expect(ProjectSetup.forFile(".", options) == "App")
            #expect(ProjectSetup.forFile("~/w", options) == "~/w" && ProjectSetup.forFile("/Volumes/w", options) == "/Volumes/w")
        }
        #expect(ProjectSetup.relativePath(from: "/a/b", to: "/a/b") == "." && ProjectSetup.relativePath(from: "/a/b", to: "/a/c/d") == "../c/d")
    }

    /// More workers than the Mac carries (one per four cores and eight GB) are said with `workersAboveMachine`: on a
    /// GitHub macOS runner with three cores and seven GB, two workers finished fewer mutants than one.
    @Test func workersAboveWhatTheMacCarriesAreSaid() throws {
        #expect(ProjectSetup.workersForMachine(cores: 3, memoryGB: 7) == 1)
        #expect(ProjectSetup.workersForMachine(cores: 12, memoryGB: 48) == 3)
        #expect(ProjectSetup.workersForMachine(cores: 16, memoryGB: 8) == 1)
        #expect(ProjectSetup.workersForMachine(cores: 64, memoryGB: 256) == 16)
        let runner = try #require(RunSession.workersAboveMachine(workers: 2, cores: 3, memoryGB: 7))
        #expect(runner.hasPrefix("2 workers on a Mac with 3 cores and 7 GB of memory, which carries 1"))
        #expect(runner.contains("longer than with one worker") && runner.contains("The verdicts are not affected."))
        #expect(RunSession.workersAboveMachine(workers: 1, cores: 3, memoryGB: 7) == nil)
        #expect(RunSession.workersAboveMachine(workers: 2, cores: 12, memoryGB: 48) == nil)
        #expect(RunSession.workersAboveMachine(workers: 3, cores: 12, memoryGB: 48) == nil)
        #expect(RunSession.workersAboveMachine(workers: 4, cores: 12, memoryGB: 48)?.contains("longer than with 3 workers") == true)
        // Memory counts as much as cores
        #expect(RunSession.workersAboveMachine(workers: 2, cores: 16, memoryGB: 8) != nil)
        // init keeps its limit of four
        var facts = Self.facts()
        facts.cores = 64
        facts.memoryGB = 256
        let plain = Self.trial(seconds: 10)
        #expect(ProjectSetup.recommend(facts: facts, plain: plain, fast: nil, fastOptions: []).profiles["nightly"]?["workers"] as? Int == 4)
    }

    /// --workers with a simulator destination by name that does not name one simulator on this Mac stops the run
    /// before the build; it used to be taken for a Mac, and the workers shared one simulator.
    @Test func workersRefuseASimulatorNameThatIsNotOneSimulator() {
        let json = Data(#"""
        {"devices": {
          "com.apple.CoreSimulator.SimRuntime.iOS-27-2": [
            {"udid": "BBBB", "name": "Twin", "state": "Booted", "isAvailable": true},
            {"udid": "CCCC", "name": "Twin", "state": "Shutdown", "isAvailable": true},
            {"udid": "DDDD", "name": "Solo", "state": "Booted", "isAvailable": true}]
        }}
        """#.utf8)
        #expect(SimulatorCheck.workersRefusal(forDestination: "platform=iOS Simulator,name=Solo,OS=27.2", simctlJSON: json) == nil)
        #expect(SimulatorCheck.workersRefusal(forDestination: "platform=iOS Simulator,name=Twin,OS=27.2", simctlJSON: json)?.contains("names 2 simulators on this Mac (BBBB Booted, CCCC Shutdown)") == true)
        #expect(SimulatorCheck.workersRefusal(forDestination: "platform=iOS Simulator,name=Other", simctlJSON: json)?.contains("names no simulator") == true)
        #expect(SimulatorCheck.workersRefusal(forDestination: "platform=iOS Simulator,name=Solo,OS=26.0", simctlJSON: json)?.contains("names no simulator") == true)
        #expect(SimulatorCheck.workersRefusal(forDestination: "platform=macOS", simctlJSON: json) == nil)
        #expect(SimulatorCheck.workersRefusal(forDestination: "id=EEEE", simctlJSON: json) == nil)
    }

    /// The impact map is never written into what git tracks (it made the working tree dirty, and the next map was
    /// filed under a commit that did not hold it), nor into a work directory (`clean` removes those); two checkouts
    /// with the same name get maps of their own.
    @Test func theImpactMapIsWrittenOutsideWhatGitTracks() {
        let root = URL(fileURLWithPath: "/repos/App")
        #expect(ProjectSetup.impactMapPath(root: root) { $0.hasPrefix(".build/") }.path == ".build/xcmutate/impact.json")
        let home = ProjectSetup.impactMapPath(root: root) { _ in false }.path
        #expect(home.hasPrefix("~/Library/Caches/xcmutate/impact-App-") && home.hasSuffix(".json"))
        #expect(home != ProjectSetup.impactMapPath(root: URL(fileURLWithPath: "/other/App")) { _ in false }.path)
        let nightly = ProjectSetup.recommend(facts: Self.facts(), plain: Self.trial(seconds: 10), fast: nil, fastOptions: [], reach: Self.trial(seconds: 5)).profiles["nightly"]
        #expect(nightly?["writeImpactMap"] as? String == ".build/xcmutate/impact.json")
    }

    /// A full disk is said as such, and a failed init removes what it built and keeps only its logs; the lock files
    /// that xcodebuild leaves in the temporary directory for a DerivedData directory are found by its path alone.
    @Test func aFullDiskIsSaidAndWhatInitLeftIsRemoved() throws {
        #expect(ProjectSetup.saysDiskFull("error: unable to write file: No space left on device"))
        #expect(!ProjectSetup.saysDiskFull("Test Suite 'All tests' failed"))
        // In the output of a trial only the lines that report errors count: a test may print anything
        let trial = "Test Case 'StorageTests.testFullDisk' started\nsimulated: No space left on device\nTest Case passed\n"
        #expect(!ProjectSetup.saysDiskFull(trial, errorLinesOnly: true))
        #expect(ProjectSetup.saysDiskFull(trial + "xcodebuild: error: failed to write: No space left on device\n", errorLinesOnly: true))
        #expect(ProjectSetup.saysDiskFull("xcmutate: the work copy could not be made: ENOSPC\n", errorLinesOnly: true))
        #expect(!ProjectSetup.saysDiskFull("error: the cart is out of space\n", errorLinesOnly: true))
        try withTemporaryDirectory { temporary in
            // The lock files are looked for in `temporary`, not in the temporary directory of the machine
            try PackageLockFiles.$directoryForTests.withValue(temporary) {
                try withTemporaryDirectory { work in
                    let fm = FileManager.default
                    try fm.createDirectory(at: work.appendingPathComponent("DerivedData/Build"), withIntermediateDirectories: true)
                    try "log".write(to: work.appendingPathComponent("build.log"), atomically: true, encoding: .utf8)
                    try "{}".write(to: work.appendingPathComponent("plain.json"), atomically: true, encoding: .utf8)
                    try fm.createDirectory(at: work.appendingPathComponent("plain-logs"), withIntermediateDirectories: true)
                    let prefix = (CanonicalPath.of(work) + "/DerivedData/SourcePackages").replacingOccurrences(of: "/", with: "_") + "_"
                    let lockFiles = [prefix + "Package.resolved.lock", prefix + "workspace-state.json.lock"]
                    for name in lockFiles + ["other.lock"] { try Data().write(to: temporary.appendingPathComponent(name)) }
                    ProjectSetup.cleanUp(work, keepLogs: true)
                    #expect(try fm.contentsOfDirectory(atPath: work.path).sorted() == ["build.log", "plain-logs"])
                    #expect(try fm.contentsOfDirectory(atPath: temporary.path) == ["other.lock"])
                    ProjectSetup.cleanUp(work, keepLogs: false)
                    #expect(!fm.fileExists(atPath: work.path))
                }
            }
        }
        let derivedData = URL(fileURLWithPath: "/work/w/DerivedData")
        let names = ["_work_w_DerivedData_SourcePackages_Package.resolved.lock", "_work_w_DerivedData_SourcePackages_workspace-state.json.lock",
                     "_work_w2_DerivedData_SourcePackages_Package.resolved.lock", "_work_w_DerivedData_SourcePackages_Package.resolved", "other.lock"]
        #expect(PackageLockFiles.names(derivedData: derivedData, among: names) == Array(names.prefix(2)))
        // Below the location that `xcodebuild -list` is given (IDECustomDerivedDataLocation)
        let listed = ["_work_l_App-abc_SourcePackages_workspace-state.json.lock", "_work_l2_App-abc_SourcePackages_workspace-state.json.lock", "_work_l_App-abc_other.lock"]
        #expect(PackageLockFiles.names(under: URL(fileURLWithPath: "/work/l"), among: listed) == [listed[0]])
        // At the end of a run: the names made from the paths, without listing the temporary directory
        try withTemporaryDirectory { work in
            let fm = FileManager.default
            let derivedData = work.appendingPathComponent("DerivedData")
            let packages = derivedData.appendingPathComponent("SourcePackages")
            try fm.createDirectory(at: packages.appendingPathComponent("artifacts/sdk/Analytics/Analytics.xcframework/ios"), withIntermediateDirectories: true)
            try fm.createDirectory(at: packages.appendingPathComponent("registry/downloads/scope/name"), withIntermediateDirectories: true)
            try "".write(to: packages.appendingPathComponent("artifacts/sdk/Analytics.zip"), atomically: true, encoding: .utf8)
            #expect(PackageLockFiles.entryPaths(in: packages.appendingPathComponent("artifacts"))
                == ["sdk", "sdk/Analytics", "sdk/Analytics.zip", "sdk/Analytics/Analytics.xcframework"])
            let prefix = (CanonicalPath.of(derivedData) + "/SourcePackages").replacingOccurrences(of: "/", with: "_") + "_"
            let known = PackageLockFiles.knownNames(derivedData: derivedData)
            #expect(Set(["Package.resolved.lock", "workspace-state.json.lock", "artifacts_sdk.lock", "artifacts_sdk_Analytics.lock",
                         "artifacts_sdk_Analytics.zip.lock", "registry_downloads_scope_name.lock"].map { prefix + $0 }).isSubset(of: Set(known)))
            #expect(known.allSatisfy { $0.hasSuffix(".lock") && !$0.contains("/") })
            // Removed from the temporary directory; the lock file of another directory stays
            let own = fm.temporaryDirectory.appendingPathComponent(prefix + "artifacts_sdk_Analytics.lock")
            let other = fm.temporaryDirectory.appendingPathComponent(prefix.replacingOccurrences(of: "_DerivedData_", with: "_DerivedData2_") + "Package.resolved.lock")
            for file in [own, other] { try "".write(to: file, atomically: true, encoding: .utf8) }
            defer { try? fm.removeItem(at: other) }
            PackageLockFiles.removeKnown(derivedData: derivedData)
            #expect(!fm.fileExists(atPath: own.path) && fm.fileExists(atPath: other.path))
        }
    }

    /// A discovery build that fails names the phase, the container, scheme and destination, shows the error lines of
    /// the log, and says what to do when the cause is known (a destination that names no device, a missing file).
    @Test func aFailedDiscoveryBuildNamesWhatWasBuiltAndTheNextStep() {
        var facts = Self.facts()
        facts.destination = "platform=iOS Simulator,name=iPhone Nope"
        let destination = ProjectSetup.buildFailure(log: "xcodebuild: error: Unable to find a destination matching the provided destination specifier:\n\t\t{ platform:iOS Simulator, name:iPhone Nope }\n",
                                                   logPath: "/w/build.log", facts: facts)
        #expect("\(ProjectSetup.Failure(phase: "build", destination))".hasPrefix("[build] build-for-testing of the project App.xcodeproj, scheme App, destination platform=iOS Simulator,name=iPhone Nope failed"))
        #expect(destination.contains("names no device that xcodebuild finds") && destination.contains("xcrun simctl list devices available") && destination.hasSuffix("log: /w/build.log"))
        let missing = ProjectSetup.buildFailure(log: "/r/App/Generated.swift: error: Build input file cannot be found: '/r/App/Generated.swift'\n", logPath: "/w/build.log", facts: Self.facts())
        #expect(missing.contains("A file was not found: /r/App/Generated.swift") && missing.contains("missing in the checkout too") && missing.contains("--prepare"))
        let silent = ProjectSetup.buildFailure(log: "PhaseScriptExecution Lint\n** TEST BUILD FAILED **\n", logPath: "/w/build.log", facts: Self.facts())
        #expect(silent.contains("the log names no error") && silent.contains("** TEST BUILD FAILED **"))
        // With --prepare the build ran in a copy after the command: the file is the command's to create
        var prepared = Self.facts()
        prepared.prepare = "./generate.sh"
        let inCopy = ProjectSetup.buildFailure(log: "/r/App/Generated.swift: error: Build input file cannot be found: '/r/App/Generated.swift'\n", logPath: "/w/build.log", facts: prepared)
        #expect(inCopy.contains("This build runs in a copy of the project after the --prepare command") && inCopy.contains("missing in the copy after the --prepare command. Make the command create it"))
        #expect(!inCopy.contains("in the checkout"))
        // #185: --package with a workspace beside Package.swift: the build ran in a copy without it, and no command
        // created anything there
        var package = ProjectSetup.Facts(container: ("package", "."), scheme: "Pkg", destination: "platform=macOS", isSimulator: false)
        package.removedBesidePackage = ["Pkg.xcworkspace"]
        let withoutWorkspace = ProjectSetup.buildFailure(log: "/r/Sources/Generated.swift: error: Build input file cannot be found: '/r/Sources/Generated.swift'\n", logPath: "/w/build.log", facts: package)
        #expect(withoutWorkspace.contains("This build runs in a copy of the project, without Pkg.xcworkspace beside Package.swift (xcodebuild would build those instead of the package), as the trials do"))
        #expect(withoutWorkspace.contains("The file is missing in the copy, which leaves out what git ignores") && withoutWorkspace.contains("give init --prepare '<command>'"))
        #expect(!withoutWorkspace.contains("in the checkout") && !withoutWorkspace.contains("after the --prepare command"))
        package.prepare = "./generate.sh"
        #expect(ProjectSetup.buildFailure(log: "", logPath: "/w/build.log", facts: package).contains("This build runs in a copy of the project after the --prepare command, without Pkg.xcworkspace beside Package.swift"))
        // #174: package macros that xcodebuild was not allowed to use: the option, given to init, which writes it into `run`
        let macros = ProjectSetup.buildFailure(log: Self.untrustedMacrosLog, logPath: "/w/build.log", facts: Self.facts())
        #expect(macros.contains("Macro “CasePathsMacros” from package “swift-case-paths” must be enabled before it can be used"))
        #expect(macros.contains("refuses the macros of Swift packages that have not been trusted") && macros.contains("trusts every macro"))
        #expect(macros.contains("Give init --build-arg=-skipMacroValidation") && macros.contains("`run.buildArg`") && macros.hasSuffix("log: /w/build.log"))
        // With the compiler's errors in the code that uses the macros (a plugin "not found"): the macros first, not a missing file
        let withCompiler = ProjectSetup.buildFailure(log: Self.untrustedMacrosWithCompilerErrorsLog, logPath: "/w/build.log", facts: Self.facts())
        #expect(withCompiler.contains("Give init --build-arg=-skipMacroValidation") && !withCompiler.contains("A file was not found"))
        #expect(withCompiler.components(separatedBy: "\n")[1].contains("must be enabled before it can be used"))
        // Without macros, a missing file is named before another known cause (here signing), which may follow from it
        let missingAndSigning = ProjectSetup.buildFailure(log: "/r/App/Generated.swift: error: Build input file cannot be found: '/r/App/Generated.swift'\nerror: Code Signing Error: no profile\n",
                                                          logPath: "/w/build.log", facts: Self.facts())
        #expect(missingAndSigning.contains("A file was not found: /r/App/Generated.swift") && !missingAndSigning.contains("Code signing failed"))
    }

    /// The lines of a build that stopped at untrusted package macros, as xcodebuild 26 prints them (#174).
    static let untrustedMacrosLog = """
        /w/SourcePackages/checkouts/swift-case-paths/Package@swift-6.1.swift:PACKAGE-TARGET:CasePathsMacros: error: Macro “CasePathsMacros” from package “swift-case-paths” must be enabled before it can be used
        /w/SourcePackages/checkouts/swift-perception/Package.swift:PACKAGE-TARGET:PerceptionMacros: error: Macro “PerceptionMacros” from package “swift-perception” must be enabled before it can be used
        ** TEST BUILD FAILED **

        """

    /// The same, with errors of the compiler in a file that uses one of the macros after more than five other errors.
    static let untrustedMacrosWithCompilerErrorsLog = (1...6).map { "/w/App/Feature\($0).swift:3:2: error: external macro implementation type 'CasePathsMacros.CasePathableMacro' could not be found for macro 'CasePathable()'; plugin for module 'CasePathsMacros' not found\n" }.joined()
        + untrustedMacrosLog

    /// #136: with --prepare, the discovery build builds a copy of the project after the command, as the trials do:
    /// a file that git ignores and that the command creates is there, the command gets the original directory, and the
    /// checkout is not touched. A command that fails stops init with its log.
    @Test func theDiscoveryBuildWithPrepareBuildsACopyAfterTheCommand() throws {
        try withTemporaryDirectory { directory in
            let root = directory.appendingPathComponent("repo")
            try FileManager.default.createDirectory(at: root.appendingPathComponent("App"), withIntermediateDirectories: true)
            try "Generated.swift\n".write(to: root.appendingPathComponent(".gitignore"), atomically: true, encoding: .utf8)
            try "let a = 1\n".write(to: root.appendingPathComponent("App/A.swift"), atomically: true, encoding: .utf8)
            try "local\n".write(to: root.appendingPathComponent("Local.txt"), atomically: true, encoding: .utf8)
            for arguments in [["init", "-q", "-b", "main"], ["add", "-A"], ["-c", "user.name=t", "-c", "user.email=t@example.invalid", "commit", "-qm", "base"]] {
                #expect(try Subprocess.capture(["/usr/bin/git", "-C", root.path] + arguments, interruptedBy: nil).status == 0)
            }
            let options = ProjectSetup.Options(root: root, configFile: root.appendingPathComponent("xcmutate.yml"), executable: "x", cwd: root)
            let work = directory.appendingPathComponent("work")
            let layout = try ProjectSetup.preparedCopy(options, command: #"echo "let g = 1" > App/Generated.swift && cp "$XCMUTATE_ORIGINAL_ROOT/Local.txt" Copied.txt"#, directory: work)
            let copy = layout.rootInCopy
            #expect(FileManager.default.fileExists(atPath: copy.appendingPathComponent("App/Generated.swift").path))
            #expect((try? String(contentsOf: copy.appendingPathComponent("Copied.txt"), encoding: .utf8)) == "local\n")
            #expect(FileManager.default.fileExists(atPath: copy.appendingPathComponent("App/A.swift").path))
            #expect(copy.path.hasPrefix(work.path))
            // The checkout is as it was
            #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("App/Generated.swift").path))
            #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("Copied.txt").path))
            // The whole work directory of init is left out of the copy, when it is inside the tree too (#651)
            let inTree = root.appendingPathComponent(".build/xcm")
            try FileManager.default.createDirectory(at: inTree.appendingPathComponent("src"), withIntermediateDirectories: true)
            try "earlier\n".write(to: inTree.appendingPathComponent("src/Earlier.swift"), atomically: true, encoding: .utf8)
            let inTreeLayout = try ProjectSetup.preparedCopy(options, command: nil, directory: inTree.appendingPathComponent("init-1"), workDirectory: inTree)
            #expect(FileManager.default.fileExists(atPath: inTreeLayout.rootInCopy.appendingPathComponent("App/A.swift").path))
            #expect(!FileManager.default.fileExists(atPath: inTreeLayout.rootInCopy.appendingPathComponent(".build/xcm").path))
            try FileManager.default.removeItem(at: root.appendingPathComponent(".build"))
            // With --root below the top, --work-dir is checked against the top, which the copies are made of
            try FileManager.default.createDirectory(at: root.appendingPathComponent(".build/xcm"), withIntermediateDirectories: true)
            try "tracked\n".write(to: root.appendingPathComponent(".build/xcm/config.txt"), atomically: true, encoding: .utf8)
            #expect(try Subprocess.capture(["/usr/bin/git", "-C", root.path, "add", "-f", ".build/xcm/config.txt"], interruptedBy: nil).status == 0)
            var nested = ProjectSetup.Options(root: root.appendingPathComponent("App"), configFile: root.appendingPathComponent("App/xcmutate.yml"), executable: "x",
                                              cwd: root.appendingPathComponent("App"))
            nested.workDir = "../.build/xcm"
            #expect(ProjectSetup.workDirectoryRefusal(nested)?.description.contains("git tracks files inside the directory (.build/xcm/config.txt)") == true)
            nested.workDir = "../.build/xcm2"
            #expect(ProjectSetup.workDirectoryRefusal(nested) == nil)
            // The top that git printed, only when it printed one
            #expect(ProjectSetup.topLevel(status: 0, output: "/r/top\n")?.path == "/r/top")
            #expect(ProjectSetup.topLevel(status: 0, output: "\n") == nil)
            #expect(ProjectSetup.topLevel(status: 128, output: "/r/top\n") == nil)
            nested.workDir = "../tools/xcm"
            #expect(ProjectSetup.workDirectoryRefusal(nested)?.description.contains("git does not ignore it") == true)
            #expect(try Subprocess.capture(["/usr/bin/git", "-C", root.path, "rm", "-q", "--cached", ".build/xcm/config.txt"], interruptedBy: nil).status == 0)
            try FileManager.default.removeItem(at: root.appendingPathComponent(".build"))
            // Without a command, only the copy
            let plainCopy = try ProjectSetup.preparedCopy(options, command: nil, directory: directory.appendingPathComponent("work-plain"))
            #expect(FileManager.default.fileExists(atPath: plainCopy.rootInCopy.appendingPathComponent("App/A.swift").path))
            #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent("work-plain/discovery-prepare.log").path))
            // A root below the top of the repository: the command runs in the root inside the copy, as in the trials
            let ios = root.appendingPathComponent("App")
            let sub = ProjectSetup.Options(root: ios, configFile: ios.appendingPathComponent("xcmutate.yml"), executable: "x", cwd: ios)
            let subLayout = try ProjectSetup.preparedCopy(sub, command: #"pwd -P > here.txt; ls "$XCMUTATE_ORIGINAL_ROOT" > original.txt"#, directory: directory.appendingPathComponent("work-sub"))
            let subCopy = subLayout.rootInCopy
            #expect(subCopy.lastPathComponent == "App" && FileManager.default.fileExists(atPath: subCopy.appendingPathComponent("A.swift").path))
            #expect((try? String(contentsOf: subCopy.appendingPathComponent("here.txt"), encoding: .utf8))?.hasSuffix("/App\n") == true)
            #expect((try? String(contentsOf: subCopy.appendingPathComponent("original.txt"), encoding: .utf8)) == "A.swift\n")
            // An absolute path anywhere in the repository leads into the copy, also with a root below its top; others stay
            #expect(ProjectSetup.inCopy(root.path + "/App.xcodeproj", layout: layout) == copy.path + "/App.xcodeproj")
            #expect(ProjectSetup.inCopy(root.path + "/Shared.xcworkspace", layout: subLayout) == subLayout.sourceDirectory.path + "/Shared.xcworkspace")
            #expect(ProjectSetup.inCopy("App.xcodeproj", layout: layout) == "App.xcodeproj")
            // Spelled through a symbolic link or with `..`
            let link = directory.appendingPathComponent("link")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: root)
            #expect(ProjectSetup.inCopy(link.path + "/App.xcodeproj", layout: layout) == copy.path + "/App.xcodeproj")
            #expect(ProjectSetup.inCopy(root.path + "/App/../App.xcodeproj", layout: layout) == copy.path + "/App.xcodeproj")
            #expect(ProjectSetup.inCopy("/elsewhere/App.xcodeproj", layout: layout) == "/elsewhere/App.xcodeproj")
            do {
                _ = try ProjectSetup.preparedCopy(options, command: "echo cannot generate; exit 3", directory: work)
                Issue.record("a failing --prepare command did not stop init")
            } catch {
                let text = "\(error)"
                #expect(text.hasPrefix("[prepare] the --prepare command failed with status 3 in the copy of the project for the discovery build"))
                #expect(text.contains("cannot generate") && text.contains("discovery-prepare.log"))
                // The copy is removed; the log stays
                #expect(!FileManager.default.fileExists(atPath: work.appendingPathComponent("discovery").path))
                #expect(FileManager.default.fileExists(atPath: work.appendingPathComponent("discovery-prepare.log").path))
            }
        }
    }

    /// A trial that stops names its phase and the stage of the run, shows what the run said with the logs that init
    /// kept, and gives the next step: --prepare for a file missing in the copy, the state of the simulator for a
    /// baseline that fails only on the trial's simulator.
    @Test func aTrialThatStopsNamesItsStageAndTheNextStep() {
        let work = "/w/xcmutate-init-1"
        let output = """
            xcmutate: building for testing...
            xcmutate: stopped: [build] build-for-testing fails without any of the suspected mutants: the project (product code or tests) does not build as it is:
                /src/App/Stamp.swift: error: Build input file cannot be found: '/src/App/Stamp.swift'
                  A file was not found: /src/App/Stamp.swift: error: Build input file cannot be found
                  Create them with --prepare, which runs in the copy of --root
              log: \(work)/work-plain/logs/build-base.log
            xcmutate: work directory \(work)/work-plain: 90.6 MB, kept for the next run
            """
        var trial = ProjectSetup.Trial(exitCode: 2)
        trial.stopped = ProjectSetup.stoppedMessage(inOutput: output)
        #expect(trial.stopped?.hasPrefix("[build] build-for-testing fails") == true && trial.stopped?.hasSuffix("log: \(work)/work-plain/logs/build-base.log") == true)
        let build = "\(ProjectSetup.trialFailure(trial, name: "trial 1 (one process per mutant)", facts: Self.facts(), trialDestination: "id=TRIAL", simulator: "iPhone 17", output: output, outputPath: "\(work)/plain.log"))"
        #expect(build.hasPrefix("[trial 1 (one process per mutant): build] the trial run (scheme App, a new simulator like iPhone 17 (id=TRIAL), made by init) stopped with exit code 2"))
        #expect(build.contains("Run init again with --prepare") && build.contains("give later runs the same --prepare") && !build.contains("as `prepare`") && build.hasSuffix("output of the trial: \(work)/plain.log"))
        var baseline = ProjectSetup.Trial(exitCode: 6)
        baseline.stopped = "[baseline] tests fail with all mutants off (status 65)\n    AppTests.CartTests/testTotal\n  log: \(work)/plain-logs/baseline.log"
        let failed = "\(ProjectSetup.trialFailure(baseline, name: "trial 1 (one process per mutant)", facts: Self.facts(), trialDestination: "id=TRIAL", simulator: "iPhone 17", output: "", outputPath: "p.log"))"
        #expect(failed.hasPrefix("[trial 1 (one process per mutant): baseline]") && failed.contains("AppTests.CartTests/testTotal") && failed.contains("may depend on the state of that simulator"))
        // The way to leave the failing tests out, and the environment that xcodebuild gives the tests
        #expect(failed.contains("leave them out with --skip-testing <target>/<class>") && failed.contains("TEST_RUNNER_CI=1 gives them CI=1"))
        // A selection that matched no test: the values to correct, not failing tests
        var empty = ProjectSetup.Trial(exitCode: 6)
        empty.stopped = "[baseline] no tests ran (check --only-testing / --select-tests / the test plan: the selection matched no test)\n    --only-testing AppTests/Nope selected no test: no suite Nope of AppTests ran in the baseline"
        var filtered = Self.facts(simulator: false)
        filtered.onlyTesting = ["AppTests/Nope"]
        let none = "\(ProjectSetup.trialFailure(empty, name: "trial 1 (one process per mutant)", facts: filtered, trialDestination: "platform=macOS", simulator: nil, output: "", outputPath: "p.log"))"
        #expect(none.contains("--only-testing AppTests/Nope selected no test") && none.contains("The values given to init (--only-testing AppTests/Nope) may select no test"))
        #expect(!none.contains("Fix the failing tests"))
        // No value given to init: the test plan or the targets, not values that the user did not give
        var noTests = ProjectSetup.Trial(exitCode: 6)
        noTests.stopped = "[baseline] no tests ran (check --only-testing / --select-tests / the test plan: the selection matched no test)"
        var plainFacts = Self.facts(simulator: false)
        plainFacts.unitTargets = ["AppTests"]
        let unfiltered = "\(ProjectSetup.trialFailure(noTests, name: "trial 1 (one process per mutant)", facts: plainFacts, trialDestination: "platform=macOS", simulator: nil, output: "", outputPath: "p.log"))"
        #expect(unfiltered.contains("The trial ran no test of the unit-test targets (AppTests). The test plan"))
        #expect(!unfiltered.contains("Correct the values") && !unfiltered.contains("Fix the failing tests"))
        // Values given, but none of them named by the run: they may be the cause, among others, and are not said to be wrong
        plainFacts.skipTesting = ["AppTests/CartTests"]
        let skipped = "\(ProjectSetup.trialFailure(noTests, name: "trial 1 (one process per mutant)", facts: plainFacts, trialDestination: "platform=macOS", simulator: nil, output: "", outputPath: "p.log"))"
        #expect(skipped.contains("The values given to init (--skip-testing AppTests/CartTests) may select no test (the run names above those it could tell), or the test plan"))
        #expect(!skipped.contains("Correct the values"))
        // A value that init passed itself (a unit-test target beside UI test targets) is not the user's to correct
        var chosen = ProjectSetup.Trial(exitCode: 6)
        chosen.stopped = noTests.stopped! + "\n    --only-testing AppTests selected no test: no test of AppTests ran in the baseline"
        let byInit = "\(ProjectSetup.trialFailure(chosen, name: "trial 1 (one process per mutant)", facts: Self.facts(simulator: false), trialDestination: "platform=macOS", simulator: nil, output: "", outputPath: "p.log"))"
        #expect(!byInit.contains("values given to init") && byInit.contains("The test plan or the scheme may leave every test out"))
        // A package under swift test has no test plan or scheme to blame
        var package = Self.facts(simulator: false)
        package.runner = .swiftpm
        package.unitTargets = ["LibTests"]
        let packaged = "\(ProjectSetup.trialFailure(noTests, name: "trial 1 (one process per mutant)", facts: package, trialDestination: "platform=macOS", simulator: nil, output: "", outputPath: "p.log"))"
        #expect(packaged.contains("The trial ran no test of the unit-test targets (LibTests). The targets hold no test") && !packaged.contains("scheme may leave"))
        package.unitTargets = []
        let unnamed = "\(ProjectSetup.trialFailure(noTests, name: "trial 1 (one process per mutant)", facts: package, trialDestination: "platform=macOS", simulator: nil, output: "", outputPath: "p.log"))"
        #expect(unnamed.contains("The trial ran no test. The targets hold no test") && !unnamed.contains("()"))
        // How to list the tests, for each runner (#167)
        #expect(unnamed.contains("`swift test list` shows the tests that SwiftPM finds") && !unnamed.contains("xcodebuild"))
        #expect(unfiltered.contains("`xcodebuild test -enumerate-tests`, with the scheme App and a destination, lists the tests"))
        // A failing baseline under swift test: no word on xcodebuild's environment, which swift test does not filter (#167)
        var failing = ProjectSetup.Trial(exitCode: 6)
        failing.stopped = "[baseline] tests fail with all mutants off (status 1)\n    LibTests.CartTests/testTotal"
        let packageFailed = "\(ProjectSetup.trialFailure(failing, name: "trial 1 (one process per mutant)", facts: package, trialDestination: "platform=macOS", simulator: nil, output: "", outputPath: "p.log"))"
        #expect(packageFailed.contains("Fix the failing tests") && !packageFailed.contains("TEST_RUNNER_") && !packageFailed.contains("xcodebuild"))
        // No message from the run: the end of its output
        let other = "\(ProjectSetup.trialFailure(ProjectSetup.Trial(exitCode: 64), name: "trial 1 (one process per mutant)", facts: Self.facts(simulator: false), trialDestination: "platform=macOS", simulator: nil, output: "Error: Unknown option '--nope'\n", outputPath: "p.log"))"
        #expect(other.hasPrefix("[trial 1 (one process per mutant)] the trial run (scheme App, destination platform=macOS) stopped with exit code 64. The last lines of its output:\n    Error: Unknown option '--nope'"))
        #expect("\(ProjectSetup.Failure(phase: "discovery", "x"))" == "[discovery] x")
    }

    /// A long message of a run that stopped (a baseline failure whose assertion prints a whole expanded macro, #181) is
    /// cut around the lines that say what differed, not after its first 40 lines: the start of each failure, the lines
    /// marked `+` / `−` with one line around them, the notes about options and the path of the log are kept, and each gap
    /// says how many lines it left out.
    @Test func aLongStoppedMessageKeepsTheDifferingLinesAndTheLog() throws {
        let work = "/w/xcmutate-init-2"
        // The failures as the run writes them: further lines of a message after six spaces. Lines of the messages that
        // look like the run's own (`key: value`, a list of `dump()`) do not take the room of the differing lines
        let context = (1...60).map { "  value\($0): \($0)" }
        let expansion = (["failed - Expanded output (+) differed from expected output (−). Difference: …", "", "struct Expanded {"] + context
            + ["  case .alert:", "−   return .alert(store.scope(\\.alert))", "+   return .alert(store._scope(\\.alert))", "  case .settings:"]
            + context + ["}"]).joined(separator: "\n")
        let snapshot = (["failed - Snapshot does not match reference."] + context + ["−Hello", "+World"] + context).joined(separator: "\n")
        let dumped = (["XCTAssertEqual failed"] + (1...30).flatMap { ["- item \($0)", "  log: [\($0)]"] }).joined(separator: "\n")
        let failures = RunSession.failureLines([
            TestSummary.Failure(test: "MacroTests/testExpansion()", message: expansion),
            TestSummary.Failure(test: "AppTests/`adds two numbers`()", message: dumped),
            TestSummary.Failure(test: "testFree()", message: snapshot),
            TestSummary.Failure(test: "AppTests (4242) encountered an error", message: "the host ended unexpectedly"),
        ])
        #expect(failures.hasPrefix("\n    MacroTests/testExpansion(): failed - Expanded output") && failures.contains("\n      struct Expanded {\n        value1: 1\n"))
        #expect(failures.contains("\n      −Hello\n      +World\n") && failures.contains("Difference: …\n\n      struct"))
        let output = ["xcmutate: running the tests without mutants...",
                      "xcmutate: stopped: \(RunError.stage("baseline", "tests fail with all mutants off (status 65)" + failures + "\n    --only-testing MacroTests/Nope selected no test: no suite Nope of MacroTests ran in the baseline", log: "\(work)/work-plain/logs/baseline.log"))",
                      "xcmutate: work directory \(work)/work-plain: 1.2 GB, kept for the next run"].joined(separator: "\n")
        let message = try #require(ProjectSetup.stoppedMessage(inOutput: output))
        let lines = message.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        #expect(lines.first == "[baseline] tests fail with all mutants off (status 65)")
        #expect(lines.count < 60)
        // The differing lines and the line around them, the start of each failure, the note and the log
        for kept in ["    MacroTests/testExpansion(): failed - Expanded output (+) differed", "      struct Expanded {", "        case .alert:",
                     "      −   return .alert(store.scope(", "      +   return .alert(store._scope(", "        case .settings:",
                     "    AppTests/`adds two numbers`(): XCTAssertEqual failed", "    testFree(): failed - Snapshot", "      −Hello", "      +World",
                     "    AppTests (4242) encountered an error", "    --only-testing MacroTests/Nope selected no test"] {
            #expect(lines.contains { $0.hasPrefix(kept) }, "\(kept)")
        }
        #expect(message.hasSuffix("\n  log: \(work)/work-plain/logs/baseline.log"))
        // Each gap is counted, and the counts add up to what the note says was left out
        let gaps = lines.compactMap { line -> Int? in
            guard line.hasPrefix("    … "), line.hasSuffix(" left out") else { return nil }
            return Int(line.dropFirst(6).prefix { $0.isNumber })
        }
        #expect(gaps.count >= 2 && !lines.contains("        value30: 30") && !lines.contains("      - item 20") && !lines.contains("        log: [20]"))
        #expect(lines.contains("    (\(gaps.reduce(0, +)) lines of the message left out: the output of the trial has all of them)"))
        // The note comes last, before the path of the log
        let note = try #require(lines.firstIndex { $0.hasPrefix("    (") })
        #expect(lines[(note + 1)...].allSatisfy { $0.isEmpty || $0.hasPrefix("  log: ") })

        // A message of many failures keeps the first ones, and still the log
        let many = (1...70).map { "    AppTests.CartTests/test\($0): failed" }
        let cut = try #require(ProjectSetup.stoppedMessage(inOutput: (["xcmutate: stopped: [baseline] tests fail with all mutants off (status 65)"] + many + ["  log: /w/b.log"]).joined(separator: "\n")))
        #expect(cut.contains("test40: failed") && !cut.contains("test41: failed") && cut.contains("    … 30 lines left out") && cut.hasSuffix("  log: /w/b.log"))

        // A failure without differing lines (a crash) shows its first lines, as many as there is room for
        let crash = RunSession.failureLines([TestSummary.Failure(test: "AppTests/testCrash()", message: (["Crash: EXC_BAD_ACCESS"] + (1...200).map { "frame \($0)" }).joined(separator: "\n"))])
        let crashCut = ProjectSetup.shortenedStoppedLines(crash.split(separator: "\n").map(String.init) + ["  log: /w/b.log"])
        #expect(crashCut.contains("      frame 38") && !crashCut.contains("      frame 40") && crashCut.contains("    … 161 lines left out"))
        // One failure with many differing lines leaves room for those of the next
        let added = (["failed - Expanded output (+) differed"] + (1...100).map { "+ line \($0)" }).joined(separator: "\n")
        let both = RunSession.failureLines([TestSummary.Failure(test: "MacroTests/testNew()", message: added),
                                            TestSummary.Failure(test: "SnapshotTests/testText()", message: (["failed"] + context + ["−Hello", "+World"]).joined(separator: "\n"))])
        let bothCut = ProjectSetup.shortenedStoppedLines(both.split(separator: "\n").map(String.init) + ["  log: /w/b.log"])
        #expect(bothCut.contains("      −Hello") && bothCut.contains("      +World") && bothCut.contains("      + line 1") && bothCut.count < 50)

        // A short message is kept whole
        let short = ["    AppTests.CartTests/testTotal: failed"] + (1...38).map { "      line \($0)" } + ["  log: /w/b.log"]
        #expect(ProjectSetup.shortenedStoppedLines(short) == short)
    }

    /// The times printed are those measured: the discovery build apart from the builds of the trials in their copies,
    /// and each part of a trial from its report; the estimate for a pull request is printed apart from them.
    @Test func theMeasuredTimesSeparateTheDiscoveryBuildFromTheTrials() {
        let report: [String: Any] = [
            "results": [["mutant": ["key": "a"], "status": "Killed"]],
            "baseline": ["testCount": 12, "durationSeconds": 30.0] as [String: Any],
            "durations": ["copySeconds": 2.5, "buildSeconds": 80.0, "buildCount": 2, "mutantPhaseSeconds": 40.0, "executedMutants": 1, "finalBaselineSeconds": 31.0] as [String: Any],
        ]
        var plain = ProjectSetup.read(report: report, into: ProjectSetup.Trial(exitCode: 0))
        plain.wallSeconds = 190
        #expect(plain.copySeconds == 2.5 && plain.buildSeconds == 80 && plain.buildCount == 2)
        var stopped = ProjectSetup.Trial(exitCode: 2)
        stopped.wallSeconds = 12
        stopped.stopped = "[build] x"
        #expect(ProjectSetup.timingLines(discovery: nil, prepare: 12, build: 95, buildInCopy: true, trials: [])
                == ["copy and --prepare command for the discovery build: 12 s", "discovery build (build-for-testing in a copy, with --prepare): 95 s"])
        #expect(ProjectSetup.timingLines(discovery: nil, prepare: 2, build: 30, buildInCopy: true, prepared: false, trials: [])
                == ["copy for the discovery build: 2.0 s", "discovery build (build-for-testing in a copy): 30 s"])
        let lines = ProjectSetup.timingLines(discovery: 3.2, build: 95, trials: [("trial 1 (one process per mutant)", plain), ("trial 2 (--shared-process)", stopped), ("not run", ProjectSetup.Trial(exitCode: -1))])
        #expect(lines == [
            "finding the project, the scheme and the destination: 3.2 s",
            "discovery build (build-for-testing in the checkout): 95 s",
            "trial 1 (one process per mutant): 190 s: copy 2.5 s, build in the copy 80 s (2 builds), baseline 30 s, mutants 40 s (1 of 1 run), final baseline 31 s",
            "trial 2 (--shared-process): 12 s, until it stopped",
        ])
    }

    /// #241: --prepare given to init is not written into `run`, since the config file cannot make the tool run a
    /// command (SECURITY.md): it stays a comment that says to give it to each run. A file that has the key (init of
    /// 0.19.0 to 0.21.0 wrote it), in `run` or in a profile, stops the run with what to do instead, before anything runs.
    @Test func thePrepareCommandIsNotWrittenAndAFileWithItStopsTheRun() throws {
        var facts = Self.facts()
        facts.prepare = "xcodegen generate"
        let recommendation = ProjectSetup.recommend(facts: facts, plain: Self.trial(seconds: 10), fast: nil, fastOptions: [])
        #expect(recommendation.run["prepare"] == nil)
        #expect(recommendation.reasons.contains { $0.hasPrefix("prepare: given to init") && $0.hasSuffix("give it to each run, --prepare 'xcodegen generate'") })
        let yaml = ProjectSetup.yamlDocument(recommendation, existingText: nil, carried: [:])
        #expect(yaml.contains("  # prepare: given to init") && !yaml.contains("\n  prepare:"), "\(yaml)")
        try withTemporaryDirectory { directory in
            let written = directory.appendingPathComponent("written.yml")
            try yaml.write(to: written, atomically: true, encoding: .utf8)
            let values = try #require(try ConfigFile.object(at: written))
            #expect((values["run"] as? [String: Any])?["prepare"] == nil && (values["run"] as? [String: Any])?["scheme"] != nil)
            // A command of several lines stays inside the comment, and the file reads back
            var multiline = Self.facts()
            multiline.prepare = "cp \"$XCMUTATE_ORIGINAL_ROOT/Local.xcconfig\" .\nxcodegen generate"
            let text = ProjectSetup.yamlDocument(ProjectSetup.recommend(facts: multiline, plain: Self.trial(seconds: 10), fast: nil, fastOptions: []), existingText: nil, carried: [:])
            #expect(text.contains("\n  # xcodegen generate'") && !text.contains("\nxcodegen"), "\(text)")
            try text.write(to: written, atomically: true, encoding: .utf8)
            let reread = try #require(try ConfigFile.object(at: written))
            #expect(ProjectSetup.sameValue(ProjectSetup.withoutExplanations(reread["run"] as Any), ProjectSetup.withoutExplanations(values["run"] as Any)))
            for (name, text) in [
                ("config.json", #"{"run": {"scheme": "App", "prepare": "cp \"$XCMUTATE_ORIGINAL_ROOT/Local.xcconfig\" ."}}"#),
                ("xcmutate.yml", "run:\n  scheme: App\nprofiles:\n  pr:\n    prepare: xcodegen generate\n"),
            ] {
                let file = directory.appendingPathComponent(name)
                try text.write(to: file, atomically: true, encoding: .utf8)
                let profile: String? = name == "config.json" ? nil : "pr"
                // Also when the command line gives --prepare: the key has to go from the file
                for given in [["run"], ["run", "--prepare", "true"]] {
                    #expect {
                        try RunProfile.expand(configAt: file, profile: profile, given: given)
                    } throws: { error in
                        let text = "\(error)"
                        return text.contains("`prepare` (\(profile.map { "profile \($0)" } ?? "config")) is not read, and nothing was run")
                            && text.contains("SECURITY.md") && text.contains("0.19.0 to 0.21.0")
                            && text.contains(name == "config.json" ? #"--prepare 'cp "$XCMUTATE_ORIGINAL_ROOT/Local.xcconfig" .'"# : "--prepare 'xcodegen generate'")
                    }
                }
            }
            // An explanation key of a JSON file is not the option
            let commented = directory.appendingPathComponent("commented.json")
            try #"{"run": {"scheme": "App", "_prepare": "xcodegen generate"}}"#.write(to: commented, atomically: true, encoding: .utf8)
            #expect(try RunProfile.expand(configAt: commented, profile: nil, given: ["run"]).arguments == ["--scheme", "App"])
        }
    }

    /// --only-testing and --skip-testing given to init are the tests of its trials, are written into `run`, and the
    /// config file hands them to run; --only-testing takes the place of the unit-test targets that init chooses when
    /// the scheme has UI test targets.
    @Test func theTestsGivenToInitAreWrittenAndRead() throws {
        var facts = Self.facts()
        #expect(facts.testsToRun.isEmpty)
        facts.unitTargets = ["AppTests"]
        facts.uiTargets = ["AppUITests"]
        #expect(facts.testsToRun == ["AppTests"])
        facts.skipTesting = ["AppTests/XCTUnwrapTests"]
        var recommendation = ProjectSetup.recommend(facts: facts, plain: Self.trial(seconds: 10), fast: nil, fastOptions: [])
        #expect(recommendation.run["onlyTesting"] as? [String] == ["AppTests"] && recommendation.reasons.contains { $0.hasPrefix("onlyTesting: the unit-test targets") })
        #expect(recommendation.run["skipTesting"] as? [String] == ["AppTests/XCTUnwrapTests"] && recommendation.reasons.contains { $0.hasPrefix("skipTesting: given to init") })
        facts.onlyTesting = ["AppTests/CartTests"]
        #expect(facts.testsToRun == ["AppTests/CartTests"])
        recommendation = ProjectSetup.recommend(facts: facts, plain: Self.trial(seconds: 10), fast: nil, fastOptions: [], reach: Self.trial(seconds: 5))
        #expect(recommendation.run["onlyTesting"] as? [String] == ["AppTests/CartTests"] && recommendation.reasons.contains { $0.hasPrefix("onlyTesting: given to init") })
        // What the options name is read against the targets of the build
        var named = Self.facts()
        named.unitTargets = ["AppTests", "CoreTests"]
        named.uiTargets = ["AppUITests"]
        #expect(ProjectSetup.testSelectionProblem(named) == nil)
        named.skipTesting = ["FileMiddlewareTests"]
        #expect(ProjectSetup.testSelectionProblem(named)?.hasPrefix("--skip-testing FileMiddlewareTests: the scheme App has no test target FileMiddlewareTests. The first part names the test target: AppTests, CoreTests, AppUITests") == true)
        named.skipTesting = ["AppTests/CartTests", "AppUITests"]
        #expect(ProjectSetup.testSelectionProblem(named) == nil)
        // The targets the trials run, from which init reads whether the tests are app-hosted or in random order
        #expect(named.selectedUnitTargets == ["AppTests", "CoreTests"])
        var only = named
        only.onlyTesting = ["CoreTests/ParserTests"]
        only.skipTesting = []
        #expect(only.selectedUnitTargets == ["CoreTests"])
        only.onlyTesting = []
        only.skipTesting = ["AppTests"]
        #expect(only.selectedUnitTargets == ["CoreTests"])
        named.onlyTesting = ["AppUITests/LoginTests"]
        #expect(ProjectSetup.testSelectionProblem(named)?.contains("AppUITests is a UI test target") == true)
        named.onlyTesting = ["CoreTests"]
        named.skipTesting = ["CoreTests"]
        #expect(ProjectSetup.testSelectionProblem(named)?.hasPrefix("--skip-testing leaves no unit-test target to run") == true)
        named.onlyTesting = []
        named.skipTesting = ["AppTests", "CoreTests"]
        #expect(ProjectSetup.testSelectionProblem(named)?.hasPrefix("--skip-testing leaves no unit-test target to run") == true)
        // UI test targets that --skip-testing leaves out need no onlyTesting, which would keep "impact" from being used
        var skipped = Self.facts()
        skipped.unitTargets = ["AppTests"]
        skipped.uiTargets = ["AppUITests"]
        #expect(ProjectSetup.recommend(facts: skipped, plain: Self.trial(seconds: 10), fast: nil, fastOptions: [], reach: Self.trial(seconds: 5)).reasons.contains { $0.contains("init --skip-testing with each UI test target") })
        skipped.skipTesting = ["AppUITests"]
        #expect(skipped.testsToRun.isEmpty)
        let withoutOnly = ProjectSetup.recommend(facts: skipped, plain: Self.trial(seconds: 10), fast: nil, fastOptions: [], reach: Self.trial(seconds: 5))
        #expect(withoutOnly.run["onlyTesting"] == nil && withoutOnly.run["skipTesting"] as? [String] == ["AppUITests"])
        #expect(!withoutOnly.reasons.contains { $0.contains("is refused with onlyTesting") })
        // run refuses selectTests "impact" with onlyTesting: the comment of the pr profile does not offer it alone
        #expect(recommendation.reasons.contains { $0.contains("is refused with onlyTesting in `run`: to use it, leave tests out with skipTesting instead") })
        // Without them, nothing is written
        let plain = ProjectSetup.recommend(facts: Self.facts(), plain: Self.trial(seconds: 10), fast: nil, fastOptions: [], reach: Self.trial(seconds: 5))
        #expect(plain.run["onlyTesting"] == nil && plain.run["skipTesting"] == nil)
        #expect(!plain.reasons.contains { $0.contains("is refused with onlyTesting") } && plain.reasons.contains { $0.contains("makes the selection smaller; see docs/usage.md") })
        try withTemporaryDirectory { directory in
            let file = directory.appendingPathComponent("config.json")
            try #"{"run": {"onlyTesting": ["AppTests"], "skipTesting": ["AppTests/XCTUnwrapTests"]}}"#.write(to: file, atomically: true, encoding: .utf8)
            let arguments = try RunProfile.expand(configAt: file, profile: nil, given: ["run"]).arguments
            #expect(arguments.contains("--only-testing") && arguments.contains("--skip-testing") && arguments.contains("AppTests/XCTUnwrapTests"))
        }
    }

    /// A package tested with SwiftPM: the file names the runner and no scheme or destination. On Linux, where neither
    /// shared processes nor --select-tests reach exist, the profiles leave them out and say why; on macOS the
    /// faster modes are chosen as for xcodebuild, without the impact map, which SwiftPM cannot use yet.
    @Test func aPackageTestedWithSwiftPMIsWrittenWithItsRunner() throws {
        var facts = ProjectSetup.Facts(container: ("package", "."), scheme: "", destination: "platform=macOS", isSimulator: false)
        facts.runner = .swiftpm
        facts.onLinux = true
        facts.defaultBranch = "origin/main"
        facts.impactMap = (".build/xcmutate/impact.json", "in .build, which git ignores")
        let linux = ProjectSetup.recommend(facts: facts, plain: Self.trial(seconds: 20), fast: nil, fastOptions: Self.fastOptions)
        #expect(linux.run["runner"] as? String == "swiftpm" && linux.run["package"] as? String == ".")
        #expect(linux.run["scheme"] == nil && linux.run["destination"] == nil)
        #expect(linux.reasons.contains { $0.hasPrefix("runner: SwiftPM builds and tests the package (swift build, swift test): there is no xcodebuild on Linux") })
        #expect(linux.profiles["pr"]?["selectTests"] == nil && linux.profiles["nightly"]?["selectTests"] == nil)
        #expect(linux.profiles["nightly"]?["writeImpactMap"] == nil && linux.profiles["nightly"]?["timeLimit"] as? String == "3h")
        #expect(linux.profiles["pr"]?["since"] as? String == "origin/main")
        #expect(linux.run["sharedProcess"] as? Bool == false)
        #expect(linux.reasons.contains { $0 == "sharedProcess: one process per mutant (--shared-process off): shared processes and --select-tests reach are not available on Linux, so there was no trial of them" })
        #expect(linux.reasons.contains { $0 == "pr.tests: every mutant runs all tests: --select-tests reach is not available on Linux" })
        // Tests left out with --skip-testing are written as for xcodebuild; with no targets read from a build, no
        // onlyTesting is chosen
        facts.skipTesting = ["CoreTests/FlakyTests"]
        let skipping = ProjectSetup.recommend(facts: facts, plain: Self.trial(seconds: 20), fast: nil, fastOptions: Self.fastOptions)
        #expect(skipping.run["skipTesting"] as? [String] == ["CoreTests/FlakyTests"] && skipping.run["onlyTesting"] == nil)
        facts.skipTesting = []

        facts.onLinux = false
        let mac = ProjectSetup.recommend(facts: facts, plain: Self.trial(seconds: 140), fast: Self.trial(seconds: 40), fastOptions: Self.fastOptions)
        #expect(mac.run["runner"] as? String == "swiftpm" && mac.run["scheme"] == nil && mac.run["destination"] == nil)
        #expect(mac.reasons.contains { $0.hasPrefix("runner: SwiftPM builds and tests the package (swift build, swift test), as given to init") })
        #expect(mac.profiles["pr"]?["selectTests"] as? String == "reach" && mac.profiles["pr"]?["sharedProcess"] as? String == "auto")
        #expect(mac.profiles["nightly"]?["writeImpactMap"] == nil)
        #expect(!mac.reasons.contains { $0.contains("impact") })

        // The file's key is the option of run
        try withTemporaryDirectory { directory in
            let file = directory.appendingPathComponent("config.json")
            try #"{"run": {"package": ".", "runner": "swiftpm"}}"#.write(to: file, atomically: true, encoding: .utf8)
            #expect(try RunProfile.expand(configAt: file, profile: nil, given: ["run"]).arguments == ["--package", ".", "--runner", "swiftpm"])
        }
    }

    /// A profile that holds nothing but reasons (on Linux the profile pr has no key but `since`; here it is taken out)
    /// is a key followed only by comments, which reads as null and is taken as an empty profile (as `RunProfile` takes
    /// it), so the file is written; a key uncommented under it then belongs to the profile.
    @Test func aProfileWithoutKeysReadsBackAsAnEmptyProfile() throws {
        try withTemporaryDirectory { directory in
            var facts = ProjectSetup.Facts(container: ("package", "."), scheme: "", destination: "platform=macOS", isSimulator: false)
            facts.runner = .swiftpm
            facts.onLinux = true
            facts.impactMap = (".build/xcmutate/impact.json", "in .build, which git ignores")
            var recommendation = ProjectSetup.recommend(facts: facts, plain: Self.trial(seconds: 20), fast: nil, fastOptions: Self.fastOptions)
            // Without a default branch, `since: null` is the profile's only key (RequiredBaseTests)
            #expect(recommendation.profiles["pr"]?["since"] is NSNull)
            recommendation.profiles["pr"]?["since"] = nil
            #expect(recommendation.profiles["pr"].map { $0.keys.allSatisfy { $0.hasPrefix("_") } } == true)
            let output = try ProjectSetup.output(recommendation, target: directory.appendingPathComponent("xcmutate.yml"), legacy: nil)
            #expect(output.text.contains("\n  pr:\n    # "), "\(output.text)")
            #expect(!output.commentsLost)
            let file = directory.appendingPathComponent("xcmutate.yml")
            try output.text.write(to: file, atomically: true, encoding: .utf8)
            #expect(try RunProfile.expand(configAt: file, profile: "pr", given: []).arguments.contains("--runner"))
            // A gate uncommented under it belongs to the profile
            try output.text.replacingOccurrences(of: "    # failOnSurvived: true", with: "    failOnSurvived: true").write(to: file, atomically: true, encoding: .utf8)
            #expect(try RunProfile.expand(configAt: file, profile: "pr", given: []).arguments.contains("--fail-on-survived"))
            #expect(ProjectSetup.sameValue(ProjectSetup.emptyProfiles(["profiles": ["pr": NSNull(), "nightly": ["timeLimit": "3h"]]]),
                                           ["profiles": ["pr": [String: Any](), "nightly": ["timeLimit": "3h"]]]))
        }
    }

    /// A second setup of a project that is set up costs nothing: with run options in the config file, or the JSON
    /// file of an earlier version at the root, init stops before it builds or tries anything (it used to measure for
    /// minutes and then write nothing). `--dry-run` still measures and shows the file; `--force` replaces.
    @Test func initStopsBeforeTheTrialsWhenTheFileAlreadyHasRunOptions() throws {
        try withTemporaryDirectory { directory in
            let yaml = directory.appendingPathComponent("xcmutate.yml")
            var options = ProjectSetup.Options(root: directory, configFile: yaml, executable: "/nonexistent/xcmutate", cwd: directory)
            options.runner = .swiftpm
            // No file, or a file without run options: nothing to refuse
            #expect(ProjectSetup.refusalBeforeTrials(options) == nil)
            try "# what to mutate\nexclude:\n  - Generated/**\n".write(to: yaml, atomically: true, encoding: .utf8)
            #expect(ProjectSetup.refusalBeforeTrials(options) == nil)

            let text = "# the team's notes\nexclude:\n  - Generated/**\nrun:\n  runner: swiftpm\nprofiles:\n  pr:\n    since: origin/develop\n  nightly:\n    timeLimit: 3h\n"
            try text.write(to: yaml, atomically: true, encoding: .utf8)
            let refusal = try #require(ProjectSetup.refusalBeforeTrials(options))
            #expect(refusal[0] == "\(yaml.path) already has run options (run; profiles nightly, pr), so init built, tried and wrote nothing.")
            #expect(refusal[1].hasPrefix("To check what the profile pr selects, without building: xcmutate plan --profile pr (add --since <base> when the pull request's base is not the profile's). To measure again and replace them: copy the file aside to compare with it, then the same init command with --force (the other keys of the file and its comments are kept). init --dry-run runs the same trials and only prints the file, so running it before --force measures twice."))
            // The --prepare command given to init is in the plan it suggests: without it plan asks for it
            options.prepare = "xcodegen generate"
            let prepared = try #require(ProjectSetup.refusalBeforeTrials(options))
            #expect(prepared[1].hasPrefix("To check what the profile pr selects, without building: xcmutate plan --profile pr --prepare 'xcodegen generate' (add --since"))
            options.prepare = nil
            // Another file than the one a run finds at the root, and another root than the current directory: the
            // commands that init suggests name them
            var elsewhere = options
            elsewhere.configFile = directory.appendingPathComponent("ci/mutation.yml")
            elsewhere.cwd = directory.appendingPathComponent("ci")
            #expect(ProjectSetup.suggestedArguments(elsewhere) == " --root \(GitOwnership.shellQuoted(directory.path)) --config \(GitOwnership.shellQuoted(elsewhere.configFile.path))")
            #expect(ProjectSetup.suggestedArguments(options) == "")
            elsewhere.configFile = yaml
            elsewhere.prepare = "make"
            #expect(ProjectSetup.suggestedArguments(elsewhere) == " --root \(GitOwnership.shellQuoted(directory.path)) --prepare make")
            var kept = options
            kept.configFile = directory.appendingPathComponent("xcmutate.config.json")
            // Another config file beside the one init wrote: a run finds two, so the commands name the file
            try "exclude: []\n".write(to: kept.configFile, atomically: true, encoding: .utf8)
            #expect(ProjectSetup.suggestedArguments(options) == " --config \(GitOwnership.shellQuoted(yaml.path))")
            try FileManager.default.removeItem(at: kept.configFile)
            // Inside a git repository a command started in a subdirectory takes the top as its root: no --root then
            var inside = options
            inside.cwd = directory.appendingPathComponent("ci")
            try FileManager.default.createDirectory(at: inside.cwd, withIntermediateDirectories: true)
            let git = Process()
            git.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            git.arguments = ["-C", directory.path, "init", "-q"]
            try git.run()
            git.waitUntilExit()
            #expect(ProjectSetup.suggestedArguments(inside) == "")
            inside.root = inside.cwd
            inside.configFile = inside.cwd.appendingPathComponent("xcmutate.yml")
            #expect(ProjectSetup.suggestedArguments(inside) == " --root \(GitOwnership.shellQuoted(inside.cwd.path))")
            // perform says it and returns 1 without building or trying: the executable for the trials does not exist,
            // and no work directory is made
            var said: [String] = []
            #expect(try ProjectSetup.perform(options) { said.append($0) } == 1)
            #expect(said == refusal)
            #expect(try String(contentsOf: yaml, encoding: .utf8) == text)
            // --dry-run and --force go on to the trials
            options.dryRun = true
            #expect(ProjectSetup.refusalBeforeTrials(options) == nil)
            options.dryRun = false
            options.force = true
            #expect(ProjectSetup.refusalBeforeTrials(options) == nil)
            options.force = false

            // A profile pr without since: the plan it suggests has --since
            try "profiles:\n  pr:\n    selectTests: reach\n".write(to: yaml, atomically: true, encoding: .utf8)
            let noBase = try #require(ProjectSetup.refusalBeforeTrials(options))
            #expect(noBase[1].hasPrefix("To check what the profile pr selects, without building: xcmutate plan --profile pr --since <base of the pull request> (the profile has no base). "))
            // since: null, which init writes without a default branch, names no base either
            try "profiles:\n  pr:\n    since: null\n".write(to: yaml, atomically: true, encoding: .utf8)
            #expect(try #require(ProjectSetup.refusalBeforeTrials(options))[1] == noBase[1])
            // A file without the profile pr has no plan to suggest
            try "run:\n  runner: swiftpm\n".write(to: yaml, atomically: true, encoding: .utf8)
            let noProfile = try #require(ProjectSetup.refusalBeforeTrials(options))
            #expect(noProfile[0].contains("(run)") && noProfile[1].hasPrefix("To measure again"))
            // Profiles without run are run options too
            try "profiles:\n  nightly:\n    timeLimit: 3h\n".write(to: yaml, atomically: true, encoding: .utf8)
            let profilesOnly = try #require(ProjectSetup.refusalBeforeTrials(options))
            #expect(profilesOnly[0] == "\(yaml.path) already has run options (profiles nightly), so init built, tried and wrote nothing.")

            // The JSON file of an earlier version: init would replace it only with --force, so it stops before the trials
            let json = directory.appendingPathComponent("xcmutate.config.json")
            try #"{"exclude": ["Old/**"], "run": {"scheme": "App"}, "profiles": {"pr": {"since": "main"}}, "_why": {}}"#.write(to: json, atomically: true, encoding: .utf8)
            try FileManager.default.removeItem(at: yaml)
            let targets = try ProjectSetup.targets(given: nil, root: directory)
            options.configFile = targets.target
            options.legacyConfig = targets.legacy
            let legacy = try #require(ProjectSetup.refusalBeforeTrials(options))
            #expect(legacy[0] == "\(json.path) is the config file of versions up to 0.14. init would write xcmutate.yml instead, with its settings (exclude) carried over; its run options (run; profiles pr) would be replaced by those of init, and remove xcmutate.config.json, so that there is one config file. It does that only with --force. Nothing was built, tried or written.")
            #expect(legacy[1].hasPrefix("To write it: the same init command with --force, which runs the trials once (xcmutate.config.json is removed then; git still has it). init --dry-run runs the same trials and only prints the file, so running it before --force measures twice. To keep the JSON file: the same init command with --config \(GitOwnership.shellQuoted(json.path))."))
            said = []
            #expect(try ProjectSetup.perform(options) { said.append($0) } == 1)
            #expect(said == legacy && !FileManager.default.fileExists(atPath: yaml.path))
            // A file that does not parse is left to the discovery, which names the error: no advice to use --force
            try #"{"exclude": ["#.write(to: json, atomically: true, encoding: .utf8)
            #expect(ProjectSetup.refusalBeforeTrials(options) == nil)
            try #"{"exclude": ["Old/**"], "run": {"scheme": "App"}, "profiles": {"pr": {"since": "main"}}, "_why": {}}"#.write(to: json, atomically: true, encoding: .utf8)
            #expect(ProjectSetup.refusalBeforeTrials(options) != nil)
            try "run: [unclosed\n".write(to: yaml, atomically: true, encoding: .utf8)
            #expect(throws: (any Error).self) { try ConfigFile.object(at: yaml) }
            #expect(ProjectSetup.refusalBeforeTrials(options) == nil)
            try FileManager.default.removeItem(at: yaml)
            // --config naming the JSON file writes JSON: its run options are refused as those of a YAML file are
            let named = try ProjectSetup.targets(given: json, root: directory)
            options.configFile = named.target
            options.legacyConfig = named.legacy
            let jsonRefusal = try #require(ProjectSetup.refusalBeforeTrials(options))
            #expect(jsonRefusal[0].contains("already has run options (run; profiles pr)") && jsonRefusal[1].contains("(the other keys of the file are kept)"))
        }
    }

    /// Without a default branch a profile pr without a base would mutate every file: init writes `since: null`, which
    /// asks for the base (RequiredBaseTests), and says so instead of leaving the key out silently.
    @Test func aProfileWithoutADefaultBranchSaysThatItHasNoBase() {
        var facts = Self.facts()
        facts.defaultBranch = nil
        let none = ProjectSetup.recommend(facts: facts, plain: Self.trial(seconds: 100), fast: Self.trial(seconds: 40), fastOptions: Self.fastOptions)
        #expect(none.profiles["pr"]?["since"] is NSNull)
        #expect(none.reasons.contains { $0.hasPrefix("pr.since: no default branch was found (no origin/HEAD, origin/main, origin/master, main or master), so `run --profile pr` and `plan --profile pr` stop and ask for --since") })
        facts.defaultBranch = "origin/main"
        let found = ProjectSetup.recommend(facts: facts, plain: Self.trial(seconds: 100), fast: Self.trial(seconds: 40), fastOptions: Self.fastOptions)
        #expect(found.profiles["pr"]?["since"] as? String == "origin/main")
        #expect(found.reasons.contains("pr.since: the lines changed since the default branch; for a pull request with another base, give --since <base> to run"))
    }

    /// A command that cannot be started is said as such, not as one that did not end in time (on Linux, init said
    /// that `xcodebuild -list` had not ended within 5 minutes, less than a second after it started).
    @Test func aListThatCouldNotBeStartedIsNotATimeout() {
        let missing = ProjectSetup.capture(["/nonexistent/xcodebuild", "-list"], timeout: 30, interruptedBy: nil)
        #expect(missing.launchError != nil && !missing.timedOut)
        let notStarted = ProjectSetup.listFailure(missing, place: "package .", arguments: [], cwd: "/repo")
        #expect(notStarted.hasPrefix("`xcodebuild -list` could not be started to list the schemes of the package . ("))
        #expect(notStarted.contains("--runner swiftpm") && !notStarted.contains("5 minutes"))
        let late = ProjectSetup.listFailure((143, "", true, nil), place: "project App.xcodeproj", arguments: ["-project", "App.xcodeproj"], cwd: "/repo")
        #expect(late.hasPrefix("`xcodebuild -list` did not list the schemes of the project App.xcodeproj (it did not end within 5 minutes)"))
        let failed = ProjectSetup.listFailure((74, "", false, nil), place: "package .", arguments: [], cwd: "/repo")
        #expect(failed.hasPrefix("`xcodebuild -list` did not list the schemes of the package . (exit code 74)"))
    }

    /// With SwiftPM there is no build in the checkout: a trial whose build fails does not say that one passed.
    @Test func aSwiftPMTrialThatDoesNotBuildDoesNotClaimADiscoveryBuild() {
        var facts = ProjectSetup.Facts(container: ("package", "."), scheme: "", destination: "platform=macOS", isSimulator: false)
        facts.runner = .swiftpm
        var trial = ProjectSetup.Trial(exitCode: 1)
        trial.stopped = "[build] the build failed"
        let failed = ProjectSetup.trialFailure(trial, name: "trial 1 (one process per mutant)", facts: facts, trialDestination: "platform=macOS", simulator: nil, output: "", outputPath: "/w/plain.log")
        #expect(failed.description.contains("the trial run (package ., --runner swiftpm) stopped with exit code 1"))
        #expect(failed.description.contains("this was the first build of the package") && !failed.description.contains("discovery build passed"))
        trial.stopped = "[build] the build failed\n  A file was not found: Config.swift"
        let missing = ProjectSetup.trialFailure(trial, name: "trial 1 (one process per mutant)", facts: facts, trialDestination: "platform=macOS", simulator: nil, output: "", outputPath: "/w/plain.log")
        #expect(missing.description.contains("--prepare") && !missing.description.contains("discovery build passed"))
        facts.runner = .xcodebuild
        facts.scheme = "App"
        let xcode = ProjectSetup.trialFailure(trial, name: "trial 1 (one process per mutant)", facts: facts, trialDestination: "platform=macOS", simulator: nil, output: "", outputPath: "/w/plain.log")
        #expect(xcode.description.contains("The discovery build passed in the checkout"))
    }

    /// With SwiftPM, options that only xcodebuild has are refused before anything runs; the package is found at the
    /// top even beside a project.
    @Test func swiftPMRefusesXcodeOptionsAndTakesThePackage() throws {
        try withTemporaryDirectory { directory in
            var options = ProjectSetup.Options(root: directory, configFile: directory.appendingPathComponent("xcmutate.yml"), executable: "xcmutate", cwd: directory)
            options.runner = .swiftpm
            #expect(ProjectSetup.swiftPMRefusal(options, onLinux: false) == nil)
            options.destination = "platform=macOS"
            #expect(ProjectSetup.swiftPMRefusal(options, onLinux: false) == nil)
            #expect(ProjectSetup.swiftPMRefusal(options, onLinux: true)?.contains("--destination (the tests run on this machine)") == true)
            options.destination = nil
            options.scheme = "App"
            options.project = "App.xcodeproj"
            #expect(ProjectSetup.swiftPMRefusal(options, onLinux: false) == "with --runner swiftpm, init does not take --workspace and --project (SwiftPM tests a package: --package), --scheme (SwiftPM has no schemes)")
            options.runner = nil
            options.scheme = nil
            options.project = nil
            options.packageCache = "cache"
            #expect(ProjectSetup.swiftPMRefusal(options, onLinux: true) == "with SwiftPM (the only runner on Linux), init does not take --package-cache (not yet with --runner swiftpm); on Linux there is no xcodebuild")

            options.packageCache = nil
            options.runner = .swiftpm
            try FileManager.default.createDirectory(at: directory.appendingPathComponent("App.xcodeproj"), withIntermediateDirectories: true)
            #expect(throws: ProjectSetup.Failure.self) { try ProjectSetup.container(options, runner: .swiftpm) }
            try Data().write(to: directory.appendingPathComponent("Package.swift"))
            let package = try ProjectSetup.container(options, runner: .swiftpm)
            #expect(package.kind == "package" && package.path == ".")
            let project = try ProjectSetup.container(options)
            #expect(project.kind == "project" && project.path == "App.xcodeproj")
        }
        #expect(ProjectSetup.timingLines(discovery: 1.5, build: nil, trials: [], packageOnly: true) == ["finding the package: 1.5 s"])
        #expect(ProjectSetup.timingLines(discovery: 1.5, prepare: 3, build: nil, trials: [], packageOnly: true) == ["copy and --prepare command to find the package: 3.0 s", "finding the package: 1.5 s"])
    }

    /// What an init that was killed left is removed by the next one; that of an init still running is not.
    @Test func theNextInitRemovesWhatAKilledOneLeft() throws {
        // Without --work-dir, init works in a directory of its own, so that this lists that directory and not the
        // whole temporary directory
        #expect(ProjectSetup.temporaryBase.lastPathComponent == "xcmutate-init")
        #expect(ProjectSetup.temporaryBase.deletingLastPathComponent().standardizedFileURL == FileManager.default.temporaryDirectory.standardizedFileURL)
        let finished = Process()
        finished.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try finished.run()
        finished.waitUntilExit()
        try withTemporaryDirectory { base in
            let fm = FileManager.default
            let dead = base.appendingPathComponent("\(ProjectSetup.workPrefix)\(finished.processIdentifier)")
            let mine = base.appendingPathComponent("\(ProjectSetup.workPrefix)\(getpid())")
            let alive = base.appendingPathComponent("\(ProjectSetup.workPrefix)1")   // launchd
            let other = base.appendingPathComponent("unrelated-\(finished.processIdentifier)")
            for directory in [dead, mine, alive, other] { try fm.createDirectory(at: directory.appendingPathComponent("DerivedData"), withIntermediateDirectories: true) }
            // The lock files are looked for in a directory of the test, not in the temporary directory of the machine
            let temporary = base.appendingPathComponent("temporary")
            try fm.createDirectory(at: temporary, withIntermediateDirectories: true)
            PackageLockFiles.$directoryForTests.withValue(temporary) { ProjectSetup.removeOrphanWork(in: base) }
            #expect(!fm.fileExists(atPath: dead.path))
            #expect(fm.fileExists(atPath: mine.path) && fm.fileExists(atPath: alive.path) && fm.fileExists(atPath: other.path))
        }
    }

    static func parts(startup: Double = 0, recheck: Double = 0, control: Double = 0, own: Double = 0, final: Double = 0) -> RunDurations.Breakdown {
        RunDurations.Breakdown(startupRunSeconds: startup, startupRunProcesses: 2, wholeSelectionSeconds: 0, wholeSelectionMutants: 0, wholeSelectionReasons: [:],
                               ownTestsSeconds: own, ownTestsMutants: 3, recheckSeconds: recheck, recheckMutants: 6, controlSeconds: control, finalBaselineSeconds: final,
                               lostProcesses: 0, otherSeconds: 0, totalSeconds: 0)
    }

    /// With several workers the parts of the time they ran side by side are shares of it, and never add up to more
    /// than the whole (two workers' 300 s of rechecks in a phase of 250 s were shown as 300 s of 250). What runs alone
    /// after them is not divided, and a dropped worker counts only while it was there.
    @Test func theBreakdownWithSeveralWorkersDoesNotExceedTheWhole() {
        let all = Self.parts(startup: 100, recheck: 300, control: 20, final: 30)
        // Everything side by side, 250 s, both workers there all the time
        let two = RunDurations.Breakdown.fitted(all, phaseSeconds: 250, parallel: (all, 250, 500, 2))
        #expect(two.totalSeconds == 280 && two.recheckSeconds == 150 && two.startupRunSeconds == 50 && two.controlSeconds == 10 && two.finalBaselineSeconds == 30)
        #expect(two.otherSeconds == 40 && two.workers == 2)
        #expect(two.line.hasPrefix("time of the mutant phase and the final baseline 4m40s (2 workers side by side: their time is divided among them): rechecks against all tests 2m30s (6)"))
        // 220 s side by side, then 60 s of mutants run alone again: those are not divided
        let serial = Self.parts(startup: 100, recheck: 300, control: 20, own: 60, final: 30)
        let after = RunDurations.Breakdown.fitted(serial, phaseSeconds: 280, parallel: (all, 220, 440, 2))
        #expect(after.ownTestsSeconds == 60 && after.recheckSeconds == 150 && after.startupRunSeconds == 50 && after.controlSeconds == 10)
        #expect(after.otherSeconds == 10 && after.totalSeconds == 310)
        // One of two workers dropped after 100 of 200 s: 300 s of worker time stand for 200 s
        let dropped = RunDurations.Breakdown.fitted(Self.parts(recheck: 270), phaseSeconds: 200, parallel: (Self.parts(recheck: 270), 200, 300, 2))
        #expect(abs(dropped.recheckSeconds - 180) < 0.001 && abs(dropped.otherSeconds - 20) < 0.001)
        // More worker time than measured: scaled down to the time side by side
        let over = RunDurations.Breakdown.fitted(all, phaseSeconds: 150, parallel: (all, 150, 300, 2))
        #expect(abs(over.startupRunSeconds + over.recheckSeconds + over.controlSeconds - 150) < 0.001 && over.otherSeconds == 0)
        // One worker: as measured
        let one = RunDurations.Breakdown.fitted(all, phaseSeconds: 500)
        #expect(one.recheckSeconds == 300 && one.otherSeconds == 80 && one.workers == nil && !one.line.contains("workers"))
    }

    /// A host that was stopped in the background makes the tool stop starting hosts (outside the shared processes,
    /// whose handling gives up on any reason), and the mutant that was on is run again, not judged: the process ended
    /// while it was on.
    @Test func aHostStoppedInTheBackgroundIsGivenUpAndItsMutantRunAgain() {
        var outcome = SharedProcess.SessionResult()
        outcome.ending = .exited
        outcome.unusable = "the app went to the background and stayed there for 10s"
        #expect(MutantExecutor.backgroundGiveUpReason(outcome) == nil)
        outcome.stoppedInBackground = true
        #expect(MutantExecutor.backgroundGiveUpReason(outcome) == "the app went to the background and stayed there for 10s")
        var events = SharedProcess.Events()
        events.begun.append(7)
        guard case .alone = SharedProcess.verdict(for: 7, events: events, ending: .exited) else {
            Issue.record("the mutant that was on is run again")
            return
        }
    }

    /// A host started by the tool whose app goes to the background and stays there is stopped after the grace time,
    /// not at the time limit of the phase (about 290 s each time on an app whose tests open a URL); an app that comes
    /// back in time is not.
    @Test func aHostThatStaysInTheBackgroundIsStoppedAfterTheGraceTime() {
        typealias State = SharedProcess.Events.AppState
        let start = Date(timeIntervalSince1970: 1000)
        var watch = SharedProcess.BackgroundWatch(grace: 10)
        let background = [State(state: "background", time: nil, test: "T.testOpensURL")]
        do { let stalled = watch.stalled([], now: start); #expect(!stalled) }
        do { let stalled = watch.stalled(background, now: start); #expect(!stalled) }
        do { let stalled = watch.stalled(background, now: start.addingTimeInterval(9)); #expect(!stalled) }
        do { let stalled = watch.stalled(background, now: start.addingTimeInterval(10)); #expect(stalled) }
        // Back to the front within the grace time, then out again: the clock starts again
        var back = SharedProcess.BackgroundWatch(grace: 10)
        let returned = background + [State(state: "foreground", time: nil, test: "T.testOpensURL")]
        do { let stalled = back.stalled(background, now: start); #expect(!stalled) }
        do { let stalled = back.stalled(returned, now: start.addingTimeInterval(5)); #expect(!stalled) }
        do { let stalled = back.stalled(returned, now: start.addingTimeInterval(60)); #expect(!stalled) }
        let again = returned + [State(state: "background", time: nil, test: "T.testOther")]
        do { let stalled = back.stalled(again, now: start.addingTimeInterval(61)); #expect(!stalled) }
        do { let stalled = back.stalled(again, now: start.addingTimeInterval(70)); #expect(!stalled) }
        do { let stalled = back.stalled(again, now: start.addingTimeInterval(71)); #expect(stalled) }
    }

    /// #185: xcodebuild builds a workspace or project in the package directory instead of the package; the copy of
    /// --package is made without those at the top of the package directory, and only where there is a Package.swift.
    @Test func theWorkspacesAndProjectsBesideAPackageAreRemovedFromTheCopy() throws {
        try withTemporaryDirectory { directory in
            let fm = FileManager.default
            for path in ["Pkg.xcworkspace", "Example.xcodeproj", "Sources/Lib", "Example/App.xcodeproj"] {
                try fm.createDirectory(at: directory.appendingPathComponent(path), withIntermediateDirectories: true)
            }
            try "x".write(to: directory.appendingPathComponent("Pkg.xcworkspace/contents.xcworkspacedata"), atomically: true, encoding: .utf8)
            #expect(PackageContainers.beside(in: directory) == ["Example.xcodeproj", "Pkg.xcworkspace"])
            // No Package.swift: nothing is removed
            #expect(try PackageContainers.remove(in: directory, insideCopy: directory) == [])
            #expect(fm.fileExists(atPath: directory.appendingPathComponent("Pkg.xcworkspace").path))
            try "// swift-tools-version:5.9\n".write(to: directory.appendingPathComponent("Package.swift"), atomically: true, encoding: .utf8)
            // A directory outside the copy, also one reached through a symbolic link inside it, is never touched
            let copy = directory.appendingPathComponent("Sources")
            #expect(try PackageContainers.remove(in: directory, insideCopy: copy) == [])
            try fm.createSymbolicLink(at: copy.appendingPathComponent("Out"), withDestinationURL: directory)
            #expect(try PackageContainers.remove(in: copy.appendingPathComponent("Out"), insideCopy: copy) == [])
            #expect(PackageContainers.beside(in: directory) == ["Example.xcodeproj", "Pkg.xcworkspace"])
            #expect(try PackageContainers.remove(in: directory, insideCopy: directory) == ["Example.xcodeproj", "Pkg.xcworkspace"])
            #expect(PackageContainers.beside(in: directory).isEmpty)
            // Only the top of the package directory: a project further down is not one that xcodebuild picks up there
            #expect(fm.fileExists(atPath: directory.appendingPathComponent("Example/App.xcodeproj").path))
            #expect(fm.fileExists(atPath: directory.appendingPathComponent("Sources/Lib").path))
            // A package in a directory below the top of the copy (--package Packages/Sub)
            let sub = directory.appendingPathComponent("Packages/Sub")
            try fm.createDirectory(at: sub.appendingPathComponent("Sub.xcodeproj"), withIntermediateDirectories: true)
            try "// swift-tools-version:5.9\n".write(to: sub.appendingPathComponent("Package.swift"), atomically: true, encoding: .utf8)
            #expect(try PackageContainers.remove(in: sub, insideCopy: directory) == ["Sub.xcodeproj"])
        }
    }
}
