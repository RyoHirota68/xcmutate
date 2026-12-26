import Foundation

/// At the end of a run, at most one next step about its time, from what the run measured (#483).
///
/// `decide` reads the report of the run that just ended and what was asked of it, and returns where most of the run's
/// time went (`evidence`) and one thing to try or the reason why nothing narrows it (`step`), or nothing when the
/// report gives no evidence that is worth acting on. It is pure: it starts no build and no test, and the text report
/// and the job summary render the same value (`RunReport.nextStep`).
///
/// The times are wall-clock times of the report: `durations.totalSeconds` (from the start of the run to its end, the
/// build and both baselines included) and the parts of `durations.breakdown`, which are already shares of the elapsed
/// time when workers ran side by side and already hold the final baseline. Nothing is added to them, and no saving is
/// derived from counts: a suggestion says what to compare, not how much it saves.
///
/// A report is read as `plan --timing-report` reads one (`RunTimeEstimate.read`), so the two see the same run: a
/// report that it refuses (no baseline, no tests, contradicting times) gives no next step.
public struct NextStep: Codable, Sendable, Equatable {
    /// What decided the step, one of `Rule`.
    public var rule: String
    /// What the run measured, in one or two sentences.
    public var evidence: String
    /// The next step: an option to try on the same command and how to check it, or why no option helps.
    public var step: String
    /// The option that `step` proposes to add to the same command; nil when it proposes none.
    public var option: String?
    /// The document that explains it, relative to the repository's root (`docs/speed.md#…`).
    public var link: String

    public init(rule: Rule, evidence: String, step: String, option: String? = nil, link: String) {
        self.rule = rule.rawValue
        self.evidence = evidence
        self.step = step
        self.option = option
        self.link = link
    }

    /// The rules in the order in which they are tried; the first that applies decides.
    public enum Rule: String, CaseIterable, Sendable {
        /// The run was cut short (a time limit or an interrupt): its times are of part of the run.
        case incomplete
        /// Mutants could not be examined (RunnerError, NotActivated, removed with their declaration).
        case unsettled
        /// The copy and the builds took most of the run.
        case build
        /// Mutants run alone against all selected tests took most of the run, and no selection was asked for.
        case selection
        /// The same, with the selection kept as a profile, the config file or the command line chose it.
        case selectionChosen
        /// The same, where `--select-tests reach` is not available (Linux) or could not attribute the tests.
        case reachUnavailable
        /// The same, for mutants that every suite reaches.
        case allSuites
        /// The same, for code that runs before the tests start.
        case launch
        /// The same, for code that is evaluated unequally often.
        case uneven
        /// The same, for mutants whose tests are not known for certain.
        case unnarrowed
        /// Rechecks of survivors against all selected tests took most of the run.
        case recheck
        /// One process per mutant took most of the run because shared processes could not be used.
        case sharedUnavailable
        /// One process per mutant took most of the run because `--shared-process auto` chose it.
        case sharedDeclined
    }

    /// What was asked of the run, beyond what its report records.
    public struct Requested: Sendable, Equatable {
        /// `xcodebuild` or `swiftpm`.
        public var runner: String
        /// The run ran on Linux, where `--select-tests reach` is not available.
        public var onLinux: Bool
        /// `--select-tests` was given on the command line or by the config file (a profile or its `run` object).
        public var selectionGiven: Bool
        /// The run used this profile: a profile that `init` wrote without `selectTests` leaves the selection of
        /// tests out on purpose (#482), and none is suggested over it.
        public var profile: String?

        public init(runner: String, onLinux: Bool, selectionGiven: Bool, profile: String?) {
            self.runner = runner
            self.onLinux = onLinux
            self.selectionGiven = selectionGiven
            self.profile = profile
        }

        /// What the run of `config` asked for. `onLinux` is where this tool runs.
        public init(config: RunConfiguration, onLinux: Bool = Requested.runsOnLinux) {
            self.init(runner: config.xcode.runner.rawValue, onLinux: onLinux,
                      selectionGiven: config.selectTestsGiven || config.settings?.fromFile["selectTests"] != nil,
                      profile: config.settings?.profile)
        }

        #if os(macOS)
        public static let runsOnLinux = false
        #else
        public static let runsOnLinux = true
        #endif
    }

    /// Runs shorter than this give no next step: their parts are too short to act on.
    public static let minimumSeconds = 120.0
    /// A part decides only when it took at least this share of the whole run.
    public static let dominantShare = 0.5

    /// The next step for `report`, or nil.
    public static func decide(_ report: RunReport, _ requested: Requested) -> NextStep? {
        // The times of a merged report add up its shards', those of a shard or of a continued run are of part of it
        guard report.mergedShards == nil, report.shard == nil, report.resumedCount == 0 else { return nil }
        // The same reading as plan's: a report that it refuses says nothing about where a run's time goes
        guard let data = try? JSONEncoder().encode(JSONReport(report: report)),
              let measured = try? RunTimeEstimate.read(report: data) else { return nil }
        let d = report.durations
        let total = d.totalSeconds
        if report.interrupted {
            // Cut short on purpose, once the gate's result was known: nothing to continue
            guard report.gateDecidedEarly != true else { return nil }
            let cause = report.timeLimitReached == true ? "its time limit" : "an interrupt"
            return NextStep(rule: .incomplete,
                            evidence: "The run was cut short by \(cause) with \(report.pendingKeys.count) of \(report.results.count + report.pendingKeys.count) mutants not run.",
                            step: "Its times are of part of the run, so no speed change is suggested from them. `--resume` on the same command continues it.",
                            link: "docs/usage.md#interrupting-and-resuming")
        }
        if let first = report.unexamined.first {
            return NextStep(rule: .unsettled, evidence: "\(first.prefix(1).uppercased())\(first.dropFirst()).",
                            step: "Settle those first (the warnings say why): a faster mode is kept only when it gives the same verdicts, and this run does not have one for every mutant.",
                            link: "docs/results.md")
        }
        guard total >= minimumSeconds else { return nil }
        func dominant(_ seconds: Double) -> Bool { seconds >= dominantShare * total }
        let of = "of the run's \(duration(total))"

        if let setup = measured.setupSeconds, dominant(setup) {
            let builds = d.buildCount
            let rebuilds = builds > 1
                ? "\(builds - 1) of the \(builds) builds were rebuilds after mutants that did not compile were left out (the CompileError results). "
                : ""
            return NextStep(rule: .build,
                            evidence: "The copy and the build\(builds == 1 ? "" : "s") took \(duration(setup)) \(of).",
                            step: rebuilds + "The work directory keeps the build between runs: keep it (on a CI runner, cache it), and the next run of this repository builds only what changed.",
                            link: "docs/speed.md#7-reuse-the-work-directory")
        }
        guard let breakdown = d.breakdown, measured.executedMutants > 0 else { return nil }
        let workers = (breakdown.workers ?? 1) > 1 ? " (\(breakdown.workers ?? 1) workers side by side: their part is a share of the elapsed time)" : ""

        if dominant(breakdown.wholeSelectionSeconds) {
            let count = breakdown.wholeSelectionMutants
            let evidence = "Mutants run alone against all selected tests took \(duration(breakdown.wholeSelectionSeconds)) \(of)\(workers) (\(count) mutant\(count == 1 ? "" : "s"))."
            return wholeSelection(report, requested, breakdown: breakdown, shared: measured.sharedProcessUsed == true, evidence: evidence)
        }
        if dominant(breakdown.recheckSeconds) {
            let count = breakdown.recheckMutants
            return NextStep(rule: .recheck,
                            evidence: "Rechecks of survivors against all selected tests took \(duration(breakdown.recheckSeconds)) \(of)\(workers) (\(count) mutant\(count == 1 ? "" : "s")).",
                            step: "A mutant that survives the tests that reach it runs once more against all selected tests before it is reported as Survived; that recheck is what makes Survived hold for the whole selection. A test that detects one of the survivors removes its recheck from later runs.",
                            link: "docs/speed.md#what-the-recheck-of-survivors-costs")
        }
        // The mutants ran one process each and took most of the run
        guard measured.sharedProcessUsed == false, let phase = d.mutantPhaseSeconds, dominant(phase) else { return nil }
        let evidence = "The mutant phase took \(duration(phase)) \(of)\(workers), one process per mutant"
        if let warning = report.warnings.first(where: { $0.kind == "sharedProcessUnavailable" }) {
            return NextStep(rule: .sharedUnavailable, evidence: evidence + ": shared processes could not be used.",
                            step: "The warning sharedProcessUnavailable says why: \(warning.message)",
                            link: "docs/speed.md#tests-that-can-run-twice-in-one-process")
        }
        if let choice = d.sharedProcessChoice, !choice.used {
            return NextStep(rule: .sharedDeclined, evidence: evidence + ", as `--shared-process auto` chose for \(choice.mutants) mutant\(choice.mutants == 1 ? "" : "s"): \(choice.reason)",
                            step: "That choice is made again in every run from its number of mutants and the baseline's times; no other mode is suggested.",
                            link: "docs/speed.md#letting-the-tool-decide---shared-process-auto")
        }
        return nil
    }

    /// Mutants run alone against all selected tests took most of the run: why they did, and what to try.
    /// `shared`: the mutants ran in shared processes.
    static func wholeSelection(_ report: RunReport, _ requested: Requested, breakdown: RunDurations.Breakdown, shared: Bool, evidence: String) -> NextStep? {
        // The reason of most of them (by count: the time of each reason is not measured)
        let reasons = breakdown.wholeSelectionReasons
        guard let (reason, count) = reasons.max(by: { $0.value != $1.value ? $0.value < $1.value : $0.key > $1.key }) else { return nil }
        let some = count == breakdown.wholeSelectionMutants ? "All of them" : "\(count) of them"
        switch reason {
        case "selection":
            let mode = report.testSelection?.mode ?? "all"
            // `auto` and `impact` chose the tests already; `reach` gives no mutant this reason
            guard mode == "all" || mode == "manual" else { return nil }
            if requested.onLinux || report.testSelection?.reachUnavailable == true {
                return NextStep(rule: .reachUnavailable, evidence: evidence,
                                step: "`--select-tests reach` is not available on Linux, so every mutant runs all selected tests there; no option of the run narrows them.",
                                link: "docs/speed.md#3-run-only-the-tests-that-matter")
            }
            if report.warnings.contains(where: { $0.kind == "reachSelectionUnavailable" }) {
                return NextStep(rule: .reachUnavailable, evidence: evidence,
                                step: "`--select-tests reach` could not attribute the tests that reach each mutant (the warning reachSelectionUnavailable says why), so every mutant ran all selected tests.",
                                link: "docs/speed.md#3-run-only-the-tests-that-matter")
            }
            if requested.selectionGiven || requested.profile != nil {
                let source = requested.profile.map { "the profile \($0)" } ?? "the options of the run"
                return NextStep(rule: .selectionChosen, evidence: evidence + " Every mutant ran all selected tests, as \(source) chose.",
                                step: "No other selection is suggested over it\(requested.profile == nil ? "" : "; the comment that `init` wrote above the profile says why it was chosen").",
                                link: "docs/speed.md#3-run-only-the-tests-that-matter")
            }
            // Measured on the fixture: without shared processes, reach left every mutant unnarrowed and took longer
            let alone = shared ? "" : " Without shared processes a mutant that only one test reaches is not narrowed, so the run may not be shorter."
            return NextStep(rule: .selection, evidence: evidence + " No test selection was requested.",
                            step: "Try `--select-tests reach` on this same command, and keep it only when its report has the same mutant keys with the same verdicts as this one and took less time." + alone,
                            option: "--select-tests reach", link: "docs/speed.md#3-run-only-the-tests-that-matter")
        case "allSuites":
            return NextStep(rule: .allSuites, evidence: evidence + " \(some) are reached by every suite of the selection.",
                            step: "Narrowing a mutant to the suites that reach it gives the whole selection when every suite reaches it, so no option of the run makes these shorter.",
                            link: "docs/speed.md#where-the-time-of-your-run-went")
        case "launch":
            return NextStep(rule: .launch, evidence: evidence + " \(some) are evaluated before the tests start (code that runs when the test process starts).",
                            step: "Code that runs once per process (a `static let` initializer, a lazily built cache, start-up code) always needs a process of its own and every selected test, so no option of the run makes these shorter.",
                            link: "docs/speed.md#code-that-runs-once-per-process")
        case "uneven":
            return NextStep(rule: .uneven, evidence: evidence + " \(some) were evaluated unequally often in two runs without mutants.",
                            step: "A shared process cannot judge such a mutant, so each runs all selected tests; no option of the run makes these shorter.",
                            link: "docs/speed.md#where-the-time-of-your-run-went")
        case "unnarrowed":
            return NextStep(rule: .unnarrowed, evidence: evidence + " For \(some.lowercased()) the tests that reach them were not known for certain.",
                            step: "A mutant whose tests are not known runs all selected tests, so that no test that detects it is left out; no option of the run narrows them.",
                            link: "docs/speed.md#where-the-time-of-your-run-went")
        default:
            return nil
        }
    }

    /// `1m05s`, `2h03m`, `45s`.
    static func duration(_ seconds: Double) -> String {
        let total = Int(seconds.rounded())
        if total >= 3600 { return "\(total / 3600)h\(String(format: "%02d", (total % 3600) / 60))m" }
        if total >= 60 { return "\(total / 60)m\(String(format: "%02d", total % 60))s" }
        return "\(total)s"
    }

    /// The document of `link` on GitHub, for the job summary.
    static func documentURL(_ link: String) -> String { "https://github.com/RyoHirota68/xcmutate/blob/main/" + link }

    /// The step in one line of the text report.
    public var line: String { "\(evidence) \(step) (\(link))" }
}
