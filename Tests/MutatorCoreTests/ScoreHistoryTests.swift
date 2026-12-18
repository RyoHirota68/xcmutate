import Foundation
import Testing
@testable import MutatorCore
@testable import MutatorRunner

/// `--history`: one line per run, and the change since the last comparable run.
struct ScoreHistoryTests {
    static func report(killed: Int, survived: Int, scope: String = "all", operators: [String] = ["--operators", "boundary"]) -> RunReport {
        var report = ConfigJournalAndReportTests.report(Array(repeating: (MutantStatus.killed, "App/Cart.swift"), count: killed)
                                                        + Array(repeating: (MutantStatus.survived, "App/Cart.swift"), count: survived))
        report.scope = scope
        report.reproduction = RunReport.Reproduction(mutantArguments: operators, projectArguments: [], directory: "")
        return report
    }

    @Test func aRunIsComparedWithTheLastComparableOne() throws {
        let first = ScoreHistory.entry(for: Self.report(killed: 6, survived: 4), targets: [])
        var other = ScoreHistory.entry(for: Self.report(killed: 1, survived: 9, operators: ["--operators", "negation"]), targets: [])
        other.finishedAt = "2026-11-21T10:05:00Z"
        let now = ScoreHistory.entry(for: Self.report(killed: 8, survived: 2), targets: [])
        // The run with other operators is skipped: 80 % against the 60 % of the first
        let change = try #require(ScoreHistory.change(of: now, after: [first, other]))
        #expect(abs(change.points - 20) < 1e-9)
        #expect(change.previous.score == 0.6 && change.previous.mutants == 10 && change.previous.commit == "0123456789abcdef")
        #expect(change.withinSampleNoise == nil)
        #expect(ScoreHistory.sentence(change) == "Change since the last comparable run (2026-11-20 at 0123456, 60.0% of 10 mutants): +20.0 points.")
        // Other named paths, a diff, an incomplete earlier run, or no earlier run: nothing to compare
        #expect(ScoreHistory.change(of: ScoreHistory.entry(for: Self.report(killed: 8, survived: 2), targets: ["Sources/App"]), after: [first]) == nil)
        #expect(ScoreHistory.change(of: ScoreHistory.entry(for: Self.report(killed: 8, survived: 2, scope: "diff"), targets: []), after: [first]) == nil)
        var cut = first
        cut.complete = false
        #expect(ScoreHistory.change(of: now, after: [cut]) == nil)
        #expect(ScoreHistory.change(of: now, after: []) == nil)
        // A run that was cut short is not compared either
        var interrupted = Self.report(killed: 8, survived: 2)
        interrupted.interrupted = true
        #expect(ScoreHistory.change(of: ScoreHistory.entry(for: interrupted, targets: []), after: [first]) == nil)
        // Without the arguments that make mutants (a merge of shards started differently), nothing is compared
        var unknown = Self.report(killed: 8, survived: 2)
        unknown.reproduction = nil
        #expect(ScoreHistory.change(of: ScoreHistory.entry(for: unknown, targets: []), after: [first]) == nil)
    }

    @Test func samplesSayWhetherTheirIntervalsOverlap() throws {
        var before = Self.report(killed: 30, survived: 20)
        before.sampling = RunReport.Sampling(limit: 50, candidates: 500)
        var after = Self.report(killed: 33, survived: 17)
        after.sampling = RunReport.Sampling(limit: 50, candidates: 500)
        let fifty = ["--max-mutants 50"]
        let change = try #require(ScoreHistory.change(of: ScoreHistory.entry(for: after, targets: fifty), after: [ScoreHistory.entry(for: before, targets: fifty)]))
        #expect(change.withinSampleNoise == true)
        #expect(ScoreHistory.sentence(change).hasSuffix("+6.0 points; both are samples and their 95% intervals overlap, so the change may be the difference between the samples."))
        // Another --max-mutants is another series
        #expect(ScoreHistory.change(of: ScoreHistory.entry(for: after, targets: ["--max-mutants 100"]), after: [ScoreHistory.entry(for: before, targets: fifty)]) == nil)
        // The same --max-mutants, once below the limit (no sample) and once above: compared
        let small = Self.report(killed: 30, survived: 15)
        #expect(ScoreHistory.change(of: ScoreHistory.entry(for: after, targets: fifty), after: [ScoreHistory.entry(for: small, targets: fifty)]) != nil)
        // Other exclusions are another series
        #expect(ScoreHistory.change(of: ScoreHistory.entry(for: after, targets: fifty + ["--exclude Sources/Legacy/**"]), after: [ScoreHistory.entry(for: before, targets: fifty)]) == nil)
    }

    @Test func anotherVersionOfTheToolIsNamed() throws {
        var then = ScoreHistory.entry(for: Self.report(killed: 6, survived: 4), targets: [])
        then.tool = "0.1.0"
        let change = try #require(ScoreHistory.change(of: ScoreHistory.entry(for: Self.report(killed: 8, survived: 2), targets: []), after: [then]))
        #expect(change.previous.otherTool == "0.1.0")
        #expect(ScoreHistory.sentence(change).hasSuffix("+20.0 points; that run used xcmutate 0.1.0, and another version can make or choose other mutants."))
    }

    /// A history file inside the repository does not make the tree dirty; another untracked file does.
    @Test func theHistoryFileDoesNotMakeTheTreeDirty() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("xcmutate-history-git-\(UUID().uuidString)").resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        for args in [["init", "-q"], ["-c", "user.name=t", "-c", "user.email=t@example.invalid", "commit", "-q", "--allow-empty", "-m", "x"]] {
            _ = try Subprocess.capture(["git", "-C", root.path] + args, timeout: 60)
        }
        let history = root.appendingPathComponent("mutation-history.jsonl")
        try Data("{}\n".utf8).write(to: history)
        #expect(RunSession.commit(of: root, ignoring: [history.path])?.dirty == false)
        #expect(RunSession.commit(of: root)?.dirty == true)
        try Data("x".utf8).write(to: root.appendingPathComponent("Other.swift"))
        #expect(RunSession.commit(of: root, ignoring: [history.path])?.dirty == true)
    }

    @Test func theFileIsAppendedToAndReadBack() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("xcmutate-history-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("sub/history.jsonl")
        let entry = ScoreHistory.entry(for: Self.report(killed: 6, survived: 4), targets: [])
        try ScoreHistory.append(entry, to: file)
        // A last line without its line break (a job cut short while writing), then a line of a later version
        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("{\"version\":2}\n{\"broken".utf8))
        try handle.close()
        try ScoreHistory.append(entry, to: file)
        let text = try String(contentsOf: file, encoding: .utf8)
        #expect(text.split(separator: "\n").count == 4)
        let read = ScoreHistory.read(text)
        #expect(read.entries == [entry, entry])
        #expect(read.unreadable == 2)
    }

    @Test func theReportsSayTheChange() throws {
        var report = Self.report(killed: 8, survived: 2)
        report.scoreChange = ScoreHistory.Change(previous: .init(finishedAt: "2026-11-19T10:00:00Z", commit: "abcdef0123", score: 0.75, mutants: 12),
                                                 points: 5, mutants: 10, withinSampleNoise: nil)
        let sentence = "Change since the last comparable run (2026-11-19 at abcdef0, 75.0% of 12 mutants): +5.0 points."
        #expect(TextReport.render(report).contains(sentence))
        #expect(MarkdownReport.render(report).contains(sentence))
        #expect(CommentReport.render(report).contains(sentence))
        let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(JSONReport(report: report))) as? [String: Any]
        #expect((json?["scoreChange"] as? [String: Any])?["points"] as? Double == 5)
        let plain = try JSONSerialization.jsonObject(with: JSONEncoder().encode(JSONReport(report: Self.report(killed: 1, survived: 1)))) as? [String: Any]
        #expect(plain?["scoreChange"] == nil)
        // Down, and no change
        report.scoreChange?.points = -2.5
        #expect(TextReport.render(report).contains("−2.5 points."))
        report.scoreChange?.points = 0
        #expect(TextReport.render(report).contains("±0.0 points."))
    }
}
