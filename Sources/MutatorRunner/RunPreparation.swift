import Foundation
import MutatorCore

/// What the build and the baseline of a run start: one build-for-testing of what is instrumented now, and one run of
/// the tests. The run gives its own `Xcode` (`XcodePreparation`); the tests give a fake that answers without a build.
protocol PreparationRunner {
    /// One build-for-testing of the work copy as it is instrumented now.
    func buildForTesting(resultBundle: URL, log: URL) throws -> ProcessOutcome
    /// The `.xctestrun` file of the build that started at `since`, and the others it was chosen from.
    func xctestrun(since: Date) -> (chosen: URL?, others: [URL])
    /// One run of the tests that `xcode` chooses, without building.
    func testWithoutBuilding(_ xcode: Xcode, xctestrun: URL, environment: [String: String], resultBundle: URL, log: URL,
                             timeout: TimeInterval?, watch: LogWatch?) throws -> ProcessOutcome
    /// The summary of the tests that a run left in `bundle`; nil when it left none that can be read.
    func summary(of bundle: URL) -> TestSummary?
}

/// The build and the tests of the run's own `Xcode`.
struct XcodePreparation: PreparationRunner {
    let xcode: Xcode
    let stop: RunStop

    func buildForTesting(resultBundle: URL, log: URL) throws -> ProcessOutcome {
        try xcode.buildForTesting(resultBundle: resultBundle, log: log)
    }

    func xctestrun(since: Date) -> (chosen: URL?, others: [URL]) {
        xcode.xctestrun(since: since)
    }

    func testWithoutBuilding(_ xcode: Xcode, xctestrun: URL, environment: [String: String], resultBundle: URL, log: URL,
                             timeout: TimeInterval?, watch: LogWatch?) throws -> ProcessOutcome {
        try xcode.testWithoutBuilding(xctestrun: xctestrun, environment: environment, resultBundle: resultBundle, log: log, timeout: timeout, watch: watch)
    }

    func summary(of bundle: URL) -> TestSummary? {
        TestSummary.load(bundle, interruptedBy: stop)
    }
}

/// What the build stage leaves: the mutants that compiled, the results of those that did not, and the built tests.
struct BuiltMutants {
    /// The selected mutants that are in the build that passed, in the order of the selection.
    var active: [Mutant] = []
    /// A CompileError result for each mutant that the build left out (those known from the journal with `--resume`
    /// first), in the order in which they were found.
    var compileErrors: [MutantResult] = []
    /// The `.xctestrun` file of the build that passed.
    var xctestrun = URL(fileURLWithPath: "/")
    /// The other `.xctestrun` files of that build (one per further test plan of the scheme).
    var otherXctestruns: [URL] = []
    /// The time of every build of the stage, and their number.
    var buildSeconds = 0.0
    var buildCount = 0
    /// In the order in which they arose.
    var warnings: [RunWarning] = []
}

/// The tests that every run of the tests uses, as the test selection chose them.
struct ChosenTests {
    /// The run's `Xcode` with the tests chosen (`--only-testing`).
    var xcode: Xcode
    var selection: RunReport.TestSelection?
    /// In the order in which they arose.
    var warnings: [RunWarning]
}

/// What the baseline (the tests with every mutant off) gave: the evidence that later verdicts are compared with, the
/// switches the tests reach, and the inputs of the time limits.
struct BaselineResult {
    var outcome: ProcessOutcome
    var summary: TestSummary
    var evidence: BaselineEvidence
    /// The switches that the tests reached.
    var reached: Set<Int>
    /// With `--select-tests reach`: the tests that reach each switch.
    var selector: ReachSelector?
    /// The time limit of one run of all tests.
    var timeout: Double
    /// The baseline as the report shows it.
    var report: RunReport.Baseline
    /// In the order in which they arose.
    var warnings: [RunWarning]
    let log: URL
    let trace: URL
    let bundle: URL
}

extension RunSession {
    /// Throws `RunError.interrupted` once the run was stopped.
    func throwIfStopped() throws {
        if stop.isStopped { throw RunError.interrupted }
    }

    /// The result of a mutant that the build left out.
    static func compileErrorResult(_ mutant: Mutant, detail: String?, attribution: CompileAttribution?) -> MutantResult {
        var result = MutantResult(mutant: mutant, status: .compileError, killedBy: [], durationSeconds: nil, attempts: 0, detail: detail)
        result.collateral = MutantResult.compileError(mutant, detail: detail, attribution: attribution).collateral
        return result
    }

    /// Instruments the work copy with `selected` and builds it for testing. A mutant that does not compile is left
    /// out and the build repeated: the compiler's errors name it, or bisection finds it, within `config.maxRebuilds`
    /// and `config.maxBisectBuilds` builds. Each one is written to the journal as it is found. Throws `RunError` for a
    /// build that fails for a reason no mutant has, and when the limits are reached.
    /// - Parameter removedBesidePackage: the projects that the work copy left out beside `Package.swift`, for the
    ///   message of a build that fails without a compiler error.
    func buildMutants(_ selected: [Mutant], sources: [String: String], removedBesidePackage: [String], runner: PreparationRunner) throws -> BuiltMutants {
        var built = BuiltMutants()
        var active = selected
        observing = config.recordInfection ? InfectionObservation.observable(selected, sources: sources) : []
        var observationDropped = 0
        var observationRounds = 0
        // Those known from the previous record not to compile are removed from the start
        if config.resume {
            for mutant in selected {
                if let failure = journal.compileErrors[mutant.key] { built.compileErrors.append(Self.compileErrorResult(mutant, detail: failure.detail, attribution: failure.resumedAttribution)) }
            }
            active.removeAll { journal.compileErrors[$0.key] != nil }
        }
        func recordCompileError(_ culprit: CompileCulprit) throws {
            built.compileErrors.append(Self.compileErrorResult(culprit.mutant, detail: culprit.detail, attribution: culprit.attribution))
            try journal.record(compileError: culprit.mutant.key, detail: culprit.detail, attribution: culprit.attribution)
        }
        var xctestrun: URL?
        let firstBuildStart = Date()
        var buildIndex = 0
        var rebuilds = 0
        var bisectBuilds = 0
        /// Instruments only the specified mutants and builds.
        func build(_ mutants: [Mutant], label: String) throws -> (ok: Bool, log: URL) {
            try instrument(mutants, sources: sources)
            let log = logsDirectory.appendingPathComponent("build-\(buildIndex).log")
            let bundle = resultsDirectory.appendingPathComponent("build-\(buildIndex).xcresult")
            buildIndex += 1
            beginPhase("build", hint: { [swiftPM = config.xcode.runner == .swiftpm] in RunProgress.buildHint(inLog: log.path, swiftPM: swiftPM) })
            progress(label)
            let outcome = try runner.buildForTesting(resultBundle: bundle, log: log)
            try throwIfStopped()
            built.buildSeconds += outcome.duration
            built.buildCount += 1
            if !config.keepResultBundles { try? FileManager.default.removeItem(at: bundle) }
            return (outcome.status == 0, log)
        }
        while true {
            let label = rebuilds == 0 ? "build-for-testing..." : "rebuilding without \(selected.count - active.count) mutants (attempt \(rebuilds))..."
            let (ok, log) = try build(active, label: label)
            if ok {
                (xctestrun, built.otherXctestruns) = runner.xctestrun(since: firstBuildStart)
                break
            }
            // The comparison that records infection must never cost a mutant: an error that it may have caused (see
            // `observationErrors`) makes those mutants be built without it, and no mutant is blamed for such an error.
            // Errors in mutated branches are handled as always in the same step
            let failedText = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
            // Package macros that xcodebuild was not allowed to use stop every build whatever the mutants: no mutant is
            // blamed for errors in the code that uses them, and no build is spent on finding one
            if let message = Self.untrustedMacroStop(inLog: failedText) {
                throw RunError.stage("build", message, log: log.path)
            }
            if !observing.isEmpty, let split = observationErrors(in: failedText, mutants: active) {
                // At most two such rounds: then no mutant is compared any more, and the build goes on as without
                if !split.located { observationRounds += 1 }
                let drop = observationRounds >= 2 ? observing : split.dropped
                observing.subtract(drop)
                observationDropped += drop.count
                let own = split.otherErrors.isEmpty ? [] : analyzeCompileErrors(in: split.otherErrors, mutants: active).culprits
                for culprit in own { try recordCompileError(culprit) }
                let removed = Set(own.map(\.mutant.id))
                active.removeAll { removed.contains($0.id) }
                progress("rebuilding without the infection check of \(drop.count) mutants (a build error may come from it)\(own.isEmpty ? "" : " and without \(own.count) mutants that do not compile")...")
                continue
            }
            guard rebuilds < config.maxRebuilds else {
                throw RunError.stage("build", "build still fails after \(rebuilds) rebuilds", log: log.path)
            }
            rebuilds += 1
            let text = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
            let analysis = analyzeCompileErrors(in: text, mutants: active)
            if !analysis.culprits.isEmpty {
                for culprit in analysis.culprits { try recordCompileError(culprit) }
                let removed = Set(analysis.culprits.map(\.mutant.id))
                active.removeAll { removed.contains($0.id) }
                progress("excluded \(analysis.culprits.count) mutants that do not compile")
                continue
            }
            // No compiler error at all (a failure in a script phase, linking, signing, etc.): not caused by a mutant
            if CompilerDiagnostic.errors(inLog: text).isEmpty {
                throw RunError.stage("build", Self.buildFailureWithoutCompilerErrors(log: text, destination: config.xcode.destination,
                                                                                    destinationSource: Self.source(of: "destination", settings: config.settings),
                                                                                    githubActions: DestinationAdvice.onGitHubActions,
                                                                                    removedBesidePackage: removedBesidePackage)
                                     + missingFileHint(inLog: text), log: log.path)
            }
            // The diagnostics point neither at a mutant's line nor at a declaration containing a mutant (inside a macro expansion, another file, etc.): bisect to find them one by one
            let suspects = analysis.suspects.isEmpty ? active : analysis.suspects
            let suspectIDs = Set(suspects.map(\.id))
            let base = active.filter { !suspectIDs.contains($0.id) }
            progress("build errors do not point to a mutant; bisecting \(suspects.count) mutants...")
            guard bisectBuilds < config.maxBisectBuilds else {
                throw RunError.stage("build", "bisect build limit reached", log: log.path)
            }
            bisectBuilds += 1
            let (baseOK, baseLog) = try build(base, label: "bisect: building without the \(suspects.count) suspects...")
            guard baseOK else {
                let baseText = (try? String(contentsOf: baseLog, encoding: .utf8)) ?? ""
                // The compiler's own words first: with no mutant in the build, these are errors of the project
                let errors = CompilerDiagnostic.errors(inLog: baseText).prefix(5).map { "\n    \($0.path):\($0.line):\($0.column): \($0.message)" }.joined()
                throw RunError.stage("build", "build-for-testing fails without any of the suspected mutants: the project (product code or tests) does not build as it is\(errors.isEmpty ? "" : ":" + errors)" + missingFileHint(inLog: baseText), log: baseLog.path)
            }
            var limitReached = false
            let culprit = try CompileBisector.findCulprit(base: base, suspects: suspects) { candidate in
                guard bisectBuilds < config.maxBisectBuilds else { limitReached = true; return true }
                bisectBuilds += 1
                return try build(candidate, label: "bisect: \(candidate.count - base.count) of \(suspects.count) suspects...").ok
            }
            guard !limitReached, let culprit else {
                throw RunError.stage("build", "bisect build limit (\(config.maxBisectBuilds)) reached", log: log.path)
            }
            let first = CompilerDiagnostic.errors(inLog: text).first.map { "\($0.path):\($0.line): \($0.message)" } ?? "build failed"
            try recordCompileError(CompileCulprit(mutant: culprit, attribution: .bisection, detail: "found by bisection: \(first)"))
            active.removeAll { $0.id == culprit.id }
            progress("excluded mutant #\(culprit.id) found by bisection")
        }
        if observationDropped > 0 {
            built.warnings.append(RunWarning(kind: "infectionCheckDropped", message: "The build failed with the infection check of \(observationDropped) mutants and was repeated without it; Survived among them are reported without telling whether the tests changed the mutated value."))
        }
        guard let xctestrun else {
            if config.xcode.runner == .swiftpm {
                throw RunError.stage("build", Xcode.missingSwiftPMTestProducts(scratchPath: xcode.scratchPath), log: nil)
            }
            throw RunError.stage("build", "build succeeded but no .xctestrun was found under \(derivedData.path)/Build/Products", log: nil)
        }

        // A scheme with several test plans builds one .xctestrun file per plan. Which one is used must not be a silent choice
        if !built.otherXctestruns.isEmpty, config.xcode.testPlan == nil {
            let message = "The build produced \(built.otherXctestruns.count + 1) .xctestrun files (one per test plan of the scheme). Used: \(xctestrun.lastPathComponent) (the one written last); not used: \(built.otherXctestruns.map(\.lastPathComponent).joined(separator: ", ")). Name the plan with --test-plan <name>."
            progress("warning: " + message)
            built.warnings.append(RunWarning(kind: "testPlanChoice", message: message))
        }
        built.active = active
        built.xctestrun = xctestrun
        return built
    }

    /// Chooses the tests that the baseline and every mutant run (`--select-tests`), and records them in the journal.
    /// Throws when they differ from those of the run that `--resume` continues.
    func chooseTests(active: [Mutant], xctestrun: URL) throws -> ChosenTests {
        // Test selection
        var runXcode = xcode
        var impactMapDigest: String?
        var warnings: [RunWarning] = []
        var testSelection: RunReport.TestSelection?
        if policy.testSelection == .auto {
            let testPaths = (try? WorkCopy.listFiles(root: config.root, interruptedBy: stop))?.filter { $0.hasSuffix(".swift") && TestSelector.isTestPath($0) } ?? []
            let testFiles = testPaths.compactMap { path in
                (try? String(contentsOf: config.root.appendingPathComponent(path), encoding: .utf8)).map { (path: path, source: $0) }
            }
            let mutatedFiles = Array(Set(active.map(\.file))).sorted()
            let matches = TestSelector.matches(sourceFiles: mutatedFiles, testFiles: testFiles)
            var ids = TestSelector.identifiers(for: matches, targets: TestSelector.testTargets(xctestrun: xctestrun))
            // The tests found for one file say nothing about another file: when a mutated file has no test file of its
            // name, running its mutants against the tests of the other files would report them all as NotReached.
            // Then nothing is narrowed.
            let matched = Set(matches.map(\.sourceFile))
            let unmatched = mutatedFiles.filter { !matched.contains($0) }
            let rest = config.xcode.onlyTesting.isEmpty ? "all tests" : "the --only-testing tests"
            if ids != nil, !unmatched.isEmpty {
                ids = nil
                let message = "--select-tests auto found no test file named after \(unmatched.prefix(5).joined(separator: ", "))\(unmatched.count > 5 ? ", … (\(unmatched.count) files)" : ""); ran \(rest) for every mutant instead of the tests found for the other files"
                progress(message)
                warnings.append(RunWarning(kind: "testSelectionFallback", message: message))
            } else if let ids {
                runXcode.options.onlyTesting = Array(Set(ids + config.xcode.onlyTesting)).sorted()
                progress("selected tests: \(runXcode.options.onlyTesting.joined(separator: ", "))")
            } else {
                progress("no matching tests found; running \(rest)")
                warnings.append(RunWarning(kind: "testSelectionFallback", message: "--select-tests auto found no tests for the mutated files; ran \(rest) instead"))
            }
            testSelection = RunReport.TestSelection(mode: "auto", fallback: ids == nil, onlyTesting: runXcode.options.onlyTesting,
                                                    skipTesting: config.xcode.skipTesting.isEmpty ? nil : config.xcode.skipTesting, matches: matches,
                                                    unmatchedFiles: unmatched.isEmpty ? nil : unmatched)
        } else if case let .impact(mapURL) = policy.testSelection {
            let summary = impactSelection(map: mapURL, xctestrun: xctestrun)
            impactMapDigest = summary.mapDigest
            if let suites = summary.suites {
                runXcode.options.onlyTesting = suites
                let message = "--select-tests impact: \(suites.count) suites chosen from the map of commit \(summary.commit.prefix(10)) for \(summary.changedFiles.count) changed files\(summary.newSuites.isEmpty ? "" : " (with suites the map does not know: \(summary.newSuites.joined(separator: ", ")))"). The results hold among these suites; a test outside them may still reach or detect a mutant (a full run is the reference)"
                progress(message)
                warnings.append(RunWarning(kind: "impactSelection", message: message))
            } else {
                let message = "--select-tests impact ran the whole selection: \(summary.reasons.prefix(5).joined(separator: "; "))\(summary.reasons.count > 5 ? "; … (\(summary.reasons.count) reasons)" : "")"
                progress(message)
                warnings.append(RunWarning(kind: "impactFallback", message: message))
            }
            testSelection = RunReport.TestSelection(mode: "impact", fallback: summary.suites == nil, onlyTesting: runXcode.options.onlyTesting,
                                                    skipTesting: config.xcode.skipTesting.isEmpty ? nil : config.xcode.skipTesting, matches: [])
            testSelection?.impact = .init(commit: summary.commit, changedFiles: summary.changedFiles, suites: summary.suites?.count,
                                          newSuites: summary.newSuites.isEmpty ? nil : summary.newSuites, fallbackReasons: summary.reasons.isEmpty ? nil : summary.reasons)
        } else {
            let manual = !config.xcode.onlyTesting.isEmpty || !config.xcode.skipTesting.isEmpty
            testSelection = RunReport.TestSelection(mode: manual ? "manual" : "all", fallback: false, onlyTesting: config.xcode.onlyTesting,
                                                    skipTesting: config.xcode.skipTesting.isEmpty ? nil : config.xcode.skipTesting, matches: [])
        }

        // The journal holds the tests that were chosen, and what from: a run that is continued must choose the same ones
        // from the same data, whatever the number of tests that its baseline then runs
        let selectionRecord = TestSelectionRecord(mode: BuildTestIdentity(config: config).selection.rawValue, onlyTesting: runXcode.options.onlyTesting,
                                                  fallback: testSelection?.fallback ?? false, mapDigest: impactMapDigest)
        if config.resume, let refusal = TestSelectionRecord.resumeRefusal(earlier: journal.selection, now: selectionRecord, baselineRecorded: journal.baseline != nil) {
            throw RunError.stage("resume", "the tests chosen for this run differ from those of the run being resumed (\(refusal)); its results cannot be continued. Run without --resume", log: nil)
        }
        if journal.selection == nil { try journal.record(selection: selectionRecord) }

        #if !os(macOS)
        // XCTest on Linux writes the lines that start and end a test to standard output: no record of which tests
        // reach a switch can be made, and the reports must not suggest --select-tests reach
        testSelection?.reachUnavailable = true
        #endif
        return ChosenTests(xcode: runXcode, selection: testSelection, warnings: warnings)
    }

    /// Runs the tests with every mutant off: they must all pass, and their record says which switches they reach.
    /// Throws `RunError` for a baseline that fails, does not end in time, runs no test or differs from the one of the
    /// run that `--resume` continues.
    func runBaseline(_ runXcode: Xcode, xctestrun: URL, active: [Mutant], sampling: RunReport.Sampling?, shard: RunReport.Shard?,
                     testSelectionMode: String?, runner: PreparationRunner) throws -> BaselineResult {
        var warnings: [RunWarning] = []
        let baselineTrace = tracesDirectory.appendingPathComponent("baseline.trace")
        let baselineLog = logsDirectory.appendingPathComponent("baseline.log")
        let baselineTestLogs = { RunProgress.testLogs(baselineLog.path, trace: self.policy.narrowsByReach ? baselineTrace.path : nil) }
        beginPhase("baseline", hint: { RunProgress.testProgress(inLogs: baselineTestLogs())?.text("so far") })
        progress("baseline (all mutants off, recording reached switches\(policy.narrowsByReach ? " per test" : ""))...")
        let baselineBundle = resultsDirectory.appendingPathComponent("baseline.xcresult")
        let baselineOutcome = try runner.testWithoutBuilding(
            runXcode, xctestrun: xctestrun,
            environment: ["TEST_RUNNER_\(names.trace)": baselineTrace.path]
                .merging(policy.narrowsByReach ? ["TEST_RUNNER_\(names.testTrace)": "1"] : [:]) { $1 },
            resultBundle: baselineBundle, log: baselineLog, timeout: config.baselineTimeout,
            // No limits that stop anything: only to learn how long the host takes until the first test starts, and
            // the longest time in which no test started or ended
            // (With --select-tests reach the test process writes its standard error, and so the lines of its tests,
            // into the trace file from the first switch on: that file is watched too.)
            watch: LogWatch(stallLimit: .infinity, alsoWatch: [baselineTrace.path]))
        try throwIfStopped()
        let baselineSummary = runner.summary(of: baselineBundle)
        // --only-testing / --skip-testing values that match no test: xcodebuild and swift test pass over them silently.
        // Also named when the baseline does not pass, since such a value may have left in the tests that failed. The
        // suites of a baseline that was stopped or gave no summary are part of what would have run: then only the
        // targets are checked
        let filterFindings = testFilterFindings(runXcode: runXcode, xctestrun: xctestrun, baselineBundle: baselineBundle,
                                                testCount: baselineSummary?.totalTestCount, suitesUsable: !baselineOutcome.timedOut && baselineSummary != nil,
                                                ranCleanly: baselineOutcome.status == 0)
        let filterNote = filterFindings.map { "\n    " + $0.message }.joined()
        if baselineOutcome.timedOut {
            // Not a failure of the tests: say how far it got, and what was run, so that it can be run by hand
            let reached = RunProgress.testProgress(inLogs: baselineTestLogs())?.text("when it was stopped")
            let commands = runXcode.testCommands(xctestrun: xctestrun, resultBundle: baselineBundle, traced: policy.narrowsByReach)
                .map { ShellWord.command($0) }.joined(separator: " && ")
            var message = "the run without mutants did not end within \(Self.formatDuration(config.baselineTimeout)), the limit of the baseline"
                + (reached.map { "; \($0)" } ?? "") + ". Command (with the tool's environment variables): \(commands)"
            let rerun = (try? Data(contentsOf: baselineLog)).map { String(decoding: $0, as: UTF8.self) }?.contains(Xcode.parallelRerunNote) ?? false
            if runXcode.options.runner == .swiftpm, policy.narrowsByReach || rerun || !runXcode.readsXCTestLines {
                message += ". XCTest ran with --parallel"
                    + (policy.narrowsByReach ? " (--select-tests reach records one test at a time)"
                        : rerun ? " (it did not pass in one process, see the log)" : "")
                    + ", which starts a process for every test: a large XCTest suite can take many times as long as a plain `swift test`. Narrow the tests with --only-testing"
            }
            throw RunError.stage("baseline", message + filterNote, log: baselineLog.path)
        }
        guard baselineOutcome.status == 0, !baselineOutcome.timedOut, let summary = baselineSummary, summary.failedTests == 0 else {
            let failures = Self.failureLines(baselineSummary?.failures.prefix(5) ?? [])
            // A run of --runner swiftpm whose results give no evidence says why in its log (Xcode.unreadableNote)
            if baselineSummary == nil, let line = (try? Data(contentsOf: baselineLog)).map { String(decoding: $0, as: UTF8.self) }?
                .split(separator: "\n").last(where: { $0.hasPrefix(Xcode.unreadableNote) }) {
                throw RunError.stage("baseline", "the run without mutants gives no result: " + line.dropFirst("xcmutate: ".count).replacingOccurrences(of: "; no verdict without them", with: ""), log: baselineLog.path)
            }
            throw RunError.stage("baseline", "tests fail with all mutants off (status \(baselineOutcome.status)\(baselineOutcome.timedOut ? ", timed out" : ""))" + failures + filterNote, log: baselineLog.path)
        }
        // A run with 0 tests is not treated as "passed" (e.g. when --select-tests auto or the --only-testing arguments match no test)
        guard summary.totalTestCount > 0 else {
            throw RunError.stage("baseline", "no tests ran (check --only-testing / --select-tests / the test plan: the selection matched no test)" + filterNote, log: baselineLog.path)
        }
        for finding in filterFindings {
            progress("warning: " + finding.message)
            warnings.append(RunWarning(kind: "testFilterUnmatched", message: finding.message))
        }
        let evidence = BaselineEvidence(testCount: summary.totalTestCount, passedTests: summary.passedTests, skippedTests: summary.skippedTests)
        if config.resume, let earlier = journal.baseline {
            guard earlier == evidence else {
                throw RunError.stage("resume", "the baseline ran \(evidence.testCount) tests (\(evidence.skippedTests) skipped); the run being resumed ran \(earlier.testCount) (\(earlier.skippedTests) skipped). Run without --resume", log: baselineLog.path)
            }
        } else {
            try journal.record(baseline: evidence)
        }
        // Per-test reach (--select-tests reach): build the per-mutant test selection from the record.
        // Where the attribution is uncertain, do not narrow (run everything)
        var selector: ReachSelector?
        let reached: Set<Int>
        if policy.narrowsByReach {
            let reach = TestReach.parse((try? String(decoding: Data(contentsOf: baselineTrace), as: UTF8.self)) ?? "")
            reached = reach.reached
            let made = ReachSelector(reach: reach, suites: TestSuiteInfo.load(baselineBundle, interruptedBy: stop) ?? [], totalTestCount: summary.totalTestCount)
            selector = made
            if let mapURL = config.writeImpactMap {
                if made.usable, let (commit, changes) = Self.commit(of: config.root, ignoring: ownPaths, configFiles: configPaths, interruptedBy: stop) {
                    // Every mutant of each file: no changed lines only, no --only, no sample, no shard
                    let wholeFiles = config.changedLines == nil && config.onlyKeys.isEmpty && sampling == nil && shard == nil
                    // Every test of each suite: no single tests, no skipped tests (by option or at run time), no test plan
                    let wholeSuites = config.xcode.skipTesting.isEmpty && config.xcode.testPlan == nil && summary.skippedTests == 0
                        && config.xcode.onlyTesting.allSatisfy { $0.split(separator: "/").count <= 2 }
                    let map = ImpactMap.make(reach: reach, suites: made.suites, mutants: active, commit: commit.sha, dirty: commit.dirty,
                                             wholeFiles: wholeFiles, wholeSuites: wholeSuites, generator: config.generatorOptions.settingsDescription,
                                             testCount: summary.totalTestCount, skippedTests: summary.skippedTests)
                    do {
                        try FileManager.default.createDirectory(at: mapURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                        try JSONEncoder.sortedPretty.encode(map).write(to: mapURL)
                        progress("impact map written: \(mapURL.path) (\(map.files.count) files, \(map.suites.count) suites, commit \(commit.sha.prefix(10))\(commit.dirty ? ", with uncommitted changes" : ""))")
                        if commit.dirty { warnings.append(RunWarning(kind: "impactMapDirty", message: "The impact map was written from a working tree with uncommitted changes (\(Self.listed(changes))); it is filed under commit \(commit.sha.prefix(10)), which does not hold them.")) }
                    } catch {
                        warnings.append(RunWarning(kind: "impactMapNotWritten", message: "The impact map could not be written to \(mapURL.path): \(error)"))
                    }
                } else {
                    warnings.append(RunWarning(kind: "impactMapNotWritten", message: "The impact map was not written: \(made.usable ? "the commit of the repository is not known" : "the tests that reach each mutant could not be attributed reliably")."))
                }
            }
            if !made.usable {
                warnings.append(RunWarning(kind: "reachSelectionUnavailable", message: "--select-tests reach: the tests that reach each mutant could not be attributed reliably (\(reach.reliable ? "the suites in the result bundle do not add up to the \(summary.totalTestCount) tests that ran" : "tests overlapped in the trace")); every mutant was run against the whole selection"))
            }
        } else {
            reached = Trace.read(baselineTrace).reached
        }
        let timeout = baselineOutcome.duration * config.timeoutFactor + config.timeoutConstant
        if runXcode.options.runner == .swiftpm, let note = (try? Data(contentsOf: baselineLog)).map { String(decoding: $0, as: UTF8.self) }?
            .split(separator: "\n").first(where: { $0.hasPrefix(Xcode.parallelRerunNote) }) {
            // The tests of this project do not run in one process as they are: every run uses --parallel, as before
            progress(String(note.dropFirst("xcmutate: ".count)) + " (\(baselineLog.path))")
        }
        progress(String(format: "baseline passed: %d tests in %.1fs, %d of %d switches reached, timeout %.0fs",
                        summary.totalTestCount, baselineOutcome.duration, reached.intersection(active.map(\.id)).count, active.count, timeout))
        if let selector, selector.hasOneSuite {
            progress("--select-tests reach: the tests are a single suite, so no mutant can be run against fewer tests than all of them; the record still finds the mutants that no test reaches (NotReached)")
        }
        if reached.isEmpty {
            let selectionNote = (testSelectionMode ?? "all") == "all" ? "" : " The tests were limited (\(testSelectionMode ?? "")): the tests that exercise this code may not be among those that ran."
            warnings.append(RunWarning(kind: "noReach", message: "No switch was reached in the baseline: none of the tests that ran executes the mutated code.\(selectionNote) If they do exercise it, check that the test process can write the trace file (\(baselineTrace.path))."))
        }
        let baseline = RunReport.Baseline(durationSeconds: baselineOutcome.duration, testCount: summary.totalTestCount,
                                          passedTests: summary.passedTests, skippedTests: summary.skippedTests,
                                          reachedCount: reached.count, timeoutSeconds: timeout)

        return BaselineResult(outcome: baselineOutcome, summary: summary, evidence: evidence, reached: reached, selector: selector, timeout: timeout,
                              report: baseline, warnings: warnings, log: baselineLog, trace: baselineTrace, bundle: baselineBundle)
    }
}
