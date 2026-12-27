import Foundation
import Testing

/// scripts/verify-pr.py plans the checks of a pull request from GitHub's answers, offline: a fake `gh` answers from a
/// JSON file in the shape of --replay and logs each call.
@Suite struct VerifyPRTests {
    static let script = repositoryRoot.appendingPathComponent("scripts/verify-pr.py").path
    static let fixtures = repositoryRoot.appendingPathComponent("scripts/fixtures/verify-pr")
    static let head = "0123456789abcdef0123456789abcdef01234567"
    static let older = "1111111111111111111111111111111111111111"
    static let other = "2222222222222222222222222222222222222222"
    static let baseSHA = "3333333333333333333333333333333333333333"
    static let pulls = "repos/owner/repo/pulls/5"

    static let fakeGH = #"""
    #!/usr/bin/python3
    import json, os, sys
    args = sys.argv[1:]
    with open(os.environ["FAKE_GH_LOG"], "a") as log:
        log.write(json.dumps(args) + "\n")
    state = json.load(open(os.environ["FAKE_GH_STATE"]))
    if args[0] != "api":
        print("fake gh: unexpected " + " ".join(args), file=sys.stderr); sys.exit(1)
    path = args[-1]
    diff = any(a == "Accept: application/vnd.github.diff" for a in args)
    key = ("diff:" if diff else "") + path
    if key == "repos/owner/repo/pulls/5" and ("heads" in state or "bodies" in state or "updates" in state):
        # One head (description, or fields to update) per read, the last one repeated
        calls = [json.loads(line) for line in open(os.environ["FAKE_GH_LOG"])]
        reads = sum(1 for call in calls if call[-1] == path and "Accept: application/vnd.github+json" in call)
        answer = json.loads(json.dumps(state["responses"][key]))
        for field, values in (("heads", state.get("heads")), ("bodies", state.get("bodies"))):
            if values and field == "heads":
                answer["head"]["sha"] = values[min(reads, len(values)) - 1]
            elif values:
                answer["body"] = values[min(reads, len(values)) - 1]
        if state.get("updates"):
            answer.update(state["updates"][min(reads, len(state["updates"])) - 1])
        print(json.dumps(answer)); sys.exit(0)
    if key not in state["responses"]:
        print("HTTP 404: Not Found", file=sys.stderr); sys.exit(1)
    answer = state["responses"][key]
    if isinstance(answer, dict) and "error" in answer and set(answer) <= {"error", "message"}:
        print(f"gh: {answer.get('message', '')} (HTTP {answer['error']})", file=sys.stderr); sys.exit(1)
    print(answer if diff else json.dumps(answer))
    """#

    static func checkRun(_ id: Int, _ name: String, _ status: String, _ conclusion: String? = nil, runID: Int = 900,
                         annotations: Int = 0) -> [String: Any] {
        ["id": id, "name": name, "status": status, "conclusion": conclusion ?? NSNull(),
         "check_suite": ["id": runID],
         "details_url": "https://github.com/owner/repo/actions/runs/\(runID)/job/\(id)",
         "html_url": "https://github.com/owner/repo/actions/runs/\(runID)/job/\(id)",
         "output": ["title": NSNull(), "summary": NSNull(), "annotations_count": annotations]]
    }

    static func workflowRun(_ id: Int, _ title: String, sha: String = head, status: String = "completed",
                            conclusion: String? = "success") -> [String: Any] {
        ["id": id, "display_title": title, "head_sha": sha, "status": status, "conclusion": conclusion ?? NSNull(),
         "html_url": "https://github.com/owner/repo/actions/runs/\(id)", "head_branch": "main"]
    }

    static var linuxPassed: [[String: Any]] {
        [checkRun(1, "linux (swift 6.3)", "completed", "success"), checkRun(2, "linux (swift 6.4)", "completed", "success")]
    }

    /// The answers for a pull request whose head is `head`, with the diff of `diff` in scripts/fixtures/verify-pr.
    /// `sourcesOnly`: only the files of Sources/ of the diff (no change to tests, which can decide whether it passes).
    static func responses(diff: String, checkRuns: [[String: Any]], regressions: [[String: Any]] = [],
                          checks: [[String: Any]] = [], behind: Int = 0, pr: [String: Any] = [:],
                          extra: [String: Any] = [:], sourcesOnly: Bool = false,
                          head: String = Self.head) throws -> [String: Any] {
        var diffText = try String(contentsOf: fixtures.appendingPathComponent(diff), encoding: .utf8)
        if sourcesOnly {
            diffText = diffText.components(separatedBy: "diff --git ").filter { $0.hasPrefix("a/Sources/") }
                .map { "diff --git " + $0 }.joined()
        }
        let pull: [String: Any] = ["state": "open", "merged": false, "draft": false, "mergeable": true,
                                   "mergeable_state": "clean", "html_url": "https://github.com/owner/repo/pull/5",
                                   "head": ["sha": head, "ref": "fix", "repo": ["full_name": "owner/repo"]],
                                   "base": ["ref": "main", "sha": baseSHA]]
        return [
            pulls: pull.merging(pr) { $1 },
            "diff:" + pulls: diffText,
            "repos/owner/repo/compare/main...\(head)?per_page=1":
                ["base_commit": ["sha": baseSHA], "merge_base_commit": ["sha": behind > 0 ? older : baseSHA],
                 "behind_by": behind, "status": "ahead"],
            "repos/owner/repo/branches/main/protection/required_status_checks":
                ["contexts": ["linux (swift 6.3)", "linux (swift 6.4)"]],
            "repos/owner/repo/rules/branches/main?per_page=100&page=1": [] as [Any],
            "repos/owner/repo/commits/\(head)/check-runs?per_page=100&page=1":
                ["total_count": checkRuns.count, "check_runs": checkRuns],
            "repos/owner/repo/actions/workflows/regressions.yml/runs?branch=fix&per_page=50":
                ["workflow_runs": regressions],
            "repos/owner/repo/actions/workflows/checks.yml/runs?per_page=100&page=1": ["workflow_runs": checks],
        ].merging(extra) { $1 }
    }

    struct Result {
        let status: Int32
        let output: String
        let calls: [[String]]
        var plan: [String: Any] { (try? JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any]) ?? [:] }
        var items: [String: [String: Any]] {
            Dictionary(((plan["items"] as? [[String: Any]]) ?? []).map { ($0["id"] as? String ?? "", $0) }) { a, _ in a }
        }
        func status(of id: String) -> String? { items[id]?["status"] as? String }
    }

    /// Runs the planner against `responses` (and `heads`, one head of the pull request per read), with local results.
    /// `mode` replaces `--plan` (`--run --checkout <dir>`), `environment` adds to the script's environment.
    static func plan(_ responses: [String: Any], heads: [String]? = nil, bodies: [String]? = nil,
                     updates: [[String: Any]]? = nil, local: [[String: Any]]? = nil,
                     json: Bool = true, replay: Bool = false, rules: String? = nil,
                     options: [String] = [], head: String = Self.head, mode: [String] = ["--plan"],
                     environment: [String: String] = [:]) throws -> Result {
        try withTemporaryDirectory { directory in
            let gh = directory.appendingPathComponent("gh")
            try writeExecutable(fakeGH, to: gh)
            var state: [String: Any] = ["repo": "owner/repo", "responses": responses]
            if let heads { state["heads"] = heads }
            if let bodies { state["bodies"] = bodies }
            if let updates { state["updates"] = updates }
            let statePath = directory.appendingPathComponent("state.json")
            try JSONSerialization.data(withJSONObject: state).write(to: statePath)
            let log = directory.appendingPathComponent("calls.log")
            var arguments = [script, "5", "--head", head] + mode + (json ? ["--json"] : []) + options
            arguments += replay ? ["--replay", statePath.path] : ["--repo", "owner/repo"]
            if let local {
                let file = directory.appendingPathComponent("local.json")
                try JSONSerialization.data(withJSONObject: ["results": local]).write(to: file)
                arguments += ["--local", file.path]
            }
            let result = try #require(runProcess("/usr/bin/python3", arguments, environment: [
                "VERIFY_PR_GH": gh.path, "FAKE_GH_STATE": statePath.path, "FAKE_GH_LOG": log.path,
                // The scripts of the base branch: those of this checkout, unless a test gives others
                "VERIFY_PR_RULES_DIR": rules ?? repositoryRoot.appendingPathComponent("scripts").path,
            ].merging(environment) { $1 }))
            let calls = ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n").compactMap {
                try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String]
            }
            return Result(status: result.status, output: result.output, calls: calls)
        }
    }

    static func names(_ plan: [String: Any], _ group: String) -> [String] {
        (((plan["selection"] as? [String: Any])?["groups"] as? [String: [[String: Any]]])?[group] ?? [])
            .compactMap { $0["name"] as? String }
    }

    /// The diffs of earlier pull requests, planned again: #294 changed unit tests only, #292 a file of what a run
    /// does, #291 the SwiftPM runner and its script; a document; and the script of a check that otherwise runs only
    /// before a release. The selection is that of checks-for-change.py --json for the same diff.
    @Test(arguments: [
        ("pr-294.diff", [String](), [String]()),
        ("pr-292.diff", ["fixture", "self-mutation"], ["regressions"]),
        ("pr-291.diff", ["fixture", "fixture-units", "fixture-units-shared", "fixture-unit-order", "self-mutation", "compare-reports", "swiftpm-runner"],
         ["regressions"]),
        ("docs-only.diff", [], []),
        ("release-script.diff", ["public-corpus"], []),
    ])
    func replaysTheChecksOfEarlierPullRequests(diff: String, run: [String], merge: [String]) throws {
        let result = try Self.plan(Self.responses(diff: diff, checkRuns: Self.linuxPassed))
        #expect(result.status == 0, "\(result.output)")
        #expect(Self.names(result.plan, "run") == run, "\(diff)")
        #expect(Self.names(result.plan, "merge") == merge, "\(diff)")
        for name in run { #expect(result.status(of: "run:\(name)") == "missing", "\(name)") }
        #expect((result.status(of: "merge:regressions") != nil) == !merge.isEmpty)
        let direct = try #require(runProcess("/usr/bin/python3", [
            repositoryRoot.appendingPathComponent("scripts/checks-for-change.py").path, "--json",
            "--diff-file", Self.fixtures.appendingPathComponent(diff).path]))
        let selection = try JSONSerialization.jsonObject(with: Data(direct.output.utf8))
        let planned = try #require(result.plan["selection"])
        #expect(try JSONSerialization.data(withJSONObject: selection, options: .sortedKeys)
                == JSONSerialization.data(withJSONObject: planned, options: .sortedKeys), "\(diff)")
        if diff == "pr-291.diff" {
            #expect(Self.names(result.plan, "release") == ["fixture-one-process", "muter", "muter-shared"])
            #expect(result.plan["release"] as? [String] == ["fixture-one-process", "muter", "muter-shared"])
        }
        if diff == "docs-only.diff" {
            #expect(Self.names(result.plan, "ci") == ["links"])
        }
    }

    /// A run of checks.yml counts for self-mutation only since where the branch left its base: without a base in its
    /// title (origin/main) for a pull request into main, or with that commit; the plan's commands give that base.
    @Test func selfMutationOfChecksYmlSinceTheMergeBase() throws {
        func plan(_ title: String) throws -> Result {
            try Self.plan(Self.responses(diff: "pr-292.diff", checkRuns: Self.linuxPassed,
                                         checks: [Self.workflowRun(71, "Checks of \(Self.head): \(title)", sha: Self.baseSHA)]))
        }
        #expect(try plan("self-mutation").status(of: "run:self-mutation") == "passed")
        #expect(try plan("self-mutation (since \(Self.baseSHA.prefix(12)))").status(of: "run:self-mutation") == "passed")
        let other = try plan("fixture self-mutation (since \(Self.older.prefix(12)))")
        #expect(other.status(of: "run:self-mutation") == "stale", "\(other.output)")
        #expect(other.status(of: "run:fixture") == "passed", "\(other.output)")
        #expect(try plan("self-mutation (since v0.22.0)").status(of: "run:self-mutation") == "stale")
        // Without the merge base from GitHub, neither a run nor a local result can be told to be the pull request's
        let unknown = try Self.plan(Self.responses(
            diff: "pr-292.diff", checkRuns: Self.linuxPassed,
            checks: [Self.workflowRun(71, "Checks of \(Self.head): self-mutation", sha: Self.baseSHA)],
            extra: ["repos/owner/repo/compare/main...\(Self.head)?per_page=1": ["base_commit": ["sha": Self.baseSHA],
                                                                                 "behind_by": 0, "status": "ahead"]]),
            local: [["check": "self-mutation", "commit": Self.head, "result": "passed", "since": Self.baseSHA]])
        #expect(unknown.status(of: "run:self-mutation") == "stale", "\(unknown.output)")
        let missing = try Self.plan(Self.responses(diff: "pr-292.diff", checkRuns: Self.linuxPassed))
        let next = missing.items["run:self-mutation"]?["next"] as? String ?? ""
        #expect(next.contains("scripts/run-checks.py --base \(Self.baseSHA) ") && next.contains("-f base=\(Self.baseSHA)"),
                "\(next)")
    }

    /// A self-mutation that failed only on Survived mutants counts as passed when the description explains each of
    /// them (its stable key in inline code of its own, and a reason), and fails otherwise. A result counts only when
    /// it compared with the commit where the branch left its base.
    @Test func survivorsThatTheDescriptionExplains() throws {
        let keys = ["Sources/A.swift::f()::op::1", "Sources/A.swift::g()::op::2"]
        func status(body: String, survived: [String]?, result: String = "failed", since: String? = Self.baseSHA) throws -> String? {
            var entry: [String: Any] = ["check": "self-mutation", "commit": Self.head, "result": result,
                                        "line": "self-mutation: 3 mutants: 1 Killed, 2 Survived"]
            if let survived { entry["survived"] = survived }
            if let since { entry["since"] = since }
            let result = try Self.plan(Self.responses(diff: "pr-292.diff", checkRuns: Self.linuxPassed, pr: ["body": body]),
                                       local: [entry])
            return result.status(of: "run:self-mutation")
        }
        let explained = "- `\(keys[0])` and `\(keys[1])` Reason: follow-up #400, which needs a fixture with a second module."
        #expect(try status(body: explained, survived: keys) == "passed")
        #expect(try status(body: "Left for #400: `\(keys[0])`.", survived: keys) == "failed")
        #expect(try status(body: explained, survived: nil) == "failed")
        #expect(try status(body: explained, survived: []) == "failed")
        // A key without a reason, or inside a longer key, explains nothing
        #expect(try status(body: "`\(keys[0])`\n`\(keys[1])`", survived: keys) == "failed")
        #expect(try status(body: "`\(keys[0])2` and `\(keys[1])` Reason: follow-up #400, as it needs a second module.",
                           survived: keys) == "failed")
        // A reason without "Reason:", one too short, and "Reason:" before the key
        #expect(try status(body: "`\(keys[0])` and `\(keys[1])`: follow-up #400, as it needs a second module.",
                           survived: keys) == "failed")
        #expect(try status(body: "`\(keys[0])` and `\(keys[1])` Reason: later", survived: keys) == "failed")
        #expect(try status(body: "Reason: follow-up #400, as it needs a module: `\(keys[0])` and `\(keys[1])`",
                           survived: keys) == "failed")
        // A whole line of the report, with the reach of the mutant
        let line = { (key: String) in "`Sources/A.swift:3` survived, side-effect-removal: remove `x` (falls to default). "
            + "Reach (recorded in the run without mutants): 2 tests execute this code: `T1`, `T2`. Key: `\(key)`" }
        #expect(try status(body: keys.map(line).joined(separator: "\n"), survived: keys) == "failed")
        // Lines pasted from reports/self-mutation/report.md (a row of its table, a line with the verdict and "Key:")
        let pasted = keys.map { "| `Sources/A.swift:3:9` | Survived | condition-constant | `a` -> `false` | `\($0)` |" }
        #expect(try status(body: pasted.joined(separator: "\n"), survived: keys) == "failed")
        #expect(try status(body: keys.map { "Survived, operand-removal: not reached. Key: `\($0)`" }.joined(separator: "\n"),
                           survived: keys) == "failed")
        // Compared with another commit, or with no recorded one: other lines than those of the pull request
        #expect(try status(body: explained, survived: keys, since: Self.older) == "stale")
        #expect(try status(body: "", survived: nil, result: "passed", since: nil) == "stale")
        #expect(try status(body: "", survived: nil, result: "passed") == "passed")
    }

    /// Passed Linux jobs do not make a plan complete while the regressions it needs have no run.
    @Test func greenLinuxWithoutRegressionsStaysIncomplete() throws {
        let result = try Self.plan(Self.responses(diff: "pr-292.diff", checkRuns: Self.linuxPassed
                                                  + [Self.checkRun(3, "unit-tests", "completed", "success")]),
                                   local: [["check": "fixture", "commit": Self.head, "result": "passed", "line": "48 of 48"]])
        #expect(result.status(of: "required:linux (swift 6.3)") == "passed")
        #expect(result.status(of: "macos-unit-tests") == "passed")
        #expect(result.status(of: "run:fixture") == "passed")
        #expect(result.status(of: "merge:regressions") == "missing")
        #expect(result.plan["status"] as? String == "incomplete", "\(result.output)")
        #expect(result.plan["plan_is_a_pass"] as? Bool == false)
    }

    /// A failed macOS job and one that no runner took are told apart: the first needs attention, the second a run of
    /// `swift test` on a Mac.
    @Test func aFailedMacOSJobIsNotOneThatNeverRan() throws {
        let failed = try Self.plan(Self.responses(diff: "pr-294.diff", checkRuns: Self.linuxPassed
                                                  + [Self.checkRun(3, "unit-tests", "completed", "failure")]))
        #expect(failed.status(of: "macos-unit-tests") == "failed", "\(failed.output)")
        #expect(failed.plan["status"] as? String == "attention")

        let annotations = [["message": "The job was not acquired by Runner of type hosted even after multiple attempts"]]
        let neverRan = try Self.plan(Self.responses(
            diff: "pr-294.diff", checkRuns: Self.linuxPassed + [Self.checkRun(3, "unit-tests", "completed", "cancelled", annotations: 1)],
            extra: ["repos/owner/repo/check-runs/3/annotations": annotations]))
        #expect(neverRan.status(of: "macos-unit-tests") == "not-run", "\(neverRan.output)")
        #expect(neverRan.plan["status"] as? String == "incomplete")
        #expect((neverRan.items["macos-unit-tests"]?["next"] as? String)?.contains("swift build && swift test") == true)

        // A local swift test at the head stands for the job that never ran; at another commit it is stale
        let local = try Self.plan(Self.responses(
            diff: "pr-294.diff", checkRuns: Self.linuxPassed + [Self.checkRun(3, "unit-tests", "completed", "cancelled", annotations: 1)],
            extra: ["repos/owner/repo/check-runs/3/annotations": annotations]),
            local: [["check": "swift-test", "commit": Self.head, "result": "passed"]])
        #expect(local.status(of: "macos-unit-tests") == "passed", "\(local.output)")
        #expect(local.plan["status"] as? String == "complete", "\(local.output)")
        let stale = try Self.plan(Self.responses(diff: "pr-294.diff", checkRuns: Self.linuxPassed),
                                  local: [["check": "swift-test", "commit": Self.older, "result": "passed"]])
        #expect(stale.status(of: "macos-unit-tests") == "stale", "\(stale.output)")
        #expect(stale.plan["status"] as? String == "incomplete")
    }

    /// The local result of swift-test and GitHub's unit-tests are given apart, with a line to paste: a local pass
    /// stands for a job that no runner took, never for one that failed; a run of part of the tests, or not on macOS,
    /// is no evidence.
    @Test func aLocalSwiftTestIsGivenApartFromGitHub() throws {
        let annotations = [["message": "The job was not acquired by Runner of type hosted even after multiple attempts"]]
        let notAcquired = try Self.responses(
            diff: "pr-294.diff", checkRuns: Self.linuxPassed + [Self.checkRun(3, "unit-tests", "completed", "cancelled", annotations: 1)],
            extra: ["repos/owner/repo/check-runs/3/annotations": annotations])
        let full: [String: Any] = ["check": "swift-test", "commit": Self.head, "result": "passed", "clean": true,
                                   "platform": "macOS", "full": true, "tests": 1034,
                                   "line": "1034 tests: ✔ Test run with 1034 tests in 96 suites passed after 68.5 seconds."]
        let local = try Self.plan(notAcquired, local: [full])
        #expect(local.status(of: "macos-unit-tests") == "passed", "\(local.output)")
        let unitTests = try #require(local.plan["macosUnitTests"] as? [String: Any], "\(local.output)")
        #expect(unitTests["sha"] as? String == Self.head)
        #expect((unitTests["local"] as? [String: Any])?["outcome"] as? String == "passed")
        #expect((unitTests["local"] as? [String: Any])?["tests"] as? Int == 1034)
        #expect((unitTests["github"] as? [String: Any])?["status"] as? String == "not-run")
        #expect((unitTests["line"] as? String)?.hasPrefix(
            "`swift test` on macOS at \(Self.head): passed on a local Mac, 1034 tests; GitHub `unit-tests`: not-run") == true,
                "\(unitTests)")
        let markdown = try Self.plan(notAcquired, local: [full], json: false)
        #expect(markdown.output.contains("Verification line for the description"), "\(markdown.output)")
        #expect(markdown.output.contains("- `swift test` on macOS at \(Self.head): passed on a local Mac, 1034 tests"))

        for (label, changed, words) in [
            ("part of the tests", ["full": false] as [String: Any], "part of the tests"),
            ("Linux", ["platform": "Linux"], "a run on Linux, not on macOS"),
        ] {
            let partial = try Self.plan(notAcquired, local: [full.merging(changed) { $1 }])
            #expect(partial.status(of: "macos-unit-tests") == "not-run", "\(label): \(partial.output)")
            #expect((partial.items["macos-unit-tests"]?["evidence"] as? String)?.contains(words) == true,
                    "\(label): \(partial.output)")
            #expect(((partial.plan["macosUnitTests"] as? [String: Any])?["local"] as? [String: Any])?["outcome"]
                    as? String == "unusable", "\(label)")
        }

        // A failed job stays failed beside a local pass, and the line says both
        let failed = try Self.plan(Self.responses(diff: "pr-294.diff", checkRuns: Self.linuxPassed
                                                  + [Self.checkRun(3, "unit-tests", "completed", "failure")]),
                                   local: [full])
        #expect(failed.status(of: "macos-unit-tests") == "failed", "\(failed.output)")
        #expect(((failed.plan["macosUnitTests"] as? [String: Any])?["line"] as? String)?
                    .contains("passed on a local Mac, 1034 tests; GitHub `unit-tests`: failed") == true, "\(failed.output)")
        #expect(failed.plan["status"] as? String == "attention")
    }

    /// As merge-when-ready.py (#343): a job that is not required, cancelled before it started in a workflow run
    /// started by hand, tested nothing and is a warning, not an item; one that ran on a runner (cancelled at its
    /// timeout) or one of a run that a push started is an item that needs attention.
    @Test func aJobCancelledBeforeItStartedInARunStartedByHandIsNotAnItem() throws {
        let cancelled = Self.checkRun(31, "lint", "completed", "cancelled", runID: 901)
        func plan(event: String, ran: Bool) throws -> Result {
            try Self.plan(Self.responses(diff: "pr-294.diff", checkRuns: Self.linuxPassed + [cancelled], extra: [
                "repos/owner/repo/actions/runs/901": ["id": 901, "event": event],
                "repos/owner/repo/actions/jobs/31": ["id": 31, "runner_name": ran ? "runner 1" : NSNull(),
                                                     "steps": ran ? [["name": "Set up job"]] : [] as [Any]],
            ]))
        }
        let unstarted = try plan(event: "workflow_dispatch", ran: false)
        #expect(unstarted.items["check-run:lint:31"] == nil, "\(unstarted.output)")
        #expect(unstarted.plan["status"] as? String != "attention", "\(unstarted.output)")
        #expect(((unstarted.plan["warnings"] as? [String]) ?? []).contains {
            $0.contains("lint was cancelled before it started in run 901") && $0.contains("does not stop on it")
        }, "\(unstarted.output)")

        // A newer dispatch cancelled before it started does not hide an older job that ran and was cancelled
        let older = Self.checkRun(30, "lint", "completed", "cancelled", runID: 900)
        let both = try Self.plan(Self.responses(diff: "pr-294.diff", checkRuns: Self.linuxPassed + [older, cancelled], extra: [
            "repos/owner/repo/actions/runs/900": ["id": 900, "event": "workflow_dispatch"],
            "repos/owner/repo/actions/jobs/30": ["id": 30, "runner_name": "runner 1", "steps": [["name": "Set up job"]]],
            "repos/owner/repo/actions/runs/901": ["id": 901, "event": "workflow_dispatch"],
            "repos/owner/repo/actions/jobs/31": ["id": 31, "runner_name": NSNull(), "steps": [] as [Any]],
        ]))
        #expect(both.status(of: "check-run:lint:30") == "cancelled", "\(both.output)")
        #expect(both.items["check-run:lint:31"] == nil, "\(both.output)")
        #expect(both.plan["status"] as? String == "attention")

        // A workflow run that cannot be read leaves the job an item, as before
        let unknown = try Self.plan(Self.responses(diff: "pr-294.diff", checkRuns: Self.linuxPassed + [cancelled]))
        #expect(unknown.status(of: "check-run:lint:31") == "cancelled", "\(unknown.output)")

        for (event, ran) in [("workflow_dispatch", true), ("push", false)] {
            let stops = try plan(event: event, ran: ran)
            #expect(stops.status(of: "check-run:lint:31") == "cancelled", "\(event) \(ran): \(stops.output)")
            #expect(stops.plan["status"] as? String == "attention")
        }
    }

    /// Evidence for another commit, a cancelled run and a failed one are each their own status; none turns green.
    @Test func staleCancelledAndFailedEvidence() throws {
        // checks.yml runs from main: its title names the ref it checked, a commit or, without a known commit, the branch
        let checks = [Self.workflowRun(71, "Checks of fix: fixture", sha: Self.baseSHA),
                      Self.workflowRun(72, "Checks of \(Self.older): fixture", sha: Self.baseSHA),
                      Self.workflowRun(73, "Checks of \(Self.head): fixture-units", sha: Self.baseSHA)]
        let regressions = [Self.workflowRun(81, "Regressions of fix", sha: Self.older)]
        let stale = try Self.plan(Self.responses(diff: "pr-292.diff", checkRuns: Self.linuxPassed,
                                                 regressions: regressions, checks: checks),
                                  local: [["check": "fixture", "commit": Self.older, "result": "passed"]])
        #expect(stale.status(of: "run:fixture") == "stale", "\(stale.output)")
        #expect((stale.items["run:fixture"]?["evidence"] as? String)?.contains("which commit it checked is not known") == true)
        #expect((stale.items["run:fixture"]?["evidence"] as? String)?.contains("run 72") == false)
        #expect(stale.status(of: "merge:regressions") == "stale")
        #expect((stale.items["merge:regressions"]?["next"] as? String)?.contains("step 5") == true)
        #expect(stale.plan["status"] as? String == "incomplete")

        let cancelled = try Self.plan(Self.responses(diff: "pr-292.diff", checkRuns: Self.linuxPassed,
                                                     regressions: [Self.workflowRun(82, "Regressions of fix", conclusion: "cancelled")]))
        #expect(cancelled.status(of: "merge:regressions") == "cancelled", "\(cancelled.output)")
        #expect(cancelled.plan["status"] as? String == "attention")

        let failed = try Self.plan(Self.responses(diff: "pr-292.diff", checkRuns: Self.linuxPassed,
                                                  regressions: [Self.workflowRun(83, "Regressions of fix", conclusion: "failure")]),
                                   local: [["check": "regressions", "commit": Self.head, "result": "passed"]])
        #expect(failed.status(of: "merge:regressions") == "failed", "\(failed.output)")

        let running = try Self.plan(Self.responses(diff: "pr-292.diff", checkRuns: Self.linuxPassed,
                                                   regressions: [Self.workflowRun(84, "Regressions of fix", status: "in_progress", conclusion: nil)]))
        #expect(running.status(of: "merge:regressions") == "pending", "\(running.output)")

        let missing = try Self.plan(Self.responses(diff: "pr-292.diff", checkRuns: [Self.linuxPassed[0]]))
        #expect(missing.status(of: "required:linux (swift 6.4)") == "missing", "\(missing.output)")

        // A failed check run that is not required stops the merge too; the jobs of the regressions run that an item
        // reports are that item
        let other = try Self.plan(Self.responses(
            diff: "pr-292.diff",
            checkRuns: Self.linuxPassed + [Self.checkRun(4, "repository-checks", "completed", "failure"),
                                           Self.checkRun(5, "regression (StateLeak)", "completed", "failure", runID: 85)],
            regressions: [Self.workflowRun(85, "Regressions of fix", conclusion: "failure")]))
        #expect(other.status(of: "check-run:repository-checks:4") == "failed", "\(other.output)")
        #expect(other.items["check-run:regression (StateLeak):5"] == nil, "\(other.output)")
        #expect(other.status(of: "merge:regressions") == "failed", "\(other.output)")
    }

    /// Runs that merge-when-ready.py would stop on are not hidden: the failed job of a regressions run that no item
    /// reports (a change that does not need them), and a failed run of a check whose other check suite passed.
    @Test func aFailedRunIsNotHiddenByAnother() throws {
        let docs = try Self.plan(Self.responses(
            diff: "docs-only.diff",
            checkRuns: Self.linuxPassed + [Self.checkRun(3, "unit-tests", "completed", "success"),
                                           Self.checkRun(5, "regression (StateLeak)", "completed", "failure", runID: 85)],
            regressions: [Self.workflowRun(85, "Regressions of fix", conclusion: "failure")]))
        #expect(docs.status(of: "check-run:regression (StateLeak):5") == "failed", "\(docs.output)")
        #expect(docs.plan["status"] as? String == "attention")

        let suites = try Self.plan(Self.responses(
            diff: "pr-294.diff",
            checkRuns: Self.linuxPassed + [Self.checkRun(3, "unit-tests", "completed", "failure", runID: 900),
                                           Self.checkRun(6, "unit-tests", "completed", "success", runID: 901)]))
        #expect(suites.status(of: "macos-unit-tests") == "failed", "\(suites.output)")
        #expect(suites.plan["status"] as? String == "attention")
    }

    /// Of two runs of the regressions on the head, the newer decides: a failure that a new run passed is over.
    @Test func theNewestRunOnTheHeadDecides() throws {
        let result = try Self.plan(Self.responses(
            diff: "pr-292.diff", checkRuns: Self.linuxPassed + [Self.checkRun(3, "unit-tests", "completed", "success"),
                                                                Self.checkRun(10, "regression (StateLeak)", "completed", "failure", runID: 100),
                                                                Self.checkRun(11, "regression (StateLeak)", "completed", "success", runID: 101)],
            regressions: [Self.workflowRun(101, "Regressions of fix"), Self.workflowRun(100, "Regressions of fix", conclusion: "failure")],
            checks: [Self.workflowRun(71, "Checks of \(Self.head): fixture self-mutation", sha: Self.baseSHA, conclusion: "failure"),
                     Self.workflowRun(72, "Checks of \(Self.head): fixture self-mutation", sha: Self.baseSHA)],
            sourcesOnly: true))
        #expect(result.status(of: "merge:regressions") == "passed", "\(result.output)")
        #expect(result.status(of: "run:fixture") == "passed", "\(result.output)")
        #expect(result.plan["status"] as? String == "complete", "\(result.output)")
    }

    /// A run of checks.yml that the pull request itself started checked GitHub's merge commit, not the head: stale.
    /// The command the plan gives names the commit, so that its run counts.
    @Test func checksOfThePullRequestCheckedAnotherCommit() throws {
        var run = Self.workflowRun(74, "Checks of fix: test-scope fixture", conclusion: "success")
        run["event"] = "pull_request"
        let result = try Self.plan(Self.responses(diff: "pr-292.diff", checkRuns: Self.linuxPassed, checks: [run]))
        #expect(result.status(of: "run:fixture") == "stale", "\(result.output)")
        #expect((result.items["run:fixture"]?["evidence"] as? String)?.contains("merge commit") == true)
        let missing = try Self.plan(Self.responses(diff: "pr-292.diff", checkRuns: Self.linuxPassed))
        #expect((missing.items["run:fixture"]?["next"] as? String)?.contains("-f ref=\(Self.head)") == true, "\(missing.output)")
    }

    /// A fork's regressions run on regressions/pr-<number>, which a maintainer pushes the head to.
    @Test func aForkLooksForItsRegressionsOnTheBranchOfAMaintainer() throws {
        var responses = try Self.responses(diff: "pr-292.diff", checkRuns: Self.linuxPassed,
                                           pr: ["head": ["sha": Self.head, "ref": "main", "repo": ["full_name": "someone/repo"]]])
        responses["repos/owner/repo/actions/workflows/regressions.yml/runs?branch=regressions%2Fpr-5&per_page=50"] =
            ["workflow_runs": [Self.workflowRun(90, "Regressions of regressions/pr-5")]]
        let result = try Self.plan(responses)
        #expect(result.status(of: "merge:regressions") == "passed", "\(result.output)")
        #expect(!result.calls.contains { $0.last?.contains("regressions.yml/runs?branch=main") == true })
        responses["repos/owner/repo/actions/workflows/regressions.yml/runs?branch=regressions%2Fpr-5&per_page=50"] =
            ["workflow_runs": [] as [Any]]
        let missing = try Self.plan(responses)
        #expect((missing.items["merge:regressions"]?["next"] as? String)?.contains("a maintainer pushes the head to regressions/pr-5") == true,
                "\(missing.output)")
    }

    /// checks.yml is dispatched by others too: its runs are read page by page until the run for the head.
    @Test func runsOfChecksAreReadPageByPage() throws {
        let filler = (0..<100).map { Self.workflowRun(1000 - $0, "Checks of \(Self.other): fixture", sha: Self.baseSHA) }
        let result = try Self.plan(Self.responses(diff: "pr-292.diff", checkRuns: Self.linuxPassed, checks: filler, extra: [
            "repos/owner/repo/actions/workflows/checks.yml/runs?per_page=100&page=2":
                ["workflow_runs": [Self.workflowRun(500, "Checks of \(Self.head): fixture", sha: Self.baseSHA)]]]))
        #expect(result.status(of: "run:fixture") == "passed", "\(result.output)")
    }

    /// A check of the group "CI runs these" whose job did not start for this change can be run on a Mac.
    @Test func aCIJobThatDidNotStartCanBeRunOnAMac() throws {
        let diff = "diff --git a/action.yml b/action.yml\n--- a/action.yml\n+++ b/action.yml\n@@ -1,1 +1,1 @@\n-name: a\n+name: b\n"
        var responses = try Self.responses(diff: "docs-only.diff", checkRuns: Self.linuxPassed)
        responses["diff:" + Self.pulls] = diff
        let missing = try Self.plan(responses)
        #expect(missing.status(of: "ci:action-compare") == "missing", "\(missing.output)")
        #expect((missing.items["ci:action-compare"]?["next"] as? String)?.contains("scripts/verify-action-compare.sh") == true)
        let local = try Self.plan(responses, local: [["check": "action-compare", "commit": Self.head, "result": "passed"]])
        #expect(local.status(of: "ci:action-compare") == "passed", "\(local.output)")
    }

    /// What could make the selection narrower than the base branch's keeps the plan from being complete: rules of
    /// this checkout that differ from the base branch's, and renamed files in GitHub's diff.
    @Test func aSelectionThatMayLackChecksIsNotComplete() throws {
        let responses = try Self.responses(
            diff: "pr-294.diff", checkRuns: Self.linuxPassed + [Self.checkRun(3, "unit-tests", "completed", "success")])
        #expect(try Self.plan(responses).plan["status"] as? String == "complete")
        for changed in ["checks-for-change.py", "changed-gates.py", "verify-pr.py"] {
            let other = try withTemporaryDirectory { directory -> Result in
                for name in ["checks-for-change.py", "changed-gates.py", "verify-pr.py"] {
                    let text = try String(contentsOf: repositoryRoot.appendingPathComponent("scripts/\(name)"), encoding: .utf8)
                    try (name == changed ? text + "# other rules\n" : text)
                        .write(to: directory.appendingPathComponent(name), atomically: true, encoding: .utf8)
                }
                return try Self.plan(responses, rules: directory.path)
            }
            #expect(other.status(of: "selection-rules") == "manual", "\(other.output)")
            #expect((other.items["selection-rules"]?["evidence"] as? String)?.contains(changed) == true, "\(other.output)")
            #expect(other.plan["status"] as? String == "incomplete")
        }

        var renamed = responses
        renamed["diff:" + Self.pulls] = "diff --git a/Sources/MutatorCore/A.swift b/Sources/Other/B.swift\nsimilarity index 90%\n"
            + "rename from Sources/MutatorCore/A.swift\nrename to Sources/Other/B.swift\n"
        let result = try Self.plan(renamed)
        #expect(result.status(of: "selection-renames") == "manual", "\(result.output)")
        #expect(result.plan["status"] as? String == "incomplete")
        let fromFile = try withTemporaryDirectory { directory -> Result in
            let file = directory.appendingPathComponent("renamed.diff")
            try (renamed["diff:" + Self.pulls] as? String ?? "").write(to: file, atomically: true, encoding: .utf8)
            return try Self.plan(responses, options: ["--diff-file", file.path])
        }
        #expect(fromFile.status(of: "selection-renames") == "manual", "\(fromFile.output)")
    }

    /// A run of checks.yml started by a pull request that changes checks.yml ran its own workflow: it does not count.
    @Test func aRunOfThePullRequestsOwnChecksDoesNotCount() throws {
        var run = Self.workflowRun(74, "Checks of fix: test-scope fixture")
        run["event"] = "pull_request"
        var responses = try Self.responses(diff: "pr-292.diff", checkRuns: Self.linuxPassed, checks: [run])
        responses["diff:" + Self.pulls] = (responses["diff:" + Self.pulls] as? String ?? "")
            + "diff --git a/.github/workflows/checks.yml b/.github/workflows/checks.yml\n--- a/.github/workflows/checks.yml\n"
            + "+++ b/.github/workflows/checks.yml\n@@ -1,1 +1,1 @@\n-a\n+b\n"
        let result = try Self.plan(responses)
        #expect(result.status(of: "run:fixture") == "missing", "\(result.output)")
        #expect((result.items["run:fixture"]?["evidence"] as? String)?.contains("not counted") == true)
        // Dispatched from the branch, the run used the branch's workflow too; from main, it counts
        // (and a run started from any branch but the base used that branch's workflow, whatever the change)
        var other = Self.workflowRun(77, "Checks of \(Self.head): fixture", sha: Self.other)
        other["head_branch"] = "another-branch"
        let notMine = try Self.plan(Self.responses(diff: "pr-292.diff", checkRuns: Self.linuxPassed, checks: [other]))
        #expect(notMine.status(of: "run:fixture") == "missing", "\(notMine.output)")
        var dispatched = Self.workflowRun(75, "Checks of \(Self.head): fixture", sha: Self.head)
        dispatched["head_branch"] = "fix"
        var fromMain = Self.workflowRun(76, "Checks of \(Self.head): fixture", sha: Self.baseSHA)
        fromMain["head_branch"] = "main"
        responses["repos/owner/repo/actions/workflows/checks.yml/runs?per_page=100&page=1"] = ["workflow_runs": [dispatched]]
        let fromBranch = try Self.plan(responses)
        #expect(fromBranch.status(of: "run:fixture") == "missing", "\(fromBranch.output)")
        responses["repos/owner/repo/actions/workflows/checks.yml/runs?per_page=100&page=1"] = ["workflow_runs": [dispatched, fromMain]]
        #expect(try Self.plan(responses).status(of: "run:fixture") == "passed")
    }

    /// A run of regressions.yml does not count when the change modifies regressions.yml: it ran that version.
    @Test func regressionsOfAChangedWorkflowDoNotCount() throws {
        var responses = try Self.responses(diff: "pr-292.diff", checkRuns: Self.linuxPassed,
                                           regressions: [Self.workflowRun(81, "Regressions of fix")])
        #expect(try Self.plan(responses).status(of: "merge:regressions") == "passed")
        responses["diff:" + Self.pulls] = (responses["diff:" + Self.pulls] as? String ?? "")
            + "diff --git a/.github/workflows/regressions.yml b/.github/workflows/regressions.yml\n"
            + "--- a/.github/workflows/regressions.yml\n+++ b/.github/workflows/regressions.yml\n@@ -1,1 +1,1 @@\n-a\n+b\n"
        let result = try Self.plan(responses)
        #expect(result.status(of: "merge:regressions") == "missing", "\(result.output)")
        #expect((result.items["merge:regressions"]?["evidence"] as? String)?.contains("not counted") == true)
        let next = result.items["merge:regressions"]?["next"] as? String ?? ""
        #expect(!next.contains("gh workflow run regressions.yml") && next.contains("scripts/verify-regressions.sh"), "\(next)")
        // The same for scripts/regression-batches.py, which decides the job regressions of such a run
        var batches = try Self.responses(diff: "pr-292.diff", checkRuns: Self.linuxPassed,
                                         regressions: [Self.workflowRun(81, "Regressions of fix")])
        batches["diff:" + Self.pulls] = (batches["diff:" + Self.pulls] as? String ?? "")
            + "diff --git a/scripts/regression-batches.py b/scripts/regression-batches.py\n"
            + "--- a/scripts/regression-batches.py\n+++ b/scripts/regression-batches.py\n@@ -1,1 +1,1 @@\n-a\n+b\n"
        #expect(try Self.plan(batches).status(of: "merge:regressions") == "missing")
    }

    /// The local command keeps run-checks.py's status, and the dispatch names the base branch, whose workflow counts.
    @Test func theNextCommandsKeepTheStatusAndTheWorkflow() throws {
        let result = try Self.plan(Self.responses(diff: "pr-292.diff", checkRuns: Self.linuxPassed))
        let next = try #require(result.items["run:fixture"]?["next"] as? String)
        #expect(next.contains("{ scripts/run-checks.py fixture; r=$?; scripts/heavy-slot.py release; (exit $r); }"), "\(next)")
        #expect(next.contains("gh workflow run checks.yml --ref main -f ref=\(Self.head)"), "\(next)")
    }

    /// A change to a file that decides whether a change passes, or a change read from --diff-file, is not complete.
    @Test func gatesAndADiffFileNeedAPerson() throws {
        let gates = try Self.plan(Self.responses(diff: "release-script.diff", checkRuns: Self.linuxPassed))
        #expect(gates.status(of: "gates") == "manual", "\(gates.output)")
        #expect((gates.items["gates"]?["evidence"] as? String)?.contains("scripts/verify-public-corpus.sh") == true)
        let file = try Self.plan(
            Self.responses(diff: "pr-294.diff", checkRuns: Self.linuxPassed + [Self.checkRun(3, "unit-tests", "completed", "success")]),
            options: ["--diff-file", Self.fixtures.appendingPathComponent("pr-294.diff").path])
        #expect(file.status(of: "selection-diff-file") == "manual", "\(file.output)")
        #expect(file.plan["status"] as? String == "incomplete")
    }

    /// A regressions run whose failing jobs got no runner observed no verdict: not-run, with the rerun.
    @Test func regressionsThatGotNoRunnerNeverRan() throws {
        let annotations = [["message": "The job was not acquired by Runner of type hosted even after multiple attempts"]]
        let result = try Self.plan(Self.responses(
            diff: "pr-292.diff",
            checkRuns: Self.linuxPassed + [Self.checkRun(5, "regression (StateLeak)", "completed", "failure", runID: 85, annotations: 1),
                                           Self.checkRun(6, "regression (Shapes)", "completed", "success", runID: 85),
                                           Self.checkRun(7, "regressions", "completed", "failure", runID: 85)],
            regressions: [Self.workflowRun(85, "Regressions of fix", conclusion: "failure")],
            extra: ["repos/owner/repo/check-runs/5/annotations": annotations]))
        #expect(result.status(of: "merge:regressions") == "not-run", "\(result.output)")
        #expect((result.items["merge:regressions"]?["next"] as? String)?.contains("gh run rerun 85 --failed") == true)
        #expect(result.plan["status"] as? String == "incomplete")

        // A run of checks.yml: its jobs are check runs of the commit it ran on, the base branch's
        var run = Self.workflowRun(71, "Checks of \(Self.head): fixture", sha: Self.baseSHA, conclusion: "failure")
        run["head_branch"] = "main"
        let checks = try Self.plan(Self.responses(
            diff: "pr-292.diff", checkRuns: Self.linuxPassed, checks: [run],
            extra: ["repos/owner/repo/commits/\(Self.baseSHA)/check-runs?per_page=100&page=1":
                        ["total_count": 2, "check_runs": [Self.checkRun(8, "plan", "completed", "success", runID: 71),
                                                          Self.checkRun(9, "checks (1)", "completed", "failure", runID: 71, annotations: 1)]],
                    "repos/owner/repo/check-runs/9/annotations": annotations]))
        #expect(checks.status(of: "run:fixture") == "not-run", "\(checks.output)")

        // A job that really failed keeps the run failed
        let failed = try Self.plan(Self.responses(
            diff: "pr-292.diff",
            checkRuns: Self.linuxPassed + [Self.checkRun(5, "regression (StateLeak)", "completed", "failure", runID: 85),
                                           Self.checkRun(7, "regressions", "completed", "failure", runID: 85)],
            regressions: [Self.workflowRun(85, "Regressions of fix", conclusion: "failure")]))
        #expect(failed.status(of: "merge:regressions") == "failed", "\(failed.output)")
    }

    /// A newer run of one fixture on the head, to look into it, neither replaces the run of all fixtures nor stands
    /// for it.
    @Test func aRunOfOneFixtureDoesNotDecideTheRegressions() throws {
        let checkRuns = Self.linuxPassed + [
            Self.checkRun(5, "regressions (1: Shapes and 6 more)", "completed", "success", runID: 85),
            Self.checkRun(6, "regressions", "completed", "success", runID: 85),
            Self.checkRun(7, "regressions (1: Shapes)", "completed", "success", runID: 86),
            Self.checkRun(8, "regressions", "completed", "skipped", runID: 86)]
        let whole = Self.workflowRun(85, "Regressions of fix")
        let one = Self.workflowRun(86, "Regressions of fix (only Shapes)")
        let both = try Self.plan(Self.responses(diff: "pr-292.diff", checkRuns: checkRuns, regressions: [one, whole]))
        #expect(both.status(of: "merge:regressions") == "passed", "\(both.output)")
        let onlyOne = try Self.plan(Self.responses(diff: "pr-292.diff", checkRuns: Array(checkRuns.prefix(2) + checkRuns.suffix(2)),
                                                   regressions: [one]))
        #expect(onlyOne.status(of: "merge:regressions") != "passed", "\(onlyOne.output)")
        #expect((onlyOne.items["merge:regressions"]?["evidence"] as? String)?.contains("one fixture") == true,
                "\(onlyOne.output)")
        // A run of one fixture whose plan refused the name: its failed check says how to pass over it
        let refusedFixture = try Self.plan(Self.responses(
            diff: "docs-only.diff",
            checkRuns: Self.linuxPassed + [Self.checkRun(9, "plan", "completed", "failure", runID: 88)],
            regressions: [Self.workflowRun(88, "Regressions of fix (only Shpaes)", conclusion: "failure")]))
        let hint = refusedFixture.items["check-run:plan:9"]?["next"] as? String ?? ""
        #expect(hint.contains("refused input") && hint.contains("--ignore-check plan@9"), "\(refusedFixture.output)")
        // The newest run of all fixtures on the head decides, also when its plan failed: a new run replaces it
        let refusedWhole = try Self.plan(Self.responses(
            diff: "pr-292.diff",
            checkRuns: Array(checkRuns.prefix(4)) + [Self.checkRun(9, "plan", "completed", "failure", runID: 87),
                                                     Self.checkRun(10, "regressions", "completed", "failure", runID: 87)],
            regressions: [Self.workflowRun(87, "Regressions of fix", conclusion: "failure"), whole]))
        #expect(refusedWhole.status(of: "merge:regressions") == "failed", "\(refusedWhole.output)")
        // Replaced by a newer run that passed, its failed plan still stops merge-when-ready.py: an item says how
        let replaced = try Self.plan(Self.responses(
            diff: "pr-292.diff",
            checkRuns: Array(checkRuns.prefix(4)) + [Self.checkRun(9, "plan", "completed", "failure", runID: 84),
                                                     Self.checkRun(10, "regressions", "completed", "failure", runID: 84)],
            regressions: [whole, Self.workflowRun(84, "Regressions of fix", conclusion: "failure")]))
        #expect(replaced.status(of: "merge:regressions") == "passed", "\(replaced.output)")
        for id in [9, 10] {
            let next = replaced.items["check-run:\(id == 9 ? "plan" : "regressions"):\(id)"]?["next"] as? String ?? ""
            #expect(next.contains("--ignore-check plan@9") && next.contains("--ignore-check regressions@10"),
                    "\(replaced.output)")
        }
        // Also when the plan ran out of time
        let timedOut = try Self.plan(Self.responses(
            diff: "pr-292.diff",
            checkRuns: Array(checkRuns.prefix(4)) + [Self.checkRun(9, "plan", "completed", "timed_out", runID: 84),
                                                     Self.checkRun(10, "regressions", "completed", "failure", runID: 84)],
            regressions: [whole, Self.workflowRun(84, "Regressions of fix", conclusion: "failure")]))
        #expect(timedOut.items["check-run:regressions:10"] != nil, "\(timedOut.output)")
    }

    /// A pull request whose head repository GitHub does not name (a deleted fork) is taken for a fork.
    @Test func anUnknownHeadRepositoryIsAFork() throws {
        var responses = try Self.responses(diff: "pr-292.diff", checkRuns: Self.linuxPassed,
                                           pr: ["head": ["sha": Self.head, "ref": "main", "repo": NSNull()]])
        responses["repos/owner/repo/actions/workflows/regressions.yml/runs?branch=regressions%2Fpr-5&per_page=50"] =
            ["workflow_runs": [] as [Any]]
        let result = try Self.plan(responses)
        #expect((result.items["merge:regressions"]?["next"] as? String)?.contains("regressions/pr-5") == true, "\(result.output)")
        #expect(!result.calls.contains { $0.last?.contains("runs?branch=main") == true })
    }

    /// A local result of a CI job's check that failed or is stale is reported, not a crash; an unreadable --diff-file
    /// is an error message.
    @Test func localResultsOfACIJobAndABadDiffFile() throws {
        var responses = try Self.responses(diff: "docs-only.diff", checkRuns: Self.linuxPassed)
        responses["diff:" + Self.pulls] = "diff --git a/action.yml b/action.yml\n--- a/action.yml\n+++ b/action.yml\n@@ -1 +1 @@\n-a\n+b\n"
        for (commit, outcome, expected) in [(Self.older, "passed", "stale"), (Self.head, "failed", "failed")] {
            let result = try Self.plan(responses, local: [["check": "action-compare", "commit": commit, "result": outcome]])
            #expect(result.status == 0, "\(result.output)")
            #expect(result.status(of: "ci:action-compare") == expected, "\(result.output)")
        }
        let bad = try withTemporaryDirectory { directory -> Result in
            let file = directory.appendingPathComponent("bad.diff")
            try "--- x\n+++ y\n@@ -1 +1 @@\n-a\n+b\n".write(to: file, atomically: true, encoding: .utf8)
            return try Self.plan(responses, options: ["--diff-file", file.path])
        }
        #expect(bad.status == 1, "\(bad.output)")
        #expect(bad.output.contains("verify-pr: --diff-file"), "\(bad.output)")
        #expect(!bad.output.contains("Traceback"), "\(bad.output)")
    }

    /// A change that removes an assertion of a test, or skips one, decides whether it passes: a person reads it.
    @Test func removedAssertionsNeedAPerson() throws {
        var responses = try Self.responses(
            diff: "pr-294.diff", checkRuns: Self.linuxPassed + [Self.checkRun(3, "unit-tests", "completed", "success")])
        responses["diff:" + Self.pulls] = "diff --git a/Tests/MutatorCoreTests/XTests.swift b/Tests/MutatorCoreTests/XTests.swift\n"
            + "--- a/Tests/MutatorCoreTests/XTests.swift\n+++ b/Tests/MutatorCoreTests/XTests.swift\n@@ -10,2 +10,1 @@\n"
            + "-        #expect(value == 2)\n         let unused = 1\n"
        let result = try Self.plan(responses)
        #expect(result.status(of: "gates") == "manual", "\(result.output)")
        #expect(result.plan["status"] as? String == "incomplete")
    }

    /// A run still going holds a passed local result; a required commit status counts; an empty diff is a plan.
    @Test func pendingRunsStatusesAndAnEmptyDiff() throws {
        let pending = try Self.plan(Self.responses(
            diff: "pr-294.diff", checkRuns: Self.linuxPassed + [Self.checkRun(3, "unit-tests", "in_progress")]),
            local: [["check": "swift-test", "commit": Self.head, "result": "passed"]])
        #expect(pending.status(of: "macos-unit-tests") == "pending", "\(pending.output)")
        #expect((pending.items["macos-unit-tests"]?["next"] as? String)?.hasPrefix("wait for unit-tests") == true)
        // A check that still runs is waited for, not started again
        let running = try Self.plan(Self.responses(
            diff: "pr-292.diff", checkRuns: Self.linuxPassed,
            regressions: [Self.workflowRun(84, "Regressions of fix", status: "in_progress", conclusion: nil)],
            checks: [Self.workflowRun(71, "Checks of \(Self.head): fixture self-mutation", sha: Self.baseSHA, status: "queued",
                                      conclusion: nil)]))
        #expect(running.status(of: "run:fixture") == "pending", "\(running.output)")
        let steps = (running.plan["next"] as? [String] ?? []).joined(separator: "\n")
        #expect(!steps.contains("gh workflow run"), "\(steps)")
        #expect(steps.contains("wait for the run of regressions.yml") && steps.contains("wait for the run of checks.yml"), "\(steps)")

        let statuses = try Self.plan(Self.responses(diff: "pr-294.diff", checkRuns: [Self.linuxPassed[0]], extra: [
            "repos/owner/repo/commits/\(Self.head)/status?per_page=100":
                ["statuses": [["id": 50, "context": "linux (swift 6.4)", "state": "success", "target_url": "https://ci.example/1"]]]]))
        #expect(statuses.status(of: "required:linux (swift 6.4)") == "passed", "\(statuses.output)")

        var responses = try Self.responses(diff: "pr-294.diff", checkRuns: Self.linuxPassed)
        responses["diff:" + Self.pulls] = ""
        let empty = try Self.plan(responses)
        #expect(empty.status == 0, "\(empty.output)")
        #expect(Self.names(empty.plan, "ci").isEmpty)
    }

    /// The required checks come from the branch protection and the rulesets; when neither can be read (HTTP 403),
    /// the plan lists the jobs that CONTRIBUTING.md names and is not complete.
    @Test func requiredChecksFromRulesetsOrAGap() throws {
        let rulesets = try Self.plan(Self.responses(diff: "pr-294.diff", checkRuns: Self.linuxPassed, extra: [
            "repos/owner/repo/branches/main/protection/required_status_checks": ["error": 404],
            "repos/owner/repo/rules/branches/main?per_page=100&page=1": [["type": "required_status_checks", "parameters": [
                "required_status_checks": [["context": "linux (swift 6.4)"], ["context": "unit-tests"]]]]]]))
        #expect(rulesets.plan["required"] as? [String] == ["linux (swift 6.4)", "unit-tests"], "\(rulesets.output)")
        // The branch protection may require more: without it, a person compares
        #expect(rulesets.status(of: "required-checks") == "manual", "\(rulesets.output)")
        // ... unless GitHub says that the branch has none
        let none = try Self.plan(Self.responses(diff: "pr-294.diff", checkRuns: Self.linuxPassed, extra: [
            "repos/owner/repo/branches/main/protection/required_status_checks": ["error": 404, "message": "Branch not protected"],
            "repos/owner/repo/rules/branches/main?per_page=100&page=1": [["type": "required_status_checks", "parameters": [
                "required_status_checks": [["context": "linux (swift 6.4)"]]]]]]))
        #expect(none.items["required-checks"] == nil, "\(none.output)")
        #expect(none.plan["required"] as? [String] == ["linux (swift 6.4)"])
        // Both read and empty: no fallback, and a note that merge-when-ready.py would stop
        let empty = try Self.plan(Self.responses(diff: "pr-294.diff", checkRuns: Self.linuxPassed, extra: [
            "repos/owner/repo/branches/main/protection/required_status_checks": ["error": 404, "message": "Branch not protected"]]))
        #expect(empty.plan["required"] as? [String] == [], "\(empty.output)")
        #expect((empty.items["required-checks"]?["evidence"] as? String)?.contains("requires no check") == true, "\(empty.output)")

        let result = try Self.plan(Self.responses(
            diff: "pr-294.diff", checkRuns: Self.linuxPassed + [Self.checkRun(3, "unit-tests", "completed", "success")], extra: [
            "repos/owner/repo/branches/main/protection/required_status_checks": ["error": 403],
            "repos/owner/repo/rules/branches/main?per_page=100&page=1": ["error": 403]]))
        #expect(result.status == 0, "\(result.output)")
        #expect(result.plan["required"] as? [String] == ["linux (swift 6.3)", "linux (swift 6.4)"])
        #expect(result.status(of: "required-checks") == "manual", "\(result.output)")
        #expect(result.plan["status"] as? String == "incomplete")
    }

    /// Every piece of evidence at the head: complete, and still not a pass.
    @Test func aCompletePlanIsNotAPass() throws {
        let responses = try Self.responses(
            diff: "pr-292.diff", checkRuns: Self.linuxPassed + [Self.checkRun(3, "unit-tests", "completed", "success")],
            regressions: [Self.workflowRun(81, "Regressions of fix")],
            checks: [Self.workflowRun(71, "Checks of \(String(Self.head.prefix(12))): fixture self-mutation", sha: Self.baseSHA)],
            sourcesOnly: true)
        let result = try Self.plan(responses)
        #expect(result.plan["status"] as? String == "complete", "\(result.output)")
        #expect(result.plan["plan_is_a_pass"] as? Bool == false)
        let markdown = try Self.plan(responses, json: false)
        #expect(markdown.status == 0)
        #expect(markdown.output.contains("**Status: complete**"), "\(markdown.output)")
        #expect(markdown.output.contains("This plan is not a pass"), "\(markdown.output)")
        #expect(markdown.output.contains("| fixture | run | passed |"), "\(markdown.output)")
        // The same from a --replay file, without gh
        let replayed = try Self.plan(responses, replay: true)
        #expect(replayed.calls.isEmpty)
        #expect(replayed.plan["status"] as? String == "complete", "\(replayed.output)")
    }

    /// A head other than --head, at the start or after the evidence was read, shows no status of the checks.
    @Test func aChangedHeadStopsThePlan() throws {
        let responses = try Self.responses(diff: "pr-294.diff", checkRuns: Self.linuxPassed)
        let before = try Self.plan(responses, heads: [Self.other])
        #expect(before.status == 1, "\(before.output)")
        #expect(before.plan["status"] as? String == "head-changed")
        #expect((before.plan["items"] as? [Any])?.isEmpty == true)
        #expect(!before.calls.contains { $0.last?.contains("check-runs") == true })

        let during = try Self.plan(responses, heads: [Self.head, Self.other])
        #expect(during.status == 1, "\(during.output)")
        #expect(during.plan["status"] as? String == "head-changed")
        #expect((during.plan["items"] as? [Any])?.isEmpty == true)
        #expect((during.plan["warnings"] as? [String])?.first?.contains(Self.other) == true)
    }

    /// A base that moved since the branch left it is flagged with the rule for a rebase; a closed, draft or
    /// conflicting pull request is blocked.
    @Test func aMovedBaseAndABlockedPullRequest() throws {
        let moved = try Self.plan(Self.responses(diff: "pr-294.diff", checkRuns: Self.linuxPassed, behind: 3))
        let warnings = (moved.plan["warnings"] as? [String]) ?? []
        #expect(warnings.contains { $0.contains("main moved") && $0.contains("3 commit(s)") && $0.contains("step 5") },
                "\(moved.output)")
        let blocked = try Self.plan(Self.responses(diff: "pr-294.diff", checkRuns: Self.linuxPassed,
                                                   pr: ["draft": true, "mergeable": false, "mergeable_state": "dirty"]))
        #expect(blocked.status(of: "pr-draft") == "blocked")
        #expect(blocked.status(of: "pr-conflict") == "blocked")
        #expect(blocked.plan["status"] as? String == "attention")
    }

    /// The planner only reads: every call to gh is `gh api` with an Accept header and a path, without a method or
    /// fields, and a path that it does not read is refused before gh runs.
    @Test func thePlanMakesNoRemoteWrites() throws {
        let result = try Self.plan(Self.responses(
            diff: "pr-291.diff", checkRuns: Self.linuxPassed + [Self.checkRun(3, "unit-tests", "completed", "cancelled", annotations: 1)],
            regressions: [Self.workflowRun(81, "Regressions of fix", sha: Self.older)],
            checks: [Self.workflowRun(71, "Checks of fix: fixture swiftpm-runner", conclusion: "failure")],
            extra: ["repos/owner/repo/check-runs/3/annotations": [] as [Any]]))
        #expect(result.status == 0, "\(result.output)")
        #expect(result.calls.count >= 7)
        for call in result.calls {
            #expect(call.count == 4 && call[0] == "api" && call[1] == "-H" && call[2].hasPrefix("Accept: ")
                    && call[3].hasPrefix("repos/owner/repo/"), "\(call)")
            #expect(!call.contains { ["-X", "--method", "-f", "-F", "--field", "--raw-field", "--input"].contains($0) }, "\(call)")
        }
        let refused = try #require(runProcess("/usr/bin/python3", ["-c", """
            import importlib.util, sys
            spec = importlib.util.spec_from_file_location("verify_pr", sys.argv[1])
            module = importlib.util.module_from_spec(spec); spec.loader.exec_module(module)
            source = module.Source("owner/repo", gh="/nonexistent/gh")
            for path in ["repos/owner/repo/pulls/5/merge", "repos/owner/repo/actions/workflows/regressions.yml/dispatches",
                         "repos/owner/repo/issues/5/comments", "repos/other/repo/pulls/5"]:
                try:
                    source.get(path)
                    print("read", path)
                except module.Failure as error:
                    print("refused", path)
            """, Self.script]))
        #expect(refused.status == 0, "\(refused.output)")
        #expect(refused.output.components(separatedBy: "refused ").count == 5, "\(refused.output)")
        #expect(!refused.output.contains("read "), "\(refused.output)")
    }
}
