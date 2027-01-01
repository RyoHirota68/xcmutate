import Foundation
import MutatorCore

/// What `--reuse` took from its store before the mutants run.
struct ReusePass {
    /// The files of the repository as `--reuse` read them.
    var state: ReuseState
    /// What the results depend on besides the sources; empty when the toolchain is not known.
    var environment: String
    /// The hash of the declaration of each selected mutant, by key.
    var declarations: [String: String]
    var store: ReuseStore?
    /// The results that the decision replayed, among them those that take over a Killed of an earlier run.
    var replayed: [MutantResult]
    /// The mutants whose Killed is taken over: they are not run.
    var reusedIDs: Set<Int>
    var summary: RunReport.ReuseSummary
}

/// The workers of the mutant phase: one per destination.
struct WorkerSetup {
    var workers: [MutantExecutor.Worker]
    /// Two workers share a destination: what is detected there is not final.
    var sharedDestination: Bool
    /// In the order in which they arose.
    var warnings: [RunWarning] = []
}

/// The limits of the runs of the mutant phase.
struct WorkerTimeouts {
    /// The limit of one run of all tests.
    var timeout: Double
    var policy: TimeoutPolicy
    /// `limitsNotInUse`: the limits of narrowed runs and of one test cannot be used.
    var warning: RunWarning?
}

/// How the mutants are run: in shared processes, in processes that the tool starts (`--launch-directly`), or one
/// process per mutant under xcodebuild.
struct ProcessSetup {
    /// The driver and units for shared processes or `--launch-directly`; nil: one process per mutant under xcodebuild.
    var shared: SharedProcess.Setup?
    /// With `--launch-directly`: what its setup took, or why it was not used.
    var launchDirectly: RunDurations.LaunchDirectlyStatistics?
    /// With `--shared-process auto`: what was weighed.
    var choice: RunDurations.SharedProcessChoice?
    /// With `--remove-crash-reports`.
    var cleanup: CrashReportCleanup?
    /// In the order in which they arose.
    var warnings: [RunWarning] = []
}

extension RunSession {
    /// The results of earlier runs (`--reuse`): a reached mutant that an unchanged test killed in unchanged code is not
    /// run again. Without the version of the toolchain (`toolchain` nil) nothing is known to be built as before:
    /// nothing is reused or kept.
    /// - Parameters:
    ///   - active: the mutants that are to run; those of `reached` are the candidates.
    ///   - baselineTests: the tests that the baseline ran (nil: they could not be listed), which a reused Killed needs;
    ///     read only when the toolchain is known.
    func reusePass(selected: [Mutant], active: [Mutant], reached: Set<Int>, sources: [String: String], toolchain: String?,
                   baselineTests: () -> Set<String>?) -> ReusePass {
        let environment = toolchain.map { Reuse.environment(config: config, toolchain: $0) } ?? ""
        let state = ReuseState.scan(root: layout.copyRoot, ignoring: config.reportPaths.union(config.historyPaths), ignoringUntracked: config.progressAndImpactMapPaths,
                                    excluding: copyExclusions, interruptedBy: stop)
        var declarations: [String: String] = [:]
        for mutant in selected {
            if let source = sources[mutant.file] { declarations[mutant.key] = Reuse.declarationHash(source: source, mutant: mutant) }
        }
        let store = ReuseStore.load(reuseStoreURL)
        let candidates = active.filter { reached.contains($0.id) }
        let candidateKeys = Set(candidates.map(\.key))
        let decision = toolchain == nil ? Reuse.Decision(refusal: "the version of the toolchain (\(config.xcode.runner == .swiftpm ? "swift --version" : "xcodebuild -version")) could not be read")
            : Reuse.decide(store: store, environment: environment, state: state,
                           declarations: declarations.filter { candidateKeys.contains($0.key) },
                           baselineTests: baselineTests(), confirmation: config.confirmKills)
        let replayed = Reuse.replay(decision, store: store, mutants: candidates)
        let reusedIDs = Set(replayed.filter { $0.reused == true }.map(\.mutant.id))
        if let refusal = decision.refusal {
            progress("--reuse: nothing is reused: \(refusal)")
        } else {
            progress("--reuse: \(reusedIDs.count) of \(candidates.count) reached mutants take over the Killed of an earlier run; \(candidates.count - reusedIDs.count) are run")
        }
        if !decision.unconfirmed.isEmpty {
            progress("--reuse: \(decision.unconfirmed.count) earlier Killed are run again: they were not confirmed as --confirm-kills \(config.confirmKills.rawValue) asks (detected by the tests that reach the mutant alone, another mode, or stored before the mode was recorded)")
        }
        return ReusePass(state: state, environment: environment, declarations: declarations, store: store, replayed: replayed, reusedIDs: reusedIDs,
                         summary: RunReport.ReuseSummary(reusedCount: reusedIDs.count, refusal: decision.refusal, storedCount: 0))
    }

    /// The workers: the destination given first, any further `--destination`, and simulators created for `--workers`
    /// like the first one (on macOS the workers share the destination). Each simulator is added to `created` as soon as
    /// it exists, so that the caller deletes it whatever happens later; the caller owns them.
    /// - Parameter simulator: the simulator that a destination names, if any; nil: as `simctl` lists them.
    func workerSetup(xcode runXcode: Xcode, xctestrun: URL, created: inout [SimulatorWorkers.Device],
                     simulator: ((String) -> SimulatorCheck.Device?)? = nil) throws -> WorkerSetup {
        let simulator = simulator ?? { SimulatorCheck.simulator(forDestination: $0, interruptedBy: self.stop) }
        var warnings: [RunWarning] = []
        var destinations = [config.xcode.destination] + config.additionalDestinations
        // The rule is for simulators (`swift test` and macOS run no simulator per worker)
        let workerCount = max(config.workers, destinations.count)
        if workerCount > 1, config.xcode.runner == .xcodebuild, simulator(config.xcode.destination) != nil,
           let message = Self.workersAboveMachine(workers: workerCount, cores: ProcessInfo.processInfo.activeProcessorCount,
                                                  memoryGB: Int(ProcessInfo.processInfo.physicalMemory / 1_073_741_824)) {
            progress("warning: \(message)")
            warnings.append(RunWarning(kind: "workersAboveMachine", message: message))
        }
        if config.workers > destinations.count {
            let missing = config.workers - destinations.count
            beginPhase("workers")
            if let udid = simulator(config.xcode.destination)?.udid {
                let removed = SimulatorWorkers.removeOrphans(interruptedBy: stop)
                if !removed.isEmpty { progress("removed \(removed.count) worker simulators left by earlier runs: \(removed.joined(separator: ", "))") }
                progress("creating \(missing) worker simulator\(missing == 1 ? "" : "s") like \(udid)...")
                let made = try SimulatorWorkers.create(count: missing, like: udid, interruptedBy: stop)
                created += made
                destinations += made.map { "id=\($0.udid)" }
                // A new simulator has decided nothing: a permission dialog there stops tests that pass on the first one
                if let problem = SimulatorWorkers.copyPrivacy(from: udid, to: made.map(\.udid), bundles: Xcode.hostBundleIdentifiers(xctestrun: xctestrun), interruptedBy: stop) {
                    let message = "The privacy settings of \(udid) for the app under test could not all be given to the worker simulators (\(problem)). A permission dialog there can stop shared processes and fail tests that pass on \(udid); a worker whose tests do not pass without mutants is not used."
                    progress(message)
                    warnings.append(RunWarning(kind: "workerPrivacy", message: message))
                }
            } else {
                // Not a simulator (macOS): the workers share the destination
                destinations += Array(repeating: config.xcode.destination, count: missing)
            }
        }
        // Test processes that run side by side on one machine can fail each other (a fixed port, a lock file, a
        // file with a fixed name in the temporary directory). What is detected in such a run is not final.
        let sharedDestination = Set(destinations).count < destinations.count
        if sharedDestination {
            let message = Self.sharedDestinationMessage(workers: destinations.count, xcode: config.xcode, confirmKills: config.confirmKills)
            progress(message)
            warnings.append(RunWarning(kind: "sharedDestination", message: message))
        }
        try throwIfStopped()
        let workers = try destinations.enumerated().map { index, destination -> MutantExecutor.Worker in
            var worker = runXcode
            worker.options.destination = destination
            if index > 0 {
                worker.testDerivedDataName = "TestDerivedData-w\(index)"
                // swift test: a build directory of its own, which SwiftPM can lock while the other workers test
                if worker.options.runner == .swiftpm {
                    worker.scratchName = "SwiftPM-w\(index)"
                    try worker.cloneScratchPath(from: runXcode)
                }
            }
            return MutantExecutor.Worker(index: index, xcode: worker)
        }
        return WorkerSetup(workers: workers, sharedDestination: sharedDestination, warnings: warnings)
    }

    /// The limits of the mutant phase, from the baseline. A destination that shares the CPU with others is slower: the
    /// limit grows with the number of workers. A run of narrowed tests gets a limit from the time those tests took in
    /// the baseline (`suiteSeconds`).
    /// - Parameters:
    ///   - log, trace: the log and the trace of the baseline, whose lines of tests give the longest test.
    func workerTimeouts(workers: Int, baseline: ProcessOutcome, suiteSeconds: [String: Double]?, log: URL, trace: URL) -> WorkerTimeouts {
        let workerFactor = config.timeoutFactor * (1 + 0.25 * Double(workers - 1))
        let workerTimeout = baseline.duration * workerFactor + config.timeoutConstant
        // For the checks of the fixture only: behave as if no output of the baseline had shown its tests, so that
        // the times from the result bundle (with --select-tests reach) and the warning (without) are exercised
        let blind = ProcessInfo.processInfo.environment[ToolNaming.environmentPrefix + "IGNORE_BASELINE_TEST_LINES"] != nil
        let timeouts = TimeoutPolicy.make(baselineSeconds: baseline.duration, suiteSeconds: suiteSeconds,
                                          factor: workerFactor, constant: config.timeoutConstant, startupSeconds: blind ? nil : baseline.firstMarkerAfter,
                                          // What one test may take: the longest test of the baseline, or the longest time between two lines of
                                          // tests in its log (which also holds what runs between tests), whichever is longer
                                          longestTestSeconds: [(try? String(contentsOf: log, encoding: .utf8)).flatMap(TimeoutPolicy.longestTest),
                                                               (try? String(contentsOf: trace, encoding: .utf8)).flatMap(TimeoutPolicy.longestTest),
                                                               baseline.longestQuiet]
                                              .compactMap { $0 }.max().flatMap { blind ? nil : $0 })
        var result = WorkerTimeouts(timeout: workerTimeout, policy: timeouts, warning: nil)
        // swift test (--runner swiftpm) runs without the log watch: only the limit of the whole run applies, by design
        if config.xcode.runner == .xcodebuild, let notInUse = timeouts.limitsNotInUse {
            progress("warning: \(notInUse)")
            result.warning = RunWarning(kind: "limitsNotInUse", message: notInUse)
        } else if let inUse = timeouts.limitsInUse {
            // (Said in every run: when these limits were silently off, only the time of the run showed it)
            progress(inUse)
        }
        return result
    }

    /// Whether every suite of the selection has an identifier: a suite without one has no time in `suiteSeconds`, so
    /// its target's tests would be undercounted in the starts of the units (nil: no selection, false).
    static func suitesNamed(_ selector: ReachSelector?) -> Bool {
        selector.map { $0.suites.allSatisfy { !$0.identifier.isEmpty } } ?? false
    }

    /// Shared processes (one per unit: test-plan configuration × unit-test target; a selection with a UI test target
    /// runs alone), or `--launch-directly` (one process per mutant, started by the tool), or neither. What cannot be
    /// used is a warning, and the mutants run one process each under xcodebuild.
    /// - Parameters:
    ///   - toRun: the mutants that are to run and that the baseline reached.
    ///   - expectedTests: the number of tests of the baseline.
    ///   - switchCount: the number of switches of the build.
    func processSetup(toRun: [Mutant], selector: ReachSelector?, timeouts: WorkerTimeouts, baselineSeconds: Double, xcode runXcode: Xcode,
                      xctestrun: URL, workers: WorkerSetup, expectedTests: Int, switchCount: Int) throws -> ProcessSetup {
        var setup = ProcessSetup(cleanup: config.removeCrashReports ? CrashReportCleanup() : nil)
        var sharedChosen = policy.processSharing == .on
        if policy.processSharing == .auto {
            // The second run at the start of a shared process: the suites of the mutants (`MutantExecutor.narrowedGate`)
            var secondRun: Double?
            var reachedSuites: [String]?
            if config.narrowGate, let selector, selector.usable {
                var union: Set<String> = []
                var narrowed = !toRun.isEmpty
                for mutant in toRun {
                    guard let selection = selector.selection(for: mutant.id, evenlyEvaluated: true) else { narrowed = false; break }
                    union.formUnion(selection.onlyTesting)
                }
                if narrowed {
                    reachedSuites = union.sorted()
                    secondRun = timeouts.policy.testSeconds(of: union.sorted())
                }
            }
            let targets = (try? SharedProcess.units(xctestrun: xctestrun, options: runXcode.options).get().map(\.blueprintName)) ?? []
            let suitesNamed = Self.suitesNamed(selector)
            let choice = sharedProcessChoice(targets: targets, toRun: toRun, timeouts: timeouts.policy, baselineSeconds: baselineSeconds,
                                             secondRun: secondRun, reachedSuites: reachedSuites, suitesNamed: suitesNamed, selector: selector)
            setup.choice = choice
            sharedChosen = choice.used
            progress("--shared-process auto\((policy.processSharingOrigin == .byDefault) ? " (the default; --shared-process off: one process per mutant)" : ""): \(choice.reason)")
        }
        // The tool's driver: for shared processes, or for `--launch-directly`
        func prepareSetup(targets: [SharedProcess.Target]) throws -> SharedProcess.Setup {
            let units = try targets.map { target in
                SharedProcess.Unit(target: target, driver: try SharedProcess.buildDriver(for: target, in: sessionsDirectory,
                                                                                         log: logsDirectory.appendingPathComponent("shared-process-driver.log"),
                                                                                         interruptedBy: stop))
            }
            // In separate statements: with the mutants of the tool's own runs in it, one expression took too long to type-check
            var developer = ""
            if let selected = try? Subprocess.capture(["/usr/bin/xcode-select", "-p"], timeout: 60, interruptedBy: stop), selected.status == 0 {
                developer = selected.output.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            // The runtime root of each worker's simulator: `__SIMRUNTIMEROOT__` differs between simulators of different runtimes
            let runtimeRoots = SharedProcess.Placeholders.resolveSimulatorRuntimeRoots(udids: workers.workers.compactMap(\.xcode.simulatorUDID), interruptedBy: stop)
            return SharedProcess.Setup(units: units, originalXctestrun: xctestrun, switchCount: switchCount,
                                       expectedTests: expectedTests, launchTimeout: max(timeouts.timeout, 180),
                                       timeoutFactor: config.timeoutFactor, timeoutConstant: config.timeoutConstant,
                                       placeholders: .init(developerDirectory: developer, productsDirectory: xctestrun.deletingLastPathComponent().path,
                                                           derivedData: derivedData.path,
                                                           simulatorRuntimeRoots: runtimeRoots.roots, unresolvedSimulatorRuntimeRoots: runtimeRoots.unresolved),
                                       directLaunch: policy.sharedDirectLaunch && !developer.isEmpty, names: names,
                                       confirmation: config.confirmKills, cleanup: setup.cleanup)
        }
        if sharedChosen {
            var sharedUnavailable: String?
            switch SharedProcess.units(xctestrun: xctestrun, options: runXcode.options) {
            case let .failure(reason):
                sharedUnavailable = reason.description
            case let .success(targets):
                do {
                    let made = try prepareSetup(targets: targets)
                    setup.shared = made
                    if made.units.count > 1 {
                        progress("shared processes: \(made.units.count) units per round (\(made.units.map(\.target.label).joined(separator: ", ")))")
                    }
                } catch let reason as SharedProcess.Unavailable {
                    sharedUnavailable = reason.description
                }
            }
            if let sharedUnavailable {
                progress("shared processes cannot be used (\(sharedUnavailable)); running every mutant in a process of its own")
                setup.warnings.append(RunWarning(kind: "sharedProcessUnavailable", message: Self.sharedProcessUnavailableMessage(sharedUnavailable, byDefault: (policy.processSharingOrigin == .byDefault))))
            }
            if policy.launchDirectly {
                let message = "--launch-directly was not used: shared processes run the mutants, and they start the test host themselves already."
                progress(message)
                setup.warnings.append(RunWarning(kind: "launchDirectlyUnavailable", message: message))
            }
        } else if policy.launchDirectly {
            var statistics = RunDurations.LaunchDirectlyStatistics()
            let start = Date()
            do {
                let targets = try SharedProcess.units(xctestrun: xctestrun, options: runXcode.options).get()
                if let reason = Self.launchDirectlyUnsupported(targets: targets, simulatorUDID: xcode.simulatorUDID, workers: config.workers,
                                                               destinations: 1 + config.additionalDestinations.count, runner: config.xcode.runner) {
                    throw SharedProcess.Unavailable(reason)
                }
                guard !workers.sharedDestination, workers.workers.allSatisfy({ $0.xcode.simulatorUDID != nil }) else {
                    throw SharedProcess.Unavailable("each worker needs a separate simulator named by id")
                }
                let made = try prepareSetup(targets: targets)
                guard made.directLaunch else { throw SharedProcess.Unavailable("the developer directory (xcode-select -p) is not known") }
                setup.shared = made
            } catch let reason as SharedProcess.Unavailable {
                statistics.unavailable = reason.description
            }
            statistics.driverSeconds = Date().timeIntervalSince(start)
            if let reason = statistics.unavailable {
                let message = "--launch-directly was not used: \(reason). Every mutant was run under xcodebuild."
                progress(message)
                setup.warnings.append(RunWarning(kind: "launchDirectlyUnavailable", message: message))
            } else {
                progress(String(format: "--launch-directly: the driver is ready (%.1fs); each mutant that runs all selected tests runs in a process started by the tool", statistics.driverSeconds))
            }
            setup.launchDirectly = statistics
        }
        return setup
    }
}
