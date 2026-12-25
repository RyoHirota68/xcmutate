import Foundation
@testable import MutatorCore
@testable import MutatorRunner
import Testing

/// The input that a report suggests for a surviving `boundary` mutant of a comparison of a name with an integer
/// literal: read from the recorded expression, never evaluated, and only where it is certain.
@Suite struct BoundaryInputTests {
    private func suggest(_ expression: String, _ op: String) -> String? {
        BoundaryInput.suggestion(expression: expression, operator: op).map { "\($0.name) = \($0.literal)" }
    }

    /// The four operators, either order, parentheses, zero, negative and separated literals, spelt as written.
    @Test func aNameComparedWithAnIntegerLiteral() {
        #expect(suggest("totalPrice >= 5000", ">=") == "totalPrice = 5000")
        #expect(suggest("totalPrice > 5000", ">") == "totalPrice = 5000")
        #expect(suggest("count < 10", "<") == "count = 10")
        #expect(suggest("count <= 10", "<=") == "count = 10")
        #expect(suggest("5_000 <= totalPrice", "<=") == "totalPrice = 5_000")
        #expect(suggest("0 < n", "<") == "n = 0")
        #expect(suggest("delta >= -1", ">=") == "delta = -1")
        #expect(suggest("(-10) < delta", "<") == "delta = -10")
        #expect(suggest("((age)) >= (18)", ">=") == "age = 18")
        #expect(suggest("(age >= 18)", ">=") == "age = 18")
        #expect(suggest("age >= 0018", ">=") == "age = 0018")
    }

    /// Everything else gives nothing, so that the report keeps its general hint.
    @Test func anythingElseGivesNoSuggestion() {
        for (expression, op) in [
            ("a > b", ">"),                         // two names
            ("price > limit + 1", ">"),             // a computation
            ("price + 1 > 10", ">"),
            ("items.count > 3", ">"),               // a member
            ("count() > 3", ">"),                   // a call
            ("self.count > 3", ">"),
            ("x > 0x10", ">"),                      // not decimal
            ("x > 0b101", ">"),
            ("x > 0o17", ">"),
            ("x > 1.5", ">"),                       // not an integer
            ("x > 1e3", ">"),
            ("x > +3", ">"),
            ("x > -y", ">"),
            ("1 < 2", "<"),                         // no name
            ("x >= 5", ">"),                        // not the recorded operator
            ("x == 5", "=="),                       // not a boundary operator
            ("x > 1 && y > 2", ">"),                // more than one comparison
            ("(x, y) > (1, 2)", ">"),
            ("x > 5 ? 1 : 0", ">"),
            ("x >", ">"),                           // does not parse
            ("", ">"),
            ("x > 5; y", ">"),
            ("x > 5\ny < 2", ">"),
        ] {
            #expect(BoundaryInput.suggestion(expression: expression, operator: op) == nil, "\(expression)")
        }
        // Digits outside ASCII count as numbers for Character but are no Swift literal: the text is not repeated
        #expect(BoundaryInput.decimal("1_000") == "1_000")
        #expect(BoundaryInput.decimal("1\u{0662}") == nil)
        #expect(BoundaryInput.decimal("\u{0661}2") == nil)
        #expect(BoundaryInput.decimal("_1") == nil)
    }

    /// The mutants that the generator makes record the comparison as written, so a report can read it.
    @Test func theGeneratorRecordsTheComparison() throws {
        let source = "func fee(totalPrice: Int, other: Int) -> Int {\n    if totalPrice >= 5_000 { return 0 }\n    if other > totalPrice { return 1 }\n    return 500\n}\n"
        let mutants = MutantGenerator(options: GeneratorOptions()).generate(source: source, filePath: "Fee.swift").mutants.filter { $0.operator == .boundary }
        let first = try #require(mutants.first { $0.original == ">=" })
        #expect(ReportText.boundaryInput(first) == "totalPrice = 5_000, where `>=` and `>` differ")
        let second = try #require(mutants.first { $0.original == ">" })
        #expect(ReportText.boundaryInput(second) == nil)
    }

    static func report(expression: String, original: String = ">=", replacement: String = ">") -> RunReport {
        var report = ConfigJournalAndReportTests.report([(.survived, "App/Cart.swift"), (.survived, "App/Cart.swift"), (.survived, "App/Cart.swift"),
                                                         (.notReached, "App/Cart.swift"), (.survived, "App/Cart.swift")])
        for index in report.results.indices {
            report.results[index].mutant.original = original
            report.results[index].mutant.replacement = replacement
            report.results[index].mutant.originalExpression = expression
            report.results[index].mutant.mutatedExpression = expression.replacingOccurrences(of: original, with: replacement)
        }
        report.results[0].infection = .notInfected
        report.results[1].infection = .infected
        report.results[4].narrowedOnly = true
        return report
    }

    /// The next step names the input where nothing in the tests made the values differ, offers it as a candidate when
    /// that is not known, and keeps the assertion first for an infected mutant; NotReached and narrowed survivors keep
    /// their advice.
    @Test func theNextStepNamesTheInputByWhatIsKnown() {
        let report = Self.report(expression: "totalPrice >= 5_000")
        #expect(ReportText.nextStep(report.results[0], report) == "No test input changes this value. Try totalPrice = 5_000, where `>=` and `>` differ, and assert on the result.")
        #expect(ReportText.nextStep(report.results[1], report).hasPrefix("A test input changes this value and no test fails: assert on the result"))
        #expect(!ReportText.nextStep(report.results[1], report).contains("5_000"))
        #expect(ReportText.nextStep(report.results[2], report) == "Test the exact boundary and assert on the result: for example totalPrice = 5_000, where `>=` and `>` differ.")
        #expect(ReportText.nextStep(report.results[3], report) == "Add a test that reaches this code.")
        #expect(ReportText.nextStep(report.results[4], report) == "Run again without --no-recheck-survivors before writing a test.")
        // In a file of a macro target the macro's own advice stays
        var macro = report
        macro.macroTargetFiles = ["App/Cart.swift": "CartMacros"]
        #expect(!ReportText.nextStep(macro.results[0], macro).contains("5_000"))
        // An expression that it cannot read keeps the general hint
        let general = Self.report(expression: "totalPrice >= limit")
        #expect(ReportText.nextStep(general.results[0], general) == "No test input changes this value. Test the exact boundary and assert on the result.")
        #expect(ReportText.nextStep(general.results[2], general) == "Test the exact boundary and assert on the result.")
    }

    /// Each report that shows the next step carries the input, escaped as that report escapes, and only for the
    /// mutant whose comparison it is. The report itself (verdicts, keys, the JSON) is the same before and after.
    @Test func theReportsShowTheInputOnlyForItsMutant() throws {
        var report = ConfigJournalAndReportTests.report([(.survived, "App/Cart.swift"), (.survived, "App/Cart.swift")])
        report.results[0].mutant.original = ">="
        report.results[0].mutant.replacement = ">"
        report.results[0].mutant.originalExpression = "totalPrice >= 5_000"
        report.results[0].infection = .notInfected
        report.results[1].mutant.originalExpression = "weight > limit"
        report.results[1].infection = .notInfected
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let before = try encoder.encode(JSONReport(report: report))
        let agentBefore = try encoder.encode(AgentReport(report: report))

        let input = "Try totalPrice = 5_000, where `>=` and `>` differ, and assert on the result."
        let text = TextReport.render(report)
        #expect(text.components(separatedBy: input).count == 2, "\(text)")
        #expect(text.contains("No test input changes this value. Test the exact boundary and assert on the result."))
        let comment = CommentReport.render(report)
        #expect(comment.components(separatedBy: input).count == 2, "\(comment)")
        let markdown = MarkdownReport.render(report)
        #expect(markdown.components(separatedBy: "totalPrice = 5_000").count <= 2)
        let github = GitHubReport.render(report, workspace: nil)
        #expect(github.components(separatedBy: input).count == 2, "\(github)")
        #expect(XcodeReport.render(report).components(separatedBy: input).count == 2)
        let sarif = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(SARIFReport(report: report, workspace: nil))) as? [String: Any])
        let results = try #require((sarif["runs"] as? [[String: Any]])?.first?["results"] as? [[String: Any]])
        let messages = results.compactMap { ($0["message"] as? [String: Any])?["text"] as? String }
        #expect(messages.filter { $0.contains(input) }.count == 1, "\(messages)")

        #expect(try encoder.encode(JSONReport(report: report)) == before)
        #expect(try encoder.encode(AgentReport(report: report)) == agentBefore)
    }

    /// The example of the issue, run: a pull request changes only the line with `totalPrice >= 5_000`, beside an
    /// unchanged comparison. Tests at 4000 and 6000 pass with and without `>=` → `>`, and the run without mutants
    /// observes that the value never differed (notInfected): the report names `totalPrice = 5_000` for that mutant
    /// only. A test at 5000 then fails with the mutant on and passes without it.
    @Test(.enabled(if: swiftcAvailable), .timeLimit(.minutes(5)))
    func theSuggestedInputDetectsTheMutant() throws {
        let program = """
        func shippingFee(totalPrice: Int, weight: Int) -> Int {
            if weight > 10 { return 1_000 }
            if totalPrice >= 5_000 { return 0 }
            return 500
        }
        func check(_ ok: Bool, _ name: String) { if !ok { print("FAIL \\(name)"); exit(1) } }
        let suite = CommandLine.arguments.dropFirst().first ?? "before"
        check(shippingFee(totalPrice: 4000, weight: 1) == 500, "4000")
        check(shippingFee(totalPrice: 6000, weight: 1) == 0, "6000")
        check(shippingFee(totalPrice: 6000, weight: 11) == 1_000, "heavy")
        if suite == "after" { check(shippingFee(totalPrice: 5000, weight: 1) == 0, "5000") }
        print("ok")

        """
        let source = "import Foundation\n" + program
        // The diff: line 4 of the file (`if totalPrice >= 5_000`), not line 3 (`if weight > 10`)
        let result = FileProcessor(options: GeneratorOptions(), observeInfection: true).process(source: source, file: "main.swift", firstID: 0, changedLines: [4...4])
        let boundaries = result.mutants.filter { $0.operator == .boundary }
        let mutant = try #require(boundaries.first)
        #expect(boundaries.count == 1 && mutant.originalExpression == "totalPrice >= 5_000", "\(boundaries.map(\.originalExpression))")
        try withTemporaryDirectory { directory in
            let build = try compileSwift(result.instrumented, in: directory, name: "shipping")
            try #require(build.status == 0, "\(build.output)")
            let record = directory.appendingPathComponent("infection").path
            FileManager.default.createFile(atPath: record, contents: nil)
            let plain = try #require(runProcess(build.executable, ["before"], environment: [Instrumenter.infectionEnvironmentVariable: record]))
            #expect(plain.status == 0 && plain.output == "ok\n", "\(plain.output)")
            let infection = InfectionRecord.parse(try String(contentsOfFile: record, encoding: .utf8))
            #expect(infection.observed.contains(mutant.id) && !infection.infected.contains(mutant.id))
            // The tests of before pass with the mutant on: it survives, and was never infected
            let on = [Instrumenter.environmentVariable: "\(mutant.id)"]
            #expect(try #require(runProcess(build.executable, ["before"], environment: on)).status == 0)

            var report = ConfigJournalAndReportTests.report([(.survived, "main.swift")])
            report.scope = "diff"
            report.results[0].mutant = mutant
            report.results[0].infection = .notInfected
            let text = TextReport.render(report)
            #expect(text.contains("Try totalPrice = 5_000, where `>=` and `>` differ, and assert on the result."), "\(text)")
            #expect(!text.contains("weight ="))
            #expect(CommentReport.render(report).contains("Try totalPrice = 5_000, where `>=` and `>` differ"))

            // The test at the suggested input: passes without the mutant, fails with it
            #expect(try #require(runProcess(build.executable, ["after"], environment: [:])).status == 0)
            let detected = try #require(runProcess(build.executable, ["after"], environment: on))
            #expect(detected.status == 1 && detected.output.contains("FAIL 5000"), "\(detected.output)")
        }
    }
}
