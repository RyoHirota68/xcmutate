import Foundation
import Testing

/// scripts/ci-timing.py, offline: it answers from the recorded files of scripts/fixtures/ci-timing.
@Suite struct CITimingTests {
    static let script = repositoryRoot.appendingPathComponent("scripts/ci-timing.py").path
    static let fixtures = repositoryRoot.appendingPathComponent("scripts/fixtures/ci-timing")
    static let cases = fixtures.appendingPathComponent("cases.json").path
    static let release = fixtures.appendingPathComponent("release-0.22.0.json").path
    static let casesArguments = ["--replay", cases, "--workflow", "ci.yml", "--since", "2026-12-01", "--until", "2026-12-02"]
    static let releaseArguments = ["--replay", release, "--run", "51348494181", "--run", "51357117193",
                                   "--run", "51355911585", "--logs"]

    static func run(_ arguments: [String], pageSize: Int = 2) throws -> (status: Int32, output: String) {
        try #require(runProcess("/usr/bin/python3", [script] + arguments, environment: [
            "CI_TIMING_PAGE_SIZE": String(pageSize), "CI_TIMING_GH": "/nonexistent/gh",
        ]))
    }

    static func report(_ arguments: [String], pageSize: Int = 2) throws -> [String: Any] {
        let result = try run(arguments + ["--json", "-"], pageSize: pageSize)
        #expect(result.status == 0, "\(result.output)")
        return try #require(try JSONSerialization.jsonObject(with: Data(result.output.utf8)) as? [String: Any])
    }

    static func runs(_ report: [String: Any]) -> [Int: [String: Any]] {
        Dictionary(uniqueKeysWithValues: (report["runs"] as? [[String: Any]] ?? []).map { ($0["id"] as! Int, $0) })
    }

    static func jobs(_ report: [String: Any]) -> [Int: [String: Any]] {
        Dictionary(uniqueKeysWithValues: runs(report).values.flatMap { $0["jobs"] as? [[String: Any]] ?? [] }
            .map { ($0["id"] as! Int, $0) })
    }

    static func runner(_ report: [String: Any], _ kind: String) -> [String: Any] {
        ((report["totals"] as? [String: Any])?["by_runner"] as? [String: Any])?[kind] as? [String: Any] ?? [:]
    }

    /// A number of seconds from the JSON, in whole seconds (fractions cut off).
    static func number(_ value: Any?) -> Int? { (value as? NSNumber).map { Int($0.doubleValue) } }

    @Test func readsEveryPageOfRunsAndJobs() throws {
        let report = try Self.report(Self.casesArguments)
        #expect(Self.runs(report).keys.sorted() == [1, 2, 3, 4])
        #expect(Self.jobs(report).count == 14)
        let totals = try #require(report["totals"] as? [String: Any])
        #expect(totals["events"] as? [String: Int] == ["pull request": 1, "push": 2, "manual": 1])
        #expect(totals["rerun_runs"] as? Int == 1)
        #expect(totals["unfinished_runs"] as? Int == 1)
    }

    @Test func aJobWithoutARunnerHasOnlyATimeToCancellation() throws {
        let jobs = try Self.jobs(Self.report(Self.casesArguments))
        let confirmed = try #require(jobs[12]), unexplained = try #require(jobs[13])
        #expect(confirmed["class"] as? String == "no-runner")
        #expect(confirmed["cause"] as? String == "not acquired")
        #expect(Self.number(confirmed["to_cancellation"]) == 900)
        #expect(confirmed["queue"] is NSNull && confirmed["execution"] is NSNull)
        // Without the annotation, a cancellation alone does not say why
        #expect(unexplained["class"] as? String == "no-runner")
        #expect(unexplained["cause"] as? String == "unknown")
        #expect(jobs[31]?["conclusion"] as? String == "failure")
        #expect(jobs[31]?["cause"] as? String == "unknown")
        #expect(jobs[14]?["class"] as? String == "skipped")
    }

    @Test func aJobCancelledAfterItsStartKeepsItsQueueAndExecution() throws {
        let report = try Self.report(Self.casesArguments)
        let job = try #require(Self.jobs(report)[24])
        #expect(job["class"] as? String == "assigned")
        #expect(Self.number(job["queue"]) == 42 * 60)
        #expect(Self.number(job["execution"]) == 4 * 60)
        #expect(Self.number(job["to_cancellation"]) == 46 * 60)
        let mac = Self.runner(report, "macOS")
        #expect(mac["cancelled_after_start"] as? Int == 1)
        #expect(mac["no_runner"] as? Int == 3)
        #expect(mac["not_acquired"] as? Int == 1)
        #expect(mac["assigned"] as? Int == 5)
        #expect(mac["decided"] as? Int == 8)
        #expect(mac["unknown"] as? Int == 1)
        #expect(mac["unfinished"] as? Int == 1)
        let queue = try #require(mac["queue"] as? [String: Any])
        #expect(queue["n"] as? Int == 5)
        #expect(Self.number(queue["median"]) == 11 * 60)
        #expect(queue["p90"] is NSNull)    // fewer than 10 values
    }

    @Test func overlappingJobsSumToMoreRunnerTimeThanElapsed() throws {
        let run = try #require(Self.runs(Self.report(Self.casesArguments))[2])
        #expect(Self.number(run["elapsed"]) == 51 * 60)
        #expect(Self.number((run["runner_time"] as? [String: Any])?["macOS"]) == 84 * 60)
        // Jobs that end and start in the same second do not count as running at once
        #expect(run["peak_parallel"] as? Int == 2)
    }

    @Test func aRunRunAgainCountsEveryAttempt() throws {
        let report = try Self.report(Self.casesArguments)
        let run = try #require(Self.runs(report)[3])
        #expect(run["attempts"] as? Int == 2)
        #expect(Self.number(run["elapsed"]) == 71 * 60)
        #expect(Self.number((run["runner_time"] as? [String: Any])?["macOS"]) == 10 * 60)
        #expect(Self.jobs(report)[33]?["attempt"] as? Int == 2)
    }

    @Test func unfinishedAndInconsistentJobsAreMarked() throws {
        let report = try Self.report(Self.casesArguments)
        let jobs = Self.jobs(report)
        #expect(jobs[25]?["class"] as? String == "unknown")
        #expect(jobs[41]?["class"] as? String == "unfinished")
        #expect(jobs[41]?["reason"] as? String == "waiting")
        #expect(jobs[42]?["reason"] as? String == "running")
        let run = try #require(Self.runs(report)[4])
        #expect(run["finished"] as? Bool == false)
        #expect(run["elapsed"] is NSNull)
    }

    /// The release dry run, the pre-tag checks of 0.22.0 and a CI run whose macOS job got no runner, as recorded.
    @Test func matchesTheRecordedReleaseRuns() throws {
        let report = try Self.report(Self.releaseArguments, pageSize: 100)
        let runs = Self.runs(report), jobs = Self.jobs(report)
        let dryRun = try #require(runs[51348494181])
        #expect(Self.number(dryRun["elapsed"]) == 35 * 60 + 10)
        #expect(Self.number((dryRun["runner_time"] as? [String: Any])?["Linux"]) == 17 * 60 + 28)
        #expect(Self.number(jobs[158644132747]?["queue"]) == 5 * 60 + 11)    // build waited for a macOS runner
        #expect(jobs[158662735553]?["class"] as? String == "skipped")         // publish, in a dry run

        let checks = try #require(runs[51357117193])
        #expect(checks["workflow_ref"] as? String == "3a1c4a0f86833d20742a3603d739833a83f5cc08")
        #expect(checks["checked_commit"] as? String == "3a1c4a0f86833d20742a3603d739833a83f5cc08")
        #expect(checks["finished"] as? Bool == false)
        let muter = try #require(jobs[158667600001])
        #expect(muter["cause"] as? String == "not acquired")
        #expect(Self.number(muter["to_cancellation"]) == 15 * 60 + 2)
        #expect(Self.number(jobs[158667600230]?["queue"]) == 10 * 60 + 25)
        let durations = (jobs[158667600230]?["checks"] as? [[String: Any]] ?? []).map {
            ($0["check"] as? String ?? "", Self.number($0["seconds"]) ?? -1)
        }
        #expect(durations.map(\.0) == ["generated-programs", "public-corpus"])
        #expect(durations.map(\.1) == [111, 358])

        #expect(jobs[158663273193]?["cause"] as? String == "not acquired")
        let linuxQueue = try #require(Self.runner(report, "Linux")["queue"] as? [String: Any])
        #expect(linuxQueue["n"] as? Int == 10)
        #expect(Self.number(linuxQueue["p90"]) == 8)
    }

    @Test func writesMarkdownAndJSONTogether() throws {
        try withTemporaryDirectory { directory in
            let json = directory.appendingPathComponent("timing.json").path
            let result = try Self.run(Self.casesArguments + ["--json", json])
            #expect(result.status == 0)
            #expect(result.output.contains("| macOS | 10 | 5 of 8 (62%) |"))
            #expect(result.output.contains("no runner recorded, cancelled; cause: not acquired"))
            #expect(result.output.contains("| 11m 00s / n<10 (n=5) |"))
            #expect(FileManager.default.fileExists(atPath: json))
        }
    }

    @Test func aRecordedFileReplaysToTheSameReport() throws {
        try withTemporaryDirectory { directory in
            let copy = directory.appendingPathComponent("copy.json").path
            let first = try Self.run(Self.releaseArguments + ["--json", "-", "--record", copy], pageSize: 100)
            #expect(first.status == 0)
            var again = Self.releaseArguments
            again[1] = copy
            let second = try Self.run(again + ["--json", "-"], pageSize: 100)
            #expect(second.status == 0)
            #expect(first.output == second.output)
        }
    }

    /// Writes a changed copy of a fixture and runs the script on it.
    static func onCopy(of fixture: String, _ arguments: [String], pageSize: Int = 2,
                       _ change: (inout [String: Any]) -> Void) throws -> (status: Int32, output: String) {
        try withTemporaryDirectory { directory in
            var data = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: fixture))) as? [String: Any])
            var responses = try #require(data["responses"] as? [String: Any])
            change(&responses)
            data["responses"] = responses
            let copy = directory.appendingPathComponent("copy.json")
            try JSONSerialization.data(withJSONObject: data).write(to: copy)
            var changed = arguments
            changed[1] = copy.path
            return try run(changed, pageSize: pageSize)
        }
    }

    @Test func aRunNamedTwiceIsCountedOnce() throws {
        let report = try Self.report(["--replay", Self.release, "--run", "51357117193", "--run", "51357117193"], pageSize: 100)
        #expect(Self.runs(report).count == 1)
        #expect((report["totals"] as? [String: Any])?["runs"] as? Int == 1)
        #expect(Self.runner(report, "macOS")["jobs"] as? Int == 3)
    }

    @Test func saysWhenTheListingLeftRunsOut() throws {
        let page2 = "repos/owner/repo/actions/workflows/ci.yml/runs?created=2026-12-01..2026-12-02&per_page=2&page=2"
        let result = try Self.onCopy(of: Self.cases, Self.casesArguments) { responses in
            var page = responses[page2] as! [String: Any]
            page["workflow_runs"] = Array((page["workflow_runs"] as! [Any]).prefix(1))
            responses[page2] = page
        }
        #expect(result.status == 0)
        #expect(result.output.contains("1 runs that the filter matched were not listed"))
        #expect(result.output.contains("**Incomplete:** GitHub matched 1 more runs than it listed"))
    }

    @Test func aLogThatCannotBeReadLeavesItsJobUnknownAndTheReportGoesOn() throws {
        let log = "repos/RyoHirota68/xcmutate/actions/jobs/158667600230/logs"
        let result = try Self.onCopy(of: Self.release, Self.releaseArguments + ["--json", "-"], pageSize: 100) {
            $0[log] = nil
        }
        #expect(result.status == 0)
        #expect(result.output.contains("its commit and checks stay unknown"))
        #expect(result.output.contains(#""log": "could not be read""#))
    }

    @Test func aPullRequestRunDoesNotNameTheCommitItChecked() throws {
        let runs = try Self.runs(Self.report(Self.casesArguments))
        #expect(runs[1]?["checked_commit"] is NSNull)    // pull request: a merge commit
        #expect(runs[2]?["checked_commit"] as? String == String(repeating: "0", count: 39) + "2")
    }

    @Test func stopsWhenAnAnswerIsMissingOrTheArgumentsDoNotFit() throws {
        let missing = try Self.run(["--replay", Self.cases, "--run", "999"])
        #expect(missing.status == 1)
        #expect(missing.output.contains("no answer for repos/owner/repo/actions/runs/999"))
        #expect(try Self.run(["--replay", Self.cases]).status == 2)
        #expect(try Self.run(["--replay", Self.cases, "--run", "1", "--since", "2026-12-01"]).status == 2)
        #expect(try Self.run(["--replay", Self.cases, "--run", "1", "--workflow", "ci.yml"]).status == 2)
    }
}
