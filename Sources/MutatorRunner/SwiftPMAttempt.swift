import Foundation

/// Loads the inputs of a finished `swift test` run: its log, the record of the traced run and the result files.
/// `Xcode` holds one; tests give it one that counts the loads (#645).
protocol SwiftPMInputReader: Sendable {
    /// The bytes of the file, nil when it is missing or cannot be read.
    func load(_ url: URL) -> Data?
}

struct FileSystemInputReader: SwiftPMInputReader {
    func load(_ url: URL) -> Data? { FileManager.default.contents(atPath: url.path) }
}

/// The inputs of one finished attempt of `swift test` (`--runner swiftpm`), each loaded once, and what is read from
/// them, each read once: the summary, the suites, the reason that the attempt gives no evidence and the tests that a
/// run without mutants learns are all read from this one view of the attempt (#645). A run again (with `--parallel`)
/// is another attempt with inputs of its own; nothing is kept across attempts.
///
/// A missing file is nil, an empty one empty data; a file that does not parse to its end (cut off, or not XML) keeps
/// its bytes, and the readings below tell those cases apart as they always did.
final class SwiftPMAttempt {
    /// The log as the run wrote it. Bytes that are not UTF-8 (a test that writes binary data) do not make it
    /// unreadable. Empty when it is missing.
    let log: String
    /// XCTest's lines from the first switch on, in the traced run of `--select-tests reach`.
    let record: String?
    /// XCTest's result file (only with `--parallel`).
    let xctestData: Data?
    /// Swift Testing's result file.
    let testingData: Data?

    init(log: String, record: String? = nil, xctest: Data?, testing: Data?) {
        self.log = log
        self.record = record
        self.xctestData = xctest
        self.testingData = testing
    }

    /// Loads the inputs of an attempt, each once. `log`: its text when the caller already has it (it wrote the log
    /// from the parts of the traced run); otherwise the log is loaded from `logFile`.
    convenience init(logFile: URL?, log: String? = nil, record: URL? = nil, xctest: URL?, testing: URL?, reader: SwiftPMInputReader) {
        func text(_ url: URL?) -> String? { url.flatMap(reader.load).map { String(decoding: $0, as: UTF8.self) } }
        self.init(log: log ?? text(logFile) ?? "", record: text(record), xctest: xctest.flatMap(reader.load), testing: testing.flatMap(reader.load))
    }

    /// The cases of XCTest's result file, nil without it.
    private(set) lazy var xctestCases: [SwiftPMResults.Case]? = xctestData.flatMap(SwiftPMResults.cases)
    /// The cases of Swift Testing's result file as they read (the cases before a cut), nil without it.
    private(set) lazy var testingCases: [SwiftPMResults.Case]? = testingData.flatMap(SwiftPMResults.cases)
    /// Swift Testing's result file with its headers (#621), nil without it.
    private(set) lazy var testingFile: SwiftPMResults.SwiftTestingFile? = testingData.map(SwiftPMResults.readSwiftTesting)
    /// Whether Swift Testing's result file has its closing element.
    private(set) lazy var testingClosed: Bool = testingData.map { String(decoding: $0, as: UTF8.self).contains("</testsuites>") } ?? false
    /// XCTest's lines in the log, for a run that runs XCTest in one process.
    private(set) lazy var console: SwiftPMResults.ConsoleReading = SwiftPMResults.readConsole(log)
}

/// What one attempt gives, read once from its inputs (#645): `Xcode` writes the summary, the suites and the line of
/// the log from it, and adds the tests it learnt to the session.
struct SwiftPMAttemptResult {
    /// Why an attempt gives no evidence.
    enum NoEvidence: Equatable {
        /// XCTest's lines (or SwiftPM's result file of a run with `--parallel`) do not tell what ran, and what the
        /// process printed last ([Xcode.unreadableNote]).
        case xctestLines(reason: String, printed: String?)
        /// Swift Testing's result file is incomplete and cannot be rebuilt (#621).
        case swiftTesting(String)
    }

    var summary: TestSummary?
    /// Set when `summary` is nil and the attempt says why.
    var noEvidence: NoEvidence?
    /// The suites for `--select-tests reach`, nil when this attempt does not give them.
    var suites: [TestSuiteInfo]?
    /// The Swift Testing tests of a complete result file of a run without mutants, which the session learns.
    var learnedTests: [String: Set<String>] = [:]
}

extension SwiftPMResults {
    /// An attempt in which XCTest ran with `--parallel` (or a traced run): its summary or why it gives none, its
    /// suites, and, for a run without mutants, the Swift Testing tests it learns. `knownTests`: what the session
    /// learnt before this attempt; the tests learnt here count too, as when they were added to the session first.
    /// `only` and `skip`: `--only-testing` and `--skip-testing` ([Xcode.selectedModules]).
    static func readParallel(_ attempt: SwiftPMAttempt, withoutMutants: Bool, knownTests: [String: Set<String>],
                             only: [String], skip: [String]) -> SwiftPMAttemptResult {
        var result = SwiftPMAttemptResult()
        result.learnedTests = withoutMutants ? testsOfCompleteFile(attempt) : [:]
        let known = knownTests.merging(result.learnedTests) { $0.union($1) }
        let modules = Xcode.selectedModules(known, only: only, skip: skip)
        let read = parallelSummary(attempt, testingModules: modules, knownTests: known)
        if let (why, last) = read.noEvidence {
            result.noEvidence = .xctestLines(reason: why, printed: last)
        } else if let summary = read.summary {
            result.summary = summary
        } else if case .noEvidence(let why) = swiftTesting(attempt, crashLog: parallelCrashLog(attempt, testingModules: modules), knownTests: known) {
            // No summary because Swift Testing's result file gives no evidence (#621): that is the reason, read in the
            // lines that parallelSummary read
            result.noEvidence = .swiftTesting(why)
        }
        result.suites = suites(attempt)
        return result
    }

    /// An attempt in which XCTest ran in one process and its lines were read (not `.unreadable`): its summary or why
    /// it gives none, its suites (only with the module in XCTest's names, as macOS writes them: -[Module.Suite test]),
    /// and, for a run without mutants, the Swift Testing tests it learns.
    static func readSerial(_ attempt: SwiftPMAttempt, withoutMutants: Bool, knownTests: [String: Set<String>]) -> SwiftPMAttemptResult {
        var result = SwiftPMAttemptResult()
        // The Swift Testing tests of the runs without mutants name a failed test that an incomplete result file lost (#621)
        result.learnedTests = withoutMutants ? testsOfCompleteFile(attempt) : [:]
        let known = knownTests.merging(result.learnedTests) { $0.union($1) }
        result.summary = summary(console: attempt.console, attempt, knownTests: known)
        if result.summary == nil, case .noEvidence(let why) = swiftTesting(attempt, knownTests: known) {
            result.noEvidence = .swiftTesting(why)
        }
        if case .complete(let cases, _) = attempt.console, cases.allSatisfy({ $0.classname.contains(".") }) {
            result.suites = suites(cases + (attempt.testingCases ?? []))
        }
        return result
    }
}
