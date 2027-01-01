import Foundation
import Testing

/// scripts/watch-regressions.py, against a fake `gh` that makes the answers of GitHub for one run of regressions.yml
/// from a short description of each attempt, and logs each call; and on the recording of the run of #275.
@Suite struct WatchRegressionsTests {
    static let script = repositoryRoot.appendingPathComponent("scripts/watch-regressions.py").path
    static let recording = repositoryRoot.appendingPathComponent("scripts/fixtures/watch-regressions/pr-275.json").path
    static let sha = "0123456789abcdef0123456789abcdef01234567"
    static let other = "fedcba9876543210fedcba9876543210fedcba98"

    /// Two batches, A B and C D. An attempt: "build" and each of "batches" is success, not-acquired (cancelled
    /// without a runner, with GitHub's annotation), no-annotation, annotation-error, failure (it ran and failed) or
    /// started-cancelled; a batch of a build that did not pass is skipped, as GitHub does. The logs hold terminal escape
    /// sequences (the colored script of a step, as GitHub's do): like gh 2.102 and later, it refuses to print them without
    /// --allow-escape-sequences; with "gh": "old", like an older gh, it does not know the flag and prints them (#678).
    static let fakeGH = #"""
    #!/usr/bin/python3
    import json, os, re, sys
    args = sys.argv[1:]
    state = json.load(open(os.environ["FAKE_GH_STATE"]))
    with open(os.environ["FAKE_GH_LOG"], "a") as log:
        log.write(json.dumps(args) + "\n")
    calls = [json.loads(line) for line in open(os.environ["FAKE_GH_LOG"])]
    ESCAPES = "--allow-escape-sequences"
    escapes = ESCAPES in args
    if escapes and state.get("gh") == "old":
        print(f"unknown flag: {ESCAPES}\n\nUsage:  gh api <endpoint> [flags]", file=sys.stderr); sys.exit(1)
    args = [a for a in args if a != ESCAPES]
    calls = [[a for a in c if a != ESCAPES] for c in calls]
    R, RUN, HEAD = "owner/repo", 77, state["head"]
    FIXTURES = {1: ["A", "B"], 2: ["C", "D"]}
    NOT_ACQUIRED = "The job was not acquired by Runner of type hosted even after multiple attempts"
    def out(value):
        print(value if isinstance(value, str) else json.dumps(value)); sys.exit(0)
    def fail(message):
        print(message, file=sys.stderr); sys.exit(1)
    def is_run_read(call):
        return call[0] == "api" and call[-1] == f"repos/{R}/actions/runs/{RUN}"
    def attempt_at(i):    # the latest attempt when call i was made
        reruns = sum(1 for c in calls[:i] if c[:2] == ["run", "rerun"])
        reads = sum(1 for c in calls[:i + 1] if is_run_read(c))
        manual = state.get("manual_retry_after_reads")
        return state.get("initial", 1) + reruns + (1 if manual is not None and reads > manual else 0)
    current = attempt_at(len(calls) - 1)
    def spec(n):
        return state["attempts"][min(n, len(state["attempts"])) - 1]
    def stamp(n, offset):
        return f"2026-12-01T{(n - 1) * 2 + offset // 3600:02d}:{offset % 3600 // 60:02d}:{offset % 60:02d}Z"
    def kind(n, slot):
        s = spec(n)
        if slot == 2:
            return s.get("build", "success")
        if slot > 10:
            return "skipped" if s.get("build", "success") != "success" else s.get("batches", ["success"] * 2)[slot - 11]
        return "success"
    def job(n, slot, name, k, created, ran=500):
        base = {"id": n * 100 + slot, "name": name, "run_attempt": n, "status": "completed", "labels": ["macos-latest"],
                "html_url": f"https://github.com/{R}/actions/runs/{RUN}/job/{n * 100 + slot}",
                "created_at": stamp(n, created)}
        if k in ("success", "failure", "started-cancelled"):
            return dict(base, conclusion={"started-cancelled": "cancelled"}.get(k, k), runner_name="runner",
                        steps=[{"name": "Set up job"}], started_at=stamp(n, created + 60),
                        completed_at=stamp(n, created + 60 + ran))
        if k == "skipped":
            return dict(base, conclusion="skipped", runner_name=None, steps=[], started_at=stamp(n, created),
                        completed_at=stamp(n, created))
        return dict(base, conclusion="cancelled", runner_name="", steps=[], started_at=stamp(n, created),
                    completed_at=stamp(n, created + 900))
    def jobs(n):
        s = spec(n)
        out = [job(n, 1, "plan", s.get("plan", "success"), 0, 30), job(n, 2, "build", kind(n, 2), 40)]
        if kind(n, 2) == "success":
            out += [job(n, 10 + i, f"regressions ({i}: {FIXTURES[i][0]} and 1 more)", kind(n, 10 + i), 700, 1200)
                    for i in (1, 2)]
        else:
            out.append(job(n, 19, "regressions (${{ matrix.batch.label }})", "skipped", 1000))
        passed = all(j["conclusion"] in ("success", "skipped") for j in out) and kind(n, 2) == "success"
        out.append(job(n, 3, "regressions", "success" if passed and not s.get("summing_extra") else "failure", 2000, 10))
        return out
    def conclusion(n):
        if "conclusion" in spec(n):
            return spec(n)["conclusion"]
        return "success" if all(j["conclusion"] in ("success", "skipped") for j in jobs(n)) else "failure"
    def run(n, latest):
        status = "completed"
        if latest:
            same = sum(1 for i, c in enumerate(calls) if is_run_read(c) and attempt_at(i) == n)
            status = "in_progress" if same <= state.get("running", {}).get(str(n), 0) else "completed"
        return {"id": RUN, "name": "Regressions", "path": state.get("path", ".github/workflows/regressions.yml"),
                "event": state.get("event", "workflow_dispatch"), "display_title": state.get("title", "Regressions of fix"),
                "head_branch": "fix", "head_sha": state.get("run_sha", HEAD), "run_attempt": n, "status": status,
                "conclusion": conclusion(n) if status == "completed" else None, "created_at": stamp(1, 0),
                "run_started_at": stamp(n, 0), "updated_at": stamp(n, 2100),
                "html_url": f"https://github.com/{R}/actions/runs/{RUN}", "repository": {"full_name": R}}
    def logs(n, slot):
        s = spec(n)
        if slot == 1:
            if s.get("plan_log") == "error":
                fail("HTTP 410: Gone")
            lines = ["\x1b[36;1mgit log -1 --format='checking %H %s'\x1b[0m", f"checking {s.get('plan_sha', HEAD)} the change"]
            lines += [f"batch {i}: {' '.join(FIXTURES[i])} (about 20 min, timeout 50 min)" for i in (1, 2)]
            if s.get("only"):
                lines.append("only A: a run to look into one fixture, not the check of all of them")
        else:
            if s.get("summing_log") == "error":
                fail("HTTP 410: Gone")
            if s.get("summing_log") == "binary":    # a byte that is not UTF-8, in a line the script does not use
                sys.stdout.buffer.write(b"2026-12-01T00:00:00.0000000Z \xff\xfe\n"); sys.stdout.flush()
            problems = []
            for i in (1, 2):
                k = "skipped" if kind(n, 2) != "success" else kind(n, 10 + i)
                if k == "failure":
                    problems += [f"{x}: failed" for x in FIXTURES[i]]
                elif k != "success":
                    problems += [f"{x}: no result" for x in FIXTURES[i]]
            problems += s.get("summing_extra", [])
            lines = ["\x1b[36;1mecho \"planning: $PLANNING; build: $BUILD; the batches: $BATCHES\"\x1b[0m",
                     f"planning: success; build: {kind(n, 2)}; the batches: x"]
            lines.append("not passed: " + "; ".join(problems) if problems else "all 4 planned fixture(s) passed (4 of 4)")
        if not escapes and state.get("gh") != "old":
            fail(f"the response contains terminal escape sequences; pass {ESCAPES} to output it anyway")
        out("\n".join(f"2026-12-01T00:00:{i:02d}.0000000Z {line}" for i, line in enumerate(lines)))
    if args[:2] == ["run", "rerun"]:
        sys.exit(state.get("rerun_status", 0))
    if args[:2] == ["repo", "view"]:    # only in a clone, as gh
        if os.getcwd() == "/":
            fail("failed to run git: fatal: not a git repository")
        out(R)
    if args[0] != "api":
        fail("fake gh: unexpected " + " ".join(args))
    path = args[-1]
    if state.get("times_error") and re.fullmatch(rf"repos/{R}/actions/runs/{RUN}/attempts/1", path):
        fail("HTTP 502: Bad Gateway")
    if path == f"repos/{R}/actions/runs/{RUN}":
        out(run(current, True))
    m = re.fullmatch(rf"repos/{R}/actions/runs/{RUN}/attempts/(\d+)", path)
    if m:
        out(run(int(m.group(1)), False))
    m = re.fullmatch(rf"repos/{R}/actions/runs/{RUN}/attempts/(\d+)/jobs\?per_page=100&page=1", path)
    if m:
        found = jobs(int(m.group(1)))
        out({"total_count": len(found), "jobs": found})
    m = re.fullmatch(rf"repos/{R}/check-runs/(\d+)/annotations", path)
    if m:
        k = kind(int(m.group(1)) // 100, int(m.group(1)) % 100)
        if k == "annotation-error":
            fail("HTTP 502: Bad Gateway")
        out([{"message": NOT_ACQUIRED}] if k == "not-acquired" else [])
    m = re.fullmatch(rf"repos/{R}/actions/jobs/(\d+)/logs", path)
    if m:
        logs(int(m.group(1)) // 100, int(m.group(1)) % 100)
    if path == f"repos/{R}/actions/runs/{RUN}/artifacts?per_page=100":
        names = ["xcmutate", "regression-results-1", "regression-results-2"]
        out({"artifacts": [{"name": x, "expired": x in state.get("expired", []), "expires_at": "2099-01-01T00:00:00Z"}
                           for x in names]})
    if path == f"repos/{R}/git/ref/heads/fix":
        heads = state.get("branch_heads", [HEAD])
        reads = sum(1 for c in calls if c[0] == "api" and c[-1] == path)
        head = heads[min(reads, len(heads)) - 1]
        if head is None:
            fail("HTTP 404: Not Found")
        out({"ref": "refs/heads/fix", "object": {"sha": head, "type": "commit"}})
    if path == f"repos/{R}":
        out({"full_name": R, "default_branch": "main"})
    if path == f"repos/{R}/compare/main...{HEAD}":
        out({"status": "ahead", "files": [{"filename": f} for f in state.get("changed", ["Sources/A.swift"])]})
    if path.startswith(f"repos/{R}/git/ref/tags/"):
        fail("HTTP 404: Not Found")
    fail("fake gh: unexpected " + " ".join(args))
    """#

    struct Result {
        let status: Int32
        let output: String
        let calls: [[String]]
        let report: [String: Any]
        var reruns: [[String]] { calls.filter { $0.starts(with: ["run", "rerun"]) } }
    }

    /// Runs the script against `state`; `options` come after the run id, --repo, --head and pauses of zero.
    static func run(_ state: [String: Any], _ options: [String] = [], lockDirectory: URL? = nil,
                    withRepo: Bool = true) throws -> Result {
        try withTemporaryDirectory { directory in
            let gh = directory.appendingPathComponent("gh")
            try writeExecutable(fakeGH, to: gh)
            let statePath = directory.appendingPathComponent("state.json")
            try JSONSerialization.data(withJSONObject: ["head": sha].merging(state) { $1 }).write(to: statePath)
            let log = directory.appendingPathComponent("calls.log")
            let json = directory.appendingPathComponent("report.json")
            let result = try #require(runProcess("/usr/bin/python3", [
                script, "77"] + (withRepo ? ["--repo", "owner/repo"] : []) + ["--head", sha, "--interval", "0", "--delays", "0",
                "--start-timeout", "0", "--json", json.path,
            ] + options, environment: [
                "WATCH_REGRESSIONS_GH": gh.path, "FAKE_GH_STATE": statePath.path, "FAKE_GH_LOG": log.path,
                "WATCH_REGRESSIONS_LOCK_DIR": (lockDirectory ?? directory).path,
            ]))
            let calls = ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n").compactMap {
                try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String]
            }
            let report = (try? Data(contentsOf: json)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
            // Its only write is a rerun of the failed jobs: every other call is a GET of the API, or `gh repo view`
            for call in calls where !call.starts(with: ["run", "rerun"]) && !call.starts(with: ["repo", "view"]) {
                // A log is read with --allow-escape-sequences (gh 2.102 and later), or without it when gh does not know it
                let get = call.filter { $0 != "--allow-escape-sequences" || call.last?.hasSuffix("/logs") != true }
                #expect(get.count == 4 && get[0] == "api" && get[1] == "-H", "a call that may write: \(call)")
            }
            for rerun in calls where rerun.starts(with: ["run", "rerun"]) {
                #expect(rerun == ["run", "rerun", "77", "--failed", "--repo", "owner/repo"], "\(rerun)")
            }
            return Result(status: result.status, output: result.output, calls: calls, report: report)
        }
    }

    static let retry = ["--retry-unassigned"]
    static var passed: [String: Any] { [:] }
    static var missingBuild: [String: Any] { ["build": "not-acquired"] }
    static var missingBatch: [String: Any] { ["batches": ["success", "not-acquired"]] }

    static func outcome(_ result: Result) -> String? { result.report["outcome"] as? String }

    @Test func retriesAMissingBuildAndPassesWithTheNewAttempt() throws {
        let result = try Self.run(["attempts": [Self.missingBuild, Self.passed]], Self.retry)
        #expect(result.status == 0, "\(result.output)")
        #expect(result.reruns.count == 1)
        #expect(Self.outcome(result) == "passed")
        #expect(result.output.contains("build: no runner and no step"), "\(result.output)")
        #expect(result.output.contains("the batches were skipped because the build did not run"), "\(result.output)")
        // A build that did not run needs no artifact of an earlier build
        let decisions = try #require(result.report["decisions"] as? [[String: Any]])
        #expect(decisions.map { $0["state"] as? String } == ["missing", "missing", "passed"])
    }

    @Test func retriesAMissingBatchAfterABuildThatPassed() throws {
        let result = try Self.run(["attempts": [Self.missingBatch, Self.passed]], Self.retry)
        #expect(result.status == 0, "\(result.output)")
        #expect(result.reruns.count == 1)
        #expect(result.output.contains("failed only for the 2 fixture(s) of those jobs"), "\(result.output)")
        // The batch run again needs the build's artifact, and the job regressions the results of batch 1
        #expect(result.calls.contains { $0.last == "repos/owner/repo/actions/runs/77/artifacts?per_page=100" })
    }

    @Test func retriesTwiceUntilItPasses() throws {
        let result = try Self.run(["attempts": [Self.missingBuild, Self.missingBatch, Self.passed]], Self.retry)
        #expect(result.status == 0, "\(result.output)")
        #expect(result.reruns.count == 2)
        let attempts = try #require(result.report["attempts"] as? [[String: Any]])
        #expect(attempts.map { $0["attempt"] as? Int } == [1, 2, 3])
        #expect(attempts[0]["gap_seconds"] is NSNull)
        // Attempt 1 ended when its job regressions did (2,070 s), attempt 2 started at 7,200 s
        #expect((attempts[1]["gap_seconds"] as? NSNumber)?.intValue == 7200 - 2070)
        let queue = try #require(attempts[0]["queue"] as? [[String: Any]])
        #expect(queue.first?["no_runner"] as? Bool == true)
        #expect((queue.first?["seconds"] as? NSNumber)?.intValue == 900)
    }

    @Test func withoutTheOptionItOnlyShowsTheDecision() throws {
        let result = try Self.run(["attempts": [Self.missingBuild]])
        #expect(result.status == 3, "\(result.output)")
        #expect(result.reruns.isEmpty)
        #expect(result.output.contains("--retry-unassigned does it"), "\(result.output)")
        #expect(Self.outcome(result) == "missing runner")
    }

    @Test func waitsForTheAttemptToEnd() throws {
        let result = try Self.run(["attempts": [Self.passed], "running": ["1": 2]])
        #expect(result.status == 0, "\(result.output)")
        #expect(result.calls.filter { $0.last == "repos/owner/repo/actions/runs/77" }.count >= 3)
        let running = try Self.run(["attempts": [Self.passed], "running": ["1": 1]], ["--no-wait"])
        #expect(running.status == 4, "\(running.output)")
    }

    @Test func aFailureBesideAMissingJobStopsWithItsLink() throws {
        let result = try Self.run(["attempts": [["batches": ["failure", "not-acquired"]]]], Self.retry)
        #expect(result.status == 1, "\(result.output)")
        #expect(result.reruns.isEmpty)
        #expect(result.output.contains("regressions (1: A and 1 more) ended failure after it started"), "\(result.output)")
        #expect(result.output.contains("/actions/runs/77/job/111"), "\(result.output)")
        let cancelled = try Self.run(["attempts": [["batches": ["started-cancelled", "not-acquired"]]]], Self.retry)
        #expect(cancelled.status == 1 && cancelled.reruns.isEmpty, "\(cancelled.output)")
        let build = try Self.run(["attempts": [["build": "failure"]]], Self.retry)
        #expect(build.status == 1 && build.reruns.isEmpty, "\(build.output)")
    }

    @Test func aJobWithoutRunnerNeedsGitHubsAnnotation() throws {
        let none = try Self.run(["attempts": [["build": "no-annotation"]]], Self.retry)
        #expect(none.status == 1 && none.reruns.isEmpty, "\(none.output)")
        #expect(none.output.contains("no annotation says that no runner acquired it"), "\(none.output)")
        let unreadable = try Self.run(["attempts": [["batches": ["success", "annotation-error"]]]], Self.retry)
        #expect(unreadable.status == 1 && unreadable.reruns.isEmpty, "\(unreadable.output)")
        #expect(unreadable.output.contains("its annotations cannot be read"), "\(unreadable.output)")
    }

    @Test func theJobRegressionsMustHaveFailedOnlyForTheMissingFixtures() throws {
        let extra = try Self.run(["attempts": [Self.missingBatch.merging(["summing_extra": ["E: a result for a fixture outside the plan"]]) { $1 }]], Self.retry)
        #expect(extra.status == 1 && extra.reruns.isEmpty, "\(extra.output)")
        #expect(extra.output.contains("also failed for: E: a result for a fixture outside the plan"), "\(extra.output)")
        let unreadable = try Self.run(["attempts": [Self.missingBuild.merging(["summing_log": "error"]) { $1 }]], Self.retry)
        #expect(unreadable.status == 1 && unreadable.reruns.isEmpty, "\(unreadable.output)")
        let plan = try Self.run(["attempts": [Self.missingBuild.merging(["plan_log": "error"]) { $1 }]], Self.retry)
        #expect(plan.status == 1 && plan.reruns.isEmpty, "\(plan.output)")
        // The stop says what gh answered (an expired log is not the only reason, #678)
        #expect(unreadable.output.contains("cannot be read (gh api repos/owner/repo/actions/jobs/103/logs: HTTP 410: Gone)"),
                "\(unreadable.output)")
        #expect(plan.output.contains("cannot be read (gh api repos/owner/repo/actions/jobs/101/logs: HTTP 410: Gone)"),
                "\(plan.output)")
    }

    /// gh 2.102 and later refuse to print a job's log, which holds terminal escape sequences, without
    /// --allow-escape-sequences; an older gh does not know the flag. Both read the same lines and decide alike (#678).
    @Test func readsLogsWithEscapeSequencesWithANewAndAnOldGh() throws {
        let attempts: [String: Any] = ["attempts": [Self.missingBatch, Self.passed]]
        let new = try Self.run(attempts, Self.retry)
        #expect(new.status == 0 && Self.outcome(new) == "passed", "\(new.output)")
        let newLogs = new.calls.filter { $0.last?.hasSuffix("/logs") == true }
        #expect(!newLogs.isEmpty && newLogs.allSatisfy { $0.contains("--allow-escape-sequences") }, "\(newLogs)")
        let old = try Self.run(attempts.merging(["gh": "old"]) { $1 }, Self.retry)
        #expect(old.status == 0 && Self.outcome(old) == "passed", "\(old.output)")
        #expect(old.reruns.count == new.reruns.count)
        // The same report but for the times of the reruns (the clock)
        let same = { (report: [String: Any]) in report.filter { $0.key != "retries" } }
        #expect(NSDictionary(dictionary: same(old.report)).isEqual(to: same(new.report)), "\(old.report) \(new.report)")
        // The flag is tried once: the later logs are read without it
        let oldLogs = old.calls.filter { $0.last?.hasSuffix("/logs") == true }
        #expect(oldLogs.count == newLogs.count + 1, "\(oldLogs)")
        #expect(oldLogs.filter { $0.contains("--allow-escape-sequences") }.count == 1, "\(oldLogs)")
    }

    @Test func stopsOnACancelledRunAndAnExpiredArtifact() throws {
        let cancelled = try Self.run(["attempts": [Self.missingBuild.merging(["conclusion": "cancelled"]) { $1 }]], Self.retry)
        #expect(cancelled.status == 1 && cancelled.reruns.isEmpty, "\(cancelled.output)")
        #expect(cancelled.output.contains("the run ended cancelled"), "\(cancelled.output)")
        let build = try Self.run(["attempts": [Self.missingBatch], "expired": ["xcmutate"]], Self.retry)
        #expect(build.status == 1 && build.reruns.isEmpty, "\(build.output)")
        #expect(build.output.contains("the artifact xcmutate"), "\(build.output)")
        let results = try Self.run(["attempts": [Self.missingBatch], "expired": ["regression-results-1"]], Self.retry)
        #expect(results.status == 1 && results.reruns.isEmpty, "\(results.output)")
        // Run again, a missing build builds anew: an expired build of an earlier attempt does not matter
        let rebuilt = try Self.run(["attempts": [Self.missingBuild, Self.passed], "expired": ["xcmutate"]], Self.retry)
        #expect(rebuilt.status == 0 && rebuilt.reruns.count == 1, "\(rebuilt.output)")
    }

    @Test func stopsWhenTheHeadMoved() throws {
        let branch = try Self.run(["attempts": [Self.missingBuild], "branch_heads": [Self.other]], Self.retry)
        #expect(branch.status == 1 && branch.reruns.isEmpty, "\(branch.output)")
        #expect(branch.output.contains("fix on GitHub points at \(Self.other)"), "\(branch.output)")
        // Moved during the delay: the recheck right before the retry sees it
        let meanwhile = try Self.run(["attempts": [Self.missingBuild], "branch_heads": [Self.sha, Self.other]], Self.retry)
        #expect(meanwhile.status == 1 && meanwhile.reruns.isEmpty, "\(meanwhile.output)")
        let run = try Self.run(["attempts": [Self.missingBuild], "run_sha": Self.other], Self.retry)
        #expect(run.status == 1 && run.reruns.isEmpty, "\(run.output)")
        let plan = try Self.run(["attempts": [Self.missingBuild.merging(["plan_sha": Self.other]) { $1 }]], Self.retry)
        #expect(plan.status == 1 && plan.reruns.isEmpty, "\(plan.output)")
    }

    @Test func stopsOnAnotherKindOfRun() throws {
        for state: [String: Any] in [
            ["title": "Regressions of fix (only A)"], ["event": "push"], ["path": ".github/workflows/ci.yml"],
            ["attempts": [Self.missingBuild.merging(["only": true]) { $1 }]],
            ["attempts": [Self.missingBuild.merging(["plan": "failure"]) { $1 }]],
        ] {
            let result = try Self.run(["attempts": [Self.missingBuild]].merging(state) { $1 }, Self.retry)
            #expect(result.status == 1 && result.reruns.isEmpty, "\(state): \(result.output)")
        }
    }

    /// A retry started by hand while the script waited: it runs nothing and follows the new attempt.
    @Test func followsARetryStartedByHand() throws {
        let result = try Self.run(["attempts": [Self.missingBuild, Self.passed], "manual_retry_after_reads": 1,
                                   "running": ["2": 1]], Self.retry)
        #expect(result.status == 0, "\(result.output)")
        #expect(result.reruns.isEmpty)
        #expect(result.output.contains("started meanwhile"), "\(result.output)")
    }

    /// The limit counts every attempt after the first, also those before the script started.
    @Test func theLimitHoldsAcrossRestarts() throws {
        let exhausted = try Self.run(["attempts": [Self.missingBuild], "initial": 3], Self.retry)
        #expect(exhausted.status == 1 && exhausted.reruns.isEmpty, "\(exhausted.output)")
        #expect(exhausted.output.contains("has had 2 retries"), "\(exhausted.output)")
        let oneLeft = try Self.run(["attempts": [Self.missingBuild, Self.missingBuild, Self.passed], "initial": 2], Self.retry)
        #expect(oneLeft.status == 0 && oneLeft.reruns.count == 1, "\(oneLeft.output)")
        let limit = try Self.run(["attempts": [Self.missingBuild]], Self.retry + ["--retries", "1"])
        #expect(limit.status == 1 && limit.reruns.count == 1, "\(limit.output)")
        #expect(Self.outcome(limit) == "stopped")
    }

    /// Without --repo, the repository of the script's clone (gh outside a clone cannot tell it); a log line that is
    /// not UTF-8 does not matter.
    @Test func readsTheRepositoryOfItsClone() throws {
        let result = try Self.run(["attempts": [Self.missingBuild.merging(["summing_log": "binary"]) { $1 }, Self.passed]],
                                  Self.retry, withRepo: false)
        #expect(result.status == 0 && result.reruns.count == 1, "\(result.output)")
    }

    /// A branch that changes what decides the job regressions ran its own version of it: not evidence, also when the
    /// run passed.
    @Test func stopsWhenTheBranchChangesItsOwnCheck() throws {
        for file in [".github/workflows/regressions.yml", "scripts/regression-batches.py"] {
            for attempts in [[Self.passed], [Self.missingBuild]] {
                let result = try Self.run(["attempts": attempts, "changed": ["Sources/A.swift", file]], Self.retry)
                #expect(result.status == 1 && result.reruns.isEmpty, "\(file): \(result.output)")
                #expect(result.output.contains("--head changes \(file) since main"), "\(result.output)")
            }
        }
    }

    @Test func refusesOptionsThatDoNotGoTogether() throws {
        for options in [["--no-wait"], ["--attempt", "1"]] {
            let result = try Self.run(["attempts": [Self.missingBuild]], Self.retry + options)
            #expect(result.status == 2 && result.calls.isEmpty, "\(options): \(result.output)")
        }
    }

    /// The times are read after the decision: when they cannot be, the decision and its exit status stand.
    @Test func timesThatCannotBeReadDoNotChangeTheOutcome() throws {
        let result = try Self.run(["attempts": [Self.missingBuild, Self.passed], "times_error": true], Self.retry)
        #expect(result.status == 0 && Self.outcome(result) == "passed", "\(result.output)")
        #expect(result.output.contains("the times of the attempts cannot be read"), "\(result.output)")
    }

    @Test func aRefusedRerunStops() throws {
        let result = try Self.run(["attempts": [Self.missingBuild], "rerun_status": 1], Self.retry)
        #expect(result.status == 1 && result.reruns.count == 1, "\(result.output)")
    }

    /// A second watcher of the same run on this Mac stops before it reads anything.
    @Test func oneWatcherPerRun() throws {
        try withTemporaryDirectory { locks in
            let lock = locks.appendingPathComponent("xcmutate-watch-regressions-owner-repo-77.lock").path
            let held = locks.appendingPathComponent("held").path
            let holder = Process()
            holder.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            holder.arguments = ["-c", "import fcntl, sys, time; f = open(sys.argv[1], 'a'); fcntl.flock(f, fcntl.LOCK_EX); "
                                + "open(sys.argv[2], 'w').close(); time.sleep(60)", lock, held]
            try holder.run()
            defer { holder.terminate(); holder.waitUntilExit() }
            for _ in 0..<100 where !FileManager.default.fileExists(atPath: held) { Thread.sleep(forTimeInterval: 0.1) }
            let result = try Self.run(["attempts": [Self.missingBuild, Self.passed]], Self.retry, lockDirectory: locks)
            #expect(result.status == 1 && result.reruns.isEmpty, "\(result.output)")
            #expect(result.output.contains("another watcher of this run"), "\(result.output)")
        }
    }

    /// The recorded run of #275: its build got no runner, and its failed jobs ran again an hour later. The branch
    /// changed regressions.yml and regression-batches.py, so neither attempt is evidence; what the jobs showed and the
    /// times are still reported.
    @Test func decidesOnTheRecordedRunOf275() throws {
        let result = try #require(runProcess("/usr/bin/python3", [
            Self.script, "51667835469", "--head", "984173ac6bad6e951b54cad9f8ab59c45ed7b093", "--attempt", "1",
            "--replay", Self.recording, "--json", "-",
        ], environment: ["WATCH_REGRESSIONS_GH": "/nonexistent/gh"]))
        #expect(result.status == 1, "\(result.output)")
        #expect(result.output.contains("attempt 1 of https://github.com/RyoHirota68/xcmutate/actions/runs/51667835469: failed only because a macOS job got no runner"))
        #expect(result.output.contains("build: no runner and no step; GitHub: \"The job was not acquired by Runner"))
        #expect(result.output.contains("stopped: --head changes .github/workflows/regressions.yml, scripts/regression-batches.py since main"), "\(result.output)")
        #expect(result.output.contains("failed only for the 15 fixture(s)"), "\(result.output)")
        #expect(result.output.contains("1 h 3 min 13 s after attempt 1 ended"), "\(result.output)")
        let json = try #require(result.output.range(of: "\n{\n")).lowerBound
        let report = try #require(try JSONSerialization.jsonObject(with: Data(result.output[json...].utf8)) as? [String: Any])
        let attempts = try #require(report["attempts"] as? [[String: Any]])
        #expect((attempts[1]["gap_seconds"] as? NSNumber)?.intValue == 3793)
        let queue = (attempts[1]["queue"] as? [[String: Any]] ?? []).map { ($0["seconds"] as? NSNumber)?.intValue }
        #expect(queue == [4, 606, 607])
        #expect(((attempts[0]["queue"] as? [[String: Any]])?.first?["seconds"] as? NSNumber)?.intValue == 901)
        // The latest attempt passed, by the branch's own check
        let latest = try #require(runProcess("/usr/bin/python3", [
            Self.script, "51667835469", "--head", "984173ac6bad6e951b54cad9f8ab59c45ed7b093", "--replay", Self.recording,
        ], environment: ["WATCH_REGRESSIONS_GH": "/nonexistent/gh"]))
        #expect(latest.status == 1, "\(latest.output)")
        #expect(latest.output.contains("attempt 2 of https://github.com/RyoHirota68/xcmutate/actions/runs/51667835469: passed"), "\(latest.output)")
        let refused = try #require(runProcess("/usr/bin/python3", [
            Self.script, "51667835469", "--head", "984173ac6bad6e951b54cad9f8ab59c45ed7b093", "--replay", Self.recording,
            "--retry-unassigned",
        ], environment: ["WATCH_REGRESSIONS_GH": "/nonexistent/gh"]))
        #expect(refused.status == 2, "\(refused.output)")
    }
}
