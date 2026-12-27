import Foundation
import MutatorCore

/// Configuration of `run`.
public struct RunConfiguration: Sendable {
    /// Directory to turn into a work copy (default: the git root).
    public var root: URL
    /// Target files (paths relative to root).
    public var files: [String]
    /// Line ranges of the `--since` diff (path relative to root → line ranges). If nil, whole files.
    public var changedLines: [String: [ClosedRange<Int>]]?
    /// Stable keys from `--only`, or the keys of the gaps of `--retry-unresolved`.
    public var onlyKeys: [String]
    /// `--retry-unresolved`: `onlyKeys` are the gaps of an earlier report. The scope is `retry`, and keys that name
    /// no mutant are reported, not a reason to stop (the gaps without a current match are part of the result).
    public var retryingGaps = false
    public var xcode: XcodeOptions
    /// Shell command run in the work copy before the build (XcodeGen, etc.).
    public var prepareCommand: String?
    public var workDirectory: URL
    /// The config file that the run read (`--config`, or the one at the root), whether or not it exists. Its changes do
    /// not make the working tree dirty (`RunSession.commit(of:ignoring:)`).
    public var configFile: URL?
    /// `--progress-file`, which the run writes from its start. Its changes do not make the working tree dirty either.
    public var progressFile: URL?
    public var timeoutFactor: Double
    public var timeoutConstant: Double
    public var baselineTimeout: Double
    public var maxRebuilds: Int
    public var keepResultBundles: Bool
    public var generatorOptions: GeneratorOptions
    /// `--select-tests auto`: finds the tests corresponding to the target files and passes them to `-only-testing`.
    public var selectTestsAutomatically: Bool = false
    /// `--select-tests impact --impact-map <file>`: the tests are the suites that the map says ran the files changed
    /// since its commit, and the suites of changed test files (`ImpactMap`); reach narrowing applies within them.
    public var impactMap: URL?
    /// `--write-impact-map <file>`: write the map of this run's baseline (needs `--select-tests reach`).
    public var writeImpactMap: URL?
    /// `--select-tests reach`: records per-test reach in the baseline and, for each mutant, runs only the suites of
    /// the tests that reached it.
    public var selectTestsByReach: Bool = false
    /// `--select-tests` was typed on the command line (any mode, `none` included). With the config file's
    /// `selectTests` and the profile in `settings`, it tells a selection that was chosen from one that was left to the
    /// default: the run's next step (`NextStep`) suggests none over a chosen one.
    public var selectTestsGiven = false
    /// Accepted mutants (xcmutate.accepted.json).
    public var accepted: AcceptedFile = AcceptedFile()
    /// SPM package cache (a `SourcePackages` directory). Cloned if DerivedData does not have one.
    public var packageCache: URL?
    /// Maximum number of builds when bisecting compile errors that cannot be identified from diagnostics.
    public var maxBisectBuilds: Int = 16
    /// The unit copied into the work copy (the git repository root). If nil, `root`. `root` must be inside it.
    /// Lets projects that reference things outside `root` by relative path (such as `../Shared/Base.xcconfig`) be built
    /// in the work copy as long as they are inside the same repository.
    public var copyRoot: URL?
    /// Continues from the record of the previous run (`<work-dir>/journal/observations.jsonl`).
    public var resume = false
    /// Unfinished runs of this root in other default work directories, given up when this run (without `--resume`)
    /// starts its journal (`WorkDirectoryInfo.giveUp`).
    public var giveUpUnfinished: [WorkDirectoryInfo.UnfinishedRun] = []
    /// Warnings found by the caller (CLI) (unknown keys in the config file, files excluded although they are in the diff, etc.).
    public var initialWarnings: [RunWarning] = []
    /// Files excluded from the targets (listed in the report).
    public var excluded = RunReport.Excluded()
    /// Caller-side configuration strings added to the record fingerprint (contents of the config file and the accepted file, etc.).
    public var fingerprintParts: [String] = []
    /// Files left out of the record fingerprint (output destinations of the reports this tool writes; absolute paths).
    public var fingerprintIgnoredPaths: Set<String> = []
    /// `--history`: the file, as absolute paths (as given and resolved). The run writes it, so an untracked one is
    /// left out of the fingerprint that `--resume` compares.
    public var historyPaths: Set<String> = []
    /// `--shared-process`: run several mutants in one test process where that can be done without changing verdicts.
    public var sharedProcess = false
    /// `--shared-process auto`: decide after the baseline whether shared processes are expected to save time
    /// (`SharedProcessChoice`); `sharedProcess` is false then.
    public var sharedProcessAuto = false
    /// True when none of `--shared-process`, `--shared-process auto` and `--shared-process off` was given, so that the
    /// mode is the default (`auto`): the messages say so and how to leave shared processes out.
    public var sharedProcessByDefault = false
    /// False (`--no-narrow-gate`): both runs without mutants at the start of a shared process run the whole selection.
    /// True: with narrowed tests, the second runs only the suites of the process's mutants.
    public var narrowGate = true
    /// With shared processes: a mutant run by itself against all selected tests runs in a process with the tool's
    /// driver and stops at its first failing test (`--no-stop-at-first-failure`: false, every such run goes to the end
    /// under `xcodebuild`).
    public var stopAtFirstFailure = true
    /// With `--select-tests reach`: a mutant that runs by itself against all selected tests runs first, by themselves,
    /// the suites of the tests that detected other mutants of its declaration (or it, in the run that `--reuse`
    /// keeps), when the baseline's times say that this is likely to save time (`LikelyKillers`). False:
    /// `--no-killer-suites-first`.
    public var killerSuitesFirst = true
    /// `--stop-when-gate-decided`: the requested gates; the run stops when their result can no longer change.
    public var stopWhenGateDecided: Gate?
    /// The run options that came from the config file (for the report).
    public var settings: RunReport.Settings?
    /// The arguments that find the mutants again and build and test as this run did (for the report).
    public var reproduction: RunReport.Reproduction?
    /// `--trust-shared-survivors`: do not run again, alone, the mutants whose tests passed in a shared process.
    public var trustSharedSurvivors = false
    /// `--workers`: number of test destinations that run mutants at the same time.
    public var workers = 1
    /// `--no-direct-launch` (false): with `--shared-process`, let `xcodebuild` start every test process. By default
    /// the tool starts the test host itself for shared processes and for the confirmation of survivors, which is
    /// faster; `xcodebuild` still starts every run that decides Killed alone, Crash or Timeout.
    public var directLaunch = true
    /// `--launch-directly` (experimental): without shared processes, each mutant that runs against all selected tests
    /// runs in a new test process that the tool starts itself, with the mutant on from the start, and stops at its
    /// first failing test. Only for one worker and one app-hosted unit-test target on an iOS simulator; a run that
    /// gives no clear answer there is made again under `xcodebuild`.
    public var launchDirectly = false
    /// `--remove-crash-reports`: after the final baseline, move the crash reports that test hosts started by the tool
    /// on a simulator wrote from `~/Library/Logs/DiagnosticReports` into the run's logs (`CrashReportCleanup`).
    public var removeCrashReports = false
    /// `--record-infection` (on by default): after every verdict, one more run of the tests that reach the observed
    /// survivors records whether their mutated values ever differed from the original ones (`InfectionObservation`),
    /// and the reports tell the two kinds of Survived apart with it. Nothing that decides a verdict depends on it.
    public var recordInfection = true
    /// `--reuse`: take over the Killed of an earlier run for mutants whose result cannot have changed (`Reuse`).
    public var reuse = false
    /// Destinations after the first (`--destination` given more than once). Workers beyond these are simulators
    /// that the tool creates like the first destination and deletes at the end.
    public var additionalDestinations: [String] = []
    /// `--confirm-kills`: when a failing run is taken as the mutant's doing.
    public var confirmKills = KillConfirmation.auto
    /// With `--select-tests reach` (off with `--no-recheck-survivors`): a mutant that survives the tests that reach it is run once
    /// more against the whole selection before it is reported as Survived.
    public var recheckSurvivors = false
    /// `--max-mutants`: at most this many mutants are examined, chosen by their stable keys (`MutantSample`).
    public var maxMutants: Int?
    /// `--shard k/n`: only the mutants of share k of n (`ShardAssignment`), after `--only` and `--max-mutants`.
    public var shard: (index: Int, count: Int)?
    /// `--time-limit`: seconds after which the run is cut short and reports what it has, and the text the user gave.
    public var timeLimit: Double?
    public var timeLimitText: String?
    /// The files to mutate were named on the command line (the report then says `scope: files`, not `all`).
    public var filesWereGiven = false

    public init(root: URL, files: [String], changedLines: [String: [ClosedRange<Int>]]?, onlyKeys: [String],
                xcode: XcodeOptions, prepareCommand: String?, workDirectory: URL,
                timeoutFactor: Double = 3, timeoutConstant: Double = 30, baselineTimeout: Double = 1800,
                maxRebuilds: Int = 5, keepResultBundles: Bool = false,
                generatorOptions: GeneratorOptions = GeneratorOptions()) {
        self.root = root
        self.files = files
        self.changedLines = changedLines
        self.onlyKeys = onlyKeys
        self.xcode = xcode
        self.prepareCommand = prepareCommand
        self.workDirectory = workDirectory
        self.timeoutFactor = timeoutFactor
        self.timeoutConstant = timeoutConstant
        self.baselineTimeout = baselineTimeout
        self.maxRebuilds = maxRebuilds
        self.keepResultBundles = keepResultBundles
        self.generatorOptions = generatorOptions
    }
}

/// Which stage it stopped at (with the location of the log showing the cause).
public enum RunError: Error, CustomStringConvertible {
    case stage(String, String, log: String?)
    /// Interrupted before any result was produced (during the build or the baseline).
    case interrupted

    public var description: String {
        switch self {
        case let .stage(stage, message, log):
            "[\(stage)] \(message)" + (log.map { "\n  log: \($0)" } ?? "")
        case .interrupted:
            "interrupted before any mutant was run"
        }
    }

    /// `[baseline]`: tests fail without any mutant (a problem on the project side).
    public var isBaselineFailure: Bool {
        if case let .stage(stage, _, _) = self { return stage == "baseline" }
        return false
    }
}

/// Layout inside the work directory.
public struct RunLayout: Sendable {
    /// The unit copied into the work copy (the git repository root, or `root`).
    public let copyRoot: URL
    /// The work copy (`<work-dir>/src`; a copy of `copyRoot`).
    public let sourceDirectory: URL
    /// `root` inside the work copy. Target file paths, `--project` and the like are relative to this.
    public let rootInCopy: URL

    public init(root: URL, copyRoot: URL?, workDirectory: URL) {
        sourceDirectory = workDirectory.appendingPathComponent("src")
        let rootPath = root.standardizedFileURL.resolvingSymlinksInPath().path
        if let copyRoot {
            let copyPath = copyRoot.standardizedFileURL.resolvingSymlinksInPath().path
            if rootPath == copyPath {
                self.copyRoot = copyRoot
                rootInCopy = sourceDirectory
                return
            }
            if rootPath.hasPrefix(copyPath + "/") {
                self.copyRoot = copyRoot
                rootInCopy = sourceDirectory.appendingPathComponent(String(rootPath.dropFirst(copyPath.count + 1)))
                return
            }
        }
        self.copyRoot = root
        rootInCopy = sourceDirectory
    }
}

enum ProgressOutput {
    /// True inside the tool's own unit tests (the test process has XCTest loaded; the tool's executable never has):
    /// the lines that tests of the executor make the tool print (warnings they provoke on purpose among them) would
    /// otherwise be mixed into the output of `swift test` and read like failures.
    static let silent: Bool = NSClassFromString("XCTestCase") != nil && ProcessInfo.processInfo.environment["XCMUTATE_TEST_PROGRESS"] == nil
}

/// Performs "generation → work copy → instrumentation → build-for-testing (rebuilding after removing what does not compile) →
/// baseline (recording reach) → canary → test-without-building per mutant".
public final class RunSession {
    /// Environment variable that `--prepare` commands receive: the original `--root` (the command itself runs in the copy).
    public static let originalRootEnvironmentVariable = ToolNaming.environmentPrefix + "ORIGINAL_ROOT"

    let config: RunConfiguration
    /// How the run starts test processes and selects tests (`ExecutionPolicy`), resolved once from `config`.
    let policy: ExecutionPolicy
    let layout: RunLayout
    /// `root` inside the work copy (where the target files are rewritten).
    let sourceDirectory: URL
    let journal: Journal
    let derivedData: URL
    let resultsDirectory: URL
    let tracesDirectory: URL
    let logsDirectory: URL
    private let runCountLock = NSLock()
    private var runCounts: [Int: Int] = [:]
    let sessionsDirectory: URL
    /// Killed results kept for later runs (`--reuse`).
    let reuseStoreURL: URL
    let xcode: Xcode
    /// The environment variables of this run's embedding (`Instrumenter.EnvironmentNames`).
    let names: Instrumenter.EnvironmentNames
    /// The text of each file as last instrumented, and the positions of the mutated branches (used to identify compile errors).
    var branchMaps: [String: (text: String, branches: [Int: ByteRange])] = [:]
    /// The mutants whose switch can compare the mutated value with the original one (`--record-infection`).
    var observing: Set<Int> = []
    /// Where the copies of the mutated versions that the comparisons hold lie, per file (`Instrumenter.instrumentWithRanges`).
    var copyMaps: [String: [Int: ByteRange]] = [:]

    /// The lock of the work directory, when the caller took it already (it chose the default directory by
    /// taking the first one that no other run holds). Otherwise `run()` takes it.
    public var heldLock: WorkDirectoryLock?

    /// Whether this run has been cut short, and why: by the time limit, a decided gate or a signal that the command line
    /// routed to it (`InterruptHandler`). It belongs to this run alone; another session in the process has its own.
    public let stop: RunStop

    /// Where this run's phases, progress lines and mutants go. The run ends the phase it began when `run()` returns or
    /// throws; the file and its `runEnd` belong to the caller (`ProgressRecorder`).
    public let recorder: ProgressRecorder
    /// The phase that this run began last, for ending it when the run returns.
    private var phaseID: UInt64?

    /// - Parameters:
    ///   - stop: The stop of the run; the command line gives the one that its signal handler reaches. One stop serves
    ///     one run: a stop that was set stays set.
    ///   - progress: Where the run's progress goes; the command line gives the recorder of its command.
    public init(config: RunConfiguration, stop: RunStop = RunStop(), progress: ProgressRecorder = .process) {
        self.config = config
        policy = ExecutionPolicy(config)
        self.stop = stop
        recorder = progress
        let work = config.workDirectory
        layout = RunLayout(root: config.root, copyRoot: config.copyRoot, workDirectory: work)
        sourceDirectory = layout.rootInCopy
        journal = Journal(url: work.appendingPathComponent("journal/observations.jsonl"))
        derivedData = work.appendingPathComponent("DerivedData")
        resultsDirectory = work.appendingPathComponent("results")
        tracesDirectory = work.appendingPathComponent("traces")
        logsDirectory = work.appendingPathComponent("logs")
        sessionsDirectory = work.appendingPathComponent("shared-process")
        reuseStoreURL = work.appendingPathComponent("reuse/killed.json")
        xcode = Xcode(options: config.xcode, derivedData: derivedData, stop: stop)
        names = Instrumenter.EnvironmentNames(token: Instrumenter.EnvironmentNames.token(
            forWorkDirectory: work.standardizedFileURL.resolvingSymlinksInPath().path))
    }

    /// A progress line of this run.
    func progress(_ message: String) { recorder.print(message) }

    /// A phase of this run begins (the one before ends).
    private func beginPhase(_ name: String, hint: (() -> String?)? = nil) {
        phaseID = recorder.begin(name, hint: hint)
    }

    /// The phase that this run began last ends, if it is still open, and its hint is let go.
    private func endPhase() {
        if let phaseID { recorder.end(phaseID) }
        phaseID = nil
    }

    public func run() throws -> RunReport {
        defer {
            endPhase()
            journal.close()
        }
        let totalStart = Date()
        var durations = RunDurations()
        var warnings: [RunWarning] = config.initialWarnings
        let fm = FileManager.default
        // Contradictory fields of a caller of the library stop the run before anything is created
        try ExecutionPolicy.validate(config)
        // Nothing is deleted or created before the work directory is known to be the tool's own and not in use
        if let refusal = WorkDirectoryGuard.refusal(directory: config.workDirectory, root: config.root, copyRoot: config.copyRoot,
                                                    ignoredByGit: { WorkDirectoryGuard.gitIgnores($0, in: self.config.copyRoot ?? self.config.root, interruptedBy: self.stop) }) {
            throw RunError.stage("work-dir", refusal.description, log: nil)
        }
        let workLock: WorkDirectoryLock
        if let heldLock {
            workLock = heldLock
        } else {
            do {
                workLock = try WorkDirectoryLock.acquire(config.workDirectory, purpose: "run")
            } catch let busy as WorkDirectoryLock.Busy {
                throw RunError.stage("work-dir", busy.description, log: nil)
            }
        }
        defer { workLock.release() }
        // xcodebuild leaves lock files for this DerivedData directory in the temporary directory (removed while the
        // work directory is still locked, so that no other run is building there). By name: listing the temporary
        // directory could take many seconds, after --time-limit and Ctrl-C too
        defer { PackageLockFiles.removeKnown(derivedData: derivedData) }
        // --workers with a simulator by name that is not one simulator here: not a Mac, where the workers would share
        // the destination, but a destination to name better (checked before the build, not after the baseline)
        if config.workers > 1 + config.additionalDestinations.count, let json = SimulatorWorkers.listJSON(interruptedBy: stop),
           let refusal = SimulatorCheck.workersRefusal(forDestination: config.xcode.destination, simctlJSON: json) {
            throw RunError.stage("workers", refusal, log: nil)
        }
        WorkDirectoryInfo.write(to: config.workDirectory, root: config.root, interruptedBy: stop)
        // The logs of the run before this one are kept, one generation of them, in `logs-previous`: a log that is
        // looked for only after the next run has started was gone before (the one run in which a crashing mutant
        // became a Timeout could not be explained for that reason). `clean` removes both with the work directory.
        let previousLogs = logsDirectory.deletingLastPathComponent().appendingPathComponent("logs-previous")
        if (try? fm.contentsOfDirectory(atPath: logsDirectory.path))?.isEmpty == false {
            try? fm.removeItem(at: previousLogs)
            try? fm.moveItem(at: logsDirectory, to: previousLogs)
        }
        for dir in [resultsDirectory, tracesDirectory, logsDirectory] {
            try? fm.removeItem(at: dir)
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }

        // 1. Generation and selection (only reads the sources in the user's working tree; does not rewrite them)
        var start = Date()
        let selection = try SelectedMutants.make(config, say: progress)
        warnings += selection.warnings
        let sources = selection.sources
        let selected = selection.selected
        let allKeys = selection.allKeys
        let ignored = selection.ignored
        let skipped = selection.skipped
        let sampling = selection.sampling
        let sampleRanks = selection.sampleRanks
        let shardInfo = selection.shard
        let macroTargetFiles = selection.macroTargetFiles
        let nextID = selection.switchCount
        var testSelection: RunReport.TestSelection?
        var acceptance: RunReport.Acceptance?
        durations.generationSeconds = Date().timeIntervalSince(start)
        progress("\(selected.count) mutant\(selected.count == 1 ? "" : "s") in \(config.files.count) file\(config.files.count == 1 ? "" : "s") (\(ignored.count) ignored)")
        let timeLimit = config.timeLimit.map { TimeLimit(seconds: $0, describedAs: config.timeLimitText ?? "\(Int($0))s", stopping: stop) }
        defer { timeLimit?.cancel() }
        /// The warning of a run that was cut short: by the time limit, or by a signal.
        func cutShort(_ what: String) -> RunWarning {
            if let decision = stop.gateDecision {
                return RunWarning(kind: "gateDecided", message: "The gate's result was decided before every mutant had run (\(decision); --stop-when-gate-decided)\(what)")
            }
            return stop.timeLimitReached
                ? RunWarning(kind: "timeLimit", message: "The time limit (--time-limit \(config.timeLimitText ?? "")) was reached\(what)")
                : RunWarning(kind: "interrupted", message: "The run was interrupted\(what)")
        }

        var results: [Int: MutantResult] = [:]
        func record(_ m: Mutant, _ status: MutantStatus, killedBy: [String] = [], duration: Double? = nil, attempts: Int = 0, detail: String? = nil,
                    attribution: CompileAttribution? = nil) {
            var result = MutantResult(mutant: m, status: status, killedBy: killedBy, durationSeconds: duration, attempts: attempts, detail: detail)
            if status == .compileError { result.collateral = MutantResult.compileError(m, detail: detail, attribution: attribution).collateral }
            results[m.id] = result
        }
        var interrupted = false
        // The check that the run was stopped in after its last mutant, and the checks of the earlier run that --resume
        // continues that cannot be repeated (#474)
        var stoppedCheck: RunEnd.Phase?
        var checksNotRepeated: [String] = []
        func noteChecksNotRepeated(_ places: [String]) {
            guard !places.isEmpty else { return }
            checksNotRepeated = places
            let message = "The earlier run ended before its check for state left by earlier runs had an outcome on \(places.joined(separator: ", ")). This run cannot repeat that check (it makes the work copy anew, the simulators made for workers are gone, and a destination may have run other work since): the results of the earlier run stand without it, a gate is not confirmed (exit code 7), and they are not kept for --reuse. Run again without --resume to have them checked."
            progress("warning: " + message)
            warnings.append(RunWarning(kind: "checkNotRepeated", message: message))
        }
        var pending: [String] = []
        var resumedCount = 0
        var reuseSummary: RunReport.ReuseSummary?
        let commit = Self.commit(of: config.root, ignoring: ownPaths, configFiles: configPaths, interruptedBy: stop)?.commit

        // What the run after the verdicts learned about infection; nil until it passed (or with --no-record-infection)
        var infection: InfectionRecord?
        // The test during which that run first saw a different value, for the survivors where its trace shows it
        var infectedBy: [Int: String] = [:]
        /// The last report, made once on each way out of the run that returns one. Before it is built, what the
        /// infection run observed is written into the survivors' results (after acceptance, which may make a
        /// survivor Accepted), and the warning about NotActivated is added from the selected results.
        let nextStepRequested = NextStep.Requested(config: config)
        func finalize(baseline: RunReport.Baseline?) -> RunReport {
            if config.recordInfection, baseline != nil {
                for (id, result) in results where result.status == .survived {
                    let known = Self.infection(of: result.mutant, observed: observing, record: infection)
                    results[id]?.infection = known
                    results[id]?.infectedBy = Self.infectedBy(of: result.mutant, infection: known, witnesses: infectedBy)
                }
            }
            let selectedResults = selected.compactMap { results[$0.id] }
            if let warning = FinalReport.notActivatedWarning(selectedResults) { warnings.append(warning) }
            return FinalReport(
                scope: config.retryingGaps ? "retry" : config.onlyKeys.isEmpty ? (config.changedLines == nil ? (config.filesWereGiven ? "files" : "all") : "diff") : "only",
                root: config.root.path, files: config.files, skippedFiles: skipped, baseline: baseline, durations: durations,
                results: selectedResults,
                // With --only, only the specified mutants are targeted, so the list of exclusions is not included
                ignored: config.onlyKeys.isEmpty ? ignored : [], warnings: warnings,
                testSelection: testSelection, acceptance: acceptance, generator: config.generatorOptions.settingsDescription,
                started: totalStart, finished: Date(), commit: commit, interrupted: interrupted,
                timeLimitReached: stop.timeLimitReached, gateDecision: stop.gateDecision, stoppedCheck: stoppedCheck, checksNotRepeated: checksNotRepeated,
                sampling: sampling, shard: shardInfo, pendingKeys: pending, resumedCount: resumedCount, reuse: reuseSummary,
                settings: config.settings, reproduction: config.reproduction, excluded: config.excluded,
                macroTargetFiles: macroTargetFiles, filesGiven: config.filesWereGiven, requested: nextStepRequested).build()
        }

        if selected.isEmpty {
            progress("no mutants to run")
            return finalize(baseline: nil)
        }

        // Record (journal): start anew, or continue from the previous run with --resume
        // One reading of the repository for the fingerprint and for what it says changed
        let (fingerprint, fingerprintComponents) = RunFingerprint.snapshot(copyRoot: layout.copyRoot, parts: fingerprintParts(selected), ignoring: config.fingerprintIgnoredPaths, interruptedBy: stop)
        if config.resume {
            guard journal.load(), let header = journal.header else {
                throw RunError.stage("resume", "no journal of an earlier run in \(journal.url.path); run without --resume", log: nil)
            }
            guard header.fingerprint == fingerprint else {
                let changed = RunFingerprint.differences(earlier: header.components, now: fingerprintComponents).map { "What changed: \($0). " } ?? ""
                throw RunError.stage("resume", "the sources, the options or the tool version changed since the run that was started at \(header.startedAt) (tool \(header.toolVersion)); its results cannot be continued. \(changed)Run without --resume, or with the same options and sources as then", log: nil)
            }
            // The fingerprint holds the form of the journal, so this is the second line of defence
            guard !journal.hasOlderObservations else {
                throw RunError.stage("resume", "the journal of the run that was started at \(header.startedAt) (tool \(header.toolVersion)) records one observation per line, a form this version does not continue: a line may be half of a mutant's result. Run without --resume to start anew", log: nil)
            }
            progress("resuming the run started at \(header.startedAt): \(journal.settled.count) mutants already observed, \(journal.compileErrors.count) known compile errors")
            // What the journal recorded about the checks of the earlier runs, before this run adds its own
            let earlierChecks = journal.stoppedChecks
            noteChecksNotRepeated(Self.checksNotRepeated(earlierChecks))
            // What the earlier run saw before it was stopped stays in the report
            for leak in earlierChecks.flatMap({ $0.stateLeaks ?? [] }) where !warnings.contains(leak) {
                warnings.append(leak)
            }
        } else {
            // A run that was stopped before its end left results that --resume would use; starting anew discards them
            let earlier = Journal(url: journal.url)
            if earlier.load(), let header = earlier.header, !earlier.finished, earlier.recordedCount > 0 {
                if header.fingerprint == fingerprint {
                    progress("note: the run started at \(header.startedAt) with the same sources and options did not finish; its \(earlier.recordedCount) results are discarded now. --resume would have continued from them")
                } else if let root = header.components?["root"], root != fingerprintComponents["root"] {
                    // Without --work-dir this happens only when every default directory of the repository is taken
                    // (`WorkDirectoryInfo.choose` skips those that hold such a run); with --work-dir, when two roots share one
                    progress("note: this work directory held a run with another --root that started at \(header.startedAt) and did not finish; its \(earlier.recordedCount) results are discarded now, and --resume cannot continue it any more")
                }
            }
            // Only now, when the run is past its checks and starts its own record: a run that stops earlier leaves them
            for note in WorkDirectoryInfo.giveUp(config.giveUpUnfinished, root: config.root, now: config.workDirectory) { progress("note: " + note) }
            try journal.start(fingerprint: fingerprint, components: fingerprintComponents)
        }
        func stopIfInterrupted() throws {
            if stop.isStopped { throw RunError.interrupted }
        }

        // 2. Work copy
        start = Date()
        beginPhase("work copy")
        let copied = try WorkCopy.create(from: layout.copyRoot, to: layout.sourceDirectory, interruptedBy: stop)
        // Clone the SPM package cache into DerivedData's default location (SourcePackages).
        // Some projects have build scripts that reference `$BUILD_DIR/../../SourcePackages`, so this is
        // more reliable than pointing elsewhere with -clonedSourcePackagesDirPath.
        if let cache = config.packageCache {
            let target = derivedData.appendingPathComponent("SourcePackages")
            if !FileManager.default.fileExists(atPath: target.path) {
                try FileManager.default.createDirectory(at: derivedData, withIntermediateDirectories: true)
                let log = logsDirectory.appendingPathComponent("package-cache.log")
                let outcome = try Subprocess.run(["/bin/cp", "-cR", cache.path, target.path], logPath: log.path, interruptedBy: stop)
                guard outcome.status == 0 else {
                    throw RunError.stage("prepare", "failed to clone the package cache \(cache.path)", log: log.path)
                }
                progress("package cache cloned into \(target.path)")
            }
        }
        if let command = config.prepareCommand {
            let log = logsDirectory.appendingPathComponent("prepare.log")
            // Pass the original root in an environment variable so that ignored files (generated artifacts, secret settings) can be copied from their original location
            let outcome = try Subprocess.run(["/bin/sh", "-c", command], cwd: sourceDirectory.path,
                                             environment: [RunSession.originalRootEnvironmentVariable: config.root.path], logPath: log.path, interruptedBy: stop)
            try stopIfInterrupted()
            guard outcome.status == 0 else {
                throw RunError.stage("prepare", "prepare command failed with status \(outcome.status)", log: log.path)
            }
        }
        // --package: xcodebuild builds a workspace or project that it finds in the package directory instead of the
        // package (it has no option that names a package), so those are removed from the copy, after the command
        var removedBesidePackage: [String] = []
        if config.xcode.runner == .xcodebuild, config.xcode.container.isEmpty, let directory = config.xcode.workingDirectory {
            removedBesidePackage = try PackageContainers.remove(in: URL(fileURLWithPath: directory), insideCopy: layout.sourceDirectory)
            if !removedBesidePackage.isEmpty {
                progress("work copy: removed \(removedBesidePackage.joined(separator: ", ")) beside Package.swift in the copy, so that xcodebuild builds the package (--package)")
            }
        }
        durations.copySeconds = Date().timeIntervalSince(start)
        progress("work copy: \(copied) files at \(layout.sourceDirectory.path)")

        // 3. Instrumentation and build. Mutants that do not compile are removed and the build is repeated
        var active = selected
        observing = config.recordInfection ? InfectionObservation.observable(selected, sources: sources) : []
        var observationDropped = 0
        var observationRounds = 0
        // Those known from the previous record not to compile are removed from the start
        var resumedLineMutants: [Mutant] = []
        if config.resume {
            resumedLineMutants = selected.filter { journal.compileErrors[$0.key]?.attribution == .line }
            for mutant in selected {
                if let failure = journal.compileErrors[mutant.key] { record(mutant, .compileError, detail: failure.detail, attribution: failure.resumedAttribution) }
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
            if CompilerDiagnostic.errors(inLog: text).isEmpty {
                throw RunError.stage("build", Self.buildFailureWithoutCompilerErrors(log: text, destination: config.xcode.destination,
                                                                                    destinationSource: Self.source(of: "destination", settings: config.settings),
                                                                                    githubActions: DestinationAdvice.onGitHubActions,
                                                                                    removedBesidePackage: removedBesidePackage)
                                     + missingFileHint(inLog: text), log: log.path)
            }
            return text
        }
        func recordCompileError(_ culprit: CompileCulprit) throws {
            record(culprit.mutant, .compileError, detail: culprit.detail, attribution: culprit.attribution)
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
        // A simulator that is not booted is booted and shut down by xcodebuild for every test run: a destination that
        // is shut down is booted once, while the build runs, and shut down again when the run ends (also after an
        // interrupt or a failure). One that is booted is left as it is.
        let destinationBoot = DestinationBoot(simctl: DestinationBoot.liveSimctl(stop), say: recorder.print)
        defer { destinationBoot.restore() }
        if config.xcode.runner == .xcodebuild {
            destinationBoot.start(destinations: [config.xcode.destination] + config.additionalDestinations)
        }
        var xctestrun: URL?
        var otherXctestruns: [URL] = []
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
            let outcome = try xcode.buildForTesting(resultBundle: bundle, log: log)
            try stopIfInterrupted()
            durations.buildSeconds += outcome.duration
            durations.buildCount += 1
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
                (xctestrun, otherXctestruns) = xcode.xctestrun(since: firstBuildStart)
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
                        let (built, checkLog) = try build(active + extra, label: "checking \(extra.count) mutant\(extra.count == 1 ? "" : "s") removed with others for a build error on their line...")
                        if built { return true }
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
                let lastBuilt = checked.lastBuilt
                for m in compiling { results[m.id] = nil }
                active += compiling
                if !compiling.isEmpty { progress("\(compiling.count) mutant\(compiling.count == 1 ? "" : "s") removed with others compile\(compiling.count == 1 ? "s" : ""): back in the run") }
                if lastBuilt {
                    (xctestrun, otherXctestruns) = xcode.xctestrun(since: firstBuildStart)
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
            warnings.append(RunWarning(kind: "compileErrorLineUnresolved", message: message))
        }
        if let warning = Self.resumedLineWarning(resumedLineMutants) {
            progress("warning: " + warning.message)
            warnings.append(warning)
        }
        if !unresolvedLines.isEmpty {
            let count = unresolvedLines.reduce(0) { $0 + $1.count }
            let places = unresolvedLines.map { "\($0.line.file):\($0.line.line)" }
            let message = "\(count) mutants on \(unresolvedLines.count) line\(unresolvedLines.count == 1 ? "" : "s") with build errors in none of their mutated branches were removed without being examined: \(unresolvedReasons.joined(separator: "; ")) (\(places.prefix(3).joined(separator: ", "))\(places.count > 3 ? ", …" : ""))"
            progress("warning: " + message)
            warnings.append(RunWarning(kind: "compileErrorLineUnresolved", message: message))
        }
        if observationDropped > 0 {
            warnings.append(RunWarning(kind: "infectionCheckDropped", message: "The build failed with the infection check of \(observationDropped) mutants and was repeated without it; Survived among them are reported without telling whether the tests changed the mutated value."))
        }
        guard let xctestrun else {
            if config.xcode.runner == .swiftpm {
                throw RunError.stage("build", Xcode.missingSwiftPMTestProducts(scratchPath: xcode.scratchPath), log: nil)
            }
            throw RunError.stage("build", "build succeeded but no .xctestrun was found under \(derivedData.path)/Build/Products", log: nil)
        }

        // A scheme with several test plans builds one .xctestrun file per plan. Which one is used must not be a silent choice
        if !otherXctestruns.isEmpty, config.xcode.testPlan == nil {
            let message = "The build produced \(otherXctestruns.count + 1) .xctestrun files (one per test plan of the scheme). Used: \(xctestrun.lastPathComponent) (the one written last); not used: \(otherXctestruns.map(\.lastPathComponent).joined(separator: ", ")). Name the plan with --test-plan <name>."
            progress("warning: " + message)
            warnings.append(RunWarning(kind: "testPlanChoice", message: message))
        }

        // Test selection
        var runXcode = xcode
        var impactMapDigest: String?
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

        // If the test plan has several configurations, the tests run in every configuration for each mutant (the time is multiplied by the number of configurations)
        let configurations = Xcode.testConfigurationNames(xctestrun: xctestrun)
        if configurations.count > 1, !config.xcode.extraTestArguments.contains("-only-test-configuration") {
            progress("note: the test plan has \(configurations.count) configurations (\(configurations.joined(separator: ", "))); every mutant runs the tests once per configuration. If the code under test does not depend on them, --only-test-configuration <name> cuts the time per mutant accordingly")
        }

        for message in destinationBoot.wait(source: Self.source(of: "destination", settings: config.settings), githubActions: DestinationAdvice.onGitHubActions) {
            progress(message)
        }
        try stopIfInterrupted()

        // 4. Baseline: all tests must pass with all mutants off. The reached switches are recorded at the same time
        // --confirm-kills restore: the copy of the destination that later replaces the runs without mutants, taken
        // with the app installed and right before the baseline (whose pass is what the restored state stands for)
        var restore: SimulatorRestore?
        if config.confirmKills == .restore {
            switch prepareRestore(xctestrun: xctestrun, xcode: runXcode) {
            case let .success(made):
                restore = made
                progress("--confirm-kills restore: a copy of the app's containers and the simulator's keychain was taken; it replaces the runs without mutants after runs that did not pass")
            case let .failure(reason):
                let message = "--confirm-kills restore cannot be used (\(reason.description)); the tests are run without mutants after runs that did not pass, as with auto"
                progress(message)
                warnings.append(RunWarning(kind: "restoreUnavailable", message: message))
            }
        }
        let baselineTrace = tracesDirectory.appendingPathComponent("baseline.trace")
        let baselineLog = logsDirectory.appendingPathComponent("baseline.log")
        let baselineTestLogs = { RunProgress.testLogs(baselineLog.path, trace: self.policy.narrowsByReach ? baselineTrace.path : nil) }
        beginPhase("baseline", hint: { RunProgress.testProgress(inLogs: baselineTestLogs())?.text("so far") })
        progress("baseline (all mutants off, recording reached switches\(policy.narrowsByReach ? " per test" : ""))...")
        let baselineBundle = resultsDirectory.appendingPathComponent("baseline.xcresult")
        let baselineOutcome = try runXcode.testWithoutBuilding(
            xctestrun: xctestrun,
            environment: ["TEST_RUNNER_\(names.trace)": baselineTrace.path]
                .merging(policy.narrowsByReach ? ["TEST_RUNNER_\(names.testTrace)": "1"] : [:]) { $1 },
            resultBundle: baselineBundle, log: baselineLog, timeout: config.baselineTimeout,
            // No limits that stop anything: only to learn how long the host takes until the first test starts, and
            // the longest time in which no test started or ended
            // (With --select-tests reach the test process writes its standard error, and so the lines of its tests,
            // into the trace file from the first switch on: that file is watched too.)
            watch: LogWatch(stallLimit: .infinity, alsoWatch: [baselineTrace.path]))
        try stopIfInterrupted()
        durations.baselineSeconds = baselineOutcome.duration
        let baselineSummary = TestSummary.load(baselineBundle, interruptedBy: stop)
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
                    let wholeFiles = config.changedLines == nil && config.onlyKeys.isEmpty && sampling == nil && shardInfo == nil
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
            let selectionNote = (testSelection?.mode ?? "all") == "all" ? "" : " The tests were limited (\(testSelection?.mode ?? "")): the tests that exercise this code may not be among those that ran."
            warnings.append(RunWarning(kind: "noReach", message: "No switch was reached in the baseline: none of the tests that ran executes the mutated code.\(selectionNote) If they do exercise it, check that the test process can write the trace file (\(baselineTrace.path))."))
        }
        let baseline = RunReport.Baseline(durationSeconds: baselineOutcome.duration, testCount: summary.totalTestCount,
                                          passedTests: summary.passedTests, skippedTests: summary.skippedTests,
                                          reachedCount: reached.count, timeoutSeconds: timeout)

        // Results of earlier runs (--reuse): a reached mutant that an unchanged test killed in unchanged code is not run again
        var reuseState: ReuseState?
        var reuseEnvironment = ""
        var reuseDeclarations: [String: String] = [:]
        var reuseStore: ReuseStore?
        if config.reuse {
            // Without the version of the toolchain nothing is known to be built as before: nothing is reused or kept
            let toolchain = BuildTestIdentity.toolchain(runner: config.xcode.runner, cwd: config.xcode.workingDirectory, interruptedBy: stop)
            reuseEnvironment = toolchain.map { Reuse.environment(config: config, toolchain: $0) } ?? ""
            let state = ReuseState.scan(root: layout.copyRoot, ignoring: config.fingerprintIgnoredPaths, interruptedBy: stop)
            reuseState = state
            for mutant in selected {
                if let source = sources[mutant.file] { reuseDeclarations[mutant.key] = Reuse.declarationHash(source: source, mutant: mutant) }
            }
            reuseStore = ReuseStore.load(reuseStoreURL)
            let candidates = active.filter { reached.contains($0.id) }
            let candidateKeys = Set(candidates.map(\.key))
            let decision = toolchain == nil ? Reuse.Decision(refusal: "the version of the toolchain (\(config.xcode.runner == .swiftpm ? "swift --version" : "xcodebuild -version")) could not be read")
                : Reuse.decide(store: reuseStore, environment: reuseEnvironment, state: state,
                               declarations: reuseDeclarations.filter { candidateKeys.contains($0.key) },
                               baselineTests: TestCaseList.load(baselineBundle, interruptedBy: stop), confirmation: config.confirmKills)
            for result in Reuse.replay(decision, store: reuseStore, mutants: candidates) { results[result.mutant.id] = result }
            let reusedIDs = Set(results.values.filter { $0.reused == true }.map(\.mutant.id))
            active.removeAll { reusedIDs.contains($0.id) }
            reuseSummary = RunReport.ReuseSummary(reusedCount: reusedIDs.count, refusal: decision.refusal, storedCount: 0)
            if let refusal = decision.refusal {
                progress("--reuse: nothing is reused: \(refusal)")
            } else {
                progress("--reuse: \(reusedIDs.count) of \(candidates.count) reached mutants take over the Killed of an earlier run; \(candidates.count - reusedIDs.count) are run")
            }
            if !decision.unconfirmed.isEmpty {
                progress("--reuse: \(decision.unconfirmed.count) earlier Killed are run again: they were not confirmed as --confirm-kills \(config.confirmKills.rawValue) asks (detected by the tests that reach the mutant alone, another mode, or stored before the mode was recorded)")
            }
        }

        // 5. Per-mutant runs. Mutants that are not reached are not run
        // Workers: the destination given first, any further --destination, and simulators created for --workers
        var destinations = [config.xcode.destination] + config.additionalDestinations
        var createdSimulators: [SimulatorWorkers.Device] = []
        defer { createdSimulators.forEach { SimulatorWorkers.delete($0.udid) } }
        // The rule is for simulators (`swift test` and macOS run no simulator per worker)
        let workerCount = max(config.workers, destinations.count)
        if workerCount > 1, config.xcode.runner == .xcodebuild, SimulatorCheck.simulator(forDestination: config.xcode.destination, interruptedBy: stop) != nil,
           let message = Self.workersAboveMachine(workers: workerCount, cores: ProcessInfo.processInfo.activeProcessorCount,
                                                  memoryGB: Int(ProcessInfo.processInfo.physicalMemory / 1_073_741_824)) {
            progress("warning: \(message)")
            warnings.append(RunWarning(kind: "workersAboveMachine", message: message))
        }
        if config.workers > destinations.count {
            let missing = config.workers - destinations.count
            beginPhase("workers")
            if let udid = SimulatorCheck.simulator(forDestination: config.xcode.destination, interruptedBy: stop)?.udid {
                let removed = SimulatorWorkers.removeOrphans(interruptedBy: stop)
                if !removed.isEmpty { progress("removed \(removed.count) worker simulators left by earlier runs: \(removed.joined(separator: ", "))") }
                progress("creating \(missing) worker simulator\(missing == 1 ? "" : "s") like \(udid)...")
                createdSimulators = try SimulatorWorkers.create(count: missing, like: udid, interruptedBy: stop)
                destinations += createdSimulators.map { "id=\($0.udid)" }
                // A new simulator has decided nothing: a permission dialog there stops tests that pass on the first one
                if let problem = SimulatorWorkers.copyPrivacy(from: udid, to: createdSimulators.map(\.udid), bundles: Xcode.hostBundleIdentifiers(xctestrun: xctestrun), interruptedBy: stop) {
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
        try stopIfInterrupted()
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
        // A destination that shares the CPU with others is slower
        let workerFactor = config.timeoutFactor * (1 + 0.25 * Double(workers.count - 1))
        let workerTimeout = baselineOutcome.duration * workerFactor + config.timeoutConstant
        // A run of narrowed tests gets a timeout from the time those tests took in the baseline
        // For the checks of the fixture only: behave as if no output of the baseline had shown its tests, so that
        // the times from the result bundle (with --select-tests reach) and the warning (without) are exercised
        let blind = ProcessInfo.processInfo.environment[ToolNaming.environmentPrefix + "IGNORE_BASELINE_TEST_LINES"] != nil
        let timeouts = TimeoutPolicy.make(baselineSeconds: baselineOutcome.duration, suiteSeconds: selector?.suiteSeconds,
                                          factor: workerFactor, constant: config.timeoutConstant, startupSeconds: blind ? nil : baselineOutcome.firstMarkerAfter,
                                          // What one test may take: the longest test of the baseline, or the longest time between two lines of
                                          // tests in its log (which also holds what runs between tests), whichever is longer
                                          longestTestSeconds: [(try? String(contentsOf: baselineLog, encoding: .utf8)).flatMap(TimeoutPolicy.longestTest),
                                                               (try? String(contentsOf: baselineTrace, encoding: .utf8)).flatMap(TimeoutPolicy.longestTest),
                                                               baselineOutcome.longestQuiet]
                                              .compactMap { $0 }.max().flatMap { blind ? nil : $0 })
        // swift test (--runner swiftpm) runs without the log watch: only the limit of the whole run applies, by design
        if config.xcode.runner == .xcodebuild, let notInUse = timeouts.limitsNotInUse {
            progress("warning: \(notInUse)")
            warnings.append(RunWarning(kind: "limitsNotInUse", message: notInUse))
        } else if let inUse = timeouts.limitsInUse {
            // (Said in every run: when these limits were silently off, only the time of the run showed it)
            progress(inUse)
        }

        // Shared processes: one per unit (test-plan configuration × unit-test target); a selection with a UI test target runs alone
        var sharedSetup: SharedProcess.Setup?
        var sharedUnavailable: String?
        var sharedChosen = policy.processSharing == .on
        if policy.processSharing == .auto {
            let toRun = active.filter { reached.contains($0.id) }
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
                    secondRun = timeouts.testSeconds(of: union.sorted())
                }
            }
            let targets = (try? SharedProcess.units(xctestrun: xctestrun, options: runXcode.options).get().map(\.blueprintName)) ?? []
            // A suite without an identifier has no time in `suiteSeconds`: its target's tests would be undercounted
            let suitesNamed = selector.map { $0.suites.allSatisfy { !$0.identifier.isEmpty } } ?? false
            let choice = sharedProcessChoice(targets: targets, mutants: toRun.count, timeouts: timeouts, baselineSeconds: baselineOutcome.duration,
                                             secondRun: secondRun, reachedSuites: reachedSuites, suitesNamed: suitesNamed)
            durations.sharedProcessChoice = choice
            sharedChosen = choice.used
            progress("--shared-process auto\((policy.processSharingOrigin == .byDefault) ? " (the default; --shared-process off: one process per mutant)" : ""): \(choice.reason)")
        }
        // The tool's driver: for shared processes, or for `--launch-directly` (one process per mutant, started by the tool)
        let cleanup = config.removeCrashReports ? CrashReportCleanup() : nil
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
            let runtimeRoots = SharedProcess.Placeholders.resolveSimulatorRuntimeRoots(udids: workers.compactMap(\.xcode.simulatorUDID), interruptedBy: stop)
            return SharedProcess.Setup(units: units, originalXctestrun: xctestrun, switchCount: nextID,
                                       expectedTests: evidence.testCount, launchTimeout: max(workerTimeout, 180),
                                       timeoutFactor: config.timeoutFactor, timeoutConstant: config.timeoutConstant,
                                       placeholders: .init(developerDirectory: developer, productsDirectory: xctestrun.deletingLastPathComponent().path,
                                                           derivedData: derivedData.path,
                                                           simulatorRuntimeRoots: runtimeRoots.roots, unresolvedSimulatorRuntimeRoots: runtimeRoots.unresolved),
                                       directLaunch: policy.sharedDirectLaunch && !developer.isEmpty, names: names,
                                       confirmation: config.confirmKills, cleanup: cleanup)
        }
        var launchDirectly: RunDurations.LaunchDirectlyStatistics?
        if sharedChosen {
            switch SharedProcess.units(xctestrun: xctestrun, options: runXcode.options) {
            case let .failure(reason):
                sharedUnavailable = reason.description
            case let .success(targets):
                do {
                    let setup = try prepareSetup(targets: targets)
                    sharedSetup = setup
                    if setup.units.count > 1 {
                        progress("shared processes: \(setup.units.count) units per round (\(setup.units.map(\.target.label).joined(separator: ", ")))")
                    }
                } catch let reason as SharedProcess.Unavailable {
                    sharedUnavailable = reason.description
                }
            }
            if let sharedUnavailable {
                progress("shared processes cannot be used (\(sharedUnavailable)); running every mutant in a process of its own")
                warnings.append(RunWarning(kind: "sharedProcessUnavailable", message: Self.sharedProcessUnavailableMessage(sharedUnavailable, byDefault: (policy.processSharingOrigin == .byDefault))))
            }
            if policy.launchDirectly {
                let message = "--launch-directly was not used: shared processes run the mutants, and they start the test host themselves already."
                progress(message)
                warnings.append(RunWarning(kind: "launchDirectlyUnavailable", message: message))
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
                guard !sharedDestination, workers.allSatisfy({ $0.xcode.simulatorUDID != nil }) else {
                    throw SharedProcess.Unavailable("each worker needs a separate simulator named by id")
                }
                let setup = try prepareSetup(targets: targets)
                guard setup.directLaunch else { throw SharedProcess.Unavailable("the developer directory (xcode-select -p) is not known") }
                sharedSetup = setup
            } catch let reason as SharedProcess.Unavailable {
                statistics.unavailable = reason.description
            }
            statistics.driverSeconds = Date().timeIntervalSince(start)
            if let reason = statistics.unavailable {
                let message = "--launch-directly was not used: \(reason). Every mutant was run under xcodebuild."
                progress(message)
                warnings.append(RunWarning(kind: "launchDirectlyUnavailable", message: message))
            } else {
                progress(String(format: "--launch-directly: the driver is ready (%.1fs); each mutant that runs all selected tests runs in a process started by the tool", statistics.driverSeconds))
            }
            launchDirectly = statistics
        }

        // The work copy as the baseline left it: what tests leave there later can be found and removed
        let leftovers = WorkCopyLeftovers.snapshot(layout.sourceDirectory)
        let executor = MutantExecutor(
            inputs: .init(session: self, config: config, journal: journal, xctestrun: xctestrun, xcode: runXcode, evidence: evidence,
                          selector: selector, timeout: workerTimeout, timeouts: timeouts, baselineTimeout: config.baselineTimeout, shared: sharedSetup, switchCount: nextID,
                          confirmation: config.confirmKills, restore: restore, sharedDestination: sharedDestination,
                          recheckSurvivors: policy.recheckSurvivors && selector != nil,
                          sharedSessions: launchDirectly == nil,
                          earlierKillers: reuseStore?.entries.mapValues { $0.killers.map(\.test) } ?? [:], leftovers: leftovers,
                          settledBefore: Array(results.values)),
            workers: workers)
        let mutantPhaseStart = Date()
        beginPhase("mutants", hint: { executor.progressHint() })
        var executorError: Error?
        do {
            // With a time limit, a sample runs in the order of its priorities, which alternates between the files: a
            // run that the limit cuts short has then examined mutants of every part of the sample, not of the first
            // files alone. Only then: a chunk of a shared process then holds mutants of every file, and the run without
            // mutants at its start (`narrowedGate`) runs the suites of all of them, which a run that cannot be cut
            // short need not pay. The report keeps the order of the files (`selected`)
            let queue = config.timeLimit == nil ? active : sampleRanks.map { MutantSample.inRunOrder(active, ranks: $0) } ?? active
            try executor.run(active: queue, reached: reached)
        } catch {
            executorError = error
        }
        for (id, result) in executor.results { results[id] = result }
        pending += executor.pending
        // As soon as every mutant has a result, before anything else: a run that dies or fails from here on leaves its
        // workers unchecked for --resume (#474). Not after an error of the mutant phase: the mutants it left without a
        // result are not in `pending`, and the run never reached its checks
        if executorError == nil, pending.isEmpty, !executor.liveWorkers.isEmpty {
            do {
                // The warnings stateLeak of the mutant phase come back in a resume of a run that dies in its checks
                var leaks: [RunWarning] = []
                for warning in warnings + executor.warnings where warning.kind == "stateLeak" && !leaks.contains(warning) { leaks.append(warning) }
                let kept = Self.keepingLogs(of: leaks, in: journal.url.deletingLastPathComponent().appendingPathComponent("stopped-logs"))
                // The recorded results that this run holds: a record of an earlier part that it did not use (a mutant
                // that it found not reached, or whose result came from --reuse) is not checked by these checks (#491)
                let standing = Set(journal.settled.compactMap { key, record in
                    results[record.id].map { $0.mutant.key == key && $0.status == record.status && $0.reused != true } == true ? key : nil
                })
                try journal.record(checksStarted: executor.liveWorkers.sorted(), stateLeaks: kept, standing: standing)
            } catch {
                let message = "The start of the last checks could not be written to the journal (\(journal.url.path)): \(error)."
                progress("warning: " + message)
                warnings.append(RunWarning(kind: "journal", message: message))
            }
        }
        // Every mutant that was to be run has a result, or is listed as not run. Anything else is a defect of the tool
        // and must show: a mutant that silently drops out of the report looks like a mutant that does not exist
        if executorError == nil {
            let pendingKeys = Set(pending)
            for mutant in active where results[mutant.id] == nil && !pendingKeys.contains(mutant.key) {
                record(mutant, .runnerError, detail: "no result was recorded for this mutant (a defect of \(ToolInfo.name); please report it)")
            }
        }
        resumedCount = executor.resumedCount
        let warningsStart = warnings.count
        warnings += executor.warnings
        let warningsTaken = executor.warnings.count
        durations.mutantSeconds = executor.mutantSeconds
        durations.executedMutants = executor.executedCount
        durations.mutantPhaseSeconds = Date().timeIntervalSince(mutantPhaseStart)
        durations.workers = executor.liveWorkers.count
        if var statistics = launchDirectly {
            if statistics.unavailable == nil { executor.launchDirectly.map { statistics.merge($0) } }
            durations.launchDirectly = statistics
            if statistics.unavailable == nil || statistics.runs > 0 {
                progress(String(format: "--launch-directly: driver %.1fs, check against the baseline %@, %d runs in processes started by the tool (%.0fs; %d Killed, %d Survived, %d made again under xcodebuild%@), %d runs without mutants there",
                                statistics.driverSeconds, statistics.validationSeconds.map { String(format: "%.1fs", $0) } ?? "not made",
                                statistics.runs, statistics.runSeconds, statistics.killed, statistics.survived, statistics.fallbacks.values.reduce(0, +),
                                statistics.fallbacks.isEmpty ? "" : ": " + statistics.fallbacks.sorted { $0.key < $1.key }.map { "\($0.value) \($0.key)" }.joined(separator: ", "),
                                statistics.directControls))
            }
        }
        if sharedSetup != nil, launchDirectly == nil {
            durations.sharedProcess = .init(processes: executor.sharedProcesses, seconds: executor.sharedSeconds, killed: executor.sharedKilled,
                                            passed: executor.sharedSurvived, alone: executor.aloneCount, trustedSurvivors: policy.trustSharedSurvivors,
                                            units: sharedSetup?.units.count, directProcesses: executor.directSessions,
                                            confirmedDirectly: executor.confirmedDirectly, pausedAlone: executor.pausedCount,
                                            withoutStartupRuns: executor.ungatedSessions, narrowedStartupRuns: executor.narrowedGates,
                                            timedOut: executor.sharedTimeouts,
                                            killedInsteadOfAlone: (sharedSetup?.units.count ?? 1) > 1 ? executor.killedInsteadOfAlone : nil)
            progress(String(format: "shared processes: %d (%.0fs in total, %d started without xcodebuild, %d without the two runs at the start), %d mutants killed there%@, %d timed out there, %d passed there%@, %d runs under xcodebuild%@",
                            executor.sharedProcesses, executor.sharedSeconds, executor.directSessions, executor.ungatedSessions, executor.sharedKilled,
                            executor.killedInsteadOfAlone > 0 ? " (\(executor.killedInsteadOfAlone) by another target than one that could not run them)" : "",
                            executor.sharedTimeouts, executor.sharedSurvived,
                            policy.trustSharedSurvivors ? " (not run again)" : " (\(executor.confirmedDirectly) confirmed in a new process started by the tool)",
                            executor.aloneCount, executor.pausedCount > 0 ? " (\(executor.pausedCount) of them while shared processes were paused)" : ""))
        }
        if let executorError { throw executorError }
        let narrowedCount = executor.narrowedCount
        let unnarrowedCount = executor.unnarrowedCount
        interrupted = stop.isStopped
        if selector != nil {
            if testSelection?.mode != "impact" { testSelection?.mode = "reach" }
            testSelection?.narrowedMutants = narrowedCount
            testSelection?.unnarrowedMutants = unnarrowedCount
            testSelection?.allSuitesMutants = executor.allSuitesCount
            let allSuites = executor.allSuitesCount > 0 ? " (\(executor.allSuitesCount) of them because the suites that reach them are all the suites)" : ""
            progress("tests selected by reach for \(narrowedCount) mutants; \(unnarrowedCount) were run against the whole selection\(allSuites)")
            testSelection?.recheckSurvivors = policy.recheckSurvivors
            let narrowedOnly = executor.results.values.filter { $0.narrowedOnly == true && $0.status == .survived }.count
            // A Killed taken over by --reuse keeps the mark of its run: counted with the detections of this run
            let detections = Array(executor.results.values) + results.values.filter { $0.reused == true }
            testSelection?.detectedNarrowedOnly = detections.filter { $0.narrowedOnly == true && $0.status.isDetected }.count
            testSelection?.detectedNarrowedOnlyShared = detections.filter { $0.narrowedOnly == true && $0.status.isDetected && $0.sharedProcess == true }.count
            testSelection?.survivedNarrowedOnly = narrowedOnly
            if narrowedOnly > 0 {
                let message = "\(narrowedOnly) mutants are reported as Survived after passing only the tests that reach them; they were not run against the other tests (--no-recheck-survivors). A test that reads state left by a test that runs the mutated code (a singleton that one suite configures and another reads) could still detect them. They are marked `narrowedOnly` in the reports; run without --no-recheck-survivors to have them run against every test."
                progress(message)
                warnings.append(RunWarning(kind: "survivorsNotRechecked", message: message))
            }
        }
        if resumedCount > 0 { progress("\(resumedCount) results taken from the journal of the earlier run") }
        if executor.recheckedSurvivors > 0 {
            let notRepeated = executor.recheckFailuresNotRepeated > 0
                ? "; failed there only in suites that do not reach them and passed when run again after a passing run without mutants (Survived): \(executor.recheckFailuresNotRepeated)" : ""
            progress("recheck of survivors: \(executor.recheckedSurvivors) mutants that survived the tests that reach them were run against the whole selection; detected there: \(executor.recheckedDetected)" + notRepeated)
        }

        // The end of the required work (#474): every mutant has a result and every destination's check for state left
        // by earlier runs reached its outcome, or the phase in which the run was stopped. The journal is marked
        // finished only after that, so that a run stopped in its last check can be continued with --resume
        let finalRun = ProgressValue<(log: URL, worker: Int?)?>(nil)
        let liveWorkers = executor.liveWorkers.sorted()
        var finalBaselineCount = 0
        if !interrupted, !stop.isStopped, !liveWorkers.isEmpty {
            // Where the last run did not pass, the tests have just been run without mutants (and a failure there is
            // reported with the mutant that caused it): that run is the final baseline of the destination, and the
            // heartbeat says so from its start (otherwise it would still say that every mutant has a result)
            beginPhase("final baseline", hint: {
                executor.settlingHint() ?? finalRun.value.flatMap { Self.finalBaselineHint(log: $0.log, worker: $0.worker) }
            })
        }
        let runEnd = try RunEnd.finish(
            stopped: interrupted, pending: pending.count, workers: liveWorkers, isStopped: { stop.isStopped },
            settle: {
                let settled = executor.settleDestinations()
                Self.takeSettlingWarnings(executor.warnings, into: &warnings, start: warningsStart, taken: warningsTaken)
                // Settling may have given up a worker: it gets no final baseline
                return (settled, executor.liveWorkers.sorted())
            },
            beforeFinalBaselines: { unsettled in
                finalBaselineCount = unsettled.count
                progress("final baseline (all mutants off)\(unsettled.count > 1 ? " on each of \(unsettled.count) workers" : "")...")
            },
            finalBaseline: { index in
                // Run the baseline once more at the end. If it fails, either app data (UserDefaults, DB, etc.) was carried
                // over between mutant runs or there are flaky tests, and the results cannot be trusted
                let suffix = index == 0 ? "" : "-w\(index)"
                let finalLog = logsDirectory.appendingPathComponent("baseline-final\(suffix).log")
                finalRun.value = (finalLog, finalBaselineCount > 1 ? index : nil)
                let finalBundle = resultsDirectory.appendingPathComponent("baseline-final\(suffix).xcresult")
                let finalOutcome = try workers[index].xcode.testWithoutBuilding(xctestrun: xctestrun, environment: [:], resultBundle: finalBundle,
                                                                                log: finalLog, timeout: config.baselineTimeout)
                durations.finalBaselineSeconds += finalOutcome.duration
                // A run that the stop ended says nothing about state left behind, nor does a result that the stop kept
                // from being read
                guard !stop.isStopped else { return .stopped }
                let finalSummary = TestSummary.load(finalBundle, interruptedBy: stop)
                guard !stop.isStopped else { return .stopped }
                let place = Self.finalBaselinePlace(worker: index, description: workers[index].xcode.placeDescription)
                if finalOutcome.status != 0 || finalOutcome.timedOut || (finalSummary?.failedTests ?? 1) > 0 {
                    let failures = finalSummary?.failures.prefix(3).map(\.test).joined(separator: ", ") ?? "unknown"
                    warnings.append(RunWarning(kind: "stateLeak", message: "The baseline failed when run again after all mutants\(place) (\(failures)). State left by earlier runs (UserDefaults, files, databases) or flaky tests may have affected the results. Log: \(finalLog.path)"))
                    return .stateLeak
                } else if let finalSummary, finalSummary.totalTestCount != evidence.testCount {
                    warnings.append(RunWarning(kind: "stateLeak", message: "The baseline ran \(finalSummary.totalTestCount) tests when run again after all mutants\(place); the first baseline ran \(evidence.testCount). The set of tests is not stable, so the results may not be comparable. Log: \(finalLog.path)"))
                    return .stateLeak
                }
                return .passed
            },
            onStop: { phase in
                switch phase {
                case .mutants:
                    warnings.append(cutShort(": \(pending.count) mutants were not run. The results so far are in this report; continue with --resume (same options, unchanged sources)."))
                case .settlingDestinations:
                    warnings.append(cutShort(" after the last mutant; all mutants were run, but the check for state left by earlier runs was not completed. --resume cannot complete it: run again without --resume for results that a gate can confirm."))
                case .finalBaseline:
                    warnings.append(cutShort(" during the final baseline; all mutants were run, but the check for state left by earlier runs was not completed. --resume cannot complete it: run again without --resume for results that a gate can confirm."))
                }
            })
        interrupted = runEnd.interrupted
        stoppedCheck = runEnd.stoppedCheck
        // The logs that the warnings stateLeak name are moved away by the next run: a copy next to the journal stays
        let leaks = runEnd.stoppedCheck == nil ? [] : Self.keepingLogs(of: warnings.filter { $0.kind == "stateLeak" },
                                                                         in: journal.url.deletingLastPathComponent().appendingPathComponent("stopped-logs"))
        if let message = Self.recordEnd(runEnd, in: journal, stateLeaks: leaks) {
            progress("warning: " + message)
            warnings.append(RunWarning(kind: "journal", message: message))
        }

        // Infection (--record-infection): with every verdict made and the final baseline done, the tests that reach the
        // observed survivors run once more with all mutants off, and their switches compare the mutated values with
        // the original ones. Nothing that decides a verdict, a timeout or a test selection comes after this run; if it
        // does not pass, the survivors are reported without infection. Not with --time-limit, which this run could
        // exceed, and not after an interrupt
        let observedSurvivors = results.values.filter { $0.status == .survived && observing.contains($0.mutant.id) }.map(\.mutant.id)
        if !observedSurvivors.isEmpty, !interrupted, config.timeLimit == nil {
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
            func compare(traced: Bool) -> (outcome: ProcessOutcome?, summary: TestSummary?, passed: Bool) {
                // The helper opens the record for each line it appends and does not create it
                try? FileManager.default.removeItem(at: record)
                FileManager.default.createFile(atPath: record.path, contents: nil)
                var environment = ["TEST_RUNNER_\(names.infection)": record.path]
                if traced {
                    try? FileManager.default.removeItem(at: witnessTrace)
                    environment["TEST_RUNNER_\(names.trace)"] = witnessTrace.path
                    environment["TEST_RUNNER_\(names.testTrace)"] = "1"
                }
                let outcome = try? infectionXcode.testWithoutBuilding(
                    xctestrun: xctestrun, environment: environment,
                    resultBundle: infectionBundle, log: infectionLog, timeout: baselineOutcome.duration * config.timeoutFactor + config.timeoutConstant)
                let summary = TestSummary.load(infectionBundle, interruptedBy: stop)
                if !config.keepResultBundles { try? FileManager.default.removeItem(at: infectionBundle) }
                let passed = outcome.map { $0.status == 0 && !$0.timedOut } == true && summary.map { $0.failedTests == 0 && $0.totalTestCount > 0 } == true
                return (outcome, summary, passed)
            }
            var (outcome, _, passed) = compare(traced: tracesTests)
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
                (outcome, _, passed) = compare(traced: false)
            }
            if let outcome, passed {
                let parsed = InfectionRecord.parse((try? String(contentsOf: record, encoding: .utf8)) ?? "")
                infection = parsed
                let differed = parsed.infected.intersection(observedSurvivors)
                progress(String(format: "infection: %.1fs; of %d Survived compared, %d never had another value, %d had one", outcome.duration,
                                observedSurvivors.count, parsed.observed.intersection(observedSurvivors).subtracting(parsed.infected).count,
                                differed.count))
                if tracesTests, !differed.isEmpty {
                    let text = (try? Data(contentsOf: witnessTrace)).map { String(decoding: $0, as: UTF8.self) } ?? ""
                    infectedBy = InfectionWitness.parse(text).tests.filter { differed.contains($0.key) }
                    progress("infection: the test that saw the other value is known for \(infectedBy.count) of them (trace: \(text.utf8.count) bytes)")
                }
            } else {
                warnings.append(RunWarning(kind: "infectionCheckDropped", message: "The run that compares the mutated values of the Survived did not pass\(outcome?.timedOut == true ? " (timed out)" : ""); they are reported without telling whether the tests changed the mutated value. The verdicts are not affected. Log: \(infectionLog.path)"))
            }
        }

        durations.confirmation = .init(mode: config.confirmKills.rawValue, controlRuns: executor.controlRuns, controlSeconds: executor.controlSeconds,
                                       repeatedRuns: executor.confirmationRuns, notConfirmed: executor.unconfirmedKills,
                                       runAgainAlone: executor.serialConfirmations,
                                       recheckedSurvivors: policy.recheckSurvivors ? executor.recheckedSurvivors : nil,
                                       recheckedDetected: policy.recheckSurvivors ? executor.recheckedDetected : nil,
                                       detectionsRunAgainstAll: config.confirmKills == .full ? executor.detectionsRunAgainstAll : nil,
                                       detectionsNotConfirmedByAll: config.confirmKills == .full ? executor.detectionsNotConfirmedByAll : nil,
                                       restoredStates: restore != nil ? executor.restoredStates : nil,
                                       restoreFallbacks: restore != nil ? executor.restoreFallbacks.values.reduce(0, +) : nil)
        if restore != nil {
            let fallbacks = executor.restoreFallbacks.values.reduce(0, +)
            progress("--confirm-kills restore: \(executor.restoredStates) runs without mutants replaced by putting the snapshot back; \(fallbacks) run as with auto because it could not be done")
            if fallbacks > 0 {
                let reasons = executor.restoreFallbacks.sorted { $0.value > $1.value }.prefix(5).map { "\($0.value)× \($0.key)" }.joined(separator: "; ")
                warnings.append(RunWarning(kind: "restoreFellBack", message: "--confirm-kills restore: \(fallbacks) times the snapshot could not stand for a run without mutants, and the tests were run instead: \(reasons)\(SimulatorRestore.pasteboardNote(restore?.differingPasteboards ?? []))\(SimulatorRestore.calendarNote(restore?.differingCalendars ?? []))"))
            }
        }
        if config.confirmKills == .full, executor.detectionsRunAgainstAll > 0 {
            progress("--confirm-kills full: \(executor.detectionsRunAgainstAll) mutants that their narrowed tests detected were run against the whole selection; passed there (Survived): \(executor.detectionsNotConfirmedByAll)")
        }
        if executor.controlRuns + executor.confirmationRuns + executor.serialConfirmations > 0 {
            progress(String(format: "confirmation of detections (--confirm-kills %@): %d runs without mutants between mutants (%.0fs), %d mutants run a second time (%d passed then), %d detections seen in parallel run again alone",
                            config.confirmKills.rawValue, executor.controlRuns, executor.controlSeconds, executor.confirmationRuns, executor.unconfirmedKills, executor.serialConfirmations))
            // Not after --shared-process auto has weighed it, and not for a handful of runs
            if durations.sharedProcessChoice == nil, executor.controlRuns >= 5,
               let hint = Self.controlShareHint(controlSeconds: executor.controlSeconds, mutantPhaseSeconds: durations.mutantPhaseSeconds ?? 0, sharedProcess: sharedSetup != nil) {
                progress(hint)
            }
        }

        if let cleanup {
            let summary = cleanup.finish(logs: logsDirectory)
            durations.crashReportCleanup = summary
            progress(summary)
        }

        // Where the time went: the parts that are as long as runs of the tests, and the rest
        if let phase = durations.mutantPhaseSeconds, executor.executedCount > 0 {
            let b = executor.breakdown
            // The parts are summed over the workers; `fitted` makes those of the time they ran side by side shares of it
            let breakdown = RunDurations.Breakdown.fitted(RunDurations.Breakdown(
                startupRunSeconds: b.startupRunSeconds, startupRunProcesses: b.startupRunProcesses,
                wholeSelectionSeconds: b.wholeSelectionSeconds, wholeSelectionMutants: b.wholeSelectionMutants, wholeSelectionReasons: b.wholeSelectionReasons,
                wholeSelectionStopped: b.wholeSelectionStopped, firstRuns: executor.firstRunCount > 0 ? executor.firstRunCount : nil,
                firstRunDetected: executor.firstRunCount > 0 ? executor.firstRunDetected : nil,
                unitLaunchesSkipped: executor.unitLaunchesSkipped > 0 ? executor.unitLaunchesSkipped : nil,
                unitFallbacks: executor.unitFallbacks.isEmpty ? nil : executor.unitFallbacks,
                ownTestsSeconds: b.ownTestsSeconds, ownTestsMutants: b.ownTestsMutants, recheckSeconds: b.recheckSeconds, recheckMutants: b.recheckMutants,
                controlSeconds: executor.controlSeconds, finalBaselineSeconds: durations.finalBaselineSeconds, lostProcesses: b.lostProcesses,
                otherSeconds: 0, totalSeconds: 0), phaseSeconds: phase, parallel: executor.parallelSpan.map { span in
                    (RunDurations.Breakdown(startupRunSeconds: span.breakdown.startupRunSeconds, startupRunProcesses: 0, wholeSelectionSeconds: span.breakdown.wholeSelectionSeconds,
                                            wholeSelectionMutants: 0, wholeSelectionReasons: [:], ownTestsSeconds: span.breakdown.ownTestsSeconds, ownTestsMutants: 0,
                                            recheckSeconds: span.breakdown.recheckSeconds, recheckMutants: 0, controlSeconds: span.controlSeconds, finalBaselineSeconds: 0,
                                            lostProcesses: 0, otherSeconds: 0, totalSeconds: 0),
                     span.seconds, span.workerSeconds, executor.workerCount)
                })
            durations.breakdown = breakdown
            progress(breakdown.line)
        }

        // Keep what this run killed for later runs (--reuse). A run whose final baseline failed, or did not take place
        // because the run was interrupted, is not a source of results, nor one that continued a run whose check cannot
        // be repeated
        if config.reuse, let state = reuseState, !reuseEnvironment.isEmpty, runEnd.allowsReuse, checksNotRepeated.isEmpty,
           !warnings.contains(where: { $0.kind == "stateLeak" }) {
            let store = Reuse.updated(reuseStore, environment: reuseEnvironment, state: state, results: selected.compactMap { results[$0.id] },
                                      declarations: reuseDeclarations, commit: commit.flatMap { $0.dirty ? nil : $0.sha },
                                      confirmation: config.confirmKills)
            do {
                try store.save(to: reuseStoreURL)
                reuseSummary?.storedCount = store.entries.count
            } catch {
                warnings.append(RunWarning(kind: "reuseStore", message: "The results for --reuse could not be written to \(reuseStoreURL.path): \(error)"))
            }
        }

        // Accepted: Accepted if not detected, a warning if detected. Those that no longer exist also produce a warning
        let acceptedKeys = config.accepted.keys
        if !acceptedKeys.isEmpty {
            var killed: [String] = []
            for (id, result) in results where acceptedKeys.contains(result.mutant.key) {
                if result.status.isUndetected {
                    results[id]?.status = .accepted
                } else if result.status.isDetected {
                    killed.append(result.mutant.key)
                    warnings.append(RunWarning(kind: "acceptedButKilled", message: "accepted mutant is detected now; remove it from \(AcceptedFile.defaultName)", key: result.mutant.key))
                }
            }
            let scannedFiles = Set(config.files)
            let stale = acceptedKeys.filter { key in
                let parts = key.components(separatedBy: "::")
                let file = parts.first ?? ""
                // An entry for an operator that is switched off now is not stale: it applies again when the operator is back
                if parts.count >= 4, let op = MutationOperator(rawValue: parts[2]), !config.generatorOptions.operators.contains(op) { return false }
                // A file that no longer exists (deleted, renamed or moved) has no mutant under its old path, whatever was scanned
                if !fm.fileExists(atPath: config.root.appendingPathComponent(file).path) { return true }
                return scannedFiles.contains(file) && skipped[file] == nil && !allKeys.contains(key)
            }.sorted()
            for key in stale {
                warnings.append(RunWarning(kind: "staleAccepted", message: "accepted mutant no longer exists; remove it from \(AcceptedFile.defaultName)", key: key))
            }
            acceptance = RunReport.Acceptance(killed: killed.sorted(), stale: stale)
        }

        return finalize(baseline: baseline)
    }

    /// The configuration of this run and the list of mutants that go into the record fingerprint.
    func fingerprintParts(_ selected: [Mutant]) -> [String] {
        let identity = BuildTestIdentity(config: config)
        var parts = config.fingerprintParts
        // The same text as `RunFingerprint.rootComponent`, which chooses the work directory of a --resume
        parts.append("root=\(config.root.path)")
        parts.append("xcode=" + identity.invocationText)
        parts.append("prepare=\(identity.prepare ?? "")")
        parts.append("timeout=\(config.timeoutFactor)x+\(config.timeoutConstant)")
        // The contents of an impact map too, so that a map changed in place is refused before the build; the suites
        // that it comes to are compared after the build (`TestSelectionRecord`)
        var map = ""
        if case let .impact(url) = policy.testSelection {
            map = "|impact=\(url.path)|map=\((try? Data(contentsOf: url)).map(BuildTestIdentity.digest) ?? "unreadable")"
        }
        parts.append("selectTests=\(identity.selectionText)\(map)")
        parts.append("confirmKills=\(config.confirmKills.rawValue)")
        // What an observation in the journal holds and when it is written (2: only settled runs, with the suites
        // they were narrowed to). A journal of another form is not continued
        parts.append("journal=\(Journal.formatVersion)")
        if policy.narrowsByReach { parts.append("recheckSurvivors=\(policy.recheckSurvivors)") }
        // How mutants are run decides what an observation in the journal means (a pass in a shared process is a verdict
        // only with --trust-shared-survivors; timeouts and confirmations depend on the workers)
        parts.append("sharedProcess=\(policy.processSharingFingerprint)|trust=\(policy.trustSharedSurvivors)|directLaunch=\(policy.sharedDirectLaunch)|narrowGate=\(config.narrowGate)|stopAtFirstFailure=\(config.stopAtFirstFailure)|killerSuitesFirst=\(config.killerSuitesFirst)|launchDirectly=\(policy.launchDirectly)")
        parts.append("workers=\(config.workers)|\(config.additionalDestinations)")
        parts.append("copyRoot=\(config.copyRoot?.path ?? "")")
        if config.reuse { parts.append("reuse") }
        parts.append("mutants=" + selected.map { "\($0.id):\($0.key)" }.joined(separator: ","))
        return parts
    }

    /// Why a file was skipped, for a reader who does not know the reason codes of `MutantGenerator`.
    static func skipExplanation(_ reason: String) -> String {
        switch reason {
        case "parse-error":
            "the tool's parser reports a syntax error in it (\(reason)). If the compiler accepts the file, it uses syntax that the swift-syntax version of this tool does not know, or has text in an `#if` branch that is never compiled; no mutant of this file was made or run"
        case "fold-changed-text":
            "folding its operators did not reproduce the text (\(reason)); no mutant of this file was made or run"
        default:
            "\(reason); no mutant of this file was made or run"
        }
    }

    /// The HEAD of the target repository and whether there are uncommitted changes, with the paths of the changes that
    /// count (relative to the top of the repository, as `git status` lists them: an untracked directory is one path, a
    /// rename is `old -> new`). Changes to `configFiles` and under `ignoring` do not count (absolute paths; paths outside
    /// the repository are left aside): the run reads its config file as its options, which the report records, and
    /// `ignoring` is what the run writes (its work directory and output). Whether a config file has uncommitted changes is
    /// recorded apart (`configChanged`): a checkout of the commit does not have them. Every other change counts, also
    /// one to a file that does not look like part of the build (a Markdown file can be a resource that a test reads).
    /// `environment`: added to git's (for the tests).
    static func commit(of root: URL, ignoring: [String] = [], configFiles: [String] = [],
                       environment: [String: String] = [:], interruptedBy stop: RunStop?) -> (commit: RunReport.Commit, changes: [String])? {
        func git(_ arguments: [String], timeout: TimeInterval) -> String? {
            // Pathspec magic (`:/`, `:(exclude)`) is read also when GIT_LITERAL_PATHSPECS is set in the environment;
            // paths that are not ASCII are quoted (the output is read as UTF-8). Standard output alone: a warning of git
            // on standard error is not a path
            let command = ["/bin/sh", "-c", "exec \"$@\" 2>/dev/null", "sh", "git", "--no-literal-pathspecs", "-c", "core.quotepath=true",
                           "-C", root.path] + arguments
            guard let result = try? Subprocess.capture(command, environment: environment, timeout: timeout, interruptedBy: stop), result.status == 0 else { return nil }
            return result.output
        }
        guard let head = git(["rev-parse", "HEAD"], timeout: 60),
              let top = git(["rev-parse", "--show-toplevel"], timeout: 60)?.trimmingCharacters(in: .whitespacesAndNewlines)
        else { return nil }
        let topURL = URL(fileURLWithPath: top)
        let configs = pathsInside(top: topURL, configFiles)
        let excluded = Set(configs + pathsInside(top: topURL, ignoring)).sorted().map { ":(top,exclude,literal)" + $0 }
        guard let status = git(["status", "--porcelain", "--", ":/"] + excluded, timeout: 120) else { return nil }
        var configChanged: Bool?
        if !configs.isEmpty {
            guard let configStatus = git(["status", "--porcelain", "--"] + configs.map { ":(top,literal)" + $0 }, timeout: 120) else { return nil }
            if !changedPaths(porcelain: configStatus).isEmpty { configChanged = true }
        }
        let changes = changedPaths(porcelain: status)
        return (RunReport.Commit(sha: head.trimmingCharacters(in: .whitespacesAndNewlines), dirty: !changes.isEmpty, configChanged: configChanged), changes)
    }

    /// The paths of `paths` (absolute) that are inside the repository whose top is `top`, relative to it. A path is
    /// taken with its directory's symbolic links resolved (as git lists a symbolic link: by its own path) and with all
    /// of them resolved (the file it points to).
    static func pathsInside(top: URL, _ paths: [String]) -> [String] {
        let topPath = CanonicalPath.of(top)
        var inside: Set<String> = []
        for path in paths {
            let url = URL(fileURLWithPath: path).standardizedFileURL
            guard url.path != "/" else { continue }
            for form in [CanonicalPath.of(url.deletingLastPathComponent()) + "/" + url.lastPathComponent, CanonicalPath.of(url)]
            where form.hasPrefix(topPath + "/") {
                inside.insert(String(form.dropFirst(topPath.count + 1)))
            }
        }
        return inside.sorted()
    }

    /// The paths of the lines of `git status --porcelain` (`commit(of:ignoring:configFiles:)`). A line that is not an
    /// entry counts as one, to be safe.
    static func changedPaths(porcelain: String) -> [String] {
        porcelain.split(whereSeparator: \.isNewline).map { $0.count > 3 ? String($0.dropFirst(3)) : String($0) }
    }

    /// Up to three paths, and how many more there are.
    static func listed(_ paths: [String]) -> String {
        let shown = paths.prefix(3).joined(separator: ", ")
        return paths.count > 3 ? "\(shown) and \(paths.count - 3) more" : shown
    }

    /// The config files of `commit(of:ignoring:configFiles:)`: the one that the run read, and the files of the config
    /// file's names at the root (also the `xcmutate.config.json` that `init` removes when it writes `xcmutate.yml`).
    var configPaths: [String] {
        [config.configFile?.path].compactMap { $0 }
            + [ConfigFile.yamlName, ConfigFile.yamlAlternativeName, ConfigFile.jsonName].map { config.root.appendingPathComponent($0).path }
    }

    /// The files that the run writes, whose changes do not make the working tree dirty (`commit(of:ignoring:configFiles:)`):
    /// the work directory, the reports, `--progress-file`, `--history` and `--write-impact-map`.
    var ownPaths: [String] {
        [config.workDirectory.path, config.writeImpactMap?.path, config.progressFile?.path].compactMap { $0 } + config.fingerprintIgnoredPaths.sorted()
    }

    /// What the baseline shows of `--only-testing` and `--skip-testing` values that match no test (`TestFilterCheck`).
    /// `--only-testing` values are checked only when the baseline ran with them (`--select-tests impact` replaces them).
    /// `suitesUsable`: false after a baseline that was stopped, whose result bundle holds part of what would have run.
    /// `ranCleanly`: whether the baseline ended with status 0; only then do the suites that ran show what the
    /// `--only-testing` values selected (a test host that crashed runs none of the suites after the crash).
    func testFilterFindings(runXcode: Xcode, xctestrun: URL, baselineBundle: URL, testCount: Int?, suitesUsable: Bool, ranCleanly: Bool) -> [TestFilterCheck.Finding] {
        let onlyValues = config.xcode.onlyTesting
        let skipValues = config.xcode.skipTesting
        guard !onlyValues.isEmpty || !skipValues.isEmpty else { return [] }
        let applied = Set(runXcode.options.onlyTesting)
        let only = onlyValues.allSatisfy(applied.contains) ? onlyValues : nil
        let targets: [String]?
        var bundles: [String: String] = [:]
        if runXcode.options.runner == .swiftpm {
            // The .xctestrun of `--runner swiftpm` names the test products, which hold several test targets each.
            // Arguments that choose another package for the build or the tests leave the targets unknown
            let choosesPackage = (runXcode.options.extraBuildArguments + runXcode.options.extraTestArguments).contains { argument in
                ["--package-path", "--chdir", "-C"].contains { argument == $0 || argument.hasPrefix($0 + "=") }
            }
            targets = choosesPackage ? nil : TestFilterCheck.packageTestTargets(directory: runXcode.options.workingDirectory, scratchPath: runXcode.scratchPath, interruptedBy: stop)
        } else {
            let names = TestSelector.testTargets(xctestrun: xctestrun).map(\.name)
            targets = names.isEmpty ? nil : names
            bundles = TestFilterCheck.bundleTargets(xctestrun: xctestrun)
        }
        // No suite read from a baseline that ran tests says nothing; from one that passed and ran none, that none ran
        let loaded = suitesUsable ? TestSuiteInfo.load(baselineBundle, interruptedBy: stop) : nil
        let suites = !suitesUsable ? nil : testCount == 0 ? (ranCleanly ? (loaded ?? []) : nil) : loaded.flatMap { $0.isEmpty ? nil : $0 }
        return TestFilterCheck.findings(only: only, onlySuites: ranCleanly, skip: skipValues, targets: targets, suites: suites, bundles: bundles,
                                       swiftPM: runXcode.options.runner == .swiftpm)
    }

    /// `--select-tests impact`: the suites for the files changed since the map's commit, or why all tests run.
    /// `mapDigest`: SHA-256 of the bytes that the suites were chosen from (nil if the map could not be read), which
    /// `--resume` compares (`TestSelectionRecord`).
    func impactSelection(map url: URL, xctestrun: URL) -> (suites: [String]?, commit: String, changedFiles: [String], newSuites: [String], reasons: [String], mapDigest: String?) {
        guard let data = try? Data(contentsOf: url) else { return (nil, "", [], [], ["the impact map \(url.path) could not be read"], nil) }
        let digest = BuildTestIdentity.digest(data)
        guard let map = try? JSONDecoder().decode(ImpactMap.self, from: data) else {
            return (nil, "", [], [], ["the impact map \(url.path) could not be read"], digest)
        }
        guard map.version == ImpactMap.formatVersion else { return (nil, map.commit, [], [], ["the impact map has format version \(map.version), this tool reads \(ImpactMap.formatVersion)"], digest) }
        let root = config.root.path
        guard let ancestor = try? Subprocess.capture(["git", "-C", root, "merge-base", "--is-ancestor", map.commit, "HEAD"], timeout: 60, interruptedBy: stop), ancestor.status == 0 else {
            return (nil, map.commit, [], [], ["the map's commit \(map.commit.prefix(10)) is not an ancestor of HEAD in this clone (fetch the history, or make a new map)"], digest)
        }
        var changed: Set<String> = []
        for arguments in [["diff", "--name-only", "--no-renames", map.commit, "HEAD"], ["diff", "--name-only", "--no-renames", "HEAD"], ["ls-files", "--others", "--exclude-standard"]] {
            guard let out = try? Subprocess.capture(["git", "-C", root, "-c", "core.quotepath=false"] + arguments, timeout: 120, interruptedBy: stop), out.status == 0 else {
                return (nil, map.commit, [], [], ["git could not list the files changed since \(map.commit.prefix(10))"], digest)
            }
            changed.formUnion(out.output.split(whereSeparator: \.isNewline).map(String.init))
        }
        let targets = TestSelector.testTargets(xctestrun: xctestrun).filter { !$0.isUITest }.map(\.name)
        let files = changed.sorted()
        switch map.selection(changed: files, source: { try? String(contentsOf: self.config.root.appendingPathComponent($0), encoding: .utf8) }, testTargets: targets) {
        case let .suites(suites, newSuites):
            if suites.isEmpty { return (nil, map.commit, files, [], ["none of the changed files is in the map or declares tests"], digest) }
            return (suites, map.commit, files, newSuites, [], digest)
        case let .all(reasons):
            return (nil, map.commit, files, [], reasons, digest)
        }
    }

    /// `--confirm-kills restore`: the snapshot, or why it cannot be used. It needs one iOS simulator named by id,
    /// one app-hosted test target (the containers are those of the host app), and one worker.
    func prepareRestore(xctestrun: URL, xcode: Xcode) -> Result<SimulatorRestore, SimulatorRestore.Failure> {
        guard config.workers <= 1, config.additionalDestinations.isEmpty else { return .failure(.init("it is used with one worker only")) }
        guard let udid = xcode.simulatorUDID else { return .failure(.init("the destination is not an iOS simulator named by id; on macOS there are no app containers to put back")) }
        guard case let .success(units) = SharedProcess.units(xctestrun: xctestrun, options: xcode.options), !units.isEmpty else {
            return .failure(.init("the test targets of the .xctestrun file could not be read"))
        }
        let hosts = Set(units.compactMap { $0.isAppHosted ? $0.hostBundleIdentifier : nil })
        guard units.allSatisfy(\.isAppHosted), hosts.count == 1, let bundle = hosts.first, let app = units.first?.hostPath, !app.isEmpty else {
            return .failure(.init("it needs app-hosted unit tests with one host app; tests without a host app keep their state in places that are not put back"))
        }
        let install = try? Subprocess.capture(["/usr/bin/xcrun", "simctl", "install", udid, app], timeout: 600, interruptedBy: stop)
        guard install?.status == 0 else { return .failure(.init("the host app could not be installed on the simulator before the baseline")) }
        let made = SimulatorRestore(udid: udid, bundleIdentifier: bundle, directory: config.workDirectory.appendingPathComponent("restore/snapshot"))
        do {
            try made.take()
        } catch let failure as SimulatorRestore.Failure {
            return .failure(failure)
        } catch {
            return .failure(.init("\(error)"))
        }
        return .success(made)
    }

    /// Why `--launch-directly` cannot be used for these targets and destinations; nil if it can. The prototype covers
    /// separate worker simulators running one app-hosted unit-test target, in a fixed order, on an iOS simulator under `xcodebuild`.
    static func launchDirectlyUnsupported(targets: [SharedProcess.Target], simulatorUDID: String?, workers: Int, destinations: Int,
                                          runner: TestRunner) -> String? {
        guard runner == .xcodebuild else { return "it needs xcodebuild as the runner" }
        guard destinations == 1 else { return "give one simulator and use --workers for additional simulators" }
        guard simulatorUDID != nil else { return "the destination is not an iOS simulator named by id" }
        guard targets.count == 1, let target = targets.first else {
            return "the selection runs \(targets.count) test targets or test-plan configurations; it is used with one"
        }
        guard target.isAppHosted else { return "\(target.label) is not hosted by an app" }
        guard !target.randomOrder else { return "the tests of \(target.label) run in random order" }
        return nil
    }

    /// The choice of `--shared-process auto`. A run that is continued (`--resume`) keeps the choice of the run it
    /// continues, which is kept in the work directory: the observations in the journal were made in that mode.
    /// The warning `workersAboveMachine`: more workers than this Mac carries at once (`ProjectSetup.workersForMachine`).
    /// The verdicts stay the same; only the time suffers, since the workers' runs slow each other down.
    static func workersAboveMachine(workers: Int, cores: Int, memoryGB: Int) -> String? {
        let carried = ProjectSetup.workersForMachine(cores: cores, memoryGB: memoryGB)
        guard workers > 1, workers > carried else { return nil }
        return "\(workers) workers on a Mac with \(cores) cores and \(memoryGB) GB of memory, which carries \(carried) (one per four cores and eight GB). "
            + "Their runs slow each other down, and the run can take longer than with \(carried == 1 ? "one worker" : "\(carried) workers"): "
            + "on a GitHub macOS runner with three cores and seven GB, two workers finished fewer mutants in the same time than one. The verdicts are not affected."
    }

    func sharedProcessChoice(targets: [String], mutants: Int, timeouts: TimeoutPolicy, baselineSeconds: Double, secondRun: Double?,
                             reachedSuites: [String]?, suitesNamed: Bool) -> RunDurations.SharedProcessChoice {
        let units = max(targets.count, 1)
        let file = config.workDirectory.appendingPathComponent("shared-process-choice.json")
        if config.resume, let data = try? Data(contentsOf: file),
           var earlier = try? JSONDecoder().decode(RunDurations.SharedProcessChoice.self, from: data) {
            earlier.reason += " (the choice of the run that is continued)"
            return earlier
        }
        // A launch: what the baseline needed until its first test started, or else what it spent outside its tests
        let launch = timeouts.startupSeconds ?? (timeouts.suiteSeconds.isEmpty ? nil : timeouts.overheadSeconds)
        // One run without mutants at the start: the tests of the whole selection
        let tests = timeouts.suiteSeconds.isEmpty ? max(baselineSeconds - (launch ?? 0), 0) : timeouts.suiteSeconds.values.reduce(0, +)
        var choice = SharedProcessChoice.decide(mutants: mutants, launchSeconds: launch, startupRunSeconds: tests,
                                                secondRunSeconds: units == 1 ? secondRun : nil, units: units)
        // Several units: each runs only its own target's tests at its start, when the baseline's suite times say which;
        // without them, the baseline's tests are those of all units together
        if units > 1, timeouts.suiteSeconds.isEmpty {
            choice = SharedProcessChoice.decide(mutants: mutants, launchSeconds: launch, allUnitsTestSeconds: tests, units: units)
        } else if units > 1 {
            let resolved = suitesNamed ? SharedProcessChoice.unitStarts(targets: targets, suiteSeconds: timeouts.suiteSeconds, narrowed: reachedSuites)
                                       : (starts: nil, unresolved: "a suite of the baseline has no identifier")
            if let starts = resolved.starts {
                choice = SharedProcessChoice.decide(mutants: mutants, launchSeconds: launch, starts: starts, narrowed: reachedSuites != nil)
            } else if let why = resolved.unresolved {
                choice.reason += "; each unit is charged all selected tests, since the tests of each unit's target are not known: \(why)"
            }
        }
        if let data = try? JSONEncoder().encode(choice) { try? data.write(to: file) }
        return choice
    }

    /// The warning `sharedProcessUnavailable`. When shared processes were not asked for (the default mode, `auto`), it
    /// says so and how to leave them out, which gives the same verdicts without the attempt.
    static func sharedProcessUnavailableMessage(_ reason: String, byDefault: Bool) -> String {
        "Shared processes\(byDefault ? " (the default, --shared-process auto)" : "") were not used: \(reason). Every mutant was run in a process of its own."
            + (byDefault ? " The verdicts are not affected; --shared-process off leaves shared processes out from the start." : "")
    }

    /// With one process per mutant, each detection is followed by a launch of the test host without mutants. When
    /// those launches are a large part of the mutant phase, the line says so and names what makes them cheaper.
    static func controlShareHint(controlSeconds: Double, mutantPhaseSeconds: Double, sharedProcess: Bool) -> String? {
        guard !sharedProcess, mutantPhaseSeconds > 0, controlSeconds / mutantPhaseSeconds >= 0.3 else { return nil }
        return String(format: "the runs without mutants took %.0f%% of the mutant phase: with one process per mutant, every run that does not pass is followed by one, so that state it left on the destination is not taken for a detection of the next mutant. With --shared-process these runs are made inside the test process (docs/speed.md).", controlSeconds / mutantPhaseSeconds * 100)
    }

    /// The failures of a stopped run's message, one line `    <test>: <message>` each. The further lines of a message
    /// (an assertion that prints a diff or an expanded macro) get six spaces before them, so that only the run's own
    /// lines start after exactly four: `init` tells a failure from a line of a message by that when it cuts a long one.
    static func failureLines<S: Sequence>(_ failures: S) -> String where S.Element == TestSummary.Failure {
        failures.map { failure in
            let lines = failure.message.split(separator: "\n", omittingEmptySubsequences: false)
            let message = ([lines.first.map(String.init) ?? ""] + lines.dropFirst().map { $0.isEmpty ? "" : "      " + $0 }).joined(separator: "\n")
            return "\n    \(failure.test): \(message)"
        }.joined()
    }

    static func formatDuration(_ seconds: Double) -> String {
        let total = Int(seconds.rounded())
        if total >= 3600 { return "\(total / 3600)h\(String(format: "%02d", (total % 3600) / 60))m" }
        if total >= 60 { return "\(total / 60)m\(String(format: "%02d", total % 60))s" }
        return "\(total)s"
    }

    /// Where the value of a run option came from, for a message: the command line, the profile or the `run` object of
    /// the config file, or a default such as that of the GitHub Action (`RunReport.Settings`).
    static func source(of key: String, settings: RunReport.Settings?) -> String {
        let file = settings?.file.map { URL(fileURLWithPath: $0).lastPathComponent } ?? "the config file"
        if let setting = settings?.defaults?[key] { return setting.source }
        if let setting = settings?.fromFile[key] {
            return setting.source == "config" ? "`run` in \(file)" : "--\(setting.source) in \(file)"
        }
        if settings?.overriddenByCommandLine.contains(key) == true { return "the command line, which replaced the value in \(file)" }
        return "the command line"
    }

    /// The message for a build that failed without a compiler error: what `xcodebuild` itself said, and, where the
    /// cause is a known one, what to do about it. (A guess such as "a script phase, linking or signing?" in place of
    /// the error line that is in the log sends the reader the wrong way.)
    /// - Parameter removedBesidePackage: `--package`: the workspaces and projects that were removed from beside
    ///   `Package.swift` in the copy. A scheme of theirs is not one of the package.
    static func buildFailureWithoutCompilerErrors(log: String, destination: String = "", destinationSource: String = "the command line",
                                                  githubActions: Bool = false, removedBesidePackage: [String] = []) -> String {
        let errors = buildErrorLines(inLog: log)
        let macros = untrustedMacroLines(inLog: log)
        let shown = shownErrorLines(errors, macros: macros).map { "\n    " + String($0.prefix(400)) }.joined()
        var hint = knownBuildCause(errors: errors, destination: destination, destinationSource: destinationSource, githubActions: githubActions).map { "\n  " + $0 } ?? ""
        if !removedBesidePackage.isEmpty, errors.contains(where: { $0.contains("does not contain a scheme named") }) {
            let names = removedBesidePackage.joined(separator: ", ")
            hint += "\n  With --package, \(ToolInfo.name) builds the package: it removed \(names) beside Package.swift from its copy, because xcodebuild would build those instead. `xcodebuild -list` in the checkout lists their schemes, not the package's. If the scheme is one of theirs, give --workspace or --project in place of --package (`package` in the config file); otherwise name a scheme of the package"
        }
        if errors.isEmpty {
            return "build-for-testing failed and the log names no error (a script phase, linking or signing may have failed); see the end of the log"
        }
        let why = macros.isEmpty ? "no compiler error; nothing points to a mutant" : "package macros were not enabled; not caused by a mutant"
        return "build-for-testing failed (\(why)):\(shown)\(hint)"
    }

    /// The five error lines that a message shows: the last ones of the log, or, when package macros were not allowed,
    /// the lines about them first (the compiler's errors in the code that uses them follow from those).
    static func shownErrorLines(_ errors: [String], macros: [String]) -> [String] {
        macros.isEmpty ? Array(errors.suffix(5)) : Array((macros + errors.filter { !macros.contains($0) }).prefix(5))
    }

    /// The message that stops the run when a build failed on package macros that xcodebuild was not allowed to use:
    /// they stop every build whatever the mutants, so no mutant is blamed and no build is spent on finding one. nil:
    /// the log names no such macro.
    static func untrustedMacroStop(inLog log: String) -> String? {
        untrustedMacroLines(inLog: log).isEmpty ? nil : buildFailureWithoutCompilerErrors(log: log)
    }

    /// The warning that several workers share one destination.
    static func sharedDestinationMessage(workers: Int, xcode: XcodeOptions, confirmKills: KillConfirmation) -> String {
        "\(workers) workers run on one destination (\(xcode.runner == .swiftpm ? "swift test on this machine" : xcode.destination)), so their test processes can disturb each other. " + (confirmKills == .none
            ? "With --confirm-kills none, a test that fails for that reason is reported as a detection."
            : "Every mutant that is detected while they run side by side is run again alone at the end, and that run decides; --workers therefore saves time only on the mutants that survive.")
    }

    /// The executor's warnings after the destinations were settled. The first `taken` of them were put into `warnings`
    /// at `start` before; settling may have added to one of those (a stateLeak of the same mutant), so they are taken
    /// again, and the warnings that settling added are appended.
    static func takeSettlingWarnings(_ executorWarnings: [RunWarning], into warnings: inout [RunWarning], start: Int, taken: Int) {
        if executorWarnings.count >= taken {
            warnings.replaceSubrange(start..<(start + taken), with: executorWarnings.prefix(taken))
        }
        warnings += executorWarnings.dropFirst(taken)
    }

    /// The heartbeat's hint during the final baseline run under xcodebuild on worker `worker` (nil: the only one run):
    /// "on worker 2; 12 tests ended so far".
    static func finalBaselineHint(log: URL, worker: Int?) -> String? {
        let parts = [worker.map { "on worker \($0 + 1)" }, RunProgress.testProgress(inLogs: RunProgress.testLogs(log.path))?.text("so far")].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: "; ")
    }

    /// Writes how the run's required work ended into the journal: finished only when it completed, and the workers whose
    /// check has no outcome when it was stopped after its last mutant. Returns why the journal could not be written, if
    /// it could not: a run whose journal does not say that it finished is offered to --resume, which repeats its checks.
    static func recordEnd(_ end: RunEnd, in journal: Journal, stateLeaks: [RunWarning] = []) -> String? {
        do {
            if end.writesFinished {
                try journal.recordFinished()
            } else if let phase = end.stoppedCheck {
                try journal.record(stoppedCheck: .init(phase: phase, workers: end.uncheckedWorkers, stateLeaks: stateLeaks.isEmpty ? nil : stateLeaks))
            }
            return nil
        } catch {
            return "The end of the run could not be written to the journal (\(journal.url.path)): \(error). --resume may still offer to continue this run; it would report the checks as not repeated."
        }
    }

    /// Warnings whose `Log: <path>` names a file are given a copy of it in `directory` (named after the run's time and
    /// the file), and the message names the copy: the next run moves `logs/` away and writes its own logs there. A
    /// message can name several logs (a warning stateLeak that grew); each path is the longest text after `Log: ` that
    /// names a file (a path may hold spaces, and a sentence may follow it).
    static func keepingLogs(of warnings: [RunWarning], in directory: URL, stamp: String = String(Int(Date().timeIntervalSince1970))) -> [RunWarning] {
        warnings.map { warning in
            var message = warning.message
            var searchFrom = message.startIndex
            while let marker = message.range(of: "Log: ", range: searchFrom..<message.endIndex) {
                let rest = message[marker.upperBound...]
                let ends = rest.indices.filter { rest[$0] == " " } + [rest.endIndex]
                var isDirectory: ObjCBool = false
                guard let end = ends.reversed().first(where: {
                    FileManager.default.fileExists(atPath: String(rest[..<$0]), isDirectory: &isDirectory) && !isDirectory.boolValue
                }) else { searchFrom = marker.upperBound; continue }
                let path = String(rest[..<end])
                let copy = directory.appendingPathComponent("\(stamp)-\(URL(fileURLWithPath: path).lastPathComponent)")
                try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                try? FileManager.default.removeItem(at: copy)
                guard (try? FileManager.default.copyItem(atPath: path, toPath: copy.path)) != nil else { searchFrom = end; continue }
                let replacement = copy.path + " (a copy kept for --resume)"
                let offset = message.distance(from: message.startIndex, to: marker.upperBound) + replacement.count
                message.replaceSubrange(marker.upperBound..<end, with: replacement)
                searchFrom = message.index(message.startIndex, offsetBy: offset)
            }
            var kept = warning
            kept.message = message
            return kept
        }
    }

    /// The checks of the earlier run that `--resume` continues that cannot be repeated, by worker as the warnings of the
    /// final baseline name them (`RunEnd.checksNotRepeatable`).
    static func checksNotRepeated(_ stopped: [JournalLine.StoppedCheck]) -> [String] {
        RunEnd.checksNotRepeatable(recorded: stopped.map(\.workers)).map { "worker \($0 + 1)" }
    }

    /// Where the final baseline ran, for its warnings: nothing for the first worker, which is the run's destination.
    static func finalBaselinePlace(worker index: Int, description: String) -> String {
        index == 0 ? "" : " on worker \(index + 1) (\(description))"
    }

    /// The error lines of a build log that say that xcodebuild did not allow a package's macro ("Macro “…” from package
    /// “…” must be enabled before it can be used"), each once.
    static func untrustedMacroLines(inLog log: String) -> [String] {
        buildErrorLines(inLog: log).filter { $0.contains("must be enabled before it can be used") && $0.contains("Macro") }
    }

    /// The lines of a build log that report an error (`xcodebuild: error:`, `error:`, `<file>: error: `), each once.
    static func buildErrorLines(inLog log: String) -> [String] {
        var errors: [String] = []
        for line in log.split(separator: "\n").map({ $0.trimmingCharacters(in: .whitespaces) })
        where line.hasPrefix("xcodebuild: error:") || line.hasPrefix("error:") || line.contains(": error: ") {
            if !errors.contains(line) { errors.append(line) }
        }
        return errors
    }

    /// What to do about a failed build whose error lines show a known cause (Xcode missing, an unknown scheme, package
    /// macros that were not trusted, packages that could not be fetched, signing, a destination that names no device);
    /// nil when none is known. `forInit` names init's way of passing an option, which init writes into `run`.
    static func knownBuildCause(errors: [String], destination: String, destinationSource: String = "the command line", githubActions: Bool = false,
                                forInit: Bool = false) -> String? {
        let all = errors.joined(separator: "\n")
        let macros = untrustedMacroLines(inLog: all)
        if all.contains("missing DEVELOPER_DIR") || all.contains("requires Xcode") || all.contains("unable to find utility \"xcodebuild\"") || all.contains("no developer tools were found") {
            return "Xcode was not found. \(ToolInfo.name) runs xcodebuild, so it needs the Xcode application (the Command Line Tools alone are not enough), selected with `sudo xcode-select -s /Applications/Xcode.app` or named in DEVELOPER_DIR. `xcode-select -p` shows what is selected."
        } else if all.contains("does not contain a scheme named") || all.contains("Scheme") && all.contains("is not currently configured") {
            return "Check --scheme. `xcodebuild -list` (in the package directory, or with -project / -workspace) shows the schemes; for a Swift package the scheme is the name of its one product, or <name>-Package when the package declares no product or several."
        } else if !macros.isEmpty {
            let how = forInit
                ? "Give init --build-arg=-skipMacroValidation: it builds and runs its trials with it, and writes it into `run.buildArg`."
                : "Pass --build-arg=-skipMacroValidation, or write `buildArg: -skipMacroValidation` into `run` of the config file."
            return "xcodebuild refuses the macros of Swift packages that have not been trusted on this machine (in Xcode, with Trust & Enable). -skipMacroValidation builds them without that check, so it trusts every macro of the packages that the project depends on: use it for your own project's dependencies, as on a CI machine. " + how
        } else if all.contains("Could not resolve package dependencies") || all.contains("Authentication failed") || all.contains("could not read Username") {
            return "The Swift packages could not be fetched in the work copy. --package-cache <an existing SourcePackages directory> avoids fetching them again."
        } else if all.contains("requires a development team") || all.contains("No profiles for") || all.contains("Signing for") || all.contains("Code Signing Error") {
            return "Code signing failed. For simulator and macOS test runs, --build-arg=CODE_SIGNING_ALLOWED=NO usually avoids it."
        } else if all.contains("Unable to find a destination matching") || all.contains("Unable to find a device matching") {
            let given = destination.isEmpty ? "The destination" : "The destination \(destination)"
            return "\(given) names no device that xcodebuild finds on this machine. " + DestinationAdvice.howToChange(source: destinationSource, githubActions: githubActions)
        }
        return nil
    }

    /// The first error line of a build log that says a file was not found; nil when there is none.
    static func missingFileLine(inLog log: String) -> String? {
        let markers = ["No such file or directory", "could not find included file", "unable to open", "does not exist",
                       "doesn’t exist", "doesn't exist", "couldn’t be opened", "couldn't be opened", "cannot be found", "not found"]
        return log.split(separator: "\n").first { line in line.contains("error") && markers.contains { line.contains($0) } }
            .map { String($0.trimmingCharacters(in: .whitespaces).prefix(300)) }
    }

    /// If the build log has "file not found" errors, returns guidance about the files missing from the work copy.
    func missingFileHint(inLog log: String) -> String {
        guard let first = Self.missingFileLine(inLog: log) else { return "" }
        return """

              A file was not found: \(first)
              The build runs in a copy of \(layout.copyRoot.path) that holds only git-tracked files and untracked files that are not ignored.
              Files ignored by git (generated sources, local xcconfig / plist files, Pods) and files outside that directory are not in the copy.
              Create them with --prepare, which runs in the copy of --root with \(RunSession.originalRootEnvironmentVariable) set to the original directory, e.g.
                --prepare 'cp "$\(RunSession.originalRootEnvironmentVariable)/Config/Local.xcconfig" Config/ && xcodegen generate'
            """
    }

    /// What is known about the infection of a Survived mutant: its value always changes (and it was reached, or it
    /// would not have survived), or the run after the verdicts compared its value with the original one.
    static func infection(of mutant: Mutant, observed: Set<Int>, record: InfectionRecord?) -> MutantResult.Infection? {
        switch InfectionObservation.mode(for: mutant) {
        case .always:
            return .infected
        case .compared:
            guard observed.contains(mutant.id), let record, record.observed.contains(mutant.id) else { return nil }
            return record.infected.contains(mutant.id) ? .infected : .notInfected
        case nil:
            return nil
        }
    }

    /// The test that saw the mutated value of a Survived differ, as `infectedBy`: only for a value that the run after the
    /// verdicts compared and found different, and only when its trace names the test (`InfectionWitness`).
    static func infectedBy(of mutant: Mutant, infection: MutantResult.Infection?, witnesses: [Int: String]) -> [String]? {
        guard infection == .infected, InfectionObservation.mode(for: mutant) == .compared, let test = witnesses[mutant.id] else { return nil }
        return [test]
    }

    /// Rewrites the target files in the work copy with text in which only the specified mutants are instrumented.
    func instrument(_ mutants: [Mutant], sources: [String: String]) throws {
        let byFile = Dictionary(grouping: mutants, by: \.file)
        branchMaps = [:]
        copyMaps = [:]
        for (file, source) in sources {
            let fileMutants = byFile[file] ?? []
            var (instrumented, branches, copies) = Instrumenter.instrumentWithRanges(source: source, mutants: fileMutants, names: names, observing: observing)
            var verification = InstrumentationVerifier.verify(original: source, instrumented: instrumented, mutants: fileMutants)
            let observedHere = observing.intersection(fileMutants.map(\.id))
            if !verification.isValid, !observedHere.isEmpty {
                // The comparisons nest the expressions deeper (the parser has a limit): embed the file without them
                observing.subtract(observedHere)
                (instrumented, branches, copies) = Instrumenter.instrumentWithRanges(source: source, mutants: fileMutants, names: names)
                verification = InstrumentationVerifier.verify(original: source, instrumented: instrumented, mutants: fileMutants)
            }
            branchMaps[file] = (instrumented, branches)
            copyMaps[file] = copies
            guard verification.isValid else {
                throw RunError.stage("instrument", "static verification failed for \(file): \(verification.problems.joined(separator: "; "))", log: nil)
            }
            // Atomic: the file in the copy may be a link, and its target (the user's own file) must not be written to
            try SourceText.write(instrumented, to: sourceDirectory.appendingPathComponent(file))
        }
    }

    /// Separates the build errors that the comparisons of observed mutants may have caused from the rest.
    ///
    /// An error in a mutated branch is that mutant's own (the same text without a comparison fails too). An error in
    /// the copy of a mutated version that a comparison holds, or elsewhere on the lines or in the declarations of
    /// observed mutants, may come from the comparison: those mutants are built without it. Returns nil when no error
    /// is of that kind; otherwise the mutants to build without the comparison and the other errors, as log lines.
    func observationErrors(in log: String, mutants: [Mutant]) -> (dropped: Set<Int>, otherErrors: String, located: Bool)? {
        let root = sourceDirectory.standardizedFileURL.resolvingSymlinksInPath().path + "/"
        let byFile = Dictionary(grouping: mutants, by: \.file)
        var dropped: Set<Int> = []
        var other = ""
        // Whether every comparison dropped was found by position (in a copy or an observed branch)
        var located = true
        for diagnostic in CompilerDiagnostic.errors(inLog: log) {
            let line = "\(diagnostic.path):\(diagnostic.line):\(diagnostic.column): error: \(diagnostic.message)\n"
            let path = URL(fileURLWithPath: diagnostic.path).standardizedFileURL.resolvingSymlinksInPath().path
            let relative = String(path.dropFirst(root.count))
            guard path.hasPrefix(root), let fileMutants = byFile[relative] else { other += line; continue }
            let observedHere = fileMutants.filter { observing.contains($0.id) }
            if let map = branchMaps[relative], let offset = Self.byteOffset(in: map.text, line: diagnostic.line, column: diagnostic.column) {
                let inBranches = map.branches.filter { $0.value.start <= offset && offset <= $0.value.end }.map(\.key)
                if !inBranches.isEmpty {
                    // The branch and the comparison are type-checked together: an observed mutant is first built
                    // without its comparison, and blamed only if its branch still fails then
                    let observedBranches = inBranches.filter { observing.contains($0) }
                    if observedBranches.isEmpty { other += line } else { dropped.formUnion(observedBranches) }
                    continue
                }
                let inCopies = (copyMaps[relative] ?? [:]).filter { $0.value.start <= offset && offset <= $0.value.end }.map(\.key)
                if !inCopies.isEmpty { dropped.formUnion(inCopies); continue }
            }
            // An error that the usual analysis puts on a mutant without a comparison is that mutant's
            let analyzed = analyzeCompileErrors(in: line, mutants: mutants)
            let culprits = analyzed.culprits.map(\.mutant.id) + analyzed.lines.flatMap { $0.mutants.map(\.id) }
            if !culprits.isEmpty, culprits.allSatisfy({ !observing.contains($0) }) { other += line; continue }
            located = false
            let onLine = observedHere.filter { $0.regionLines.contains(diagnostic.line) }
            let inDeclaration = observedHere.filter { $0.scope.lines.contains(diagnostic.line) }
            if !onLine.isEmpty {
                dropped.formUnion(onLine.map(\.id))
            } else if !inDeclaration.isEmpty {
                dropped.formUnion(inDeclaration.map(\.id))
            } else if !fileMutants.contains(where: { $0.scope.lines.contains(diagnostic.line) }) {
                // In no declaration with mutants: the comparison could be anywhere in the file
                if observedHere.isEmpty { other += line } else { dropped.formUnion(observedHere.map(\.id)) }
            } else {
                other += line
            }
        }
        return dropped.isEmpty ? nil : (dropped, other, located)
    }

    /// Identifies the offending mutants from the positions of build errors.
    /// Instrumentation keeps line numbers identical to the original source, so mutants whose range contains the error line are removed.
    /// Identification widens from the narrowest scope (to reduce bisection builds):
    /// 1. A mutated branch containing the diagnostic position (line and column) → only that mutant
    /// 2. Expression/statement switches on the diagnostic's line → all mutants on that line
    /// 3. All mutants in the declaration (function, etc.) containing the diagnostic's line (e.g. when a mutation changes a variable's type and a later line fails)
    /// 4. An error in a target file that matches none of these → the mutants of that file become suspects (`suspects`) and the caller bisects
    ///
    /// 3 may remove innocent mutants as collateral, so the reason (detail) says so: it is attributed as `.declaration`
    /// (collateral, not examined). 1, and 2 with the line's only mutant, are `.direct`. 2 with several mutants and none
    /// pinpointed is returned in `lines`: the caller bisects among them (`bisectLines`). (The compiler can put a mutant's own error outside its branch, on the switch
    /// around it, and a statement or case removal has no branch to pinpoint. When a mutation elsewhere made the line
    /// fail instead: such a culprit is returned with `unconfirmedLines`, and the caller confirms it or makes it
    /// collateral with later builds, #406.)
    /// On a line where another error is in a mutant's branch, an error outside the branches removes nothing: it may
    /// follow from that mutant, and the next build decides. A `.direct` attribution replaces a collateral one that
    /// another diagnostic gave the same mutant, so that the order of the errors in the log does not matter. A whole file is never removed at once
    /// (with dozens to hundreds of mutants per file, removing too many would thin out the results).
    func analyzeCompileErrors(in log: String, mutants: [Mutant]) -> (culprits: [CompileCulprit], suspects: [Mutant], lines: [UnpinpointedLine]) {
        let root = sourceDirectory.standardizedFileURL.resolvingSymlinksInPath().path + "/"
        let byFile = Dictionary(grouping: mutants, by: \.file)
        var culprits: [Int: CompileCulprit] = [:]
        var suspects: [Int: Mutant] = [:]
        // Lines with several mutants and an error in none of their branches, and the lines where an error was in a
        // mutant's branch: the former are decided after every diagnostic was read (below)
        var unpinpointedLines: [UnpinpointedLine] = []
        for diagnostic in CompilerDiagnostic.errors(inLog: log) {
            let path = URL(fileURLWithPath: diagnostic.path).standardizedFileURL.resolvingSymlinksInPath().path
            guard path.hasPrefix(root) else { continue }
            let relative = String(path.dropFirst(root.count))
            guard let fileMutants = byFile[relative] else { continue }
            let description = "\(relative):\(diagnostic.line):\(diagnostic.column): \(diagnostic.message)"
            // A switch that empties a body wraps the whole function, so it is not narrowed by line (handled by "same declaration" in 3).
            // Suspect switches that rewrite an expression before switches that merely wrap a statement in `if`
            let covering = fileMutants.filter { $0.operator != .emptyBody && $0.regionLines.contains(diagnostic.line) }
            let rewriting = covering.filter { !$0.operator.removesStatement }
            let onLine = rewriting.isEmpty ? covering : rewriting
            if onLine.isEmpty {
                let inDeclaration = fileMutants.filter { $0.scope.lines.contains(diagnostic.line) }
                if inDeclaration.isEmpty {
                    for m in fileMutants { suspects[m.id] = m }
                } else {
                    for m in inDeclaration where culprits[m.id] == nil {
                        culprits[m.id] = CompileCulprit(mutant: m, attribution: .declaration,
                                                        detail: "\(MutantResult.collateralDetailPrefix)\(m.scope.id) (the error is in this declaration, not on a mutated line): \(description)")
                    }
                }
                continue
            }
            // If there is a mutated branch containing the diagnostic position (line and column), remove only that mutant.
            // If none is found (e.g. an error in the original-side branch), remove all mutants on that line (the safe side)
            var pinpointed: [Mutant] = []
            if let map = branchMaps[relative], let offset = Self.byteOffset(in: map.text, line: diagnostic.line, column: diagnostic.column) {
                pinpointed = onLine.filter { m in
                    guard let branch = map.branches[m.id] else { return false }
                    return branch.start <= offset && offset <= branch.end
                }
                // Nested branches (an outer mutated version contains no inner ones, but just in case): narrow to the one with the shortest range
                if let shortest = pinpointed.min(by: { (map.branches[$0.id]?.length ?? 0) < (map.branches[$1.id]?.length ?? 0) }) {
                    pinpointed = [shortest]
                }
            }
            // None pinpointed and several mutants on the line: which of them fails is not known. Every mutant on the
            // line is a candidate, a statement removal too (it has no branch to pinpoint)
            if pinpointed.isEmpty, covering.count > 1 {
                unpinpointedLines.append(UnpinpointedLine(file: relative, line: diagnostic.line, mutants: covering, description: description))
                continue
            }
            // The line's only mutant, with the error in none of its branches: the compiler often puts a mutant's own
            // error on the switch around it, but a mutation elsewhere can make this line fail too. It stays unconfirmed
            // until a build without it (#406). A pinpointed error confirms it
            let unconfirmed: Set<String> = pinpointed.isEmpty ? ["\(relative):\(diagnostic.line)"] : []
            for m in (pinpointed.isEmpty ? onLine : pinpointed) {
                guard let current = culprits[m.id] else {
                    culprits[m.id] = CompileCulprit(mutant: m, attribution: .direct, detail: description, unconfirmedLines: unconfirmed)
                    continue
                }
                // (A pinpointed error replaces a collateral attribution of the same mutant: the error is in its own
                // branch. The rule of the only mutant on the line does not: the error may come from what removed the others)
                if current.attribution.isCollateral {
                    if !pinpointed.isEmpty { culprits[m.id] = CompileCulprit(mutant: m, attribution: .direct, detail: description) }
                    continue
                }
                // Already direct: a pinpointed error confirms it; another unconfirmed line is watched too
                if current.unconfirmedLines.isEmpty { continue }
                if unconfirmed.isEmpty { culprits[m.id] = CompileCulprit(mutant: m, attribution: .direct, detail: description) }
                else { culprits[m.id]?.unconfirmedLines.formUnion(unconfirmed) }
            }
        }
        // Lines that share a mutant (one that spans several lines) are one group for bisection, so that each mutant is
        // in one group. A group with a line where another error was in a mutant's branch, or with a mutant that is a
        // culprit already, waits for the next build: its error may follow from that mutant, and the next build,
        // without it, shows whether the line still fails. The caller bisects among the rest (`bisectLines`); their
        // mutants are no suspects (the suspects are left out of that bisection, and bisected after it when every line builds)
        var groups: [(lines: [UnpinpointedLine], ids: Set<Int>)] = []
        for entry in unpinpointedLines {
            let ids = Set(entry.mutants.map(\.id))
            let joined = groups.indices.filter { !groups[$0].ids.isDisjoint(with: ids) }
            var merged = (lines: [entry], ids: ids)
            for index in joined.reversed() {
                merged.lines = groups[index].lines + merged.lines
                merged.ids.formUnion(groups[index].ids)
                groups.remove(at: index)
            }
            groups.append(merged)
        }
        var lines: [UnpinpointedLine] = []
        for group in groups {
            // (A mutant pinpointed by another error on one of these lines is a culprit, and one of the line's mutants)
            guard !group.ids.contains(where: { culprits[$0] != nil }) else { continue }
            for id in group.ids { suspects[id] = nil }
            var seen: Set<Int> = []
            let mutants = group.lines.flatMap(\.mutants).filter { seen.insert($0.id).inserted }.sorted { $0.id < $1.id }
            let first = group.lines.min { ($0.file, $0.line) < ($1.file, $1.line) } ?? group.lines[0]
            lines.append(UnpinpointedLine(file: first.file, line: first.line, mutants: mutants, description: first.description,
                                          places: Set(group.lines.flatMap(\.places))))
        }
        return (culprits.values.sorted { $0.mutant.id < $1.mutant.id }, suspects.values.sorted { $0.id < $1.id }, lines)
    }

    /// What the log of a failed build without the suspects says while lines wait for their bisection (#518).
    enum FailedBaseReading: Equatable {
        /// No compiler error (a crash of the compiler, a full disk, a failed script phase): it says nothing about the
        /// mutants in the build, and the run stops as for any build that fails without compiler errors
        case withoutCompilerErrors
        /// Mutants of the build that it pins: they go first, as collateral, and the lines stay in the build
        case pinned([CompileCulprit])
        /// Compiler errors that pin no mutant: the lines go as collateral
        case nothingPinned
    }

    static func readingFailedBase(_ log: String, base: [Mutant], lines: [UnpinpointedLine], root: URL,
                                  analyze: (String) -> [CompileCulprit]) -> FailedBaseReading {
        guard !CompilerDiagnostic.errors(inLog: log).isEmpty else { return .withoutCompilerErrors }
        let pinned = pinnedOutside(in: log, base: base, lines: lines, root: root, analyze: analyze)
        return pinned.isEmpty ? .nothingPinned : .pinned(pinned)
    }

    /// The mutants of `base` that the log of a failed build of `base` pins (`analyze`, as `analyzeCompileErrors` reads a
    /// log): first without the errors on `lines`, whose own mutants are not in that build, so that nothing of `base`
    /// covers them; when that pins none, with them (a mutant of their declaration that changes what they use). That
    /// build is known to fail for a cause that is not pinned yet, which may also be what puts an error on a mutant's
    /// line: each one goes as collateral (removed with the lines' errors, not examined), not as a CompileError of its own.
    static func pinnedOutside(in log: String, base: [Mutant], lines: [UnpinpointedLine], root: URL,
                              analyze: (String) -> [CompileCulprit]) -> [CompileCulprit] {
        var outside = analyze(withoutDiagnostics(on: lines, in: log, root: root))
        if outside.isEmpty { outside = analyze(log) }
        return outside.map { culprit in
            guard !culprit.attribution.isCollateral else { return culprit }
            return CompileCulprit(mutant: culprit.mutant, attribution: .line,
                                  detail: "\(MutantResult.collateralDetailPrefix)the build without the mutants of the lines with errors (removed with them, not examined): \(culprit.detail)")
        }
    }

    /// The build log without the error lines of a diagnostic on one of `lines` (every line of each group, the path read
    /// as `analyzeCompileErrors` reads it).
    static func withoutDiagnostics(on lines: [UnpinpointedLine], in log: String, root: URL) -> String {
        let rootPath = root.standardizedFileURL.resolvingSymlinksInPath().path + "/"
        let places = Set(lines.flatMap(\.places))
        return log.split(separator: "\n", omittingEmptySubsequences: false).filter { line in
            guard let diagnostic = CompilerDiagnostic.errors(inLog: String(line)).first else { return true }
            let path = URL(fileURLWithPath: diagnostic.path).standardizedFileURL.resolvingSymlinksInPath().path
            guard path.hasPrefix(rootPath) else { return true }
            return !places.contains("\(path.dropFirst(rootPath.count)):\(diagnostic.line)")
        }.joined(separator: "\n")
    }

    /// The only mutants of lines that were removed with others for errors in none of their branches, after the build
    /// without them passed (#406). `build` builds the mutants of that build plus the given ones and says whether it
    /// passes. All of them together first: when that passes, they compile. Otherwise they are added back one at a
    /// time; one that fails is built with nothing else added: it fails, a CompileError of its own (`.direct`); it
    /// builds, its error needs mutants put back before it, and it goes as collateral. A mutant is counted as examined
    /// only on a build that differs from one that passes by that mutant alone. At most `budget` builds; what is left
    /// then goes as collateral. `lastBuilt`: the last build was the one with every mutant of `compiling`, and passed.
    static func confirmRemovedTogether(_ pending: [CompileCulprit], budget: Int, build: ([Mutant]) throws -> Bool) rethrows
        -> (direct: [CompileCulprit], compiling: [Mutant], collateral: [CompileCulprit], builds: Int, lastBuilt: Bool) {
        var direct: [CompileCulprit] = [], compiling: [Mutant] = [], collateral: [CompileCulprit] = []
        var builds = 0
        var lastBuilt = false
        func limit(_ culprit: CompileCulprit) -> CompileCulprit {
            CompileCulprit(mutant: culprit.mutant, attribution: .line,
                           detail: "excluded as the only mutant of its line together with other mutants, and not checked without them (the limit of bisect builds, --max-bisect-builds, was reached): \(culprit.detail)")
        }
        guard !pending.isEmpty else { return ([], [], [], 0, false) }
        guard builds < budget else { return ([], [], pending.map(limit), 0, false) }
        builds += 1
        if try build(pending.map(\.mutant)) { return ([], pending.map(\.mutant), [], builds, true) }
        // (With one, that build was the base and this mutant alone)
        if pending.count == 1 { return ([CompileCulprit(mutant: pending[0].mutant, attribution: .direct, detail: pending[0].detail)], [], [], builds, false) }
        for (index, culprit) in pending.enumerated() {
            // (The last build, when it passed, is still the one with every mutant of `compiling`)
            guard builds < budget else { collateral += pending[index...].map(limit); break }
            builds += 1
            if try build(compiling + [culprit.mutant]) {
                compiling.append(culprit.mutant)
                lastBuilt = true
                continue
            }
            lastBuilt = false
            if compiling.isEmpty {
                direct.append(CompileCulprit(mutant: culprit.mutant, attribution: .direct, detail: culprit.detail))
                continue
            }
            guard builds < budget else { collateral.append(limit(culprit)); continue }
            builds += 1
            if try build([culprit.mutant]) {
                collateral.append(CompileCulprit(mutant: culprit.mutant, attribution: .line,
                                                 detail: "excluded as the only mutant of its line together with other mutants: it builds without them, but not with those that compile (the error needs several of them together): \(culprit.detail)"))
            } else {
                direct.append(CompileCulprit(mutant: culprit.mutant, attribution: .direct, detail: culprit.detail))
            }
        }
        return (direct, compiling, collateral, builds, lastBuilt)
    }

    /// Whether the build that passes differs from the failed one (`before`: its number of mutants and its comparisons)
    /// by one removed mutant alone: then that mutant was the cause of the failure.
    static func confirmedAlone(before: (active: Int, observing: Set<Int>)?, active: Int, observing: Set<Int>) -> Bool {
        guard let before else { return false }
        return active == before.active - 1 && observing == before.observing
    }

    /// Unconfirmed culprits after a build without them failed on `failingLines`: those whose line fails again become
    /// collateral (`.line`, not examined); the others stay unconfirmed.
    static func revisit(_ unconfirmed: [CompileCulprit], failingLines: Set<String>) -> (collateral: [CompileCulprit], kept: [CompileCulprit]) {
        var collateral: [CompileCulprit] = []
        var kept: [CompileCulprit] = []
        for culprit in unconfirmed {
            guard let line = culprit.unconfirmedLines.sorted().first(where: { failingLines.contains($0) }) else { kept.append(culprit); continue }
            collateral.append(CompileCulprit(mutant: culprit.mutant, attribution: .line,
                                             detail: "excluded as the only mutant on line \(line), but the build still fails on that line without it (the error may come from another mutant): \(culprit.detail)"))
        }
        return (collateral, kept)
    }

    /// The places ("file:line", relative to the sources) of the errors in a build log.
    func errorLines(inLog log: String) -> Set<String> {
        let root = sourceDirectory.standardizedFileURL.resolvingSymlinksInPath().path + "/"
        return Set(CompilerDiagnostic.errors(inLog: log).compactMap { diagnostic in
            let path = URL(fileURLWithPath: diagnostic.path).standardizedFileURL.resolvingSymlinksInPath().path
            return path.hasPrefix(root) ? "\(path.dropFirst(root.count)):\(diagnostic.line)" : nil
        })
    }

    /// The warning for the mutants of lines given up in the run that is resumed (nil when there are none).
    static func resumedLineWarning(_ mutants: [Mutant]) -> RunWarning? {
        guard !mutants.isEmpty else { return nil }
        var seen: Set<String> = []
        let places = mutants.map { "\($0.file):\($0.regionLines.start)" }.filter { seen.insert($0).inserted }
        return RunWarning(kind: "compileErrorLineUnresolved",
                          message: "\(mutants.count) mutants with build errors in none of their mutated branches were removed without being examined in the run that is resumed; each mutant's detail says why (\(places.prefix(3).joined(separator: ", "))\(places.count > 3 ? ", …" : ""))")
    }

    /// A line with several mutants and a build error in none of their mutated branches.
    struct UnpinpointedLine: Equatable {
        var file: String
        var line: Int
        var mutants: [Mutant]
        /// The diagnostic, for the detail.
        var description: String
        /// Every line of the group (`file:line`), for lines that share a mutant: `line` is the first of them.
        var places: Set<String>

        init(file: String, line: Int, mutants: [Mutant], description: String, places: Set<String>? = nil) {
            self.file = file
            self.line = line
            self.mutants = mutants
            self.description = description
            self.places = places ?? ["\(file):\(line)"]
        }
    }

    /// What `bisectLines` found.
    struct LineBisection {
        /// The mutant whose line fails with it and builds without it, with its line.
        var culprit: (mutant: Mutant, line: UnpinpointedLine)?
        /// Mutants of lines that could not be bisected, by line: they go as collateral (not examined).
        var unresolved: [(line: UnpinpointedLine, mutants: [Mutant])] = []
        /// Why `unresolved` is not empty.
        var reason: String?
        /// Builds made.
        var builds = 0
        /// Every line built (with `othersLeftOut`): the cause is not among their mutants.
        var allBuilt = false
        /// `unresolved` holds a line that was never built without the others (no build was left for it): what the
        /// caller left out (comparisons, suspects) may be its cause, and goes first (the line stays in the build).
        var unresolvedUnbuilt = false
        /// The build without every line's mutants failed: the errors come at least partly from elsewhere (its log, of
        /// the base's mutants, may say where).
        var baseFailed = false
    }

    /// Bisects among the mutants of lines whose build errors are in none of their branches: first the build without
    /// every such mutant (it must pass, or the errors come from elsewhere), then, line after line, whether the line's
    /// mutants fail the build, and if so which one. One culprit is enough: the caller builds again, and a line that
    /// still fails comes back. Lines without a culprit stay in the build. With `budget` builds used up, the mutants of
    /// the line being bisected that are not shown to build are `unresolved`, and the other lines stay in the build: the
    /// next build shows whether they still fail. With no build left at the start, every line is `unresolved`. When the
    /// build without every such mutant fails, all of them are `unresolved`: the errors may come from elsewhere (which
    /// line's error does is not told apart, so the lines that hold their own cause go with them; conservative).
    ///
    /// Builds for a line of n mutants, the only line: 1 (without them) + ⌈log₂ n⌉, and 1 more to build the culprit with
    /// the base alone when it was shown to fail only with other mutants in the build; each further line adds 1 (with it).
    ///
    /// `othersLeftOut`: mutants besides the lines' are left out of `base` (suspects of the same build). Then the last
    /// line is not known to fail either and is built like the others; when every line builds, no line holds the cause
    /// (`allBuilt`), and the caller goes on with the others, the lines in the build.
    static func bisectLines(base: [Mutant], lines: [UnpinpointedLine], budget: Int, othersLeftOut: Bool = false,
                            builds: ([Mutant]) throws -> Bool) rethrows -> LineBisection {
        var outcome = LineBisection()
        func build(_ mutants: [Mutant]) throws -> Bool? {
            guard outcome.builds < budget else { return nil }
            outcome.builds += 1
            return try builds(mutants)
        }
        let limit = "the limit of bisect builds (--max-bisect-builds) was reached"
        guard let baseBuilds = try build(base) else {
            // No build left: nothing can be learned about any line, so all of them go at once (one rebuild, not one per line)
            outcome.unresolved = lines.map { ($0, $0.mutants) }
            outcome.unresolvedUnbuilt = true
            outcome.reason = limit
            return outcome
        }
        guard baseBuilds else {
            outcome.unresolved = lines.map { ($0, $0.mutants) }
            outcome.baseFailed = true
            outcome.reason = "the build fails without them as well, so the errors may come from mutants elsewhere"
            return outcome
        }
        var known = base
        for (index, line) in lines.enumerated() {
            // The last line, after every other line built: the whole build is known to fail with it (unless others
            // were left out)
            if index < lines.count - 1 || othersLeftOut {
                guard let builds = try build(known + line.mutants) else {
                    outcome.unresolved = [(line, line.mutants)]
                    outcome.unresolvedUnbuilt = true
                    outcome.reason = limit
                    return outcome
                }
                if builds { known += line.mutants; continue }
            }
            var remaining = line.mutants
            while remaining.count > 1 {
                let half = Array(remaining.prefix(remaining.count / 2))
                guard let builds = try build(known + half) else {
                    outcome.unresolved = [(line, remaining)]
                    outcome.reason = limit
                    return outcome
                }
                if builds { known += half; remaining.removeFirst(half.count) } else { remaining = half }
            }
            guard let culprit = remaining.first else { return outcome }
            // Shown to fail only with other mutants in the build (of lines that built, or of its own line): built with
            // the base alone, so that a failure that needs them together (the type checker's time limit, say) is not
            // put on one of them. A mutant that builds alone goes as collateral
            if known.count > base.count {
                guard let alone = try build(base + [culprit]) else {
                    outcome.unresolved = [(line, [culprit])]
                    outcome.reason = limit
                    return outcome
                }
                if alone {
                    outcome.unresolved = [(line, [culprit])]
                    outcome.reason = "the mutant that the bisection came to builds without the others, so the error needs several of them together"
                    return outcome
                }
            }
            outcome.culprit = (culprit, line)
            return outcome
        }
        outcome.allBuilt = true
        return outcome
    }

    /// The byte offset of a (1-based) line/column (UTF-8 bytes) position in the text.
    static func byteOffset(in text: String, line: Int, column: Int) -> Int? {
        var currentLine = 1
        var offset = 0
        for byte in text.utf8 {
            if currentLine == line { break }
            if byte == UInt8(ascii: "\n") { currentLine += 1 }
            offset += 1
        }
        guard currentLine == line else { return nil }
        return offset + column - 1
    }

    struct Evaluation {
        var status: MutantStatus
        var killedBy: [String] = []
        var duration: Double
        var activated: Bool
        var detail: String?
        var log: String?
    }

    /// Runs one mutant and returns the observation (the facts before the verdict).
    /// The limit that a run is reported to have exceeded: that of the whole run, or, when one of the limits around
    /// the first test stopped it, the time after which that happened.
    static func exceededLimit(_ outcome: ProcessOutcome, timeout: Double) -> Double {
        outcome.watchLimit == nil ? timeout : outcome.duration.rounded(.down)
    }

    func execute(_ mutant: Mutant, xcode: Xcode, xctestrun: URL, timeout: Double, attempt: Int, watch: LogWatch? = nil) throws -> (MutantObservation, log: String) {
        // Every run of a mutant under xcodebuild keeps a log of its own: the first is `mutant-<id>.log`, the
        // following ones `mutant-<id>-run2.log`, `-run3.log`, … (a run that is repeated after a limit stopped it,
        // the second run of a Crash, a run after a shared process); none overwrites another
        runCountLock.lock()
        runCounts[mutant.id, default: 0] += 1
        let number = runCounts[mutant.id] ?? 1
        runCountLock.unlock()
        let suffix = number > 1 ? "-run\(number)" : ""
        let trace = tracesDirectory.appendingPathComponent("\(mutant.id)\(suffix).trace")
        let log = logsDirectory.appendingPathComponent("mutant-\(mutant.id)\(suffix).log")
        let bundle = resultsDirectory.appendingPathComponent("mutant-\(mutant.id)\(suffix).xcresult")
        try? FileManager.default.removeItem(at: trace)
        let started = Date()
        let outcome = try xcode.testWithoutBuilding(
            xctestrun: xctestrun,
            environment: [
                "TEST_RUNNER_\(names.active)": String(mutant.id),
                "TEST_RUNNER_\(names.trace)": trace.path,
            ],
            resultBundle: bundle, log: log, timeout: timeout, watch: watch)
        let activated = Trace.read(trace).activated.contains(mutant.id)
        defer {
            if !config.keepResultBundles { try? FileManager.default.removeItem(at: bundle) }
        }

        if outcome.timedOut {
            xcode.terminateHostApps(xctestrun: xctestrun, logDirectory: logsDirectory)
        }
        let logText = (try? Data(contentsOf: log)).map { String(decoding: $0, as: UTF8.self) } ?? ""
        let summary = outcome.timedOut ? nil : TestSummary.load(bundle, interruptedBy: stop)
        var observation = MutantObservation(
            key: mutant.key, id: mutant.id, attempt: attempt, exitStatus: outcome.status, timedOut: outcome.timedOut,
            summary: summary, activated: activated, runnerErrorPattern: RunnerErrorPatterns.match(in: logText),
            // What the report says the run exceeded: the limit that stopped it
            durationSeconds: outcome.duration, timeoutSeconds: Self.exceededLimit(outcome, timeout: timeout))
        if xcode.options.runner == .swiftpm { observation.driver = "swift test" }
        if !outcome.timedOut, outcome.status != 0, summary.map({ $0.failedTests == 0 }) ?? true {
            observation.lastOutput = SwiftPMResults.lastOutput(logText)
            observation.logPath = log.path
            if xcode.options.runner == .swiftpm, !SwiftPMResults.crashes(inLog: logText).crashed {
                let open = SwiftPMResults.unfinishedSwiftTestingBeforeSummary(inLog: logText)
                if !open.isEmpty { observation.unfinishedSwiftTesting = open }
            }
        }
        let running = outcome.runningAtStop.isEmpty ? "" : "; running then: " + outcome.runningAtStop.prefix(5).joined(separator: ", ")
        func seconds(_ value: Double?) -> String { value.map { String(format: "%.0f s", $0) } ?? "the limit" }
        switch outcome.watchLimit {
        case "startup":
            observation.stoppedBeforeTests = true
            observation.limitNote = "no test had started after \(seconds(watch?.startupLimit)) (the limit until the first test: --timeout-factor × the time the baseline needed to get there + --timeout-constant; the run was made twice)"
        case "stall":
            observation.stoppedInTest = true
            observation.limitNote = "one test did not end: no test or suite started or ended for \(seconds(watch?.stallLimit)) (the limit for one test: --timeout-factor × the longest such time of the baseline + --timeout-constant; the run was made twice\(running))"
        case "afterStart":
            observation.limitNote = "the run went on for more than \(seconds(watch?.afterStart)) after its first test had started (the limit of the run, \(String(format: "%.0f s", timeout)), less what it allows for starting the host)"
        case "crash":
            observation.crashedIn = outcome.crashedIn ?? ""
            observation.failedBeforeCrash = outcome.failedBeforeCrash
            observation.timedOut = false
            // Several tests were running (Swift Testing runs tests side by side): none is named as the one that crashed
            if outcome.crashedIn == nil, !outcome.runningAtStop.isEmpty { observation.limitNote = "running then: " + outcome.runningAtStop.prefix(5).joined(separator: ", ") }
        default:
            break
        }
        // A limit stopped the run after its tests had started. Before that is a Timeout: did the host crash? A crash
        // report written during the run says so, also when xcodebuild had not yet written that it starts the host
        // again (then the first crash would have stopped the run). Only looked for here, in a run that is about to
        // be a Timeout, so it costs a run that passes or fails nothing.
        if outcome.timedOut, outcome.watchLimit != "startup", outcome.watchLimit != "crash", !stop.isStopped {
            let reports = SharedProcess.crashReports(bundleIdentifiers: Xcode.hostBundleIdentifiers(xctestrun: xctestrun), since: started,
                                                     device: xcode.simulatorUDID ?? SimulatorCheck.simulator(forDestination: xcode.options.destination, interruptedBy: stop)?.udid)
            // Without a crash report (one is not written for every crash, and on a busy Mac it can come late): the
            // host's own line that it terminates, when no test started or ended after it (`LogWatch.terminationLine`)
            let terminated = reports.isEmpty ? LogWatch.terminationLine(in: logText, hosts: Xcode.hostExecutableNames(xctestrun: xctestrun)) : nil
            if let terminated {
                observation.crashEvidence = "the test host wrote that it terminates, and no test started or ended after that: \"\(terminated)\"; xcodebuild had not started the host again when the run was stopped (\(observation.limitNote ?? "the limit of the run"))"
                observation.crashedIn = outcome.runningAtStop.count == 1 ? outcome.runningAtStop[0] : ""
                observation.failedBeforeCrash = observation.crashedIn.map { !$0.isEmpty && LogWatch.failed($0, in: logText) }
                observation.timedOut = false
                observation.stoppedInTest = nil
            } else if let report = reports.first {
                let what = SharedProcess.describeCrashReport(atPath: report).map { " (\($0))" } ?? ""
                observation.crashEvidence = "a crash report of the host was written during the run: \(report)\(what); xcodebuild had not started the host again when the run was stopped (\(observation.limitNote ?? "the limit of the run"))"
                observation.crashedIn = outcome.runningAtStop.count == 1 ? outcome.runningAtStop[0] : ""
                observation.failedBeforeCrash = observation.crashedIn.map { !$0.isEmpty && LogWatch.failed($0, in: logText) }
                observation.timedOut = false
                observation.stoppedInTest = nil
            }
        }
        return (observation, log.path)
    }
}

/// The record written by the test process (`R <ID>` = reached, `A <ID>` = evaluated as active).
enum Trace {
    static func read(_ url: URL) -> (reached: Set<Int>, activated: Set<Int>) {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return ([], []) }
        var reached: Set<Int> = []
        var activated: Set<Int> = []
        for line in text.split(separator: "\n") {
            let parts = line.split(separator: " ")
            guard parts.count == 2, let id = Int(parts[1]) else { continue }
            reached.insert(id)
            if parts[0] == "A" { activated.insert(id) }
        }
        return (reached, activated)
    }
}
