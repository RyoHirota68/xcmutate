import Foundation
import Testing
@testable import MutatorCore
@testable import MutatorRunner

/// The `comment` report: the text of the action's pull-request comment.
@Suite("comment report")
struct CommentReportTests {
    @Test func theCommentStartsWithItsMarkerAndSumsUp() {
        let report = LimitsAndReportingTests.report([(.killed, "App/A.swift", 1, .boundary), (.survived, "App/A.swift", 3, .boundary),
                                                     (.survived, "App/A.swift", 3, .equalityFlip), (.notReached, "App/B.swift", 2, .boundary)])
        let text = CommentReport.render(report)
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        #expect(lines[0] == CommentReport.marker)
        #expect(text.contains("**25.0%** of 4 mutants detected (scope: files): 1 detected, 2 survived, 1 not reached."))
        // One row per line, in the order of the annotations, with the count of the others on the line
        #expect(text.contains("| `App/A.swift:3` | Survived | equality-flip: `>` -> `>=` (+1 on this line) |\n| `App/B.swift:2` | Not reached |"))
    }

    @Test func longListsAreCut() {
        let report = LimitsAndReportingTests.report((1...14).map { (.survived, "App/A.swift", $0, .boundary) })
        let text = CommentReport.render(report)
        #expect(text.components(separatedBy: "| Survived |").count - 1 == 10)
        #expect(text.contains("4 more undetected mutants on 4 other lines: see the job summary."))
    }

    @Test func nothingUndetectedAndNothingRun() {
        #expect(CommentReport.render(LimitsAndReportingTests.report([(.killed, "App/A.swift", 1, .boundary)])).contains("No undetected mutants."))
        #expect(CommentReport.render(ConfigJournalAndReportTests.report([])).contains("No mutants were run (scope: files)."))
    }

    /// A pipe in a change must not end a table cell.
    @Test func pipesAreEscaped() {
        var report = LimitsAndReportingTests.report([(.survived, "App/A.swift", 1, .boundary)])
        report.results[0].mutant.original = "a || b"
        #expect(CommentReport.render(report).contains("`a \\|\\| b`"))
    }
}
