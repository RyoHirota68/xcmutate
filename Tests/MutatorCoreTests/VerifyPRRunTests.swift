import Foundation
import Testing

/// scripts/verify-pr.py --run runs the missing checks of a plan in a clean checkout of the head, in one slot of
/// scripts/heavy-slot.py, and plans again with the results that scripts/run-checks.py wrote. GitHub is the fake `gh` of
/// VerifyPRTests; the checkout is a new repository whose scripts/run-checks.py is a fake that records its arguments and
/// writes results as the real one does.
@Suite struct VerifyPRRunTests {
    static let fakeRunChecks = #"""
    #!/usr/bin/python3
    # A fake of scripts/run-checks.py, which accepts "--results" and "swift-test"
    import json, os, subprocess, sys
    args = sys.argv[1:]
    held = os.path.isdir(os.environ["XCMUTATE_HEAVY_LOCK"])
    with open(os.environ["FAKE_RUN_LOG"], "a") as log:
        log.write(json.dumps({"args": args, "slot": held, "cwd": os.getcwd()}) + "\n")
    results = args[args.index("--results") + 1]
    rest = args[args.index("--results") + 2:]
    if rest[:1] == ["--base"]:
        rest = rest[2:]
    commit = subprocess.run(["git", "rev-parse", "HEAD"], capture_output=True, text=True).stdout.strip()
    failing = os.environ.get("FAKE_RUN_FAIL", "").split()
    try:
        data = json.load(open(results))
    except (OSError, ValueError):
        data = {"results": []}
    for name in rest:
        entry = {"check": name, "commit": commit, "clean": True,
                 "result": "failed" if name in failing else "passed", "line": f"{name}: fake"}
        if name == "swift-test":
            entry.update({"platform": "macOS", "full": True, "tests": 1034})
        data["results"].append(entry)
    os.makedirs(os.path.dirname(results), exist_ok=True)
    json.dump(data, open(results, "w"))
    sys.exit(1 if any(name in failing for name in rest) else 0)
    """#

    struct Checkout {
        let directory: URL
        let commits: [String]
        var results: URL { directory.appendingPathComponent(".build/checks/results.json") }
        /// The arguments of a call of run-checks.py, with the path of the results file as `RESULTS`: the script
        /// gives it from the real path of the checkout (/private/var for /var on macOS)
        func arguments(_ call: [String: Any]?) -> [String]? {
            (call?["args"] as? [String])?.map {
                $0.hasSuffix("/checkout/.build/checks/results.json")
                    && URL(fileURLWithPath: $0).resolvingSymlinksInPath().path == results.resolvingSymlinksInPath().path
                    ? "RESULTS" : $0
            }
        }
    }

    static func git(_ directory: URL, _ arguments: [String]) throws -> String {
        let result = try #require(runProcess("/usr/bin/env", ["git", "-C", directory.path] + arguments))
        #expect(result.status == 0, "git \(arguments): \(result.output)")
        return result.output.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// A repository with the fake run-checks.py, `.build/` ignored, and two commits; it is left at the last one.
    /// `knowsSwiftTest: false` gives a run-checks.py from before swift-test.
    static func makeCheckout(in directory: URL, knowsSwiftTest: Bool = true) throws -> Checkout {
        let checkout = directory.appendingPathComponent("checkout")
        try FileManager.default.createDirectory(at: checkout.appendingPathComponent("scripts"),
                                                withIntermediateDirectories: true)
        try writeExecutable(knowsSwiftTest ? fakeRunChecks
                            : fakeRunChecks.replacingOccurrences(of: "\"swift-test\"", with: "'unknown'"),
                            to: checkout.appendingPathComponent("scripts/run-checks.py"))
        try ".build/\n".write(to: checkout.appendingPathComponent(".gitignore"), atomically: true, encoding: .utf8)
        _ = try git(checkout, ["init", "-q"])
        var commits: [String] = []
        for message in ["first", "second"] {
            _ = try git(checkout, ["add", "-A"])
            _ = try git(checkout, ["-c", "user.name=test", "-c", "user.email=test@example.invalid", "commit", "-q",
                                   "--allow-empty", "-m", message])
            commits.append(try git(checkout, ["rev-parse", "HEAD"]))
        }
        return Checkout(directory: checkout, commits: commits)
    }

    struct Run {
        let result: VerifyPRTests.Result
        let calls: [[String: Any]]
        let slotLog: String
        let slotLeft: Bool
        /// The plan printed at the end: the JSON object that starts at the beginning of a line after the messages
        var plan: [String: Any] {
            let output = result.output
            let start = output.hasPrefix("{") ? output.startIndex
                : output.range(of: "\n{\n", options: .backwards).map { output.index(after: $0.lowerBound) }
            guard let start else { return [:] }
            return (try? JSONSerialization.jsonObject(with: Data(output[start...].utf8)) as? [String: Any]) ?? [:]
        }
        func status(of id: String) -> String? {
            ((plan["items"] as? [[String: Any]]) ?? []).first { $0["id"] as? String == id }?["status"] as? String
        }
    }

    /// verify-pr.py --run against `responses` for the head `head`, in `checkout`.
    static func run(_ responses: [String: Any], head: String, checkout: Checkout, in directory: URL,
                    fail: String = "", options: [String] = [], heads: [String]? = nil) throws -> Run {
        let log = directory.appendingPathComponent("run-checks.log")
        let slot = directory.appendingPathComponent("slot")
        let result = try VerifyPRTests.plan(responses, heads: heads, options: options, head: head,
                                            mode: ["--run", "--checkout", checkout.directory.path], environment: [
                                                "FAKE_RUN_LOG": log.path, "FAKE_RUN_FAIL": fail,
                                                "XCMUTATE_HEAVY_LOCK": slot.path,
                                                "XCMUTATE_HEAVY_LOG": slot.path + ".log",
                                                "XCMUTATE_HEAVY_CONF": slot.path + ".conf",
                                                "XCMUTATE_HEAVY_SLOTS": "1", "XCMUTATE_HEAVY_TEST_LOAD": "0",
                                            ])
        let calls = ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n").compactMap {
            try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]
        }
        return Run(result: result, calls: calls,
                   slotLog: (try? String(contentsOfFile: slot.path + ".log", encoding: .utf8)) ?? "",
                   slotLeft: FileManager.default.fileExists(atPath: slot.path))
    }

    #if os(macOS)
    static let regressionsHere = true
    #else
    static let regressionsHere = false
    #endif

    static func responses(_ head: String, pr: [String: Any] = [:], selfMutationPassed: Bool = true) throws -> [String: Any] {
        // Self-mutation passed in a run of checks.yml on the head, so that only the fixture and the regressions run here
        try VerifyPRTests.responses(diff: "pr-292.diff", checkRuns: VerifyPRTests.linuxPassed
                                    + [VerifyPRTests.checkRun(3, "unit-tests", "completed", "success")],
                                    checks: selfMutationPassed ? [VerifyPRTests.workflowRun(71, "Checks of \(head): self-mutation",
                                                                                            sha: VerifyPRTests.baseSHA)] : [],
                                    pr: pr, extra: [
                                        // A fork's regressions are looked for on the branch of a maintainer
                                        "repos/owner/repo/actions/workflows/regressions.yml/runs?branch=regressions%2Fpr-5&per_page=50":
                                            ["workflow_runs": [] as [Any]],
                                    ], sourcesOnly: true, head: head)
    }

    /// The fixture check and the regressions that #292's change needs are missing: both run, one after the other in
    /// one call of run-checks.py that holds the slot, and the plan made after it counts their results for the head.
    @Test func runsTheMissingChecksInOneSlot() throws {
        try withTemporaryDirectory { directory in
            let checkout = try Self.makeCheckout(in: directory)
            let head = checkout.commits[1]
            let run = try Self.run(Self.responses(head), head: head, checkout: checkout, in: directory)
            #expect(run.result.status == 0, "\(run.result.output)")
            let expected = ["--results", "RESULTS", "fixture"] + (Self.regressionsHere ? ["regressions"] : [])
            #expect(run.calls.count == 1, "\(run.calls)")
            #expect(checkout.arguments(run.calls.first) == expected, "\(run.calls)")
            #expect(run.calls.first?["slot"] as? Bool == true, "the checks run while the slot is held")
            #expect((run.calls.first?["cwd"] as? String).map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path }
                    == checkout.directory.resolvingSymlinksInPath().path)
            #expect(run.slotLog.contains("\"event\": \"acquire\"") && run.slotLog.contains("\"event\": \"release\""),
                    "\(run.slotLog)")
            #expect(!run.slotLeft, "the slot is released")
            #expect(run.status(of: "run:fixture") == "passed", "\(run.result.output)")
            if Self.regressionsHere {
                #expect(run.status(of: "merge:regressions") == "passed")
                #expect(run.plan["status"] as? String == "complete", "\(run.result.output)")
            } else {
                #expect(run.status(of: "merge:regressions") == "missing")
                #expect(run.result.output.contains("needs a Mac"))
            }

            // Again: nothing is missing now, and nothing runs
            let again = try Self.run(Self.responses(head), head: head, checkout: checkout, in: directory)
            #expect(again.result.status == 0, "\(again.result.output)")
            #expect(again.calls.count == 1, "no second call of run-checks.py: \(again.calls)")
            #expect(again.result.output.contains("nothing to run"))
        }
    }

    /// A failed result at the head is not run again (a later pass would hide it); what is missing runs, and its
    /// failure makes the exit status 3 and the plan `attention`.
    /// With --audit-body, the plan printed after the run compares the description with the results of the run.
    @Test func thePlanAfterTheRunHasTheAudit() throws {
        try withTemporaryDirectory { directory in
            let checkout = try Self.makeCheckout(in: directory)
            let head = checkout.commits[1]
            let body = "## How it was checked\n\n- [x] `fixture` passed\n"
            let run = try Self.run(Self.responses(head, pr: ["body": body]), head: head, checkout: checkout,
                                   in: directory, options: ["--audit-body"])
            #expect(run.result.status == 0, "\(run.result.output)")
            let audit = try #require(run.plan["bodyAudit"] as? [String: Any], "\(run.result.output)")
            let findings = (audit["findings"] as? [[String: Any]]) ?? []
            #expect(findings.first { $0["item"] as? String == "run:fixture" }?["finding"] as? String == "supported",
                    "\(run.result.output)")
        }
    }

    @Test func aFailedCheckIsLeftAndANewFailureIsReported() throws {
        try withTemporaryDirectory { directory in
            let checkout = try Self.makeCheckout(in: directory)
            let head = checkout.commits[1]
            try FileManager.default.createDirectory(at: checkout.results.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            let earlier: [String: Any] = ["results": [["check": "fixture", "commit": head, "result": "failed",
                                                       "line": "47 of 48", "clean": true]]]
            try JSONSerialization.data(withJSONObject: earlier).write(to: checkout.results)
            let run = try Self.run(Self.responses(head), head: head, checkout: checkout, in: directory,
                                   fail: "regressions")
            #expect(run.status(of: "run:fixture") == "failed", "\(run.result.output)")
            #expect(run.result.output.contains("fixture: failed, not run again here"), "\(run.result.output)")
            if Self.regressionsHere {
                #expect(checkout.arguments(run.calls.first) == ["--results", "RESULTS", "regressions"], "\(run.calls)")
                #expect(run.result.status == 3, "\(run.result.output)")
                #expect(run.status(of: "merge:regressions") == "failed")
            } else {
                #expect(run.calls.isEmpty, "\(run.calls)")
            }
            #expect(run.plan["status"] as? String == "attention")
            #expect(!run.slotLeft)
        }
    }

    /// It runs nothing for a checkout that is not the head, or not clean, nor for a pull request from a fork or one
    /// that is blocked.
    @Test func refusesWhatItMustNotRun() throws {
        try withTemporaryDirectory { directory in
            let checkout = try Self.makeCheckout(in: directory)
            let head = checkout.commits[1]

            let elsewhere = try Self.run(Self.responses(checkout.commits[0]), head: checkout.commits[0],
                                         checkout: checkout, in: directory)
            #expect(elsewhere.result.status == 1 && elsewhere.result.output.contains("not at the head"),
                    "\(elsewhere.result.output)")

            try "x".write(to: checkout.directory.appendingPathComponent("untracked.swift"), atomically: true, encoding: .utf8)
            let dirty = try Self.run(Self.responses(head), head: head, checkout: checkout, in: directory)
            #expect(dirty.result.status == 1 && dirty.result.output.contains("uncommitted changes or untracked files"),
                    "\(dirty.result.output)")
            try FileManager.default.removeItem(at: checkout.directory.appendingPathComponent("untracked.swift"))

            let fork = try Self.run(Self.responses(head, pr: ["head": ["sha": head, "ref": "fix",
                                                                       "repo": ["full_name": "someone/repo"]]]),
                                    head: head, checkout: checkout, in: directory)
            #expect(fork.result.status == 1 && fork.result.output.contains("comes from a fork"), "\(fork.result.output)")

            let draft = try Self.run(Self.responses(head, pr: ["draft": true]), head: head, checkout: checkout,
                                     in: directory)
            #expect(draft.result.status == 1 && draft.result.output.contains("it is a draft"), "\(draft.result.output)")

            let moved = try Self.run(Self.responses(checkout.commits[0]), head: head, checkout: checkout, in: directory)
            #expect(moved.result.status == 1, "\(moved.result.output)")
            #expect(moved.plan["status"] as? String == "head-changed", "\(moved.result.output)")

            for refused in [elsewhere, dirty, fork, draft, moved] {
                #expect(refused.calls.isEmpty, "run-checks.py was not started: \(refused.calls)")
                #expect(!refused.slotLeft && !refused.slotLog.contains("\"event\": \"request\""), "no slot was taken")
            }
        }
    }

    /// A local result made from a checkout that was not clean is not evidence for the head.
    @Test func aResultFromACheckoutThatWasNotCleanIsStale() throws {
        let result = try VerifyPRTests.plan(
            VerifyPRTests.responses(diff: "pr-292.diff", checkRuns: VerifyPRTests.linuxPassed, sourcesOnly: true),
            local: [["check": "fixture", "commit": VerifyPRTests.head, "result": "passed", "clean": false]])
        #expect(result.status(of: "run:fixture") == "stale", "\(result.output)")
        #expect(result.output.contains("was not clean"))
    }

    /// run-checks.py writes each result in the shape that verify-pr.py --local reads, replacing an earlier one for the
    /// same check and commit and keeping those for other commits; a file it cannot read is replaced.
    @Test func runChecksRecordsResultsForVerifyPR() throws {
        try withTemporaryDirectory { directory in
            let file = directory.appendingPathComponent("checks/results.json")
            let result = try #require(runProcess("/usr/bin/python3", ["-c", """
                import importlib.util, json, sys
                spec = importlib.util.spec_from_file_location("run_checks", sys.argv[1])
                module = importlib.util.module_from_spec(spec); spec.loader.exec_module(module)
                path = sys.argv[2]
                module.record_result(path, {"check": "fixture", "commit": "a" * 40, "result": "failed", "line": "x"})
                module.record_result(path, {"check": "fixture", "commit": "b" * 40, "result": "passed", "line": "y"})
                module.record_result(path, {"check": "fixture", "commit": "a" * 40, "result": "passed", "line": "z"})
                print(json.dumps(json.load(open(path))))
                open(path, "w").write("not json")
                module.record_result(path, {"check": "init", "commit": "a" * 40, "result": "passed", "line": ""})
                print(json.dumps(json.load(open(path))))
                """, repositoryRoot.appendingPathComponent("scripts/run-checks.py").path, file.path]))
            #expect(result.status == 0, "\(result.output)")
            let lines = result.output.split(separator: "\n").map(String.init)
            let first = try #require(JSONSerialization.jsonObject(with: Data(lines[0].utf8)) as? [String: [[String: String]]])
            #expect(first["results"]?.map { "\($0["commit"]!.prefix(1)) \($0["result"]!)" } == ["b passed", "a passed"])
            let second = try #require(JSONSerialization.jsonObject(with: Data(lines[1].utf8)) as? [String: [[String: String]]])
            #expect(second["results"]?.map { $0["check"]! } == ["init"])
        }
        // The regressions run on a Mac only: not in a plan of checks.yml
        let planned = try #require(runProcess("/usr/bin/python3", [
            repositoryRoot.appendingPathComponent("scripts/run-checks.py").path, "--plan", "1", "regressions"]))
        #expect(planned.status == 64 && planned.output.contains("on a Mac only"), "\(planned.output)")
    }

    // MARK: swift test on macOS (the item macos-unit-tests)

    static let notAcquired = [["message": "The job was not acquired by Runner of type hosted even after multiple attempts"]]

    /// A document only, so that nothing but the unit tests could run; `unitTests` are the check runs of unit-tests.
    static func unitTestResponses(_ head: String, unitTests: [[String: Any]], pr: [String: Any] = [:]) throws
        -> [String: Any] {
        try VerifyPRTests.responses(diff: "docs-only.diff", checkRuns: VerifyPRTests.linuxPassed + unitTests, pr: pr,
                                    extra: ["repos/owner/repo/check-runs/3/annotations": notAcquired,
                                            "repos/owner/repo/actions/workflows/regressions.yml/runs?branch=regressions%2Fpr-5&per_page=50":
                                                ["workflow_runs": [] as [Any]]], head: head)
    }

    static func writeResults(_ checkout: Checkout, _ entries: [[String: Any]]) throws {
        try FileManager.default.createDirectory(at: checkout.results.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: ["results": entries]).write(to: checkout.results)
    }

    static func unitTests(_ run: Run) -> [String: Any] { run.plan["macosUnitTests"] as? [String: Any] ?? [:] }

    /// No runner took unit-tests: on a Mac it runs swift-test in the slot, and the plan after it counts the local
    /// result while still giving GitHub's conclusion apart. Elsewhere it leaves it for a Mac.
    @Test func runsSwiftTestWhenNoRunnerTookUnitTests() throws {
        try withTemporaryDirectory { directory in
            let checkout = try Self.makeCheckout(in: directory)
            let head = checkout.commits[1]
            let responses = try Self.unitTestResponses(head, unitTests: [
                VerifyPRTests.checkRun(3, "unit-tests", "completed", "cancelled", annotations: 1)])
            let run = try Self.run(responses, head: head, checkout: checkout, in: directory)
            #expect(run.result.status == 0, "\(run.result.output)")
            let unitTests = Self.unitTests(run)
            #expect((unitTests["github"] as? [String: Any])?["status"] as? String == "not-run", "\(unitTests)")
            #expect(unitTests["sha"] as? String == head)
            if Self.regressionsHere {
                #expect(checkout.arguments(run.calls.only) == ["--results", "RESULTS", "swift-test"], "\(run.calls)")
                #expect(run.calls.first?["slot"] as? Bool == true)
                #expect(run.status(of: "macos-unit-tests") == "passed", "\(run.result.output)")
                let local = unitTests["local"] as? [String: Any]
                #expect(local?["origin"] as? String == "local macOS" && local?["outcome"] as? String == "passed"
                        && local?["tests"] as? Int == 1034, "\(unitTests)")
                let line = unitTests["line"] as? String ?? ""
                #expect(line.contains(head) && line.contains("passed on a local Mac, 1034 tests")
                        && line.contains("GitHub `unit-tests`: not-run"), "\(line)")
            } else {
                #expect(run.calls.isEmpty, "\(run.calls)")
                #expect(run.status(of: "macos-unit-tests") == "not-run")
                #expect(run.result.output.contains("swift-test: the evidence of the macOS job unit-tests needs a Mac"))
                #expect(unitTests["local"] is NSNull, "\(unitTests)")
            }
            #expect(!run.slotLeft, "the slot is released")
        }
    }

    /// A clean pass of the head made before the push is used as it is; one of an older commit (before a rebase) or
    /// of a checkout that was not clean, or of part of the tests, is not, and swift-test runs again.
    @Test func reusesOnlyAValidResultOfTheHead() throws {
        try withTemporaryDirectory { directory in
            let checkout = try Self.makeCheckout(in: directory)
            let head = checkout.commits[1]
            let responses = try Self.unitTestResponses(head, unitTests: [])
            try Self.writeResults(checkout, [["check": "swift-test", "commit": head, "result": "passed", "clean": true,
                                              "platform": "macOS", "full": true, "tests": 990, "line": "990 tests"]])
            let reused = try Self.run(responses, head: head, checkout: checkout, in: directory)
            #expect(reused.result.status == 0, "\(reused.result.output)")
            #expect(reused.calls.isEmpty, "\(reused.calls)")
            #expect(reused.result.output.contains("nothing to run"))
            #expect(reused.status(of: "macos-unit-tests") == "passed", "\(reused.result.output)")
            #expect(((Self.unitTests(reused)["local"] as? [String: Any])?["tests"] as? Int) == 990)

            for (label, entry) in [
                ("an older commit", ["check": "swift-test", "commit": checkout.commits[0], "result": "passed",
                                     "clean": true] as [String: Any]),
                ("a checkout that was not clean", ["check": "swift-test", "commit": head, "result": "passed",
                                                   "clean": false]),
                ("part of the tests", ["check": "swift-test", "commit": head, "result": "passed", "clean": true,
                                       "full": false]),
                ("an interrupted run", ["check": "swift-test", "commit": head, "result": "interrupted", "clean": true]),
            ] {
                try Self.writeResults(checkout, [entry])
                try? FileManager.default.removeItem(at: directory.appendingPathComponent("run-checks.log"))
                let run = try Self.run(responses, head: head, checkout: checkout, in: directory)
                if Self.regressionsHere {
                    #expect(checkout.arguments(run.calls.only) == ["--results", "RESULTS", "swift-test"],
                            "\(label): \(run.calls)")
                    #expect(run.status(of: "macos-unit-tests") == "passed", "\(label): \(run.result.output)")
                } else {
                    #expect(run.calls.isEmpty, "\(label)")
                    #expect(["stale", "missing"].contains(run.status(of: "macos-unit-tests") ?? ""), "\(label)")
                }
            }
        }
    }

    /// A unit-tests job that runs, failed, timed out or was cancelled after it started (or for no stated reason) is
    /// left as it is: swift-test does not run, and a local pass of the head does not change the item.
    @Test func leavesAUnitTestsJobThatRanOrRuns() throws {
        try withTemporaryDirectory { directory in
            let checkout = try Self.makeCheckout(in: directory)
            let head = checkout.commits[1]
            for (label, job, expected) in [
                ("pending", VerifyPRTests.checkRun(3, "unit-tests", "in_progress"), "pending"),
                ("failed", VerifyPRTests.checkRun(3, "unit-tests", "completed", "failure"), "failed"),
                ("timed out", VerifyPRTests.checkRun(3, "unit-tests", "completed", "timed_out"), "failed"),
                ("cancelled", VerifyPRTests.checkRun(3, "unit-tests", "completed", "cancelled"), "cancelled"),
            ] {
                for local in [[[String: Any]](), [["check": "swift-test", "commit": head, "result": "passed",
                                                    "clean": true, "full": true, "platform": "macOS", "tests": 5]]] {
                    try Self.writeResults(checkout, local)
                    let run = try Self.run(Self.unitTestResponses(head, unitTests: [job]), head: head,
                                           checkout: checkout, in: directory)
                    #expect(run.calls.isEmpty, "\(label): \(run.calls)")
                    #expect(run.status(of: "macos-unit-tests") == expected, "\(label): \(run.result.output)")
                    #expect(run.result.output.contains("swift-test: unit-tests is \(expected), not run here"),
                            "\(label): \(run.result.output)")
                    #expect((Self.unitTests(run)["github"] as? [String: Any])?["status"] as? String == expected)
                    #expect(run.plan["status"] as? String != "complete", "\(label)")
                }
            }
        }
    }

    /// The head of the pull request moved while --run waited for its slot: nothing runs, the slot is released.
    @Test func runsNothingWhenTheHeadChangedWhileQueued() throws {
        try withTemporaryDirectory { directory in
            let checkout = try Self.makeCheckout(in: directory)
            let head = checkout.commits[1]
            // The plan reads the pull request twice; the third read is the one after the slot was taken
            let run = try Self.run(Self.responses(head), head: head, checkout: checkout, in: directory,
                                   heads: [head, head, VerifyPRTests.other])
            #expect(run.result.status == 1, "\(run.result.output)")
            #expect(run.result.output.contains("read after the wait for a slot"), "\(run.result.output)")
            #expect(run.calls.isEmpty, "\(run.calls)")
            #expect(run.slotLog.contains("\"event\": \"acquire\"") && run.slotLog.contains("\"event\": \"release\""),
                    "\(run.slotLog)")
            #expect(!run.slotLeft)
        }
    }

    /// A fork's pull request runs nothing, swift-test included.
    @Test func runsNoSwiftTestForAFork() throws {
        try withTemporaryDirectory { directory in
            let checkout = try Self.makeCheckout(in: directory)
            let head = checkout.commits[1]
            let run = try Self.run(Self.unitTestResponses(head, unitTests: [], pr: [
                "head": ["sha": head, "ref": "fix", "repo": ["full_name": "someone/repo"]]]),
                                   head: head, checkout: checkout, in: directory)
            #expect(run.result.status == 1 && run.result.output.contains("comes from a fork"), "\(run.result.output)")
            #expect(run.calls.isEmpty && !run.slotLeft)
        }
    }

    /// A checkout whose run-checks.py records no "since" for self-mutation: its result could never count, so it is left
    /// with the reason, and the other checks run.
    @Test func leavesSelfMutationToARunChecksWithoutSince() throws {
        try withTemporaryDirectory { directory in
            let checkout = try Self.makeCheckout(in: directory)
            let head = checkout.commits[1]
            let run = try Self.run(Self.responses(head, selfMutationPassed: false), head: head, checkout: checkout,
                                   in: directory)
            #expect(run.calls.count == 1, "\(run.calls)")
            #expect(checkout.arguments(run.calls.first)?.contains("fixture") == true, "\(run.calls)")
            #expect(checkout.arguments(run.calls.first)?.contains("self-mutation") == false, "\(run.calls)")
            #expect(run.result.output.contains("does not record the commit it compared with: rebase the branch on origin/main"),
                    "\(run.result.output)")
        }
    }

    /// A checkout whose run-checks.py predates swift-test: it is left with the reason, and nothing else is stopped.
    @Test func leavesSwiftTestToAnOlderRunChecks() throws {
        try withTemporaryDirectory { directory in
            let checkout = try Self.makeCheckout(in: directory, knowsSwiftTest: false)
            let head = checkout.commits[1]
            let run = try Self.run(Self.unitTestResponses(head, unitTests: []), head: head, checkout: checkout,
                                   in: directory)
            #expect(run.calls.isEmpty, "\(run.calls)")
            #expect(run.status(of: "macos-unit-tests") == "missing")
            if Self.regressionsHere {
                #expect(run.result.output.contains("cannot run it: rebase the branch on origin/main"),
                        "\(run.result.output)")
            }
        }
    }
}
