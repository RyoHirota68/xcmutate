import Foundation
@testable import MutatorCore
@testable import MutatorRunner
import Testing

/// The last report of a run, made once from explicit values (#385).
@Suite struct FinalReportTests {
    static func result(_ id: Int, _ status: MutantStatus) -> MutantResult {
        MutantResult(mutant: ConfigJournalAndReportTests.mutant(id), status: status, killedBy: status == .killed ? ["T/t()"] : [],
                     durationSeconds: nil, attempts: 0, detail: nil)
    }

    static func inputs(_ change: (inout FinalReport) -> Void = { _ in }) -> FinalReport {
        let started = Date(timeIntervalSince1970: 1_800_000_000)
        var inputs = FinalReport(
            scope: "diff", root: "/nonexistent", files: ["App/Cart.swift"], skippedFiles: [:], baseline: nil, durations: RunDurations(),
            results: [result(0, .killed), result(1, .survived)], ignored: [], warnings: [], testSelection: nil, acceptance: nil,
            generator: [], started: started, finished: started.addingTimeInterval(42.5), commit: nil, interrupted: false,
            timeLimitReached: false, gateDecision: nil, sampling: nil, shard: nil, pendingKeys: [], resumedCount: 0, reuse: nil,
            settings: nil, reproduction: nil, excluded: RunReport.Excluded(), macroTargetFiles: [:], filesGiven: false)
        change(&inputs)
        return inputs
    }

    static func json(_ report: RunReport) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return String(decoding: try encoder.encode(report), as: UTF8.self)
    }

    @Test func buildingChangesNothingAndGivesTheSameReport() throws {
        let inputs = Self.inputs()
        let first = inputs.build()
        #expect(try Self.json(first) == Self.json(inputs.build()))
        // One time for the end: the total and the time of finishing agree
        #expect(first.durations.totalSeconds == 42.5)
        #expect(inputs.durations.totalSeconds == RunDurations().totalSeconds)
        #expect(first.startedAt == "2027-01-15T08:00:00Z")
        #expect(first.finishedAt == "2027-01-15T08:00:42Z")
        #expect(first.results.map(\.status) == [.killed, .survived])
        #expect(first.macroTargetFiles == nil)
        // Reports of this version hold the bodies of `@inlinable` functions among their mutants
        #expect(first.inlinableBodies == true)
    }

    @Test func theStateOfAnInterruptedRunIsReportedOnlyWhenItWasInterrupted() {
        let whole = Self.inputs { $0.timeLimitReached = true; $0.gateDecision = "decided" }.build()
        #expect(whole.interrupted == false && whole.timeLimitReached == nil && whole.gateDecidedEarly == nil && whole.gateDecision == nil)
        let cut = Self.inputs { $0.interrupted = true; $0.timeLimitReached = true; $0.gateDecision = "decided"; $0.pendingKeys = ["k"] }.build()
        #expect(cut.interrupted == true && cut.timeLimitReached == true && cut.gateDecidedEarly == true && cut.gateDecision == "decided")
        #expect(cut.pendingKeys == ["k"])
        // Interrupted otherwise (Ctrl-C): neither the time limit nor a decided gate is claimed
        let stopped = Self.inputs { $0.interrupted = true }.build()
        #expect(stopped.interrupted == true && stopped.timeLimitReached == nil && stopped.gateDecidedEarly == nil && stopped.gateDecision == nil)
    }

    @Test func oneWarningForTheMutantsWithoutAnActivationRecord() {
        #expect(FinalReport.notActivatedWarning([Self.result(0, .killed), Self.result(1, .survived)]) == nil)
        #expect(FinalReport.notActivatedWarning([]) == nil)
        let warning = FinalReport.notActivatedWarning([Self.result(0, .notActivated), Self.result(1, .survived), Self.result(2, .notActivated)])
        #expect(warning?.kind == "notActivated")
        #expect(warning?.message == "2 mutants passed without an activation record, although the baseline reached their code; they are not counted as survived. Either a test's path depends on something that differs from the baseline's run (random values, the time, which tests ran before it, as with narrowed tests or a shared process), so that their runs did not reach that code, or the record was not written (a fault of the tool or of the test setup)")
    }
}
