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
        var resumedLineMutants: [Mutant] = []
        if config.resume {
            resumedLineMutants = selected.filter { journal.compileErrors[$0.key]?.attribution == .line }
            for mutant in selected {
                if let failure = journal.compileErrors[mutant.key] { built.compileErrors.append(Self.compileErrorResult(mutant, detail: failure.detail, attribution: failure.resumedAttribution)) }
            }
            active.removeAll { journal.compileErrors[$0.key] != nil }
        }
        // The only mutants of lines whose errors were in none of their branches, removed as `.direct` and not confirmed
        // yet: journaled when the build passes, made collateral when a later build fails on that line again (#406)
        // With each, what the build that failed held: it is confirmed without a build of its own when the build that
        // passes differs from that one by this mutant alone (no other mutant removed, the same comparisons)
        var unconfirmed: [CompileCulprit] = []
        var unconfirmedBefore: [Int: (active: Int, observing: Set<Int>)] = [:]
        // What the last build that failed held (set when it fails, before anything is removed or dropped)
        var lastFailure: (active: Int, observing: Set<Int>) = (0, [])
        // Builds that check unconfirmed culprits removed with others (`--max-bisect-builds` again, counted apart)
        var confirmBuilds = 0
        // The only mutants of lines that were made collateral after all (for the warning)
        var unconfirmedGivenUp: [Mutant] = []
        /// A failed check build blames a mutant only for a compile error: a failure without one stops the run, as in
        /// the main build loop.
        func compileFailureText(_ log: URL) throws -> String {
            let text = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
            if let message = Self.untrustedMacroStop(inLog: text) { throw RunError.stage("build", message, log: log.path) }
            if CompilerDiagnostic.errors(inLog: text).isEmpty { throw noCompilerErrors(text, log: log) }
            return text
        }
        /// Records a mutant's CompileError (a later one replaces an earlier one of the same mutant). An unconfirmed one is
        /// journaled only once it is confirmed.
        func recordCompileError(_ culprit: CompileCulprit) throws {
            built.compileErrors.removeAll { $0.mutant.id == culprit.mutant.id }
            built.compileErrors.append(Self.compileErrorResult(culprit.mutant, detail: culprit.detail, attribution: culprit.attribution))
            if !culprit.unconfirmedLines.isEmpty {
                unconfirmed.append(culprit)
                unconfirmedBefore[culprit.mutant.id] = lastFailure
                return
            }
            try journal.record(compileError: culprit.mutant.key, detail: culprit.detail, attribution: culprit.attribution)
        }
        /// A failed build that fails again on the line of an unconfirmed culprit: that mutant was not the cause, or not
        /// the only one; it goes as collateral (not examined).
        func revisitUnconfirmed(inLog text: String) throws {
            guard !unconfirmed.isEmpty else { return }
            let (collateral, kept) = Self.revisit(unconfirmed, failingLines: errorLines(inLog: text))
            unconfirmed = kept
            for culprit in collateral {
                unconfirmedGivenUp.append(culprit.mutant)
                try recordCompileError(culprit)
                progress("mutant #\(culprit.mutant.id) is not examined: the build still fails on its line without it")
            }
        }
        var xctestrun: URL?
        let firstBuildStart = Date()
        var buildIndex = 0
        var rebuilds = 0
        // The bisect builds of lines whose errors are in none of their mutants' branches (`--max-bisect-builds` again,
        // counted apart from those of the suspects)
        var lineBisectBuilds = 0
        // Lines whose bisection could not be finished, and why (one warning after the builds)
        var unresolvedLines: [(line: UnpinpointedLine, count: Int)] = []
        var unresolvedReasons: [String] = []
        // Removes lines that could not be bisected as collateral, each mutant with the line's reason
        func giveUp(_ unresolved: [(line: UnpinpointedLine, mutants: [Mutant])], reason: String) throws {
            for (line, mutants) in unresolved {
                for m in mutants {
                    try recordCompileError(CompileCulprit(mutant: m, attribution: .line,
                                                          detail: "excluded with the other mutants on line \(line.line) (the error is on this line but in none of their mutated branches; \(reason)): \(line.description)"))
                }
                let removed = Set(mutants.map(\.id))
                active.removeAll { removed.contains($0.id) }
                unresolvedLines.append((line, mutants.count))
                progress("excluded \(mutants.count) mutants of \(line.file):\(line.line) without examining them: \(reason)")
            }
            if !unresolved.isEmpty, !unresolvedReasons.contains(reason) { unresolvedReasons.append(reason) }
        }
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
        // A build that failed already with exactly the mutants of the next pass and no comparison (the build without the
        // lines' mutants, once they are given up): its log is read again instead of building the same again
        var failedBuild: (ids: Set<Int>, log: URL)?
        /// The error for a build that failed without compiler errors: not caused by a mutant.
        func noCompilerErrors(_ text: String, log: URL) -> Error {
            RunError.stage("build", Self.buildFailureWithoutCompilerErrors(log: text, destination: config.xcode.destination,
                                                                          destinationSource: Self.source(of: "destination", settings: config.settings),
                                                                          githubActions: DestinationAdvice.onGitHubActions,
                                                                          removedBesidePackage: removedBesidePackage)
                           + missingFileHint(inLog: text), log: log.path)
        }
        while true {
            let label = rebuilds == 0 ? "build-for-testing..." : "rebuilding without \(selected.count - active.count) mutants (attempt \(rebuilds))..."
            let known = failedBuild.flatMap { $0.ids == Set(active.map(\.id)) && observing.isEmpty ? $0.log : nil }
            failedBuild = nil
            let (ok, log) = try known.map { (false, $0) } ?? build(active, label: label)
            if ok {
                (xctestrun, built.otherXctestruns) = runner.xctestrun(since: firstBuildStart)
                // The build without them passes. A culprit whose removal is the only difference from the build that
                // failed was the cause: confirmed without a build
                let alone = unconfirmed.filter { Self.confirmedAlone(before: unconfirmedBefore[$0.mutant.id], active: active.count, observing: observing) }
                for culprit in alone {
                    try journal.record(compileError: culprit.mutant.key, detail: culprit.detail, attribution: culprit.attribution)
                }
                let rest = unconfirmed.filter { culprit in !alone.contains { $0.mutant.id == culprit.mutant.id } }
                unconfirmed = []
                guard !rest.isEmpty else { break }
                // Removed with others: a build with them added back tells. Their comparisons are left out (the build
                // that passed had none of them), so the mutants are the only difference from that build
                let restIDs = Set(rest.map(\.mutant.id))
                let droppedComparisons = observing.intersection(restIDs)
                observing.subtract(restIDs)
                observationDropped += droppedComparisons.count
                let checked = try Self.confirmRemovedTogether(rest, budget: config.maxBisectBuilds - confirmBuilds) { extra in
                    // A failure without compiler errors stops the run; an error that a comparison may have caused blames
                    // no mutant: the same build is made again without the comparisons
                    while true {
                        let (passed, checkLog) = try build(active + extra, label: "checking \(extra.count) mutant\(extra.count == 1 ? "" : "s") removed with others for a build error on their line...")
                        if passed { return true }
                        let checkText = try compileFailureText(checkLog)
                        if !observing.isEmpty, observationErrors(in: checkText, mutants: active + extra) != nil {
                            observationDropped += observing.count
                            observing = []
                            continue
                        }
                        return false
                    }
                }
                confirmBuilds += checked.builds
                for culprit in checked.direct { try recordCompileError(culprit) }
                for culprit in checked.collateral {
                    unconfirmedGivenUp.append(culprit.mutant)
                    try recordCompileError(culprit)
                }
                let compiling = checked.compiling
                let compilingIDs = Set(compiling.map(\.id))
                built.compileErrors.removeAll { compilingIDs.contains($0.mutant.id) }
                active += compiling
                if !compiling.isEmpty { progress("\(compiling.count) mutant\(compiling.count == 1 ? "" : "s") removed with others compile\(compiling.count == 1 ? "s" : ""): back in the run") }
                if checked.lastBuilt {
                    (xctestrun, built.otherXctestruns) = runner.xctestrun(since: firstBuildStart)
                    break
                }
                // The last build failed and left no product to test: build again
                continue
            }
            // The comparison that records infection must never cost a mutant: an error that it may have caused (see
            // `observationErrors`) makes those mutants be built without it, and no mutant is blamed for such an error.
            // Errors in mutated branches are handled as always in the same step
            let failedText = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
            lastFailure = (active.count, observing)
            // Package macros that xcodebuild was not allowed to use stop every build whatever the mutants: no mutant is
            // blamed for errors in the code that uses them, and no build is spent on finding one
            if let message = Self.untrustedMacroStop(inLog: failedText) {
                throw RunError.stage("build", message, log: log.path)
            }
            // Errors that the comparisons may have caused do not count against an unconfirmed culprit
            let split = observing.isEmpty ? nil : observationErrors(in: failedText, mutants: active)
            try revisitUnconfirmed(inLog: split?.otherErrors ?? failedText)
            if let split {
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
            if CompilerDiagnostic.errors(inLog: text).isEmpty { throw noCompilerErrors(text, log: log) }
            // Errors on lines with several mutants, in none of their branches (and nothing else to go by): bisect among
            // the mutants of those lines. When the limit of bisect builds is reached, the rest of a line goes as
            // collateral instead of stopping the run
            // Every line built without the suspects: that build is the base of the suspects' bisection, made already
            var baseBuilt = false
            // Lines that could not be bisected and wait for the suspects' bisection in this pass
            var pendingLines: (lines: [(line: UnpinpointedLine, mutants: [Mutant])], reason: String) = ([], "")
            if !analysis.lines.isEmpty {
                let lineIDs = Set(analysis.lines.flatMap { $0.mutants.map(\.id) })
                let suspectIDs = Set(analysis.suspects.map(\.id))
                let base = active.filter { !lineIDs.contains($0.id) && !suspectIDs.contains($0.id) }
                progress("build errors are on lines with several mutants but in none of their mutated branches; bisecting the mutants of \(analysis.lines.count) line\(analysis.lines.count == 1 ? "" : "s")...")
                // The comparisons of the infection check are left out of these builds: a comparison never costs a
                // mutant, and an error of its own is found when the build is repeated with it. The build that failed
                // had them, so the last line is not known to fail without them: it is built too
                let comparisons = observing
                observing = []
                // A budget of its own: lines never take the bisect builds of the suspects, whose limit stops the run
                // The log of the first build, the base's: read when that build fails
                var baseLog: URL?
                let outcome = try Self.bisectLines(base: base, lines: analysis.lines, budget: max(config.maxBisectBuilds - lineBisectBuilds, 0),
                                                   othersLeftOut: !suspectIDs.isEmpty || !comparisons.isEmpty) { candidate in
                    lineBisectBuilds += 1
                    let built = try build(candidate, label: "bisect: \(candidate.count - base.count) mutants of lines with errors...")
                    if baseLog == nil { baseLog = built.log }
                    // A failure without compiler errors (a crash of the compiler, a full disk, a failed script phase) says
                    // nothing about the mutants in the build: the run stops, as for any such build
                    if !built.ok {
                        let builtText = (try? String(contentsOf: built.log, encoding: .utf8)) ?? ""
                        if CompilerDiagnostic.errors(inLog: builtText).isEmpty { throw noCompilerErrors(builtText, log: built.log) }
                    }
                    return built.ok
                }
                observing = comparisons
                // The build without every line's mutants failed: its log, read for the base's mutants alone, may point at
                // the cause elsewhere (a mutant that changes what the line uses). Those mutants go, the lines stay in the
                // build, and the next build shows whether a line still fails. That build is not counted as a bisection of
                // the lines. Without such a cause the lines go as collateral (below)
                var unresolvedReason = outcome.reason ?? ""
                if outcome.baseFailed, let baseLog {
                    let baseText = (try? String(contentsOf: baseLog, encoding: .utf8)) ?? ""
                    // Not a compiler error (a crash of the compiler, a full disk, a failed script phase): the lines are
                    // not given up for it, and the run stops as for any build that fails without compiler errors
                    if CompilerDiagnostic.errors(inLog: baseText).isEmpty { throw noCompilerErrors(baseText, log: baseLog) }
                    let outside = Self.pinnedOutside(in: baseText, base: base, lines: analysis.lines, root: sourceDirectory) { analyzeCompileErrors(in: $0, mutants: base).culprits }
                    if outside.isEmpty, let first = CompilerDiagnostic.errors(inLog: Self.withoutDiagnostics(on: analysis.lines, in: baseText, root: sourceDirectory)).first {
                        // A cause that the log does not pin on a mutant: the lines go, and the warning says where
                        unresolvedReason += " (it fails at \(URL(fileURLWithPath: first.path).lastPathComponent):\(first.line): \(first.message))"
                    }
                    if !outside.isEmpty {
                        lineBisectBuilds -= outcome.builds
                        for culprit in outside { try recordCompileError(culprit) }
                        let removed = Set(outside.map(\.mutant.id))
                        active.removeAll { removed.contains($0.id) }
                        progress("excluded \(outside.count) mutants that do not compile (found in the build without the mutants of the lines with errors)")
                        continue
                    }
                }
                if let culprit = outcome.culprit {
                    try recordCompileError(CompileCulprit(mutant: culprit.mutant, attribution: .bisection,
                                                          detail: "found by bisection among the mutants of line \(culprit.line.line): \(culprit.line.description)"))
                    active.removeAll { $0.id == culprit.mutant.id }
                    progress("excluded mutant #\(culprit.mutant.id) found by bisection")
                }
                // A line that could not be built without the comparisons while the build that failed had them: the
                // comparisons go first (they may be the cause, and a comparison never costs a mutant); the next build
                // shows what is left. A line that failed without them is not helped by that
                // A line never built without the suspects while there are suspects: they may be its cause, and their
                // bisection (a limit of its own) goes first, with the lines in the build
                let suspectsFirst = outcome.unresolvedUnbuilt && comparisons.isEmpty && !suspectIDs.isEmpty
                if outcome.unresolvedUnbuilt, !comparisons.isEmpty {
                    if outcome.builds > 0 { rebuilds -= 1 }
                    observing = []
                    observationDropped += comparisons.count
                    progress("rebuilding without the infection check of \(comparisons.count) mutants before giving up lines with errors that could not be bisected...")
                    continue
                }
                if suspectsFirst { pendingLines = (outcome.unresolved, unresolvedReason) }
                else {
                    try giveUp(outcome.unresolved, reason: unresolvedReason)
                    if outcome.baseFailed, let baseLog { failedBuild = (Set(base.map(\.id)), baseLog) }
                }
                if !suspectsFirst, outcome.culprit != nil || !outcome.unresolved.isEmpty {
                    // Not a rebuild of `--max-rebuilds` when it made bisect builds, which have their own limit; a pass
                    // without one (none left) counts
                    if outcome.builds > 0 { rebuilds -= 1 }
                    continue
                }
                // Every line builds without the comparisons and without the suspects (or the suspects go first). With comparisons, they may have
                // failed the build: they go, and no mutant is blamed (the next build, without them, shows what is left)
                if !comparisons.isEmpty {
                    observing = []
                    observationDropped += comparisons.count
                    progress("rebuilding without the infection check of \(comparisons.count) mutants (the build fails with it, and every line with errors builds without it)...")
                    continue
                }
                // The cause is among the suspects (or may be), bisected below with the lines in the build
                baseBuilt = outcome.allBuilt
            }
            // The diagnostics point neither at a mutant's line nor at a declaration containing a mutant (inside a macro expansion, another file, etc.): bisect to find them one by one.
            // Lines whose errors are in none of their mutants' branches wait for the next build
            let suspects = analysis.suspects.isEmpty ? active : analysis.suspects
            let suspectIDs = Set(suspects.map(\.id))
            let base = active.filter { !suspectIDs.contains($0.id) }
            progress("build errors do not point to a mutant; bisecting \(suspects.count) mutants...")
            guard baseBuilt || bisectBuilds < config.maxBisectBuilds else {
                // Lines waiting for this bisection go as collateral instead of stopping the run
                if !pendingLines.lines.isEmpty {
                    try giveUp(pendingLines.lines, reason: pendingLines.reason)
                    continue
                }
                throw RunError.stage("build", "bisect build limit reached", log: log.path)
            }
            let (baseOK, baseLog): (Bool, URL)
            if baseBuilt { (baseOK, baseLog) = (true, log) }
            else {
                bisectBuilds += 1
                (baseOK, baseLog) = try build(base, label: "bisect: building without the \(suspects.count) suspects...")
            }
            // Without the suspects the build still fails with lines that could not be bisected: the lines go as
            // collateral (their mutants were never built without the suspects, and the project's own build is not in doubt yet)
            if !baseOK, !pendingLines.lines.isEmpty {
                let baseText = (try? String(contentsOf: baseLog, encoding: .utf8)) ?? ""
                switch Self.readingFailedBase(baseText, base: base, lines: pendingLines.lines.map(\.line), root: sourceDirectory, analyze: { analyzeCompileErrors(in: $0, mutants: base).culprits }) {
                case .withoutCompilerErrors:
                    throw noCompilerErrors(baseText, log: baseLog)
                case .pinned(let pinned):
                    for culprit in pinned { try recordCompileError(culprit) }
                    let removed = Set(pinned.map(\.mutant.id))
                    active.removeAll { removed.contains($0.id) }
                    progress("excluded \(pinned.count) mutants that do not compile (found in the build without the suspects)")
                case .nothingPinned:
                    try giveUp(pendingLines.lines, reason: pendingLines.reason)
                }
                continue
            }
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
                // The base built with the lines waiting for this bisection, so they are not the cause: their mutants
                // stay, and the limit of the suspects' bisection stops the run as it always did
                throw RunError.stage("build", "bisect build limit (\(config.maxBisectBuilds)) reached", log: log.path)
            }
            let first = CompilerDiagnostic.errors(inLog: text).first.map { "\($0.path):\($0.line): \($0.message)" } ?? "build failed"
            try recordCompileError(CompileCulprit(mutant: culprit, attribution: .bisection, detail: "found by bisection: \(first)"))
            active.removeAll { $0.id == culprit.id }
            progress("excluded mutant #\(culprit.id) found by bisection")
        }
        // Lines given up in the run that is resumed: their mutants come back from the journal as collateral, and the
        // warning with them (its reason is in each mutant's detail)
        if !unconfirmedGivenUp.isEmpty {
            var seen: Set<String> = []
            let places = unconfirmedGivenUp.map { "\($0.file):\($0.regionLines.start)" }.filter { seen.insert($0).inserted }
            let message = "\(unconfirmedGivenUp.count) mutant\(unconfirmedGivenUp.count == 1 ? "" : "s") alone on lines with build errors in none of their mutated branches \(unconfirmedGivenUp.count == 1 ? "was" : "were") removed without being examined: the build still failed on those lines without them, they failed only together with other mutants, or the limit of bisect builds (--max-bisect-builds) was reached before they were checked (\(places.prefix(3).joined(separator: ", "))\(places.count > 3 ? ", …" : ""))"
            progress("warning: " + message)
            built.warnings.append(RunWarning(kind: "compileErrorLineUnresolved", message: message))
        }
        if let warning = Self.resumedLineWarning(resumedLineMutants) {
            progress("warning: " + warning.message)
            built.warnings.append(warning)
        }
        if !unresolvedLines.isEmpty {
            let count = unresolvedLines.reduce(0) { $0 + $1.count }
            let places = unresolvedLines.map { "\($0.line.file):\($0.line.line)" }
            let message = "\(count) mutants on \(unresolvedLines.count) line\(unresolvedLines.count == 1 ? "" : "s") with build errors in none of their mutated branches were removed without being examined: \(unresolvedReasons.joined(separator: "; ")) (\(places.prefix(3).joined(separator: ", "))\(places.count > 3 ? ", …" : ""))"
            progress("warning: " + message)
            built.warnings.append(RunWarning(kind: "compileErrorLineUnresolved", message: message))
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
            // A run of --runner swiftpm whose results give no evidence says why in its log (Xcode.noEvidenceNotes): the
            // last such line, which the run that decided wrote
            if baselineSummary == nil, let text = (try? Data(contentsOf: baselineLog)).map({ String(decoding: $0, as: UTF8.self) }),
               let line = text.split(separator: "\n").last(where: { line in Xcode.noEvidenceNotes.contains { line.hasPrefix($0) } }) {
                let reason = line.dropFirst("xcmutate: ".count).replacingOccurrences(of: "; no verdict without them", with: "").replacingOccurrences(of: "; no verdict without it", with: "")
                // Swift Testing's result file cut at a NUL in a failure's message (#621): tests failed, when the console names them
                // (In the lines of the run that wrote it: after the last note that the run was made again with --parallel)
                let lines = text.split(separator: "\n")
                let start = lines.lastIndex { $0.hasPrefix(Xcode.parallelRerunNote) }.map { lines.index(after: $0) } ?? lines.startIndex
                var seen: Set<String> = []
                let failed = line.hasPrefix(Xcode.swiftTestingIncompleteNote)
                    ? SwiftPMResults.swiftTestingRecords(inLog: lines[start...].joined(separator: "\n")).failed.map(\.name).filter { seen.insert($0).inserted } : []
                if !failed.isEmpty {
                    let named = failed.prefix(5).joined(separator: ", ") + (failed.count > 5 ? " and \(failed.count - 5) more" : "")
                    throw RunError.stage("baseline", "tests fail with all mutants off (status \(baselineOutcome.status)): \(named) (\(reason))" + filterNote, log: baselineLog.path)
                }
                throw RunError.stage("baseline", "the run without mutants gives no result: " + reason, log: baselineLog.path)
            }
            // Failed tests that are not named, and why (#633)
            let incomplete = baselineSummary?.failuresIncomplete.map { " (\($0))" } ?? ""
            throw RunError.stage("baseline", "tests fail with all mutants off (status \(baselineOutcome.status)\(baselineOutcome.timedOut ? ", timed out" : ""))\(incomplete)" + failures + filterNote, log: baselineLog.path)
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
        // With no switch in the build (every mutant was removed before it), there is nothing to reach and nothing to ask about the trace
        if reached.isEmpty, !active.isEmpty {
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
