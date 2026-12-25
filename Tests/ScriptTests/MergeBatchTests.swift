import Foundation
import Testing

/// scripts/merge-batch.py against a git repository in a temporary directory (its "origin" a bare repository holding
/// the pull requests' heads under refs/pull/<n>/head), a fake `gh`, and fake scripts in place of checks-for-change.py,
/// heavy-slot.py, merge-when-ready.py and watch-regressions.py. The repository's own scripts/run-checks.py and
/// scripts/verify-regressions.sh are fakes too: run-checks.py fails when the checkout has a file named `broken*`.
@Suite struct MergeBatchTests {
    static let script = repositoryRoot.appendingPathComponent("scripts/merge-batch.py").path

    /// Answers from state.json, logs every call to calls.log as JSON (one line each).
    static let fakeGH = #"""
    #!/usr/bin/python3
    import json, os, subprocess, sys
    args = sys.argv[1:]
    state = json.load(open(os.environ["FAKE_STATE"]))
    with open(os.environ["FAKE_LOG"], "a") as log:
        log.write(json.dumps(["gh"] + args) + "\n")
    def out(value):
        print(json.dumps(value)); sys.exit(0)
    if args[:2] == ["repo", "view"]:
        print("owner/repo"); sys.exit(0)
    if args[:2] == ["pr", "view"]:
        number = args[2]
        pr = {"state": "OPEN", "isDraft": False, "headRefOid": state["heads"][number], "baseRefName": "main",
              "isCrossRepository": False, "mergeable": "MERGEABLE", "title": "Change " + number,
              "url": "https://github.com/owner/repo/pull/" + number}
        pr.update(state.get("prs", {}).get(number, {}))
        out(pr)
    if args[:2] == ["pr", "comment"]:
        sys.exit(0)
    if args[:2] == ["workflow", "run"]:
        sys.exit(0)
    if args[:2] == ["run", "list"]:
        branch = args[args.index("--branch") + 1]
        sha = subprocess.run(["git", "-C", os.environ["FAKE_ORIGIN"], "rev-parse", "refs/heads/" + branch],
                             capture_output=True, text=True).stdout.strip()
        out([{"databaseId": 77, "headSha": sha}] if sha else [])
    if args[0] == "api" and args[-1].endswith("/protection/required_status_checks"):
        out({"contexts": ["linux"], "checks": [{"context": "linux"}]})
    if args[0] == "api" and "/check-runs" in args[-1]:
        sha = args[-1].split("/commits/")[1].split("/")[0]
        status = state.get("ci", {}).get(sha, "success")
        run = {"id": 1, "name": "linux", "status": "completed" if status != "in_progress" else "in_progress",
               "conclusion": status if status != "in_progress" else None}
        out({"check_runs": [run]})
    print("fake gh: unexpected " + " ".join(args), file=sys.stderr)
    sys.exit(1)
    """#

    /// The checks of a change: a file `run-<name>` asks for the check <name>, a file `regress` for the regressions.
    static let fakeChecksForChange = #"""
    #!/usr/bin/python3
    import json, os, subprocess, sys
    args = sys.argv[1:]
    base, head = args[args.index("--base") + 1], args[args.index("--head") + 1]
    repo = os.environ["FAKE_REPO"]
    since = subprocess.run(["git", "-C", repo, "merge-base", base, head], capture_output=True, text=True).stdout.strip()
    files = subprocess.run(["git", "-C", repo, "diff", "--name-only", since, head], capture_output=True,
                           text=True).stdout.split()
    names = [os.path.basename(f)[4:] for f in files if os.path.basename(f).startswith("run-")]
    merge = [{"name": "regressions"}] if any(os.path.basename(f) == "regress" for f in files) else []
    print(json.dumps({"groups": {"run": [{"name": n} for n in names], "merge": merge}}))
    """#

    static let fakeLogger = #"""
    #!/usr/bin/python3
    import json, os, sys
    name = os.path.basename(sys.argv[0])
    with open(os.environ["FAKE_LOG"], "a") as log:
        log.write(json.dumps([name] + sys.argv[1:]) + "\n")
    state = json.load(open(os.environ["FAKE_STATE"]))
    if name == "merge-when-ready.py" and sys.argv[1] in state.get("merge_fails", []):
        sys.exit(1)
    if name == "heavy-slot.py" and sys.argv[1] == "acquire" and "remove_on_acquire" in state:
        import subprocess
        subprocess.run(["/usr/bin/python3", os.environ["FAKE_SCRIPT"], "--dir", os.environ["FAKE_QUEUE"], "remove",
                        state["remove_on_acquire"]], check=True)
    if name == "watch-regressions.py":
        report = sys.argv[sys.argv.index("--json") + 1]
        verdict = state.get("regressions", "passed")
        decision = {"passed": {"state": "passed"},
                    "failed": {"state": "stop", "reason": "regressions (1: A) ended failure after it started "
                                                          "(runner 1, 9 steps): a build or test failure"},
                    "no-runner": {"state": "stop", "reason": "the run has had 2 retries"}}[verdict]
        json.dump({"decisions": [decision]}, open(report, "w"))
        sys.exit(0 if verdict == "passed" else 1)
    sys.exit(0)
    """#

    /// The repository's run-checks.py: logs its arguments, and records each check as passed unless a file of the
    /// checkout starts with `broken`.
    static let fakeRunChecks = #"""
    #!/usr/bin/python3
    import json, os, subprocess, sys
    args = sys.argv[1:]
    with open(os.environ["FAKE_LOG"], "a") as log:
        log.write(json.dumps(["run-checks.py"] + args) + "\n")
    names = args[2:] if args[:1] == ["--base"] else args
    head = subprocess.run(["git", "rev-parse", "HEAD"], capture_output=True, text=True).stdout.strip()
    broken = any(f.startswith("broken") for f in os.listdir("."))
    os.makedirs(".build/checks", exist_ok=True)
    dirty = any(f.startswith("dirty") for f in os.listdir("."))
    results = [{"check": n, "commit": head, "result": "failed" if broken else "passed", "line": n + " line",
                "clean": not dirty} for n in names]
    json.dump({"results": results}, open(".build/checks/results.json", "w"))
    if "self-mutation" in names:
        # The fuller record of a release check, with the tests that killed each mutant
        with open(".build/checks/results.jsonl", "a") as f:
            f.write(json.dumps({"check": "self-mutation", "head": head, "result": "passed", "since": args[1],
                                "dirty": False, "builtFromHead": True, "killed": {"Sources/A.swift::f()::op::1": ["T/t()"]},
                                "line": "self-mutation: 1 mutant: 1 Killed", "ended": "2026-12-30T12:00:00Z",
                                "other": "left out"}) + "\n")
    sys.exit(1 if broken else 0)
    """#

    static let fakeVerifyRegressions = #"""
    #!/bin/sh
    echo '["verify-regressions.sh"]' >> "$FAKE_LOG"
    """#

    static let identity = ["GIT_AUTHOR_NAME": "test", "GIT_AUTHOR_EMAIL": "test@example.invalid",
                           "GIT_COMMITTER_NAME": "test", "GIT_COMMITTER_EMAIL": "test@example.invalid",
                           "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1"]

    final class World {
        let directory: URL
        var origin: URL { directory.appendingPathComponent("origin.git") }
        var clone: URL { directory.appendingPathComponent("clone") }
        var fakes: URL { directory.appendingPathComponent("fakes") }
        var queue: URL { directory.appendingPathComponent("queue") }
        var log: URL { directory.appendingPathComponent("calls.log") }
        var statePath: URL { directory.appendingPathComponent("state.json") }
        var heads: [Int: String] = [:]
        var state: [String: Any] = [:]
        var base = ""

        init(_ directory: URL) throws {
            self.directory = directory
            try FileManager.default.createDirectory(at: fakes, withIntermediateDirectories: true)
            try writeExecutable(MergeBatchTests.fakeGH, to: fakes.appendingPathComponent("gh"))
            try writeExecutable(MergeBatchTests.fakeChecksForChange, to: fakes.appendingPathComponent("checks-for-change.py"))
            for name in ["heavy-slot.py", "merge-when-ready.py", "watch-regressions.py"] {
                try writeExecutable(MergeBatchTests.fakeLogger, to: fakes.appendingPathComponent(name))
            }
            _ = try git(directory, ["init", "-q", "--bare", "-b", "main", origin.path])
            _ = try git(directory, ["init", "-q", "-b", "main", clone.path])
            let scripts = clone.appendingPathComponent("scripts")
            try FileManager.default.createDirectory(at: scripts, withIntermediateDirectories: true)
            try writeExecutable(MergeBatchTests.fakeRunChecks, to: scripts.appendingPathComponent("run-checks.py"))
            try writeExecutable(MergeBatchTests.fakeVerifyRegressions,
                                to: scripts.appendingPathComponent("verify-regressions.sh"))
            try ".build/\n".write(to: clone.appendingPathComponent(".gitignore"), atomically: true, encoding: .utf8)
            try "shared\n".write(to: clone.appendingPathComponent("shared.txt"), atomically: true, encoding: .utf8)
            _ = try git(clone, ["add", "-A"])
            _ = try git(clone, ["commit", "-q", "-m", "first"])
            _ = try git(clone, ["remote", "add", "origin", origin.path])
            _ = try git(clone, ["push", "-q", "origin", "main"])
            base = try git(clone, ["rev-parse", "HEAD"])
        }

        func git(_ directory: URL, _ arguments: [String]) throws -> String {
            let result = try #require(runProcess("/usr/bin/env", ["git", "-C", directory.path] + arguments,
                                                 environment: MergeBatchTests.identity))
            #expect(result.status == 0, "git \(arguments): \(result.output)")
            return result.output.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        /// A pull request `number` that writes `files` (path: content) on a branch from the first commit.
        @discardableResult
        func pullRequest(_ number: Int, _ files: [String: String]) throws -> String {
            _ = try git(clone, ["checkout", "-q", "-B", "pr-\(number)", base])
            for (path, content) in files {
                let url = clone.appendingPathComponent(path)
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try content.write(to: url, atomically: true, encoding: .utf8)
            }
            _ = try git(clone, ["add", "-A"])
            _ = try git(clone, ["commit", "-q", "-m", "change \(number)"])
            let head = try git(clone, ["rev-parse", "HEAD"])
            _ = try git(clone, ["push", "-q", "origin", "HEAD:refs/pull/\(number)/head"])
            _ = try git(clone, ["checkout", "-q", "main"])
            heads[number] = head
            return head
        }

        func batch(_ arguments: [String]) throws -> (status: Int32, output: String) {
            var full = state
            full["heads"] = Dictionary(uniqueKeysWithValues: heads.map { (String($0.key), $0.value) })
            try JSONSerialization.data(withJSONObject: full).write(to: statePath)
            return try #require(runProcess("/usr/bin/python3", [MergeBatchTests.script, "--dir", queue.path] + arguments,
                                           environment: MergeBatchTests.identity.merging([
                "MERGE_BATCH_GH": fakes.appendingPathComponent("gh").path, "MERGE_BATCH_SCRIPTS": fakes.path,
                "FAKE_STATE": statePath.path, "FAKE_LOG": log.path, "FAKE_REPO": clone.path, "FAKE_ORIGIN": origin.path,
                "FAKE_SCRIPT": MergeBatchTests.script, "FAKE_QUEUE": queue.path,
            ]) { $1 }))
        }

        func add(_ numbers: Int...) throws {
            for number in numbers {
                let result = try batch(["add", "\(number)", "--head", heads[number]!])
                #expect(result.status == 0, "\(result.output)")
            }
        }

        func runOnce(_ extra: [String] = []) throws -> (status: Int32, output: String) {
            try batch(["run", "--once", "--repo", clone.path, "--poll", "0"] + extra)
        }

        var calls: [[String]] {
            ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n").compactMap {
                try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String]
            }
        }
        func calls(_ name: String) -> [[String]] { calls.filter { $0.first == name } }
        var merges: [String] { calls("merge-when-ready.py").map { $0[1] } }
        var checkRuns: [[String]] { calls("run-checks.py").map { Array($0.dropFirst()) } }
        var comments: [(pr: String, body: String)] {
            calls("gh").filter { $0.starts(with: ["gh", "pr", "comment"]) }.map { ($0[3], $0.last ?? "") }
        }
        func status(of number: Int) throws -> String {
            let data = try Data(contentsOf: queue.appendingPathComponent("queue.json"))
            let entries = try #require((try JSONSerialization.jsonObject(with: data) as? [String: Any])?["entries"]
                                       as? [[String: Any]])
            return entries.last { $0["pr"] as? Int == number }?["status"] as? String ?? "none"
        }
    }

    static func world<T>(_ body: (World) throws -> T) throws -> T {
        try withTemporaryDirectory("merge-batch") { try body(World($0)) }
    }

    @Test func checksABatchOnceAndMergesEachPullRequestInOrder() throws {
        try Self.world { world in
            try world.pullRequest(1, ["one.txt": "1\n", "run-fixture": ""])
            try world.pullRequest(2, ["two.txt": "2\n", "run-units": ""])
            try world.pullRequest(3, ["three.txt": "3\n", "c/run-fixture": ""])
            try world.add(1, 2, 3)
            let result = try world.runOnce()
            #expect(result.status == 0, "\(result.output)")
            // One run of the union of the checks, with the base of self-mutation
            #expect(world.checkRuns == [["--base", world.base, "swift-test", "fixture", "units"]], "\(result.output)")
            #expect(world.calls("heavy-slot.py").map { $0[1] } == ["acquire", "release"])
            #expect(world.calls("merge-when-ready.py") == [1, 2, 3].map {
                ["merge-when-ready.py", "\($0)", "--head", world.heads[$0]!]
            })
            let comments = world.comments
            #expect(comments.map(\.pr) == ["1", "2", "3"])
            #expect(comments.allSatisfy { $0.body.contains("#1, #2, #3 squashed onto it in that order")
                && $0.body.contains("`fixture`: passed (fixture line)") && $0.body.contains(world.base.prefix(12)) },
                    "\(comments)")
            for number in [1, 2, 3] { #expect(try world.status(of: number) == "merged") }
            #expect(world.calls("gh").allSatisfy { !$0.contains("--admin") })
        }
    }

    /// The self-mutation of a batch is kept in batches.jsonl, so that scripts/release-readiness.py counts it for the
    /// pull requests of the batch once all of them are merged (#436).
    @Test func keepsTheSelfMutationOfABatchForTheRelease() throws {
        try Self.world { world in
            try world.pullRequest(1, ["one.txt": "1\n", "run-self-mutation": ""])
            try world.pullRequest(2, ["two.txt": "2\n"])
            try world.add(1, 2)
            let result = try world.runOnce()
            #expect(result.status == 0, "\(result.output)")
            let text = try String(contentsOf: world.queue.appendingPathComponent("batches.jsonl"), encoding: .utf8)
            let record = try #require(text.split(separator: "\n").last.flatMap {
                try JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] })
            let run = try #require(record["selfMutation"] as? [String: Any], "\(record)")
            #expect(run["since"] as? String == world.base && run["result"] as? String == "passed")
            #expect(run["killed"] as? [String: [String]] == ["Sources/A.swift::f()::op::1": ["T/t()"]])
            #expect(run["other"] == nil)
            #expect(record["merged"] as? [Int] == [1, 2], "\(record)")
        }
    }

    /// The batch fails; its halves are checked on their own until the failing pull request is found alone.
    @Test func splitsAFailedBatchUntilThePullRequestThatFails() throws {
        try Self.world { world in
            try world.pullRequest(1, ["one.txt": "1\n", "run-fixture": ""])
            try world.pullRequest(2, ["two.txt": "2\n"])
            try world.pullRequest(3, ["broken.txt": "3\n", "c/run-units": ""])
            try world.pullRequest(4, ["four.txt": "4\n", "d/run-units": ""])
            try world.add(1, 2, 3, 4)
            let result = try world.runOnce()
            #expect(result.status == 0, "\(result.output)")
            #expect(world.checkRuns.map { Array($0.dropFirst(2)) } == [
                ["swift-test", "fixture", "units"],  // 1 2 3 4: failed
                ["swift-test", "fixture"],           // 1 2: passed
                ["swift-test", "units"],             // 3 4: failed
                ["swift-test", "units"],             // 3: failed
                ["swift-test", "units"],             // 4: passed
            ], "\(result.output)")
            #expect(world.merges == ["1", "2", "4"])
            #expect(try world.status(of: 3) == "failed")
            let failure = try #require(world.comments.first { $0.pr == "3" })
            #expect(failure.body.contains("failed"), "\(failure.body)")
        }
    }

    @Test func endsTheBatchAtTheFirstConflict() throws {
        try Self.world { world in
            try world.pullRequest(1, ["shared.txt": "one\n"])
            try world.pullRequest(2, ["shared.txt": "two\n"])
            try world.pullRequest(3, ["three.txt": "3\n"])
            try world.add(1, 2, 3)
            let result = try world.runOnce()
            #expect(result.status == 0, "\(result.output)")
            #expect(world.merges == ["1"], "\(result.output)")
            #expect(try world.status(of: 2) == "queued")
            #expect(try world.status(of: 3) == "queued")
        }
    }

    @Test func aPullRequestThatConflictsWithMainWaits() throws {
        try Self.world { world in
            try world.pullRequest(1, ["shared.txt": "one\n"])
            try world.pullRequest(2, ["two.txt": "2\n"])
            try "moved\n".write(to: world.clone.appendingPathComponent("shared.txt"), atomically: true, encoding: .utf8)
            _ = try world.git(world.clone, ["commit", "-q", "-am", "main moves"])
            _ = try world.git(world.clone, ["push", "-q", "origin", "main"])
            try world.add(1, 2)
            let result = try world.runOnce()
            #expect(result.status == 0, "\(result.output)")
            #expect(world.merges == ["2"])
            #expect(try world.status(of: 1) == "queued")
            // Not tried again by a later run while main stays where it was
            let again = try world.runOnce()
            #expect(again.status == 3, "\(again.output)")
            #expect(world.checkRuns.count == 1)
        }
    }

    /// A pull request that changes a check script is checked alone: the batch before it ends there.
    @Test func checksAPullRequestThatChangesAGateAlone() throws {
        try Self.world { world in
            try world.pullRequest(1, ["one.txt": "1\n"])
            try world.pullRequest(2, ["scripts/verify-something.sh": "#!/bin/sh\n"])
            try world.pullRequest(3, ["three.txt": "3\n"])
            try world.add(1, 2, 3)
            #expect(try world.runOnce().status == 0)
            #expect(world.merges == ["1"])
            // Checked alone and left to a person: its own copies of the checks judged it
            #expect(try world.runOnce().status == 0)
            #expect(world.merges == ["1"])
            #expect(try world.status(of: 2) == "checked")
            #expect(world.comments.last { $0.pr == "2" }?.body.contains("a person reviews") == true)
            #expect(try world.runOnce().status == 0)
            #expect(world.merges == ["1", "3"])
        }
    }

    @Test func takesOnlyReadyPullRequestsAndDropsThoseThatCannotBeMerged() throws {
        try Self.world { world in
            try world.pullRequest(1, ["one.txt": "1\n"])
            try world.pullRequest(2, ["two.txt": "2\n"])
            try world.pullRequest(3, ["three.txt": "3\n"])
            try world.pullRequest(4, ["four.txt": "4\n"])
            try world.pullRequest(5, ["five.txt": "5\n"])
            try world.add(1, 2, 3, 4, 5)
            world.state = ["ci": [world.heads[1]!: "in_progress", world.heads[5]!: "failure"],
                           "prs": ["2": ["headRefOid": String(repeating: "a", count: 40)],
                                   "3": ["isCrossRepository": true]]]
            let result = try world.runOnce()
            #expect(result.status == 0, "\(result.output)")
            #expect(world.merges == ["4"], "\(result.output)")
            #expect(try world.status(of: 1) == "queued")
            #expect(try world.status(of: 2) == "dropped")
            #expect(try world.status(of: 3) == "dropped")
            #expect(try world.status(of: 5) == "failed")
            // Only #1 is left, still waiting for its required checks
            #expect(try world.runOnce().status == 3)
        }
    }

    /// #1 is merged, #2 is not: main holds #1 without #2, which the batch's checks also held; that is recorded.
    @Test func leavesTheRestQueuedWhenAMergeStops() throws {
        try Self.world { world in
            try world.pullRequest(1, ["one.txt": "1\n"])
            try world.pullRequest(2, ["two.txt": "2\n"])
            try world.pullRequest(3, ["three.txt": "3\n"])
            try world.add(1, 2, 3)
            world.state = ["merge_fails": ["2"]]
            let result = try world.runOnce()
            #expect(result.status == 0)
            #expect(world.merges == ["1", "2"])
            #expect(try world.status(of: 1) == "merged")
            #expect(try world.status(of: 2) == "failed")
            #expect(try world.status(of: 3) == "queued")
            #expect(result.output.contains("main holds #1 without #2, #3: no check ran on that code"), "\(result.output)")
        }
    }

    @Test func doesNotMergeAPullRequestRemovedWhileItsBatchRan() throws {
        try Self.world { world in
            try world.pullRequest(1, ["one.txt": "1\n"])
            try world.pullRequest(2, ["two.txt": "2\n"])
            try world.add(1, 2)
            world.state = ["remove_on_acquire": "1"]
            #expect(try world.runOnce().status == 0)
            #expect(world.merges.isEmpty)
            #expect(try world.status(of: 1) == "dropped")
            #expect(try world.status(of: 2) == "queued")
        }
    }

    /// A result that run-checks.py made while the checkout changed is no evidence for the batch commit, either way:
    /// `run` stops and the pull request stays queued.
    @Test func aResultFromACheckoutThatChangedIsNoVerdict() throws {
        try Self.world { world in
            try world.pullRequest(1, ["dirty.txt": "1\n"])
            try world.add(1)
            let result = try world.runOnce()
            #expect(result.status == 1, "\(result.output)")
            #expect(result.output.contains("recorded no clean result"), "\(result.output)")
            #expect(world.merges.isEmpty && world.comments.isEmpty)
            #expect(try world.status(of: 1) == "queued")
        }
    }

    /// A pull request that removes an assertion of a test is checked alone, like one that changes a check script.
    @Test func checksAPullRequestThatWeakensATestAlone() throws {
        try Self.world { world in
            let test = world.clone.appendingPathComponent("Tests/ATests.swift")
            try FileManager.default.createDirectory(at: test.deletingLastPathComponent(), withIntermediateDirectories: true)
            try "#expect(a == 1)\n".write(to: test, atomically: true, encoding: .utf8)
            _ = try world.git(world.clone, ["add", "-A"])
            _ = try world.git(world.clone, ["commit", "-q", "-m", "a test"])
            _ = try world.git(world.clone, ["push", "-q", "origin", "main"])
            world.base = try world.git(world.clone, ["rev-parse", "HEAD"])
            try world.pullRequest(1, ["one.txt": "1\n"])
            try world.pullRequest(2, ["Tests/ATests.swift": "// gone\n"])
            try world.add(1, 2)
            #expect(try world.runOnce().status == 0)
            #expect(world.merges == ["1"])
            #expect(try world.runOnce().status == 0)
            #expect(try world.status(of: 2) == "checked")
        }
    }

    @Test func aCancelledRequiredCheckWaits() throws {
        try Self.world { world in
            try world.pullRequest(1, ["one.txt": "1\n"])
            try world.add(1)
            world.state = ["ci": [world.heads[1]!: "cancelled"]]
            #expect(try world.runOnce().status == 3)
            #expect(try world.status(of: 1) == "queued")
        }
    }

    @Test func refusesACheckoutItDidNotMake() throws {
        try Self.world { world in
            try world.pullRequest(1, ["one.txt": "1\n"])
            try world.add(1)
            let result = try world.runOnce(["--checkout", world.clone.path])
            #expect(result.status == 1, "\(result.output)")
            #expect(result.output.contains("is not the checkout that merge-batch.py made"), "\(result.output)")
            #expect(try world.status(of: 1) == "queued")
        }
    }

    @Test func runsTheRegressionsOnGitHubOnATemporaryBranch() throws {
        try Self.world { world in
            try world.pullRequest(1, ["one.txt": "1\n", "regress": ""])
            try world.pullRequest(2, ["two.txt": "2\n"])
            try world.add(1, 2)
            let result = try world.runOnce()
            #expect(result.status == 0, "\(result.output)")
            let dispatch = try #require(world.calls("gh").first { $0.starts(with: ["gh", "workflow", "run"]) })
            #expect(dispatch.contains("regressions.yml"))
            let branch = try #require(dispatch.last)
            #expect(branch.hasPrefix("merge-batch/"))
            let watch = try #require(world.calls("watch-regressions.py").only)
            #expect(watch[1] == "77" && watch.contains("--retry-unassigned"))
            #expect(world.merges == ["1", "2"])
            #expect(world.comments.allSatisfy { $0.body.contains("regressions on GitHub: passed") })
            // The temporary branch is gone
            let left = try world.git(world.origin, ["for-each-ref", "refs/heads/merge-batch"])
            #expect(left.isEmpty, "\(left)")
        }
    }

    @Test func aFailureOfTheRegressionsSplitsButAMissingRunnerStops() throws {
        try Self.world { world in
            try world.pullRequest(1, ["one.txt": "1\n", "regress": ""])
            try world.add(1)
            world.state = ["regressions": "no-runner"]
            let stopped = try world.runOnce()
            #expect(stopped.status == 1, "\(stopped.output)")
            #expect(world.merges.isEmpty)
            #expect(try world.status(of: 1) == "queued")
            world.state = ["regressions": "failed"]
            #expect(try world.runOnce().status == 0)
            #expect(world.merges.isEmpty)
            #expect(try world.status(of: 1) == "failed")
        }
    }

    /// A change to the workflow of the regressions is checked alone, with the regressions on this Mac.
    @Test func runsTheRegressionsLocallyForAChangeToTheirWorkflow() throws {
        try Self.world { world in
            try world.pullRequest(1, ["scripts/regression-batches.py": "x = 1\n", "regress": ""])
            try world.add(1)
            let result = try world.runOnce()
            #expect(result.status == 0, "\(result.output)")
            #expect(world.checkRuns.only?.last == "regressions", "\(world.checkRuns)")
            #expect(world.calls("gh").allSatisfy { !$0.starts(with: ["gh", "workflow", "run"]) })
            #expect(world.merges.isEmpty)
            #expect(try world.status(of: 1) == "checked")
        }
    }

    @Test func addingAgainMovesToTheEndAndAShortHeadIsRefused() throws {
        try Self.world { world in
            try world.pullRequest(1, ["one.txt": "1\n"])
            try world.pullRequest(2, ["two.txt": "2\n"])
            try world.add(1, 2, 1)
            let status = try world.batch(["status", "--json"])
            let entries = try #require((try JSONSerialization.jsonObject(with: Data(status.output.utf8))
                                        as? [String: Any])?["entries"] as? [[String: Any]])
            #expect(entries.filter { $0["status"] as? String == "queued" }.map { $0["pr"] as? Int } == [2, 1])
            #expect(try world.batch(["add", "3", "--head", "abc"]).status == 2)
            // GitHub does not know #9
            #expect(try world.batch(["add", "9", "--head", world.heads[1]!]).status == 1)
            #expect(try world.batch(["remove", "2"]).status == 0)
            #expect(try world.status(of: 2) == "dropped")
        }
    }
}
