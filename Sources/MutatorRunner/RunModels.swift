#if canImport(CryptoKit)
import CryptoKit
#endif
import Foundation
import MutatorCore

/// Kinds of results of running a mutant.
public enum MutantStatus: String, Codable, Sendable, CaseIterable {
    /// A test failed (detected)
    case killed = "Killed"
    /// The test process crashed (detected; recorded separately from Killed)
    case crash = "Crash"
    /// The tests did not finish in time (detected)
    case timeout = "Timeout"
    /// The tests passed (undetected)
    case survived = "Survived"
    /// Not run because the switch was never evaluated in the baseline (undetected)
    case notReached = "NotReached"
    /// Removed because it does not compile (not included in the score)
    case compileError = "CompileError"
    /// The tests passed but there is no record of it being evaluated as active although the baseline reached it (not included in the score; a test whose path depends on what differs from the baseline's run, or a fault of the tool or the execution infrastructure)
    case notActivated = "NotActivated"
    /// Execution infrastructure error (simulator launch failure, etc.; still failing after one retry; not included in the score)
    case runnerError = "RunnerError"
    /// Accepted as an equivalent mutant (xcmutate.accepted.json) and not detected (not included in the score)
    case accepted = "Accepted"

    public var isDetected: Bool { self == .killed || self == .crash || self == .timeout }
    public var isUndetected: Bool { self == .survived || self == .notReached }
}

/// `--confirm-kills`: when a failing run is taken as the mutant's doing.
///
/// A test can fail because of what an earlier run left behind (a file, a singleton's contents) instead of because
/// of the mutant that is on. The failure of a mutant counts when the same tests passed without mutants right
/// before it; this option says how far the tool goes to have that.
public enum KillConfirmation: String, Codable, Sendable, CaseIterable {
    /// One process per mutant: after a run that did not pass, the tests are run once without mutants before the
    /// next mutant on that destination. Shared process: a failing run that did not come directly after a passing
    /// run of the same tests without mutants is repeated after one. Detected mutants found while several workers
    /// share one destination are run again alone at the end.
    case auto
    /// As `auto`, and: every failing run is repeated right after the tests passed without mutants, whatever ran
    /// before it; detected mutants found while several workers ran are run again alone at the end.
    case all
    /// A failing run counts as it is.
    case none
    /// As `auto`, and: a mutant that its narrowed tests detect (`--select-tests reach`) is run once more against
    /// the whole selection, and only that run decides. What other tests leave in the process can hide a mutant's
    /// effect as well as show it: a run of all tests can pass where the suites that reach the mutant fail by
    /// themselves. Costs one run of all tests per detected mutant.
    case full
    /// As `auto`, except that the run of the tests without mutants after a run that did not pass is replaced by
    /// putting back a copy of the app's containers and the simulator's keychain taken right before the baseline
    /// (`SimulatorRestore`). Where that cannot be done or checked, the tests are run as with `auto`. Not the final
    /// baseline, and not the run of all tests that rechecks a survivor.
    case restore
}

public struct MutantResult: Codable, Sendable {
    public var mutant: Mutant
    public var status: MutantStatus
    /// Identifiers of the failed tests (for Killed / Crash).
    public var killedBy: [String]
    /// The tests of `killedBy` with their test target (`Target/Suite/test()`), when the run that decided the verdict
    /// named the target of each of them (#519); a test that failed in two targets is listed with each. `killedBy`
    /// names a test without its target; absent otherwise.
    public var killedByInTarget: [String]?
    /// Killed only: true when `killedBy` does not name every test that failed in the run that decided the verdict
    /// (`--runner swiftpm`: Swift Testing's result file was incomplete, and the log did not name each failed test that
    /// it lost, #633). Which tests detected the mutant is then not known beyond those named. Absent otherwise.
    public var killedByIncomplete: Bool?
    public var durationSeconds: Double?
    public var attempts: Int
    /// Supplementary information (the cause of a RunnerError, the diagnostic of a CompileError, etc.).
    public var detail: String?
    /// `--select-tests reach`: the tests run for this mutant (`-only-testing` identifiers). nil if not narrowed.
    public var selectedTests: [String]?
    /// `--select-tests reach`: the tests that reached this switch in the baseline (`suite/test`; display names as is).
    public var coveredBy: [String]?
    /// `--shared-process`: true if the verdict comes from a process that ran several mutants, false if the mutant was run
    /// in a process of its own. nil when the option was not used.
    public var sharedProcess: Bool?
    /// `--shared-process`: true if the run that decided the verdict was in a process that the tool started itself,
    /// without `xcodebuild` (a survivor confirmed in a new process).
    public var directLaunch: Bool?
    /// With `--select-tests reach`: true if the verdict rests on the tests that reach the mutant alone, and the
    /// mutant was **not run against the whole selection**. Absent when the whole selection decided.
    /// - On a Survived (only with `--no-recheck-survivors`): a test that reads state left by a test that runs the
    ///   mutated code could still detect it.
    /// - On a Killed, Crash or Timeout (the normal case; not with `--confirm-kills full`): the suites that reach
    ///   the mutant failed, in a process of their own or in a shared process. A run of all tests gives the same
    ///   verdict unless another test leaves state that hides the mutant's effect from them.
    public var narrowedOnly: Bool?
    /// True when the verdict comes from a run of all selected tests that was stopped at its first failing test.
    public var stoppedAtFirstFailure: Bool?
    /// `--reuse`: true if the mutant was not run; the Killed of an earlier run was taken over because neither the
    /// product code nor a test that killed it changed. `killedBy` then names those tests.
    public var reused: Bool?
    /// CompileError only: true if the mutant was removed together with every other mutant of its declaration because
    /// the compiler reported an error in the declaration that is not on a mutated line. Such a mutant may well
    /// compile on its own; it was not examined.
    public var collateral: Bool?
    /// Survived only: whether the mutated expression ever had a different value from the original one while the tests
    /// ran (`InfectionObservation`). `notInfected`: the tests reach it, but never with an input for which the change
    /// matters. `infected`: the value changed and no test failed, so nothing checks what depends on it. Absent when
    /// it is not known (a statement, an expression with calls or other effects, a value that cannot be compared exactly, or
    /// `--no-record-infection`).
    public var infection: Infection?
    /// Survived and `infected` only: a test while which the mutated value was seen to differ from the original one,
    /// in the run that compared them (at most one; with `--select-tests reach` and xcodebuild). Absent when the trace of
    /// that run does not show it for certain (`InfectionWitness`). The test ran the mutated code with an input that
    /// changes the value; it is a place to look for the missing assertion, not proof that a result it checks changed.
    public var infectedBy: [String]?

    public enum Infection: String, Codable, Sendable {
        case infected
        case notInfected
    }

    /// Start of the `detail` of a CompileError that removed a whole declaration (`RunSession.analyzeCompileErrors`).
    /// Wording for people only: whether a mutant was removed with its declaration is `CompileAttribution`, never this text.
    public static let collateralDetailPrefix = "excluded with the other mutants of "
}

public struct RunWarning: Codable, Sendable, Equatable {
    public var kind: String
    public var message: String
    public var key: String?
    public var file: String?

    public init(kind: String, message: String, key: String? = nil, file: String? = nil) {
        self.kind = kind
        self.message = message
        self.key = key
        self.file = file
    }
}

public struct RunDurations: Codable, Sendable {
    public var generationSeconds: Double = 0
    public var copySeconds: Double = 0
    public var buildSeconds: Double = 0
    public var buildCount: Int = 0
    public var baselineSeconds: Double = 0
    public var finalBaselineSeconds: Double = 0
    /// Time of every run of a mutant, summed over workers and processes, also of runs that did not give the mutant its
    /// result: a narrowed run before a recheck or `--confirm-kills full`, a run in a shared process before a run alone or
    /// a confirmation, a confirmation in a new process that did not pass, a run deferred to the serial runs at the end.
    public var mutantSeconds: Double = 0
    public var executedMutants: Int = 0
    public var totalSeconds: Double = 0
    /// Wall-clock time of the mutant phase (with several workers or shared processes it is less than `mutantSeconds`).
    public var mutantPhaseSeconds: Double?
    /// Number of test destinations that ran mutants.
    public var workers: Int?
    /// `--shared-process`: number of processes, their total time, and how the mutants were settled.
    public var sharedProcess: SharedProcessStatistics?
    /// Where the time of the mutant phase and the final baseline went; nil when no mutant was run.
    public var breakdown: Breakdown?

    /// The parts of the mutant phase that are as long as runs of the tests, and what is left. The parts never add up to
    /// more than `totalSeconds` (the wall-clock time of the mutant phase and the final baseline): with several workers,
    /// a part of the mutant phase is its time summed over the workers divided by their number (`workers`).
    public struct Breakdown: Codable, Sendable, Equatable {
        /// The two runs without mutants at the start of shared processes (the processes that made them).
        public var startupRunSeconds: Double
        public var startupRunProcesses: Int
        /// Runs of a mutant by itself against all selected tests, other than rechecks: by reason, `launch` (a shared
        /// process found the switch evaluated before the tests started), `uneven` (evaluated unequally often in two runs),
        /// `allSuites` (the suites of the tests that reach it are all the suites, so narrowing to them is the whole
        /// selection), `unnarrowed` (the tests that reach it are not known for certain), `selection` (no narrowing asked for).
        public var wholeSelectionSeconds: Double
        public var wholeSelectionMutants: Int
        public var wholeSelectionReasons: [String: Int]
        /// Of those, the mutants whose verdict came from a run stopped at its first failing test (Killed).
        public var wholeSelectionStopped: Int = 0
        /// Of those, the ones that first ran the suites of tests that detected mutants of their declaration before
        /// (`--no-killer-suites-first` leaves that out), and how many of them those suites detected. The time of such a
        /// run is part of `wholeSelectionSeconds`.
        /// (Absent from reports of earlier versions.)
        public var firstRuns: Int? = nil
        public var firstRunDetected: Int? = nil
        /// With several test targets of one configuration, of the runs alone against all tests made one target after
        /// another (a process per target, stopped at the first target whose tests fail with the mutant evaluated there):
        /// the targets not launched because an earlier one detected the mutant, and the runs that gave no verdict and
        /// were made under `xcodebuild` instead, by reason (`no result`, `test count`, `unclear failure`,
        /// `not activated`). (Absent when there were none, and from reports of earlier versions.)
        public var unitLaunchesSkipped: Int? = nil
        public var unitFallbacks: [String: Int]? = nil
        /// Mutants whose result came from a run by itself (in a process of its own: under `xcodebuild` or the tool's
        /// driver) against all selected tests (also a recheck, a confirmation against all tests), or against the suites
        /// run first, that was not stopped at its first failing test, by the reason the run gave. Not counted: results
        /// from shared processes, from a new process started by the tool (`--launch-directly`), from narrowed tests
        /// (`MutantExecutor.FirstFailureSkip`): choices of the run (`runner`, only in the tool's own tests; `disabled`,
        /// `noSharedProcess`), `provisional`, `launchDirectlyUnits`, with several units against
        /// the whole selection (`configurations`, `unitOrder`, `unitsNotCounted`, `unitCountsDisagree`) or the suites
        /// run first (`configurations`, `suitesUnknown`, `suitesInSeveralUnits`, `suitesInNoUnit`, `unitNotCounted`,
        /// `suitesTestCount`), and the state of the run or the mutant (`sharedUnusable`, `recheck`, `confirmation`,
        /// `directUnusable`, `directLaunchFailed`, `randomOrder`), and `noAnswer` (the driver gave no answer, and the run
        /// was made again under `xcodebuild`). It only reports decisions; verdicts do not depend on
        /// it (#565). (Absent when there were none, and from reports of earlier versions.)
        public var firstFailureSkipped: [String: Int]? = nil
        /// Runs of a mutant by itself against its own narrowed tests (after a crash or a hang of a shared process,
        /// for a confirmation, or without shared processes), also those followed by a recheck or a deferral.
        public var ownTestsSeconds: Double
        public var ownTestsMutants: Int
        /// Runs of a mutant against all selected tests because it passed its narrowed tests, or for `--confirm-kills full`:
        /// by itself, or in a new process started by the tool.
        public var recheckSeconds: Double
        public var recheckMutants: Int
        /// Runs without mutants between mutants (`durations.confirmation.controlSeconds`).
        public var controlSeconds: Double
        public var finalBaselineSeconds: Double
        /// Shared processes that were lost to a crash or a hang.
        public var lostProcesses: Int
        /// The rest of the mutant phase and the final baseline: mutants inside shared processes, starting processes.
        public var otherSeconds: Double
        public var totalSeconds: Double
        /// Set when several workers ran side by side: the parts of that time are their time summed over the workers,
        /// divided by the time the workers were there for and multiplied by the time they ran side by side (with no
        /// worker dropped: divided by their number). What ran after them, alone, and the final baseline are not divided.
        public var workers: Int?

        private var phaseParts: [Double] { [startupRunSeconds, wholeSelectionSeconds, ownTestsSeconds, recheckSeconds, controlSeconds] }

        /// The breakdown from parts measured as times summed over the workers (`otherSeconds` and `totalSeconds` of
        /// `parts` are not read). `parallel`: the parts as they stood when the workers were done, how long they ran
        /// side by side and the time the workers were there for (workers × that time, less for workers that were
        /// dropped). Those parts become shares of the wall-clock time; the rest of each part is serial and is taken as
        /// measured. Either is scaled down further if it still adds up to more than its time, so that the parts never
        /// add up to more than `totalSeconds`; `otherSeconds` is what is left.
        public static func fitted(_ parts: Breakdown, phaseSeconds: Double, parallel: (parts: Breakdown, seconds: Double, workerSeconds: Double, workers: Int)? = nil) -> Breakdown {
            let phase = max(phaseSeconds, 0)
            let all = parts.phaseParts
            let side = parallel.map { $0.parts.phaseParts } ?? all
            let serial = zip(all, side).map { max($0 - $1, 0) }
            let sideWall = min(parallel.map { max($0.seconds, 0) } ?? phase, phase)
            var sideFactor = parallel.map { $0.workerSeconds > 0 ? sideWall / $0.workerSeconds : 0 } ?? 1
            let sideSum = side.reduce(0, +)
            if sideSum * sideFactor > sideWall, sideSum > 0 { sideFactor = sideWall / sideSum }
            let serialWall = max(phase - sideWall, 0)
            var serialFactor = 1.0
            let serialSum = serial.reduce(0, +)
            if serialSum > serialWall, serialSum > 0 { serialFactor = serialWall / serialSum }
            let values = zip(side, serial).map { $0 * sideFactor + $1 * serialFactor }
            var result = parts
            result.startupRunSeconds = values[0]
            result.wholeSelectionSeconds = values[1]
            result.ownTestsSeconds = values[2]
            result.recheckSeconds = values[3]
            result.controlSeconds = values[4]
            result.workers = (parallel?.workers ?? 1) > 1 ? parallel?.workers : nil
            result.totalSeconds = phase + parts.finalBaselineSeconds
            result.otherSeconds = max(result.totalSeconds - values.reduce(0, +) - parts.finalBaselineSeconds, 0)
            return result
        }

        /// What the runs one test target after another saved and where they went to `xcodebuild`, for `line`.
        var unitNote: String {
            var words: [String] = []
            if let skipped = unitLaunchesSkipped, skipped > 0 {
                words.append("\(skipped) test target launch\(skipped == 1 ? "" : "es") skipped after a detection in an earlier target")
            }
            if let fallbacks = unitFallbacks, !fallbacks.isEmpty {
                let total = fallbacks.values.reduce(0, +)
                let reasons = fallbacks.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }.map { "\($0.value) \($0.key)" }
                words.append("\(total) run\(total == 1 ? "" : "s") one target after another made again under xcodebuild (\(reasons.joined(separator: ", ")))")
            }
            return words.map { "; " + $0 }.joined()
        }

        /// Why mutants run alone against all tests (also rechecks, confirmations and the suites run first) were not
        /// stopped at their first failing test, for `line`, whatever the time of those runs; the run's own choices (the
        /// tool's stand-in runner, the option, no shared processes) need no explaining. Empty when there is nothing to say.
        var firstFailureNote: String {
            let skipped = (firstFailureSkipped ?? [:]).filter { !["runner", "disabled", "noSharedProcess"].contains($0.key) && $0.value > 0 }
            guard !skipped.isEmpty else { return "" }
            let total = skipped.values.reduce(0, +)
            let reasons = skipped.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }.map { "\($0.value) \($0.key)" }
            return "\(total) mutant\(total == 1 ? "" : "s") run alone not stopped at the first failing test (\(reasons.joined(separator: ", ")))"
        }

        /// The breakdown in one line, the largest parts first; parts of no time are left out.
        public var line: String {
            func time(_ seconds: Double) -> String {
                let total = Int(seconds.rounded())
                if total >= 3600 { return "\(total / 3600)h\(String(format: "%02d", (total % 3600) / 60))m" }
                if total >= 60 { return "\(total / 60)m\(String(format: "%02d", total % 60))s" }
                return "\(total)s"
            }
            // (Without narrowing, every mutant runs all tests: no reason to give)
            let reasons = wholeSelectionReasons.filter { $0.key != "selection" }.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }.map { key, count -> String in
                let words = ["launch": "evaluated before the tests", "uneven": "evaluated unequally often", "allSuites": "reached by every suite", "unnarrowed": "tests not known", "selection": "no narrowing"][key] ?? key
                return "\(count) \(words)"
            }
            var parts: [(Double, String)] = [
                (startupRunSeconds, "runs without mutants at the start of shared processes \(time(startupRunSeconds)) (\(startupRunProcesses))"),
                (wholeSelectionSeconds, "mutants run alone against all tests \(time(wholeSelectionSeconds)) (\(wholeSelectionMutants)\(reasons.isEmpty ? "" : ": " + reasons.joined(separator: ", "))\(wholeSelectionStopped > 0 ? "; \(wholeSelectionStopped) stopped at the first failing test" : "")\((firstRuns ?? 0) > 0 ? "; \(firstRuns ?? 0) ran first the suites that detected mutants of their declaration, which detected \(firstRunDetected ?? 0)" : "")\(unitNote))"),
                (ownTestsSeconds, "mutants run alone against their own tests \(time(ownTestsSeconds)) (\(ownTestsMutants)\(lostProcesses > 0 ? "; \(lostProcesses) shared process\(lostProcesses == 1 ? "" : "es") lost to crashes or hangs" : ""))"),
                (recheckSeconds, "rechecks against all tests \(time(recheckSeconds)) (\(recheckMutants))"),
                (controlSeconds, "runs without mutants between mutants \(time(controlSeconds))"),
                (finalBaselineSeconds, "final baseline \(time(finalBaselineSeconds))"),
            ].filter { $0.0 >= 0.5 }
            parts.sort { $0.0 > $1.0 }
            if otherSeconds >= 0.5 { parts.append((otherSeconds, "the rest \(time(otherSeconds)) (mutants in shared processes, starting processes)")) }
            let perWorker = workers.map { " (\($0) workers side by side: their time is divided among them)" } ?? ""
            let note = firstFailureNote
            return "time of the mutant phase and the final baseline \(time(totalSeconds))\(perWorker): " + parts.map(\.1).joined(separator: "; ")
                + (note.isEmpty ? "" : "; " + note)
        }
    }

    /// `--shared-process auto`: whether shared processes were used, and the numbers the choice rests on.
    public var sharedProcessChoice: SharedProcessChoice?

    /// `--launch-directly`: what preparing the tool's driver cost, and how the runs in processes started by the tool went.
    public var launchDirectly: LaunchDirectlyStatistics?

    /// `--remove-crash-reports`: how many crash reports of the run's own test hosts were moved, and how many were left.
    public var crashReportCleanup: String?

    public struct LaunchDirectlyStatistics: Codable, Sendable, Equatable {
        /// Compiling the driver once for the run.
        public var driverSeconds: Double = 0
        /// The run of the tests without mutants in a process started by the tool, compared with the baseline before
        /// any verdict is taken from such a process (summed across workers, nil when it was not reached).
        public var validationSeconds: Double?
        /// With several workers: runs of a mutant in a process started by the tool, by worker number ("1", "2", …).
        /// nil with one worker, and in reports written before workers could use the option.
        public var runsByWorker: [String: Int]?
        /// Runs of a mutant in a process started by the tool, and their total time (the ones that fell back included).
        public var runs: Int = 0
        public var runSeconds: Double = 0
        /// Of those, the ones that gave the verdict: every test passed (Survived), or a test failed (Killed).
        public var survived: Int = 0
        public var killed: Int = 0
        /// Runs that gave no clear answer and were made again under `xcodebuild`, by reason.
        public var fallbacks: [String: Int] = [:]
        /// Runs without mutants between mutants that ran in a process started by the tool.
        public var directControls: Int = 0
        /// Why the tool stopped starting test processes itself, or why it never started (nil while it did).
        public var unavailable: String?

        public init() {}

        /// Counts one run of a mutant on `worker` (its index; reported from 1).
        public mutating func countRun(worker: Int) {
            runsByWorker = (runsByWorker ?? [:]).merging([String(worker + 1): 1], uniquingKeysWith: +)
        }

        /// Adds what the mutant phase counted (`driverSeconds` and `unavailable` stay those of `self` unless `other` has one).
        public mutating func merge(_ other: LaunchDirectlyStatistics) {
            validationSeconds = validationSeconds ?? other.validationSeconds
            if let others = other.runsByWorker { runsByWorker = (runsByWorker ?? [:]).merging(others, uniquingKeysWith: +) }
            runs += other.runs
            runSeconds += other.runSeconds
            survived += other.survived
            killed += other.killed
            fallbacks.merge(other.fallbacks, uniquingKeysWith: +)
            directControls += other.directControls
            unavailable = unavailable ?? other.unavailable
        }
    }

    /// What `--confirm-kills` cost: the runs added to tell a mutant's doing from state left by earlier runs.
    public var confirmation: ConfirmationStatistics?

    public struct ConfirmationStatistics: Codable, Sendable {
        public var mode: String
        /// Runs of the tests without mutants between mutants (after a run that did not pass), and their total time.
        public var controlRuns: Int
        public var controlSeconds: Double
        /// Mutants run a second time right after the tests had passed without mutants (`--confirm-kills all`).
        public var repeatedRuns: Int
        /// Of those, the ones that passed the second time (reported as Survived, with an `unconfirmedKill` warning).
        public var notConfirmed: Int
        /// Detected mutants that were run again alone at the end because workers ran side by side.
        public var runAgainAlone: Int
        /// With `--select-tests reach` (unless `--no-recheck-survivors`): mutants that survived the tests that reach them and were run against the whole
        /// selection, and how many of them it detected.
        public var recheckedSurvivors: Int?
        public var recheckedDetected: Int?
        /// `--confirm-kills full`: mutants that their narrowed tests detected and that were run against the whole
        /// selection, and how many of them passed there (reported as Survived).
        public var detectionsRunAgainstAll: Int?
        public var detectionsNotConfirmedByAll: Int?
        /// `--confirm-kills restore`: runs without mutants that putting back the snapshot replaced, and the times it
        /// could not and the tests were run instead (the reasons are in the warning `restoreFellBack`).
        public var restoredStates: Int?
        public var restoreFallbacks: Int?
    }

    /// The choice of `--shared-process auto` (`SharedProcessChoice.decide`).
    public struct SharedProcessChoice: Codable, Sendable, Equatable {
        /// True: the mutants were run in shared processes.
        public var used: Bool
        /// Mutants that were to be run.
        public var mutants: Int
        /// What one launch of the test host costs outside the tests, from the baseline.
        public var launchSeconds: Double
        /// What the tests of the first run without mutants at the start of a shared process take, from the baseline.
        public var startupRunSeconds: Double
        /// The same for the second run, when it runs only the suites of the mutants (`--select-tests reach`).
        public var secondRunSeconds: Double?
        /// Units (test-plan configuration × unit-test target): each needs a start of its own.
        public var units: Int
        /// The choice and its reason in one sentence.
        public var reason: String
        /// True: `startupRunSeconds` and `secondRunSeconds` are sums over the units: each unit's own target's tests
        /// (`SharedProcessChoice.unitStarts`), or, without suite times, the baseline's tests of all units together.
        /// Nil: each unit was charged the whole selection (one unit, a choice written by an earlier version, or
        /// suite times that could not be put in the units' targets).
        public var perUnit: Bool?
        /// With an earlier report (`--baseline-report`): how many of the mutants it expects to be detected, added over
        /// their chances (`SharedProcessChoice.EarlierVerdicts`). Nil: the choice did not count detections.
        public var expectedDetections: Double?
        /// With `expectedDetections`: what shared processes were expected to save on the mutants, against the start
        /// (`SharedProcessChoice.decide(costs:earlier:trustSurvivors:source:)`).
        public var savingSeconds: Double?

        public init(used: Bool, mutants: Int, launchSeconds: Double, startupRunSeconds: Double, secondRunSeconds: Double?, units: Int, reason: String, perUnit: Bool? = nil) {
            self.used = used
            self.mutants = mutants
            self.launchSeconds = launchSeconds
            self.startupRunSeconds = startupRunSeconds
            self.secondRunSeconds = secondRunSeconds
            self.units = units
            self.reason = reason
            self.perUnit = perUnit
        }
    }

    public struct SharedProcessStatistics: Codable, Sendable {
        public var processes: Int
        public var seconds: Double
        /// Mutants whose verdict came from a shared process with the mutant detected (Killed or Crash, final). A detection
        /// there that is then run against the whole selection (`--confirm-kills full`) is counted where its verdict
        /// comes from.
        public var killed: Int
        /// Runs in a shared process in which the mutant's tests passed (a mutant at most once). Each is confirmed in a new
        /// process started by the tool, run against the whole selection or run alone, unless survivors are trusted.
        public var passed: Int
        /// Runs of a mutant in a process of its own (the confirmations of `passed` under `xcodebuild` included), also
        /// those that did not give the mutant its result: a narrowed run before a recheck, a run deferred to the serial
        /// runs at the end. Repeats inside one run (after a run without result, after a run without mutants, of the
        /// suites run first) are part of it.
        public var alone: Int
        public var trustedSurvivors: Bool
        /// Units (test-plan configuration × test target) that each shared process round covers.
        public var units: Int?
        /// Shared processes started by the tool itself, without `xcodebuild`.
        public var directProcesses: Int?
        /// Mutants that passed in the shared processes and were confirmed in a new process started by the tool
        /// (not counted in `alone`).
        public var confirmedDirectly: Int?
        /// Mutants run alone while shared processes were paused because crashes and hangs outnumbered kills.
        public var pausedAlone: Int?
        /// Shared processes that did not repeat the two runs without mutants of the first process of their unit.
        public var withoutStartupRuns: Int?
        /// Shared processes whose second run without mutants at the start ran only the suites of their mutants
        /// (`--select-tests reach`, unless `--no-narrow-gate`).
        public var narrowedStartupRuns: Int?
        /// Mutants whose tests did not end in time in a shared process, directly after the same tests had passed
        /// there without mutants (Timeout, final).
        public var timedOut: Int?
        /// Of `killed`: mutants that one unit could not run in its shared process (their switch is evaluated there
        /// before the tests start, or unequally often in two runs without mutants) and that another unit detected.
        /// Without that detection they would have been run alone against all tests.
        public var killedInsteadOfAlone: Int?
        /// Of `killed`: mutants that a unit paused because of crashes and hangs did not run and that another unit
        /// detected while it was paused. Without that detection they would have run alone.
        public var killedWhilePaused: Int?
    }

    public var averageMutantSeconds: Double? {
        // Wall-clock time per mutant when it is known: with shared processes and several workers that is what the run cost
        executedMutants == 0 ? nil : (mutantPhaseSeconds ?? mutantSeconds) / Double(executedMutants)
    }
}

/// The result of one `run`. The JSON report writes this out as is.
public struct RunReport: Codable, Sendable {
    /// 2: (added `tool`, `startedAt`, `finishedAt`, `commit`, `reachedScore`, `fileScores`, `excluded`, `interrupted`)
    public var version = 2
    public var tool = Tool()
    /// Start and end date-times of the run (ISO 8601).
    public var startedAt: String = ""
    public var finishedAt: String = ""
    /// The HEAD commit of the target repository and whether there were uncommitted changes. nil if not under git.
    public var commit: Commit?
    /// true: the bodies of `@inlinable` declarations were mutated (absent from the reports of earlier versions, which
    /// left them out; `Gate.earlierLeftOutInlinableBodies`). A merge keeps it only when every shard has it.
    public var inlinableBodies: Bool?
    /// Whether the run was cut short by an interrupt (Ctrl-C). When true, `results` contains only what had finished by then.
    public var interrupted = false
    /// true when it was `--time-limit` that cut the run short (then `interrupted` is true as well). Absent otherwise.
    /// In a report of `merge`, the two flags give the one cause of the merged run (`ShardMerge.End`): `interrupted`
    /// alone when any shard was interrupted by a signal, both when none was and a shard reached its time limit.
    public var timeLimitReached: Bool?
    /// true when `--stop-when-gate-decided` cut the run short because the gates' result could no longer change
    /// (then `interrupted` is true as well, and `pendingKeys` lists what was not run). Absent otherwise.
    public var gateDecidedEarly: Bool?
    /// With `gateDecidedEarly`: how the result was decided ("fails: …" or "passes: …").
    public var gateDecision: String?
    /// The check that the run was stopped in after its last mutant (`interrupted` is true, and `pendingKeys` may be
    /// empty): `settlingDestinations` or `finalBaseline`. Absent otherwise.
    public var stoppedCheck: String?
    /// With `--resume`: the destinations (by worker) of the earlier run whose check for state left by earlier runs was
    /// stopped and cannot be repeated, so the results of that run on them stand without it. Absent otherwise.
    public var checksNotRepeated: [String]?
    /// Whether the run ends with `ExitCodes.interrupted` after its reports are written. A run that `--time-limit` cut
    /// short ends like a run that finished (the limit is a budget, not a failure), and so does a run cut short because
    /// the gates' result was decided: it ends with that result.
    public var endsAsInterrupted: Bool { interrupted && timeLimitReached != true && gateDecidedEarly != true }
    /// The run options that came from the config file: the file, the profile, each key with its value and where it came
    /// from (`config` for its `run` object, `profile <name>`), and the keys that the command line replaced. Values that
    /// came from neither the command line nor the file are in `defaults`. Absent when there is none of these.
    public var settings: Settings?
    public struct Settings: Codable, Sendable, Equatable {
        public var file: String?
        public var profile: String?
        public var fromFile: [String: Setting]
        public var overriddenByCommandLine: [String]
        /// Values that came from neither the command line nor the file, with where they came from (the default
        /// destination of the GitHub Action). Absent when there is none.
        public var defaults: [String: Setting]?
        public struct Setting: Codable, Sendable, Equatable {
            public var value: String
            public var source: String
            public init(value: String, source: String) {
                self.value = value
                self.source = source
            }
        }
        public init(file: String?, profile: String?, fromFile: [String: Setting], overriddenByCommandLine: [String],
                    defaults: [String: Setting]? = nil) {
            self.file = file
            self.profile = profile
            self.fromFile = fromFile
            self.overriddenByCommandLine = overriddenByCommandLine
            self.defaults = defaults
        }
    }
    /// What `show` and `run --only` need to find this run's mutants again and to build and test as it did. Absent in
    /// reports of earlier versions, and in a merged report whose shards were started with different arguments.
    public var reproduction: Reproduction?
    /// `--history`: the change of the score since the last comparable run in the history file. Absent otherwise.
    public var scoreChange: ScoreHistory.Change?
    /// `--max-mutants`: present when fewer mutants were examined than the selection holds.
    public var sampling: Sampling?
    /// `--shard k/n`: this run's share of the mutants. Absent in a run without it and in a merged report.
    public var shard: Shard?
    /// `merge`: the number of shards that this report combines. Absent otherwise.
    public var mergedShards: Int?

    /// `--shard k/n`: which share of the mutants a run examined.
    public struct Shard: Codable, Sendable, Equatable {
        /// k, from 1.
        public var index: Int
        /// n.
        public var count: Int
        /// The number of mutants of the selection before it was split (after `--only` and `--max-mutants`).
        public var candidates: Int
        /// SHA-256 of the sorted keys of those mutants, one per line: `merge` checks that the shards together hold
        /// exactly these mutants.
        public var candidatesDigest: String
    }
    /// Stable keys of the mutants not run because of the interrupt or the time limit.
    public var pendingKeys: [String] = []
    /// Number of results carried over from the previous record with `--resume`.
    public var resumedCount = 0
    /// `--reuse`: number of results taken over from earlier runs without running the mutant (all of them Killed), and
    /// when none was, the reason.
    public var reuse: ReuseSummary?

    public struct Sampling: Codable, Sendable {
        /// The value of `--max-mutants`: the number of mutants in `results`.
        public var limit: Int
        /// The number of mutants that the selection (files, `--since`, `--only`) holds.
        public var candidates: Int
        /// Stable keys of the mutants that were left out. A report with a sample can serve as `--baseline-report`
        /// because of this list: what was left out is known not to be known, instead of looking like a mutant that
        /// did not exist.
        public var omittedKeys: [String] = []
    }

    public struct ReuseSummary: Codable, Sendable {
        public var reusedCount: Int
        /// Why nothing was reused (the tool, the options or the product code changed; no earlier results).
        public var refusal: String?
        /// Number of Killed results stored for later runs.
        public var storedCount: Int
    }
    /// Files excluded from the targets (default exclusions and the config's `exclude`). `counts` is the number per reason;
    /// `files` lists those other than test files (with `--since`, only those in the diff).
    public var excluded = Excluded()
    /// The mutated files that lie in the sources of a macro target of a Swift package, with the target's name
    /// (`MacroTargets`). Their mutants take effect only in tests that run the macro implementation in the test process
    /// (macro-expansion tests), not in the compiler's expansions of the code under test. Absent when there is none.
    public var macroTargetFiles: [String: String]?
    /// Files were given on the command line (also with `--since`, whose scope is then `diff`): their mutants were not
    /// chosen by the default selection. Written by every run; absent in a report of `merge` and of earlier versions.
    public var filesGiven: Bool?
    /// `--retry-unresolved`: what became of each gap of the earlier report. Absent in other runs.
    public var retry: RetryUnresolved.Summary?

    public struct Tool: Codable, Sendable {
        public var name = ToolInfo.name
        public var version = ToolInfo.version
    }

    public struct Commit: Codable, Sendable {
        public var sha: String
        public var dirty: Bool
        /// True when the config file that the run read (or another config file at the root) had uncommitted changes,
        /// which `dirty` does not count: a checkout of the commit does not have the options the run read.
        public var configChanged: Bool?

        public init(sha: String, dirty: Bool, configChanged: Bool? = nil) {
            self.sha = sha
            self.dirty = dirty
            self.configChanged = configChanged
        }
    }

    public struct Excluded: Codable, Sendable {
        public var counts: [String: Int] = [:]
        public var files: [ExcludedFile] = []
        public init() {}
    }

    /// Per-file totals.
    public struct FileScore: Codable, Sendable {
        public var file: String
        public var detected: Int
        public var survived: Int
        public var notReached: Int
        /// detected / (detected + Survived + NotReached)
        public var score: Double?
        /// detected / (detected + Survived)
        public var reachedScore: Double?
        /// The macro target that the file belongs to (`macroTargetFiles`). Absent for other files.
        public var macroTarget: String? = nil
    }

    /// `all` (everything) / `diff` (narrowed with `--since`) / `only` (specified with `--only`)
    public var scope: String
    public var root: String
    public var files: [String]
    public var skippedFiles: [String: String]
    public var baseline: Baseline?
    public var durations: RunDurations
    public var results: [MutantResult]
    public var ignored: [IgnoredMutant]
    public var warnings: [RunWarning]
    /// Which tests were run.
    public var testSelection: TestSelection?
    /// Among the accepted mutants, those that are now detected and those that no longer exist.
    public var acceptance: Acceptance?
    /// The settings that decide which mutants exist (`GeneratorOptions.settingsDescription`): operators, arid calls,
    /// excluded declarations and switches per expression, from the command line and the config file together, and the
    /// platform of the destination.
    public var generator: [String]? = nil
    /// At most one next step about the run's time, from what it measured (`NextStep`). Absent when the run gives no
    /// evidence worth acting on, and in reports of `merge` and of earlier versions.
    public var nextStep: NextStep?

    public struct TestSelection: Codable, Sendable {
        /// `auto` (searched for the tests corresponding to the changed files) / `reach` (ran, for each mutant, only the suites of the
        /// tests that reached it in the baseline) / `manual` (--only-testing) / `all`
        public var mode: String
        /// `reach`: the number of mutants run with narrowed tests, and the number run with everything because they could not be narrowed.
        public var narrowedMutants: Int?
        public var unnarrowedMutants: Int?
        /// `reach`: of `unnarrowedMutants`, those that could not be narrowed because the suites of the tests that reach
        /// them are all the suites of the selection (the tests that reach them are known: `coveredBy` in `results`).
        public var allSuitesMutants: Int?
        /// `reach`: whether a mutant that survived its narrowed tests was run against the whole selection before it was
        /// reported (the default; false with `--no-recheck-survivors`).
        public var recheckSurvivors: Bool?
        /// `reach`: the number of Survived results that rest on the narrowed tests alone (`narrowedOnly` in `results`).
        /// 0 unless `--no-recheck-survivors`.
        public var survivedNarrowedOnly: Int?
        /// `reach`: the number of detected mutants (Killed, Crash, Timeout) whose verdict rests on their narrowed
        /// tests alone (`narrowedOnly` in `results`). 0 with `--confirm-kills full`.
        public var detectedNarrowedOnly: Int?
        /// `reach`: how many of `detectedNarrowedOnly` were detected inside a shared process (`--shared-process`).
        /// There the whole selection had run in the same process before the mutant's narrowed tests, so the state
        /// that the other suites leave was present; the rest were detected by their narrowed tests in a process of
        /// their own, where it was not.
        public var detectedNarrowedOnlyShared: Int?
        /// Whether `auto` found no corresponding tests and fell back to all tests (or --only-testing).
        public var fallback: Bool
        public var onlyTesting: [String]
        /// Tests left out with `--skip-testing`.
        public var skipTesting: [String]?
        public var matches: [TestSelector.Match]
        /// `auto`: the mutated files for which no test file was found (their mutants ran against the tests found for the other files).
        public var unmatchedFiles: [String]?
        /// `impact`: the map's commit, the files changed since, how many suites were chosen (nil: the whole selection
        /// ran), suites that the map did not know, and why the whole selection ran.
        public var impact: Impact?
        /// true: this run could not record which tests execute each mutant, because `--select-tests reach` is not
        /// available where it ran (Linux). Absent otherwise.
        public var reachUnavailable: Bool?
        /// `merge` of shards run with `--select-tests auto` that chose other tests: each shard chose them for the files
        /// of its own mutants, and a mutant was run against those of its shard only. `onlyTesting` joins them (it is
        /// not what every mutant was run against). Absent otherwise.
        public var chosenPerShard: Bool?
        /// The tests, as the reports name them: what `onlyTesting` and `skipTesting` say, or for `chosenPerShard` that
        /// each mutant's shard chose them.
        var testsDescription: String {
            let skipped = (skipTesting ?? []).isEmpty ? "" : " except " + (skipTesting ?? []).joined(separator: ", ")
            if chosenPerShard == true { return "the tests that --select-tests auto chose in each mutant's shard" + skipped }
            return (onlyTesting.isEmpty ? "all tests" : onlyTesting.joined(separator: ", ")) + skipped
        }
        public struct Impact: Codable, Sendable {
            public var commit: String
            public var changedFiles: [String]
            public var suites: Int?
            public var newSuites: [String]?
            public var fallbackReasons: [String]?
        }
    }

    public struct Acceptance: Codable, Sendable {
        public var killed: [String]
        public var stale: [String]
    }

    public struct Baseline: Codable, Sendable {
        public var durationSeconds: Double
        public var testCount: Int
        public var passedTests: Int?
        public var skippedTests: Int?
        public var reachedCount: Int
        public var timeoutSeconds: Double
    }

    public var counts: [String: Int] {
        var counts: [String: Int] = [:]
        for r in results { counts[r.status.rawValue, default: 0] += 1 }
        if !ignored.isEmpty { counts["Ignored"] = ignored.count }
        return counts
    }

    /// Overall detection rate: detected / (detected + Survived + NotReached). nil if there are no targets.
    public var score: Double? { Self.score(results, reachedOnly: false) }

    /// Detection rate among reached mutants: detected / (detected + Survived). How effective the asserts are for the code the tests execute.
    /// The difference from `score` is the share of "code the tests do not execute (NotReached)".
    public var reachedScore: Double? { Self.score(results, reachedOnly: true) }

    /// For a sample (`--max-mutants`): the range in which the score of the whole selection lies with 95 % confidence.
    /// nil for a run that is not a sample, and for a sample that was cut short (its mutants are no longer the sample).
    public var scoreInterval: ScoreInterval? {
        guard let sampling, !interrupted, pendingKeys.isEmpty, !results.isEmpty else { return nil }
        let detected = results.filter { $0.status.isDetected }.count
        let judged = detected + results.filter { $0.status.isUndetected }.count
        // The mutants of the selection that would have a verdict, estimated from the share in the sample
        let population = Double(sampling.candidates) * Double(judged) / Double(results.count)
        return ScoreInterval.wilson(detected: detected, judged: judged, population: population)
    }

    /// A 95 % interval for a score estimated from a sample.
    public struct ScoreInterval: Codable, Sendable, Equatable {
        public var low: Double
        public var high: Double
        /// 0.95.
        public var confidence: Double

        /// The Wilson score interval, with the finite population correction: the sample is drawn without replacement
        /// from `population` mutants. The sample is spread over the files in proportion to their mutants
        /// (`MutantSample`), which makes the score vary less than in a simple random sample; the interval is that of a
        /// simple random sample, so it is not narrower than it should be. nil without a judged mutant.
        public static func wilson(detected: Int, judged: Int, population: Double) -> ScoreInterval? {
            guard judged > 0 else { return nil }
            let n = Double(judged), p = Double(detected) / n, z = 1.959964
            let correction = population > n ? (population - n) / max(population - 1, 1) : 0
            guard correction > 0 else { return ScoreInterval(low: p, high: p, confidence: 0.95) }
            let effective = n / correction
            let denominator = 1 + z * z / effective
            let center = (p + z * z / (2 * effective)) / denominator
            let half = z * (p * (1 - p) / effective + z * z / (4 * effective * effective)).squareRoot() / denominator
            return ScoreInterval(low: max(0, center - half), high: min(1, center + half), confidence: 0.95)
        }
    }

    /// A declaration (function, initializer, accessor, property, subscript) with undetected mutants that the tests reach.
    ///
    /// `pseudoTested`: none of its mutants that were evaluated was detected, although the tests reach at least two of
    /// them; the tests run this code and check nothing that these mutants change. `partiallyTested`: some were detected, some survived.
    /// Both cover only the mutants of this run: with `--since`, `--only`, `--max-mutants` or an interrupted run, a mutant
    /// that was not run could be detected (`RunReport.declarationsIncomplete`).
    public struct DeclarationSummary: Codable, Sendable, Equatable {
        public var file: String
        /// The declaration's name as in the mutants' `enclosingDecl` (overloads share it; `lines` tells them apart).
        public var declaration: String
        public var lines: LineSpan
        /// `pseudoTested` or `partiallyTested`.
        public var kind: String
        public var detected: Int
        public var survived: Int
        public var notReached: Int
        /// CompileError, RunnerError, NotActivated: no verdict.
        public var notEvaluated: Int
    }

    /// The Survived mutants that a declaration needs, with none detected, to be called pseudo-tested.
    static let minimumPseudoTestedSurvivors = 2

    /// Declarations with Survived mutants: those with none detected first, then by the number of survivors. A
    /// declaration with one Survived mutant and none detected is not listed (`minimumPseudoTestedSurvivors`).
    /// Accepted mutants are left out. Grouped by file, name and line range, so that overloads stay apart.
    public var declarationSummaries: [DeclarationSummary] {
        var order: [String] = []
        var groups: [String: [MutantResult]] = [:]
        for r in results where r.status != .accepted {
            let m = r.mutant
            let id = "\(m.file)\u{0}\(m.scope.id)\u{0}\(m.scope.lines.start)\u{0}\(m.scope.lines.end)"
            if groups[id] == nil { order.append(id) }
            groups[id, default: []].append(r)
        }
        let summaries: [DeclarationSummary] = order.compactMap { id in
            let rs = groups[id] ?? []
            let survived = rs.filter { $0.status == .survived }.count
            guard survived > 0, let m = rs.first?.mutant else { return nil }
            let detected = rs.filter { $0.status.isDetected }.count
            // One surviving mutant and nothing detected is one gap, not evidence that the tests check nothing in the
            // declaration: such a declaration is left to the list of mutants
            if detected == 0, survived < Self.minimumPseudoTestedSurvivors { return nil }
            return DeclarationSummary(file: m.file, declaration: m.scope.id, lines: m.scope.lines,
                                      kind: detected == 0 ? "pseudoTested" : "partiallyTested", detected: detected, survived: survived,
                                      notReached: rs.filter { $0.status == .notReached }.count,
                                      notEvaluated: rs.filter { [.compileError, .runnerError, .notActivated].contains($0.status) }.count)
        }
        return summaries.sorted { a, b in
            if (a.kind == "pseudoTested") != (b.kind == "pseudoTested") { return a.kind == "pseudoTested" }
            if a.survived != b.survived { return a.survived > b.survived }
            if a.file != b.file { return a.file < b.file }
            return a.lines.start < b.lines.start
        }
    }

    /// Whether the declarations' mutants may not all have been run: a diff, `--only`, a sample, or an interrupted run.
    public var declarationsIncomplete: Bool {
        scope == "diff" || scope == "only" || scope == "retry" || sampling != nil || interrupted
    }

    static func score(_ results: [MutantResult], reachedOnly: Bool) -> Double? {
        // The score that the gates judge counts as `--stop-when-gate-decided` does (an accepted mutant is Accepted here)
        if !reachedOnly { return Gate.Tally(results, accepted: []).score }
        let detected = results.filter { $0.status.isDetected }.count
        let undetected = results.filter { reachedOnly ? $0.status == .survived : $0.status.isUndetected }.count
        return detected + undetected == 0 ? nil : Double(detected) / Double(detected + undetected)
    }

    public var fileScores: [FileScore] {
        var order: [String] = []
        var byFile: [String: [MutantResult]] = [:]
        for r in results {
            if byFile[r.mutant.file] == nil { order.append(r.mutant.file) }
            byFile[r.mutant.file, default: []].append(r)
        }
        return order.sorted().map { file in
            let rs = byFile[file] ?? []
            return FileScore(file: file, detected: rs.filter { $0.status.isDetected }.count,
                             survived: rs.filter { $0.status == .survived }.count,
                             notReached: rs.filter { $0.status == .notReached }.count,
                             score: Self.score(rs, reachedOnly: false), reachedScore: Self.score(rs, reachedOnly: true),
                             macroTarget: macroTargetFiles?[file])
        }
    }

    /// Number of excluded candidates per reason.
    public var ignoredByReason: [String: Int] {
        var counts: [String: Int] = [:]
        for i in ignored { counts[i.reason.rawValue, default: 0] += 1 }
        return counts
    }

    /// Why a run that ended normally evaluated no mutation, for the reports; nil when mutants ran or are pending, and
    /// for one shard (whose share of the mutants can be empty while the selection is not).
    /// "0 mutants" with nothing survived reads like a pass: every candidate ignored (the reasons with their counts,
    /// and where to look further) is told apart from a diff or files with nothing to mutate, and from files that could
    /// not be mutated (of which nothing is known).
    public var noMutantsNote: String? {
        guard results.isEmpty, pendingKeys.isEmpty, !interrupted, shard == nil else { return nil }
        // --retry-unresolved: the files may hold mutants, only none with the keys of the earlier gaps
        if let retry {
            guard retry.gaps > 0 else { return "No mutation was evaluated: the earlier report holds no Survived or NotReached mutant to recheck." }
            let skipped = skippedFiles.isEmpty ? "" : "; \(skippedFiles.count) file\(skippedFiles.count == 1 ? "" : "s") could not be mutated (\(skippedFiles.sorted { $0.key < $1.key }.prefix(3).map { "\($0.key): \($0.value)" }.joined(separator: "; "))\(skippedFiles.count > 3 ? "; and \(skippedFiles.count - 3) more" : ""))"
            return "No mutation was evaluated: none of the \(retry.gaps) gaps of the earlier report got a result in this run (the reason for each is under the recheck)\(skipped)."
        }
        let diff = scope == "diff"
        var parts: [String] = []
        if !skippedFiles.isEmpty {
            let named = skippedFiles.sorted { $0.key < $1.key }
            parts.append("\(named.count) file\(named.count == 1 ? "" : "s") could not be mutated (\(named.prefix(3).map { "\($0.key): \($0.value)" }.joined(separator: "; "))\(named.count > 3 ? "; and \(named.count - 3) more" : ""))")
        }
        if !ignored.isEmpty {
            let reasons = ignoredByReason.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }
            let leading = reasons.prefix(3).map { "\($0.key) \($0.value)" }.joined(separator: ", ") + (reasons.count > 3 ? ", …" : "")
            let place = diff ? "on the changed lines" : skippedFiles.isEmpty ? "in the selected files" : "in the other files"
            parts.append("all \(ignored.count) candidate\(ignored.count == 1 ? "" : "s") \(place) \(ignored.count == 1 ? "was" : "were") ignored (\(leading))")
        }
        guard !parts.isEmpty else {
            if diff {
                return files.isEmpty
                    ? "No mutation was evaluated: the diff selected no Swift file to mutate."
                    : "No mutation was evaluated: the changed lines of \(files.count) file\(files.count == 1 ? "" : "s") hold no place to mutate."
            }
            return "No mutation was evaluated: \(files.isEmpty ? "no Swift file was selected" : "the selected files hold no place to mutate")."
        }
        var text = "No mutation was evaluated: " + parts.joined(separator: ", and ") + "."
        if !ignored.isEmpty {
            let named = Set(ignored.map(\.file)).sorted()
            // The files are relative to the root; `list` reads its file arguments relative to where it is started,
            // which is where the run was started: through the run's --root as given, or up from its directory
            let arguments = reproduction?.mutantArguments ?? []
            let place: String = {
                if let index = arguments.firstIndex(of: "--root"), index + 1 < arguments.count { return arguments[index + 1] + "/" }
                guard let directory = reproduction?.directory, !directory.isEmpty else { return "" }
                return String(repeating: "../", count: directory.split(separator: "/").count)
            }()
            let command = ShellWord.command([ToolInfo.name, "list", "--show-ignored"] + arguments + named.prefix(3).map { place + $0 })
            text += " \(ReproductionText.inlineCode(command))\(named.count > 3 ? " (and \(named.count - 3) more file\(named.count == 4 ? "" : "s"))" : "") lists each \(diff ? "candidate of the whole file" : "candidate") with its reason\(place.isEmpty ? "" : ", run from the directory the run was started in")\(diff ? " (add the run's --since to keep to the changed lines)" : "")"
            // `list` does not know the run's destination, and so not which `#if` branches are inactive there
            if ignoredByReason["inactive-if-config"] != nil {
                text += " (it does not know the destination, and shows the candidates ignored as inactive-if-config as mutants)"
            }
            text += "; to evaluate mutants, choose a broader scope (more files, or files with more of their own logic)."
        }
        return text
    }

    /// Number of mutants that could not be evaluated (RunnerError, NotActivated).
    public var unevaluatedCount: Int { results.filter { $0.status == .runnerError || $0.status == .notActivated }.count }

    /// What every report says beside its score when mutants got no verdict: the score is made of the mutants that
    /// were judged, and a run in which the destination stopped working after a few mutants would otherwise show the
    /// score of those few (100 % has been seen, with a fifth of the mutants not run). nil if every mutant was judged.
    public var notRunNote: String? {
        let count = unevaluatedCount
        guard count > 0 else { return nil }
        let runnerErrors = results.filter { $0.status == .runnerError }.count
        let kinds = [runnerErrors > 0 ? "RunnerError \(runnerErrors)" : nil, count > runnerErrors ? "NotActivated \(count - runnerErrors)" : nil].compactMap { $0 }.joined(separator: ", ")
        let dropped = warnings.contains { $0.kind == "workerDropped" } ? "; see the workerDropped warning" : ""
        return "\(count) of \(results.count) mutants could not be run and are not in the score (\(kinds)\(dropped)). The score covers only the mutants that were judged"
    }

    /// Number of mutants removed with others (their whole declaration, or every mutant of their line) because the
    /// instrumented code did not compile there, without being shown not to compile themselves.
    public var collateralCount: Int { results.filter { $0.status == .compileError && $0.collateral == true }.count }

    /// What was asked for and could not be examined, one line per kind; empty if everything was. A gate does not pass
    /// while this is not empty (exit status 7): the run says nothing about these. The texts of [unexaminedFacts].
    public var unexamined: [String] { unexaminedFacts.map(\.message) }

    /// What was asked for and could not be examined, as typed facts, in the order of [unexamined]: the one list that
    /// the gate, the agent report, SARIF and the score history read, each with its own policy on top (#652).
    var unexaminedFacts: [Unexamined] {
        var facts: [Unexamined] = []
        if unevaluatedCount > 0 { facts.append(.unevaluated(unevaluatedCount)) }
        if collateralCount > 0 {
            let declarations = Set(results.filter { $0.status == .compileError && $0.collateral == true }.map { "\($0.mutant.file): \($0.mutant.enclosingDecl)" }).sorted()
            facts.append(.collateral(collateralCount, declarations: declarations))
        }
        if !skippedFiles.isEmpty { facts.append(.skippedFiles(skippedFiles.sorted { $0.key < $1.key }.map { "\($0.key) (\($0.value))" })) }
        if timeLimitReached == true, !pendingKeys.isEmpty { facts.append(.notRunBeforeTimeLimit(pendingKeys.count)) }
        // Every mutant has a result, but the check that would have said whether state left by earlier runs affected them
        // was not completed: the results are not yet those of a whole run (#474)
        if timeLimitReached == true, pendingKeys.isEmpty, let stoppedCheck { facts.append(.checkStoppedByTimeLimit(stoppedCheck)) }
        if let checksNotRepeated, !checksNotRepeated.isEmpty { facts.append(.checksNotRepeated(checksNotRepeated)) }
        let unknownKeys = warnings.filter { $0.kind == "unknownKey" }.count
        if unknownKeys > 0 { facts.append(.unknownKeys(unknownKeys)) }
        return facts
    }

    /// One kind of thing that a run was asked to examine and could not ([unexaminedFacts]).
    enum Unexamined: Equatable, Sendable {
        /// Mutants without a verdict (RunnerError, NotActivated).
        case unevaluated(Int)
        /// Mutants removed with their whole declaration or line, and those declarations.
        case collateral(Int, declarations: [String])
        /// Files that could not be mutated, each with why.
        case skippedFiles([String])
        /// Mutants not run before `--time-limit`.
        case notRunBeforeTimeLimit(Int)
        /// The check for state left by earlier runs that `--time-limit` stopped (its phase).
        case checkStoppedByTimeLimit(String)
        /// The places whose check for state left by earlier runs was stopped in the run that `--resume` continued (#491).
        case checksNotRepeated([String])
        /// Keys given with `--only` that name no mutant.
        case unknownKeys(Int)

        var message: String {
            switch self {
            case let .unevaluated(count): return "\(count) mutants could not be evaluated (RunnerError / NotActivated)"
            case let .collateral(count, declarations):
                return "\(count) mutants were removed with their whole declaration or line because the instrumented code does not compile there (\(declarations.prefix(3).joined(separator: "; "))\(declarations.count > 3 ? "; …" : ""))"
            case let .skippedFiles(files): return "\(files.count) files could not be mutated: \(files.prefix(5).joined(separator: ", "))\(files.count > 5 ? ", …" : "")"
            case let .notRunBeforeTimeLimit(count): return "\(count) mutants were not run before the time limit (--time-limit)"
            case let .checkStoppedByTimeLimit(phase):
                return "the check for state left by earlier runs (\(phase == RunEnd.Phase.finalBaseline.rawValue ? "the final baseline" : "settling the destinations")) was not completed before the time limit (--time-limit)"
            case let .checksNotRepeated(places):
                return "the check for state left by earlier runs on \(places.joined(separator: ", ")) was stopped in the run that --resume continued and cannot be repeated; run again without --resume"
            case let .unknownKeys(count): return "\(count) keys given with --only name no mutant"
            }
        }

        /// Its name in the agent report's `incompleteReasons`; nil for what the time limit left out, which the agent
        /// report names `timeLimit` from the run's end.
        var agentReason: String? {
            switch self {
            case .unevaluated: return "unevaluated"
            case .collateral: return "collateral"
            case .skippedFiles: return "skippedFiles"
            case .notRunBeforeTimeLimit, .checkStoppedByTimeLimit: return nil
            case .checksNotRepeated: return "checkNotRepeated"
            case .unknownKeys: return "unknownKeys"
            }
        }
    }
}

/// Why a failed build put a mutant down as a CompileError. It is recorded with the mutant (the journal keeps it for
/// `--resume`), so that what counts as examined never depends on the wording of the detail.
public enum CompileAttribution: String, Codable, Sendable {
    /// A diagnostic in the mutant's own mutated branch, or on a line where it is the only mutant and the build without
    /// it no longer fails there: the mutant itself does not compile.
    case direct
    /// A diagnostic on a line with several mutants but in none of their mutated branches, and the bisection among
    /// them could not be finished (`--max-bisect-builds`, or the build failed without them): the rest of the line was
    /// removed, innocent ones possibly among them, so they were not examined (`MutantResult.collateral`). Also the only
    /// mutant of a line whose error was in none of its branches, when the build without it failed on that line again.
    case line
    /// A diagnostic in the mutant's declaration but on no mutated line: every mutant of the declaration was removed,
    /// innocent ones among them (`MutantResult.collateral`). They were not examined.
    case declaration
    /// Bisection found that the build fails with this mutant and passes without it.
    case bisection

    /// Removed with other mutants (of its declaration or of its line), without being shown not to compile itself.
    public var isCollateral: Bool { self == .declaration || self == .line }
}

extension MutantResult {
    /// The CompileError of a mutant that a failed build removed: `collateral` comes from the attribution alone, in a
    /// fresh run and in one resumed from the journal alike.
    static func compileError(_ mutant: Mutant, detail: String?, attribution: CompileAttribution?) -> MutantResult {
        var result = MutantResult(mutant: mutant, status: .compileError, killedBy: [], durationSeconds: nil, attempts: 0, detail: detail)
        if attribution?.isCollateral == true { result.collateral = true }
        return result
    }
}

/// A mutant that a failed build removes: why (`attribution`) and the compiler's words for people (`detail`).
struct CompileCulprit: Equatable {
    var mutant: Mutant
    var attribution: CompileAttribution
    var detail: String
    /// A `.direct` culprit that is the only mutant on the lines of errors in none of its branches ("file:line"): it is
    /// not shown to be the cause until a build without it, and with nothing else changed, passes (#406). Empty when
    /// confirmed.
    var unconfirmedLines: Set<String> = []
}

/// `--shard k/n`: which share a mutant belongs to.
public enum ShardAssignment {
    /// The share (0 ..< count) of a key: the first eight bytes of the SHA-256 of the key, read as a big-endian unsigned
    /// integer, modulo `count`. It depends on the key alone, so every machine splits the same sources the same way.
    public static func share(of key: String, count: Int) -> Int {
        let digest = Array(SHA256.hash(data: Data(key.utf8)))
        let value = digest.prefix(8).reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
        return Int(value % UInt64(max(count, 1)))
    }

    /// SHA-256 (hex) of the keys sorted and joined with line breaks.
    public static func digest(_ keys: [String]) -> String {
        SHA256.hash(data: Data(keys.sorted().joined(separator: "\n").utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// Parses `k/n` (1 <= k <= n).
    public static func parse(_ text: String) -> (index: Int, count: Int)? {
        let parts = text.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, let index = Int(parts[0]), let count = Int(parts[1]), count >= 1, index >= 1, index <= count else { return nil }
        return (index, count)
    }
}

/// `--max-mutants`: which mutants are examined when there are more than the limit.
public enum MutantSample {
    /// `limit` keys, spread over the files in proportion to their mutants, and chosen by the keys alone: the same
    /// sources give the same sample on every machine and in every run.
    ///
    /// Within a file (the part of the key before the first `::`), the keys are ordered by their SHA-256; the key in
    /// place `i` of `n` gets the priority `(i + h) / n`, where `h` in [0, 1) comes from the SHA-256 of the file's path
    /// and is the same for all keys of the file, and the `limit` keys of smallest priority are chosen. This is a
    /// systematic sample of each file with one start: every key has the same chance to be chosen, whatever the size of
    /// its file, and each file gives about `limit × n / total` keys, which makes the score of the sample vary less than
    /// that of a sample without regard to files (a file's mutants tend to share a fate). A change in one file changes
    /// the priorities of that file alone, so the other files lose or gain at most the keys at the edge of the sample;
    /// a sample of a smaller limit is part of one of a larger limit.
    public static func choose(_ keys: [String], limit: Int) -> Set<String> {
        guard limit < keys.count else { return Set(keys) }
        return Set(ordered(keys, limit: limit))
    }

    /// The keys that `choose` takes, in the order of their priorities: the order in which a sampled run with a time
    /// limit runs them.
    ///
    /// The priorities of a file are evenly spaced, so this order alternates between the files in proportion to their
    /// shares of the sample, and its first `k` keys are the sample of the limit `k`. A run that a time limit cuts short
    /// has then examined mutants spread over the files instead of those of the first files alone. With a
    /// `limit` of all keys or more, every key is returned, in the same order.
    public static func ordered(_ keys: [String], limit: Int) -> [String] {
        func digest(_ text: String) -> [UInt8] { Array(SHA256.hash(data: Data(text.utf8))) }
        let byFile = Dictionary(grouping: Set(keys), by: { key in key.range(of: "::").map { String(key[..<$0.lowerBound]) } ?? key })
        var ordered: [(priority: Double, hash: String, key: String)] = []
        for (file, fileKeys) in byFile {
            // The first 6 bytes of the path's hash as a fraction in [0, 1): one start for the whole file. (Taken from
            // each key's own hash, which also orders the keys, it would rise with the place, and small files would be
            // chosen more often than their share.)
            let start = digest(file).prefix(6).reduce(0.0) { $0 * 256 + Double($1) } / 281_474_976_710_656.0
            let hashed = fileKeys.map { (hash: digest($0).map { String(format: "%02x", $0) }.joined(), key: $0) }
                .sorted { ($0.hash, $0.key) < ($1.hash, $1.key) }
            let count = Double(hashed.count)
            for (place, entry) in hashed.enumerated() {
                ordered.append(((Double(place) + start) / count, entry.hash, entry.key))
            }
        }
        ordered.sort { ($0.priority, $0.hash, $0.key) < ($1.priority, $1.hash, $1.key) }
        return ordered.prefix(max(limit, 0)).map(\.key)
    }

    /// `mutants` in the order of `ranks` (a key's place in `ordered`); mutants whose keys have no place keep their
    /// order, after the others.
    public static func inRunOrder(_ mutants: [Mutant], ranks: [String: Int]) -> [Mutant] {
        mutants.enumerated()
            .sorted { (ranks[$0.element.key] ?? Int.max, $0.offset) < (ranks[$1.element.key] ?? Int.max, $1.offset) }
            .map(\.element)
    }
}
