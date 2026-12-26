import Foundation
import Testing

/// scripts/operator-app-campaign.py on the runs of scripts/fixtures/operator-app-campaign: two selection runs of one
/// project, with a mutant without a time, a reused verdict, an accepted mutant, compile errors of both kinds, two
/// survivors of one gap, an unevaluated mutant and operators with too few observations, and a validation run of another
/// project that reached its time limit.
@Suite struct OperatorAppCampaignTests {
    static let script = repositoryRoot.appendingPathComponent("scripts/operator-app-campaign.py").path
    static let fixtures = repositoryRoot.appendingPathComponent("scripts/fixtures/operator-app-campaign")

    static func run(_ arguments: [String], campaign: URL = fixtures) throws -> (status: Int32, output: String) {
        try #require(runProcess("/usr/bin/python3", [script, campaign.path] + arguments))
    }

    static func summary() throws -> [String: Any] {
        let result = try run(["--json", "-"])
        #expect(result.status == 0, "\(result.output)")
        return try #require(try JSONSerialization.jsonObject(with: Data(result.output.utf8)) as? [String: Any])
    }

    static func operators() throws -> [String: [String: Any]] {
        try #require(try summary()["operators"] as? [String: [String: Any]])
    }

    static func rows(_ option: String) throws -> [[String: Any]] {
        try withTemporaryDirectory { directory in
            let file = directory.appendingPathComponent("rows.jsonl")
            let result = try run([option, file.path])
            #expect(result.status == 0, "\(result.output)")
            return try String(contentsOf: file, encoding: .utf8).split(separator: "\n").map {
                try #require(try JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any])
            }
        }
    }

    static func number(_ value: Any?) -> Double? { (value as? NSNumber)?.doubleValue }

    /// The counts of one operator over the selection runs: own and collateral compile errors apart, a reused verdict
    /// and a mutant without a time left out of the time, the validation run left out.
    @Test func countsEachOperatorOverTheSelectionRuns() throws {
        let operators = try Self.operators()
        let boundary = try #require(operators["boundary"])
        #expect(Self.number(boundary["generated"]) == 6 && Self.number(boundary["reached"]) == 6 && Self.number(boundary["survived"]) == 4)
        // 10 + 12 + 8 + 6 + 20 seconds, the survivor without a time counted apart
        #expect(Self.number(boundary["seconds"]) == 56 && Self.number(boundary["untimed"]) == 1)
        let guardRemoval = try #require(operators["guard-removal"])
        #expect(Self.number(guardRemoval["compile_direct"]) == 1 && Self.number(guardRemoval["compile_collateral"]) == 1)
        let equality = try #require(operators["equality-flip"])
        #expect(Self.number(equality["reused"]) == 1 && Self.number(equality["seconds"]) == 4 && Self.number(equality["unresolved"]) == 1)
        #expect(Self.number(equality["not_reached"]) == 1)
        // A reused verdict took no time here: the own time of the operator's mutants is a lower bound
        #expect(equality["seconds_per_gap_is_lower_bound"] as? Bool == true)
    }

    /// Two survivors of one missing check are one gap; an actionable survivor without a gap is a gap of its own; the
    /// gaps of the validation run are not counted.
    @Test func survivorsOfOneMissingCheckAreOneGap() throws {
        let summary = try Self.summary()
        let boundary = try #require((summary["operators"] as? [String: [String: Any]])?["boundary"])
        #expect(Self.number(boundary["distinct_gaps"]) == 2 && Self.number(boundary["seconds_per_gap"]) == 28)
        let review = try #require(boundary["review"] as? [String: Any])
        #expect(Self.number(review["actionable"]) == 3 && Self.number(review["unreviewed"]) == 1)
        let gaps = try #require(summary["gaps"] as? [String: Any])
        // Setup 2 + 5 + 100 + 30 + 20 (final baseline) + 10 (startup runs) s and 0 + 4 + 80 s (the second run has no
        // baseline time), mutants 39 + 108 s
        #expect(Self.number(gaps["distinct"]) == 2 && Self.number(gaps["setup_seconds"]) == 251 && Self.number(gaps["mutant_seconds"]) == 147)
        // A line for a key that no run has, and one for a mutant that was killed since: neither names a survivor
        #expect(summary["reviews_not_found"] as? [String] == ["AppA\tcart-discounts\tSources/App/Cart.swift::gone()::boundary::0000",
                                                              "AppA\tcart-discounts\tSources/App/Cart.swift::total()::boundary::0000"])
        // The cost is the runs' wall-clock time, 400 + 300 s; the resumed run leaves out its earlier part
        #expect(Self.number(gaps["total_seconds"]) == 700 && Self.number(gaps["seconds_per_gap"]) == 350 && gaps["total_partial"] as? Bool == true)
        // From the mutants' own times, with a survivor without one
        #expect(boundary["seconds_per_gap_is_lower_bound"] as? Bool == true)
    }

    /// The rule of docs/operators.md: too few reached mutants decide nothing; a share of equivalent mutants above 10%
    /// asks for a revisit; unreviewed survivors that could cross it leave the review incomplete.
    /// Mutants removed with another one were not built alone, so they bound the share that does not compile from above;
    /// an accepted mutant is equivalent. Every verdict names the selection run that covers only part of its selection.
    @Test func comparesEachOperatorWithTheRule() throws {
        let operators = try Self.operators()
        let note = " (on incomplete runs: appa-1 (unevaluated, collateral), appa-2 (collateral, skippedFiles))"
        func verdict(_ name: String) -> String { operators[name]?["verdict"] as? String ?? "" }
        #expect(verdict("boundary") == "too few observations (6 reached, the rule needs 20)" + note)
        #expect(verdict("logical-connector") == "meets the rule" + note)
        #expect(verdict("return-value") == "revisit: 15% of the reached are equivalent (at most 10%)" + note)
        // One unreviewed and one uncertain survivor: either could be equivalent
        #expect(verdict("negation-removal").hasPrefix("review incomplete: 2 unreviewed or uncertain survivors"))
        #expect(verdict("condition-negation") == "unknown: up to 9.1% may not compile (2 removed with another mutant were not built alone; at most 5.0%)" + note)
        #expect(Self.number(operators["logical-connector"]?["compile_share"]).map { abs($0 - 1.0 / 23) < 1e-9 } == true)
        // The accepted mutant that ran is an equivalent survivor; the one that never ran was not reached
        let logical = try #require(operators["logical-connector"])
        let accepted = try #require(logical["review"] as? [String: Any])
        #expect(Self.number(accepted["equivalent"]) == 1 && Self.number(accepted["unreviewed"]) == 0)
        #expect(Self.number(logical["reached"]) == 21 && Self.number(logical["not_reached"]) == 1)
    }

    /// The runs table names why a report covers only part of its selection; a validation run's reasons decide no verdict.
    @Test func marksTheRunsThatCoverPartOfTheirSelection() throws {
        let runs = try #require(try Self.summary()["runs"] as? [[String: Any]])
        let reasons = Dictionary(uniqueKeysWithValues: runs.map { ($0["run"] as? String ?? "", $0["incomplete"] as? [String] ?? []) })
        #expect(reasons == ["appa-1": ["unevaluated", "collateral"], "appa-2": ["collateral", "skippedFiles"], "appb-1": ["timeLimit"]])
        // The run continued with --resume: the setup of its earlier part is not in its report
        #expect(runs.first { $0["run"] as? String == "appa-2" }.flatMap { Self.number($0["resumed"]) } == 5)
    }

    /// A second run of one diff would count its mutants twice, and one with the other purpose would let the labels of
    /// the validation into the selection.
    @Test func refusesADiffListedTwice() throws {
        try withTemporaryDirectory { directory in
            let campaign = directory.appendingPathComponent("campaign")
            try FileManager.default.copyItem(at: Self.fixtures, to: campaign)
            let runs = campaign.appendingPathComponent("runs.tsv")
            let lines = try String(contentsOf: runs, encoding: .utf8).split(separator: "\n")
            let again = lines[1].replacingOccurrences(of: "appa-1\t", with: "appa-1-again\t").replacingOccurrences(of: "\tselection\t", with: "\tvalidation\t")
            try (lines + [Substring(again)]).joined(separator: "\n").appending("\n").write(to: runs, atomically: true, encoding: .utf8)
            let result = try Self.run([], campaign: campaign)
            #expect(result.status == 1 && result.output.contains("runs.tsv lines 2 and 5: the diff cart-discounts of AppA is listed twice"), "\(result.output)")
        }
    }

    @Test(arguments: [("AppA\t\tkey\tequivalent\t\t\t", "review.tsv line 14: no diff"),
                      ("AppA\tcart-discounts\tSources/App/Cart.swift::load()::guard-removal::0000\tactionable\tG3\t\t",
                       "review.tsv lines 4 and 14: the survivor Sources/App/Cart.swift::load()::guard-removal::0000 of cart-discounts is reviewed twice")])
    func refusesAReviewLineWithoutItsSurvivorOrTwice(line: String, message: String) throws {
        try withTemporaryDirectory { directory in
            let campaign = directory.appendingPathComponent("campaign")
            try FileManager.default.copyItem(at: Self.fixtures, to: campaign)
            let review = campaign.appendingPathComponent("review.tsv")
            try (String(contentsOf: review, encoding: .utf8) + line + "\n").write(to: review, atomically: true, encoding: .utf8)
            let result = try Self.run([], campaign: campaign)
            #expect(result.status == 1 && result.output.contains(message), "\(result.output)")
        }
    }

    /// The rule per project as well, each with the incomplete runs of its own.
    @Test func comparesEachOperatorWithTheRulePerProject() throws {
        let rows = try #require(try Self.summary()["operators_by_project"] as? [[String: Any]])
        let returnValue = try #require(rows.first { $0["project"] as? String == "AppA" && $0["operator"] as? String == "return-value" })
        #expect(returnValue["verdict"] as? String == "revisit: 15% of the reached are equivalent (at most 10%) (on incomplete runs: appa-1 (unevaluated, collateral), appa-2 (collateral, skippedFiles))")
        // The validation project has no rows here
        #expect(!rows.contains { $0["project"] as? String == "AppB" })
    }

    /// A journal that a later run in the same work directory wrote gives no order for this one.
    @Test func ignoresTheJournalOfAnotherRun() throws {
        try withTemporaryDirectory { directory in
            let campaign = directory.appendingPathComponent("campaign")
            try FileManager.default.copyItem(at: Self.fixtures, to: campaign)
            let journal = campaign.appendingPathComponent("journals/appa-1.jsonl")
            let text = try String(contentsOf: journal, encoding: .utf8).replacingOccurrences(of: "2026-12-27T00:00:00Z", with: "2026-12-27T01:00:00Z")
            try text.write(to: journal, atomically: true, encoding: .utf8)
            let result = try Self.run(["--json", "-"], campaign: campaign)
            let summary = try #require(try JSONSerialization.jsonObject(with: Data(result.output.utf8)) as? [String: Any])
            let runs = try #require(summary["runs"] as? [[String: Any]])
            #expect(runs.first { $0["run"] as? String == "appa-1" }?["order_observed"] as? Bool == false)
        }
    }

    /// A report of some keys only is not a run of the diff; a merge of shards adds up the times of its shards.
    @Test func refusesAReportOfSomeKeysAndMarksMergedShards() throws {
        try withTemporaryDirectory { directory in
            let campaign = directory.appendingPathComponent("campaign")
            try FileManager.default.copyItem(at: Self.fixtures, to: campaign)
            let report = campaign.appendingPathComponent("reports/appa-2.json")
            var fields = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: report)) as? [String: Any])
            fields["mergedShards"] = 3
            try JSONSerialization.data(withJSONObject: fields).write(to: report)
            let merged = try Self.run(["--json", "-"], campaign: campaign)
            let summary = try #require(try JSONSerialization.jsonObject(with: Data(merged.output.utf8)) as? [String: Any])
            #expect((summary["gaps"] as? [String: Any])?["total_summed_over_shards"] as? Bool == true)
            fields["scope"] = "retry"
            try JSONSerialization.data(withJSONObject: fields).write(to: report)
            let retry = try Self.run([], campaign: campaign)
            #expect(retry.status == 1 && retry.output.contains("reports/appa-2.json: a report of scope retry holds only the mutants it was given"), "\(retry.output)")
        }
    }

    @Test func refusesARunListedTwice() throws {
        try withTemporaryDirectory { directory in
            let campaign = directory.appendingPathComponent("campaign")
            try FileManager.default.copyItem(at: Self.fixtures, to: campaign)
            let runs = campaign.appendingPathComponent("runs.tsv")
            let lines = try String(contentsOf: runs, encoding: .utf8).split(separator: "\n")
            try (lines + [lines[1]]).joined(separator: "\n").appending("\n").write(to: runs, atomically: true, encoding: .utf8)
            let result = try Self.run([], campaign: campaign)
            #expect(result.status == 1 && result.output.contains("runs.tsv lines 2 and 5: the run appa-1 is listed twice"), "\(result.output)")
        }
    }

    /// A journal of a run that was stopped can end in the middle of a character: the order holds up to the last line.
    @Test func readsAJournalThatEndsInTheMiddleOfACharacter() throws {
        try withTemporaryDirectory { directory in
            let campaign = directory.appendingPathComponent("campaign")
            try FileManager.default.copyItem(at: Self.fixtures, to: campaign)
            let journal = try FileHandle(forWritingTo: campaign.appendingPathComponent("journals/appa-1.jsonl"))
            journal.seekToEndOfFile()
            journal.write(Data("{\"settled\": {\"key\": \"テスト".utf8).dropLast(2))
            try journal.close()
            let result = try Self.run(["--json", "-"], campaign: campaign)
            #expect(result.status == 0, "\(result.output)")
        }
    }

    @Test func refusesARunWithoutAProjectOrADiff() throws {
        try withTemporaryDirectory { directory in
            let campaign = directory.appendingPathComponent("campaign")
            try FileManager.default.copyItem(at: Self.fixtures, to: campaign)
            let runs = campaign.appendingPathComponent("runs.tsv")
            let text = try String(contentsOf: runs, encoding: .utf8).replacingOccurrences(of: "\tcheckout-rules\t", with: "\t\t")
            try text.write(to: runs, atomically: true, encoding: .utf8)
            let result = try Self.run([], campaign: campaign)
            #expect(result.status == 1 && result.output.contains("runs.tsv line 3: no diff"), "\(result.output)")
        }
    }

    /// One row per mutant; a value that the inputs do not hold is null and named in `missing`, except the time and the
    /// order of a mutant that did not run. The labels of the validation run stay out of these rows.
    @Test func exportsARowPerMutantWithWhatIsMissing() throws {
        let rows = try Self.rows("--rows")
        #expect(rows.count == 100)
        func row(_ name: String) -> [String: Any]? { rows.first { ($0["key"] as? String)?.contains("::\(name)::") == true } }
        let first = try #require(row("discountLimit()"))
        #expect(Self.number(first["execution_order"]) == 0 && first["gap"] as? String == "G1" && first["review_label"] as? String == "actionable")
        #expect(first["kind"] as? String == "survived" && first["shared_process"] as? Bool == false)
        let untimed = try #require(row("rounding()"))
        #expect(untimed["missing"] as? [String] == ["duration_seconds", "execution_order"] && untimed["review_label"] as? String == "unreviewed")
        let reused = try #require(row("contains()"))
        #expect(reused["duration_seconds"] is NSNull && reused["missing"] as? [String] == [])
        let noVersion = try #require(row("tax()"))
        #expect(noVersion["missing"] as? [String] == ["tool_version", "exclusions", "execution_order"] && noVersion["gap"] as? String == "key:Sources/App/Cart.swift::tax()::boundary::0000")
        #expect(first["run"] as? String == "appa-1" && first["test_settings"] as? String == "--select-tests reach" && first["exclusions"] as? String == "Tests/UITests")
        // Settled twice in the journal: the later record takes its place, as the tool reads it
        #expect(Self.number(row("total()")?["execution_order"]) == 3)
        let validation = try #require(row("price()"))
        #expect(validation["purpose"] as? String == "validation" && validation["review_label"] as? String == "withheld" && validation["gap"] is NSNull)
        let withLabels = try Self.rows("--validation-rows")
        #expect(withLabels.count == 2 && withLabels.first?["review_label"] as? String == "actionable" && withLabels.first?["gap"] as? String == "V1")
    }

    @Test func refusesAReviewLabelOutsideTheThree() throws {
        try withTemporaryDirectory { directory in
            let campaign = directory.appendingPathComponent("campaign")
            try FileManager.default.copyItem(at: Self.fixtures, to: campaign)
            let review = campaign.appendingPathComponent("review.tsv")
            // After a comment line: the number is the line's in the file
            try (String(contentsOf: review, encoding: .utf8) + "# reviewed later\nAppA\tcart-discounts\tkey\tgap\t\t\t\n").write(to: review, atomically: true, encoding: .utf8)
            let result = try Self.run([], campaign: campaign)
            #expect(result.status == 1 && result.output.contains("review.tsv line 15: label is one of actionable, equivalent, uncertain, not 'gap'"), "\(result.output)")
        }
    }
}
