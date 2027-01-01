#if canImport(CryptoKit)
import CryptoKit
#endif
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
import Foundation
import MutatorCore

/// What was observed when one mutant was run (not the verdict).
///
/// The journal stores observations and the verdict is recomputed with `Judgement.classify` whenever they are read,
/// so a change to the judging rules applies to results recorded earlier.
public struct MutantObservation: Codable, Sendable, Equatable {
    public var key: String
    public var id: Int
    public var attempt: Int
    public var exitStatus: Int32
    public var timedOut: Bool
    public var summary: TestSummary?
    /// Whether the test process recorded that the switch was evaluated while active.
    public var activated: Bool
    /// A known infrastructure failure message found in the xcodebuild log, if any.
    public var runnerErrorPattern: String?
    public var durationSeconds: Double
    public var timeoutSeconds: Double
    /// True when the observation comes from a process that ran several mutants (`--shared-process`): the counts and
    /// the failing tests were reported by the driver in the test process, not read from a result bundle.
    public var sharedProcess: Bool?
    /// True when the observation comes from a process that the tool started itself with the mutant on from the start
    /// (a survivor of the shared processes confirmed in a new process): the driver reported the counts.
    public var directLaunch: Bool?
    /// With `--select-tests reach`: true when the run was against the whole selection (the mutant had survived its
    /// narrowed tests, or was not narrowed). `--resume` compares such an observation with the whole selection.
    public var wholeSelection: Bool?
    /// The suites the run was narrowed to (nil: the whole selection), and the number of tests that a passing run of
    /// them executes. `--resume` judges the observation against these, not against what a new run would plan: at
    /// the start of a run it is not yet known which mutants a shared process will let be narrowed.
    public var selectedTests: [String]?
    public var expectedTests: Int?
    /// True when the run was stopped because no test had started within the limit for starting the host
    /// (`TimeoutPolicy.watch`). Such a run is repeated once before it counts: a host can be slow to start for
    /// reasons that have nothing to do with the mutant.
    public var stoppedBeforeTests: Bool?
    /// True when the run was stopped because one test did not end within the time that a single test may take.
    /// Repeated once before it counts, like a run that was stopped before its first test.
    public var stoppedInTest: Bool?
    /// Set when the run was stopped because `xcodebuild` said that it restarts the host after an unexpected exit:
    /// the test that had started last (empty if the log does not name one). There is no result bundle for such a
    /// run; with the record that the mutant was active it is a Crash.
    public var crashedIn: String?
    /// For a run that was stopped by a limit: which limit, with its numbers, in words (the detail of a Timeout).
    public var limitNote: String?
    /// With `crashedIn`: true if that test had failed an assertion before the host ended. The mutant is then Killed
    /// (as a result bundle would have had it: the test's failure is the assertion), not a Crash.
    public var failedBeforeCrash: Bool?
    /// Set when a limit stopped the run and a crash report of the host was written during it: the report, and what
    /// it says. The host had crashed and `xcodebuild` had not said so yet (seen once, on a busy machine: a mutant
    /// that calls `fatalError` was a Timeout). With it the run is a crash (`crashedIn` is set too), not a Timeout.
    public var crashEvidence: String?
    /// True when the run was against all selected tests in a process with the tool's driver, stopped at its first
    /// failing test (`--shared-process`, unless `--no-stop-at-first-failure`). The summary then counts the tests that
    /// ran up to that test. The tests run in the order of the driver, which the first run without mutants of every
    /// shared process has shown to pass.
    public var stoppedAtFirstFailure: Bool?
    /// The command that ran the tests, when it was not `xcodebuild` (`swift test` with `--runner swiftpm`), for the
    /// detail of a run that gave no verdict.
    public var driver: String?
    /// For a run that ended with a nonzero status and no failed test: what it printed last (`SwiftPMResults.lastOutput`),
    /// and where its log is. Only said in the detail; the verdict does not read them.
    public var lastOutput: String?
    public var logPath: String?
    /// For such a run with `swift test`: the Swift Testing tests that had started and not ended when its process
    /// ended, when SwiftPM wrote no line that the process died from a signal and Swift Testing wrote no summary (`SwiftPMResults.unfinishedSwiftTestingBeforeSummary`).
    /// A test that calls `exit` ends the process this way, and so did a stack overflow on Linux, so this is no
    /// evidence of a crash: only said in the detail.
    public var unfinishedSwiftTesting: [String]?
    /// A run of `swift test` that a limit stopped, whose log already had a line like SwiftPM's about a test process
    /// that died from a signal: the first such line. Only said in the detail of the Timeout. It is not taken as a
    /// Crash: the run wrote no result file, and without one such a line cannot be told from one that a test printed
    /// (`SwiftPMResults.withoutCrashLinesOfPassedTests`). On Linux a crash handler of the host keeps a crashing process
    /// from ending until it has read it, which can hold a crash past the limit ([HostLoad]).
    public var crashLineBeforeLimit: String?
    /// With `crashLineBeforeLimit`: the program that the kernel hands a crashing process to (`kernel.core_pattern`
    /// that starts with `|`, Linux), when there is one.
    public var crashHandler: String?
}

/// What the baseline run (all mutants off) showed. Mutant runs are compared against it.
public struct BaselineEvidence: Codable, Sendable, Equatable {
    public var testCount: Int
    public var passedTests: Int
    public var skippedTests: Int

    public init(testCount: Int, passedTests: Int, skippedTests: Int) {
        self.testCount = testCount
        self.passedTests = passedTests
        self.skippedTests = skippedTests
    }
}

/// One mutant's result as the run settled it, written to the journal as one line: the observations it rests on, in
/// the order they were made, what they were compared with, and what the report says about the mutant beside its
/// verdict. `--resume` takes the result over from this record only: a run that dies while it writes the record leaves
/// no part of it (the damaged last line is cut off), so a first failure is never read without the run that followed it.
///
/// The verdict is not taken from the record: it is judged again from the last observation and `evidence`, and a record
/// whose judgement differs from `status` is not taken over (the mutant is run again).
public struct SettledMutant: Codable, Sendable, Equatable {
    public var key: String
    public var id: Int
    /// Every run of the mutant that the result rests on, the last one deciding (a RunnerError run again, a run that
    /// was stopped before its first test and repeated, a failure repeated after a passing run without mutants).
    public var observations: [MutantObservation]
    /// What the last observation was compared with when the result was given.
    public var evidence: BaselineEvidence
    /// The verdict as it was given, and the tests that detected the mutant.
    public var status: MutantStatus
    public var killedBy: [String]
    public var detail: String?
    public var durationSeconds: Double?
    public var attempts: Int
    /// The suites the run that gave the result was narrowed to (nil: the whole selection).
    public var selectedTests: [String]?
    public var sharedProcess: Bool?
    public var directLaunch: Bool?
    /// The result came from a run of all selected tests that stopped at its first failing test (`MutantResult.stoppedAtFirstFailure`).
    public var stoppedAtFirstFailure: Bool?
    /// What the run warned about the mutant's own runs (a failure that the run after it did not repeat), for the report.
    public var warnings: [RunWarning]?

    public init(key: String, id: Int, observations: [MutantObservation], evidence: BaselineEvidence, status: MutantStatus, killedBy: [String],
                detail: String?, durationSeconds: Double?, attempts: Int, selectedTests: [String]?, sharedProcess: Bool? = nil,
                directLaunch: Bool? = nil, stoppedAtFirstFailure: Bool? = nil) {
        self.key = key
        self.id = id
        self.observations = observations
        self.evidence = evidence
        self.status = status
        self.killedBy = killedBy
        self.detail = detail
        self.durationSeconds = durationSeconds
        self.attempts = attempts
        self.selectedTests = selectedTests
        self.sharedProcess = sharedProcess
        self.directLaunch = directLaunch
        self.stoppedAtFirstFailure = stoppedAtFirstFailure
    }

    /// The observation that decides the verdict.
    public var last: MutantObservation? { observations.last }
}

/// One line of the journal (`<work-dir>/journal/observations.jsonl`).
struct JournalLine: Codable {
    struct Header: Codable {
        var tool: String
        var toolVersion: String
        var fingerprint: String
        var startedAt: String
        /// What the fingerprint is made of, part by part (`RunFingerprint.components`), so that a run that cannot be
        /// continued can say which part changed. Absent in a journal written before this was recorded.
        var components: [String: String]?
    }

    struct CompileFailure: Codable, Equatable {
        var key: String
        var detail: String
        /// Why the mutant was removed. Absent in a journal of a format before it: such a line is still read (so that the
        /// lines after it, and whether the run finished, are known), but such a journal is not resumed (the format
        /// version is part of the fingerprint). The detail's wording is never read for it; `resumedAttribution` says
        /// what a line without it would count as.
        var attribution: CompileAttribution?

        /// What `--resume` takes the record for: without an attribution, removed with its declaration, which keeps a
        /// requested gate from passing (it is not known that the mutant was examined).
        var resumedAttribution: CompileAttribution { attribution ?? .declaration }

        init(key: String, detail: String, attribution: CompileAttribution?) {
            self.key = key
            self.detail = detail
            self.attribution = attribution
        }

        private enum CodingKeys: String, CodingKey { case key, detail, attribution, line }

        /// `line` is written as `declaration` with `line: true`: a tool of an earlier version, which does not know
        /// `line` and would stop reading the journal at it (and cut the file there), reads it as removed with its
        /// declaration, which is collateral too.
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            key = try c.decode(String.self, forKey: .key)
            detail = try c.decode(String.self, forKey: .detail)
            attribution = try c.decodeIfPresent(CompileAttribution.self, forKey: .attribution)
            if attribution == .declaration, try c.decodeIfPresent(Bool.self, forKey: .line) == true { attribution = .line }
        }

        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(key, forKey: .key)
            try c.encode(detail, forKey: .detail)
            try c.encodeIfPresent(attribution == .line ? .declaration : attribution, forKey: .attribution)
            if attribution == .line { try c.encode(true, forKey: .line) }
        }
    }

    var header: Header?
    /// The tests that the run chose, written before its baseline.
    var selection: TestSelectionRecord?
    var baseline: BaselineEvidence?
    var compileError: CompileFailure?
    /// A line of a journal of format 2 or earlier: one observation by itself. Read only to say that such a journal
    /// cannot be continued (the fingerprint, which holds the format, refuses it before that).
    var observation: MutantObservation?
    var settled: SettledMutant?
    /// Written when every mutant has a result and every required check reached its outcome (`RunEnd`).
    var finished: Bool?
    /// Written when every mutant has a result, before the checks for state left by earlier runs start on these
    /// workers (no phase), with the warnings `stateLeak` given so far. A run that ends without `finished` or
    /// `stoppedCheck` after it (it died, or failed) left them unchecked.
    var checksStarted: StoppedCheck?
    /// Written when the run was stopped after its last mutant, before the check for state left by earlier runs reached
    /// an outcome on these workers (`RunEnd.uncheckedWorkers`).
    var stoppedCheck: StoppedCheck?

    struct StoppedCheck: Codable, Equatable {
        /// Where the run was stopped; nil when it ended without saying so (`checksStarted` without an end).
        var phase: RunEnd.Phase?
        var workers: [Int]
        /// The warnings `stateLeak` that the run had given by then: a resumed run cannot see that state again, so it
        /// reports them as they were.
        var stateLeaks: [RunWarning]? = nil
        /// The keys whose recorded result the run held when its checks started (it wrote the result, or took it over):
        /// the results that those checks stand for (#491). A record that the run did not use (a mutant that it found
        /// not reached, say) is not among them. Absent: every recorded result.
        var standing: [String]? = nil
    }
}

/// Append-only record of a run, written one mutant at a time so that an interrupted run keeps what it has.
///
/// - Each record is one JSON line, appended and fsync'ed. A mutant's result is one record (`SettledMutant`), however
///   many runs it took.
/// - Loading only reads (`load`). A truncated last line (the process died while writing it) is cut off just before the
///   first record that a resumed run appends (`repairTail`), so a resume that is refused at any stage before leaves the
///   file as it is; a complete line that cannot be read is not skipped and not cut off: nothing is appended after it.
/// - `--resume` continues from the journal only if its fingerprint (tool version, repository state, options and
///   the list of mutants) equals that of the new run.
final class Journal {
    let url: URL
    private var handle: FileHandle?

    /// 2: an observation is written when its run is the mutant's result, not
    /// before the checks that decide that; it names the suites it was narrowed to and their number of tests.
    /// 3: a mutant's result is one line (`SettledMutant`) with all its observations and the fields of its report:
    /// with one line per observation, a run that died between two of them left a first failure that read as Killed.
    /// 4: the tests that the run chose are written before the baseline (`TestSelectionRecord`), and the fingerprint
    /// holds the runner (`BuildTestIdentity`).
    /// 5: a compile error records why the mutant was removed (`CompileFailure.attribution`), which the count of
    /// examined mutants rests on.
    static let formatVersion = 5

    private(set) var header: JournalLine.Header?
    private(set) var selection: TestSelectionRecord?
    private(set) var baseline: BaselineEvidence?
    private(set) var compileErrors: [String: JournalLine.CompileFailure] = [:]
    /// The results recorded, by key (a later record of a key replaces an earlier one: a mutant that `--resume` ran
    /// again).
    private(set) var settled: [String: SettledMutant] = [:]
    /// The keys of lines of an older format (one observation each): such a journal cannot be continued, but it is
    /// the record of a run that did not finish, which `--resume` finds and then refuses with the reason.
    private(set) var olderObservationKeys: Set<String> = []
    var hasOlderObservations: Bool { !olderObservationKeys.isEmpty }
    /// The number of mutants the journal records a result for, in either form.
    var recordedCount: Int { settled.count + olderObservationKeys.subtracting(settled.keys).count }
    /// The run that wrote the journal judged every mutant and completed its checks (it was not stopped and did not die).
    private(set) var finished = false
    /// The checks that runs of this journal were stopped in after their last mutant, in order; the last one without a
    /// phase when the checks were started and the run ended without saying how.
    var stoppedChecks: [JournalLine.StoppedCheck] {
        closedChecks + (openChecks.map { [$0] } ?? [])
    }
    private var closedChecks: [JournalLine.StoppedCheck] = []
    /// The keys whose result was written before the last start of the checks after the last mutant (`checksStarted`):
    /// results of a run that reached its checks, which `--resume` takes over (#474). A result written after it, by a run
    /// that continued that one, is not among them (#491).
    private(set) var settledBeforeChecks: Set<String> = []
    /// The `checksStarted` that no end has followed yet.
    private var openChecks: JournalLine.StoppedCheck?

    init(url: URL) {
        self.url = url
    }

    /// How the reading of a journal ended.
    enum LoadOutcome: Equatable {
        /// No file, or an empty one.
        case missing
        /// Every line was read, and the file ends with a whole line.
        case complete
        /// The bytes after the last line break are not a whole line: the process stopped while writing its last
        /// record. Everything before `validEnd` was read.
        case unfinishedLastLine(validEnd: Int)
        /// A line that ends with a line break cannot be read (line `line`, from 1, at byte `offset`). It was written
        /// whole, so it is not a write that stopped partway; what follows it is not read.
        case damagedLine(line: Int, offset: Int)
        /// The file cannot be read.
        case unreadable(String)
    }

    /// The outcome of the last `load`.
    private(set) var loadOutcome: LoadOutcome = .missing

    /// Cuts a file to a length (`repairTail`); settable for the test of a repair that fails.
    var truncate: (URL, UInt64) throws -> Void = { url, length in
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.truncate(atOffset: length)
    }

    /// Reads an existing journal, from the start and into state of its own, without changing the file (a journal that
    /// another run may be appending to can be read: its last line may be half written). Returns false if there is no
    /// header; `loadOutcome` says how the reading ended.
    @discardableResult
    func load() -> Bool {
        resetState()
        loadOutcome = scan()
        return header != nil
    }

    private func resetState() {
        header = nil
        selection = nil
        baseline = nil
        compileErrors = [:]
        settled = [:]
        olderObservationKeys = []
        finished = false
        closedChecks = []
        openChecks = nil
        settledBeforeChecks = []
    }

    private func scan() -> LoadOutcome {
        guard FileManager.default.fileExists(atPath: url.path) else { return .missing }
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            return .unreadable(error.localizedDescription)
        }
        guard !data.isEmpty else { return .missing }
        var offset = 0
        var number = 0
        let decoder = JSONDecoder()
        while offset < data.count {
            guard let newline = data[offset...].firstIndex(of: UInt8(ascii: "\n")) else { return .unfinishedLastLine(validEnd: offset) }
            number += 1
            guard let line = try? decoder.decode(JournalLine.self, from: data[offset..<newline]) else { return .damagedLine(line: number, offset: offset) }
            if let h = line.header { header = h }
            if let s = line.selection { selection = s }
            if let b = line.baseline { baseline = b }
            if let c = line.compileError { compileErrors[c.key] = c }
            if let o = line.observation { olderObservationKeys.insert(o.key) }
            if let s = line.settled { settled[s.key] = s; settledBeforeChecks.remove(s.key) }
            if line.finished == true { finished = true; openChecks = nil }
            if let started = line.checksStarted { closeOpenChecks(); openChecks = started; settledBeforeChecks = Self.standing(started, settled: settled) }
            if let c = line.stoppedCheck { closedChecks.append(c); openChecks = nil }
            offset = newline + 1
        }
        return .complete
    }

    /// Cuts off the last line that the earlier run did not finish writing (`unfinishedLastLine`), so that the next record
    /// starts on a line of its own; the first append of a resumed run does this. Nothing to do after a complete reading.
    /// - Throws: when the file cannot be cut; nothing may be appended then, since a record would join the half line.
    func repairTail() throws {
        guard case .unfinishedLastLine(let validEnd) = loadOutcome else { return }
        try truncate(url, UInt64(validEnd))
        loadOutcome = .complete
    }

    /// Starts a new journal (discarding an old one).
    func start(fingerprint: String, components: [String: String]? = nil) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        close()
        FileManager.default.createFile(atPath: url.path, contents: nil)
        resetState()
        loadOutcome = .complete
        // The copies of logs that a stopped run kept for --resume belong to the journal that is discarded now
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent().appendingPathComponent("stopped-logs"))
        let h = JournalLine.Header(tool: ToolInfo.name, toolVersion: ToolInfo.version, fingerprint: fingerprint,
                                   startedAt: ISO8601DateFormatter().string(from: Date()), components: components)
        try append(JournalLine(header: h))
        header = h
    }

    func record(selection record: TestSelectionRecord) throws {
        selection = record
        try append(JournalLine(selection: record))
    }

    func record(baseline evidence: BaselineEvidence) throws {
        baseline = evidence
        try append(JournalLine(baseline: evidence))
    }

    func record(compileError key: String, detail: String, attribution: CompileAttribution) throws {
        let failure = JournalLine.CompileFailure(key: key, detail: detail, attribution: attribution)
        compileErrors[key] = failure
        try append(JournalLine(compileError: failure))
    }

    /// Marks the run as complete: every mutant has been judged and every required check reached its outcome. The
    /// journal counts as finished only once the line is written.
    func recordFinished() throws {
        try append(JournalLine(finished: true))
        finished = true
        openChecks = nil
    }

    /// Records that every mutant has a result and the checks of these workers start now, with the warnings
    /// `stateLeak` given so far.
    /// - Parameter standing: the keys whose recorded result the run holds (`StoppedCheck.standing`); nil for all.
    func record(checksStarted workers: [Int], stateLeaks: [RunWarning] = [], standing: Set<String>? = nil) throws {
        let started = JournalLine.StoppedCheck(phase: nil, workers: workers, stateLeaks: stateLeaks.isEmpty ? nil : stateLeaks,
                                               standing: standing.map { $0.sorted() })
        try append(JournalLine(checksStarted: started))
        closeOpenChecks()
        openChecks = started
        settledBeforeChecks = Self.standing(started, settled: settled)
    }

    /// Checks that were started and never ended (the run died) stay unchecked when a later run of the journal (one that
    /// `--resume` continued) starts its own.
    private func closeOpenChecks() {
        if let open = openChecks { closedChecks.append(open) }
        openChecks = nil
    }

    /// Records that the run was stopped after its last mutant, before the check of these workers had an outcome.
    func record(stoppedCheck: JournalLine.StoppedCheck) throws {
        try append(JournalLine(stoppedCheck: stoppedCheck))
        closedChecks.append(stoppedCheck)
        openChecks = nil
    }

    /// Records a mutant's result: one line, written and synchronized at once.
    /// The recorded results that checks started with `started` stand for.
    private static func standing(_ started: JournalLine.StoppedCheck, settled: [String: SettledMutant]) -> Set<String> {
        guard let standing = started.standing else { return Set(settled.keys) }
        return Set(standing).intersection(settled.keys)
    }

    func record(_ result: SettledMutant) throws {
        try append(JournalLine(settled: result))
        settled[result.key] = result
        settledBeforeChecks.remove(result.key)
    }

    private func append(_ line: JournalLine) throws {
        // A record after a half line would join it, and one after a damaged line would hide behind it (`start` replaces
        // such a journal)
        switch loadOutcome {
        case .complete, .missing: break
        case .unfinishedLastLine:
            do {
                try repairTail()
            } catch {
                throw JournalWriteRefused(reason: "the last line of the journal \(url.path) was not written to its end, and it could not be cut off (\(error.localizedDescription)); nothing was added to the journal. Run without --resume to start anew")
            }
        case .damagedLine, .unreadable:
            throw JournalWriteRefused(reason: "the journal \(url.path) has a line that cannot be read; nothing is added to it")
        }
        if handle == nil {
            handle = try FileHandle(forWritingTo: url)
            try handle?.seekToEnd()
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var data = try encoder.encode(line)
        data.append(UInt8(ascii: "\n"))
        try handle?.write(contentsOf: data)
        if let fd = handle?.fileDescriptor { fsync(fd) }
    }

    func close() {
        try? handle?.close()
        handle = nil
    }
}

/// Why nothing was appended to a journal (`Journal.append`).
struct JournalWriteRefused: Error, LocalizedError, CustomStringConvertible {
    let reason: String
    var errorDescription: String? { reason }
    var description: String { reason }
}

/// Identifies "the same run": tool version, state of the repository, options and the list of mutants.
enum RunFingerprint {
    /// - Parameter parts: the options and the mutant list, already turned into text by the caller.
    /// - Parameter ignoring: absolute paths left out of the repository state (the reports this tool writes: an
    ///   interrupted run writes its report, and that must not make `--resume` refuse to continue).
    /// - Parameter toolVersion: the version of the tool (a parameter so that a test can show that it is part of the fingerprint).
    /// - Throws: `WorkCopy.ListingFailed` when the files of the tree cannot be listed (`repositoryState` is nil).
    static func compute(copyRoot: URL, parts: [String], ignoring: Set<String> = [], excluding: [URL] = [], toolVersion: String = ToolInfo.version,
                        interruptedBy stop: RunStop?) throws -> String {
        compute(parts: parts, repositoryState: try readState(copyRoot, ignoring: ignoring, excluding: excluding, interruptedBy: stop), toolVersion: toolVersion)
    }

    /// The fingerprint and its components from one reading of the repository (`repositoryState`): the two describe
    /// the same state, also when a file changes while the run starts.
    static func snapshot(copyRoot: URL, parts: [String], ignoring: Set<String> = [], ignoringUntracked: Set<String> = [], excluding: [URL] = [], toolVersion: String = ToolInfo.version,
                         interruptedBy stop: RunStop?) throws -> (fingerprint: String, components: [String: String]) {
        snapshot(parts: parts, repositoryState: try readState(copyRoot, ignoring: ignoring, ignoringUntracked: ignoringUntracked, excluding: excluding, interruptedBy: stop), toolVersion: toolVersion)
    }

    /// `snapshot(copyRoot:parts:ignoring:toolVersion:interruptedBy:)` with the state already read.
    static func snapshot(parts: [String], repositoryState state: String, toolVersion: String = ToolInfo.version)
        -> (fingerprint: String, components: [String: String]) {
        (compute(parts: parts, repositoryState: state, toolVersion: toolVersion), components(parts: parts, repositoryState: state, toolVersion: toolVersion))
    }

    static func compute(parts: [String], repositoryState state: String, toolVersion: String = ToolInfo.version) -> String {
        var hasher = SHA256()
        func add(_ text: String) {
            hasher.update(data: Data(text.utf8))
            hasher.update(data: Data([0]))
        }
        add(toolVersion)
        for part in parts { add(part) }
        add(state)
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// The parts of the fingerprint by name, each as a short hash (the list of mutants and the state of the sources
    /// are long): the options one by one, `mutants`, `sources`, `tool`.
    static func components(parts: [String], repositoryState state: String, toolVersion: String = ToolInfo.version) -> [String: String] {
        let short = componentHash
        var result = ["tool": toolVersion, "sources": short(state)]
        for (index, part) in parts.enumerated() {
            let name = part.split(separator: "=", maxSplits: 1).first.map(String.init) ?? "option \(index)"
            result[result[name] == nil ? name : "\(name) \(index)"] = short(part)
        }
        return result
    }

    /// The short hash that `components` keeps of one part.
    static func componentHash(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    /// The component `root` of a run with this `--root` (the part that `RunSession.fingerprintParts` writes).
    static func rootComponent(_ root: URL) -> String { componentHash("root=\(root.path)") }

    /// What differs between the components of the run to be continued and those of this run, in words.
    static func differences(earlier: [String: String]?, now: [String: String]) -> String? {
        guard let earlier else { return nil }
        let names = Set(earlier.keys).union(now.keys).filter { earlier[$0] != now[$0] }.sorted()
        guard !names.isEmpty else { return nil }
        let words: [String: String] = [
            "tool": "the version of the tool", "sources": "the sources (a commit, an uncommitted change or an untracked file in the tree that is copied)",
            "mutants": "the list of mutants (the files or lines selected, --only, --since, the operators, the config file)",
            "xcode": "the runner, the project or package, scheme, destination, test plan, test filters or the build and test arguments", "root": "--root", "prepare": "--prepare",
            "timeout": "--timeout-factor or --timeout-constant", "selectTests": "--select-tests or the contents of the impact map", "confirmKills": "--confirm-kills",
            "recheckSurvivors": "--recheck-survivors", "sharedProcess": "--shared-process, --trust-shared-survivors or --no-direct-launch",
            "workers": "--workers or the destinations", "since": "--since", "files": "the files to mutate", "maxRebuilds": "--max-rebuilds", "copyRoot": "--copy-root", "reuse": "--reuse", "journal": "the form of the journal (another version of the tool)",
        ]
        return names.map { words[$0] ?? "the option recorded as \"\($0)\"" }.joined(separator: "; ")
    }

    /// `repositoryState`, or the failure to list the files.
    static func readState(_ root: URL, ignoring: Set<String>, ignoringUntracked: Set<String> = [], excluding: [URL], interruptedBy stop: RunStop?) throws -> String {
        try stateOrFailure(root, ignoring: ignoring, ignoringUntracked: ignoringUntracked, excluding: excluding, interruptedBy: stop).get()
    }

    /// HEAD, the diff against it and the contents of untracked files. Without a HEAD (outside git, or before the first
    /// commit): the contents of every file. Nil when git fails and the files cannot be listed either (`WorkCopy.listFiles`).
    /// - Parameters:
    ///   - ignoring: absolute paths of files this tool writes that are left out (the reports and the history), matched
    ///     as `RunSession.pathsInside` resolves them (also through a symbolic link to a directory). With a HEAD only
    ///     untracked files are read, so a tracked one is never left out: its diff is part of the state.
    ///   - ignoringUntracked: the same for `--progress-file` and `--write-impact-map`, which without a HEAD are left
    ///     out only when they are known to be untracked (`RunSession.untrackedFiles`).
    ///   - excluding: directories whose untracked files are left out, as the work copy leaves them out (the work
    ///     directory, whose journal changes while the run runs).
    static func repositoryState(_ root: URL, ignoring: Set<String> = [], ignoringUntracked: Set<String> = [], excluding: [URL] = [], interruptedBy stop: RunStop?) -> String? {
        try? stateOrFailure(root, ignoring: ignoring, ignoringUntracked: ignoringUntracked, excluding: excluding, interruptedBy: stop).get()
    }

    /// `repositoryState`, or the error of `WorkCopy.listFiles` (with git's own words) when the files cannot be listed.
    static func stateOrFailure(_ root: URL, ignoring: Set<String>, ignoringUntracked: Set<String> = [], excluding: [URL], interruptedBy stop: RunStop?) -> Result<String, Error> {
        var excluded = Set(RunSession.pathsInside(top: root, Array(ignoring)))
        let directories = WorkCopy.relativeExclusions(excluding, root: root)
        func ignored(_ path: Substring) -> Bool {
            excluded.contains(String(path)) || directories.contains { GitPathList.isInside(String(path), $0) }
        }
        func git(_ arguments: [String]) -> String? {
            guard let result = try? Subprocess.capture(["git", "-C", root.path] + arguments, timeout: 300, interruptedBy: stop), result.status == 0 else { return nil }
            return result.output
        }
        var hasher = SHA256()
        if let head = git(["rev-parse", "HEAD"]), let diff = git(["diff", "HEAD", "--no-ext-diff", "--binary"]),
           let untracked = git(["ls-files", "-z", "--others", "--exclude-standard"]) {
            excluded.formUnion(RunSession.pathsInside(top: root, Array(ignoringUntracked)))
            hasher.update(data: Data(head.utf8))
            hasher.update(data: Data(diff.utf8))
            for path in GitPathList.outsideWorkDirectories(GitPathList.parse(untracked), root: root).sorted() where !ignored(Substring(path)) {
                hasher.update(data: Data(path.utf8))
                if let data = try? Data(contentsOf: root.appendingPathComponent(String(path))) { hasher.update(data: data) }
            }
        } else {
            let files: [String]
            do {
                files = try WorkCopy.listFiles(root: root, excluding: excluding, interruptedBy: stop)
            } catch {
                return .failure(error)
            }
            excluded.formUnion(RunSession.untrackedFiles(among: ignoringUntracked, root: root, interruptedBy: stop))
            for path in files.sorted() where !ignored(Substring(path)) {
                hasher.update(data: Data(path.utf8))
                if let data = try? Data(contentsOf: root.appendingPathComponent(path)) { hasher.update(data: data) }
            }
        }
        return .success(hasher.finalize().map { String(format: "%02x", $0) }.joined())
    }
}
