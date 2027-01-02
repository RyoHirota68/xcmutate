import Foundation
import MutatorCore

/// What one final baseline found: the check for `RunEnd`, the time of its run, and the warning when it did not pass.
struct FinalBaselineResult {
    var check: RunEnd.FinalCheck
    var seconds: Double
    var warning: RunWarning?
}

/// What the run after the verdicts learned about infection (`--record-infection`).
struct InfectionPass {
    /// What the switches recorded; nil when the run did not pass.
    var record: InfectionRecord?
    /// The test during which the run first saw another value, for the survivors whose trace shows it.
    var infectedBy: [Int: String] = [:]
    /// The warning of a run that did not pass.
    var warning: RunWarning?
}

/// What `xcmutate.accepted.json` makes of the results.
struct AcceptanceOutcome {
    /// The mutants that become Accepted: accepted, and not detected.
    var acceptedIDs: [Int] = []
    var acceptance: RunReport.Acceptance?
    /// `acceptedButKilled` for an accepted mutant that is detected now, `staleAccepted` for an entry with no mutant.
    var warnings: [RunWarning] = []
}

extension RunSession {
    /// Runs the tests of worker `index` once more with every mutant off, after its last mutant. A run that fails or
    /// runs another number of tests than the baseline (`expectedTests`) is a `stateLeak`: state left by earlier runs or
    /// flaky tests may have changed the results. A run that the stop ended, or whose result the stop kept from being
    /// read, says nothing about that.
    /// - Parameters:
    ///   - numbered: the logs name the worker in the heartbeat (there is more than one final baseline).
    ///   - starting: called with the log of the run and the worker that the heartbeat names, before the run starts.
    func finalBaseline(worker index: Int, xcode: Xcode, xctestrun: URL, expectedTests: Int, numbered: Bool,
                       runner: PreparationRunner, starting: (_ log: URL, _ worker: Int?) -> Void) throws -> FinalBaselineResult {
        let suffix = index == 0 ? "" : "-w\(index)"
        let finalLog = logsDirectory.appendingPathComponent("baseline-final\(suffix).log")
        starting(finalLog, numbered ? index : nil)
        let finalBundle = resultsDirectory.appendingPathComponent("baseline-final\(suffix).xcresult")
        let finalOutcome = try runner.testWithoutBuilding(xcode, xctestrun: xctestrun, environment: [:], resultBundle: finalBundle,
                                                          log: finalLog, timeout: config.baselineTimeout, watch: nil)
        var result = FinalBaselineResult(check: .passed, seconds: finalOutcome.duration, warning: nil)
        guard !stop.isStopped else { result.check = .stopped; return result }
        let finalSummary = runner.summary(of: finalBundle)
        guard !stop.isStopped else { result.check = .stopped; return result }
        let place = Self.finalBaselinePlace(worker: index, description: xcode.placeDescription)
        if finalOutcome.status != 0 || finalOutcome.timedOut || (finalSummary?.failedTests ?? 1) > 0 {
            let crashes = finalSummary?.failures.filter(MutantExecutor.isCrashOfTheProcess) ?? []
            let failures = Self.finalFailures(finalSummary, crashes: crashes)
            // A crash names a test that crashes now and then as a cause as likely as state left behind
            let causes = crashes.isEmpty ? "State left by earlier runs (UserDefaults, files, databases) or flaky tests may have affected the results."
                : "A test that crashes now and then whatever the mutant is as likely a cause as state left by earlier runs (UserDefaults, files, databases); either may have affected the results."
            result.check = .stateLeak
            result.warning = RunWarning(kind: "stateLeak", message: "The baseline failed when run again after all mutants\(place) (\(failures)). \(causes) Log: \(finalLog.path)")
        } else if let finalSummary, finalSummary.totalTestCount != expectedTests {
            result.check = .stateLeak
            result.warning = RunWarning(kind: "stateLeak", message: "The baseline ran \(finalSummary.totalTestCount) tests when run again after all mutants\(place); the first baseline ran \(expectedTests). The set of tests is not stable, so the results may not be comparable. Log: \(finalLog.path)")
        }
        return result
    }

    /// Infection (`--record-infection`): with every verdict made and the final baseline done, the tests that reach the
    /// observed survivors run once more with all mutants off, and their switches compare the mutated values with the
    /// original ones. Nothing that decides a verdict, a timeout or a test selection comes after this run; if it does
    /// not pass, the survivors are reported without infection. Nil when it does not run: no observed survivor, an
    /// interrupted run, or `--time-limit`, which this run could exceed.
    /// - Parameters:
    ///   - observedSurvivors: the Survived whose comparisons were in the build.
    ///   - baselineSeconds: the time of the baseline, from which the limit of this run is made.
    func infectionPass(observedSurvivors: [Int], interrupted: Bool, selector: ReachSelector?, xcode runXcode: Xcode, xctestrun: URL,
                       baselineSeconds: Double, runner: PreparationRunner) -> InfectionPass? {
        guard !observedSurvivors.isEmpty, !interrupted, config.timeLimit == nil else { return nil }
        var pass = InfectionPass()
        var suites: Set<String> = []
        var whole = selector == nil
        for id in observedSurvivors {
            if let selection = selector?.selection(for: id) { suites.formUnion(selection.onlyTesting) } else { whole = true }
        }
        var infectionXcode = runXcode
        if !whole { infectionXcode.options.onlyTesting = suites.sorted() }
        let record = tracesDirectory.appendingPathComponent("infection")
        let infectionLog = logsDirectory.appendingPathComponent("infection.log")
        let infectionBundle = resultsDirectory.appendingPathComponent("infection.xcresult")
        // With --select-tests reach and xcodebuild, the test process writes its standard error into a trace of its
        // own, as in the baseline, and the helper marks there the first difference of each switch between the lines
        // of the tests: that names the test that saw it (`InfectionWitness`). Not with swift test, whose traced run
        // is made of other commands
        let witnessTrace = tracesDirectory.appendingPathComponent("infection.trace")
        var tracesTests = policy.narrowsByReach && infectionXcode.options.runner != .swiftpm
        beginPhase("infection", hint: {
            RunProgress.testProgress(inLogs: RunProgress.testLogs(infectionLog.path, trace: tracesTests ? witnessTrace.path : nil))?.text("so far")
        })
        progress("infection: running \(whole ? "the selected tests" : "the \(suites.count) suites that reach them") once more without mutants, comparing the mutated values of \(observedSurvivors.count) Survived...")
        func compare(traced: Bool) -> (outcome: ProcessOutcome?, passed: Bool) {
            // The helper opens the record for each line it appends and does not create it
            try? FileManager.default.removeItem(at: record)
            FileManager.default.createFile(atPath: record.path, contents: nil)
            var environment = ["TEST_RUNNER_\(names.infection)": record.path]
            if traced {
                try? FileManager.default.removeItem(at: witnessTrace)
                environment["TEST_RUNNER_\(names.trace)"] = witnessTrace.path
                environment["TEST_RUNNER_\(names.testTrace)"] = "1"
            }
            let outcome = try? runner.testWithoutBuilding(infectionXcode, xctestrun: xctestrun, environment: environment, resultBundle: infectionBundle,
                                                          log: infectionLog, timeout: baselineSeconds * config.timeoutFactor + config.timeoutConstant, watch: nil)
            let summary = runner.summary(of: infectionBundle)
            if !config.keepResultBundles { try? FileManager.default.removeItem(at: infectionBundle) }
            let passed = outcome.map { $0.status == 0 && !$0.timedOut } == true && summary.map { $0.failedTests == 0 && $0.totalTestCount > 0 } == true
            return (outcome, passed)
        }
        var (outcome, passed) = compare(traced: tracesTests)
        // The selection of this run is not the baseline's, so the test running when a file's first switch redirects
        // the standard error may be another one, and a test that reads its own standard error can fail for it.
        // Then the run is made once more as without the trace, so that only `infectedBy` is lost (not after a
        // timeout or an interrupt)
        if tracesTests, !passed, outcome?.timedOut != true, !stop.isStopped {
            let tracedLog = logsDirectory.appendingPathComponent("infection-traced.log")
            try? FileManager.default.removeItem(at: tracedLog)
            try? FileManager.default.moveItem(at: infectionLog, to: tracedLog)
            progress("infection: the run with the trace of the tests did not pass (log: \(tracedLog.path)); running it again without that trace, so no test is named")
            tracesTests = false
            (outcome, passed) = compare(traced: false)
        }
        guard let outcome, passed else {
            pass.warning = RunWarning(kind: "infectionCheckDropped", message: "The run that compares the mutated values of the Survived did not pass\(outcome?.timedOut == true ? " (timed out)" : ""); they are reported without telling whether the tests changed the mutated value. The verdicts are not affected. Log: \(infectionLog.path)")
            return pass
        }
        let parsed = InfectionRecord.parse((try? String(contentsOf: record, encoding: .utf8)) ?? "")
        pass.record = parsed
        let differed = parsed.infected.intersection(observedSurvivors)
        progress(String(format: "infection: %.1fs; of %d Survived compared, %d never had another value, %d had one", outcome.duration,
                        observedSurvivors.count, parsed.observed.intersection(observedSurvivors).subtracting(parsed.infected).count,
                        differed.count))
        if tracesTests, !differed.isEmpty {
            let text = (try? Data(contentsOf: witnessTrace)).map { String(decoding: $0, as: UTF8.self) } ?? ""
            pass.infectedBy = InfectionWitness.parse(text).tests.filter { differed.contains($0.key) }
            progress("infection: the test that saw the other value is known for \(pass.infectedBy.count) of them (trace: \(text.utf8.count) bytes)")
        }
        return pass
    }

    /// Keeps what this run killed for later runs (`--reuse`). A run whose final baseline failed, or did not take place
    /// because the run was interrupted (`allowed` false), is not a source of results, nor one that continued a run
    /// whose check cannot be repeated, nor one with a warning `stateLeak`. Returns the number of entries stored, nil
    /// when nothing was written, and the warning of a store that could not be written.
    /// - Parameters:
    ///   - state: the files of the repository as `--reuse` read them; nil without `--reuse`.
    ///   - environment: what the results depend on besides the sources; empty when the toolchain is not known.
    func storeForReuse(state: ReuseState?, environment: String, store earlier: ReuseStore?, declarations: [String: String],
                       results: [MutantResult], commit: RunReport.Commit?, allowed: Bool, checksNotRepeated: [String],
                       warnings: [RunWarning]) -> (storedCount: Int?, warning: RunWarning?) {
        // A state that could not be read (`unlisted`) matches no store: the earlier store is kept as it is
        guard config.reuse, let state, state.unlisted == nil, !environment.isEmpty, allowed, checksNotRepeated.isEmpty,
              !warnings.contains(where: { $0.kind == "stateLeak" }) else { return (nil, nil) }
        let store = Reuse.updated(earlier, environment: environment, state: state, results: results,
                                  declarations: declarations, commit: commit.flatMap { $0.dirty ? nil : $0.sha },
                                  confirmation: config.confirmKills)
        do {
            try store.save(to: reuseStoreURL)
            return (store.entries.count, nil)
        } catch {
            return (nil, RunWarning(kind: "reuseStore", message: "The results for --reuse could not be written to \(reuseStoreURL.path): \(error)"))
        }
    }

    /// Accepted mutants (`config.accepted`): Accepted if not detected, a warning if detected. An entry that no longer
    /// has a mutant gives a warning too: its file is gone, or it was scanned (`allKeys`, not `skipped`) and has no
    /// such key. An entry of an operator that is switched off is not stale: it applies again when the operator is back.
    /// Nothing when no mutant is accepted.
    func acceptance(of results: [Int: MutantResult], allKeys: Set<String>, skipped: [String: String]) -> AcceptanceOutcome {
        var outcome = AcceptanceOutcome()
        let acceptedKeys = config.accepted.keys
        guard !acceptedKeys.isEmpty else { return outcome }
        var killed: [String] = []
        for (id, result) in results where acceptedKeys.contains(result.mutant.key) {
            if result.status.isUndetected {
                outcome.acceptedIDs.append(id)
            } else if result.status.isDetected {
                killed.append(result.mutant.key)
                outcome.warnings.append(RunWarning(kind: "acceptedButKilled", message: "accepted mutant is detected now; remove it from \(AcceptedFile.defaultName)", key: result.mutant.key))
            }
        }
        let scannedFiles = Set(config.files)
        let stale = acceptedKeys.filter { key in
            let parts = key.components(separatedBy: "::")
            let file = parts.first ?? ""
            if parts.count >= 4, let op = MutationOperator(rawValue: parts[2]), !config.generatorOptions.operators.contains(op) { return false }
            // A file that no longer exists (deleted, renamed or moved) has no mutant under its old path, whatever was scanned
            if !FileManager.default.fileExists(atPath: config.root.appendingPathComponent(file).path) { return true }
            return scannedFiles.contains(file) && skipped[file] == nil && !allKeys.contains(key)
        }.sorted()
        for key in stale {
            outcome.warnings.append(RunWarning(kind: "staleAccepted", message: "accepted mutant no longer exists; remove it from \(AcceptedFile.defaultName)", key: key))
        }
        outcome.acceptance = RunReport.Acceptance(killed: killed.sorted(), stale: stale)
        return outcome
    }
}
