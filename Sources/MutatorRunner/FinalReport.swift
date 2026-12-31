import Foundation
import MutatorCore

/// The last report of a run, made once from explicit values (#385, step 1).
///
/// `RunSession.run()` changes its results and warnings in a fixed order (acceptance, then what the infection run
/// observed, then the warning about NotActivated), and then builds the report with `build`, which changes nothing.
struct FinalReport {
    var scope: String
    var root: String
    var files: [String]
    var skippedFiles: [String: String]
    var baseline: RunReport.Baseline?
    var durations: RunDurations
    /// The results of the selected mutants, in their order.
    var results: [MutantResult]
    var ignored: [IgnoredMutant]
    var warnings: [RunWarning]
    var testSelection: RunReport.TestSelection?
    var acceptance: RunReport.Acceptance?
    var generator: [String]
    var started: Date
    var finished: Date
    var commit: RunReport.Commit?
    var interrupted: Bool
    var timeLimitReached: Bool
    var gateDecision: String?
    var stoppedCheck: RunEnd.Phase? = nil
    var checksNotRepeated: [String] = []
    var sampling: RunReport.Sampling?
    var shard: RunReport.Shard?
    var pendingKeys: [String]
    var resumedCount: Int
    var reuse: RunReport.ReuseSummary?
    var settings: RunReport.Settings?
    var reproduction: RunReport.Reproduction?
    var excluded: RunReport.Excluded
    var macroTargetFiles: [String: String]
    var filesGiven: Bool
    /// What was asked of the run beyond what the report records, for its next step (`NextStep`); nil: none is given.
    var requested: NextStep.Requested? = nil

    /// The report. Pure: the same values give the same report.
    func build() -> RunReport {
        var durations = durations
        durations.totalSeconds = finished.timeIntervalSince(started)
        var report = RunReport(inlinableBodies: true, scope: scope, root: root, files: files, skippedFiles: skippedFiles, baseline: baseline,
                               durations: durations, results: results, ignored: ignored, warnings: warnings,
                               testSelection: testSelection, acceptance: acceptance, generator: generator)
        let formatter = ISO8601DateFormatter()
        report.startedAt = formatter.string(from: started)
        report.finishedAt = formatter.string(from: finished)
        report.commit = commit
        report.interrupted = interrupted
        report.timeLimitReached = interrupted && timeLimitReached ? true : nil
        report.gateDecidedEarly = interrupted && gateDecision != nil ? true : nil
        report.gateDecision = interrupted ? gateDecision : nil
        report.stoppedCheck = interrupted ? stoppedCheck?.rawValue : nil
        report.checksNotRepeated = checksNotRepeated.isEmpty ? nil : checksNotRepeated
        report.sampling = sampling
        report.shard = shard
        report.pendingKeys = pendingKeys
        report.resumedCount = resumedCount
        report.reuse = reuse
        report.settings = settings
        report.reproduction = reproduction
        report.excluded = excluded
        report.macroTargetFiles = macroTargetFiles.isEmpty ? nil : macroTargetFiles
        report.filesGiven = filesGiven
        // From the report as it stands: the step reads only what the report says
        report.nextStep = requested.flatMap { NextStep.decide(report, $0) }
        return report
    }

    /// The warning about mutants whose tests passed without an activation record, from the selected results.
    static func notActivatedWarning(_ results: [MutantResult]) -> RunWarning? {
        let count = results.filter { $0.status == .notActivated }.count
        guard count > 0 else { return nil }
        return RunWarning(kind: "notActivated", message: "\(count) mutants passed without an activation record, although the baseline reached their code; they are not counted as survived. Either a test's path depends on something that differs from the baseline's run (random values, the time, which tests ran before it, as with narrowed tests or a shared process), so that their runs did not reach that code, or the record was not written (a fault of the tool or of the test setup)")
    }
}
