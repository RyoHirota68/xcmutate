import Foundation
@testable import MutatorCore
@testable import MutatorRunner
import Testing

/// `run --retry-unresolved`: reading the gaps of an earlier report, and what became of each of them. The runs
/// themselves are checked by `scripts/verify-retry-unresolved.sh`.
@Suite struct RetryUnresolvedTests {
    static func result(_ key: String, _ status: String, file: String = "A.swift", line: Int = 3) -> [String: Any] {
        ["mutant": ["key": key, "file": file, "start": ["line": line, "column": 1]], "status": status]
    }

    static func data(_ results: [[String: Any]], _ extra: [String: Any] = [:]) -> Data {
        var json: [String: Any] = ["results": results, "keyVersion": MutantKeyScheme.version, "scope": "diff",
                                   "tool": ["name": ToolInfo.name, "version": "0.21.0"], "commit": ["sha": "0123456789abcdef0123", "dirty": false]]
        json.merge(extra) { _, new in new }
        return try! JSONSerialization.data(withJSONObject: json, options: [.sortedKeys])
    }

    /// Survived and NotReached are the gaps, each key once; Accepted and the mutants with a verdict are not.
    @Test func theGapsAreTheSurvivedAndNotReachedMutants() throws {
        let source = try RetryUnresolved.read(Self.data([
            Self.result("A.swift::f()::boundary::1", "Survived"),
            Self.result("A.swift::f()::boundary::1", "Survived"),
            Self.result("B.swift::g()::return-value::2", "NotReached", file: "B.swift", line: 7),
            Self.result("A.swift::f()::boundary::3", "Accepted"),
            Self.result("A.swift::f()::boundary::4", "Killed"),
            Self.result("A.swift::f()::boundary::5", "CompileError"),
        ]))
        #expect(source.gaps == [
            RetryUnresolved.Gap(key: "A.swift::f()::boundary::1", file: "A.swift", line: 3, status: "Survived"),
            RetryUnresolved.Gap(key: "B.swift::g()::return-value::2", file: "B.swift", line: 7, status: "NotReached"),
        ])
        #expect(source.duplicateKeys == 1)
        #expect(source.acceptedThen == 1)
        #expect(source.scope == "diff")
        #expect(source.commit == "0123456789abcdef0123")
        #expect(source.toolVersion == "0.21.0")
        #expect(source.notExaminedThen.isEmpty)
        // A report of changed lines without `filesGiven`: whether files were given is not known
        #expect(source.namedFiles)
        #expect(try RetryUnresolved.read(Self.data([], ["scope": "files"])).namedFiles)
        #expect(try RetryUnresolved.read(Self.data([], ["scope": "only"])).namedFiles)
        #expect(try !RetryUnresolved.read(Self.data([], ["scope": "retry"])).namedFiles)
        #expect(try RetryUnresolved.read(Self.data([], ["scope": "retry", "filesGiven": true])).namedFiles)
        #expect(try !RetryUnresolved.read(Self.data([], ["scope": "all"])).namedFiles)
    }

    /// A partial earlier report: what it did not examine is described, and none of it is a gap.
    @Test func whatTheEarlierRunDidNotExamineIsDescribedApart() throws {
        let source = try RetryUnresolved.read(Self.data([
            Self.result("A.swift::f()::boundary::1", "Survived"),
            Self.result("A.swift::f()::boundary::2", "RunnerError"),
            Self.result("A.swift::f()::boundary::3", "NotActivated"),
            Self.result("A.swift::f()::boundary::7", "CompileError").merging(["collateral": true]) { _, new in new },
            Self.result("A.swift::f()::boundary::8", "CompileError"),
        ], ["interrupted": true, "timeLimitReached": true, "pendingKeys": ["A.swift::f()::boundary::4", "A.swift::f()::boundary::5"],
            "sampling": ["limit": 3, "candidates": 4, "omittedKeys": ["A.swift::f()::boundary::6"]],
            "skippedFiles": ["C.swift": "parse-error"]]))
        #expect(source.gaps.map(\.key) == ["A.swift::f()::boundary::1"])
        #expect(source.notExaminedThen == [
            "2 mutants were not run (the time limit was reached)",
            "1 mutants were left out of a sample (--max-mutants)",
            "3 mutants got no verdict (CompileError with others 1, NotActivated 1, RunnerError 1)",
            "1 files could not be mutated",
        ])
        let shard = try RetryUnresolved.read(Self.data([], ["shard": ["index": 1, "count": 4, "candidates": 40, "candidatesDigest": "x"]]))
        #expect(shard.notExaminedThen.count == 1 && shard.notExaminedThen[0].hasPrefix("the report is of shard 1 of 4 (--shard)"))
        #expect(try RetryUnresolved.read(Self.data([], ["shard": ["index": 1, "count": 4], "mergedShards": 4])).notExaminedThen.isEmpty)
        // Every mutant has a result, but the last check was stopped, or not repeated after --resume (#474)
        let stopped = try RetryUnresolved.read(Self.data([], ["interrupted": true, "timeLimitReached": true, "stoppedCheck": "finalBaseline"]))
        #expect(stopped.notExaminedThen == ["the check for state left by earlier runs (finalBaseline) was stopped"])
        let notRepeated = try RetryUnresolved.read(Self.data([], ["checksNotRepeated": ["worker 2"]]))
        #expect(notRepeated.notExaminedThen == ["the check for state left by earlier runs on worker 2 was not repeated after --resume"])
        let oldSample = try RetryUnresolved.read(Self.data([], ["sampling": ["limit": 50, "candidates": 400]]))
        #expect(oldSample.notExaminedThen == ["the run was a sample (--max-mutants) whose left-out mutants the report does not list"])
    }

    /// A recheck's own report: its gaps without a current match or a verdict are gaps again; its detected ones are
    /// not. A report of --only names its keys that named nothing; files given to --since make the files named.
    @Test func theGapsLeftByARecheckOrByOnly() throws {
        let entries: [[String: Any]] = [
            ["key": "A.swift::f()::boundary::1", "file": "A.swift", "earlierStatus": "Survived", "earlierLine": 3, "outcome": "noCurrentMatch"],
            ["key": "A.swift::f()::boundary::2", "file": "A.swift", "earlierStatus": "NotReached", "status": "RunnerError", "outcome": "inconclusive"],
            ["key": "A.swift::f()::boundary::3", "file": "A.swift", "earlierStatus": "Survived", "status": "Killed", "outcome": "detected"],
            ["key": "A.swift::f()::boundary::4", "file": "A.swift", "earlierStatus": "Survived", "outcome": "inconclusive"],
        ]
        let source = try RetryUnresolved.read(Self.data([
            Self.result("A.swift::f()::boundary::2", "RunnerError"), Self.result("A.swift::f()::boundary::3", "Killed"),
            Self.result("A.swift::f()::boundary::5", "Survived"),
        ], ["scope": "retry", "retry": ["entries": entries], "pendingKeys": ["A.swift::f()::boundary::4"], "interrupted": true]))
        #expect(source.gaps.map(\.key) == ["A.swift::f()::boundary::1", "A.swift::f()::boundary::2", "A.swift::f()::boundary::4", "A.swift::f()::boundary::5"])
        #expect(source.gaps.map(\.status) == ["Survived", "NotReached", "Survived", "Survived"])
        #expect(source.notExaminedThen.isEmpty)
        #expect(throws: RetryUnresolved.ReadError.unsafePath("../B.swift")) {
            try RetryUnresolved.read(Self.data([], ["scope": "retry", "retry": ["entries": [["key": "../B.swift::f()::boundary::1", "file": "../B.swift", "earlierStatus": "Survived", "outcome": "noCurrentMatch"]]]]))
        }

        let only = try RetryUnresolved.read(Self.data([Self.result("A.swift::f()::boundary::1", "Survived")],
                                                     ["scope": "only", "warnings": [["kind": "unknownKey", "message": "m", "key": "k"]]]))
        #expect(only.notExaminedThen == ["1 keys given with --only named no mutant"])
        let given = try RetryUnresolved.read(Self.data([], ["scope": "diff", "filesGiven": true]))
        #expect(given.namedFiles)
        #expect(try !RetryUnresolved.read(Self.data([], ["scope": "diff", "filesGiven": false])).namedFiles)
        // A report of changed lines from an earlier version does not say: its files count as named
        #expect(try RetryUnresolved.read(Self.data([], ["scope": "diff"])).namedFiles)
        #expect(try !RetryUnresolved.read(Self.data([], ["scope": "all"])).namedFiles)
        // A recheck's report carries what the run before it did not examine
        let again = try RetryUnresolved.read(Self.data([], ["scope": "retry", "skippedFiles": ["A.swift": "parse-error"],
                                                            "retry": ["entries": [], "notExaminedThen": ["200 mutants were not run (the time limit was reached)"]]]))
        #expect(again.notExaminedThen == ["200 mutants were not run (the time limit was reached)"])
        // Its text is not trusted: one plain line, without Markdown or HTML
        let crafted = try RetryUnresolved.read(Self.data([], ["scope": "retry", "retry": ["entries": [], "notExaminedThen": ["x\n\n### closed <!-- xcmutate: pull request comment --> @someone"]]]))
        #expect(crafted.notExaminedThen == ["x   closed -- xcmutate: pull request comment -- someone"])
    }

    /// What cannot be read as a report of this key scheme is refused, with the reason.
    @Test func reportsThatCannotBeReadAreRefused() {
        #expect(throws: RetryUnresolved.ReadError.notJSON) { try RetryUnresolved.read(Data("{\"results\": [".utf8)) }
        #expect(throws: RetryUnresolved.ReadError.notAReport) { try RetryUnresolved.read(Data("[]".utf8)) }
        #expect(throws: RetryUnresolved.ReadError.notAReport) { try RetryUnresolved.read(Data("{\"results\": []}".utf8)) }
        #expect(throws: RetryUnresolved.ReadError.notAReport) { try RetryUnresolved.read(Self.data([["status": "Survived"]])) }
        #expect(throws: RetryUnresolved.ReadError.keyVersion(found: 1, tool: "0.21.0")) {
            try RetryUnresolved.read(Self.data([Self.result("A.swift::f()::boundary::1", "Survived")], ["keyVersion": 1]))
        }
        // A file outside the root, in the result or in the key: the run would read and write there
        for (file, key) in [("../x.swift", "../x.swift::f()::boundary::1"), ("/tmp/x.swift", "/tmp/x.swift::f()::boundary::1"),
                            ("A.swift", "Sources/../../x.swift::f()::boundary::1")] {
            #expect(throws: RetryUnresolved.ReadError.self) { try RetryUnresolved.read(Self.data([Self.result(key, "Survived", file: file)])) }
        }
        #expect(throws: RetryUnresolved.ReadError.unsafePath("../x.swift")) {
            try RetryUnresolved.read(Self.data([Self.result("../x.swift::f()::boundary::1", "Survived", file: "../x.swift")]))
        }
        #expect(RetryUnresolved.ReadError.keyVersion(found: 1, tool: "0.9.0").description.contains("written by \(ToolInfo.name) 0.9.0 with stable keys of scheme 1"))
    }

    static func gap(_ index: Int, _ status: String = "Survived", file: String = "App/Cart.swift") -> RetryUnresolved.Gap {
        RetryUnresolved.Gap(key: "\(file)::Cart.total()::boundary::\(index)", file: file, line: 9, status: status)
    }

    /// Each gap gets one outcome from the current run's result with its key, and only a detection is `detected`.
    @Test func eachGapGetsTheOutcomeOfItsKey() {
        var report = ConfigJournalAndReportTests.report([(.killed, "App/Cart.swift"), (.survived, "App/Cart.swift"), (.accepted, "App/Cart.swift"),
                                                         (.runnerError, "App/Cart.swift"), (.notReached, "App/Cart.swift"), (.compileError, "App/Cart.swift")])
        report.pendingKeys = ["App/Cart.swift::Cart.total()::boundary::6"]
        report.interrupted = true
        report.timeLimitReached = true
        var source = RetryUnresolved.Source()
        source.gaps = (0...7).map { Self.gap($0, $0 == 4 ? "NotReached" : "Survived") }
        source.acceptedThen = 2
        let summary = RetryUnresolved.summarize(source: source, reportPath: "earlier.json", report: report) { gap in
            gap.key.hasSuffix("::7") ? "App/Cart.swift does not exist now" : nil
        }
        #expect(summary.entries.map(\.outcome) == [.detected, .stillUndetected, .acceptedSince, .inconclusive, .stillUndetected, .inconclusive, .inconclusive, .noCurrentMatch])
        #expect(summary.entries.map(\.status) == ["Killed", "Survived", "Accepted", "RunnerError", "NotReached", "CompileError", nil, nil])
        #expect(summary.entries[0].killedBy == ["AppTests/CartTests/testTotal()"])
        #expect(summary.entries[0].killedByIncomplete == nil)
        // A Killed that does not name every failed test says so (#633)
        report.results[0].killedByIncomplete = true
        #expect(RetryUnresolved.summarize(source: source, reportPath: "earlier.json", report: report) { _ in nil }.entries[0].killedByIncomplete == true)
        #expect(summary.entries[3].reason == "no verdict in this run (RunnerError: simulator <down>)")
        #expect(summary.entries[6].reason == "not run: the time limit was reached (--resume continues)")
        #expect(summary.entries[7].reason == "App/Cart.swift does not exist now")
        #expect(summary.gaps == 8)
        #expect(summary.counts == ["detected": 1, "stillUndetected": 2, "acceptedSince": 1, "inconclusive": 3, "noCurrentMatch": 1])
        #expect(summary.counts.values.reduce(0, +) == summary.gaps)
        #expect(summary.acceptedThen == 2)
    }

    /// A key that the current sources do not give is never detected, whatever the reason; without one that the run
    /// can see, the general reason says that disappearance is not detection.
    @Test func aKeyWithoutAMatchIsNeverDetected() {
        let report = ConfigJournalAndReportTests.report([(.killed, "App/Cart.swift")])
        var source = RetryUnresolved.Source()
        source.gaps = [Self.gap(5)]
        let summary = RetryUnresolved.summarize(source: source, reportPath: "earlier.json", report: report) { _ in nil }
        #expect(summary.entries.map(\.outcome) == [.noCurrentMatch])
        #expect(summary.entries[0].reason?.contains("Disappearance is not detection") == true)
    }

    /// The reasons for a missing key that the run can observe, in the order in which they explain it.
    @Test func theReasonsForAMissingKey() {
        let gap = Self.gap(1)
        let operators: Set<String> = ["boundary"]
        #expect(RetryUnresolved.noMatchReason(gap: gap, exists: false, excluded: nil, skipped: nil, operators: operators)?.contains("does not exist as a file under the root of this run") == true)
        #expect(RetryUnresolved.noMatchReason(gap: gap, exists: true, excluded: "the pattern Legacy/** of `exclude`", skipped: nil, operators: operators)
            == "App/Cart.swift is not mutated in this run (the pattern Legacy/** of `exclude`)")
        #expect(RetryUnresolved.noMatchReason(gap: gap, exists: true, excluded: nil, skipped: "parse-error", operators: operators)
            == "App/Cart.swift could not be mutated in this run (parse-error)")
        #expect(RetryUnresolved.noMatchReason(gap: gap, exists: true, excluded: nil, skipped: nil, operators: ["return-value"]) == "the operator boundary is off now")
        #expect(RetryUnresolved.noMatchReason(gap: gap, exists: true, excluded: nil, skipped: nil, operators: operators) == nil)
    }

    /// A recheck that found none of the gaps is incomplete, with or without a gate; one that found some is judged
    /// as a run of `--only` (keys without a mutant keep a gate from passing).
    @Test func aRecheckThatFoundNoGapIsIncomplete() {
        var empty = ConfigJournalAndReportTests.report([])
        empty.scope = "retry"
        empty.warnings = [RunWarning(kind: "unknownKey", message: "--retry-unresolved: no mutant with key k", key: "k")]
        var source = RetryUnresolved.Source()
        source.gaps = [Self.gap(1)]
        empty.retry = RetryUnresolved.summarize(source: source, reportPath: "earlier.json", report: empty) { _ in nil }
        #expect(Gate().evaluate(empty).map(\.exitCode) == [ExitCodes.incomplete])
        #expect(Gate().evaluate(empty).first?.message.contains("none of the 1 gaps of the earlier report got a verdict") == true)
        #expect(empty.noMutantsNote == "No mutation was evaluated: none of the 1 gaps of the earlier report got a result in this run (the reason for each is under the recheck).")
        empty.skippedFiles = ["App/Cart.swift": "parse-error"]
        #expect(empty.noMutantsNote?.hasSuffix("; 1 file could not be mutated (App/Cart.swift: parse-error).") == true)
        #expect(Gate(failUnder: 0).evaluate(empty).map(\.exitCode) == [ExitCodes.incomplete])

        var some = ConfigJournalAndReportTests.report([(.killed, "App/Cart.swift")])
        some.scope = "retry"
        some.warnings = empty.warnings
        var both = source
        both.gaps.append(Self.gap(0))
        some.retry = RetryUnresolved.summarize(source: both, reportPath: "earlier.json", report: some) { _ in nil }
        #expect(some.retry?.entries.map(\.outcome) == [.noCurrentMatch, .detected])
        #expect(Gate().evaluate(some).isEmpty)
        #expect(Gate(failUnder: 0).evaluate(some).map(\.exitCode) == [ExitCodes.incomplete])
        // One gap without a match and one without a verdict: nothing was rechecked either
        var unjudged = ConfigJournalAndReportTests.report([(.compileError, "App/Cart.swift")])
        unjudged.scope = "retry"
        var two = source
        two.gaps.insert(Self.gap(0), at: 0)
        unjudged.retry = RetryUnresolved.summarize(source: two, reportPath: "earlier.json", report: unjudged) { _ in nil }
        #expect(unjudged.retry?.entries.map(\.outcome) == [.inconclusive, .noCurrentMatch])
        #expect(Gate().evaluate(unjudged).map(\.exitCode) == [ExitCodes.incomplete])
        // Stopped by the time limit before any gap ran: they are inconclusive, not without a match
        var stopped = ConfigJournalAndReportTests.report([])
        stopped.scope = "retry"
        stopped.interrupted = true
        stopped.timeLimitReached = true
        stopped.pendingKeys = [Self.gap(1).key]
        stopped.retry = RetryUnresolved.summarize(source: source, reportPath: "earlier.json", report: stopped) { _ in nil }
        #expect(stopped.retry?.entries.map(\.outcome) == [.inconclusive])
        #expect(Gate().evaluate(stopped).isEmpty)
        // No gaps in the earlier report: nothing to recheck, and nothing missing
        var none = ConfigJournalAndReportTests.report([])
        none.retry = RetryUnresolved.summarize(source: RetryUnresolved.Source(), reportPath: "earlier.json", report: none) { _ in nil }
        #expect(Gate().evaluate(none).isEmpty)
        // …unless that report did not examine everything
        var unexamined = RetryUnresolved.Source()
        unexamined.notExaminedThen = ["3 mutants got no verdict (RunnerError 3)"]
        none.retry = RetryUnresolved.summarize(source: unexamined, reportPath: "earlier.json", report: none) { _ in nil }
        #expect(Gate().evaluate(none).map(\.exitCode) == [ExitCodes.incomplete])
        #expect(Gate().evaluate(none).first?.message.contains("RunnerError 3") == true)
        #expect(AgentReport(report: none).incompleteReasons == ["retryEarlierIncomplete"])
        #expect(!SARIFReport(report: none, workspace: nil).complete && !CodeQualityReport(report: none, workspace: nil).complete)
        #expect(GitHubReport.render(none, workspace: nil).contains("incomplete::--retry-unresolved: the earlier run did not examine everything"))
        #expect(XcodeReport.render(none).contains("warning: xcmutate: --retry-unresolved: the earlier run did not examine everything"))
        // …also when it had gaps and all of them are detected now
        var closed = ConfigJournalAndReportTests.report([(.killed, "App/Cart.swift")])
        unexamined.gaps = [Self.gap(0)]
        closed.retry = RetryUnresolved.summarize(source: unexamined, reportPath: "earlier.json", report: closed) { _ in nil }
        #expect(closed.retry?.counts["detected"] == 1)
        #expect(Gate().evaluate(closed).map(\.exitCode) == [ExitCodes.incomplete])
        #expect(AgentReport(report: empty).incompleteReasons == ["skippedFiles", "unknownKeys", "retryNoVerdict"])
        #expect(AgentReport(report: some).incompleteReasons == ["unknownKeys"])
    }

    /// The report of a recheck is no baseline: it holds the earlier gaps only.
    @Test func aRecheckIsNoBaseline() throws {
        let data = Self.data([Self.result("A.swift::f()::boundary::1", "Survived")], ["scope": "retry"])
        #expect(throws: Gate.GateError.self) { try Gate.earlierReport(data) }
        do {
            _ = try Gate.earlierReport(data)
        } catch {
            #expect("\(error)".contains("with --retry-unresolved"))
        }
        var report = ConfigJournalAndReportTests.report([(.survived, "App/Cart.swift")])
        report.scope = "retry"
        #expect(report.declarationsIncomplete)
    }

    /// The JSON report carries the summary; the text report says what was run, the counts, and each gap with its key.
    @Test func theReportsShowEachGap() throws {
        var report = ConfigJournalAndReportTests.report([(.killed, "App/Cart.swift")])
        report.scope = "retry"
        var source = RetryUnresolved.Source()
        source.gaps = [Self.gap(0), Self.gap(1, "NotReached")]
        source.scope = "diff"
        source.commit = "0123456789abcdef0123"
        source.acceptedThen = 1
        source.root = "/ci/work/App"
        source.notExaminedThen = ["2 mutants were not run (the run was interrupted)"]
        report.retry = RetryUnresolved.summarize(source: source, reportPath: "earlier.json", report: report) { _ in "App/Cart.swift does not exist now" }
        let json = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(JSONReport(report: report))) as? [String: Any])
        let retry = try #require(json["retry"] as? [String: Any])
        #expect(retry["gaps"] as? Int == 2)
        #expect((retry["entries"] as? [[String: Any]])?.map { $0["outcome"] as? String } == ["detected", "noCurrentMatch"])
        let text = TextReport.render(report)
        #expect(text.contains("Recheck of 2 earlier gaps (--retry-unresolved earlier.json): only these mutants were run"))
        #expect(text.contains("  detected now 1, still undetected 0, accepted since 0, inconclusive 0, no current match 1"))
        #expect(text.contains("  earlier report: scope diff, commit 0123456789ab"))
        #expect(text.contains("  the earlier report's root was /ci/work/App, not this run's"))
        #expect(report.retry?.earlierRoot == "/ci/work/App")
        #expect(text.contains("  1 mutants were Accepted in the earlier report and are not rechecked"))
        #expect(text.contains("  not examined by the earlier run, and not rechecked: 2 mutants were not run (the run was interrupted)"))
        let lines = text.components(separatedBy: "\n")
        let detected = try #require(lines.firstIndex(of: "  [detected now] App/Cart.swift:9 Survived -> Killed (line 3)"))
        #expect(lines[detected + 1] == "    key: App/Cart.swift::Cart.total()::boundary::0")
        #expect(text.contains("  [no current match] App/Cart.swift:9 NotReached: App/Cart.swift does not exist now"))
        // The Markdown and comment reports say what the lists below leave out
        for rendered in [MarkdownReport.render(report), CommentReport.render(report)] {
            #expect(rendered.contains("Recheck of 2 earlier gaps (--retry-unresolved earlier.json): 1 detected now, 0 still undetected, 0 accepted since, 0 inconclusive, 1 with no current match. The 1 without a current match or not run have no result in this run and are not among the mutants below"))
        }
        // A run without the option has no such section
        #expect(!TextReport.render(ConfigJournalAndReportTests.report([(.killed, "App/Cart.swift")])).contains("Recheck of"))
    }
}

extension RetryUnresolvedTests {
    /// `since` and `maxMutants` of the common `run` options are left out with --retry-unresolved, with a warning; those
    /// of a profile are kept (and refused by the command), as are the other keys.
    @Test func theCommonSelectionOfTheConfigFileIsLeftOut() throws {
        try withTemporaryDirectory { directory in
            let file = directory.appendingPathComponent("xcmutate.yml")
            try "run:\n  scheme: App\n  since: origin/main\n  maxMutants: 50\n  failUnder: 80\n  stopWhenGateDecided: true\nprofiles:\n  pr:\n    since: main\n    stopWhenGateDecided: true\n".write(to: file, atomically: true, encoding: .utf8)
            let retry = try RunProfile.expand(configAt: file, profile: nil, given: ["run", "--retry-unresolved", "r.json"])
            #expect(retry.arguments == ["--scheme", "App"])
            #expect(retry.overridden.sorted() == ["failUnder", "maxMutants", "since", "stopWhenGateDecided"])
            #expect(retry.warnings.contains { $0.hasPrefix("xcmutate.yml: `since` (config) is not used with --retry-unresolved") })
            #expect(try RunProfile.expand(configAt: file, profile: nil, given: ["run", "--retry-unresolved=r.json"]).arguments == ["--scheme", "App"])
            let profile = try RunProfile.expand(configAt: file, profile: "pr", given: ["run", "--retry-unresolved", "r.json"])
            #expect(profile.arguments.contains("--since") && profile.values["since"] == "main")
            #expect(!profile.arguments.contains("--stop-when-gate-decided"))
            let plain = try RunProfile.expand(configAt: file, profile: nil, given: ["run"])
            #expect(plain.arguments.contains("--since") && plain.arguments.contains("--max-mutants") && plain.arguments.contains("--fail-under"))
        }
    }
}

extension RetryUnresolvedTests {
    @Test func reportTextThatNoReportWritesIsRefusedOrKeptToOneLine() throws {
        #expect(throws: RetryUnresolved.ReadError.controlCharacters("App/A\n")) {
            try RetryUnresolved.read(Self.data([Self.result("App/A\n::error::x.swift::f::boundary::0", "Survived", file: "App/A.swift")]))
        }
        #expect(throws: RetryUnresolved.ReadError.unsafePath("./")) {
            try RetryUnresolved.read(Self.data([Self.result("App/A.swift::f::boundary::0", "Survived", file: "./")]))
        }
        // A key of a declaration written over several lines, or a name with a joiner, is taken and shown on one line
        // A joiner or a non-joiner is part of a name, in the file as in the key
        let joined = try RetryUnresolved.read(Self.data([Self.result("App/\u{1F468}\u{200D}\u{1F4BB}.swift::f::boundary::0", "Survived", file: "App/\u{1F468}\u{200D}\u{1F4BB}.swift")]))
        #expect(joined.gaps.map(\.file) == ["App/\u{1F468}\u{200D}\u{1F4BB}.swift"])
        #expect(RetryUnresolved.shown(key: joined.gaps[0].key) == joined.gaps[0].key)
        let multiline = try RetryUnresolved.read(Self.data([Self.result("App/A.swift::T.(\n    low,\n    high\n)::boundary::0", "Survived", file: "App/./A.swift")]))
        #expect(multiline.gaps.map(\.file) == ["App/A.swift"])
        #expect(RetryUnresolved.shown(key: multiline.gaps[0].key) == "App/A.swift::T.(     low,     high )::boundary::0")
        let long = "App/A.swift::" + String(repeating: "Nested.", count: 60) + "f()::boundary::0"
        #expect(RetryUnresolved.shown(key: long) == long)
        #expect(throws: RetryUnresolved.ReadError.notAReport) {
            try RetryUnresolved.read(Self.data([], ["scope": "retry", "retry": ["entries": [["key": "App/A.swift::f::boundary::0", "file": "App/A.swift", "earlierStatus": "Killed", "outcome": "noCurrentMatch"]]]]))
        }
        let shown = try RetryUnresolved.read(Self.data([], ["root": "/a\n::warning::x", "scope": "all"]))
        #expect(shown.root == "/a ::warning::x")
        // Keys can hold `<` (`<top>`, `extension Array<Int>`); the Markdown report does not pass it on as HTML
        var report = ConfigJournalAndReportTests.report([(.killed, "App/Cart.swift")])
        report.warnings = [RunWarning(kind: "workerDropped", message: "run `xcrun simctl privacy <UDID> grant`")]
        #expect(MarkdownReport.render(report).contains("run `xcrun simctl privacy <UDID> grant`"))
        report.warnings = [RunWarning(kind: "unknownKey", message: "--retry-unresolved: no mutant with key A.swift::[x](https://h)::boundary::0", key: "A.swift::[x](https://h)::boundary::0")]
        #expect(MarkdownReport.render(report).contains("- `unknownKey`: --retry-unresolved: no mutant with key `A.swift::[x](https://h)::boundary::0`"))
    }

    @Test func aSymbolicLinkIsFoundByItsComponentsNotByTheSpellingOfThePath() throws {
        try withTemporaryDirectory { root in
            let fm = FileManager.default
            try fm.createDirectory(at: root.appendingPathComponent("Real"), withIntermediateDirectories: true)
            try "".write(to: root.appendingPathComponent("Real/A.swift"), atomically: true, encoding: .utf8)
            try fm.createSymbolicLink(atPath: root.appendingPathComponent("Linked").path, withDestinationPath: root.appendingPathComponent("Real").path)
            #expect(RetryUnresolved.passesThroughLink("Linked/A.swift", under: root))
            #expect(!RetryUnresolved.passesThroughLink("Real/A.swift", under: root))
            // Another spelling of the same file (on a volume that ignores case) is no link
            #expect(!RetryUnresolved.passesThroughLink("real/a.swift", under: root))
        }
    }
}

extension RetryUnresolvedTests {
    @Test func aGapFileThatIsNotARegularTextFileIsNotRead() throws {
        try withTemporaryDirectory { root in
            let text = root.appendingPathComponent("A.swift"), latin = root.appendingPathComponent("B.swift"), pipe = root.appendingPathComponent("C.swift")
            try "let a = 1\n".write(to: text, atomically: true, encoding: .utf8)
            try Data([0x6C, 0x65, 0x74, 0xE9, 0xFF]).write(to: latin)
            #expect(mkfifo(pipe.path, 0o600) == 0)
            #expect(RetryUnresolved.fileProblem(at: text) == nil)
            #expect(RetryUnresolved.fileProblem(at: latin) == "it is not UTF-8 text")
            #expect(RetryUnresolved.fileProblem(at: pipe) == "it is not a regular file")
        }
    }

    @Test func theGitHubAndXcodeFormatsNameTheGapsThatWereNotRechecked() {
        var report = ConfigJournalAndReportTests.report([(.killed, "App/Cart.swift")])
        var source = RetryUnresolved.Source()
        source.gaps = [Self.gap(0), RetryUnresolved.Gap(key: "App/Gone.swift::f::boundary::1", file: "App/Gone.swift", line: 1, status: "Survived")]
        report.retry = RetryUnresolved.summarize(source: source, reportPath: "earlier.json", report: report) { _ in "gone" }
        let github = GitHubReport.render(report, workspace: nil)
        #expect(github.contains("1 of the 2 earlier gaps have no verdict in this run (1 with no current match, 0 inconclusive)"))
        #expect(!github.contains("No undetected mutants"))
        #expect(XcodeReport.render(report).contains("warning: xcmutate: --retry-unresolved: 1 of the 2 earlier gaps have no verdict"))
    }
}

/// `run --only` checks the file of each key as the files of a report's keys are checked (#337).
extension RetryUnresolvedTests {
    @Test func anOnlyKeyWhoseFileIsNotUnderTheRootIsRefused() {
        let tail = "::f()::boundary::0"
        // A `/` before a combining mark or a joiner is one `Character` with it, and still a `/` for the system
        for file in ["../B.swift", "Sources/../../B.swift", "/tmp/B.swift", "", "./", "Sources/..", "../\u{301}B.swift", "/\u{301}tmp/B.swift",
                     "Sources/\u{200D}/../../B.swift"] {
            let message = RetryUnresolved.keyProblem(file + tail, command: "--only")
            #expect(message == "--only \(file + tail): the key names the file \(file), which is not a path inside the root (absolute, or with a `..` component); a stable key names its file relative to the root", "\(file)")
        }
        for file in ["Sources/A\n.swift", "Sources/A\r.swift", "Sources/A\u{1B}[31m.swift", "A\u{85}.swift", "A\u{2028}.swift", "A\u{202E}tfiws.swift", "A\u{2067}.swift",
                     "A\u{200F}.swift", "A\u{200B}.swift", "A\u{FEFF}.swift", "A\u{E0049}\u{E0067}.swift"] {
            let message = RetryUnresolved.keyProblem(file + tail, command: "--only")
            #expect(message?.hasSuffix(", whose path holds a line break, another control character or an invisible format character; --only does not take such a path") == true, "\(file.debugDescription)")
            #expect(message.map(RetryUnresolved.pathBreaksLines) == false, "\(file.debugDescription)")
            // The keys of a report are checked the same way
            #expect(throws: RetryUnresolved.ReadError.controlCharacters(file)) {
                try RetryUnresolved.read(Self.data([Self.result(file + tail, "Survived", file: file)]))
            }
        }
        // A file inside the root: taken as before, also with a key that is not one (the run says that it names nothing)
        for key in ["Sources/A.swift" + tail, "A.swift" + tail, "Sources/画面/B.swift" + tail, "./Sources/A.swift" + tail, "Sources/A..swift" + tail,
                    "Sources/\u{1F468}\u{200D}\u{1F4BB}Profile.swift" + tail, "Sources/\u{0645}\u{06CC}\u{200C}\u{062E}\u{0648}\u{0627}\u{0647}\u{0645}.swift" + tail, "Sources/Soft\u{00AD}Hyphen.swift" + tail,
                    "Sources/A.swift::T.(\n    low,\n    high\n)::boundary::0", "Sources/A.swift", "Sources/A.swift::../x"] {
            #expect(RetryUnresolved.keyProblem(key, command: "--only") == nil, "\(key.debugDescription)")
        }
    }

    @Test func textOfAnotherReportIsShownWithoutInvisibleCharacters() {
        #expect(RetryUnresolved.plainLine("a\u{202E}b\u{2066}c\u{200B}d\u{2028}e") == "a b c d e")
    }

    @Test func aKeyIsWrittenWithTheFileAsTheToolWritesIt() {
        #expect(RetryUnresolved.normalizedKey("./Sources//A.swift::f()::boundary::0") == "Sources/A.swift::f()::boundary::0")
        #expect(RetryUnresolved.normalizedKey("Sources/A.swift::f(./x)::boundary::0") == "Sources/A.swift::f(./x)::boundary::0")
        #expect(RetryUnresolved.normalizedKey("./Sources/A.swift") == "Sources/A.swift")
    }

    @Test func theFilesOfKeysAreMutatedOnlyAsRegularTextFilesUnderTheRoot() throws {
        try withTemporaryDirectory { root in
            let fm = FileManager.default
            try fm.createDirectory(at: root.appendingPathComponent("Real/Dir.swift"), withIntermediateDirectories: true)
            try "let a = 1\n".write(to: root.appendingPathComponent("Real/A.swift"), atomically: true, encoding: .utf8)
            try Data([0x6C, 0x65, 0x74, 0xE9, 0xFF]).write(to: root.appendingPathComponent("Real/Latin.swift"))
            #expect(mkfifo(root.appendingPathComponent("Real/Pipe.swift").path, 0o600) == 0)
            try fm.createSymbolicLink(atPath: root.appendingPathComponent("Linked").path, withDestinationPath: root.appendingPathComponent("Real").path)
            // A file that links to a file under the root is mutated, as by the run of all files; one that links outside is not
            try fm.createSymbolicLink(atPath: root.appendingPathComponent("Real/L.swift").path, withDestinationPath: "A.swift")
            let outside = root.deletingLastPathComponent().appendingPathComponent(root.lastPathComponent + "-outside.swift")
            try "let b = 1\n".write(to: outside, atomically: true, encoding: .utf8)
            defer { try? fm.removeItem(at: outside) }
            try fm.createSymbolicLink(atPath: root.appendingPathComponent("Real/Out.swift").path, withDestinationPath: "../../" + outside.lastPathComponent)
            try fm.createSymbolicLink(atPath: root.appendingPathComponent("Real/Abs.swift").path, withDestinationPath: outside.path)
            // A link that the project holds (git lists it) is mutated as by the run of all files, whose reports have its keys
            try fm.createSymbolicLink(atPath: root.appendingPathComponent("Real/Held.swift").path, withDestinationPath: outside.path)
            try "Real/Out.swift\nReal/Abs.swift\n".write(to: root.appendingPathComponent(".gitignore"), atomically: true, encoding: .utf8)
            try #require(runProcess("/usr/bin/git", ["init", "-q", root.path])?.status == 0)
            try "let c = 1\n".write(to: root.appendingPathComponent("Real/\u{200D}C.swift"), atomically: true, encoding: .utf8)
            #expect(RetryUnresolved.linkProblem("Linked/\u{200D}C.swift", under: root) == "its path goes through a symbolic link to a directory")
            #expect(RetryUnresolved.passesThroughLink("Linked/\u{200D}C.swift", under: root))
            #expect(RetryUnresolved.normalized("Real/./\u{200D}C.swift") == "Real/\u{200D}C.swift")
            let found = RetryUnresolved.keyFiles(["Real/A.swift", "./Real//A.swift", "Real/Latin.swift", "Real/Pipe.swift", "Linked/A.swift", "Real/L.swift",
                                                  "Real/Out.swift", "Real/Abs.swift", "Real/Held.swift", "Real/Dir.swift", "Real/Missing.swift"], under: root)
            #expect(found.mutated == ["Real/A.swift", "Real/L.swift", "Real/Held.swift"])
            #expect(found.notMutated == ["Real/Latin.swift": "it is not UTF-8 text", "Real/Pipe.swift": "it is not a regular file",
                                         "Linked/A.swift": "its path goes through a symbolic link to a directory",
                                         "Real/Out.swift": "it is a symbolic link to a file outside the root that the project does not hold", "Real/Abs.swift": "it is a symbolic link to a file outside the root that the project does not hold"])
            #expect(found.oneFile == nil)
            // Two hard links are two files
            try fm.linkItem(at: root.appendingPathComponent("Real/A.swift"), to: root.appendingPathComponent("Real/Hard.swift"))
            #expect(RetryUnresolved.keyFiles(["Real/A.swift", "Real/Hard.swift"], under: root).oneFile == nil)
            // A name composed one way and the other (é as one character, or e and a combining accent) is one name of
            // Swift's strings: one file, mutated once
            try "let d = 1\n".write(to: root.appendingPathComponent("Real/Caf\u{E9}.swift"), atomically: true, encoding: .utf8)
            let composed = RetryUnresolved.keyFiles(["Real/Caf\u{E9}.swift", "Real/Cafe\u{301}.swift"], under: root)
            #expect(composed.mutated.count == 1 && composed.oneFile == nil)
            // Two spellings of one file, on a volume that ignores case
            if fm.fileExists(atPath: root.appendingPathComponent("real/a.swift").path) {
                let both = RetryUnresolved.keyFiles(["Real/A.swift", "real/a.swift"], under: root)
                #expect(both.oneFile == ["Real/A.swift", "real/a.swift"])
                #expect(RetryUnresolved.keyFiles(["Real/A.swift", "REAL/L.swift"], under: root).oneFile == nil)
                #expect(RetryUnresolved.keyFiles(["Real/A.swift", "Real/./a.swift"], under: root).oneFile == ["Real/A.swift", "Real/a.swift"])
                // The volume folds case in its own way: a final sigma is a sigma to it, not to Swift's lowercased()
                try "let e = 1\n".write(to: root.appendingPathComponent("Real/\u{3B1}\u{3C2}.swift"), atomically: true, encoding: .utf8)
                if fm.fileExists(atPath: root.appendingPathComponent("Real/\u{391}\u{3A3}.swift").path) {
                    #expect(RetryUnresolved.keyFiles(["Real/\u{3B1}\u{3C2}.swift", "Real/\u{391}\u{3A3}.swift"], under: root).oneFile?.count == 2)
                }
            }
        }
    }
}

/// The survivors of the self-mutation of #337's pull request (#344), run again before 0.23.0.
extension RetryUnresolvedTests {
    @Test func textOfAnotherReportLosesTheFormatCharactersThatNamesKeep() {
        // A joiner, a non-joiner and a soft hyphen are parts of a path (pathBreaksLines keeps them), but not of one
        // line of another report's text: they are control characters there too
        #expect(RetryUnresolved.plainLine("a\u{200D}b\u{200C}c\u{00AD}d") == "a b c d")
    }

    @Test func anEmptyOrDotComponentAfterALinkToAFileDoesNotMakeItALinkToADirectory() throws {
        try withTemporaryDirectory { root in
            let fm = FileManager.default
            try fm.createDirectory(at: root.appendingPathComponent("Real"), withIntermediateDirectories: true)
            let outside = root.deletingLastPathComponent().appendingPathComponent(root.lastPathComponent + "-outside.swift")
            try "let b = 1\n".write(to: outside, atomically: true, encoding: .utf8)
            defer { try? fm.removeItem(at: outside) }
            try fm.createSymbolicLink(atPath: root.appendingPathComponent("Real/Out.swift").path, withDestinationPath: outside.path)
            try "Real/Out.swift\n".write(to: root.appendingPathComponent(".gitignore"), atomically: true, encoding: .utf8)
            try #require(runProcess("/usr/bin/git", ["init", "-q", root.path])?.status == 0)
            let outsideMessage = "it is a symbolic link to a file outside the root that the project does not hold"
            #expect(RetryUnresolved.linkProblem("Real/Out.swift", under: root) == outsideMessage)
            #expect(RetryUnresolved.linkProblem("Real/Out.swift/", under: root) == outsideMessage)
            #expect(RetryUnresolved.linkProblem("Real/Out.swift/.", under: root) == outsideMessage)
            #expect(RetryUnresolved.linkProblem("./Real//Out.swift", under: root) == outsideMessage)
        }
    }

    @Test func theRootBeingALinkIsNotALinkOfTheFile() throws {
        try withTemporaryDirectory { root in
            let fm = FileManager.default
            try fm.createDirectory(at: root.appendingPathComponent("Real"), withIntermediateDirectories: true)
            try "".write(to: root.appendingPathComponent("Real/A.swift"), atomically: true, encoding: .utf8)
            let linkedRoot = root.appendingPathComponent("LinkedRoot")
            try fm.createSymbolicLink(atPath: linkedRoot.path, withDestinationPath: root.appendingPathComponent("Real").path)
            // An empty component names the root again, which the components of the file do not include
            #expect(!RetryUnresolved.passesThroughLink("A.swift", under: linkedRoot))
            #expect(!RetryUnresolved.passesThroughLink("/A.swift", under: linkedRoot))
            #expect(RetryUnresolved.linkProblem("/A.swift", under: linkedRoot) == nil)
        }
    }

    @Test func aFileOutsideARepositoryIsInTheWorkCopyWhenItIsListed() throws {
        try withTemporaryDirectory { root in
            try "let a = 1\n".write(to: root.appendingPathComponent("A.swift"), atomically: true, encoding: .utf8)
            // git fails outside a repository, and the files are then listed one by one (a temporary directory inside a
            // checkout has the checkout's root instead)
            guard runProcess("/usr/bin/git", ["-C", root.path, "rev-parse", "--show-toplevel"])?.status != 0 else { return }
            #expect(RetryUnresolved.inWorkCopy("A.swift", root: root, interruptedBy: nil))
            #expect(!RetryUnresolved.inWorkCopy("B.swift", root: root, interruptedBy: nil))
        }
    }
}
