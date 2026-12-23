import Foundation
import Testing

/// scripts/run-checks.py compare-reports: the pairs of reports of one process per mutant and of --shared-process,
/// with synthetic reports (no run of the tool). A report that the checks were expected to write and that is missing,
/// unreadable or malformed fails the check (issue #259).
@Suite struct CompareReportsCheckTests {
    /// The shape of scripts/verify-muter-fixtures.sh that compare-reports reads: cases of `run_project`, one that
    /// fails its baseline, one that is skipped without a simulator, and one report written by a literal path.
    static let muterScript = """
        run_project BonMot 0 --package . --scheme BonMot
        # A project whose tests fail without any mutant: exit code 6 (baseline failure)
        run_project ProjectWithFailures 6 --project ProjectWithFailingTests.xcodeproj
        (cd x && "$BIN" run --json-output "$REPORTS/ProjectWithTimeout-1s.json" --shared-process off) > log 2>&1
        if [[ -n "$UDID" ]]; then
          run_project ExampleApp 0 --project ExampleApp.xcodeproj --destination "id=$UDID"
        else
          note "ExampleApp: skipped (no simulator UDID given)"
        fi
        python3 scripts/muter/compare-regression.py "$REPORTS/$name.json" "$SNAP/$snap" > "$REPORTS/$name-compare.json"
        """

    static func report(_ statuses: [String: String]) -> String {
        let results = statuses.sorted { $0.key < $1.key }.map { key, status in
            ["mutant": ["key": key, "operator": "boolean-literal", "replacement": "false", "file": "A.swift",
                        "start": ["line": 1, "column": 1], "original": "true"],
             "status": status, "killedBy": [String]()] as [String: Any]
        }
        let report: [String: Any] = ["results": results, "durations": ["totalSeconds": 1, "buildSeconds": 1]]
        return String(decoding: try! JSONSerialization.data(withJSONObject: report, options: [.sortedKeys]), as: UTF8.self)
    }

    /// Both sides complete: every case has its report and summary line, with the auxiliary JSON files next to them.
    static func writeCompleteSet(in reports: URL, exampleApp: Bool = true) throws {
        for side in ["muter", "muter-shared"] {
            let directory = reports.appendingPathComponent(side)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            var summary = ["== Repositories", "BonMot: exit 0 in 5s ok — Killed 1, Survived 1",
                           "ProjectWithFailures: exit 6 in 1s ok — ", "ProjectWithTimeout (timeout 1s): {'RunnerError': 1}"]
            try report(["b::k1": "Killed", "b::k2": "Survived"]).write(to: directory.appendingPathComponent("BonMot.json"), atomically: true, encoding: .utf8)
            try report(["t::k1": "RunnerError"]).write(to: directory.appendingPathComponent("ProjectWithTimeout-1s.json"), atomically: true, encoding: .utf8)
            if exampleApp {
                summary.append("ExampleApp: exit 0 in 2s ok — Killed 1")
                try report(["e::k1": "Killed"]).write(to: directory.appendingPathComponent("ExampleApp.json"), atomically: true, encoding: .utf8)
            } else {
                summary.append("ExampleApp: skipped (no simulator UDID given)")
            }
            try "{\"examples\": 3}".write(to: directory.appendingPathComponent("examples.json"), atomically: true, encoding: .utf8)
            try "{\"sameOutcome\": 1}".write(to: directory.appendingPathComponent("BonMot-compare.json"), atomically: true, encoding: .utf8)
            try (summary.joined(separator: "\n") + "\n").write(to: directory.appendingPathComponent("summary.txt"), atomically: true, encoding: .utf8)
        }
    }

    /// compare_reports of run-checks.py on `reports`, as after a run of muter and muter-shared: its exit code and log.
    static func compare(_ directory: URL, script: String = muterScript) throws -> (status: Int32, log: String) {
        let scriptFile = directory.appendingPathComponent("verify-muter-fixtures.sh")
        try script.write(to: scriptFile, atomically: true, encoding: .utf8)
        let log = directory.appendingPathComponent("compare-reports.log")
        let code = """
            import importlib.util, sys
            spec = importlib.util.spec_from_file_location("run_checks", sys.argv[1])
            module = importlib.util.module_from_spec(spec)
            spec.loader.exec_module(module)
            sys.exit(module.compare_reports(sys.argv[2], {"muter", "muter-shared"}, reports=sys.argv[3], script=sys.argv[4]))
            """
        let done = try #require(runProcess("/usr/bin/python3", ["-c", code,
            repositoryRoot.appendingPathComponent("scripts/run-checks.py").path, log.path,
            directory.appendingPathComponent("reports").path, scriptFile.path]))
        return (done.status, ((try? String(contentsOf: log, encoding: .utf8)) ?? "") + done.output)
    }

    static func remove(_ reports: URL, _ path: String) throws {
        try FileManager.default.removeItem(at: reports.appendingPathComponent(path))
    }

    @Test func passesWhenEveryExpectedPairIsThereAndTheSame() throws {
        try withTemporaryDirectory { directory in
            try Self.writeCompleteSet(in: directory.appendingPathComponent("reports"))
            let result = try Self.compare(directory)
            #expect(result.status == 0, "\(result.log)")
            #expect(result.log.contains("compare-reports: 3 pair(s), all the same"), "\(result.log)")
            #expect(result.log.contains("ProjectWithFailures: no report expected"), "\(result.log)")
            #expect(!result.log.contains("examples.json") && !result.log.contains("BonMot-compare.json"), "\(result.log)")
        }
    }

    @Test func failsOnADifferentVerdictInACompleteSet() throws {
        try withTemporaryDirectory { directory in
            let reports = directory.appendingPathComponent("reports")
            try Self.writeCompleteSet(in: reports)
            try Self.report(["b::k1": "Survived", "b::k2": "Survived"])
                .write(to: reports.appendingPathComponent("muter-shared/BonMot.json"), atomically: true, encoding: .utf8)
            let result = try Self.compare(directory)
            #expect(result.status == 1, "\(result.log)")
            #expect(result.log.contains("compare-reports: 3 pair(s), DIFFERENT verdicts"), "\(result.log)")
        }
    }

    @Test(arguments: [
        (["muter-shared/ExampleApp.json"], ["muter-shared/ExampleApp.json (--shared-process): missing"]),
        (["muter/BonMot.json"], ["muter/BonMot.json (one process per mutant): missing"]),
        (["muter/BonMot.json", "muter-shared/BonMot.json"],
         ["muter/BonMot.json (one process per mutant): missing", "muter-shared/BonMot.json (--shared-process): missing"]),
        (["muter/ProjectWithTimeout-1s.json"], ["muter/ProjectWithTimeout-1s.json (one process per mutant): missing"]),
        (["muter-shared/summary.txt"], ["muter-shared/summary.txt (--shared-process): missing or unreadable"]),
    ])
    func failsWhenAnExpectedReportIsMissing(removed: [String], messages: [String]) throws {
        try withTemporaryDirectory { directory in
            let reports = directory.appendingPathComponent("reports")
            try Self.writeCompleteSet(in: reports)
            for path in removed { try Self.remove(reports, path) }
            let result = try Self.compare(directory)
            #expect(result.status == 1, "\(result.log)")
            for message in messages {
                #expect(result.log.contains("compare-reports: \(message)"), "\(result.log)")
            }
            #expect(result.log.contains("\(messages.count) report(s) missing, unreadable or malformed"), "\(result.log)")
        }
    }

    @Test(arguments: [
        ("{\"results\": [", "unreadable (not JSON"),
        ("[1, 2]", "malformed (not a report of xcmutate run"),
        ("{\"counts\": {}}", "malformed (not a report of xcmutate run"),
    ])
    func failsWhenAReportCannotBeRead(content: String, reason: String) throws {
        try withTemporaryDirectory { directory in
            let reports = directory.appendingPathComponent("reports")
            try Self.writeCompleteSet(in: reports)
            try content.write(to: reports.appendingPathComponent("muter-shared/ExampleApp.json"), atomically: true, encoding: .utf8)
            let result = try Self.compare(directory)
            #expect(result.status == 1, "\(result.log)")
            #expect(result.log.contains("compare-reports: muter-shared/ExampleApp.json (--shared-process): \(reason)"), "\(result.log)")
        }
    }

    @Test func failsWhenASummaryIsNotUTF8() throws {
        try withTemporaryDirectory { directory in
            let reports = directory.appendingPathComponent("reports")
            try Self.writeCompleteSet(in: reports)
            try Data([0x42, 0xff, 0xfe, 0x0a]).write(to: reports.appendingPathComponent("muter/summary.txt"))
            let result = try Self.compare(directory)
            #expect(result.status == 1, "\(result.log)")
            #expect(result.log.contains("compare-reports: muter/summary.txt (one process per mutant): missing or unreadable"), "\(result.log)")
        }
    }

    /// Without a simulator the script skips ExampleApp on both sides: that is no missing report. Skipped on one side
    /// only, the two runs did not run the same cases.
    @Test func acceptsACaseThatBothSidesSkipped() throws {
        try withTemporaryDirectory { directory in
            let reports = directory.appendingPathComponent("reports")
            try Self.writeCompleteSet(in: reports, exampleApp: false)
            let result = try Self.compare(directory)
            #expect(result.status == 0, "\(result.log)")
            #expect(result.log.contains("ExampleApp: skipped on both sides (skipped (no simulator UDID given))"), "\(result.log)")
            #expect(result.log.contains("compare-reports: 2 pair(s), all the same"), "\(result.log)")

            let summary = reports.appendingPathComponent("muter/summary.txt")
            let lines = try String(contentsOf: summary, encoding: .utf8)
                .replacingOccurrences(of: "ExampleApp: skipped (no simulator UDID given)", with: "ExampleApp: exit 0 in 2s ok — Killed 1")
            try lines.write(to: summary, atomically: true, encoding: .utf8)
            try Self.report(["e::k1": "Killed"]).write(to: reports.appendingPathComponent("muter/ExampleApp.json"), atomically: true, encoding: .utf8)
            let once = try Self.compare(directory)
            #expect(once.status == 1, "\(once.log)")
            #expect(once.log.contains("muter-shared/ExampleApp.json (--shared-process): skipped there but run on the other side"), "\(once.log)")
        }
    }

    /// A case that cannot be skipped needs its reports even when the summary says "skipped".
    @Test func aCaseThatCannotBeSkippedNeedsItsReports() throws {
        try withTemporaryDirectory { directory in
            let reports = directory.appendingPathComponent("reports")
            try Self.writeCompleteSet(in: reports)
            for side in ["muter", "muter-shared"] {
                try Self.remove(reports, "\(side)/BonMot.json")
                let summary = reports.appendingPathComponent("\(side)/summary.txt")
                try String(contentsOf: summary, encoding: .utf8)
                    .replacingOccurrences(of: "BonMot: exit 0 in 5s ok — Killed 1, Survived 1", with: "BonMot: skipped")
                    .write(to: summary, atomically: true, encoding: .utf8)
            }
            let result = try Self.compare(directory)
            #expect(result.status == 1, "\(result.log)")
            #expect(result.log.contains("muter/BonMot.json (one process per mutant): missing"), "\(result.log)")
        }
    }

    @Test func failsWhenTheScriptNamesNoCase() throws {
        try withTemporaryDirectory { directory in
            try Self.writeCompleteSet(in: directory.appendingPathComponent("reports"))
            let result = try Self.compare(directory, script: "echo nothing\n")
            #expect(result.status == 1, "\(result.log)")
            #expect(result.log.contains("no case found in"), "\(result.log)")
        }
    }

    /// The fixture's pairs too: when both checks of a pair ran, a missing report fails instead of being left out.
    @Test func failsWhenAReportOfTheFixturePairsIsMissing() throws {
        try withTemporaryDirectory { directory in
            let reports = directory.appendingPathComponent("reports")
            try FileManager.default.createDirectory(at: reports, withIntermediateDirectories: true)
            try Self.report(["f::k1": "Killed"]).write(to: reports.appendingPathComponent("fixture-units.json"), atomically: true, encoding: .utf8)
            let log = directory.appendingPathComponent("compare-reports.log")
            let code = """
                import importlib.util, sys
                spec = importlib.util.spec_from_file_location("run_checks", sys.argv[1])
                module = importlib.util.module_from_spec(spec)
                spec.loader.exec_module(module)
                sys.exit(module.compare_reports(sys.argv[2], {"fixture-units", "fixture-units-shared"}, reports=sys.argv[3]))
                """
            let done = try #require(runProcess("/usr/bin/python3", ["-c", code,
                repositoryRoot.appendingPathComponent("scripts/run-checks.py").path, log.path, reports.path]))
            let text = (try? String(contentsOf: log, encoding: .utf8)) ?? done.output
            #expect(done.status == 1, "\(text)")
            #expect(text.contains("compare-reports: fixture-units-shared.json: missing"), "\(text)")
        }
    }

    /// The cases read from the repository's own script: those that the Muter checks run.
    @Test func readsTheCasesOfVerifyMuterFixtures() throws {
        let code = """
            import importlib.util, sys
            spec = importlib.util.spec_from_file_location("run_checks", sys.argv[1])
            module = importlib.util.module_from_spec(spec)
            spec.loader.exec_module(module)
            for name, code, optional in module.muter_cases():
                print(name, code, optional)
            """
        let done = try #require(runProcess("/usr/bin/python3", ["-c", code, repositoryRoot.appendingPathComponent("scripts/run-checks.py").path]))
        #expect(done.status == 0, "\(done.output)")
        let lines = Set(done.output.split(separator: "\n").map(String.init))
        for expected in ["BonMot 0 False", "FFCParserCombinator 0 False", "ProjectWithConcurrency 0 False",
                         "ProjectWithFailures 6 False", "ExampleApp 0 True", "ProjectWithTimeout-1s None False"] {
            #expect(lines.contains(expected), "\(done.output)")
        }
    }
}
