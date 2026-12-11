import Foundation
import Testing
@testable import MutatorCore
@testable import MutatorRunner

/// The summary per declaration: functions that the tests run without checking what the mutants change.
@Suite("Declarations with survivors (pseudo-tested, partly detected)")
struct DeclarationSummaryTests {
    /// A report whose mutants belong to the given declarations (name, first and last line).
    static func report(_ entries: [(MutantStatus, String, Int, Int)], file: String = "App/Cart.swift") -> RunReport {
        var report = ConfigJournalAndReportTests.report(entries.map { ($0.0, file) })
        for (index, entry) in entries.enumerated() {
            report.results[index].mutant.scope = MutantScope(id: entry.1, lines: LineSpan(start: entry.2, end: entry.3))
            report.results[index].mutant.enclosingDecl = entry.1
        }
        return report
    }

    @Test func declarationsAreClassifiedByTheirReachedMutants() {
        let report = Self.report([
            (.survived, "Cart.total()", 2, 5), (.survived, "Cart.total()", 2, 5), (.notReached, "Cart.total()", 2, 5),
            (.killed, "Cart.add(_:)", 7, 9), (.survived, "Cart.add(_:)", 7, 9), (.timeout, "Cart.add(_:)", 7, 9),
            (.killed, "Cart.clear()", 11, 12),
            (.notReached, "Cart.unused()", 14, 15),
            (.accepted, "Cart.log()", 17, 18), (.crash, "Cart.log()", 17, 18),
        ])
        let summaries = report.declarationSummaries
        // Only declarations with a Survived mutant; none detected first
        #expect(summaries.map(\.declaration) == ["Cart.total()", "Cart.add(_:)"])
        #expect(summaries[0] == RunReport.DeclarationSummary(file: "App/Cart.swift", declaration: "Cart.total()", lines: LineSpan(start: 2, end: 5),
                                                            kind: "pseudoTested", detected: 0, survived: 2, notReached: 1, notEvaluated: 0))
        // Timeout counts as detected, as in the scores
        #expect(summaries[1].kind == "partiallyTested")
        #expect(summaries[1].detected == 2)
    }

    /// Overloads have the same name; their line ranges keep them apart, so one's detection does not hide the other's gap.
    @Test func overloadsWithOppositeOutcomesStayApart() {
        let report = Self.report([(.killed, "f(_:)", 1, 3), (.survived, "f(_:)", 5, 7), (.survived, "f(_:)", 5, 7)])
        #expect(report.declarationSummaries.map(\.kind) == ["pseudoTested"])
        #expect(report.declarationSummaries[0].lines == LineSpan(start: 5, end: 7))
    }

    @Test func notEvaluatedMutantsAreCountedApart() {
        let report = Self.report([(.survived, "Cart.total()", 2, 5), (.survived, "Cart.total()", 2, 5), (.runnerError, "Cart.total()", 2, 5), (.compileError, "Cart.total()", 2, 5)])
        #expect(report.declarationSummaries[0].notEvaluated == 2)
        #expect(report.declarationSummaries[0].kind == "pseudoTested")
        #expect(TextReport.render(report).contains("App/Cart.swift:2 Cart.total() (2 survived, 2 not evaluated)"))
    }

    /// A diff or a sample does not run every mutant of a declaration: the reports say so beside the list.
    @Test func theReportsSayWhenNotAllMutantsWereRun() {
        var report = Self.report([(.survived, "Cart.total()", 2, 5), (.survived, "Cart.total()", 2, 5)])
        #expect(!report.declarationsIncomplete)
        #expect(MarkdownReport.render(report).contains("Only the mutants of this run count, and only the operators that were on"))
        report.scope = "diff"
        #expect(report.declarationsIncomplete)
        #expect(TextReport.render(report).contains("Only the mutants of this run count (not all mutants of these declarations were run: changed lines only)"))
        report.scope = "files"
        report.interrupted = true
        #expect(MarkdownReport.render(report).contains("(not all mutants of these declarations were run: the run was cut short)"))
    }

    @Test func theReportsListTheDeclarations() throws {
        let report = Self.report([(.survived, "Cart.total()", 2, 5), (.survived, "Cart.total()", 2, 5), (.killed, "Cart.add(_:)", 7, 9), (.survived, "Cart.add(_:)", 7, 9)])
        let text = TextReport.render(report)
        #expect(text.contains("Reached, none detected (pseudo-tested): the tests run these and check nothing that the mutants change:\n  App/Cart.swift:2 Cart.total() (2 survived)"))
        #expect(text.contains("Reached, partly detected:\n  App/Cart.swift:7 Cart.add(_:) (1 survived, 1 detected)"))
        let markdown = MarkdownReport.render(report)
        #expect(markdown.contains("| `Cart.total()` | `App/Cart.swift:2` | **pseudo-tested** | 2 | 0 | 0 | 0 |"))
        #expect(markdown.contains("| `Cart.add(_:)` | `App/Cart.swift:7` | partly | 1 | 1 | 0 | 0 |"))
        let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(JSONReport(report: report))) as? [String: Any]
        let declarations = json?["declarations"] as? [[String: Any]]
        #expect(declarations?.map { $0["kind"] as? String } == ["pseudoTested", "partiallyTested"])
        #expect(json?["declarationsIncomplete"] as? Bool == false)
        // Nothing survived: no section
        let clean = Self.report([(.killed, "Cart.total()", 2, 5)])
        #expect(!TextReport.render(clean).contains("pseudo-tested"))
        #expect(!MarkdownReport.render(clean).contains("### Per declaration"))
    }

    /// One surviving mutant with nothing detected is one gap, not a declaration whose tests check nothing.
    @Test func oneSurvivorAloneIsNotPseudoTested() {
        let report = Self.report([(.survived, "isExpensive(_:)", 1, 3), (.killed, "label(for:)", 5, 7)])
        #expect(report.declarationSummaries.isEmpty)
        #expect(!TextReport.render(report).contains("pseudo-tested"))
        // With a detected mutant beside it, it is partly detected
        let partly = Self.report([(.survived, "isExpensive(_:)", 1, 3), (.killed, "isExpensive(_:)", 1, 3)])
        #expect(partly.declarationSummaries.map(\.kind) == ["partiallyTested"])
    }
}
