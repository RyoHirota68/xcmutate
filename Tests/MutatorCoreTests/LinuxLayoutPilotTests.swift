import Foundation
import Testing

/// The pilot of #359: scripts/require-jobs.sh (the step of a job that stands for two parallel jobs), the workflows
/// linux-checks.yml and linux-layout-pilot.yml against ci.yml, and scripts/linux-layout-pilot.py against recorded
/// runs (scripts/fixtures/linux-layout-pilot) and a fake gh.
@Suite struct LinuxLayoutPilotTests {
    static let requireJobs = repositoryRoot.appendingPathComponent("scripts/require-jobs.sh").path
    static let pilot = repositoryRoot.appendingPathComponent("scripts/linux-layout-pilot.py").path
    static let fixture = repositoryRoot.appendingPathComponent("scripts/fixtures/linux-layout-pilot/runs.json").path

    static func workflow(_ name: String) throws -> String {
        try String(contentsOf: repositoryRoot.appendingPathComponent(".github/workflows/\(name)"), encoding: .utf8)
    }

    /// The lines of one job of a workflow: from `  <id>:` to the next job at the same indentation.
    static func job(_ id: String, of text: String) throws -> String {
        let rest = try #require(text.components(separatedBy: "\n  \(id):\n").dropFirst().first, "no job \(id)")
        var lines: [Substring] = []
        for line in rest.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.hasPrefix("  "), !line.hasPrefix("   "), line.hasSuffix(":"), !line.contains(" #") { break }
            lines.append(line)
        }
        return lines.joined(separator: "\n")
    }

    // MARK: require-jobs.sh

    static func require(_ arguments: [String], summary: URL? = nil) throws -> (status: Int32, output: String) {
        var environment = ["GITHUB_SERVER_URL": "https://github.com", "GITHUB_REPOSITORY": "owner/repo",
                           "GITHUB_RUN_ID": "77", "GITHUB_RUN_ATTEMPT": "2"]
        if let summary { environment["GITHUB_STEP_SUMMARY"] = summary.path }
        return try #require(runProcess("/bin/sh", [requireJobs] + arguments, environment: environment))
    }

    @Test func passesOnlyWhenEveryJobSucceeded() throws {
        try withTemporaryDirectory { directory in
            let summary = directory.appendingPathComponent("summary.md")
            let passed = try Self.require(["linux (swift 6.3)", "unit=success", "runner=success"], summary: summary)
            #expect(passed.status == 0, "\(passed.output)")
            #expect(passed.output.contains("linux (swift 6.3): every job succeeded"))
            let table = try String(contentsOf: summary, encoding: .utf8)
            #expect(table.contains("| unit | success |") && table.contains("| runner | success |"), "\(table)")
        }
    }

    /// A failure, a cancellation (a job not acquired by a runner ends so), a skipped job and a `needs` entry that names
    /// no job (an empty result) each fail it, with an annotation that names the job and links the run's attempt.
    @Test(arguments: ["failure", "cancelled", "skipped", ""])
    func anyOtherResultFails(_ result: String) throws {
        let outcome = try Self.require(["linux (swift 6.4)", "unit=success", "runner=\(result)"])
        #expect(outcome.status == 1, "\(outcome.output)")
        let shown = result.isEmpty ? "no result" : result
        #expect(outcome.output.contains(
            "::error title=linux (swift 6.4)::runner ended with '\(shown)'; its log: https://github.com/owner/repo/actions/runs/77/attempts/2"),
            "\(outcome.output)")
        #expect(!outcome.output.contains("::error title=linux (swift 6.4)::unit"))
    }

    @Test func refusesACallWithoutJobsOrWithAMalformedOne() throws {
        #expect(try Self.require(["linux (swift 6.3)"]).status == 2)
        #expect(try Self.require(["linux (swift 6.3)", "unit"]).status == 2)
        #expect(try Self.require(["linux (swift 6.3)", "=success"]).status == 2)
        // The title of an annotation cannot hold a comma or a colon as they are
        let escaped = try Self.require(["a, b: c", "unit=failure"])
        #expect(escaped.output.contains("::error title=a%2C b%3A c::unit ended with 'failure'"), "\(escaped.output)")
    }

    // MARK: the workflows

    /// The task `all` of linux-checks.yml runs what the job `linux` of ci.yml runs, in the same order, so that the
    /// pilot's serial layout times the checks that pull requests get.
    @Test func theCalledWorkflowRunsTheCommandsOfCI() throws {
        func commands(_ text: String) -> [String] {
            // The one-line `run:` values and the lines of the block that installs python3; the other blocks of
            // linux-checks.yml (the check of the task, the injected failure) have no counterpart in ci.yml
            text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.compactMap { line in
                if line.hasPrefix("run: ") { return line == "run: |" ? nil : String(line.dropFirst(5)) }
                return line.hasPrefix("apt-get ") || line.hasPrefix("git config ") ? line : nil
            }
        }
        let ci = try commands(Self.job("linux", of: Self.workflow("ci.yml")))
        let called = try commands(Self.job("check", of: Self.workflow("linux-checks.yml")))
        #expect(ci == ["swift build", "apt-get update && apt-get install -y --no-install-recommends python3",
                       "git config --global --add safe.directory \"$GITHUB_WORKSPACE\"", "scripts/portable-unit-tests.sh",
                       "scripts/slow-suites.py .build/portable-unit-tests/test.log >> \"$GITHUB_STEP_SUMMARY\" || true",
                       "scripts/verify-swiftpm-runner.sh"], "\(ci)")
        #expect(called == ci, "linux-checks.yml: \(called)")
        let ciJob = try Self.job("linux", of: Self.workflow("ci.yml"))
        let calledJob = try Self.job("check", of: Self.workflow("linux-checks.yml"))
        #expect(ciJob.contains("timeout-minutes: 30") && calledJob.contains("timeout-minutes: 30"))
    }

    /// Each result job of the split layout depends on its own toolchain's two jobs, runs with always() (a skipped job
    /// would pass a required check), and hands both results to require-jobs.sh.
    @Test(arguments: ["6.3", "6.4"])
    func eachResultJobRequiresItsOwnToolchainsJobs(_ version: String) throws {
        let id = version.replacingOccurrences(of: ".", with: "-")
        let text = try Self.workflow("linux-layout-pilot.yml")
        let job = try Self.job("linux-\(id)", of: text)
        #expect(job.contains("if: always() && "), "\(job)")
        #expect(job.contains("needs: [unit-\(id), runner-\(id)]"), "\(job)")
        #expect(job.contains("name: pilot linux (swift \(version))"))
        #expect(job.contains("scripts/require-jobs.sh \"pilot linux (swift \(version))\""))
        #expect(job.contains("\"pilot unit (swift \(version))=${{ needs.unit-\(id).result }}\""), "\(job)")
        #expect(job.contains("\"pilot runner (swift \(version))=${{ needs.runner-\(id).result }}\""), "\(job)")
        for part in ["unit", "runner"] {
            let work = try Self.job("\(part)-\(id)", of: text)
            #expect(work.contains("swift: \"\(version)\"") && work.contains("task: \(part)"), "\(work)")
            #expect(work.contains("inject-failure: ${{ inputs.inject == '\(part)-\(version)' }}"), "\(work)")
        }
    }

    // MARK: linux-layout-pilot.py compare

    static func compare(_ arguments: [String]) throws -> (status: Int32, output: String) {
        try #require(runProcess("/usr/bin/python3", [pilot, "compare"] + arguments,
                                environment: ["LINUX_LAYOUT_PILOT_GH": "/nonexistent/gh"]))
    }

    static func comparison(_ replay: String = fixture, _ runs: [String] = ["101", "102", "103", "104", "105", "106"]) throws -> [String: Any] {
        let result = try compare(["--replay", replay, "--json", "-"] + runs)
        #expect(result.status == 0, "\(result.output)")
        return try #require(try JSONSerialization.jsonObject(with: Data(result.output.utf8)) as? [String: Any])
    }

    static func number(_ value: Any?) -> Int? { (value as? NSNumber).map { Int($0.doubleValue) } }

    @Test func timesEachRunToTheEndOfItsResultJobs() throws {
        let runs = try #require(Self.comparison()["runs"] as? [[String: Any]])
        let byId = Dictionary(uniqueKeysWithValues: runs.map { ($0["id"] as! Int, $0) })
        // serial: the later of its two jobs; split: the later of its two result jobs, the extra jobs included
        #expect(Self.number(byId[101]?["time_to_results"]) == 510)
        #expect(Self.number(byId[102]?["time_to_results"]) == 300)
        #expect(Self.number(byId[103]?["time_to_results"]) == 320)
        #expect(Self.number(byId[104]?["time_to_results"]) == 540)
        // A re-run attempt counts: the result job of attempt 2 ended at 670 s
        #expect(Self.number(byId[105]?["time_to_results"]) == 670)
        #expect(byId[105]?["attempts"] as? Int == 2)
        #expect(byId[105]?["excluded"] as? String == "injected: runner-6.4")
        // A runner job that no runner took fails its result job: the run is listed and left out
        #expect(byId[106]?["excluded"] as? String == "a result job did not pass")
        #expect(byId[106]?["results"] as? [String: String] == ["6.3": "success", "6.4": "failure"])
        #expect(Self.number(byId[101]?["longest_queue"]) == 20)
    }

    @Test func pairsTheRunsAndComparesTheirMedians() throws {
        let commits = try #require(Self.comparison()["commits"] as? [[String: Any]])
        let commit = try #require(commits.only)
        let pairs = try #require(commit["pairs"] as? [[String: Any]])
        #expect(pairs.map { [$0["serial"] as? Int, $0["split"] as? Int] } == [[101, 102], [104, 103]])
        #expect(pairs.map { Self.number($0["difference"]) } == [-210, -220])
        #expect(Self.number(commit["median_change"]) == 310 - 525)    // the medians of split and of serial
        #expect(commit["coverage_agrees"] as? Bool == true)
        let layouts = try #require(commit["layouts"] as? [String: [String: Any]])
        #expect(layouts["serial"]?["runs"] as? Int == 2 && layouts["split"]?["runs"] as? Int == 2)
        // The runner time of split includes its result jobs: 4 jobs and 2 of 10 s
        #expect(Self.number(layouts["split"]?["median_linux_runner_time"]) == (980 + 1060) / 2)
    }

    /// The coverage is read only within the step that writes it: the line "== not a section" in the output of the
    /// unit tests of run 101 is not a section of the runner check, and neither is a compiler warning that holds
    /// "runner == .swiftpm" within the runner check (a section starts its line).
    @Test func readsTheCoverageFromTheLogs() throws {
        let runs = try #require(Self.comparison()["runs"] as? [[String: Any]])
        let serial = try #require(runs.first { $0["id"] as? Int == 101 })
        let coverage = try #require(serial["coverage"] as? [String: [String: Any]])
        #expect(coverage["6.3"]?["runner_sections"] as? [String] == ["== 1. LogicKit", "== 2. Each kind of result"])
        #expect(coverage["6.3"]?["runner_passed"] as? Bool == true)
        #expect((coverage["6.4"]?["unit"] as? [String: Any])?["ran"] as? String == "900")
    }

    @Test func aDifferentCoverageIsReported() throws {
        try withTemporaryDirectory { directory in
            var data = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: Self.fixture))) as? [String: Any])
            var responses = try #require(data["responses"] as? [String: Any])
            let key = try #require(responses.keys.sorted().first { key in
                key.hasSuffix("/logs") && (responses[key] as? String)?.contains("ran 900") == true
            })
            responses[key] = (responses[key] as? String)?.replacingOccurrences(of: "ran 900", with: "ran 899")
            data["responses"] = responses
            let replay = directory.appendingPathComponent("changed.json")
            try JSONSerialization.data(withJSONObject: data).write(to: replay)
            let commit = try #require((Self.comparison(replay.path, ["101", "102", "103", "104"])["commits"] as? [[String: Any]])?.only)
            #expect(commit["coverage_agrees"] as? Bool == false)
            let markdown = try Self.compare(["--replay", replay.path, "101", "102", "103", "104"])
            #expect(markdown.output.contains("coverage (unit tests ran, runner check sections): NOT the same in every run"))
        }
    }

    @Test func refusesACompareWithoutRunsAndFailsOnAMissingAnswer() throws {
        #expect(try Self.compare(["--replay", Self.fixture]).status == 2)
        let missing = try Self.compare(["--replay", Self.fixture, "999"])
        #expect(missing.status == 1 && missing.output.contains("no answer for"), "\(missing.output)")
    }

    // MARK: linux-layout-pilot.py dispatch

    static let fakeGH = #"""
    #!/usr/bin/python3
    # Answers the calls of scripts/linux-layout-pilot.py dispatch: each `workflow run` makes a run whose title
    # names the layout, and `run view` says it is running once, then completed.
    import json, os, sys
    args = sys.argv[1:]
    state_path = os.environ["FAKE_GH_STATE"]
    state = json.load(open(state_path)) if os.path.exists(state_path) else {"runs": [], "views": {}}
    with open(os.environ["FAKE_GH_LOG"], "a") as log:
        log.write(json.dumps(args) + "\n")
    def save():
        json.dump(state, open(state_path, "w"))
    if args[:2] == ["workflow", "run"]:
        fields = dict(a.split("=", 1) for a in args[3:] if "=" in a)
        state["runs"].append({"databaseId": 500 + len(state["runs"]),
                              "displayTitle": f"Linux layout pilot: {fields['layout']} at {fields['ref']}"})
        save(); sys.exit(0)
    if args[:2] == ["run", "list"]:
        runs = sorted(state["runs"], key=lambda r: -r["databaseId"])
        print(json.dumps(runs[:1] if "1" == args[args.index("--limit") + 1] else runs)); sys.exit(0)
    if args[:2] == ["run", "view"]:
        n = state["views"].get(args[2], 0)
        state["views"][args[2]] = n + 1
        save()
        print(json.dumps({"status": "completed" if n else "in_progress", "conclusion": "success" if n else None}))
        sys.exit(0)
    print("fake gh: unexpected " + " ".join(args), file=sys.stderr)
    sys.exit(1)
    """#

    @Test func dispatchesThePairsOneAfterTheOtherInAlternatingOrder() throws {
        try withTemporaryDirectory { directory in
            let gh = directory.appendingPathComponent("gh")
            try writeExecutable(Self.fakeGH, to: gh)
            let out = directory.appendingPathComponent("runs.json"), log = directory.appendingPathComponent("calls.log")
            let sha = String(repeating: "c", count: 40)
            let result = try #require(runProcess("/usr/bin/python3", [Self.pilot, "dispatch", "--ref", sha, "--pairs", "2",
                                                                      "--out", out.path, "--poll", "0"], environment: [
                "LINUX_LAYOUT_PILOT_GH": gh.path, "FAKE_GH_STATE": directory.appendingPathComponent("state.json").path,
                "FAKE_GH_LOG": log.path,
            ]))
            #expect(result.status == 0, "\(result.output)")
            let written = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: out)) as? [String: Any])
            let runs = try #require(written["runs"] as? [[String: Any]])
            #expect(runs.map { $0["layout"] as? String } == ["serial", "split", "split", "serial"])
            #expect(runs.map { $0["id"] as? Int } == [500, 501, 502, 503])
            #expect(runs.allSatisfy { $0["ref"] as? String == sha && $0["conclusion"] as? String == "success" })
            // Never two at once: each run is seen completed before the next dispatch
            let calls = try String(contentsOf: log, encoding: .utf8).split(separator: "\n").map(String.init)
            let dispatches = calls.enumerated().filter { $0.element.contains("\"workflow\", \"run\"") }.map(\.offset)
            let views = calls.enumerated().filter { $0.element.contains("\"run\", \"view\"") }.map(\.offset)
            #expect(dispatches.count == 4 && views.count == 8)
            for (index, dispatch) in dispatches.enumerated().dropFirst() {
                #expect(views.filter { $0 < dispatch }.count == 2 * index, "\(calls)")
            }
        }
    }

    @Test func refusesADispatchOfABranchName() throws {
        let result = try #require(runProcess("/usr/bin/python3", [Self.pilot, "dispatch", "--ref", "main", "--out", "/dev/null"],
                                             environment: ["LINUX_LAYOUT_PILOT_GH": "/nonexistent/gh"]))
        #expect(result.status == 2 && result.output.contains("full commit SHA"), "\(result.output)")
    }
}
