import Foundation
import Testing
@testable import MutatorCore
@testable import MutatorRunner

/// What a run could not examine is one list (`RunReport.unexaminedFacts`) that the agent report, SARIF, the score
/// history and the gate read, each with its own policy on top (#652). Each case checks the four independently.
@Suite("Run completeness: agent report, SARIF, history and gate")
struct RunCompletenessTests {
    struct Case: CustomStringConvertible, Sendable {
        let description: String
        let make: @Sendable () throws -> RunReport
        /// The agent report's `incompleteReasons` (nil: complete).
        let agentReasons: [String]?
        /// SARIF's `executionSuccessful`.
        let sarifSuccessful: Bool
        /// The history entry's `complete`.
        let historyComplete: Bool
        /// The exit codes of the gate `--fail-under 50` (the score is 80 % or more in every case).
        let gateExits: [Int32]
    }

    /// 8 Killed and 2 Survived, of the whole selection.
    static func whole() -> RunReport {
        var report = ScoreHistoryTests.report(killed: 8, survived: 2)
        report.scope = "all"
        return report
    }

    static let cases: [Case] = [
        Case(description: "complete", make: { whole() }, agentReasons: nil, sarifSuccessful: true, historyComplete: true, gateExits: []),
        // A sample is a series of its own in history; the agent report and SARIF say it is not the whole selection
        Case(description: "sample", make: {
            var report = whole()
            report.sampling = RunReport.Sampling(limit: 10, candidates: 100)
            return report
        }, agentReasons: ["sampled"], sarifSuccessful: false, historyComplete: true, gateExits: []),
        Case(description: "one shard", make: {
            var report = whole()
            report.shard = RunReport.Shard(index: 1, count: 2, candidates: 20, candidatesDigest: "d")
            return report
        }, agentReasons: ["shard"], sarifSuccessful: false, historyComplete: false, gateExits: []),
        Case(description: "interrupted", make: {
            var report = whole()
            report.interrupted = true
            report.pendingKeys = ["App/Cart.swift::Cart.total()::boundary::99"]
            return report
        }, agentReasons: ["interrupted"], sarifSuccessful: false, historyComplete: false, gateExits: []),
        // A report that lists mutants as not run without saying it was cut short (what `merge` refuses in a shard):
        // the agent report and SARIF count it as interrupted, and history does not compare it
        Case(description: "mutants not run in a run that says it was not interrupted", make: {
            var report = whole()
            report.pendingKeys = ["App/Cart.swift::Cart.total()::boundary::99"]
            return report
        }, agentReasons: ["interrupted"], sarifSuccessful: false, historyComplete: false, gateExits: []),
        Case(description: "stopped when the gate was decided", make: {
            var report = whole()
            report.interrupted = true
            report.gateDecidedEarly = true
            report.gateDecision = "passes"
            report.pendingKeys = ["App/Cart.swift::Cart.total()::boundary::99"]
            return report
        }, agentReasons: ["gateDecided"], sarifSuccessful: false, historyComplete: false, gateExits: []),
        Case(description: "cut short by the time limit", make: {
            var report = whole()
            report.interrupted = true
            report.timeLimitReached = true
            report.pendingKeys = ["App/Cart.swift::Cart.total()::boundary::99"]
            return report
        }, agentReasons: ["timeLimit"], sarifSuccessful: false, historyComplete: false, gateExits: [ExitCodes.incomplete]),
        Case(description: "collateral compile errors", make: {
            var report = whole()
            var removed = MutantResult(mutant: ConfigJournalAndReportTests.mutant(10), status: .compileError, killedBy: [], durationSeconds: 0, attempts: 1, detail: nil)
            removed.collateral = true
            report.results.append(removed)
            return report
        }, agentReasons: ["collateral"], sarifSuccessful: false, historyComplete: false, gateExits: [ExitCodes.incomplete]),
        Case(description: "mutants without a verdict", make: {
            var report = whole()
            report.results.append(MutantResult(mutant: ConfigJournalAndReportTests.mutant(10), status: .runnerError, killedBy: [], durationSeconds: 0, attempts: 1, detail: "down"))
            return report
        }, agentReasons: ["unevaluated"], sarifSuccessful: false, historyComplete: false, gateExits: [ExitCodes.incomplete]),
        Case(description: "a file that could not be mutated", make: {
            var report = whole()
            report.skippedFiles = ["App/Broken.swift": "parse error"]
            return report
        }, agentReasons: ["skippedFiles"], sarifSuccessful: false, historyComplete: false, gateExits: [ExitCodes.incomplete]),
        Case(description: "an --only key that names nothing", make: {
            var report = whole()
            report.warnings = [RunWarning(kind: "unknownKey", message: "no mutant", key: "App/Gone.swift::f()::boundary::0")]
            return report
        }, agentReasons: ["unknownKeys"], sarifSuccessful: false, historyComplete: false, gateExits: [ExitCodes.incomplete]),
        // #652: every mutant has a verdict and the run was not interrupted, but the check for state left by earlier
        // runs that it continued cannot be repeated
        Case(description: "an unrepeatable check", make: {
            var report = whole()
            report.checksNotRepeated = ["worker 1"]
            return report
        }, agentReasons: ["checkNotRepeated"], sarifSuccessful: false, historyComplete: false, gateExits: [ExitCodes.incomplete]),
        Case(description: "an unrepeatable check in a merge of shards", make: {
            var shards = (1...2).map { ShardTests.shard($0, of: 2, survived: Set(ShardTests.keys.prefix(4))) }
            shards[1].checksNotRepeated = ["worker 1"]
            var merged = try ShardMerge.merge(ShardTests.named(shards))
            merged.scope = "all"
            return merged
        }, agentReasons: ["checkNotRepeated"], sarifSuccessful: false, historyComplete: false, gateExits: [ExitCodes.incomplete]),
        // Several at once: the agent report keeps the order of its reasons
        Case(description: "an unrepeatable check, an unknown key and mutants without a verdict", make: {
            var report = whole()
            report.checksNotRepeated = ["worker 1"]
            report.warnings = [RunWarning(kind: "unknownKey", message: "no mutant", key: "App/Gone.swift::f()::boundary::0")]
            report.results.append(MutantResult(mutant: ConfigJournalAndReportTests.mutant(10), status: .runnerError, killedBy: [], durationSeconds: 0, attempts: 1, detail: "down"))
            return report
        }, agentReasons: ["unevaluated", "unknownKeys", "checkNotRepeated"], sarifSuccessful: false, historyComplete: false, gateExits: [ExitCodes.incomplete]),
    ]

    @Test(arguments: cases)
    func eachConsumerKeepsItsPolicy(_ c: Case) throws {
        let report = try c.make()
        let agent = AgentReport(report: report)
        #expect(agent.incompleteReasons == c.agentReasons)
        #expect(agent.complete == (c.agentReasons == nil))
        #expect(SARIFReport(report: report, workspace: nil).complete == c.sarifSuccessful)
        #expect(ScoreHistory.entry(for: report, targets: []).complete == c.historyComplete)
        #expect(Gate(failUnder: 50).evaluate(report).map(\.exitCode) == c.gateExits)
    }

    /// Five files are named in full; from six on, the rest is "…".
    @Test(arguments: [(5, false), (6, true)])
    func skippedFilesAreNamedUpToFive(_ count: Int, _ shortened: Bool) {
        let files = (1...count).map { "App/F\($0).swift (parse error)" }
        let message = RunReport.Unexamined.skippedFiles(files).message
        #expect(message == "\(count) files could not be mutated: " + files.prefix(5).joined(separator: ", ") + (shortened ? ", …" : ""))
    }

    /// The gate's diagnostic and SARIF's notes are the texts of the same facts, in the same order.
    @Test func theTextsAreThoseOfTheFacts() {
        var report = Self.whole()
        report.checksNotRepeated = ["worker 1", "worker 2 (shard 2/2)"]
        report.warnings = [RunWarning(kind: "unknownKey", message: "no mutant", key: "App/Gone.swift::f()::boundary::0")]
        report.skippedFiles = ["App/B.swift": "parse error", "App/A.swift": "not UTF-8"]
        let texts = [
            "2 files could not be mutated: App/A.swift (not UTF-8), App/B.swift (parse error)",
            "the check for state left by earlier runs on worker 1, worker 2 (shard 2/2) was stopped in the run that --resume continued and cannot be repeated; run again without --resume",
            "1 keys given with --only name no mutant",
        ]
        #expect(report.unexamined == texts)
        #expect(report.unexaminedFacts == [.skippedFiles(["App/A.swift (not UTF-8)", "App/B.swift (parse error)"]),
                                           .checksNotRepeated(["worker 1", "worker 2 (shard 2/2)"]), .unknownKeys(1)])
        let failure = Gate(failUnder: 50).evaluate(report)
        #expect(failure.map(\.message) == ["the gate cannot be confirmed, because not everything could be examined: " + texts.joined(separator: "; ")])
        let notes = SARIFReport(report: report, workspace: nil).runs.first?.invocations.first?.toolExecutionNotifications.map(\.message.text) ?? []
        #expect(notes.count == 3 && zip(notes, texts).allSatisfy { $0.hasPrefix($1 + ".") })
    }
}
