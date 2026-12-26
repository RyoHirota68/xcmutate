import Foundation
import MutatorCore

/// The time of a run, estimated before it (`plan`): from the JSON report of an earlier, comparable run that the user
/// names, or from the agent guide's rough ranges where their prerequisites are known. Nothing here builds, tests or
/// starts a process; an estimate never changes the run.
public enum RunTimeEstimate {
    /// What does not grow with the number of mutants, once, plus the time per executed mutant for the share of the
    /// mutants that are executed. `init` and `plan` both estimate with this.
    public static func seconds(fixed: Double, perMutant: Double, mutants: Int, executedShare: Double) -> Double {
        fixed + perMutant * Double(mutants) * executedShare
    }

    // MARK: What an earlier report measured

    /// The numbers of an earlier JSON report of `run`, and what it recorded about how it ran.
    public struct Measured: Equatable, Sendable {
        public var toolVersion: String?
        public var root: String?
        /// `commit.sha` of the report.
        public var commit: String?
        /// `--workspace`, `--project` or `--package` and its path relative to the root, when the report records it.
        public var container: Container?
        /// `xcodebuild` or `swiftpm`, when the report records it.
        public var runner: String?
        /// The options of `projectOptionKeys` that the report records: from `reproduction.projectArguments`, an
        /// empty list for one that the run did not have. Absent: not recorded (the config file's `run` object gave
        /// it, or the report has no `reproduction`).
        public var projectValues: [String: [String]] = [:]
        /// `platform …` of the report's `generator`, when it is there.
        public var platform: String?
        /// `testSelection.mode` (`all`, `manual`, `auto`, `reach`, `impact`) and its `onlyTesting`.
        public var selectionMode: String?
        public var onlyTesting: [String]?
        /// `testSelection.skipTesting` (absent when empty).
        public var skipTesting: [String]?
        /// Whether the mutants ran in shared processes; nil when the report does not say.
        public var sharedProcessUsed: Bool?
        /// `--shared-process auto`: the number of mutants that its choice was made for.
        public var choiceMutants: Int?
        /// The kinds of the report's warnings (`sharedProcessUnavailable`, `workerDropped`, …).
        public var warningKinds: Set<String> = []
        /// Destinations that ran mutants; nil when no mutant ran or the report does not say.
        public var workers: Int?
        /// `--launch-directly` was given (`durations.launchDirectly` or its warning), and whether the run could use it.
        public var launchDirectlyRequested = false
        public var launchDirectly = false
        /// What else the run spent inside its time limit, outside the measured parts: worker simulators, the driver of
        /// `--launch-directly`, the record of infection, writing the reports. nil when the report has no total time or
        /// no build.
        public var otherFixedSeconds: Double?
        /// The copy and the builds; nil when the report holds no build (a resumed run, or one cut short before it) or
        /// no copy time.
        public var setupSeconds: Double?
        /// The builds: after the first, rebuilds without mutants that did not compile, which depend on the mutants.
        public var buildCount = 0
        /// The copy and one build at the average time of the builds: what at least comes before the first mutant.
        public var setupFloorSeconds: Double? {
            guard let setup = setupSeconds, buildCount > 1 else { return setupSeconds }
            return setup - buildSeconds * Double(buildCount - 1) / Double(buildCount)
        }
        var buildSeconds = 0.0
        public var baselineSeconds: Double
        public var testCount: Int
        /// nil when the run did not get to its final baseline (cut short).
        public var finalBaselineSeconds: Double?
        /// The two runs without mutants at the start of shared processes, inside the mutant phase: all of them, and
        /// those of the processes that every run starts (one per unit and worker). The others started after a crash or
        /// a hang, which grow with the mutants: they stay in the time per mutant.
        public var startupSeconds = 0.0
        public var fixedStartupSeconds = 0.0
        /// Wall-clock time of the mutant phase; nil when no mutant ran.
        public var mutantPhaseSeconds: Double?
        /// Mutants that were run in this report's run (not reused, not resumed, not NotReached, not CompileError).
        public var executedMutants: Int
        /// Mutants in `results`.
        public var results: Int
        /// Results that this run did not execute although they could have been: taken over with `--reuse`, or from
        /// the run that `--resume` continued.
        public var reused = 0
        public var resumed = 0
        /// Mutants that the run did not get to (`pendingKeys`).
        public var pending = 0
        public var interrupted = false
        /// `--max-mutants`: the sample's size and the number of mutants it was taken from.
        public var sample: (limit: Int, candidates: Int)?
        /// The parts of the mutant phase and the final baseline (`durations.breakdown`).
        public var parts: [Part] = []

        public struct Container: Equatable, Sendable {
            /// `package`, `project` or `workspace`.
            public var kind: String
            /// Relative to the root, standardized (`""` for the root itself).
            public var path: String
            public init(kind: String, path: String) {
                self.kind = kind
                self.path = path
            }
        }

        public struct Part: Equatable, Sendable {
            public var name: String
            public var seconds: Double
        }

        /// Mutants whose result this run could have executed: `results` without those taken over. A result that
        /// `--resume` took over from a run that had taken it over with `--reuse` is both: at least the executed ones.
        public var fresh: Int { max(results - reused - resumed, min(executedMutants, results - max(reused, resumed))) }

        /// The time per executed mutant: the mutant phase without the runs at the start of the shared processes that
        /// every run starts, divided by the mutants that were executed. Wall-clock time, so mutants that ran side by
        /// side count once.
        public var perMutantSeconds: Double? {
            guard let phase = mutantPhaseSeconds, executedMutants > 0 else { return nil }
            return max(phase - fixedStartupSeconds, 0) / Double(executedMutants)
        }

        /// The share of fresh mutants that were executed (the others were NotReached or did not compile).
        public var executedShare: Double? {
            guard fresh > 0 else { return nil }
            return min(Double(executedMutants) / Double(fresh), 1)
        }

        public static func == (a: Measured, b: Measured) -> Bool {
            a.toolVersion == b.toolVersion && a.root == b.root && a.commit == b.commit && a.container == b.container && a.runner == b.runner
                && a.projectValues == b.projectValues && a.platform == b.platform && a.selectionMode == b.selectionMode && a.onlyTesting == b.onlyTesting && a.skipTesting == b.skipTesting
                && a.sharedProcessUsed == b.sharedProcessUsed && a.choiceMutants == b.choiceMutants && a.warningKinds == b.warningKinds && a.workers == b.workers
                && a.launchDirectlyRequested == b.launchDirectlyRequested && a.launchDirectly == b.launchDirectly && a.otherFixedSeconds == b.otherFixedSeconds
                && a.setupSeconds == b.setupSeconds && a.buildCount == b.buildCount && a.buildSeconds == b.buildSeconds && a.baselineSeconds == b.baselineSeconds && a.testCount == b.testCount
                && a.finalBaselineSeconds == b.finalBaselineSeconds && a.startupSeconds == b.startupSeconds && a.fixedStartupSeconds == b.fixedStartupSeconds
                && a.mutantPhaseSeconds == b.mutantPhaseSeconds && a.executedMutants == b.executedMutants && a.results == b.results
                && a.reused == b.reused && a.resumed == b.resumed && a.pending == b.pending && a.interrupted == b.interrupted
                && a.sample?.limit == b.sample?.limit && a.sample?.candidates == b.sample?.candidates && a.parts == b.parts
        }
    }

    /// Why a report cannot be used for the estimate, in one sentence.
    public struct Rejection: Error, Equatable, CustomStringConvertible {
        public var reason: String
        public init(_ reason: String) { self.reason = reason }
        public var description: String { reason }
    }

    /// Reads the numbers of a JSON report of `run`. Refuses what is not such a report, what lacks a time that the
    /// estimate needs (never read as zero), and numbers that contradict each other.
    public static func read(report data: Data) throws -> Measured {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw Rejection("it is not a JSON object")
        }
        guard let results = object["results"] as? [[String: Any]], let durations = object["durations"] as? [String: Any] else {
            throw Rejection("it is not a JSON report of `\(ToolInfo.name) run` (it has no `results` and `durations`)")
        }
        if object["mergedShards"] != nil {
            throw Rejection("it is a report of `merge`, which adds the times of its shards: how long one run takes is not in it")
        }
        guard let baseline = object["baseline"] as? [String: Any] else {
            throw Rejection("it has no `baseline`: the run stopped before its tests ran without mutants, so it measured no run of the tests")
        }
        guard let baselineSeconds = number(baseline["durationSeconds"]), let testCount = baseline["testCount"] as? Int else {
            throw Rejection("its `baseline` has no `durationSeconds` or `testCount`")
        }
        guard testCount > 0 else { throw Rejection("its baseline ran no tests") }
        let executed = durations["executedMutants"] as? Int ?? 0
        let phase = number(durations["mutantPhaseSeconds"])
        if executed > 0, phase == nil {
            throw Rejection("it ran \(executed) mutant\(executed == 1 ? "" : "s") but has no `durations.mutantPhaseSeconds`")
        }
        let breakdown = durations["breakdown"] as? [String: Any]
        let startup = number(breakdown?["startupRunSeconds"]) ?? 0
        var measured = Measured(baselineSeconds: baselineSeconds, testCount: testCount, mutantPhaseSeconds: executed > 0 ? phase : nil,
                                executedMutants: executed, results: results.count)
        measured.toolVersion = (object["tool"] as? [String: Any])?["version"] as? String
        measured.root = object["root"] as? String
        measured.commit = (object["commit"] as? [String: Any])?["sha"] as? String
        measured.startupSeconds = executed > 0 ? startup : 0
        if executed > 0, startup > 0 {
            // The processes that every run starts: one per unit (test target × test-plan configuration) and worker
            let processes = breakdown?["startupRunProcesses"] as? Int ?? 0
            let units = (durations["sharedProcess"] as? [String: Any])?["units"] as? Int ?? 1
            let initial = max(units, 1) * max(durations["workers"] as? Int ?? 1, 1)
            measured.fixedStartupSeconds = processes > initial ? startup * Double(initial) / Double(processes) : startup
        }
        measured.reused = results.filter { $0["reused"] as? Bool == true }.count
        measured.resumed = object["resumedCount"] as? Int ?? 0
        measured.pending = (object["pendingKeys"] as? [Any])?.count ?? 0
        measured.interrupted = object["interrupted"] as? Bool ?? false
        if let sampling = object["sampling"] as? [String: Any], let limit = sampling["limit"] as? Int, let candidates = sampling["candidates"] as? Int {
            measured.sample = (limit, candidates)
        }
        let buildCount = durations["buildCount"] as? Int ?? 0
        if buildCount > 0, let build = number(durations["buildSeconds"]), let copy = number(durations["copySeconds"]) {
            measured.setupSeconds = build + copy
            measured.buildSeconds = build
            measured.buildCount = buildCount
        }
        // A run that ends normally may have no final baseline of its own (its last run without mutants served as one):
        // 0 is then what it took. Only a run cut short did not get to it
        let final = number(durations["finalBaselineSeconds"])
        let cutShort = measured.interrupted || measured.pending > 0
        measured.finalBaselineSeconds = cutShort ? final.flatMap { $0 > 0 ? $0 : nil } : final
        if executed > 0 { measured.workers = durations["workers"] as? Int }
        measured.warningKinds = Set((object["warnings"] as? [[String: Any]] ?? []).compactMap { $0["kind"] as? String })
        if let choice = durations["sharedProcessChoice"] as? [String: Any], let used = choice["used"] as? Bool {
            // Chosen, and then perhaps not set up (`sharedProcessUnavailable`): what ran is what counts
            let processes = (durations["sharedProcess"] as? [String: Any])?["processes"] as? Int ?? 0
            measured.sharedProcessUsed = used && processes > 0 && !measured.warningKinds.contains("sharedProcessUnavailable")
            measured.choiceMutants = choice["mutants"] as? Int
        } else if let shared = durations["sharedProcess"] as? [String: Any] {
            measured.sharedProcessUsed = (shared["processes"] as? Int ?? 0) > 0
        } else if durations["mutantPhaseSeconds"] != nil {
            // A report of this format without either: the run used no shared process
            measured.sharedProcessUsed = false
        }
        let launch = durations["launchDirectly"] as? [String: Any]
        measured.launchDirectlyRequested = launch != nil || measured.warningKinds.contains("launchDirectlyUnavailable")
        measured.launchDirectly = launch.map { $0["unavailable"] == nil } ?? false
        if let selection = object["testSelection"] as? [String: Any] {
            measured.selectionMode = selection["mode"] as? String
            measured.onlyTesting = selection["onlyTesting"] as? [String]
            measured.skipTesting = selection["skipTesting"] as? [String]
        }
        measured.platform = (object["generator"] as? [String])?.first { $0.hasPrefix("platform ") }
        (measured.container, measured.runner, measured.projectValues) = recorded(object)
        if let breakdown, executed > 0 {
            let names: [(String, String)] = [("startupRunSeconds", "runs at the start of shared processes"),
                                             ("wholeSelectionSeconds", "mutants run alone against all tests"),
                                             ("ownTestsSeconds", "mutants run alone against their own tests"),
                                             ("recheckSeconds", "rechecks of survivors against all tests"),
                                             ("controlSeconds", "runs without mutants between mutants"),
                                             ("otherSeconds", "mutants in shared processes, and starting processes")]
            measured.parts = names.compactMap { key, name in number(breakdown[key]).map { Measured.Part(name: name, seconds: $0) } }
        }

        if let setup = measured.setupSeconds, let total = number(durations["totalSeconds"]), total > 0 {
            // The time limit counts from after the generation of the mutants
            let measuredParts = setup + baselineSeconds + (phase ?? 0) + (measured.finalBaselineSeconds ?? 0) + (number(durations["generationSeconds"]) ?? 0)
            measured.otherFixedSeconds = max(total - measuredParts, 0)
        }

        // Numbers that contradict each other, or that no run takes (more than a week)
        let times = [baselineSeconds, phase ?? 0, startup, measured.setupSeconds ?? 0, measured.finalBaselineSeconds ?? 0, measured.otherFixedSeconds ?? 0]
            + measured.parts.map(\.seconds)
        if times.contains(where: { !$0.isFinite || $0 < 0 || $0 > maximumSeconds }) { throw Rejection("it holds a negative, invalid or implausible time") }
        if executed < 0 || measured.fresh < 0 || executed > measured.results - max(measured.reused, measured.resumed) {
            throw Rejection("its numbers disagree: \(executed) executed mutants, but \(measured.fresh) results that it could have executed")
        }
        if let phase, executed > 0, startup > phase + 1 {
            throw Rejection("its numbers disagree: the runs at the start of shared processes (\(duration(startup))) are longer than the mutant phase (\(duration(phase)))")
        }
        return measured
    }

    /// The options that decide which tests run and how they are built, compared with the planned run: the option and
    /// its key in the config file (nil: the file cannot hold it).
    public static let projectOptionKeys: [(option: String, key: String?)] = [
        ("--scheme", "scheme"), ("--test-plan", "testPlan"), ("--only-test-configuration", "onlyTestConfiguration"),
        ("--build-arg", "buildArg"), ("--test-arg", nil),
    ]

    /// The container, the runner and the options of `projectOptionKeys`, as far as the report records them: the project
    /// arguments of `reproduction`, and the `run` options of the config file in `settings` (which `reproduction`
    /// leaves out). `reproduction` writes `--runner` only when it is not xcodebuild.
    static func recorded(_ object: [String: Any]) -> (Measured.Container?, String?, [String: [String]]) {
        let reproduction = object["reproduction"] as? [String: Any]
        let arguments = reproduction?["projectArguments"] as? [String] ?? []
        let directory = reproduction?["directory"] as? String
        let fromFile = (object["settings"] as? [String: Any])?["fromFile"] as? [String: Any] ?? [:]
        // Every option of the project arguments takes one value, except this flag (a value may start with `-`)
        var given: [String: [String]] = [:]
        var index = 0
        while index < arguments.count {
            let argument = arguments[index]
            if argument == "--keep-warnings-as-errors" {
                index += 1
            } else if argument.hasPrefix("--"), let equals = argument.firstIndex(of: "=") {
                given[String(argument[..<equals]), default: []].append(String(argument[argument.index(after: equals)...]))
                index += 1
            } else {
                if index + 1 < arguments.count { given[argument, default: []].append(arguments[index + 1]) }
                index += 2
            }
        }
        func value(_ option: String) -> String? {
            given["--" + option]?.first ?? (fromFile[option] as? [String: Any])?["value"] as? String
        }
        var container: Measured.Container?
        for kind in ["workspace", "project", "package"] {
            // Relative to the directory the run started in, from the command line and from the config file alike
            if let path = value(kind) {
                guard !path.hasPrefix("/"), let directory else { break }
                container = .init(kind: kind, path: relative(path, in: directory))
                break
            }
        }
        var runner = value("runner")
        if runner == nil, reproduction != nil { runner = "xcodebuild" }
        var values: [String: [String]] = [:]
        if reproduction != nil {
            for (option, key) in projectOptionKeys where given[option] != nil || key.map({ fromFile[$0] == nil }) ?? true {
                values[option] = given[option] ?? []
            }
        }
        return (container, runner, values)
    }

    /// `path` in `directory`, both relative to the root, standardized (`""` for the root).
    public static func relative(_ path: String, in directory: String) -> String {
        var parts: [Substring] = []
        for part in (directory + "/" + path).split(separator: "/") {
            if part == "." || part.isEmpty { continue }
            if part == "..", !parts.isEmpty, parts.last != ".." { parts.removeLast(); continue }
            parts.append(part)
        }
        return parts.joined(separator: "/")
    }

    /// A week: no time of a run is longer, and nothing below overflows on it.
    static let maximumSeconds = 7 * 24 * 3600.0

    static func number(_ value: Any?) -> Double? {
        if let double = value as? Double { return double }
        if let int = value as? Int { return Double(int) }
        return nil
    }

    // MARK: The run that is planned

    /// How the planned run would build and test, as far as `plan` knows it.
    public struct Planned: Sendable {
        public var root: String
        public var container: Measured.Container?
        public var runner: String
        /// `platform …` as a report's `generator` writes it; nil when the destination is not known.
        public var platform: String?
        /// `all`, `manual` (`--only-testing` without a mode), `auto`, `reach` or `impact`.
        public var selectionMode: String
        public var onlyTesting: [String]
        public var skipTesting: [String]
        /// The values of the options of `projectOptionKeys` (an empty list: not given); absent: not known yet.
        public var projectValues: [String: [String]]
        /// Options whose value `plan` found by itself (the scheme): the run finds it too, and its report then records
        /// none, which matches as well.
        public var discovered: Set<String> = []
        /// `on`, `off` or `auto`.
        public var sharedProcess: String
        public var workers: Int
        public var launchDirectly: Bool
        /// The mutants that the run would examine (before the build).
        public var selected: Int
        public var maxMutantsGiven: Bool
        /// `--shard`: `--max-mutants` samples before the split, so no bounded command is offered.
        public var sharded: Bool
        /// `--time-limit`, as given, and in seconds.
        public var timeLimit: (text: String, seconds: Double)?
        /// Whether the run has a gate (`--fail-under`, `--fail-on-survived`, `--baseline-report`).
        public var hasGate: Bool
        /// Whether `--stop-when-gate-decided`, `--no-recheck-survivors` are given.
        public var stopsWhenGateDecided: Bool
        public var onLinux: Bool

        public init(root: String, container: Measured.Container?, runner: String, platform: String?, selectionMode: String,
                    onlyTesting: [String], skipTesting: [String] = [], projectValues: [String: [String]] = [:], sharedProcess: String, workers: Int, launchDirectly: Bool, selected: Int,
                    maxMutantsGiven: Bool, sharded: Bool = false, timeLimit: (text: String, seconds: Double)?, hasGate: Bool, stopsWhenGateDecided: Bool,
                    onLinux: Bool) {
            self.root = root
            self.container = container
            self.runner = runner
            self.platform = platform
            self.selectionMode = selectionMode
            self.onlyTesting = onlyTesting
            self.skipTesting = skipTesting
            self.projectValues = projectValues
            self.sharedProcess = sharedProcess
            self.workers = workers
            self.launchDirectly = launchDirectly
            self.selected = selected
            self.maxMutantsGiven = maxMutantsGiven
            self.sharded = sharded
            self.timeLimit = timeLimit
            self.hasGate = hasGate
            self.stopsWhenGateDecided = stopsWhenGateDecided
            self.onLinux = onLinux
        }
    }

    /// `platform …` as `GeneratorOptions.settingsDescription` writes it.
    public static func platformDescription(_ platform: TargetPlatform?) -> String {
        platform.map { "platform \($0.os)\($0.isSimulator ? " simulator" : "")\($0.isMacCatalyst ? " catalyst" : "")" } ?? "platform unknown"
    }

    /// Whether the report measured a run like the planned one, as far as both record it. Throws the first difference
    /// that changes the time per mutant or the fixed costs; returns what could not be compared, and the assumptions
    /// that the estimate rests on.
    /// `commitInRepository`: whether the report's commit is in the planned run's repository (nil: not known).
    public static func compatibility(of measured: Measured, with planned: Planned, commitInRepository: Bool? = nil) throws -> (unchecked: [String], assumptions: [String]) {
        var unchecked: [String] = []
        var assumptions: [String] = []
        // The project
        if let theirs = measured.container, let ours = planned.container, theirs != ours {
            throw Rejection("it tested --\(theirs.kind) \(theirs.path.isEmpty ? "." : theirs.path), and the planned run tests --\(ours.kind) \(ours.path.isEmpty ? "." : ours.path)")
        }
        if let root = measured.root, root != planned.root {
            // Another checkout of the same repository (a worktree, a CI runner): its commit is in this repository
            guard commitInRepository == true, measured.container != nil, planned.container != nil else {
                throw Rejection("it was made in another directory (\(root)), and nothing in it shows that it tested this project (\(commitInRepository == true ? "it does not record its workspace, project or package" : "its commit is not in this repository"))")
            }
            assumptions.append("the report was made in another checkout (\(root)) whose commit is in this repository, with the same \(measured.container?.kind ?? "container")")
        } else if measured.root == nil {
            unchecked.append("the project (the report has no `root`)")
        }
        if measured.container == nil { unchecked.append("the workspace, project or package (the report does not record it)") }
        // The runner and the destination
        if let runner = measured.runner {
            if runner != planned.runner { throw Rejection("it ran with --runner \(runner), and the planned run with \(planned.runner)") }
        } else {
            unchecked.append("the runner (the report does not record it)")
        }
        for (option, _) in projectOptionKeys {
            guard let ours = planned.projectValues[option] else {
                if measured.projectValues[option].map({ !$0.isEmpty }) ?? false { unchecked.append("\(option) (the planned run's is not known yet)") }
                continue
            }
            guard let theirs = measured.projectValues[option] else {
                unchecked.append("\(option) (the report took it from the config file's run object, or does not record it)")
                continue
            }
            if theirs != ours, !(theirs.isEmpty && planned.discovered.contains(option)) {
                throw Rejection("it ran with \(option) \(theirs.isEmpty ? "(none)" : theirs.joined(separator: ", ")), and the planned run with \(ours.isEmpty ? "(none)" : ours.joined(separator: ", "))")
            }
        }
        if let platform = measured.platform, platform != "platform unknown" {
            if let ours = planned.platform, ours != "platform unknown", ours != platform {
                throw Rejection("it ran on \(platform.dropFirst("platform ".count)), and the planned run on \(ours.dropFirst("platform ".count))")
            }
            if planned.platform == nil || planned.platform == "platform unknown" { unchecked.append("the destination (the planned run's is not known yet)") }
        } else {
            unchecked.append("the destination (the report does not record its platform)")
        }
        // How the tests are chosen and run
        if let mode = measured.selectionMode {
            if planned.selectionMode == "reach", mode == "all" || mode == "manual", measured.warningKinds.contains("reachSelectionUnavailable") {
                // The same command could not narrow by reach (`reachSelectionUnavailable`): it ran every mutant against all tests
                assumptions.append("the report's run could not narrow by reach (its warning reachSelectionUnavailable says why) and ran every mutant against all selected tests; the planned run is taken to do the same")
            } else if mode != planned.selectionMode {
                throw Rejection("it chose the tests with \(describe(mode: mode)), and the planned run with \(describe(mode: planned.selectionMode))")
            }
            // `auto` and `impact` record the tests they chose, not those given
            if ["manual", "all", "reach"].contains(mode), let theirs = measured.onlyTesting, Set(theirs) != Set(planned.onlyTesting) {
                throw Rejection("it ran other tests: --only-testing \(theirs.isEmpty ? "(none)" : theirs.joined(separator: ", ")), and the planned run \(planned.onlyTesting.isEmpty ? "(none)" : planned.onlyTesting.joined(separator: ", "))")
            }
            if Set(measured.skipTesting ?? []) != Set(planned.skipTesting) {
                let theirs = measured.skipTesting ?? []
                throw Rejection("it left out other tests: --skip-testing \(theirs.isEmpty ? "(none)" : theirs.joined(separator: ", ")), and the planned run \(planned.skipTesting.isEmpty ? "(none)" : planned.skipTesting.joined(separator: ", "))")
            }
        } else {
            unchecked.append("how the tests were chosen (the report has no `testSelection`)")
        }
        if let used = measured.sharedProcessUsed {
            switch planned.sharedProcess {
            case "off" where used: throw Rejection("its mutants ran in shared processes, and the planned run uses one process per mutant")
            case "on" where !used && measured.executedMutants > 0:
                // The same command falls back again for the same reason (a UI test target, tests that do not pass twice)
                guard measured.warningKinds.contains("sharedProcessUnavailable") else {
                    throw Rejection("its mutants ran one process each, and the planned run uses shared processes")
                }
                assumptions.append("the report's run could not use shared processes (its warning sharedProcessUnavailable says why), and the planned run is taken to fall back the same way")
            case "auto": assumptions.append("--shared-process auto decides after the baseline; the report's run \(used ? "used" : "did not use") shared processes, and this run is taken to choose the same")
            default: break
            }
        } else if measured.executedMutants > 0 {
            unchecked.append("whether the mutants ran in shared processes (the report does not say)")
        }
        if let workers = measured.workers, workers != planned.workers {
            // A destination that was dropped during the run is not counted: the same command, with fewer live workers
            guard workers < planned.workers, measured.warningKinds.contains("workerDropped") else {
                throw Rejection("its mutants ran on \(workers) destination\(workers == 1 ? "" : "s"), and the planned run uses \(planned.workers)")
            }
            assumptions.append("the report's run ended with \(workers) of its destinations (its warning workerDropped says why); with \(planned.workers), the mutants may take less time")
        }
        if measured.launchDirectlyRequested != planned.launchDirectly, measured.executedMutants > 0 {
            throw Rejection(measured.launchDirectlyRequested ? "it was asked to start the test processes itself (--launch-directly), and the planned run is not"
                : "the planned run starts the test processes itself (--launch-directly), and the report's run was not asked to")
        }
        if measured.launchDirectlyRequested, !measured.launchDirectly {
            assumptions.append("the report's run could not start the test processes itself (durations.launchDirectly.unavailable), and the planned run is taken to fall back the same way")
        }
        assumptions.append("the machine, the tests' durations, --confirm-kills and the recheck of survivors are taken to be as in the report's run (it does not record all of them)")
        return (unchecked, assumptions)
    }

    static func describe(mode: String) -> String {
        switch mode {
        case "all": return "all tests"
        case "manual": return "--only-testing"
        default: return "--select-tests \(mode)"
        }
    }

    // MARK: The estimate

    /// The estimate as `plan` shows it (`estimate` in its JSON). Times in seconds.
    public struct Estimate: Encodable, Equatable, Sendable {
        /// `report` (measured by the report named with --timing-report), `guide` (the agent guide's rough ranges) or
        /// `none` (no estimate: `howToMeasure` says how to get one).
        public var source: String
        /// The report named with --timing-report.
        public var report: String?
        /// Why that report was not used; the estimate then comes from the guide or is `none`.
        public var rejected: String?
        /// The range of the whole run; `highSeconds` is nil when only a floor is known.
        public var lowSeconds: Double?
        public var highSeconds: Double?
        /// True when the build is not in the range (not known): the times are after the build.
        public var afterBuild: Bool
        public var components: [Component]
        public var mutants: Mutants
        /// What the estimate takes as given.
        public var assumptions: [String]
        /// What it does not know.
        public var unknowns: [String]
        /// A way to measure, when the estimate is not from a comparable report. Never run by `plan`.
        public var howToMeasure: String?
        /// The largest part of the report's run, and what can shorten it with this runner.
        public var dominant: Dominant?
        public var suggestions: [Suggestion]
        /// With --time-limit.
        public var budget: Budget?

        public struct Component: Encodable, Equatable, Sendable {
            /// `setup` (copy and build), `baseline`, `finalBaseline`, `startupRuns`, `other`, `mutants`.
            public var name: String
            public var seconds: Double?
            /// For `mutants`: the time per executed mutant, and the range of its count.
            public var perMutantSeconds: Double?
            /// `measured`, `assumed` (an assumption, said in `assumptions`), `guide` or `unknown`.
            public var basis: String
        }

        public struct Mutants: Encodable, Equatable, Sendable {
            /// Those the planned run would examine (before the build).
            public var selected: Int
            /// The share of the report's fresh mutants that it executed (the others were NotReached or did not
            /// compile), and the counts it comes from.
            public var executedShare: Double?
            public var reportExecuted: Int?
            public var reportFresh: Int?
            /// Of `selected`, those expected to be executed (`selected × executedShare`), and at most `selected`.
            public var expectedExecuted: Double?
        }

        public struct Dominant: Encodable, Equatable, Sendable {
            public var part: String
            public var seconds: Double
            /// Of the whole estimated run (its low end).
            public var share: Double
        }

        public struct Suggestion: Encodable, Equatable, Sendable {
            public var option: String
            public var reason: String
        }

        public struct Budget: Encodable, Equatable, Sendable {
            /// `--time-limit` as given, and in seconds.
            public var limit: String
            public var limitSeconds: Double
            /// What the run spends before and around its mutants (setup, baselines, runs at the start of shared
            /// processes, the rest), as far as known; and of it, what comes before the first mutant (setup, baseline,
            /// runs at the start of shared processes).
            public var fixedSeconds: Double?
            public var beforeMutantsSeconds: Double?
            /// `fits` (the whole estimate is below the limit), `over` (it is above), `fixedCostsExceed` (what comes before
            /// the first mutant reaches the limit) or `unknown`.
            public var verdict: String
            /// What the limit does to the full run.
            public var fullRun: String
            /// A separate command with --max-mutants, when the limit leaves room for part of the mutants.
            public var bounded: Bounded?

            public struct Bounded: Encodable, Equatable, Sendable {
                public var maxMutants: Int
                /// Of the selected mutants, those that the sample leaves out.
                public var leftOut: Int
                /// What the sample leaves out, and what the limit still does.
                public var explanation: String
                /// Filled in by `plan` when it is ready: the full command with `--max-mutants`.
                public var arguments: [String]?
                public var commandLine: String?
            }
        }
    }

    /// The estimate for `planned`: from `measured` when it is given and comparable, else from the guide's ranges
    /// where their prerequisites are known, else none. `rejected`: why a report that was named was not used.
    public static func estimate(planned: Planned, measured: Measured?, report: String?, rejected: String?) -> Estimate {
        var estimate: Estimate
        if let measured {
            estimate = fromReport(measured, planned: planned)
        } else {
            estimate = fromGuide(planned)
        }
        estimate.report = report
        estimate.rejected = rejected
        estimate.budget = budget(estimate, measured: measured, planned: planned)
        return estimate
    }

    /// `--shared-process auto` chooses from the number of mutants: a planned run with less than half or more than twice
    /// the report's may choose otherwise, and its time per mutant is then not that of the report.
    /// The choice counts the mutants to run after the baseline; `mutants` (the selected ones, before the build) is
    /// compared in the share that the report's run executed.
    static func autoMayChooseOtherwise(_ measured: Measured, _ planned: Planned, mutants: Int? = nil) -> Bool {
        guard planned.sharedProcess == "auto", measured.executedMutants > 0 else { return false }
        guard let choice = measured.choiceMutants, choice > 0 else { return measured.sharedProcessUsed != nil }
        let expected = Double(mutants ?? planned.selected) * (measured.executedShare ?? 1)
        return expected > 2 * Double(choice) || 2 * expected < Double(choice)
    }

    static let measureHint = "measure a comparable run: run the planned command once with --report json:<file> (with --max-mutants for a short sample; --shared-process auto chooses from the number of mutants, so measure and plan with --shared-process or --shared-process off given explicitly), then give that file to plan with --timing-report <file>; plan itself never runs a trial"

    static func fromReport(_ measured: Measured, planned: Planned) -> Estimate {
        var components: [Estimate.Component] = []
        var assumptions: [String] = []
        var unknowns: [String] = []
        let setup = measured.setupSeconds
        components.append(.init(name: "setup", seconds: setup, basis: setup == nil ? "unknown" : "measured"))
        if setup == nil { unknowns.append("the copy and the build: the report holds no build (a resumed run, or one cut short before it)") }
        components.append(.init(name: "baseline", seconds: measured.baselineSeconds, basis: "measured"))
        let final = measured.finalBaselineSeconds ?? measured.baselineSeconds
        components.append(.init(name: "finalBaseline", seconds: final, basis: measured.finalBaselineSeconds == nil ? "assumed" : "measured"))
        if measured.finalBaselineSeconds == nil {
            assumptions.append("the final baseline is taken to be as long as the baseline: the report's run did not get to it, or does not record it")
        }
        if measured.buildCount > 1 {
            assumptions.append("the report's run built \(measured.buildCount) times (rebuilds without mutants that did not compile): all of them are counted in the setup, and one build at their average time comes before the first mutant")
        }
        // Taken out of the time per mutant, so counted here, also when the run then fell back to one process per mutant
        let startup = measured.executedMutants > 0 ? measured.fixedStartupSeconds : 0
        if startup > 0 { components.append(.init(name: "startupRuns", seconds: startup, basis: "measured")) }
        if measured.startupSeconds > startup, startup > 0 {
            assumptions.append(String(format: "%.0f s of the runs at the start of shared processes were of processes started again after a crash or a hang: they are in the time per mutant", measured.startupSeconds - startup))
        }
        let other = measured.otherFixedSeconds ?? 0
        if let measuredOther = measured.otherFixedSeconds, measuredOther >= 1 {
            components.append(.init(name: "other", seconds: measuredOther, basis: "measured"))
            assumptions.append("other: what the report's run spent outside its build, baselines and mutant phase (worker simulators, the driver of --launch-directly, the record of infection, the reports), counted once")
        }
        let fixed = (setup ?? 0) + measured.baselineSeconds + final + startup + other
        let each = measured.perMutantSeconds
        let share = measured.executedShare
        var low: Double?
        var high: Double?
        var expected: Double?
        if let each {
            let shareUsed = share ?? 1
            expected = Double(planned.selected) * shareUsed
            low = seconds(fixed: fixed, perMutant: each, mutants: planned.selected, executedShare: shareUsed)
            high = seconds(fixed: fixed, perMutant: each, mutants: planned.selected, executedShare: 1)
            components.append(.init(name: "mutants", seconds: low.map { $0 - fixed }, perMutantSeconds: each, basis: "measured"))
            assumptions.append(String(format: "%.1f s per executed mutant (wall-clock time of the report's mutant phase, without the runs at the start of the shared processes that every run starts, divided by its %d executed mutants)", each, measured.executedMutants))
            if measured.executedMutants < 10 {
                assumptions.append("the report's run executed only \(measured.executedMutants) mutant\(measured.executedMutants == 1 ? "" : "s"): the time per mutant varies between mutants (a survivor is rechecked, a crash costs a process), so a run with more mutants measures it better")
            }
            if let share, share < 1 {
                assumptions.append(String(format: "the low end executes %.0f%% of the selected mutants, as the report's run executed %d of its %d fresh mutants (the others were NotReached or did not compile); the high end executes all of them", share * 100, measured.executedMutants, measured.fresh))
            }
        } else {
            low = fixed
            components.append(.init(name: "mutants", seconds: nil, basis: "unknown"))
            unknowns.append("the time per mutant: the report's run executed no mutant, so the range has only a floor (the fixed costs)")
        }
        if measured.reused + measured.resumed > 0 {
            assumptions.append("\(measured.reused + measured.resumed) of the report's results were taken over (--reuse or --resume) and are not counted as executions")
        }
        if measured.interrupted || measured.pending > 0 {
            assumptions.append("the report's run was cut short with \(measured.pending) mutant\(measured.pending == 1 ? "" : "s") not run: the times are of the mutants that ran")
        }
        if autoMayChooseOtherwise(measured, planned) {
            unknowns.append("whether the planned run uses shared processes: --shared-process auto chooses from the number of mutants, \(planned.selected) here against \(measured.choiceMutants.map(String.init) ?? "an unknown number") in the report's run (or the report's run did not choose), so the time per mutant may differ widely and the time limit is not compared")
        }
        unknowns.append("mutants that do not compile, the tests' reach, and results that --reuse or --resume would keep in the planned run: counted after the build")
        let (dominant, suggestions) = advice(measured, planned: planned, mutantSeconds: low.map { $0 - fixed }, finalBaseline: final)
        return Estimate(source: "report", lowSeconds: low, highSeconds: high, afterBuild: setup == nil, components: components,
                        mutants: .init(selected: planned.selected, executedShare: share, reportExecuted: measured.executedMutants,
                                       reportFresh: measured.fresh, expectedExecuted: expected),
                        assumptions: assumptions, unknowns: unknowns, howToMeasure: nil, dominant: dominant, suggestions: suggestions)
    }

    /// The agent guide's table: seconds per mutant with one process per mutant, for tests under a second.
    static func guideRange(_ planned: Planned) -> (low: Double, high: Double, what: String)? {
        // The guide measured on macOS only
        guard !planned.onLinux else { return nil }
        if planned.runner == "swiftpm" || planned.platform == "platform macOS" && planned.container?.kind == "package" {
            return (2, 4, "a package on macOS")
        }
        if planned.runner == "xcodebuild", planned.container?.kind == "project" || planned.container?.kind == "workspace",
           let platform = planned.platform, platform.hasSuffix(" simulator") {
            return (5, 11, "unit tests hosted by an app on a simulator")
        }
        return nil
    }

    static func fromGuide(_ planned: Planned) -> Estimate {
        let unknowns = ["the build", "one run of all tests (the baseline and the final baseline)",
                        "mutants that do not compile and the tests' reach: counted after the build"]
        guard let range = guideRange(planned) else {
            let why = planned.onLinux ? "the agent guide has no range for Linux" : planned.platform == nil ? "the destination is not known yet" : "the agent guide has no range for this kind of project (\(planned.runner), \(planned.platform.map { String($0.dropFirst("platform ".count)) } ?? "unknown"))"
            return Estimate(source: "none", afterBuild: true, components: [.init(name: "mutants", seconds: nil, basis: "unknown")],
                            mutants: .init(selected: planned.selected), assumptions: [],
                            unknowns: ["the time per mutant: \(why)"] + unknowns, howToMeasure: measureHint, suggestions: [])
        }
        let count = Double(planned.selected)
        return Estimate(source: "guide", lowSeconds: range.low * count, highSeconds: range.high * count, afterBuild: true,
                        components: [.init(name: "mutants", seconds: nil, perMutantSeconds: nil, basis: "guide")],
                        mutants: .init(selected: planned.selected),
                        assumptions: [String(format: "%.0f to %.0f s per mutant, the agent guide's rough range for %@ with one process per mutant, when one run of the tests takes under a second; a longer run makes each mutant take at least that long", range.low, range.high, range.what),
                                      "every selected mutant is taken to be executed; shared processes (--shared-process auto, the default) usually take a fraction of this, so the range is an upper bound"],
                        unknowns: unknowns, howToMeasure: measureHint, suggestions: [])
    }

    /// The largest part of the planned run as the report's times project it (the low end), and options that shorten
    /// it with the planned runner. The mutant phase is split as the report's was (`durations.breakdown`).
    /// `mutantSeconds`: the projected mutant phase without the runs at the start of shared processes (nil: not known).
    static func advice(_ measured: Measured, planned: Planned, mutantSeconds: Double?, finalBaseline: Double) -> (Estimate.Dominant?, [Estimate.Suggestion]) {
        var parts: [Measured.Part] = []
        if let setup = measured.setupSeconds { parts.append(.init(name: "the copy and the build", seconds: setup)) }
        parts.append(.init(name: "the baselines", seconds: measured.baselineSeconds + finalBaseline))
        let startupName = "runs at the start of shared processes"
        if measured.fixedStartupSeconds > 0 { parts.append(.init(name: startupName, seconds: measured.fixedStartupSeconds)) }
        if let mutantSeconds, mutantSeconds > 0 {
            // The starts of processes after a crash or a hang grow with the mutants, as the rest of the phase
            var phase = measured.parts.filter { $0.name != startupName }
            if measured.startupSeconds > measured.fixedStartupSeconds {
                phase.append(.init(name: "shared processes started again after a crash or a hang", seconds: measured.startupSeconds - measured.fixedStartupSeconds))
            }
            let measuredPhase = phase.map(\.seconds).reduce(0, +)
            if measuredPhase > 0 {
                parts += phase.map { .init(name: $0.name, seconds: $0.seconds / measuredPhase * mutantSeconds) }
            } else {
                parts.append(.init(name: "the mutants", seconds: mutantSeconds))
            }
        }
        let total = parts.map(\.seconds).reduce(0, +)
        guard total > 0, let largest = parts.max(by: { $0.seconds < $1.seconds }), largest.seconds > 0 else { return (nil, []) }
        let macOS = !planned.onLinux
        let simulator = planned.platform?.hasSuffix(" simulator") == true
        var suggestions: [Estimate.Suggestion] = []
        switch largest.name {
        case "the copy and the build":
            suggestions.append(.init(option: "(none)", reason: "the build is paid once per run, whatever the number of mutants: neither a smaller selection nor the options of the mutant phase shorten it, and a time limit near it leaves little time for mutants"))
            if planned.runner == "xcodebuild" { suggestions.append(.init(option: "--package-cache <SourcePackages>", reason: "copies resolved packages into the work directory, so that they are not fetched again")) }
        case "the baselines", "mutants run alone against all tests":
            // `run` refuses --select-tests impact together with --only-testing
            if planned.runner == "xcodebuild", planned.selectionMode != "impact", planned.onlyTesting.isEmpty {
                suggestions.append(.init(option: "--select-tests impact --impact-map <file>", reason: "makes \"all tests\" the suites that ran the changed files in an earlier run, from the map that a run with --select-tests reach --write-impact-map wrote; the results then hold among those suites"))
            }
            if planned.hasGate, !planned.stopsWhenGateDecided {
                suggestions.append(.init(option: "--stop-when-gate-decided", reason: "ends the run once its gate's result is known; no verdict is weakened, the mutants after that point are not run"))
            }
            if planned.selectionMode != "impact" {
                suggestions.append(.init(option: "--only-testing <target>", reason: "a smaller selection of tests makes every run of all tests shorter; mutants that only other tests detect then survive"))
            }
        case "runs at the start of shared processes":
            suggestions.append(.init(option: "--shared-process auto", reason: "each shared process starts with two runs without mutants; with few mutants, one process per mutant can be faster, which auto (the default) decides from the baseline"))
        case "rechecks of survivors against all tests":
            suggestions.append(.init(option: "--no-recheck-survivors", reason: "skips running survivors of their narrowed tests against all selected tests; such survivors are then marked as not run against all tests"))
        case "runs without mutants between mutants":
            // `run` refuses shared processes together with --launch-directly
            if macOS, planned.sharedProcess != "on", measured.sharedProcessUsed != true, !planned.launchDirectly {
                suggestions.append(.init(option: "--shared-process", reason: "in shared processes, the checks between mutants are runs inside the process"))
            }
            if planned.runner == "xcodebuild", simulator, planned.workers <= 1 {
                suggestions.append(.init(option: "--confirm-kills restore", reason: "replaces the run without mutants after a failing run by putting the simulator back; it assumes tests that depend on nothing outside the simulator"))
            }
        default:
            if macOS, planned.sharedProcess == "off", !planned.launchDirectly {
                suggestions.append(.init(option: "--shared-process auto", reason: "shared processes usually take a fraction of the time per mutant"))
            }
            if macOS, planned.selectionMode == "all" || planned.selectionMode == "manual" {
                suggestions.append(.init(option: "--select-tests reach", reason: "runs only the suites that execute each mutant"))
            }
        }
        return (.init(part: largest.name, seconds: largest.seconds, share: largest.seconds / total), suggestions)
    }

    /// What `--time-limit` does to the planned run, and a bounded command when the estimate leaves room for part of
    /// the mutants. Never a promise: the limit stops the run whatever the estimate said.
    static func budget(_ estimate: Estimate, measured: Measured?, planned: Planned) -> Estimate.Budget? {
        guard let limit = planned.timeLimit else { return nil }
        let order = planned.maxMutantsGiven
            ? "with --max-mutants, the sample runs in an order that alternates between the files"
            : "the mutants run in the order of the files, so a run cut short has examined the first files only"
        let fullRun = "--time-limit \(limit.text) stops the run when the time is up and reports the mutants that have a verdict; the others are listed as not run (pendingKeys), the report is incomplete, and --resume continues it. The limit counts from before the build; \(order)"
        // The fixed costs that are known; with the build among them, they are all of them
        let fixedParts = estimate.source == "report" ? estimate.components.filter { $0.name != "mutants" } : []
        let knownFixed = fixedParts.isEmpty ? nil : fixedParts.compactMap(\.seconds).reduce(0, +)
        let fixed = estimate.afterBuild ? nil : knownFixed
        // The final baseline comes after the mutants (a run cut short skips it), and so does most of the rest
        let buildKnown = !estimate.afterBuild
        let comparable = measured.map { !autoMayChooseOtherwise($0, planned) } ?? true
        // The runs at the start of shared processes only when the planned run is known to use them as the report's did
        let beforeParts = comparable ? ["setup", "baseline", "startupRuns"] : ["setup", "baseline"]
        // Of the builds, only one comes before the first mutant: the rebuilds come after the mutants that did not compile
        let rebuilds = measured.flatMap { m in m.setupSeconds.flatMap { setup in m.setupFloorSeconds.map { setup - $0 } } } ?? 0
        let before = fixedParts.isEmpty ? nil : fixedParts.filter { beforeParts.contains($0.name) }.compactMap(\.seconds).reduce(0, +) - rebuilds
        var verdict = "unknown"
        var bounded: Estimate.Budget.Bounded?
        if let before, before >= limit.seconds {
            verdict = "fixedCostsExceed"
        } else if !comparable {
            verdict = "unknown"
        } else if let low = estimate.lowSeconds, low >= limit.seconds,
                  estimate.source == "report" || planned.sharedProcess == "off" && !planned.launchDirectly && planned.workers == 1
                    && (planned.selectionMode == "all" || planned.selectionMode == "manual") {
            // The guide's range is one process per mutant under xcodebuild, on one destination, against all tests: an
            // upper bound with shared processes, processes that the tool starts, several workers or narrowed tests
            verdict = "over"
        } else if let high = estimate.highSeconds, buildKnown {
            verdict = high <= limit.seconds ? "fits" : "over"
        }
        if verdict == "over", let fixed, let each = measured?.perMutantSeconds, each > 0, !planned.maxMutantsGiven, !planned.sharded {
            // Every mutant of the sample is taken to be executed: the bound does not rest on the share that was
            // NotReached in another run
            let room = Int(min((limit.seconds - fixed) / each, Double(planned.selected)))
            // The bounded run makes its own choice under auto, for its own number of mutants
            if room >= 1, room < planned.selected, !(measured.map { autoMayChooseOtherwise($0, planned, mutants: room) } ?? false) {
                bounded = .init(maxMutants: room, leftOut: planned.selected - room,
                                explanation: "--max-mutants \(room) examines a sample of \(room) of the \(planned.selected) selected mutants, chosen by their stable keys (the same sources give the same sample). The other \(planned.selected - room) are not examined: the report says how many were left out and lists their keys (`sampling.omittedKeys`), its score and gates cover the sample only, and a gap among the mutants left out is not found. The gates, --confirm-kills and the test filters stay as in the full command, and --time-limit \(limit.text) still stops the run if the estimate is wrong")
            }
        }
        return .init(limit: limit.text, limitSeconds: limit.seconds, fixedSeconds: knownFixed, beforeMutantsSeconds: before, verdict: verdict, fullRun: fullRun, bounded: bounded)
    }

    // MARK: Text

    /// `90 s`, `12 min`, `1 h 05 min`.
    public static func duration(_ seconds: Double) -> String {
        let total = Int(min(max(seconds, 0), 1e12).rounded())
        if total < 90 { return "\(total) s" }
        let minutes = (total + 30) / 60
        if minutes < 60 { return "\(minutes) min" }
        return String(format: "%d h %02d min", minutes / 60, minutes % 60)
    }

    /// The lines of the estimate in the text of `plan`: the same facts as its JSON.
    public static func lines(_ estimate: Estimate) -> [String] {
        var lines: [String] = []
        let range: String
        switch (estimate.lowSeconds, estimate.highSeconds) {
        case let (low?, high?) where duration(low) == duration(high): range = "about \(duration(low))"
        case let (low?, high?): range = "\(duration(low)) to \(duration(high))"
        case let (low?, nil): range = "at least \(duration(low))"
        default: range = "unknown"
        }
        let from = estimate.source == "report" ? "from the report \(estimate.report ?? "")"
            : estimate.source == "guide" ? "from the agent guide's rough ranges" : "no estimate"
        lines.append("Estimate: \(range)\(estimate.afterBuild && estimate.source != "none" ? " after the build" : "") (\(from); an estimate, not a promise)")
        if let rejected = estimate.rejected { lines.append("  the report \(estimate.report ?? "") was not used: \(rejected)") }
        for component in estimate.components {
            var text = "  \(component.name): "
            if let each = component.perMutantSeconds {
                text += String(format: "%.1f s per executed mutant", each)
                if let expected = estimate.mutants.expectedExecuted { text += String(format: "; of %d selected, %.0f expected to be executed (all of them at the high end)", estimate.mutants.selected, expected) }
            } else if let seconds = component.seconds {
                text += duration(seconds)
            } else {
                text += component.basis == "guide" ? "\(estimate.mutants.selected) selected mutants at the guide's range" : "unknown"
            }
            lines.append(text + (component.basis == "measured" || component.basis == "guide" ? "" : " (\(component.basis))"))
        }
        lines += estimate.assumptions.map { "  assumed: \($0)" }
        lines += estimate.unknowns.map { "  not known: \($0)" }
        if let how = estimate.howToMeasure { lines.append("  to know: \(how)") }
        if let dominant = estimate.dominant {
            lines.append(String(format: "  largest part of the estimated run: %@, %@ (%.0f%%)", dominant.part, duration(dominant.seconds), dominant.share * 100))
            lines += estimate.suggestions.map { "    \($0.option): \($0.reason)" }
        }
        if let budget = estimate.budget {
            let verdict: String
            switch budget.verdict {
            case "fits": verdict = "the estimate is within it"
            case "over": verdict = "the estimate is above it"
            case "fixedCostsExceed": verdict = "what comes before the first mutant (\(budget.beforeMutantsSeconds.map(duration) ?? ""): the setup, the baseline, the runs at the start of shared processes) reaches it: at these times the limit is reached before any mutant gets a verdict"
            default: verdict = "it cannot be compared with an estimate"
            }
            lines.append("Time limit \(budget.limit): \(verdict)")
            lines.append("  \(budget.fullRun)")
            if let bounded = budget.bounded {
                lines.append("  bounded run: \(bounded.commandLine ?? "the run's command with --max-mutants \(bounded.maxMutants), once the plan is ready")")
                lines.append("    \(bounded.explanation)")
            }
        }
        return lines
    }
}
