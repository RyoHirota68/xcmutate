import Foundation
import MutatorCore

/// `xcmutate init`: finds out how the project is built and tested, tries the faster modes on a sample of mutants, and
/// writes the run options into the config file `xcmutate.yml` (a `run` object and the profiles `pr` and `nightly`).
///
/// It never chooses an option that makes verdicts weaker (`--no-recheck-survivors`, `--trust-shared-survivors`,
/// `--confirm-kills none`), and it chooses no gate: those are decisions of the project. A faster mode is chosen only
/// when it gave the same verdicts as one process per mutant on the sample.
public enum ProjectSetup {
    public struct Options: Sendable {
        public var root: URL
        public var workspace: String?
        public var project: String?
        public var package: String?
        public var scheme: String?
        public var destination: String?
        /// `--runner`: nil for the default, `xcodebuild` on macOS and `swiftpm` elsewhere (there is no `xcodebuild`).
        public var runner: TestRunner?
        public var configFile: URL
        /// The JSON file of an earlier version at the root, which init moves into `configFile` (`targets`).
        public var legacyConfig: URL?
        /// Swift files (relative to the root) that the trials mutate: the sample is taken from them.
        public var files: [String] = []
        /// A directory (relative to the root): the trials mutate the Swift files below it.
        public var path: String?
        /// `--build-arg`, `--package-cache`, `--work-dir`: used for the build and the trials, and written into `run`.
        public var buildArguments: [String] = []
        public var packageCache: String?
        public var workDir: String?
        /// `--prepare`: run in the copy before each trial's build. Not written into `run`, which cannot hold a shell
        /// command (SECURITY.md): init says to give it to `run`, and leaves it as a comment.
        public var prepare: String?
        /// `--only-testing`, `--skip-testing`: the tests of the trials, written into `run`.
        public var onlyTesting: [String] = []
        public var skipTesting: [String] = []
        public var dryRun = false
        public var yes = false
        public var force = false
        /// The executable of the tool, for the trial runs.
        public var executable: String
        public var sample = 10
        /// The stop that the command line's signal handler reaches: an interrupt stops the commands of init (its trial
        /// runs among them). nil: nothing stops them before they end.
        public var stop: RunStop?

        /// The current directory of init (relative paths that were given are relative to it).
        public var cwd: URL

        public init(root: URL, configFile: URL, executable: String, cwd: URL? = nil) {
            self.cwd = cwd ?? URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            self.root = root
            self.configFile = configFile
            self.executable = executable
        }
    }

    /// Why init stopped. The phase comes first (`[discovery]`, `[build]`, `[trial 1 (one process per mutant): baseline]`), as
    /// a run names its stage.
    public struct Failure: Error, CustomStringConvertible {
        public var description: String
        init(_ text: String) { description = text }
        init(phase: String, _ text: String) { description = "[\(phase)] \(text)" }
    }

    // MARK: What was found

    /// The facts the recommendation rests on.
    /// Simulators that a Mac carries at once without slowing each other down: one per four cores and eight GB of memory.
    /// (A GitHub macOS runner with three cores and seven GB ran a selection about three times slower per worker with
    /// two simulators than with one, and so finished fewer mutants in the same time; a Mac with twelve cores and 48 GB
    /// ran it about 1.4 times slower per worker, and finished sooner.)
    public static func workersForMachine(cores: Int, memoryGB: Int) -> Int {
        max(1, min(cores / 4, memoryGB / 8))
    }

    public struct Facts: Equatable {
        public var container: (kind: String, path: String)
        public var scheme: String
        /// The schemes that `xcodebuild -list` gave besides `scheme`, for a message that names another; empty when
        /// `--scheme` named it (then nothing was listed).
        public var otherSchemes: [String] = []
        public var destination: String
        public var isSimulator: Bool
        public var configurations: [String] = []
        public var unitTargets: [String] = []
        public var uiTargets: [String] = []
        public var appHosted = false
        public var randomOrder = false
        public var defaultBranch: String?
        public var cores = ProcessInfo.processInfo.activeProcessorCount
        public var memoryGB = Int(ProcessInfo.processInfo.physicalMemory / 1_073_741_824)
        /// The destination to write: the simulator by its name and OS version (`destination` is its UDID, which only
        /// this Mac knows); nil to write `destination`.
        public var fileDestination: String?
        /// Why the privacy settings of the simulator could not be given to another simulator; nil when they could
        /// (then worker simulators of `run --workers` get them too).
        public var workerPrivacyProblem: String?
        /// Where the nightly profile writes the impact map (outside what git tracks), and why there.
        public var impactMap = (path: "", why: "")
        /// `--build-arg`, `--package-cache`, `--work-dir` as they are written into `run`.
        public var buildArguments: [String] = []
        public var packageCache: String?
        public var workDir: String?
        /// `--prepare` given to init: said in a comment of `run`, not written as a key.
        public var prepare: String?
        /// `--package`: the workspaces and projects beside `Package.swift` that the copy of the discovery build was made
        /// without, so that xcodebuild builds the package: removed from it (a run removes them from its copy too), or
        /// left out by git, which ignores them. Not empty: the discovery build ran in that copy.
        public var removedBesidePackage: [String] = []
        /// `--only-testing`, `--skip-testing` given to init.
        public var onlyTesting: [String] = []
        public var skipTesting: [String] = []

        /// The unit-test targets that the trials run: those that `--only-testing` names (all without it), less those
        /// that `--skip-testing` leaves out whole.
        public var selectedUnitTargets: [String] {
            func target(_ test: String) -> String { String(test.split(separator: "/", maxSplits: 1).first ?? "") }
            let named = onlyTesting.isEmpty ? unitTargets : unitTargets.filter { unit in onlyTesting.contains { target($0) == unit } }
            return named.filter { !skipTesting.contains($0) }
        }

        /// The tests that the trials and later runs take: those given to init, else the unit-test targets when the
        /// scheme also has UI test targets (not supported) that `--skip-testing` does not all leave out, else all of
        /// them.
        public var testsToRun: [String] {
            if !onlyTesting.isEmpty { return onlyTesting }
            return uiTargets.allSatisfy { skipTesting.contains($0) } ? [] : unitTargets
        }

        /// `swiftpm`: the package is built and tested with SwiftPM (`--runner swiftpm`); no scheme and no destination.
        public var runner: TestRunner = .xcodebuild
        /// Linux: no shared processes and no `--select-tests reach` (they need Xcode's `xctest` agent, and the lines
        /// that XCTest writes there).
        public var onLinux = false

        public static func == (a: Facts, b: Facts) -> Bool {
            a.container.kind == b.container.kind && a.container.path == b.container.path && a.scheme == b.scheme && a.otherSchemes == b.otherSchemes && a.destination == b.destination
                && a.isSimulator == b.isSimulator && a.configurations == b.configurations && a.unitTargets == b.unitTargets && a.uiTargets == b.uiTargets
                && a.appHosted == b.appHosted && a.randomOrder == b.randomOrder && a.defaultBranch == b.defaultBranch && a.cores == b.cores && a.memoryGB == b.memoryGB
                && a.fileDestination == b.fileDestination && a.workerPrivacyProblem == b.workerPrivacyProblem && a.impactMap == b.impactMap
                && a.buildArguments == b.buildArguments && a.packageCache == b.packageCache && a.workDir == b.workDir && a.prepare == b.prepare
                && a.removedBesidePackage == b.removedBesidePackage
                && a.onlyTesting == b.onlyTesting && a.skipTesting == b.skipTesting
                && a.runner == b.runner && a.onLinux == b.onLinux
        }

        public init(container: (kind: String, path: String), scheme: String, destination: String, isSimulator: Bool) {
            self.container = container
            self.scheme = scheme
            self.destination = destination
            self.isSimulator = isSimulator
        }
    }

    /// `--prepare <command>` as words of a shell command line, for the messages that tell to give it to `run`.
    static func prepareArguments(_ command: String) -> String {
        "--prepare \(GitOwnership.shellQuoted(command))"
    }

    /// What a `run` or `plan` that init suggests needs besides the profile, to read the file init wrote or would write
    /// and to prepare the copy as init did: `--root` when the root is not the current directory, `--config` when a run
    /// at the root would not find that file by itself (another name or place, or another config file beside it), and
    /// the `--prepare` command given to init. Empty or starting with a space.
    static func suggestedArguments(_ options: Options) -> String {
        let found = (try? ConfigFile.locate(root: options.root)).map { CanonicalPath.of($0) }
        let config = found == CanonicalPath.of(options.configFile) ? [] : [configArgument(options)]
        return (rootArgument(options) + config + (options.prepare.map { [prepareArguments($0)] } ?? [])).map { " " + $0 }.joined()
    }

    /// `--root` when the root is not the one that a command started in `cwd` takes without it: the top of the git
    /// repository that `cwd` is in, else `cwd`.
    private static func rootArgument(_ options: Options) -> [String] {
        rootIsImplied(options.root, from: options.cwd, stop: options.stop) ? [] : ["--root \(GitOwnership.shellQuoted(options.root.path))"]
    }

    /// Whether `root` is the root that a command started in `directory` takes without `--root`: the top of the git
    /// repository that `directory` is in, else `directory`.
    static func rootIsImplied(_ root: URL, from directory: URL, stop: RunStop?) -> Bool {
        let top = (try? Subprocess.capture(["/usr/bin/git", "-C", directory.path, "rev-parse", "--show-toplevel"], timeout: 60, interruptedBy: stop))
            .flatMap { $0.status == 0 ? $0.output.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty : nil }
        return CanonicalPath.of(root) == CanonicalPath.of(top.map { URL(fileURLWithPath: $0) } ?? directory)
    }

    private static func configArgument(_ options: Options) -> String {
        "--config \(GitOwnership.shellQuoted(options.configFile.path))"
    }

    /// What one trial run on the sample gave.
    public struct Trial: Sendable, Equatable {
        public var exitCode: Int32
        /// The judged results by key: those of `results` that are not RunnerError, NotActivated, Ignored or CompileError.
        public var statuses: [String: String] = [:]
        /// Every result of the report by key, the unjudged ones included: the sample that `compare` checks to be the
        /// same in two trials before it compares their verdicts.
        public var results: [String: String] = [:]
        /// Keys that the report lists more than once, and results without a key or a status: evidence that `compare`
        /// does not trust.
        public var duplicateKeys: [String] = []
        public var unreadableResults = 0
        public var testCount = 0
        public var baselineSeconds = 0.0
        public var finalBaselineSeconds = 0.0
        /// Mutants in the report, and those of them that were run (not NotReached, not reused).
        public var mutants = 0
        public var executed = 0
        /// Wall-clock time of the mutant phase, and the part of it spent on the runs without mutants at the start of
        /// shared processes (`durations.breakdown.startupRunSeconds`), which does not grow with the number of mutants.
        public var phaseSeconds: Double?
        public var startupSeconds = 0.0
        /// The time a run spends per mutant run: the mutant phase without the runs at the start of shared processes,
        /// divided by the mutants that were run.
        public var secondsPerMutant: Double?
        public var warnings: [String: String] = [:]
        /// The messages of the run's `testFilterUnmatched` warnings: an `--only-testing` or `--skip-testing` value that
        /// selected or left out no test of the trial's baseline (one per value, which `warnings` would merge).
        public var testFilterFindings: [String] = []
        public var restoredStates: Int?
        public var restoreFallbacks: Int?
        /// The shared processes that the run started (`durations.sharedProcess.processes`); 0 when none was.
        public var sharedProcesses = 0
        /// Measured: the wall-clock time of the whole trial (init's own clock), and from its report the copy, the
        /// builds in the copy, and their number.
        public var wallSeconds: Double?
        public var copySeconds: Double?
        public var buildSeconds: Double?
        public var buildCount = 0
        /// When the trial wrote no report: what the run said when it stopped (`[stage] …`, with the paths of the logs
        /// that init kept), nil when its output holds no such message.
        public var stopped: String?
        public init(exitCode: Int32) { self.exitCode = exitCode }
    }

    public struct Recommendation {
        /// The `run` object and the profiles, ready to be written into the config file.
        public var run: [String: Any]
        public var profiles: [String: [String: Any]]
        /// One line per choice, also written into the file (`_why`).
        public var reasons: [String]
        public var estimate: String
        /// The settings chosen, which trial they were measured in, how many verdicts were compared, and the first
        /// reason why a faster one was not chosen: said by init and written above the run options.
        public var choice: String
    }

    // MARK: Choosing

    /// The configuration for these facts and trials (a pure function: the choices and their reasons).
    /// Trial 1 (`plain`, one process per mutant against all tests) is the reference. Trial 2 (`fast`, `fastOptions`)
    /// is chosen when `compare` finds the same results for the same sample and it was faster per mutant; restore only
    /// when it put the simulator back at least once and never fell back. `reach`: trial 3, run when trial 2 is not
    /// chosen: one process per mutant with `--select-tests reach`. The profiles keep that selection only when trial 3
    /// agrees with trial 1 in the same way and was faster; otherwise every mutant runs all tests, as in trial 1.
    public static func recommend(facts: Facts, plain: Trial, fast: Trial?, fastOptions: [String], reach: Trial? = nil) -> Recommendation {
        let swiftpm = facts.runner == .swiftpm
        var run: [String: Any] = swiftpm ? [facts.container.kind: facts.container.path, "runner": TestRunner.swiftpm.rawValue]
            : [facts.container.kind: facts.container.path, "scheme": facts.scheme, "destination": facts.fileDestination ?? facts.destination]
        var why: [String: String] = [:]
        var reasons: [String] = []
        func note(_ key: String, _ text: String) {
            why[key] = text
            reasons.append("\(key): \(text)")
        }
        note(facts.container.kind, "the \(facts.container.kind) found at the top of the repository")
        if swiftpm {
            note("runner", facts.onLinux ? "SwiftPM builds and tests the package (swift build, swift test): there is no xcodebuild on Linux"
                : "SwiftPM builds and tests the package (swift build, swift test), as given to init")
        } else {
            note("scheme", "the scheme used for the trials")
        }
        if swiftpm {
            // No destination: the tests run on this machine
        } else if !facts.isSimulator {
            note("destination", "the tests run on macOS")
        } else if facts.fileDestination != nil {
            note("destination", "the simulator used for the trials, by its name and OS version, so that the file works on another Mac with a simulator of that name (its UDID is \(facts.destination.replacingOccurrences(of: "id=", with: "")) on this Mac only)")
        } else {
            note("destination", "the simulator used for the trials, by its UDID: its name and OS version do not name it alone (another simulator has them); give a destination by name when the file is used on other Macs")
        }
        if !facts.buildArguments.isEmpty {
            run["buildArg"] = facts.buildArguments
            note("buildArg", "given to init, and used for its build and trials")
        }
        if let cache = facts.packageCache {
            run["packageCache"] = cache
            note("packageCache", "given to init, and used for its build and trials")
        }
        if let workDir = facts.workDir {
            run["workDir"] = workDir
            note("workDir", "given to init")
        }
        if let prepare = facts.prepare {
            // A comment only: the file cannot make the tool run a command, so `run` refuses the key
            note("prepare", "given to init, and run in the copy of the project before each build of the trials. The config file cannot hold it (a file in the repository cannot make the tool run a command): give it to each run, \(Self.prepareArguments(prepare))")
        }
        if !facts.onlyTesting.isEmpty {
            run["onlyTesting"] = facts.onlyTesting
            note("onlyTesting", "given to init, and used for its trials")
        } else if !facts.testsToRun.isEmpty {
            run["onlyTesting"] = facts.unitTargets
            note("onlyTesting", "the unit-test targets; UI test targets (\(facts.uiTargets.joined(separator: ", "))) are not supported and are left out")
        }
        if !facts.skipTesting.isEmpty {
            run["skipTesting"] = facts.skipTesting
            note("skipTesting", "given to init, and used for its trials")
        }
        if facts.configurations.count > 1 {
            run["onlyTestConfiguration"] = [facts.configurations[0]]
            note("onlyTestConfiguration", "the test plan has \(facts.configurations.count) configurations (\(facts.configurations.joined(separator: ", "))); every one would run the tests again for every mutant. The first is used; name another if the code under test depends on what they vary")
        }
        // The faster modes: only when the sample gave the same verdicts with them, and then only when they were faster
        var shared = false
        var restore = false
        var restoreReason: String?
        var fastAgreement: (compared: Int, run: Int)?
        let fastName = "the trial with \(fastOptions.joined(separator: " "))"
        var fastReason = facts.onLinux ? "shared processes and --select-tests reach are not available on Linux, so there was no trial of them"
            : "no trial of the faster modes was possible"
        if let fast {
            switch compare(reference: plain, candidate: fast, name: fastName) {
            case .rejected(let reason):
                fastReason = reason
            case .agreed(let compared, let run):
                if let unavailable = fast.warnings["sharedProcessUnavailable"] {
                    fastReason = "shared processes cannot be used here: \(unavailable)"
                } else if fastOptions.contains("--shared-process"), fast.sharedProcesses == 0 {
                    fastReason = "\(fastName) started no shared process, so it did not show them to work here"
                } else if let slower = slowerReason(plain: plain, fast: fast, fastOptions: fastOptions) {
                    fastReason = slower
                } else if fastOptions.contains("restore"), let rejection = Self.restoreRejection(fast), let restored = fast.restoredStates, restored > 0 {
                    // Its time per mutant has runs without mutants replaced by putting the simulator back, which the
                    // profiles would not do: it does not show shared processes to be faster without restore
                    fastReason = "\(fastName) was faster with \(restored) state\(restored == 1 ? "" : "s") put back instead of runs without mutants, but restore is not used (\(rejection)), so its time does not show shared processes to be faster without it"
                } else {
                    shared = fastOptions.contains("--shared-process")
                    fastAgreement = (compared, run)
                    fastReason = String(format: "the same verdicts as one process per mutant for the %d judged mutants of the sample (%d of them run), and %.1f s per mutant against %.1f s",
                                        compared, run, fast.secondsPerMutant ?? 0, plain.secondsPerMutant ?? 0)
                    if fastOptions.contains("restore") {
                        restoreReason = Self.restoreRejection(fast)
                        restore = restoreReason == nil
                    }
                }
            }
        }
        // Without them, trial 3 (--select-tests reach, one process per mutant) decides whether the selection stays
        var reachChoice: ReachChoice?
        if !facts.onLinux && !shared {
            reachChoice = Self.reachChoice(plain: plain, reach: reach)
        }
        var pr: [String: Any] = ["selectTests": "reach"]
        // `run` refuses selectTests "impact" with onlyTesting, which `run` here holds then
        let impactHint = facts.testsToRun.isEmpty
            ? "\"impact\" with the nightly map makes the selection smaller; see docs/usage.md"
            : "\"impact\" with the nightly map makes the selection smaller, but it chooses the tests itself and is refused with onlyTesting in `run`: to use it, leave tests out with skipTesting instead\(facts.onlyTesting.isEmpty ? " (init --skip-testing with each UI test target writes no onlyTesting)" : ""); see docs/usage.md"
        var prWhy: [String: String] = ["selectTests": "each mutant runs the suites that reached it, and a survivor is rechecked against all tests (\(impactHint))"]
        var nightly: [String: Any] = ["selectTests": "reach", "writeImpactMap": facts.impactMap.path, "timeLimit": "3h"]
        var nightlyWhy: [String: String] = [
            "selectTests": "as for pull requests",
            "writeImpactMap": "the map that pull requests can use with selectTests \"impact\" and impactMap; \(facts.impactMap.why)",
            "timeLimit": "a nightly run ends with a report even if it does not finish; set it below the job's timeout",
        ]
        if swiftpm {
            // `--select-tests impact` is not there yet with SwiftPM: no map that nothing could read
            prWhy["selectTests"] = "each mutant runs the suites that reached it, and a survivor is rechecked against all tests"
            nightly["writeImpactMap"] = nil
            nightlyWhy["writeImpactMap"] = nil
        }
        if let reachChoice, reachChoice.kept {
            prWhy["selectTests"]! += "; trial 3 with \(reachOptions.joined(separator: " ")) showed it here: \(reachChoice.reason)"
        } else if let reachChoice {
            // Not shown to give the same verdicts faster: every mutant runs all tests, as trial 1 did, and no map is
            // written (it needs selectTests reach)
            pr["selectTests"] = nil
            prWhy["selectTests"] = nil
            prWhy["tests"] = "every mutant runs all tests, as in trial 1 (one process per mutant): --select-tests reach is not used, because \(reachChoice.reason)"
            nightly["selectTests"] = nil
            nightlyWhy["selectTests"] = nil
            nightlyWhy["tests"] = "as for pull requests"
            if nightly["writeImpactMap"] != nil {
                nightly["writeImpactMap"] = nil
                nightlyWhy["writeImpactMap"] = "not written: the map comes from a run with selectTests reach, which is not used here. For selectTests \"impact\" in pull requests, add selectTests: reach and writeImpactMap: \(facts.impactMap.path) to this profile once a run with reach gives the same verdicts as one against all tests"
            }
        }
        if facts.onLinux {
            // Neither the selection by reach nor the map that it writes works on Linux: every mutant runs all tests
            pr["selectTests"] = nil
            prWhy["selectTests"] = nil
            nightly["selectTests"] = nil
            nightly["writeImpactMap"] = nil
            nightlyWhy["selectTests"] = nil
            nightlyWhy["writeImpactMap"] = nil
            prWhy["tests"] = "every mutant runs all tests: --select-tests reach is not available on Linux"
        }
        if let branch = facts.defaultBranch {
            pr["since"] = branch
            prWhy["since"] = "the lines changed since the default branch; for a pull request with another base, give --since <base> to run"
        } else {
            // Not left out: without `since` the profile would mutate every file. null asks for the base instead
            pr["since"] = NSNull()
            prWhy["since"] = "no default branch was found (no origin/HEAD, origin/main, origin/master, main or master), so `run --profile pr` and `plan --profile pr` stop and ask for --since <branch the change merges into> instead of mutating every file. Write that branch here in place of null (origin/develop, say); preview the first run with `\(ToolInfo.name) plan --profile pr --since <branch>`"
        }
        if shared {
            pr["sharedProcess"] = "auto"
            prWhy["sharedProcess"] = "shared processes when they save time for the number of mutants (\(fastReason)). Each run decides this from its own number of mutants; when it chooses one process per mutant, that combination with selectTests reach\(restore ? " and confirmKills restore" : "") was not measured by the trials"
            nightly["sharedProcess"] = true
            nightlyWhy["sharedProcess"] = "many mutants run in one test process (\(fastReason))"
        } else {
            // Written out: without the key a run decides by itself (`--shared-process auto`, the default)
            run["sharedProcess"] = false
            note("sharedProcess", "one process per mutant (--shared-process off): \(fastReason)")
            prWhy["sharedProcess"] = "not used: \(fastReason)"
            nightlyWhy["sharedProcess"] = "not used: \(fastReason)"
        }
        if restore {
            pr["confirmKills"] = "restore"
            prWhy["confirmKills"] = "the simulator is put back instead of a run without mutants after a detection; the trial put it back \(fast?.restoredStates ?? 0) time\(fast?.restoredStates == 1 ? "" : "s") and never fell back to a run without mutants. It assumes tests that depend on nothing outside the simulator"
            nightly["confirmKills"] = "restore"
            nightlyWhy["confirmKills"] = prWhy["confirmKills"]
        } else if facts.isSimulator && facts.appHosted {
            prWhy["confirmKills"] = "the default (auto): putting the simulator back could not be shown to stand for a run without mutants in the trial\(restoreReason.map { " (\($0))" } ?? "")"
        }
        if facts.randomOrder {
            prWhy["order"] = "the tests run in random order: mutants run alone against all tests are run to the end"
        }
        if facts.isSimulator {
            let workers = min(4, Self.workersForMachine(cores: facts.cores, memoryGB: facts.memoryGB))
            if workers > 1, let problem = facts.workerPrivacyProblem {
                nightlyWhy["workers"] = "one simulator: the privacy settings of the simulator could not be given to the worker simulators that more workers would create (\(problem)), and a permission dialog there stops shared processes and fails tests"
            } else if workers > 1 {
                nightly["workers"] = workers
                nightlyWhy["workers"] = "\(workers) simulators at once: the value for this Mac (\(facts.cores) cores, \(facts.memoryGB) GB: one per four cores and eight GB, at most four), not measured by the trials (they ran on one simulator); set it for the machine that runs the nightly job"
                // Putting the simulator back works with one worker only; for many mutants the workers save more
                if nightly["confirmKills"] != nil {
                    nightly["confirmKills"] = nil
                    nightlyWhy["confirmKills"] = "the default (auto): putting the simulator back works with one worker, and \(workers) workers save more on a nightly run"
                }
            }
        }
        pr["_why"] = prWhy
        pr["_gateExamples"] = ["failOnSurvived": true, "baselineReport": "baseline/mutation.json", "stopWhenGateDecided": true]
        prWhy["_gateExamples"] = "no gate is chosen: put one of these keys into the profile when the project has decided on one"
        pr["_why"] = prWhy
        nightly["_why"] = nightlyWhy
        run["_why"] = why
        for (key, text) in prWhy.sorted(by: { $0.key < $1.key }) where key != "_gateExamples" { reasons.append("pr.\(key): \(text)") }
        for (key, text) in nightlyWhy.sorted(by: { $0.key < $1.key }) { reasons.append("nightly.\(key): \(text)") }
        // The estimate and the summary come from the trial that ran as the profiles run
        let estimate: String
        let choice: String
        let counted: (Int, Int) -> String = { compared, run in "the same verdicts as trial 1 for the \(compared) judged mutants of the sample (\(run) of them run)" }
        if shared, let fast, let fastAgreement {
            estimate = Self.estimate(plain: plain, fast: fast, mutants: 50, measuredWith: fastName)
            choice = "--select-tests reach with shared processes\(restore ? " and --confirm-kills restore" : ""), as in trial 2: \(counted(fastAgreement.compared, fastAgreement.run)); the times are trial 2's\(restoreReason.map { "; --confirm-kills restore is not used: \($0)" } ?? "")"
        } else if let reachChoice, reachChoice.kept, let reach, let agreement = reachChoice.agreement {
            estimate = Self.estimate(plain: reach, fast: nil, mutants: 50, measuredWith: "the trial with \(reachOptions.joined(separator: " ")), as the profiles run")
            choice = "--select-tests reach with one process per mutant, as in trial 3: \(counted(agreement.compared, agreement.run)); the times are trial 3's. Trial 2 is not used: \(fastReason)"
        } else if facts.onLinux {
            estimate = Self.estimate(plain: plain, fast: nil, mutants: 50, measuredWith: "the trial with --shared-process off, as the profiles run on Linux")
            choice = "every mutant against all tests with one process per mutant, as in trial 1: \(fastReason); the times are trial 1's"
        } else {
            estimate = Self.estimate(plain: plain, fast: nil, mutants: 50, measuredWith: "the trial with --shared-process off, every mutant against all tests, as the profiles run")
            choice = "every mutant against all tests with one process per mutant, as in trial 1; the times are trial 1's. Trial 2 is not used: \(fastReason). --select-tests reach is not used: \(reachChoice?.reason ?? "it was not tried")"
        }
        return Recommendation(run: run, profiles: ["pr": pr, "nightly": nightly], reasons: reasons, estimate: estimate, choice: choice)
    }

    /// What comparing a trial with trial 1 showed: the same result for every mutant of the same sample, with
    /// `compared` judged verdicts of which `run` were run (not NotReached), or the first reason why not.
    public enum Comparison: Equatable {
        case agreed(compared: Int, run: Int)
        case rejected(String)
    }

    /// Whether `candidate` gave the same verdicts as `reference` (trial 1). Its verdicts count only when both trials
    /// completed with a baseline of the same tests, both reports list each key once with a result, they list the same
    /// keys, every key has the same result in both (the unjudged ones too: a mutant that became CompileError in one
    /// trial is a difference, not a mutant to leave out), and at least one mutant was run. Time is not looked at here.
    /// `name`: the candidate, as the reasons say it ("the trial with …").
    static func compare(reference: Trial, candidate: Trial, name: String) -> Comparison {
        let referenceName = "trial 1 (one process per mutant)"
        for (trial, trialName) in [(reference, referenceName), (candidate, name)] {
            if trial.exitCode != 0 && trial.exitCode != 3 { return .rejected("\(trialName) did not complete (exit code \(trial.exitCode))") }
            if trial.testCount == 0 { return .rejected("\(trialName) ran no test in its baseline") }
            if trial.unreadableResults > 0 {
                return .rejected("the report of \(trialName) has \(trial.unreadableResults) result\(trial.unreadableResults == 1 ? "" : "s") without a key or a status")
            }
            if let first = trial.duplicateKeys.first {
                return .rejected("the report of \(trialName) lists \(trial.duplicateKeys.count) mutant\(trial.duplicateKeys.count == 1 ? "" : "s") more than once (first: \(first))")
            }
        }
        let referenceKeys = Set(reference.results.keys), candidateKeys = Set(candidate.results.keys)
        if referenceKeys != candidateKeys {
            let missing = referenceKeys.subtracting(candidateKeys).sorted(), extra = candidateKeys.subtracting(referenceKeys).sorted()
            return .rejected("\(name) did not have the same sample: \(missing.count) mutant\(missing.count == 1 ? "" : "s") of trial 1 \(missing.count == 1 ? "is" : "are") not in its report and \(extra.count) of its report \(extra.count == 1 ? "is" : "are") not in trial 1's (first: \((missing + extra)[0]))")
        }
        if candidate.testCount != reference.testCount {
            return .rejected("the baseline of \(name) ran \(candidate.testCount) tests against \(reference.testCount) in trial 1")
        }
        let differing = referenceKeys.filter { reference.results[$0] != candidate.results[$0] }.sorted()
        if let first = differing.first {
            return .rejected("\(name) gave other results than one process per mutant for \(differing.count) of \(referenceKeys.count) mutants (first: \(first), \(candidate.results[first] ?? "") against \(reference.results[first] ?? ""))")
        }
        let run = reference.statuses.values.filter { $0 != "NotReached" }.count
        if run == 0 {
            return .rejected("no mutant of the sample was run in the trials (\(reference.statuses.count) judged, all NotReached; \(referenceKeys.count - reference.statuses.count) not judged), so no verdict could be compared")
        }
        return .agreed(compared: reference.statuses.count, run: run)
    }

    /// Why the trial does not show that putting the simulator back stands for a run without mutants: it was not
    /// available, it fell back to a run without mutants, or it never put the simulator back (no detection needed it).
    /// nil when it put it back at least once and never fell back.
    static func restoreRejection(_ trial: Trial) -> String? {
        if let unavailable = trial.warnings["restoreUnavailable"] { return "putting the simulator back was not available in the trial: \(unavailable)" }
        if let fallbacks = trial.restoreFallbacks, fallbacks > 0 {
            return "the trial ran \(fallbacks) run\(fallbacks == 1 ? "" : "s") without mutants instead of putting the simulator back"
        }
        guard let restored = trial.restoredStates else {
            return "the report of the trial has no count of states put back, so putting the simulator back was not shown to work here"
        }
        guard restored > 0 else {
            return "the trial did not put the simulator back once (no detection needed it), so it was not shown to work here"
        }
        return nil
    }

    /// Whether the profiles keep `--select-tests reach` when the faster modes are not chosen, from trial 3, and why.
    struct ReachChoice {
        var kept: Bool
        var reason: String
        var agreement: (compared: Int, run: Int)?
    }

    /// Trial 3 keeps the selection when it gave the same verdicts as trial 1 (`compare`) and took less time per mutant
    /// run; a slower selection is not written for the workload that was measured.
    static func reachChoice(plain: Trial, reach: Trial?) -> ReachChoice {
        let name = "the trial with \(reachOptions.joined(separator: " "))"
        guard let reach else {
            let why = plain.executed == 0 ? "no mutant of trial 1 was run, so " : plain.secondsPerMutant == nil ? "trial 1 gave no time per mutant, so " : ""
            return ReachChoice(kept: false, reason: "\(why)there was no trial with --select-tests reach and one process per mutant")
        }
        switch compare(reference: plain, candidate: reach, name: name) {
        case .rejected(let reason):
            return ReachChoice(kept: false, reason: reason)
        case .agreed(let compared, let run):
            guard let plainEach = plain.secondsPerMutant, let reachEach = reach.secondsPerMutant else {
                return ReachChoice(kept: false, reason: "\(name) gave the same verdicts but no time per mutant to compare")
            }
            guard reachEach < plainEach else {
                return ReachChoice(kept: false, reason: String(format: "%@ gave the same verdicts but was not faster: %.1f s per mutant against %.1f s against all tests", name, reachEach, plainEach))
            }
            return ReachChoice(kept: true, reason: String(format: "the same verdicts as trial 1 for the %d judged mutants of the sample (%d of them run), and %.1f s per mutant against %.1f s against all tests", compared, run, reachEach, plainEach),
                               agreement: (compared, run))
        }
    }

    /// Why the faster modes are not used although they gave the same verdicts: they were not faster per mutant in the
    /// trial (or the trial ran no mutant to tell). nil when they were faster. The runs without mutants at the start of
    /// a shared process are left out of the comparison: they are paid once per process, not per mutant, and
    /// `sharedProcess: "auto"` weighs them against the number of mutants of each run.
    static func slowerReason(plain: Trial, fast: Trial, fastOptions: [String]) -> String? {
        guard let plainEach = plain.secondsPerMutant, let fastEach = fast.secondsPerMutant else {
            return "the trials ran no mutant, so \(fastOptions.joined(separator: " ")) was not shown to be faster"
        }
        guard fastEach < plainEach else {
            return String(format: "the trial with %@ was not faster: %.1f s per mutant against %.1f s with one process per mutant (the whole mutant phase took %.0f s against %.0f s)",
                          fastOptions.joined(separator: " "), fastEach, plainEach, fast.phaseSeconds ?? 0, plain.phaseSeconds ?? 0)
        }
        return nil
    }

    /// The options of trial 3: the selection by reach with one process per mutant, which the profiles keep when the
    /// faster modes are not written and this trial agreed with trial 1 in less time.
    static let reachOptions = ["--select-tests", "reach", "--shared-process", "off"]

    /// Whether a trial ran to its report: exit code 0, or 3 (mutants survived), with a baseline that ran tests.
    static func completed(_ trial: Trial) -> Bool {
        (trial.exitCode == 0 || trial.exitCode == 3) && trial.testCount > 0
    }

    /// What a run of `mutants` mutants would take after the build, from a trial: the time per mutant run, for the share
    /// of the sample's mutants that were run (the others are NotReached and cost nothing), plus what does not grow with
    /// the number of mutants (the baseline, the final baseline, the runs at the start of a shared process).
    /// `plain` is the trial of one process per mutant that the estimate comes from when `fast` is nil.
    /// `measuredWith`: which trial it is, said in the text.
    static func estimate(plain: Trial, fast: Trial?, mutants: Int, measuredWith: String) -> String {
        let trial = fast ?? plain
        guard let each = trial.secondsPerMutant else { return "no estimate: the trial gave no time per mutant" }
        let share = trial.mutants > 0 ? Double(trial.executed) / Double(trial.mutants) : 1
        let fixed = plain.baselineSeconds + (trial.finalBaselineSeconds > 0 ? trial.finalBaselineSeconds : plain.baselineSeconds) + (fast != nil ? trial.startupSeconds : 0)
        let seconds = RunTimeEstimate.seconds(fixed: fixed, perMutant: each, mutants: mutants, executedShare: share)
        let minutes = Int(seconds / 60 + 0.5)
        let span = seconds < 60 ? "under a minute" : "roughly \(minutes) minute\(minutes == 1 ? "" : "s")"
        return String(format: "a pull request with %d mutants: %@ after the build (measured in %@. In it %d of %d mutants were run, %.1f s each; %.0f s do not depend on the number of mutants: the baseline, the final baseline%@)",
                      mutants, span, measuredWith, trial.executed, trial.mutants, each, fixed, fast != nil ? ", the runs without mutants at the start of a shared process" : "")
    }

    /// Where the nightly profile writes the impact map: never inside what git tracks (a map written there is a change of
    /// the working tree for the runs that read it: `--select-tests impact` takes it for a changed file that is not Swift
    /// and runs every test, and other runs count it as an uncommitted change), and not in a work
    /// directory (`clean` removes those). In `.build` when git ignores it; else beside the default work directories,
    /// named after the repository and a hash of its path (two checkouts of the same name do not share a map).
    static func impactMapPath(root: URL, ignoredByGit: (String) -> Bool) -> (path: String, why: String) {
        let inBuild = ".build/\(ToolInfo.name)/impact.json"
        if ignoredByGit(inBuild) { return (inBuild, "in .build, which git ignores") }
        let hash = String(WorkDirectoryInfo.stableHash(CanonicalPath.of(root)), radix: 16)
        return ("~/Library/Caches/\(ToolNaming.cacheDirectoryName)/impact-\(root.lastPathComponent)-\(hash).json",
                "beside the default work directories, outside the repository (a file inside it would make the working tree dirty) and outside any work directory (clean removes those)")
    }

    /// Whether the text says that the disk is full, in the words of the system (`No space left on device`, `ENOSPC`,
    /// Foundation's out-of-space error). With `errorLinesOnly`, only lines that report an error are read: the output
    /// of a trial holds the output of the project's tests, which may say anything.
    static func saysDiskFull(_ text: String, errorLinesOnly: Bool = false) -> Bool {
        let words = ["No space left on device", "ENOSPC", "NSFileWriteOutOfSpaceError", "error 640"]
        let lines = errorLinesOnly
            ? text.split(whereSeparator: \.isNewline).filter { $0.range(of: "error", options: .caseInsensitive) != nil || $0.hasPrefix("\(ToolInfo.name):") }
            : [Substring(text)]
        return lines.contains { line in words.contains { line.contains($0) } }
    }

    /// The bytes free for `url`'s volume, as text (`12.3 GB`); nil if not known.
    static func freeSpace(at url: URL) -> String? {
        var existing = url
        while !FileManager.default.fileExists(atPath: existing.path), existing.path != "/" { existing.deleteLastPathComponent() }
        #if os(macOS)
        guard let values = try? existing.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
              let bytes = values.volumeAvailableCapacityForImportantUsage else { return nil }
        #else
        guard let values = try? existing.resourceValues(forKeys: [.volumeAvailableCapacityKey]),
              let bytes = values.volumeAvailableCapacity else { return nil }
        #endif
        return String(format: "%.1f GB", Double(bytes) / 1_000_000_000)
    }

    /// The config file with the recommendation in it: the other keys of an existing file are kept.
    public static func merged(existing: [String: Any]?, with recommendation: Recommendation) -> [String: Any] {
        var file = existing ?? [:]
        file["run"] = recommendation.run
        file["profiles"] = recommendation.profiles
        file["_estimate"] = recommendation.estimate
        file["_written"] = "by \(ToolInfo.name) init \(ToolInfo.version); the `_` keys are explanations and are not read"
        return file
    }

    /// The comment lines at the top of the file that init writes (and replaces when it writes again).
    /// The comment lines at the top of the file that init writes (and replaces when it writes again). The line about
    /// the destination only when it is a simulator: `platform=macOS` works on every Mac.
    static func header(simulator: Bool) -> String {
        var lines = [
            "# The config file of \(ToolInfo.name). The run options (run, profiles): \(ConfigFile.runOptionsDocumentation)",
            "# The other keys (exclude, operators, ...): \(ConfigFile.keysDocumentation)",
        ]
        if simulator {
            lines.append("# The destination names a simulator of the Mac where init ran. On CI or another Mac, give the destination there: --destination, or the input destination of the GitHub Action (which boots the simulator), wins over this file.")
        }
        return lines.joined(separator: "\n")
    }

    /// `text` without what an earlier init wrote besides `run` and `profiles`: its header lines and its paragraph
    /// "Written by …" (so that writing again replaces them instead of adding more).
    static func removingInitComments(_ text: String) -> String {
        let lines = text.components(separatedBy: "\n")
        var result: [String] = []
        var index = 0
        while index < lines.count {
            let line = lines[index]
            if line.hasPrefix("# The config file of \(ToolInfo.name).") || line.hasPrefix("# The other keys (exclude, operators, ...):")
                || line.hasPrefix("# The destination names a simulator of the Mac where init ran.") {
                index += 1
            } else if line.hasPrefix("# Written by \(ToolInfo.name) init ") {
                index += 1
                while index < lines.count, lines[index].hasPrefix("#") { index += 1 }
            } else {
                result.append(line)
                index += 1
            }
        }
        return result.joined(separator: "\n")
    }

    /// The YAML file with the recommendation: `run` and `profiles`, with the reasons as comments beside the keys.
    /// `existingText`: a YAML file that is there; its other keys and its comments are kept (its `run` and `profiles`
    /// and what an earlier init wrote around them are replaced). `carried`: keys of a JSON file of an earlier version,
    /// written after them; `notes`: its explanations (`_` keys), as comments above those keys.
    static func yamlDocument(_ recommendation: Recommendation, existingText: String?, carried: [String: Any], notes: [String] = []) -> String {
        let destination = recommendation.run["destination"] as? String ?? ""
        var parts = [header(simulator: !destination.isEmpty && !destination.contains("platform=macOS"))]
        if let existingText {
            let kept = removingInitComments(ConfigFile.removingTopLevel(["run", "profiles"], from: existingText)).trimmingCharacters(in: .newlines)
            if !kept.isEmpty { parts.append(kept) }
        }
        if !carried.isEmpty || !notes.isEmpty {
            var block = notes.map { ConfigFile.comment($0, indent: 0) }
            if !carried.isEmpty { block.append(String(ConfigFile.yaml(carried, indent: 0).dropFirst())) }
            parts.append(block.joined(separator: "\n"))
        }
        var written = ConfigFile.comment("Written by \(ToolInfo.name) init \(ToolInfo.version). Each choice has its reason above it. Chosen: \(recommendation.choice). Estimate: \(recommendation.estimate).", indent: 0)
        written += "\nrun:\n" + yamlBlock(recommendation.run, indent: 2)
        written += "\nprofiles:"
        for name in recommendation.profiles.keys.sorted() {
            written += "\n  \(ConfigFile.yamlKey(name)):\n" + yamlBlock(recommendation.profiles[name] ?? [:], indent: 4)
        }
        parts.append(written)
        return parts.joined(separator: "\n\n") + "\n"
    }

    /// The keys of a `run` object or a profile, each with its reason (`_why`) as a comment above it; the reasons for
    /// what was not chosen, and the gates (`_gateExamples`) as commented-out keys, after them.
    static func yamlBlock(_ object: [String: Any], indent: Int) -> String {
        let pad = String(repeating: " ", count: indent)
        let why = object["_why"] as? [String: String] ?? [:]
        var lines: [String] = []
        for key in object.keys.sorted() where !key.hasPrefix("_") {
            if let text = why[key] { lines.append(ConfigFile.comment(text, indent: indent)) }
            lines.append(pad + ConfigFile.yamlKey(key) + ":" + ConfigFile.yaml(object[key]!, indent: indent + 2))
        }
        for (key, text) in why.sorted(by: { $0.key < $1.key }) where object[key] == nil && !key.hasPrefix("_") {
            lines.append(ConfigFile.comment("\(key): \(text)", indent: indent))
        }
        if let gates = object["_gateExamples"] as? [String: Any] {
            lines.append(ConfigFile.comment(why["_gateExamples"] ?? "gates", indent: indent))
            for key in gates.keys.sorted() { lines.append("\(pad)# \(key):\(ConfigFile.yaml(gates[key]!, indent: 0))") }
        }
        return lines.joined(separator: "\n")
    }

    /// The values that a config file holds as the run reads them: `_` keys of a recommendation left out.
    static func withoutExplanations(_ value: Any) -> Any {
        if let object = value as? [String: Any] {
            return object.filter { !$0.key.hasPrefix("_") }.mapValues(withoutExplanations)
        }
        if let array = value as? [Any] { return array.map(withoutExplanations) }
        return value
    }

    /// Whether two values are the same as JSON (the types that the files hold).
    static func sameValue(_ a: Any, _ b: Any) -> Bool {
        let options: JSONSerialization.WritingOptions = [.sortedKeys, .fragmentsAllowed]
        guard JSONSerialization.isValidJSONObject([a]), JSONSerialization.isValidJSONObject([b]) else { return false }
        guard let left = try? JSONSerialization.data(withJSONObject: a, options: options),
              let right = try? JSONSerialization.data(withJSONObject: b, options: options) else { return false }
        return left == right
    }

    /// What init writes: the file, its text, and the file of an earlier version that the new one replaces.
    struct Output {
        var file: URL
        var text: String
        var replaces: URL?
        /// Set when the comments of an existing YAML file could not be kept (the file was written anew from its values).
        var commentsLost = false
    }

    /// Where init writes, and the JSON file of an earlier version at the root that it moves into that file: the file
    /// named with --config (a `.json` one is written as JSON and moves nothing); else the YAML file at the root, or a
    /// new `xcmutate.yml`. Two YAML files at the root stop it.
    public static func targets(given: URL?, root: URL) throws -> (target: URL, legacy: URL?) {
        let json = root.appendingPathComponent(ConfigFile.jsonName)
        let legacy = FileManager.default.fileExists(atPath: json.path) ? json : nil
        if let given {
            if ConfigFile.format(of: given) == .json { return (given, nil) }
            return (given, legacy.flatMap { CanonicalPath.of($0) == CanonicalPath.of(given) ? nil : $0 })
        }
        let yamls = [ConfigFile.yamlName, ConfigFile.yamlAlternativeName].map { root.appendingPathComponent($0) }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
        if yamls.count > 1 { throw ConfigFile.Ambiguous(paths: yamls.map(\.path) + (legacy.map { [$0.path] } ?? [])) }
        return (yamls.first ?? root.appendingPathComponent(ConfigFile.yamlName), legacy)
    }

    /// The settings the trials read: those of the file and, under them, those of the JSON file that is moved into it.
    static func settings(target: URL, legacy: URL?) throws -> [String: Any] {
        let own = try ConfigFile.object(at: target) ?? [:]
        let old = try legacy.flatMap { try ConfigFile.object(at: $0) } ?? [:]
        return old.merging(own) { $1 }.filter { !$0.key.hasPrefix("_") && !($0.value is NSNull) }
    }

    /// The file's values with a profile that is null read as an empty one, as `RunProfile` reads it: a profile with
    /// nothing but reasons (pr on Linux without a default branch) is a key followed only by comments, so that a key
    /// added or uncommented under it is a block of that profile.
    static func emptyProfiles(_ value: Any) -> Any {
        guard var top = value as? [String: Any], let profiles = top["profiles"] as? [String: Any] else { return value }
        top["profiles"] = profiles.mapValues { $0 is NSNull ? [String: Any]() : $0 }
        return top
    }

    /// The output for the recommendation. A `.json` target is written as JSON, as before. Otherwise YAML: into the
    /// YAML file that is there (keeping its other keys and comments), or into a new file; the settings of `legacy` (the
    /// JSON file of an earlier version) that the YAML file does not have are carried over, its explanations as
    /// comments, and the new file replaces it. The text must read back as what it is meant to hold.
    static func output(_ recommendation: Recommendation, target: URL, legacy: URL?) throws -> Output {
        let existing = try ConfigFile.object(at: target)
        if ConfigFile.format(of: target) == .json {
            return Output(file: target, text: json(merged(existing: existing, with: recommendation)))
        }
        let old = try legacy.flatMap { try ConfigFile.object(at: $0) } ?? [:]
        let own = (existing ?? [:]).filter { $0.key != "run" && $0.key != "profiles" }
        let carried = old.filter { $0.key != "run" && $0.key != "profiles" && !$0.key.hasPrefix("_") && own[$0.key] == nil }
        let notes = old.filter { $0.key.hasPrefix("_") && $0.key != "_why" }.sorted { $0.key < $1.key }
            .map { "From \(legacy?.lastPathComponent ?? ConfigFile.jsonName): \($0.key): \(($0.value as? String) ?? "\($0.value)")" }
        let expected = own.merging(carried) { $1 }
            .merging(["run": withoutExplanations(recommendation.run), "profiles": withoutExplanations(recommendation.profiles)]) { $1 }
        let existingText = existing == nil ? nil : try String(contentsOf: target, encoding: .utf8)
        var output = Output(file: target, text: yamlDocument(recommendation, existingText: existingText, carried: carried, notes: notes), replaces: legacy)
        if let read = try? ConfigFile.yamlValue(output.text), sameValue(Self.emptyProfiles(read), expected) { return output }
        // A file that cannot be edited by lines (flow style, for one): written anew from its values
        output.text = yamlDocument(recommendation, existingText: nil, carried: own.merging(carried) { $1 }, notes: notes)
        output.commentsLost = existingText != nil
        guard let read = try? ConfigFile.yamlValue(output.text), sameValue(Self.emptyProfiles(read), expected) else {
            throw Failure("the file that init would write to \(target.path) does not read back as the values it is meant to hold; nothing was written")
        }
        return output
    }

    public static func json(_ object: [String: Any]) -> String {
        guard JSONSerialization.isValidJSONObject(object), let data = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) else { return "{}" }
        return String(decoding: data, as: UTF8.self) + "\n"
    }

    // MARK: Finding out

    /// The output of a command. `launchError`: why it could not be started (the command does not exist, say);
    /// `timedOut`: it was stopped after `timeout`.
    static func capture(_ arguments: [String], cwd: String? = nil, timeout: TimeInterval = 600,
                        interruptedBy stop: RunStop?) -> (status: Int32, output: String, timedOut: Bool, launchError: String?) {
        let log = FileManager.default.temporaryDirectory.appendingPathComponent("\(ToolInfo.name)-init-\(UUID().uuidString).log").path
        defer { try? FileManager.default.removeItem(atPath: log) }
        do {
            let outcome = try Subprocess.run(arguments, cwd: cwd, logPath: log, timeout: timeout, interruptedBy: stop)
            return (outcome.status, (try? String(contentsOfFile: log, encoding: .utf8)) ?? "", outcome.timedOut, nil)
        } catch {
            return (-1, "", false, "\(error)")
        }
    }

    /// The workspaces, projects and `Package.swift` at the top of a directory: what a run can be given to build with
    /// `--workspace`, `--project` or `--package`. Read from the directory listing alone.
    public struct TopLevel: Sendable, Equatable {
        public var workspaces: [String]
        public var projects: [String]
        public var hasPackage: Bool

        /// The container that the setup takes by itself: the one workspace; else the one project; else the package
        /// (under SwiftPM, the package whatever else is there). Nil when there is none, or more than one to choose from.
        public func chosen(runner: TestRunner) -> (kind: String, path: String)? {
            if runner == .swiftpm { return hasPackage ? ("package", ".") : nil }
            if workspaces.count == 1 { return ("workspace", workspaces[0]) }
            if workspaces.isEmpty, projects.count == 1 { return ("project", projects[0]) }
            if workspaces.isEmpty, projects.isEmpty, hasPackage { return ("package", ".") }
            return nil
        }

        /// Every candidate, as the options that name it would (`Package.swift` for the package).
        public var all: [String] { workspaces + projects + (hasPackage ? ["Package.swift"] : []) }
    }

    /// What is at the top of `directory` (`TopLevel`).
    public static func topLevel(of directory: URL) -> TopLevel {
        let items = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return TopLevel(workspaces: items.filter { $0.hasSuffix(".xcworkspace") }.sorted(),
                        projects: items.filter { $0.hasSuffix(".xcodeproj") }.sorted(),
                        hasPackage: items.contains("Package.swift"))
    }

    /// The files and folders that a workspace lists (`<FileRef location = "group:Pods/Pods.xcodeproj">`), relative to
    /// its directory; locations of other kinds and those nested in groups are left out. Nil when the workspace cannot
    /// be read.
    public static func workspaceReferences(_ workspace: URL) -> [URL]? {
        guard let text = try? String(contentsOf: workspace.appendingPathComponent("contents.xcworkspacedata"), encoding: .utf8),
              let pattern = try? NSRegularExpression(pattern: #"location\s*=\s*"(group|container):([^"]*)""#) else { return nil }
        return pattern.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { match in
            Range(match.range(at: 2), in: text).map { workspace.deletingLastPathComponent().appendingPathComponent(String(text[$0])).standardizedFileURL }
        }
    }

    /// The shared schemes (`xcshareddata/xcschemes`) of a workspace or project, read from its files without running
    /// `xcodebuild -list` (which resolves the packages); for a workspace also those of the projects it lists. Nil when
    /// the files do not tell all the schemes that `xcodebuild` would list: a project without a shared scheme (`xcodebuild`
    /// then makes schemes of its own, one per target, or takes a user's scheme, which a work copy of the repository does
    /// not have when git ignores `xcuserdata`), a project that refers to a local Swift package (whose schemes `xcodebuild`
    /// lists too) or to a folder (which may be one), and a workspace whose members are not all projects listed directly in it.
    /// - Parameter path: the `.xcworkspace` or `.xcodeproj`, relative to `directory`.
    public static func schemesInFiles(kind: String, path: String, directory: URL) -> [String]? {
        let container = (path.hasPrefix("/") ? URL(fileURLWithPath: path) : directory.appendingPathComponent(path)).standardizedFileURL
        var projects = [container]
        if kind == "workspace" {
            guard let text = try? String(contentsOf: container.appendingPathComponent("contents.xcworkspacedata"), encoding: .utf8),
                  !text.contains("<Group"), !text.contains("&") else { return nil }
            projects = []
            // Every <FileRef location = "group:App.xcodeproj">, relative to the directory of the workspace
            guard let pattern = try? NSRegularExpression(pattern: #"location\s*=\s*"([^"]*)""#) else { return nil }
            for match in pattern.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                guard let range = Range(match.range(at: 1), in: text) else { return nil }
                let location = String(text[range])
                guard let colon = location.firstIndex(of: ":"), ["group", "container"].contains(location[..<colon]) else { return nil }
                let reference = String(location[location.index(after: colon)...])
                guard reference.hasSuffix(".xcodeproj") else { return nil }
                projects.append(container.deletingLastPathComponent().appendingPathComponent(reference).standardizedFileURL)
            }
            if projects.isEmpty { return nil }
        }
        func shared(_ bundle: URL) -> [String] {
            ((try? FileManager.default.contentsOfDirectory(atPath: bundle.appendingPathComponent("xcshareddata/xcschemes").path)) ?? [])
                .filter { $0.hasSuffix(".xcscheme") }.map { String($0.dropLast(".xcscheme".count)) }
        }
        // The workspace's own schemes, which it may not have
        var names = Set(kind == "workspace" ? shared(container) : [])
        for project in projects {
            let found = shared(project)
            guard !found.isEmpty,
                  let pbxproj = try? String(contentsOf: project.appendingPathComponent("project.pbxproj"), encoding: .utf8),
                  // A local package, as a package reference or as a folder dragged in (a folder may be one)
                  !pbxproj.contains("XCLocalSwiftPackageReference"), !pbxproj.contains("lastKnownFileType = folder;") else { return nil }
            names.formUnion(found)
        }
        return names.sorted()
    }

    /// The workspace, project or package at the root (or as given), and its scheme.
    static func container(_ options: Options, runner: TestRunner = .xcodebuild) throws -> (kind: String, path: String) {
        if let workspace = options.workspace { return ("workspace", workspace) }
        if let project = options.project { return ("project", project) }
        if let package = options.package { return ("package", package) }
        let top = topLevel(of: options.root)
        if let chosen = top.chosen(runner: runner) { return chosen }
        // SwiftPM tests a package only: a workspace or project beside it does not count
        if runner == .swiftpm {
            throw Failure(phase: "discovery", "no Package.swift at the top of \(options.root.path); with \(runnerSource(options)) init sets up a Swift package: name its directory with --package")
        }
        let found = top.all
        throw Failure(phase: "discovery", found.isEmpty
            ? "no workspace, project or Package.swift at the top of \(options.root.path); name one with --workspace, --project or --package"
            : "more than one of \(found.joined(separator: ", ")) at the top of \(options.root.path); name one with --workspace, --project or --package")
    }

    static func containerArguments(_ container: (kind: String, path: String)) -> [String] {
        container.kind == "package" ? [] : ["-\(container.kind)", container.path]
    }

    /// - Parameter rootName: the name of the checkout's root, which a package's scheme is named after (the root of
    ///   `options` may be a copy).
    /// - Returns: the scheme, and all the schemes that `xcodebuild -list` gave (none when `--scheme` names it).
    static func scheme(_ options: Options, container: (kind: String, path: String), rootName: String? = nil) throws -> (name: String, listed: [String]) {
        if let scheme = options.scheme { return (scheme, []) }
        let schemes = try listSchemes(root: options.root, container: container, interruptedBy: options.stop)
        let place = "\(container.kind) \(container.path)"
        guard !schemes.isEmpty else { throw Failure(phase: "discovery", "`xcodebuild -list` lists no scheme for the \(place); name one with --scheme (a scheme that is not shared may be missing from a fresh checkout: share it in Xcode's Manage Schemes)\(packageHint(root: options.root, container: container))") }
        if schemes.count == 1 { return (schemes[0], schemes) }
        let name = URL(fileURLWithPath: container.path == "." ? rootName ?? options.root.lastPathComponent : container.path).deletingPathExtension().lastPathComponent
        let preferred = preferredScheme(schemes, name: name, kind: container.kind)
        if let preferred, options.yes { return (preferred, schemes) }
        throw Failure(phase: "discovery", "the \(place) has the schemes \(schemes.joined(separator: ", ")); name one with --scheme\(preferred.map { " (with --yes, \($0) is taken)" } ?? "")")
    }

    /// A workspace or project with a `Package.swift` beside it at `root`: that `--package .` sets up the package. A
    /// workspace that refers to a project no longer there lists no scheme, while the package beside it builds.
    static func packageHint(root: URL, container: (kind: String, path: String)) -> String {
        guard container.kind != "package", FileManager.default.fileExists(atPath: root.appendingPathComponent("Package.swift").path) else { return "" }
        return "\n  There is a Package.swift beside it: to set up the package instead, give --package . (\(ToolInfo.name) then builds the package in a copy without the workspaces and projects beside it)"
    }

    /// The schemes that `xcodebuild -list` gives for the container under `root`.
    static func listSchemes(root: URL, container: (kind: String, path: String), interruptedBy stop: RunStop?) throws -> [String] {
        let cwd = container.kind == "package" ? root.appendingPathComponent(container.path).path : root.path
        // `-list` resolves the packages of a package or workspace into DerivedData and takes no -derivedDataPath; the
        // user default IDECustomDerivedDataLocation keeps it out of the default DerivedData
        let derivedData = FileManager.default.temporaryDirectory.appendingPathComponent("\(ToolInfo.name)-list-\(getpid())")
        defer {
            try? FileManager.default.removeItem(at: derivedData)
            PackageLockFiles.remove(under: derivedData)
        }
        let listed = capture(["/usr/bin/xcrun", "xcodebuild", "-list", "-json"] + containerArguments(container) + ["-IDECustomDerivedDataLocation=\(derivedData.path)"],
                             cwd: cwd, timeout: 300, interruptedBy: stop)
        guard listed.status == 0, let start = listed.output.firstIndex(of: "{"),
              let object = try? JSONSerialization.jsonObject(with: Data(listed.output[start...].utf8)) as? [String: Any] else {
            throw Failure(phase: "discovery", listFailure(listed, place: "\(container.kind) \(container.path)", arguments: containerArguments(container), cwd: cwd) + packageHint(root: root, container: container))
        }
        let body = (object["workspace"] ?? object["project"]) as? [String: Any]
        return body?["schemes"] as? [String] ?? []
    }

    /// The scheme that `--yes` takes among several, nil when none is named after the container. For a package,
    /// `<name>-Package` comes first: Xcode makes it when the package declares several products (or none), and only it
    /// holds the test targets; a product's own scheme has no test action. Otherwise the scheme named after the
    /// workspace or project comes first.
    static func preferredScheme(_ schemes: [String], name: String, kind: String) -> String? {
        let candidates = kind == "package" ? ["\(name)-Package", name] : [name, "\(name)-Package"]
        return candidates.first { schemes.contains($0) }
    }

    /// Why the scheme's build gave no unit-test target to run, and the schemes to try instead.
    static func noUnitTestTargetMessage(_ facts: Facts) -> String {
        let ui = facts.uiTargets.isEmpty ? "" : " (only UI test targets: \(facts.uiTargets.joined(separator: ", ")); UI tests are not supported)"
        return "the scheme \(facts.scheme) has no unit-test target\(ui)\(otherSchemesHint(facts)). Name a scheme whose test action has unit tests with --scheme"
    }

    /// "; the package also has the schemes …", `<name>-Package` first (in a package it is the scheme with all the test
    /// targets); empty when no other scheme is known.
    static func otherSchemesHint(_ facts: Facts) -> String {
        let others = facts.otherSchemes.filter { $0.hasSuffix("-Package") } + facts.otherSchemes.filter { !$0.hasSuffix("-Package") }
        return others.isEmpty ? "" : "; the \(facts.container.kind) also has the schemes \(others.joined(separator: ", "))"
    }

    /// What xcodebuild says when the scheme has no test action ("Scheme X is not currently configured for the test action.").
    static let noTestActionLine = "configured for the test action"

    /// Why `xcodebuild -list` gave no schemes: it could not be started, it did not end in time, or it failed.
    static func listFailure(_ listed: (status: Int32, output: String, timedOut: Bool, launchError: String?), place: String, arguments: [String], cwd: String) -> String {
        if let launchError = listed.launchError {
            return "`xcodebuild -list` could not be started to list the schemes of the \(place) (\(launchError)). Is Xcode installed, and does `xcode-select -p` name it? For a Swift package, init can use SwiftPM instead: --runner swiftpm"
        }
        let errors = RunSession.buildErrorLines(inLog: listed.output).suffix(3).map { "\n    " + String($0.prefix(400)) }.joined()
        let said = listed.timedOut ? " (it did not end within 5 minutes)" : errors.isEmpty ? " (exit code \(listed.status))" : ":\(errors)"
        return "`xcodebuild -list` did not list the schemes of the \(place)\(said)\n  Name the scheme with --scheme; `xcodebuild -list -json \(arguments.joined(separator: " "))` in \(cwd) shows the error again"
    }

    /// The runner of init: the one given, else `xcodebuild` on macOS and `swiftpm` elsewhere.
    static func runner(_ options: Options) -> TestRunner {
        if let runner = options.runner { return runner }
        #if os(macOS)
        return .xcodebuild
        #else
        return .swiftpm
        #endif
    }

    /// How the runner was chosen, for messages.
    static func runnerSource(_ options: Options) -> String {
        options.runner != nil ? "--runner \(runner(options).rawValue)" : "SwiftPM (the only runner on Linux)"
    }

    /// Options that do not go with `--runner swiftpm`, and why; nil when there is none.
    static func swiftPMRefusal(_ options: Options, onLinux: Bool) -> String? {
        var refused: [String] = []
        if options.workspace != nil || options.project != nil { refused.append("--workspace and --project (SwiftPM tests a package: --package)") }
        if options.scheme != nil { refused.append("--scheme (SwiftPM has no schemes)") }
        if let destination = options.destination, destination != "platform=macOS" || onLinux { refused.append("--destination (the tests run on this machine)") }
        if options.packageCache != nil { refused.append("--package-cache (not yet with --runner swiftpm)") }
        guard !refused.isEmpty else { return nil }
        return "with \(runnerSource(options)), init does not take \(refused.joined(separator: ", "))\(onLinux && options.runner == nil ? "; on Linux there is no xcodebuild" : "")"
    }

    /// A booted iPhone simulator, or nil (then a message says how to boot one).
    static func bootedSimulator(interruptedBy stop: RunStop?) -> (udid: String, name: String)? {
        let listed = capture(["/usr/bin/xcrun", "simctl", "list", "devices", "booted", "-j"], timeout: 60, interruptedBy: stop)
        guard let object = try? JSONSerialization.jsonObject(with: Data(listed.output.utf8)) as? [String: Any],
              let devices = object["devices"] as? [String: [[String: Any]]] else { return nil }
        for (runtime, list) in devices.sorted(by: { $0.key > $1.key }) where runtime.contains("iOS") {
            if let device = list.first(where: { ($0["name"] as? String)?.hasPrefix("iPhone") == true }) ?? list.first,
               let udid = device["udid"] as? String { return (udid, device["name"] as? String ?? udid) }
        }
        return nil
    }

    static func defaultBranch(root: URL, interruptedBy stop: RunStop?) -> String? {
        let head = capture(["git", "-C", root.path, "symbolic-ref", "--quiet", "--short", "refs/remotes/origin/HEAD"], timeout: 60, interruptedBy: stop)
        if head.status == 0, !head.output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return head.output.trimmingCharacters(in: .whitespacesAndNewlines) }
        for candidate in ["origin/main", "origin/master", "main", "master"] {
            if capture(["git", "-C", root.path, "rev-parse", "--verify", "--quiet", candidate], timeout: 60, interruptedBy: stop).status == 0 { return candidate }
        }
        return nil
    }

    /// Builds for testing (into `derivedData`) and reads the `.xctestrun` file: configurations, targets, the host, the order.
    /// - Parameter root: where the build runs: the checkout, or with --prepare the copy made by `preparedCopy`.
    /// - Parameter container: the container as the build there names it (an absolute path leads into the copy).
    static func inspectBuild(_ options: Options, facts: inout Facts, root: URL, container: (kind: String, path: String), derivedData: URL, log: URL) throws {
        let cwd = container.kind == "package" ? root.appendingPathComponent(container.path).path : root.path
        // The package cache goes where a run puts it: DerivedData's own SourcePackages
        if let cache = options.packageCache {
            let target = derivedData.appendingPathComponent("SourcePackages")
            try FileManager.default.createDirectory(at: derivedData, withIntermediateDirectories: true)
            let copy = try Subprocess.run(["/bin/cp", "-cR", resolved(cache, options).path, target.path], logPath: log.path, interruptedBy: options.stop)
            guard copy.status == 0 else { throw Failure(phase: "build", "the package cache \(cache) could not be copied (log: \(log.path))") }
        }
        var arguments = ["/usr/bin/xcrun", "xcodebuild", "build-for-testing"] + containerArguments(container)
        arguments += ["-scheme", facts.scheme, "-destination", facts.destination, "-derivedDataPath", derivedData.path, "COMPILER_INDEX_STORE_ENABLE=NO"]
        arguments += options.buildArguments
        let outcome = try Subprocess.run(arguments, cwd: cwd, logPath: log.path, timeout: 3600, interruptedBy: options.stop)
        // A scheme named with --scheme was not listed: list the others when a message names them
        func withOtherSchemes() -> Facts {
            var named = facts
            if options.scheme != nil, named.otherSchemes.isEmpty {
                named.otherSchemes = ((try? listSchemes(root: root, container: container, interruptedBy: options.stop)) ?? []).filter { $0 != facts.scheme }
            }
            return named
        }
        guard outcome.status == 0 else {
            let text = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
            let named = text.contains(noTestActionLine) ? withOtherSchemes() : facts
            throw Failure(phase: "build", buildFailure(log: text, logPath: log.path, facts: named, timedOut: outcome.timedOut))
        }
        let products = derivedData.appendingPathComponent("Build/Products")
        guard let xctestrun = ((try? FileManager.default.contentsOfDirectory(at: products, includingPropertiesForKeys: nil)) ?? []).first(where: { $0.pathExtension == "xctestrun" }) else {
            throw Failure(phase: "build", "the build of scheme \(facts.scheme) wrote no .xctestrun file; does the scheme have a test action with test targets?\(otherSchemesHint(withOtherSchemes())) (log: \(log.path))")
        }
        let targets = TestSelector.testTargets(xctestrun: xctestrun)
        facts.unitTargets = targets.filter { !$0.isUITest }.map(\.name)
        facts.uiTargets = targets.filter(\.isUITest).map(\.name)
        guard !facts.unitTargets.isEmpty else { throw Failure(phase: "build", noUnitTestTargetMessage(withOtherSchemes())) }
        facts.configurations = Xcode.testConfigurationNames(xctestrun: xctestrun)
        if let data = try? Data(contentsOf: xctestrun), let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] {
            var entries: [[String: Any]] = []
            for configuration in plist["TestConfigurations"] as? [[String: Any]] ?? [] { entries += configuration["TestTargets"] as? [[String: Any]] ?? [] }
            for (key, value) in plist where !key.hasPrefix("__") { if let entry = value as? [String: Any] { entries.append(entry) } }
            // Only the targets that the trials run: those that --only-testing and --skip-testing leave
            let selected = Set(facts.selectedUnitTargets)
            let units = entries.filter { entry in
                guard entry["IsUITestBundle"] as? Bool != true else { return false }
                let name = (entry["BlueprintName"] as? String) ?? (entry["ProductModuleName"] as? String) ?? ""
                return selected.contains(name)
            }
            facts.appHosted = units.contains { $0["IsAppHostedTestBundle"] as? Bool == true || ($0["TestHostPath"] as? String)?.hasSuffix(".app") == true }
            facts.randomOrder = units.contains { ($0["TestExecutionOrdering"] as? String)?.lowercased() == "random" }
        }
    }

    /// What is wrong with the tests that `--only-testing` and `--skip-testing` name, read against the test targets of
    /// the build (`<target>` or `<target>/<class>[/<method>]`, as with run): a target that the scheme does not have, a
    /// UI test target to run (not supported), or no unit-test target left to run. Nil when they are fine.
    static func testSelectionProblem(_ facts: Facts) -> String? {
        let known = facts.unitTargets + facts.uiTargets
        func target(_ test: String) -> String { String(test.split(separator: "/", maxSplits: 1).first ?? "") }
        for (option, tests) in [("--only-testing", facts.onlyTesting), ("--skip-testing", facts.skipTesting)] {
            if let unknown = tests.first(where: { !known.contains(target($0)) }) {
                return "\(option) \(unknown): the scheme \(facts.scheme) has no test target \(target(unknown)). The first part names the test target: \(known.joined(separator: ", "))"
            }
        }
        if let ui = facts.onlyTesting.first(where: { facts.uiTargets.contains(target($0)) }) {
            return "--only-testing \(ui): \(target(ui)) is a UI test target, and UI tests are not supported. Name a unit-test target: \(facts.unitTargets.joined(separator: ", "))"
        }
        if facts.selectedUnitTargets.isEmpty {
            return "--skip-testing leaves no unit-test target to run (\(facts.unitTargets.joined(separator: ", ")))"
        }
        return nil
    }

    /// A copy of the project as a run makes it (what git tracks and the untracked files that git does not ignore, from
    /// the top of the repository), with the `--prepare` command run in it as a run runs it: in `root` inside the copy,
    /// with the original directory in `XCMUTATE_ORIGINAL_ROOT`. The copy is `<directory>/discovery`, its log
    /// `<directory>/discovery-prepare.log`; when the command fails, the copy is removed and the log stays. Without a
    /// command, only the copy is made.
    /// - Parameter workDirectory: the whole work directory of `init` (`directory` is a part of it), left out of the copy.
    static func preparedCopy(_ options: Options, command: String?, directory: URL, workDirectory: URL? = nil) throws -> RunLayout {
        let top = (try? Subprocess.capture(["/usr/bin/git", "-C", options.root.path, "rev-parse", "--show-toplevel"], timeout: 60, interruptedBy: options.stop))
            .flatMap { $0.status == 0 ? $0.output.trimmingCharacters(in: .whitespacesAndNewlines) : nil }
        let layout = RunLayout(root: options.root, copyRoot: top.flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) },
                               workDirectory: directory.appendingPathComponent("discovery"))
        do {
            _ = try WorkCopy.create(from: layout.copyRoot, to: layout.sourceDirectory, excluding: [workDirectory ?? directory], interruptedBy: options.stop)
        } catch {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent("discovery"))
            throw Failure(phase: "prepare", "the copy of the project for the discovery build could not be made: \(error)")
        }
        guard let command else { return layout }
        let log = directory.appendingPathComponent("discovery-prepare.log")
        let outcome = try Subprocess.run(["/bin/sh", "-c", command], cwd: layout.rootInCopy.path,
                                         environment: [RunSession.originalRootEnvironmentVariable: options.root.path], logPath: log.path, timeout: 3600, interruptedBy: options.stop)
        guard outcome.status == 0, !outcome.timedOut else {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent("discovery"))
            let tail = ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n").suffix(8).map { "\n    " + String($0.prefix(400)) }.joined()
            throw Failure(phase: "prepare", "the --prepare command \(outcome.timedOut ? "did not end within an hour" : "failed with status \(outcome.status)") in the copy of the project for the discovery build (the trials and later runs run it the same way: in the copy, with the original directory in \(RunSession.originalRootEnvironmentVariable))\(tail.isEmpty ? "" : ". The last lines of its output:" + tail)\n  log: \(log.path)")
        }
        return layout
    }

    /// The directory of a package given to init: an absolute path as it is, a relative one below `root`.
    static func packageDirectory(_ path: String, root: URL) -> URL {
        path.hasPrefix("/") ? URL(fileURLWithPath: path) : root.appendingPathComponent(path)
    }

    /// A path of a workspace, project or package given to init, for the copy of `layout`: an absolute path inside the
    /// copied repository leads into the copy; a relative one is relative to the root either way.
    static func inCopy(_ path: String, layout: RunLayout) -> String {
        guard path.hasPrefix("/") else { return path }
        // Compared in canonical form, so that a path through a symbolic link or with `..` names the same place
        let given = CanonicalPath.of(URL(fileURLWithPath: path))
        let top = CanonicalPath.of(layout.copyRoot)
        if given == top { return layout.sourceDirectory.path }
        if given.hasPrefix(top + "/") { return layout.sourceDirectory.path + String(given.dropFirst(top.count)) }
        return path
    }

    /// The message for a discovery build that failed: where it ran and with what, the error lines of the log, and what
    /// to do when the cause is a known one. The log stays where the message says.
    static func buildFailure(log: String, logPath: String, facts: Facts, timedOut: Bool = false) -> String {
        let what = "build-for-testing of the \(facts.container.kind) \(facts.container.path), scheme \(facts.scheme), destination \(facts.destination)"
        let errors = RunSession.buildErrorLines(inLog: log)
        let removed = facts.removedBesidePackage.isEmpty ? "" : ", without \(facts.removedBesidePackage.joined(separator: ", ")) beside Package.swift (xcodebuild would build those instead of the package)"
        let place = facts.prepare == nil && removed.isEmpty ? "This build runs in the checkout itself, before any trial"
            : "This build runs in a copy of the project\(facts.prepare == nil ? "" : " after the --prepare command")\(removed), as the trials do, before any trial"
        var text = "\(what) failed\(timedOut ? " (it did not end within an hour)" : ""). \(place)"
        if errors.isEmpty {
            let tail = log.split(separator: "\n").suffix(8).map { "\n    " + String($0.prefix(400)) }.joined()
            text += "; the log names no error (a script phase, linking or signing may have failed)\(tail.isEmpty ? "" : ". Its last lines:" + tail)"
        } else {
            text += ":" + RunSession.shownErrorLines(errors, macros: RunSession.untrustedMacroLines(inLog: log)).map { "\n    " + String($0.prefix(400)) }.joined()
        }
        let cause = RunSession.knownBuildCause(errors: errors, destination: facts.destination, forInit: true)
        if !RunSession.untrustedMacroLines(inLog: log).isEmpty, let cause {
            // Before a file that was not found: a macro that could not be used makes the compiler say that its plugin was not found
            text += "\n  " + cause
        } else if let missing = RunSession.missingFileLine(inLog: log) {
            text += "\n  A file was not found: \(missing)"
            if facts.prepare == nil, !facts.removedBesidePackage.isEmpty {
                text += "\n  The file is missing in the copy, which leaves out what git ignores. If the checkout has it, give init --prepare '<command>' that creates it in the copy (for example one that copies it from \"$\(RunSession.originalRootEnvironmentVariable)\" or runs the generator); give later runs the same --prepare"
            } else if facts.prepare != nil {
                text += "\n  The file is missing in the copy after the --prepare command. Make the command create it: it runs in the copy, which leaves out what git ignores, with the original directory in \(RunSession.originalRootEnvironmentVariable) (for example to copy a file from there, or to run the generator)"
            } else {
                text += "\n  The file is missing in the checkout too. Create it as the project's own setup does (run its generator, copy its local configuration), then run init again. The trials and later runs build a copy that leaves out what git ignores: if the file is ignored, give init --prepare '<command>' as well, which creates it in the copy, and give later runs the same --prepare"
            }
        } else if let cause {
            text += "\n  " + cause
        }
        if log.contains(noTestActionLine) {
            text += "\n  The scheme \(facts.scheme) has no test action\(otherSchemesHint(facts)). Name a scheme whose test action has unit tests with --scheme"
        }
        return text + "\n  log: \(logPath)"
    }

    /// A path given to init (relative to the current directory when init was started, which `options.root` is not
    /// always).
    static func resolved(_ path: String, _ options: Options) -> URL {
        URL(fileURLWithPath: RunProfile.expandingHome(path), relativeTo: URL(fileURLWithPath: options.cwd.path, isDirectory: true)).standardizedFileURL
    }

    /// A path for the config file, which a run resolves from the directory of the file: a relative path given to init
    /// (relative to where init was started) is written relative to that directory, with `../` where it is outside, so
    /// that the file works in another checkout; an absolute path or one from the home directory is written as given.
    static func forFile(_ path: String, _ options: Options) -> String {
        if path == "~" || path.hasPrefix("~/") || path.hasPrefix("/") { return path }
        return relativePath(from: CanonicalPath.of(options.configFile.deletingLastPathComponent()), to: CanonicalPath.of(resolved(path, options)))
    }

    /// `target` relative to the directory `base` (both absolute): `.`, `a/b`, `../w`.
    static func relativePath(from base: String, to target: String) -> String {
        let from = base.split(separator: "/").map(String.init)
        let to = target.split(separator: "/").map(String.init)
        var common = 0
        while common < from.count, common < to.count, from[common] == to[common] { common += 1 }
        let parts = Array(repeating: "..", count: from.count - common) + to[common...]
        return parts.isEmpty ? "." : parts.joined(separator: "/")
    }

    /// What the trials mutate before `--max-mutants` takes the sample from it.
    struct Sample: Equatable {
        /// The files given to each trial, relative to the root; empty: the files a run takes by itself.
        var files: [String]
        /// Where the sample comes from, for init's output.
        var scope: String
        /// Whether each trial is started without `--root`, so that it takes the files of the package as
        /// `run --package` from the root does (the root is the one a run takes by itself).
        var narrowedToPackage = false
    }

    /// The Swift files that the trials mutate, relative to the root: the files given, or the files below the
    /// directory given (`--path`, or the current directory when it is below the root) that a run would mutate
    /// (tests, generated code and the `exclude` patterns left out). Without them, at the root, with a package below
    /// the root (`package`, relative to the root) and a root that a run takes by itself: its files, which each trial
    /// takes as `run --package` does when it is started at the root without `--root` (#481); they are counted here and
    /// not given on the command line. Else empty: the whole repository, as a run with `--root` takes it.
    static func sampleFiles(_ options: Options, exclude: [String], package: String? = nil) throws -> Sample {
        let root = CanonicalPath.of(options.root)
        func relative(_ url: URL) -> String? {
            let path = CanonicalPath.of(url)
            if path == root { return "" }
            return path.hasPrefix(root + "/") ? String(path.dropFirst(root.count + 1)) : nil
        }
        // The files below `directory` that a run would mutate: the Swift files that git knows, selected over the whole
        // repository as a run selects them (a test file outside the directory can make it a test directory), then
        // narrowed to the directory as `run --package` narrows them. Standard error goes to a file of its own, so
        // that a warning of git is not read as a path; a listing that git did not give stops init instead of reading
        // as no file
        // As long as a run waits for its own listing, within reason: a large checkout with many untracked files
        let listingSeconds: TimeInterval = 1800
        func eligible(below directory: String) throws -> [String] {
            let errors = FileManager.default.temporaryDirectory.appendingPathComponent("\(ToolInfo.name)-init-ls-\(UUID().uuidString).log")
            let output = errors.deletingPathExtension().appendingPathExtension("out")
            defer { for file in [errors, output] { try? FileManager.default.removeItem(at: file) } }
            // The listing is read as bytes and decoded leniently, as a run reads it: a path that is not UTF-8 must not
            // turn the whole listing into nothing
            let listed = capture(["/bin/sh", "-c", "out=$1; shift; exec git \"$@\" >\"$out\" 2>\"$0\"", errors.path, output.path,
                                  "-C", root, "ls-files", "-z", "-co", "--exclude-standard", "--", "*.swift"],
                                 timeout: listingSeconds, interruptedBy: options.stop)
            if options.stop?.isStopped == true { throw Failure(phase: "discovery", "interrupted while listing the files below \(directory)") }
            guard listed.status == 0, !listed.timedOut, listed.launchError == nil else {
                let why = listed.launchError ?? (listed.timedOut ? "it did not answer within \(Int(listingSeconds)) s" : "it ended with status \(listed.status)")
                let said = ((try? String(contentsOf: errors, encoding: .utf8)) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                throw Failure(phase: "discovery", "git ls-files could not list the files below \(directory) (\(why)), so the sample of the trials is unknown." + (said.isEmpty ? "" : " git said: \(said)"))
            }
            // Each name is checked as bytes: one that is not UTF-8 is kept, decoded leniently, to be counted (a valid
            // name may hold U+FFFD itself); the same path listed once per stage of a merge conflict is taken once
            var paths: [String] = []
            var seen = Set<String>()
            var notUTF8Names = Set<String>()
            for chunk in ((try? Data(contentsOf: output)) ?? Data()).split(separator: 0) {
                let strict = String(data: Data(chunk), encoding: .utf8)
                let path = strict ?? String(decoding: chunk, as: UTF8.self)
                if strict == nil { notUTF8Names.insert(path) }
                if seen.insert(path).inserted { paths.append(path) }
            }
            // As a run selects them: not a file that git does not track inside a work directory of the tool (#651)
            paths = try GitPathList.withoutUntrackedInWorkDirectories(paths, root: URL(fileURLWithPath: root)) {
                let tracked = try Subprocess.captureSeparately(["git", "-C", root, "ls-files", "-z", "-c", "--", "*.swift"], timeout: listingSeconds, interruptedBy: options.stop)
                guard tracked.status == 0 else {
                    throw Failure(phase: "discovery", "git ls-files could not list the tracked files below \(directory) (status \(tracked.status)), so the sample of the trials is unknown. git said: \(tracked.errors)")
                }
                return Set(GitPathList.parse(String(decoding: tracked.output, as: UTF8.self)))
            }
            let included = FileSelector.select(paths: paths, patterns: exclude) { try? String(contentsOf: options.root.appendingPathComponent($0), encoding: .utf8) }
                .narrowed(to: directory).included
            // A name that is not UTF-8 decodes to a path that is not on disk, and a file that git knows may be gone
            // from the disk (deleted without git rm, a broken link): such files are left out and counted, never given
            // to a trial or counted as files to mutate
            notUTF8 = included.filter { notUTF8Names.contains($0) }
            missing = included.filter { !notUTF8Names.contains($0) && !FileManager.default.fileExists(atPath: options.root.appendingPathComponent($0).path) }
            return included.filter { !notUTF8.contains($0) && !missing.contains($0) }
        }
        var notUTF8: [String] = []
        var missing: [String] = []
        func plural(_ count: Int) -> String { "\(count) Swift file\(count == 1 ? "" : "s")" }
        func leftOutNote() -> String {
            (notUTF8.isEmpty ? "" : "; \(plural(notUTF8.count)) whose name is not UTF-8 left out (init cannot name them to a run)")
                + (missing.isEmpty ? "" : "; \(plural(missing.count)) that git lists but that \(missing.count == 1 ? "is" : "are") not on disk left out (\(missing.prefix(3).joined(separator: ", "))\(missing.count > 3 ? ", ..." : ""))")
        }
        func outsideNote(_ package: String) -> String {
            "outside the package \(package), which the trials build and test: they are mutated only if they are built with it, and reached only if its tests use them"
        }
        let packageDirectory = package.flatMap { relative(Self.packageDirectory($0, root: options.root)) }.flatMap { $0.isEmpty ? nil : $0 }
        if !options.files.isEmpty {
            let files = try options.files.map { file -> String in
                guard let path = relative(resolved(file, options)), !path.isEmpty else { throw Failure(phase: "discovery", "\(file) is not inside the repository \(root)") }
                return path
            }
            let outside = packageDirectory.map { directory in files.filter { !$0.hasPrefix(directory + "/") } } ?? []
            return Sample(files: files, scope: "the files given (\(files.count))" + (outside.isEmpty ? "" : "; \(outside.count) of them " + outsideNote(packageDirectory!)))
        }
        let directory: String
        if let path = options.path {
            guard let found = relative(resolved(path, options)) else { throw Failure(phase: "discovery", "--path \(path) is not inside the repository \(root)") }
            directory = found
        } else if let found = relative(options.cwd), !found.isEmpty {
            directory = found
        } else if let packageDirectory, rootIsImplied(options.root, from: options.cwd, stop: options.stop) {
            // Only when a run started where init was started takes this root by itself: the commands that init
            // suggests then have no --root and take the package's files, as the trials do
            let files = try eligible(below: packageDirectory)
            // The trials take the package's files themselves, so init cannot leave such a file out of them: a run
            // with --package would stop on it as well
            guard notUTF8.isEmpty else {
                throw Failure(phase: "discovery", "the package \(packageDirectory) has \(plural(notUTF8.count)) whose name is not UTF-8, which a run with --package takes and cannot read. Rename \(notUTF8.count == 1 ? "it" : "them"), add \(notUTF8.count == 1 ? "it" : "them") to exclude, or give files or --path <directory>")
            }
            guard missing.isEmpty else {
                throw Failure(phase: "discovery", "the package \(packageDirectory) has \(plural(missing.count)) that git lists but that \(missing.count == 1 ? "is" : "are") not on disk (\(missing.prefix(3).joined(separator: ", "))\(missing.count > 3 ? ", ..." : "")), which a run with --package takes and cannot read. Restore them, or remove them with git rm, or give files or --path <directory>")
            }
            guard !files.isEmpty else {
                throw Failure(phase: "discovery", "the package \(packageDirectory) has no Swift file that a run would mutate (tests, generated code and the exclude patterns are left out), so there is nothing to sample; the trials do not take the other packages of the repository instead. Give files or --path <directory>")
            }
            return Sample(files: [], scope: "the \(plural(files.count)) of the package \(packageDirectory), as a run with --package from the root takes them", narrowedToPackage: true)
        } else {
            return Sample(files: [], scope: "the whole repository (give Swift files or --path <directory> to take it from the code you work on)")
        }
        guard !directory.isEmpty else { return Sample(files: [], scope: "the whole repository") }
        let files = try eligible(below: directory)
        guard !files.isEmpty else {
            throw Failure(phase: "discovery", "\(directory) has no Swift file that a run would mutate (tests, generated code and the exclude patterns are left out); give files or another --path")
        }
        let outside = packageDirectory.map { package in files.filter { !$0.hasPrefix(package + "/") }.count } ?? 0
        return Sample(files: files, scope: "the \(plural(files.count)) below \(directory)" + (outside == 0 ? "" : "; \(outside) of them " + outsideNote(packageDirectory!)) + leftOutNote())
    }

    /// The arguments of a trial that choose what it mutates: the root, unless the sample is narrowed to the package
    /// (then the trial, started at the root, takes the root that a run takes by itself, and the package's files),
    /// the container, and the files of the sample.
    static func trialSelection(_ options: Options, facts: Facts, sample: Sample) -> [String] {
        (sample.narrowedToPackage ? [] : ["--root", options.root.path]) + ["--\(facts.container.kind)", facts.container.path]
    }

    /// One trial run of the tool on the sample.
    static func trial(_ options: Options, facts: Facts, sample: Sample, extra: [String], work: URL, label: String) -> Trial {
        let report = work.appendingPathComponent("\(label).json")
        var arguments = [options.executable, "run"] + trialSelection(options, facts: facts, sample: sample)
        arguments += facts.runner == .swiftpm ? ["--runner", TestRunner.swiftpm.rawValue] : ["--scheme", facts.scheme, "--destination", facts.destination]
        arguments += ["--max-mutants", String(options.sample),
                         "--no-caffeinate", "--work-dir", work.appendingPathComponent("work-\(label)").path, "--config", work.appendingPathComponent("config.json").path,
                         "--reporter", "json", "--json-output", report.path]
        for test in facts.testsToRun { arguments += ["--only-testing", test] }
        for test in facts.skipTesting { arguments += ["--skip-testing", test] }
        if facts.configurations.count > 1 { arguments += ["--only-test-configuration", facts.configurations[0]] }
        for argument in options.buildArguments { arguments.append("--build-arg=\(argument)") }
        if let cache = options.packageCache { arguments += ["--package-cache", resolved(cache, options).path] }
        if let prepare = options.prepare { arguments += ["--prepare", prepare] }
        arguments += extra
        arguments += sample.files
        let log = work.appendingPathComponent("\(label).log")
        let started = Date()
        let outcome = (try? Subprocess.run(arguments, cwd: options.root.path, logPath: log.path, timeout: 6 * 3600, interruptedBy: options.stop))
        var trial = Trial(exitCode: outcome?.status ?? -1)
        trial.wallSeconds = Date().timeIntervalSince(started)
        let trialWork = work.appendingPathComponent("work-\(label)")
        defer {
            // The trial's work directory holds a build and a copy of the project: not kept once its report is read
            try? FileManager.default.removeItem(at: trialWork)
        }
        guard let data = try? Data(contentsOf: report), let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            // No report: the run stopped. Its logs (the build's, the baseline's) are kept beside init's own, and the
            // paths in its message name them there
            let kept = work.appendingPathComponent("\(label)-logs")
            let moved = (try? FileManager.default.moveItem(at: trialWork.appendingPathComponent("logs"), to: kept)) != nil
            let output = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
            trial.stopped = stoppedMessage(inOutput: output).map { message in
                guard moved else { return message }
                return [trialWork.path, CanonicalPath.of(trialWork)].reduce(message) { $0.replacingOccurrences(of: $1 + "/logs", with: kept.path) }
            }
            return trial
        }
        return read(report: object, into: trial)
    }

    /// What a run said when it stopped (`xcmutate: stopped: [stage] …` and the indented lines after it), from its output.
    /// A long message is shortened by `shortenedStoppedLines(_:)`.
    static func stoppedMessage(inOutput output: String) -> String? {
        let lines = output.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let prefix = "\(ToolInfo.name): stopped: "
        guard let start = lines.lastIndex(where: { $0.hasPrefix(prefix) }) else { return nil }
        // The message ends where the next line of the tool begins (the size of its work directory, which init removes)
        let rest = Array(lines[(start + 1)...].prefix { !$0.hasPrefix("\(ToolInfo.name): ") })
        let message = [String(lines[start].dropFirst(prefix.count))] + shortenedStoppedLines(rest)
        return message.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The lines after the first of a run's stopped message: all of them up to `limit` lines apart from the paths of
    /// logs. A longer message (a failure whose assertion prints an expanded macro or a whole value) is cut to about
    /// `limit` lines: the first line and the line that begins each failure or note, then the lines of the failures, one
    /// of each in turn, each failure's in this order: the three after its start, those that a diff marks as differing
    /// (`+` / `−`), the line before and after each run of them, the others. Each gap is marked with the number of lines left out. The `log:` and `output:` lines are always kept,
    /// so that the paths in them can be rewritten to the logs that init keeps.
    static func shortenedStoppedLines(_ lines: [String], limit: Int = 40) -> [String] {
        // The run's own `  log: <path>` (`RunError`); a line of a failure's message such as `      log: [...]` starts after
        // six spaces or more and is not one
        func isPath(_ line: String) -> Bool {
            ["  ", "    "].contains { indent in ["log: ", "output: "].contains { line.hasPrefix(indent + $0) } }
        }
        let body = lines.indices.filter { !isPath(lines[$0]) }
        guard body.count > limit else { return lines }
        // After the first line, the run's own lines start after exactly four spaces: a failure (`    <test>: <message>`), a
        // compiler's error (`    /path/File.swift: error: …`), a note about an option (`    --only-testing …`). The further
        // lines of a failure's message start after six or more (`RunSession.failureLines`)
        func isStart(_ index: Int) -> Bool {
            if index == body.first { return true }
            let line = lines[index]
            guard line.hasPrefix("    "), let first = line.dropFirst(4).first else { return false }
            return first != " " && first != "\t"
        }
        let starts = body.filter(isStart)
        let startSet = Set(starts)
        // The lines of each failure after its start, up to the next start
        var own: [Int: [Int]] = [:]
        var owner: [Int: Int] = [:]
        var current = body.first ?? 0
        for index in body {
            if startSet.contains(index) { current = index } else { own[current, default: []].append(index); owner[index] = current }
        }
        // A line that a diff marks: `+` or `−` (U+2212) first, as swift-custom-dump, swift-macro-testing and
        // swift-snapshot-testing print them (the last without a space before text that has no indentation), or a hunk's
        // `@@ `. An ASCII `-` alone or before a space only in a failure that has lines marked `+`: without them it is
        // more often an item of a list or of `dump()`
        func trimmed(_ index: Int) -> Substring { lines[index].drop { $0 == " " || $0 == "\t" } }
        let marked = Set(body.filter { trimmed($0).hasPrefix("+") }.compactMap { owner[$0] })
        func isDiff(_ index: Int) -> Bool {
            let text = trimmed(index)
            return text.hasPrefix("+") || text.hasPrefix("−") || text.hasPrefix("@@ ")
                || (owner[index].map(marked.contains) == true && (text == "-" || text.hasPrefix("- ")))
        }
        let diffs = Set(body.filter(isDiff))
        // The rest of the room is shared among the failures, one line of each in turn. Of a failure: the three lines after
        // its start (the beginning of its message), the lines marked as differing, the line before and after each run of
        // them, then its other lines in order
        var queues: [ArraySlice<Int>] = starts.map { start in
            let mine = own[start] ?? []
            let opening = Array(mine.prefix(3))
            let first = Set(opening)
            let differing = mine.filter { diffs.contains($0) && !first.contains($0) }
            let around = mine.filter { !diffs.contains($0) && !first.contains($0) && (diffs.contains($0 - 1) || diffs.contains($0 + 1)) }
            let taken = first.union(differing).union(around)
            return ArraySlice(opening + differing + around + mine.filter { !taken.contains($0) })
        }
        var kept = Set(starts.prefix(limit))
        while kept.count < limit, queues.contains(where: { !$0.isEmpty }) {
            for index in queues.indices where !queues[index].isEmpty && kept.count < limit {
                kept.insert(queues[index].removeFirst())
            }
        }
        func count(_ number: Int) -> String { "\(number) line\(number == 1 ? "" : "s")" }
        var result: [String] = []
        var gap: [String] = []
        var leftOut = 0
        func closeGap() {
            // A single line takes no more room than the mark that would replace it
            if gap.count == 1 { result += gap } else if !gap.isEmpty { result.append("    … \(count(gap.count)) left out"); leftOut += gap.count }
            gap = []
        }
        for index in lines.indices {
            if isPath(lines[index]) || kept.contains(index) {
                closeGap()
                result.append(lines[index])
            } else {
                gap.append(lines[index])
            }
        }
        closeGap()
        guard leftOut > 0 else { return result }
        // Before the paths of the logs at the end, where they are read last
        let note = "    (\(count(leftOut)) of the message left out: the output of the trial has all of them)"
        let tail = result.reversed().prefix { isPath($0) || $0.trimmingCharacters(in: .whitespaces).isEmpty }.count
        result.insert(note, at: result.count - tail)
        return result
    }

    /// The stage that a run's message names (`build` for `[build] …`).
    static func stage(ofStopped message: String) -> String? {
        guard message.hasPrefix("["), let end = message.firstIndex(of: "]") else { return nil }
        return String(message[message.index(after: message.startIndex)..<end])
    }

    /// The message for a trial that did not complete: the phase, what the trial ran on, what the run said (or the end
    /// of its output), and the next step where the cause is known. `simulator`: the simulator that the trial's own one
    /// was made like.
    static func trialFailure(_ trial: Trial, name: String, facts: Facts, trialDestination: String, simulator: String?, output: String, outputPath: String) -> Failure {
        let stage = trial.stopped.flatMap(stage(ofStopped:)) ?? (trial.exitCode == ExitCodes.baselineFailed ? "baseline" : nil)
        let on = simulator.map { "a new simulator like \($0) (\(trialDestination)), made by init" } ?? "destination \(trialDestination)"
        let swiftpm = facts.runner == .swiftpm
        var text = swiftpm ? "the trial run (package \(facts.container.path), --runner swiftpm) stopped with exit code \(trial.exitCode)"
            : "the trial run (scheme \(facts.scheme), \(on)) stopped with exit code \(trial.exitCode)"
        if let stopped = trial.stopped {
            text += ". The run said:\n    " + stopped.replacingOccurrences(of: "\n", with: "\n    ")
        } else {
            let tail = output.split(separator: "\n").suffix(8).map { "\n    " + String($0.prefix(400)) }.joined()
            text += tail.isEmpty ? "" : ". The last lines of its output:" + tail
        }
        switch stage {
        case "build" where swiftpm && trial.stopped?.contains("A file was not found") == true:
            text += "\n  With SwiftPM, init builds nothing in the checkout: this was the first build of the package. If the file is in the checkout, git ignores it or it is outside the repository, and the copy does not have it: run init again with --prepare '<command that creates it>' (for example one that copies it from \"$\(RunSession.originalRootEnvironmentVariable)\" or runs the generator). If it is missing in the checkout too, create it as the project's own setup does"
        case "build" where swiftpm:
            text += "\n  With SwiftPM, init builds nothing in the checkout: this was the first build of the package, in a copy that holds what git tracks and the untracked files that git does not ignore, with the mutants embedded. The log above has the errors; `swift build --build-tests` in the package directory shows whether the package builds without them"
        case "build" where trial.stopped?.contains("A file was not found") == true:
            text += facts.prepare != nil || !facts.removedBesidePackage.isEmpty ? "\n  The discovery build passed in a copy\(facts.prepare != nil ? " after the --prepare command" : "") too; the trial's copy did not find the file. The log above names it" : "\n  The discovery build passed in the checkout, so the file is there but not in the copy: git ignores it, or it is outside the repository. Run init again with --prepare '<command that creates it>' (for example one that copies it from \"$\(RunSession.originalRootEnvironmentVariable)\" or runs the generator). init runs it in the copy before each trial's build; give later runs the same --prepare"
        case "build":
            text += "\n  The discovery build passed \(facts.prepare != nil ? "in a copy after the --prepare command" : facts.removedBesidePackage.isEmpty ? "in the checkout" : "in a copy without \(facts.removedBesidePackage.joined(separator: ", "))"). The trial builds a copy that holds what git tracks and the untracked files that git does not ignore, with the mutants embedded; the log above has the errors"
        case "baseline" where trial.stopped?.contains("no tests ran") == true:
            // Not failing tests. A run of no test cannot tell a value that names no test from a test plan that leaves every
            // test out, so the causes are listed and none is said to be the one
            let given = facts.onlyTesting.map { "--only-testing \($0)" } + facts.skipTesting.map { "--skip-testing \($0)" }
            let causes = (given.isEmpty ? [] : ["The values given to init (\(given.joined(separator: ", "))) may select no test (the run names above those it could tell)"])
                + (swiftpm ? [] : ["the test plan or the scheme may leave every test out"]) + ["the targets hold no test"]
            let listed = causes.joined(separator: ", or ")
            // How to see which tests there are: SwiftPM lists them; under xcodebuild the targets are those of the .xctestrun file
            let listing = swiftpm ? "`swift test list` shows the tests that SwiftPM finds" : "`xcodebuild test -enumerate-tests`, with the scheme \(facts.scheme) and a destination, lists the tests that it would run"
            text += "\n  The trial ran no test\(facts.unitTargets.isEmpty ? "" : " of the unit-test targets (\(facts.unitTargets.joined(separator: ", ")))"). \(listed.prefix(1).uppercased() + listed.dropFirst()). \(listing.prefix(1).uppercased() + listing.dropFirst()). Run init again when tests are left that run"
        case "baseline":
            text += "\n  The tests must pass without mutants before mutants can be judged. Fix the failing tests, or leave them out with --skip-testing <target>/<class> (repeatable; init writes it into `run`), and run init again"
            // `swift test` gives the tests its whole environment; only xcodebuild filters it
            if !swiftpm {
                text += ". A test that passes under `swift test` but fails here may read an environment variable such as CI: xcodebuild passes the variables of its environment to the tests only when they are prefixed with TEST_RUNNER_, and then without the prefix (TEST_RUNNER_CI=1 gives them CI=1)"
            }
            if let simulator {
                text += ". A test that passes on \(simulator) but fails here may depend on the state of that simulator (a login, stored data, a permission that simctl cannot give): the trials run on a new one"
            }
        case "prepare":
            text += "\n  The --prepare command runs in the copy of the project, with the original directory in \(RunSession.originalRootEnvironmentVariable); its log is named above"
        default:
            break
        }
        return Failure(phase: "\(name)\(stage.map { ": \($0)" } ?? "")", text + "\n  output of the trial: \(outputPath)")
    }

    /// The measured times so far, one line each: what was measured on this Mac, apart from the estimate.
    /// - Parameter prepared: whether the copy of the discovery build ran the --prepare command (without it, the copy
    ///   leaves out a workspace or project beside the package).
    static func timingLines(discovery: Double?, prepare: Double? = nil, build: Double?, buildInCopy: Bool = false, prepared: Bool = true, trials: [(name: String, trial: Trial)], packageOnly: Bool = false) -> [String] {
        func seconds(_ value: Double) -> String { value < 10 ? String(format: "%.1f s", value) : String(format: "%.0f s", value) }
        var lines: [String] = []
        if let prepare { lines.append("copy\(prepared ? " and --prepare command" : "") \(packageOnly ? "to find the package" : "for the discovery build"): \(seconds(prepare))") }
        if let discovery { lines.append("\(packageOnly ? "finding the package" : "finding the project, the scheme and the destination"): \(seconds(discovery))") }
        if let build { lines.append("discovery build (build-for-testing \(buildInCopy ? prepared ? "in a copy, with --prepare" : "in a copy" : "in the checkout")): \(seconds(build))") }
        for (name, trial) in trials {
            guard let wall = trial.wallSeconds else { continue }
            var parts: [String] = []
            if let copy = trial.copySeconds { parts.append("copy \(seconds(copy))") }
            if let build = trial.buildSeconds, trial.buildCount > 0 { parts.append("build in the copy \(seconds(build))\(trial.buildCount > 1 ? " (\(trial.buildCount) builds)" : "")") }
            if trial.testCount > 0 { parts.append("baseline \(seconds(trial.baselineSeconds))") }
            if let phase = trial.phaseSeconds { parts.append("mutants \(seconds(phase)) (\(trial.executed) of \(trial.mutants) run)") }
            if trial.finalBaselineSeconds > 0 { parts.append("final baseline \(seconds(trial.finalBaselineSeconds))") }
            lines.append("\(name): \(seconds(wall))\(parts.isEmpty ? (trial.stopped != nil || trial.exitCode != 0 ? ", until it stopped" : "") : ": " + parts.joined(separator: ", "))")
        }
        return lines
    }

    /// How a finding of the run begins for each value of --only-testing and --skip-testing that was given to init (not
    /// the unit-test targets that init passes itself): `--only-testing <value> `.
    static func givenFilterValues(_ facts: Facts) -> [String] {
        facts.onlyTesting.map { "--only-testing \($0) " } + facts.skipTesting.map { "--skip-testing \($0) " }
    }

    /// The values of --only-testing and --skip-testing that matched no test in the baseline of trial 1. Those given to
    /// init, which it writes into `run` as they are, come with the advice to correct them; a unit-test target that init
    /// chose itself (`--only-testing` when the scheme has UI test targets) and that ran no test is only named.
    /// Empty when every value matched.
    static func testFilterLines(_ trial: Trial, facts: Facts) -> [String] {
        let given = givenFilterValues(facts)
        let (mine, chosen) = (trial.testFilterFindings.filter { m in given.contains { m.hasPrefix($0) } },
                              trial.testFilterFindings.filter { m in !given.contains { m.hasPrefix($0) } })
        var lines = mine.map { "  warning: " + $0 }
        if !mine.isEmpty {
            lines.append("  init writes these values into `run` as they are: correct them and run init again, or change them in the file afterwards")
        }
        lines += chosen.map { "  warning: \($0) (a test target that init chose; it is written into `run` with the others)" }
        return lines
    }

    /// The results that are no verdict: the mutant could not be judged (or was left out by the user).
    static let unjudged: Set<String> = ["RunnerError", "NotActivated", "Ignored", "CompileError"]

    /// The trial's numbers from its JSON report.
    static func read(report object: [String: Any], into trial: Trial) -> Trial {
        var trial = trial
        let results = object["results"] as? [[String: Any]] ?? []
        trial.mutants = results.count
        for result in results {
            guard let mutant = result["mutant"] as? [String: Any], let key = mutant["key"] as? String, let status = result["status"] as? String else {
                trial.unreadableResults += 1
                continue
            }
            if trial.results[key] != nil {
                if !trial.duplicateKeys.contains(key) { trial.duplicateKeys.append(key) }
                continue
            }
            trial.results[key] = status
            if !unjudged.contains(status) { trial.statuses[key] = status }
        }
        // A key listed twice has no one result: neither of them is a verdict to compare
        for key in trial.duplicateKeys { trial.statuses[key] = nil }
        if let baseline = object["baseline"] as? [String: Any] {
            trial.testCount = baseline["testCount"] as? Int ?? 0
            trial.baselineSeconds = baseline["durationSeconds"] as? Double ?? 0
        }
        if let durations = object["durations"] as? [String: Any] {
            let phase = durations["mutantPhaseSeconds"] as? Double
            let count = durations["executedMutants"] as? Int ?? 0
            let startup = (durations["breakdown"] as? [String: Any])?["startupRunSeconds"] as? Double ?? 0
            trial.phaseSeconds = phase
            trial.executed = count
            trial.startupSeconds = startup
            trial.finalBaselineSeconds = durations["finalBaselineSeconds"] as? Double ?? 0
            trial.copySeconds = durations["copySeconds"] as? Double
            trial.buildSeconds = durations["buildSeconds"] as? Double
            trial.buildCount = durations["buildCount"] as? Int ?? 0
            if let phase, count > 0 { trial.secondsPerMutant = max(phase - startup, 0) / Double(count) }
            trial.sharedProcesses = (durations["sharedProcess"] as? [String: Any])?["processes"] as? Int ?? 0
            if let confirmation = durations["confirmation"] as? [String: Any] {
                trial.restoredStates = confirmation["restoredStates"] as? Int
                trial.restoreFallbacks = confirmation["restoreFallbacks"] as? Int
            }
        }
        for warning in object["warnings"] as? [[String: Any]] ?? [] {
            if let kind = warning["kind"] as? String { trial.warnings[kind] = warning["message"] as? String ?? "" }
            if warning["kind"] as? String == "testFilterUnmatched", let message = warning["message"] as? String { trial.testFilterFindings.append(message) }
        }
        return trial
    }

    // MARK: The command

    /// The prefix of init's own work directories (`<prefix><pid>`), in `temporaryBase` or the `--work-dir`.
    static let workPrefix = "\(ToolInfo.name)-init-"

    /// Where init works without `--work-dir`: a directory of its own in the temporary directory, which is all that
    /// `removeOrphanWork` lists. The temporary directory itself is shared by every tool of the user; listing it took
    /// 18 s with 450,000 entries.
    static var temporaryBase: URL { FileManager.default.temporaryDirectory.appendingPathComponent("\(ToolInfo.name)-init") }

    /// Removes the work directories of init processes that no longer exist (an init that was killed).
    static func removeOrphanWork(in base: URL) {
        for name in (try? FileManager.default.contentsOfDirectory(atPath: base.path)) ?? [] where name.hasPrefix(workPrefix) {
            guard let pid = Int32(name.dropFirst(workPrefix.count)), pid != getpid(), !(kill(pid, 0) == 0 || errno == EPERM) else { continue }
            let directory = base.appendingPathComponent(name)
            PackageLockFiles.remove(derivedData: directory.appendingPathComponent("DerivedData"))
            try? FileManager.default.removeItem(at: directory)
        }
    }

    /// Empties init's work directory: all of it after a success; after a failure, all but the logs that the messages
    /// name (the outputs `*.log` and the logs of trials that stopped, `*-logs`; the build and the copies of the project
    /// took 16 GB on a large app).
    static func cleanUp(_ work: URL, keepLogs: Bool) {
        PackageLockFiles.remove(derivedData: work.appendingPathComponent("DerivedData"))
        guard keepLogs else {
            try? FileManager.default.removeItem(at: work)
            return
        }
        for name in (try? FileManager.default.contentsOfDirectory(atPath: work.path)) ?? [] where !name.hasSuffix(".log") && !name.hasSuffix("-logs") {
            try? FileManager.default.removeItem(at: work.appendingPathComponent(name))
        }
        // Nothing to keep (init stopped before anything wrote a log)
        if ((try? FileManager.default.contentsOfDirectory(atPath: work.path)) ?? []).isEmpty { try? FileManager.default.removeItem(at: work) }
    }

    /// Why init would write nothing, said before anything is built or tried, or nil: the config file already has run
    /// options, or the JSON file of an earlier version is there (both need --force). A second setup of a project that
    /// is set up so costs no trials; `--dry-run` still measures and shows what would be written, `--force` replaces.
    /// A file that cannot be read is left to the discovery, which names the error.
    public static func refusalBeforeTrials(_ options: Options) -> [String]? {
        guard !options.force, !options.dryRun else { return nil }
        let documentation = "The keys: \(ConfigFile.runOptionsDocumentation)"
        let target = options.configFile
        // A file that does not parse is not refused here: the discovery reads it and names the error
        guard (try? ConfigFile.object(at: target)) != nil || !FileManager.default.fileExists(atPath: target.path) else { return nil }
        if let old = options.legacyConfig, ConfigFile.format(of: target) == .yaml {
            guard let legacy = try? ConfigFile.object(at: old) else { return nil }
            let moved = legacy.keys.filter { $0 != "run" && $0 != "profiles" && !$0.hasPrefix("_") }.sorted()
            let profiles = (legacy["profiles"] as? [String: Any])?.keys.sorted() ?? []
            let replaced = (legacy["run"] != nil ? ["run"] : []) + (profiles.isEmpty ? [] : ["profiles \(profiles.joined(separator: ", "))"])
            return [
                "\(old.path) is the config file of versions up to 0.14. init would write \(target.lastPathComponent) instead, with its settings (\(moved.joined(separator: ", ").nonEmpty ?? "none")) carried over\(replaced.isEmpty ? "" : "; its run options (\(replaced.joined(separator: "; "))) would be replaced by those of init"), and remove \(old.lastPathComponent), so that there is one config file. It does that only with --force. Nothing was built, tried or written.",
                "To write it: the same init command with --force, which runs the trials once (\(old.lastPathComponent) is removed then; git still has it). init --dry-run runs the same trials and only prints the file, so running it before --force measures twice. To keep the JSON file: the same init command with --config \(GitOwnership.shellQuoted(old.path)). \(documentation)",
            ]
        }
        guard let existing = try? ConfigFile.object(at: target), existing["run"] != nil || existing["profiles"] != nil else { return nil }
        let profiles = (existing["profiles"] as? [String: Any])?.keys.sorted() ?? []
        let held = (existing["run"] != nil ? ["run"] : []) + (profiles.isEmpty ? [] : ["profiles \(profiles.joined(separator: ", "))"])
        let pr = (existing["profiles"] as? [String: Any])?["pr"] as? [String: Any]
        let check = profiles.contains("pr")
            ? (!(pr?["since"] is String)
                ? "To check what the profile pr selects, without building: \(ToolInfo.name) plan --profile pr --since <base of the pull request>\(suggestedArguments(options)) (the profile has no base). "
                : "To check what the profile pr selects, without building: \(ToolInfo.name) plan --profile pr\(suggestedArguments(options)) (add --since <base> when the pull request's base is not the profile's). ")
            : ""
        return [
            "\(target.path) already has run options (\(held.joined(separator: "; "))), so init built, tried and wrote nothing.",
            "\(check)To measure again and replace them: copy the file aside to compare with it, then the same init command with --force (the other keys of the file\(ConfigFile.format(of: target) == .yaml ? " and its comments" : "") are kept). init --dry-run runs the same trials and only prints the file, so running it before --force measures twice. \(documentation)",
        ]
    }

    /// The top of the repository that `git rev-parse --show-toplevel` printed, or nil when it failed or printed nothing.
    static func topLevel(status: Int32, output: String) -> URL? {
        let path = output.trimmingCharacters(in: .whitespacesAndNewlines)
        return status == 0 && !path.isEmpty ? URL(fileURLWithPath: path) : nil
    }

    /// Why `--work-dir` cannot be init's work directory, checked against the tree that its copies are made of: the top
    /// of the repository (`preparedCopy`), as for a run with its default scope.
    static func workDirectoryRefusal(_ options: Options) -> WorkDirectoryGuard.Refusal? {
        guard let workDir = options.workDir else { return nil }
        let top = try? Subprocess.capture(["git", "-C", options.root.path, "rev-parse", "--show-toplevel"], timeout: 60, interruptedBy: options.stop)
        let copyTop = top.flatMap { topLevel(status: $0.status, output: $0.output) }
        return WorkDirectoryGuard.refusal(directory: resolved(workDir, options), root: options.root, copyRoot: copyTop,
                                          ignoredByGit: { WorkDirectoryGuard.gitIgnores($0, in: copyTop ?? options.root, interruptedBy: options.stop) },
                                          trackedInside: { WorkDirectoryGuard.gitTracks(inside: $0, in: copyTop ?? options.root, interruptedBy: options.stop) })
    }

    /// Runs `init`. Returns the exit code: 0 written (or shown with --dry-run), 1 nothing written: the file already has
    /// run options, or the JSON file of an earlier version is there (said before the trials; --force writes), 2 the
    /// project could not be tried.
    public static func perform(_ options: Options, say: (String) -> Void) throws -> Int32 {
        let started = Date()
        let runner = runner(options)
        #if os(macOS)
        let onLinux = false
        #else
        let onLinux = true
        #endif
        if runner == .xcodebuild, onLinux {
            throw Failure(phase: "discovery", "--runner xcodebuild needs Xcode, which Linux does not have; on Linux init sets up a Swift package with SwiftPM (leave out --runner)")
        }
        if runner == .swiftpm, let refusal = swiftPMRefusal(options, onLinux: onLinux) {
            throw Failure(phase: "discovery", refusal)
        }
        if let refusal = refusalBeforeTrials(options) {
            for line in refusal { say(line) }
            return 1
        }
        if let refusal = workDirectoryRefusal(options) {
            throw Failure(phase: "setup", refusal.description)
        }
        // Init's work: in the work directory given, else in a directory of its own in the temporary directory
        let base = options.workDir.map { resolved($0, options) } ?? temporaryBase
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        // The work directory given is the runs' too: marked as the tool's own and locked, as a run does (so that
        // `clean` or a run does not remove it under the trials)
        var workLock: WorkDirectoryLock?
        if options.workDir != nil {
            do {
                workLock = try WorkDirectoryLock.acquire(base, purpose: "init")
            } catch let busy as WorkDirectoryLock.Busy {
                throw Failure(phase: "setup", busy.description)
            }
            WorkDirectoryInfo.write(to: base, root: options.root, interruptedBy: options.stop)
        }
        defer { workLock?.release() }
        removeOrphanWork(in: base)
        let removed = SimulatorWorkers.removeOrphans(interruptedBy: options.stop)
        if !removed.isEmpty { say("removed \(removed.count) simulators left by earlier runs of \(ToolInfo.name): \(removed.joined(separator: ", "))") }
        let work = base.appendingPathComponent("\(workPrefix)\(getpid())")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        var succeeded = false
        var keepTrialLogs = false
        // After a failure only the logs that the messages name are kept; the next init removes them
        defer {
            cleanUp(work, keepLogs: !succeeded || keepTrialLogs)
            // The directory of its own, when nothing else is in it (rmdir: another init may be working there)
            if options.workDir == nil { rmdir(base.path) }
        }
        var created: String?
        defer { if let created { SimulatorWorkers.delete(created) } }
        /// A full disk, said as such: it shows as a command, a build or a trial that fails, or a file not written.
        func diskFull(_ error: Error, logs: [String] = []) -> Failure? {
            guard saysDiskFull("\(error)") || logs.contains(where: { saysDiskFull($0, errorLinesOnly: true) }) else { return nil }
            let used = WorkDirectoryInfo.formatSize(WorkDirectoryInfo.size(of: work, timeout: 60, interruptedBy: options.stop))
            return Failure(phase: "disk", "the disk is full (No space left on device; \(freeSpace(at: work).map { "\($0) free" } ?? "free space unknown") on the volume of \(base.path)). init needs room for a build and two work copies of the project (\(used) when it stopped; removed now). Free some space, or give --work-dir on a volume with more room. What failed: \(error)")
        }

        // With --prepare, what the command creates (a generated project, sources that git ignores) may be missing in
        // the checkout: the project, its schemes and the discovery build are read from a copy of the project after the
        // command, as each trial makes one. The copy is removed after the discovery build.
        var discovery = options
        var buildContainer: (kind: String, path: String)?
        var prepareSeconds: Double?
        let discoveryCopy = work.appendingPathComponent("discovery")
        defer { try? FileManager.default.removeItem(at: discoveryCopy) }
        var layout: RunLayout?
        // --package: xcodebuild would build a workspace or project beside Package.swift instead of the package. The
        // discovery runs in a copy without them, as a run builds (the checkout stays as it is)
        // Only for a package that is the container (--workspace and --project win over it, as in a run) and inside the
        // root, which a run requires and which the copy holds
        let packageOnly = runner == .xcodebuild && options.workspace == nil && options.project == nil
        let besidePackage: [String] = {
            guard packageOnly, let package = options.package else { return [] }
            let directory = CanonicalPath.of(packageDirectory(package, root: options.root))
            let root = CanonicalPath.of(options.root)
            guard directory == root || directory.hasPrefix(root + "/"),
                  FileManager.default.fileExists(atPath: directory + "/Package.swift") else { return [] }
            return PackageContainers.beside(in: URL(fileURLWithPath: directory))
        }()
        if options.prepare != nil || !besidePackage.isEmpty {
            say(options.prepare != nil ? "running the --prepare command in a copy of the project..."
                : "copying the project without \(besidePackage.joined(separator: ", ")) beside Package.swift, so that xcodebuild builds the package...")
            let prepareStarted = Date()
            do {
                layout = try preparedCopy(options, command: options.prepare, directory: work, workDirectory: base)
            } catch {
                let log = (try? String(contentsOf: work.appendingPathComponent("discovery-prepare.log"), encoding: .utf8)) ?? ""
                throw diskFull(error, logs: [log]) ?? error
            }
            prepareSeconds = Date().timeIntervalSince(prepareStarted)
            if let layout {
                discovery.root = layout.rootInCopy
                discovery.workspace = options.workspace.map { inCopy($0, layout: layout) }
                discovery.project = options.project.map { inCopy($0, layout: layout) }
                discovery.package = options.package.map { inCopy($0, layout: layout) }
            }
        }
        var removedBesidePackage: [String] = []
        if packageOnly, let layout, let package = discovery.package {
            do {
                // What the copy is without: what was removed, and what git left out of it (a generated project that git
                // ignores), so that the messages say that the build ran in a copy
                let removed = try PackageContainers.remove(in: packageDirectory(package, root: discovery.root), insideCopy: layout.sourceDirectory)
                removedBesidePackage = Array(Set(removed + besidePackage)).sorted()
            } catch {
                throw Failure(phase: "prepare", "the workspace or project beside Package.swift could not be removed from the copy of the project for the discovery build: \(error)")
            }
        }
        var container = try container(discovery, runner: runner)
        let (scheme, listedSchemes) = runner == .swiftpm ? ("", []) : try scheme(discovery, container: container, rootName: options.root.lastPathComponent)
        if layout != nil { buildContainer = container }
        // SwiftPM has no discovery build: the copy was only for finding the package (the command may make it)
        if runner == .swiftpm { try? FileManager.default.removeItem(at: discoveryCopy) }
        // The file names the container as given (or as found, relative to the root)
        if let workspace = options.workspace, container.kind == "workspace" { container.path = workspace }
        if let project = options.project, container.kind == "project" { container.path = project }
        if let package = options.package, container.kind == "package" { container.path = package }
        var destination = options.destination
        var isSimulator = destination.map { !$0.contains("platform=macOS") } ?? false
        if destination == nil {
            if container.kind == "package" {
                destination = "platform=macOS"
            } else if let booted = bootedSimulator(interruptedBy: options.stop) {
                destination = "id=\(booted.udid)"
                isSimulator = true
                say("simulator: \(booted.name) (\(booted.udid)), booted")
            } else {
                throw Failure(phase: "discovery", "no booted iOS simulator for the \(container.kind) \(container.path), scheme \(scheme). Boot one (`xcrun simctl boot <UDID>`; `xcrun simctl list devices available` lists them) or give --destination")
            }
        }
        var facts = Facts(container: container, scheme: scheme, destination: destination ?? "platform=macOS", isSimulator: isSimulator)
        facts.otherSchemes = listedSchemes.filter { $0 != scheme }
        facts.runner = runner
        facts.onLinux = onLinux
        facts.defaultBranch = defaultBranch(root: options.root, interruptedBy: options.stop)
        facts.buildArguments = options.buildArguments
        facts.prepare = options.prepare
        facts.removedBesidePackage = removedBesidePackage
        facts.onlyTesting = options.onlyTesting
        facts.skipTesting = options.skipTesting
        facts.packageCache = options.packageCache.map { forFile($0, options) }
        facts.workDir = options.workDir.map { forFile($0, options) }
        facts.impactMap = impactMapPath(root: options.root) { WorkDirectoryGuard.gitIgnores($0, in: options.root, interruptedBy: options.stop) }
        let simulator = facts.isSimulator ? SimulatorCheck.simulator(forDestination: facts.destination, interruptedBy: options.stop) : nil
        if let simulator, options.destination == nil || facts.destination.hasPrefix("id=") {
            let json = SimulatorWorkers.listJSON(interruptedBy: options.stop)
            facts.fileDestination = json.flatMap { SimulatorCheck.destinationByName(udid: simulator.udid, simctlJSON: $0) }
        }
        // The trials read the project's config file for what to mutate, not for how to run (that is what is being chosen)
        var mutationSettings: [String: Any]
        do {
            mutationSettings = try settings(target: options.configFile, legacy: options.legacyConfig)
        } catch {
            throw Failure(phase: "discovery", "\(error)")
        }
        mutationSettings["run"] = nil
        mutationSettings["profiles"] = nil
        let sample = try sampleFiles(options, exclude: mutationSettings["exclude"] as? [String] ?? [], package: container.kind == "package" ? container.path : nil)

        let discoverySeconds = Date().timeIntervalSince(started) - (prepareSeconds ?? 0)
        var buildSeconds: Double?
        var trials: [(name: String, trial: Trial)] = []
        func sayTimings() {
            let lines = timingLines(discovery: discoverySeconds, prepare: prepareSeconds, build: buildSeconds, buildInCopy: layout != nil, prepared: options.prepare != nil, trials: trials, packageOnly: runner == .swiftpm)
            guard !lines.isEmpty else { return }
            say("time measured on this \(onLinux ? "machine" : "Mac"):")
            for line in lines { say("  " + line) }
        }
        do {
            // With SwiftPM the first trial's build is the discovery: SwiftPM has no test plans, schemes or test hosts to read
            if runner == .swiftpm {
                say("SwiftPM builds and tests the package \(container.path) (--runner swiftpm)\(onLinux ? ", the only runner on Linux" : "")")
            } else {
                say("building for testing (\(container.kind) \(container.path), scheme \(scheme), destination \(facts.destination))...")
                let buildStarted = Date()
                do {
                    defer { buildSeconds = Date().timeIntervalSince(buildStarted) }
                    // The copy is not needed after this build (the trials make their own)
                    defer { try? FileManager.default.removeItem(at: discoveryCopy) }
                    try inspectBuild(options, facts: &facts, root: discovery.root, container: buildContainer ?? facts.container,
                                     derivedData: work.appendingPathComponent("DerivedData"), log: work.appendingPathComponent("build.log"))
                }
                if let problem = testSelectionProblem(facts) { throw Failure(phase: "discovery", problem) }
                say("unit-test targets: \(facts.unitTargets.joined(separator: ", "))\(facts.uiTargets.isEmpty ? "" : "; UI test targets left out: \(facts.uiTargets.joined(separator: ", "))")\(facts.configurations.count > 1 ? "; test-plan configurations: \(facts.configurations.joined(separator: ", "))" : "")")
            }

            // The trials run on a simulator of their own (putting the keychain back must not touch the user's), with
            // the privacy settings of the user's simulator for the app, as the worker simulators of a run get them
            var trialFacts = facts
            if let simulator {
                if let device = try? SimulatorWorkers.create(count: 1, like: simulator.udid, interruptedBy: options.stop).first {
                    created = device.udid
                    trialFacts.destination = "id=\(device.udid)"
                    let hosts = hostBundleIdentifiers(derivedData: work.appendingPathComponent("DerivedData"))
                    facts.workerPrivacyProblem = SimulatorWorkers.copyPrivacy(from: simulator.udid, to: [device.udid], bundles: hosts, interruptedBy: options.stop)
                    if let problem = facts.workerPrivacyProblem { say("the privacy settings of \(simulator.name) could not all be given to another simulator: \(problem)") }
                } else {
                    facts.workerPrivacyProblem = "no simulator like \(simulator.name) could be created"
                }
            }
            try Data(json(mutationSettings).utf8).write(to: work.appendingPathComponent("config.json"))
            say("the sample of the trials: \(options.sample) mutants of \(sample.scope)")
            say("trial 1: \(options.sample) mutants with one process per mutant (--shared-process off)...")
            // Explicitly: without an option the run would choose shared processes itself (`--shared-process auto`)
            let plain = trial(options, facts: trialFacts, sample: sample, extra: ["--shared-process", "off"], work: work, label: "plain")
            trials.append(("trial 1 (one process per mutant)", plain))
            guard plain.exitCode == 0 || plain.exitCode == 3, plain.testCount > 0 else {
                let path = work.appendingPathComponent("plain.log").path
                throw trialFailure(plain, name: "trial 1 (one process per mutant)", facts: facts, trialDestination: trialFacts.destination,
                                   simulator: created == nil ? nil : simulator?.name, output: (try? String(contentsOfFile: path, encoding: .utf8)) ?? "", outputPath: path)
            }
            say(String(format: "  %d tests in %.0f s; %d mutants judged, %d run%@", plain.testCount, plain.baselineSeconds, plain.statuses.count, plain.executed,
                       plain.secondsPerMutant.map { String(format: ", %.1f s each", $0) } ?? ""))
            for line in testFilterLines(plain, facts: facts) { say(line) }
            var fastOptions = ["--select-tests", "reach", "--shared-process"]
            if facts.isSimulator && facts.appHosted { fastOptions += ["--confirm-kills", "restore"] }
            var fast: Trial?
            if onLinux {
                say("no trial 2: shared processes and --select-tests reach are not available on Linux")
            } else {
                say("trial 2: the same mutants with \(fastOptions.joined(separator: " "))...")
                let measured = trial(options, facts: trialFacts, sample: sample, extra: fastOptions, work: work, label: "fast")
                trials.append(("trial 2 (\(fastOptions.joined(separator: " ")))", measured))
                fast = measured
            }
            if let fast, fast.exitCode != 0 && fast.exitCode != 3 {
                // Not a reason to stop (one process per mutant is written), but what the run said is shown and its logs kept
                let path = work.appendingPathComponent("fast.log").path
                keepTrialLogs = true
                say("  trial 2 did not complete (exit code \(fast.exitCode)), so the faster modes are not used. \(fast.stopped.map { "The run said:\n    " + $0.replacingOccurrences(of: "\n", with: "\n    ") + "\n  " } ?? "")Its output: \(path) (kept until the next init)")
            } else if let fast {
                say(fast.secondsPerMutant.map { String(format: "  %.1f s per mutant (without the runs without mutants at the start of shared processes, %.0f s)", $0, fast.startupSeconds) } ?? "  no time per mutant")
            }

            try notStopped(options.stop, after: "trial 2")
            var recommendation = recommend(facts: facts, plain: plain, fast: fast, fastOptions: fastOptions)
            // Without the faster modes, trial 3 decides whether the profiles select tests by reach with one process
            // per mutant, which neither trial measured. One that does not complete does not stop init: every mutant
            // then runs all tests, as in trial 1
            if !onLinux, recommendation.run["sharedProcess"] as? Bool == false, plain.secondsPerMutant != nil {
                say("trial 3: the same mutants with \(reachOptions.joined(separator: " ")), to decide whether the profiles select tests by reach...")
                let reach = trial(options, facts: trialFacts, sample: sample, extra: reachOptions, work: work, label: "reach")
                trials.append(("trial 3 (\(reachOptions.joined(separator: " ")))", reach))
                if !completed(reach) {
                    let path = work.appendingPathComponent("reach.log").path
                    keepTrialLogs = true
                    say("  trial 3 did not complete (exit code \(reach.exitCode)), so every mutant runs all tests, as in trial 1. \(reach.stopped.map { "The run said:\n    " + $0.replacingOccurrences(of: "\n", with: "\n    ") + "\n  " } ?? "")Its output: \(path) (kept until the next init)")
                } else {
                    say(reach.secondsPerMutant.map { String(format: "  %.1f s per mutant", $0) } ?? "  no time per mutant")
                }
                try notStopped(options.stop, after: "trial 3")
                recommendation = recommend(facts: facts, plain: plain, fast: fast, fastOptions: fastOptions, reach: reach)
            }
            say("chosen: \(recommendation.choice)")
            for reason in recommendation.reasons { say("  " + reason) }
            sayTimings()
            say("estimate, not measured: \(recommendation.estimate)")
            let existing = try? ConfigFile.object(at: options.configFile)
            let output: Output
            do {
                output = try Self.output(recommendation, target: options.configFile, legacy: options.legacyConfig)
            } catch {
                throw Failure(phase: "write", "\(error)")
            }
            succeeded = true
            let documentation = "The keys: \(ConfigFile.runOptionsDocumentation)"
            if options.dryRun {
                if let old = output.replaces { say("this would be written to \(output.file.path), with the settings of \(old.lastPathComponent), which it would replace (with --force)") }
                print(output.text, terminator: "")
                return 0
            }
            if let old = output.replaces, !options.force {
                let legacy = (try? ConfigFile.object(at: old)) ?? [:]
                let moved = legacy.keys.filter { $0 != "run" && $0 != "profiles" && !$0.hasPrefix("_") }.sorted()
                let profiles = (legacy["profiles"] as? [String: Any])?.keys.sorted() ?? []
                let replaced = (legacy["run"] != nil ? ["run"] : []) + (profiles.isEmpty ? [] : ["profiles \(profiles.joined(separator: ", "))"])
                say("\(old.path) is the config file of versions up to 0.14. init writes \(output.file.lastPathComponent) instead, with its settings (\(moved.joined(separator: ", ").nonEmpty ?? "none")) carried over\(replaced.isEmpty ? "" : "; its run options (\(replaced.joined(separator: "; "))) are replaced by those of init"), and removes \(old.lastPathComponent), so that there is one config file. Nothing was written. What init would write:")
                print(output.text, terminator: "")
                say("Write it with --force (\(old.lastPathComponent) is removed then; git still has it), or keep the JSON file with --config \(old.lastPathComponent). \(documentation)")
                return 1
            }
            if let existing, existing["run"] != nil || existing["profiles"] != nil, !options.force {
                say("\(options.configFile.path) already has run options; nothing was written. What init would write:")
                print(output.text, terminator: "")
                say("Write it with --force (the other keys of the file\(ConfigFile.format(of: output.file) == .yaml ? " and its comments" : "") are kept). \(documentation)")
                return 1
            }
            try Data(output.text.utf8).write(to: output.file)
            if let old = output.replaces {
                try FileManager.default.removeItem(at: old)
                say("removed \(old.path): its settings are in \(output.file.lastPathComponent) now")
            }
            if output.commentsLost { say("the comments of \(output.file.lastPathComponent) could not be kept: it was written anew from its values") }
            let arguments = Self.suggestedArguments(options)
            if facts.defaultBranch == nil {
                // The profile asks for the base (`since: null`): the first command names it, and the file can keep it
                say("written: \(output.file.path). No default branch was found, so the pr profile has since: null and asks for the branch that a change merges into. Preview the first run with: \(ToolInfo.name) plan --profile pr --since <branch>\(arguments); then run it with the same --since, or write the branch into profiles.pr.since. For a nightly run: \(ToolInfo.name) run --profile nightly\(arguments). \(documentation)")
            } else {
                let since = recommendation.profiles["pr"]?["since"] as? String ?? ""
                say("written: \(output.file.path). Run: \(ToolInfo.name) run --profile pr\(arguments) (or --profile nightly\(arguments)); the profile pr compares with \(since); for a pull request with another base, add --since <base>. To check what it selects first, without building: \(ToolInfo.name) plan --profile pr\(arguments). \(documentation)")
            }
            return 0
        } catch {
            sayTimings()
            // A full disk shows as a build that fails, a trial that does not complete or a file that cannot be written
            // The build's log is xcodebuild's; of the trials' logs only the lines that report errors are read
            let build = (try? String(contentsOf: work.appendingPathComponent("build.log"), encoding: .utf8)) ?? ""
            let trials = ["plain.log", "fast.log", "reach.log"].compactMap { try? String(contentsOf: work.appendingPathComponent($0), encoding: .utf8) }
            if let full = diskFull(error, logs: [build] + trials) { throw full }
            throw error
        }
    }

    /// Stops init when it was interrupted (Ctrl-C) during a trial: the trial that was cut short says nothing about the
    /// settings, and choosing from it would write slower settings that look measured. Nothing is written.
    static func notStopped(_ stop: RunStop?, after trial: String) throws {
        guard stop?.isStopped == true else { return }
        throw Failure(phase: trial, "interrupted; nothing was written")
    }

    static func hostBundleIdentifiers(derivedData: URL) -> [String] {
        let products = derivedData.appendingPathComponent("Build/Products")
        guard let xctestrun = ((try? FileManager.default.contentsOfDirectory(at: products, includingPropertiesForKeys: nil)) ?? []).first(where: { $0.pathExtension == "xctestrun" }) else { return [] }
        return Xcode.hostBundleIdentifiers(xctestrun: xctestrun)
    }
}

extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}
