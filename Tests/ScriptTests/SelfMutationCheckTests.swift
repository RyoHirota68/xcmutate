import Foundation
import Testing

/// Whether `repositoryRoot` is the top of a git work tree (not a copy below another repository, or outside one).
func repositoryIsAGitWorkTree() -> Bool {
    guard let top = runProcess("/usr/bin/git", ["-C", repositoryRoot.path, "rev-parse", "--show-toplevel"]),
          top.status == 0 else { return false }
    return URL(fileURLWithPath: top.output.trimmingCharacters(in: .whitespacesAndNewlines)).resolvingSymlinksInPath().path
        == repositoryRoot.resolvingSymlinksInPath().path
}

/// scripts/self-mutation.sh records what a run was given and continues it with --resume; scripts/run-checks.py judges
/// the result, and counts a run that was cut short as unfinished, whatever its exit code. A fake `xcmutate` stands in
/// for the tool: it writes the report that the test gives and ends with the test's exit code. The scripts read HEAD,
/// so the suite needs the repository; a copy outside git (the work copy of a run of the tool) skips it.
@Suite(.enabled(if: repositoryIsAGitWorkTree())) struct SelfMutationCheckTests {
    /// What the scripts read from the environment, cleared: a run of the check sets them for the tool's tests too.
    static let clean = ["SELF_MUTATION_NOTE": "", "SELF_MUTATION_CHECK_BASE": "", "SELF_MUTATION_BUILT_FROM": "",
                        "SELF_MUTATION_BASE": ""]

    static let script = repositoryRoot.appendingPathComponent("scripts/self-mutation.sh").path
    static let runChecks = repositoryRoot.appendingPathComponent("scripts/run-checks.py").path

    /// Writes FAKE_REPORT (when set) to the path of `--report json:…`, records its arguments, one call per line in
    /// FAKE_CALLS, and exits with FAKE_STATUS. With FAKE_WAIT (a path, where it writes its PID), it waits for SIGTERM
    /// first and then exits with 130.
    static let fakeTool = #"""
    #!/usr/bin/python3
    import json, os, shutil, signal, sys, time
    args = sys.argv[1:]
    report = os.environ.get("FAKE_REPORT")
    def finish(status):
        for a in args:
            if a.startswith("json:") and report:
                shutil.copy(report, a[len("json:"):])
        sys.exit(status)
    signal.signal(signal.SIGTERM, lambda *_: finish(130))
    if os.environ.get("FAKE_WAIT"):
        with open(os.environ["FAKE_WAIT"], "w") as f:
            f.write(str(os.getpid()))
    with open(os.environ["FAKE_CALLS"], "a") as f:
        f.write(json.dumps(args) + "\n")
    if os.environ.get("FAKE_WAIT"):
        time.sleep(60)
        finish(99)
    if args[:1] == ["plan"] and os.environ.get("FAKE_PLAN_HOOK"):
        import subprocess
        subprocess.run(os.environ["FAKE_PLAN_HOOK"], shell=True, check=True)
    if args[:1] == ["plan"] and os.environ.get("FAKE_PLAN"):
        with open(os.environ["FAKE_PLAN"]) as f:
            sys.stdout.write(f.read())
    finish(int(os.environ.get("FAKE_STATUS", "0")))
    """#

    static var head: String {
        get throws {
            let result = try #require(runProcess("/usr/bin/git", ["-C", repositoryRoot.path, "rev-parse", "HEAD"]))
            return result.output.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    static func result(_ status: String, _ number: Int) -> [String: Any] {
        ["status": status, "mutant": ["key": "Sources/A.swift::f()::op::\(number)"]]
    }

    /// A report of the tool at `commit` (HEAD by default) with these results and fields.
    static func report(_ statuses: [String], commit: String? = nil, _ fields: [String: Any] = [:]) throws -> [String: Any] {
        ["results": statuses.enumerated().map { result($0.element, $0.offset) }, "commit": ["sha": try commit ?? head],
         "interrupted": false, "pendingKeys": [String]()].merging(fields) { $1 }
    }

    static func write(_ object: [String: Any], to url: URL) throws {
        try JSONSerialization.data(withJSONObject: object).write(to: url)
    }

    struct Run {
        let status: Int32
        let output: String
        let calls: [[String]]
    }

    /// Runs scripts/self-mutation.sh with the fake tool, its output in `out`.
    static func selfMutation(_ arguments: [String], out: URL, report: [String: Any]?, status: Int32 = 0,
                             environment extra: [String: String] = [:]) throws -> Run {
        let fake = out.appendingPathComponent("fake-xcmutate")
        if !FileManager.default.fileExists(atPath: fake.path) {
            try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
            try writeExecutable(fakeTool, to: fake)
        }
        let calls = out.appendingPathComponent("calls.jsonl")
        try? FileManager.default.removeItem(at: calls)
        var environment = clean.merging(["XCMUTATE_BIN": fake.path, "SELF_MUTATION_OUT": out.path, "FAKE_CALLS": calls.path,
                                         "FAKE_STATUS": "\(status)", "FAKE_REPORT": "", "FAKE_WAIT": ""]) { $1 }
            .merging(extra) { $1 }
        if let report {
            let path = out.appendingPathComponent("fake-report.json")
            try write(report, to: path)
            environment["FAKE_REPORT"] = path.path
        }
        let result = try #require(runProcess("/bin/bash", [script] + arguments, environment: environment))
        let lines = ((try? String(contentsOf: calls, encoding: .utf8)) ?? "").split(separator: "\n")
        return Run(status: result.status, output: result.output, calls: lines.compactMap {
            try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String]
        })
    }

    static func judge(_ out: URL) throws -> (status: Int32, output: String) {
        try #require(runProcess("/usr/bin/python3", [runChecks, "--judge-self-mutation", out.path]))
    }

    /// self_mutation_in_use() of scripts/run-checks.py for the directory `out`.
    static func inUse(_ out: URL) throws -> String {
        let code = """
        import importlib.util, os, sys
        os.environ["SELF_MUTATION_OUT"] = sys.argv[2]
        spec = importlib.util.spec_from_file_location("run_checks", sys.argv[1])
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        print(module.self_mutation_in_use())
        """
        let result = try #require(runProcess("/usr/bin/python3", ["-I", "-c", code, runChecks, out.path]))
        return result.output.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func record(_ out: URL) throws -> [String: Any] {
        let data = try Data(contentsOf: out.appendingPathComponent("selection.json"))
        return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    /// A run of chosen mutants appends its selection and the result of each mutant to only-runs.jsonl, which the next
    /// run does not remove (#542); a run of the whole diff does not.
    @Test func keepsEveryRunOfChosenMutantsInALog() throws {
        try withTemporaryDirectory { out in
            let recordScript = repositoryRoot.appendingPathComponent("scripts/self-mutation-record.py").path
            let selection = out.appendingPathComponent("selection.json").path
            let report = out.appendingPathComponent("report.json")
            func run(_ arguments: [String], status: String) throws {
                let started = try #require(runProcess("/usr/bin/python3", [recordScript, selection, report.path, "start"] + arguments))
                #expect(started.status == 0, "\(started.output)")
                try JSONSerialization.data(withJSONObject: [
                    "commit": ["sha": try Self.head, "dirty": false], "interrupted": false, "results": [
                        ["status": status, "mutant": ["key": "Sources/A.swift::f()::op::1", "file": "A.swift"],
                         "killedBy": ["T/t()"]]]]).write(to: report)
                let finished = try #require(runProcess("/usr/bin/python3", [recordScript, selection, report.path, "finish", "0"]))
                #expect(finished.status == 0, "\(finished.output)")
            }
            try run(["--only", "Sources/A.swift::f()::op::1"], status: "Survived")
            try run(["--only=Sources/A.swift::f()::op::1"], status: "Killed")
            try run(["--since", "HEAD"], status: "Killed")
            let lines = try String(contentsOf: out.appendingPathComponent("only-runs.jsonl"), encoding: .utf8)
                .split(separator: "\n").map { try #require(JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]) }
            #expect(lines.count == 2)
            let statuses = lines.compactMap { (($0["report"] as? [String: Any])?["results"] as? [[String: Any]])?.first?["status"] as? String }
            #expect(statuses == ["Survived", "Killed"])
            #expect((lines.first?["selection"] as? [String: Any])?["exitStatus"] as? Int == 0)
            #expect((((lines.first?["report"] as? [String: Any])?["results"] as? [[String: Any]])?.first?["mutant"] as? [String: Any])?["file"] == nil)
        }
    }

    /// --plan runs `xcmutate plan` with the options that the run would get, writes no report and leaves selection.json,
    /// and appends the keys of the plan, HEAD and the commit of --since to plans.jsonl (#558).
    @Test func plansTheRunAndKeepsTheKeysOfItsMutants() throws {
        try withTemporaryDirectory { out in
            let key = "Sources/A.swift::f()::op::1"
            let plan = out.appendingPathComponent("fake-plan.json")
            try Self.write(["status": "ready", "tool": ["name": "xcmutate", "version": "0"],
                       "mutants": ["selectedKeys": [key], "candidates": 1, "selected": 1], "files": ["skipped": [String: String]()]],
                      to: plan)
            let run = try Self.selfMutation(["--plan", "--since", "HEAD"], out: out, report: nil,
                                            environment: ["FAKE_PLAN": plan.path])
            #expect(run.status == 0, "\(run.output)")
            let call = try #require(run.calls.first)
            #expect(run.calls.count == 1 && call.first == "plan", "\(run.calls)")
            for option in ["--root", "--package", "--scheme", "--destination", "--shared-process", "--select-tests", "--skip-testing",
                           "--work-dir", "--format", "--since"] {
                #expect(call.contains(option), "\(option): \(call)")
            }
            #expect(!call.contains { $0.hasPrefix("json:") || $0 == "--report" || $0 == "--reporter" }, "\(call)")
            #expect(!FileManager.default.fileExists(atPath: out.appendingPathComponent("selection.json").path))
            let lines = try String(contentsOf: out.appendingPathComponent("plans.jsonl"), encoding: .utf8).split(separator: "\n")
            let first = try #require(lines.first)
            let entry = try #require(try JSONSerialization.jsonObject(with: Data(first.utf8)) as? [String: Any])
            let head = try Self.head
            #expect(lines.count == 1)
            #expect(entry["keys"] as? [String] == [key] && entry["status"] as? String == "ready" && entry["exitStatus"] as? Int == 0)
            #expect(entry["head"] as? String == head && entry["sinceCommit"] as? String == head)
            #expect(entry["arguments"] as? [String] == ["--since", "HEAD"])
            // The fake tool is no build of HEAD
            #expect(entry["builtFromHead"] as? Bool == false)
            // --plan plans a new run: no --resume
            let resumed = try Self.selfMutation(["--plan", "--resume"], out: out, report: nil)
            #expect(resumed.status == 64 && resumed.calls.isEmpty, "\(resumed.output)")

            // SELF_MUTATION_TREE plans in another worktree, whose own scripts may have no --plan: HEAD, the commit of
            // --since and whether the tree is clean are that worktree's, and nothing is written into it
            // (its own script gives the run the same options, as the probe of the worktree's script checks)
            let tree = out.appendingPathComponent("tree")
            let scripts = tree.appendingPathComponent("scripts")
            try FileManager.default.createDirectory(at: scripts, withIntermediateDirectories: true)
            for name in ["self-mutation.sh", "self-mutation-record.py"] {
                try FileManager.default.copyItem(at: repositoryRoot.appendingPathComponent("scripts/\(name)"),
                                                 to: scripts.appendingPathComponent(name))
            }
            func commit(_ message: String) throws {
                for arguments in [["add", "-A"], ["-c", "user.name=t", "-c", "user.email=t@example.invalid", "commit", "-q",
                                                  "-m", message]] {
                    let done = try #require(runProcess("/usr/bin/git", ["-C", tree.path] + arguments))
                    #expect(done.status == 0, "\(done.output)")
                }
            }
            #expect(try #require(runProcess("/usr/bin/git", ["-C", tree.path, "init", "-q"])).status == 0)
            try ".build/\n".write(to: tree.appendingPathComponent(".gitignore"), atomically: true, encoding: .utf8)
            try commit("head")
            let treeHead = try #require(runProcess("/usr/bin/git", ["-C", tree.path, "rev-parse", "HEAD"]))
                .output.trimmingCharacters(in: .whitespacesAndNewlines)
            let elsewhere = out.appendingPathComponent("elsewhere")
            let planned = try Self.selfMutation(["--plan", "--since", "HEAD"], out: elsewhere, report: nil,
                                                environment: ["FAKE_PLAN": plan.path, "SELF_MUTATION_TREE": tree.path])
            #expect(planned.status == 0, "\(planned.output)")
            let other = try String(contentsOf: elsewhere.appendingPathComponent("plans.jsonl"), encoding: .utf8)
            let otherEntry = try #require(try JSONSerialization.jsonObject(with: Data(other.utf8)) as? [String: Any])
            #expect(otherEntry["head"] as? String == treeHead && otherEntry["sinceCommit"] as? String == treeHead)
            #expect(otherEntry["dirty"] as? Bool == false && otherEntry["runOptionsOf"] as? String == "head", "\(otherEntry)")
            // A HEAD that moved during the build or the plan makes the record no record of a clean tree at HEAD
            let moved = try Self.selfMutation(["--plan", "--since", "HEAD"], out: elsewhere, report: nil,
                                              environment: ["FAKE_PLAN": plan.path, "SELF_MUTATION_TREE": tree.path,
                                                            "FAKE_PLAN_HOOK": "git -c user.name=t -c user.email=t@example.invalid"
                                                                + " commit -q --allow-empty -m moved"])
            #expect(moved.status == 0, "\(moved.output)")
            let movedLine = try #require(try String(contentsOf: elsewhere.appendingPathComponent("plans.jsonl"), encoding: .utf8)
                .split(separator: "\n").last)
            let movedEntry = try #require(try JSONSerialization.jsonObject(with: Data(movedLine.utf8)) as? [String: Any])
            #expect(movedEntry["dirty"] is NSNull, "\(movedEntry)")
            // ... but not when the worktree's own script runs with other options than this one's plan would get
            let own = scripts.appendingPathComponent("self-mutation.sh")
            try String(contentsOf: own, encoding: .utf8).replacingOccurrences(of: "platform=macOS", with: "platform=iOS")
                .write(to: own, atomically: true, encoding: .utf8)
            try commit("another destination")
            let refused = try Self.selfMutation(["--plan", "--since", "HEAD"], out: elsewhere, report: nil,
                                                environment: ["FAKE_PLAN": plan.path, "SELF_MUTATION_TREE": tree.path])
            #expect(refused.status == 65 && refused.calls.isEmpty, "\(refused.output)")
            #expect(refused.output.contains("runs with other options"), "\(refused.output)")
            // ... and only for --plan
            let notPlanned = try Self.selfMutation(["--since", "HEAD"], out: elsewhere, report: nil,
                                                   environment: ["SELF_MUTATION_TREE": tree.path])
            #expect(notPlanned.status == 64 && notPlanned.calls.isEmpty, "\(notPlanned.output)")
        }
    }

    /// A run cut short, then continued with --resume: the second call has the arguments of the first, with --resume,
    /// and only the complete report passes.
    @Test func resumesTheRecordedSelectionAndOnlyTheWholeRunPasses() throws {
        try withTemporaryDirectory { out in
            let interrupted = try Self.report(["Killed"], ["interrupted": true, "pendingKeys": ["k1", "k2"]])
            let first = try Self.selfMutation(["--since", "HEAD", "Sources/MutatorCore/DiffFilter.swift"], out: out,
                                              report: interrupted, status: 130)
            #expect(first.status == 130, "\(first.output)")
            let record = try Self.record(out)
            // The fake tool is given as XCMUTATE_BIN without the check: not a build of HEAD
            #expect(record["builtFromHead"] as? Bool == false)
            // Given with the commit it was built from (as run-checks.py gives its build), it is one when that is HEAD
            let recordScript = repositoryRoot.appendingPathComponent("scripts/self-mutation-record.py").path
            for (built, expected) in [(try Self.head, true), (String(repeating: "0", count: 40), false)] {
                let path = out.appendingPathComponent("built-\(expected).json").path
                let started = try #require(runProcess("/usr/bin/python3", [recordScript, path, path + ".report", "start",
                                                                           "--since", "HEAD"],
                                                      environment: ["XCMUTATE_BIN": "/bin/true",
                                                                    "SELF_MUTATION_BUILT_FROM": built]))
                #expect(started.status == 0, "\(started.output)")
                let written = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: path)))
                #expect((written as? [String: Any])?["builtFromHead"] as? Bool == expected)
            }
            #expect(record["head"] as? String == (try Self.head))
            #expect(record["sinceCommit"] as? String == (try Self.head))
            #expect(record["exitStatus"] as? Int == 130)
            let cut = try Self.judge(out)
            #expect(cut.status == 1)
            #expect(cut.output.contains("INCOMPLETE, 1 of 3 mutants have a result"), "\(cut.output)")
            #expect(cut.output.contains("--resume"), "\(cut.output)")

            let resumed = try Self.selfMutation(["--resume"], out: out, report: try Self.report(["Killed", "Killed", "NotReached"]))
            #expect(resumed.status == 0, "\(resumed.output)")
            let firstCall = try #require(first.calls.only), resumedCall = try #require(resumed.calls.only)
            #expect(resumedCall.filter { $0 != "--resume" } == firstCall)
            #expect(resumedCall.contains("--resume"))
            #expect(firstCall.contains("\(out.path)/work"))
            let whole = try Self.judge(out)
            #expect(whole.status == 0, "\(whole.output)")
            #expect(whole.output.contains("3 mutants: 2 Killed, 1 NotReached"), "\(whole.output)")
        }
    }

    /// --time-limit without a gate ends with exit 0: the report that it cut short is still not a finished check.
    @Test(arguments: [#"{"interrupted": true, "timeLimitReached": true, "pendingKeys": ["k"]}"#,
                      #"{"interrupted": true, "gateDecidedEarly": true, "pendingKeys": ["k"]}"#,
                      #"{"pendingKeys": ["k"]}"#,
                      #"{"sampling": {"limit": 1}}"#,
                      #"{"shard": {"index": 1, "count": 2}}"#])
    func aPartialReportWithExitZeroFails(json: String) throws {
        let again = json.contains("sampling") || json.contains("shard")
        let fields = try #require(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        try withTemporaryDirectory { out in
            let run = try Self.selfMutation(["Sources/MutatorCore/DiffFilter.swift"], out: out,
                                            report: try Self.report(["Killed"], fields))
            #expect(run.status == 0)
            let judged = try Self.judge(out)
            #expect(judged.status == 1)
            #expect(judged.output.contains("INCOMPLETE"), "\(judged.output)")
            // A sample or one shard is run again; mutants not run are continued, also when the run was not interrupted
            #expect(judged.output.contains(again ? "without --max-mutants" : "--resume"), "\(judged.output)")
            if !again {
                let resumed = try Self.selfMutation(["--resume"], out: out, report: try Self.report(["Killed", "Killed"]))
                #expect(resumed.status == 0, "\(resumed.output)")
                #expect(resumed.calls.only?.contains("--resume") == true)
                #expect(try Self.judge(out).status == 0)
            }
        }
    }

    /// A run stopped in its check for state left by earlier runs, and one that --resume continued after such a stop,
    /// have every mutant's result and no pending key, and are still not a finished check: --resume cannot complete it,
    /// so the check says to run again without it (#474).
    @Test(arguments: [#"{"interrupted": true, "timeLimitReached": true, "stoppedCheck": "finalBaseline"}"#,
                      #"{"checksNotRepeated": ["worker 2"]}"#])
    func aReportWithAnUnfinishedLastCheckFails(json: String) throws {
        let fields = try #require(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        try withTemporaryDirectory { out in
            let run = try Self.selfMutation(["Sources/MutatorCore/DiffFilter.swift"], out: out,
                                            report: try Self.report(["Killed"], fields))
            #expect(run.status == 0)
            let judged = try Self.judge(out)
            #expect(judged.status == 1)
            #expect(judged.output.contains("INCOMPLETE") && judged.output.contains("run it again without --resume"), "\(judged.output)")
        }
    }

    /// A run of the check with no mutant has not run the tool on anything: it does not pass (run-checks.py goes on
    /// to the fallback file). A part of a run split by hand with --since, whose files changed no line with a mutant,
    /// has nothing to judge and passes; without --since, no mutant fails.
    @Test(arguments: [(["--since", "HEAD"], "HEAD", Int32(1)), (["--since", "HEAD"], "", 0),
                      (["Sources/MutatorCore/DiffFilter.swift"], "", 1)])
    func aRunWithoutMutants(arguments: [String], checkBase: String, expected: Int32) throws {
        try withTemporaryDirectory { out in
            let fake = out.appendingPathComponent("fake-xcmutate")
            try writeExecutable(Self.fakeTool, to: fake)
            let report = out.appendingPathComponent("fake-report.json")
            try Self.write(try Self.report([]), to: report)
            _ = try #require(runProcess("/bin/bash", [Self.script] + arguments, environment: Self.clean.merging([
                "XCMUTATE_BIN": fake.path, "SELF_MUTATION_OUT": out.path, "FAKE_STATUS": "0", "FAKE_REPORT": report.path,
                "FAKE_WAIT": "", "FAKE_CALLS": out.appendingPathComponent("calls.jsonl").path,
                "SELF_MUTATION_CHECK_BASE": checkBase,
            ]) { $1 }))
            let judged = try Self.judge(out)
            #expect(judged.status == expected, "\(judged.output)")
            #expect(judged.output.contains("no mutant"), "\(judged.output)")
        }
    }

    /// A signal to the script alone does not stop it before the tool: it waits for the tool's end and records its
    /// exit status. A signal to the process group (here: to the tool as well) stops the tool, which writes its
    /// reports, and the script records how it ended.
    @Test func aSignalWaitsForTheToolAndIsRecorded() throws {
        try withTemporaryDirectory { out in
            let fake = out.appendingPathComponent("fake-xcmutate")
            try writeExecutable(Self.fakeTool, to: fake)
            let report = out.appendingPathComponent("fake-report.json")
            try Self.write(try Self.report(["Killed"], ["interrupted": true, "pendingKeys": ["k"]]), to: report)
            let calls = out.appendingPathComponent("calls.jsonl")
            let pidFile = out.appendingPathComponent("tool.pid")
            let process = Process()
            // Through python3, which unblocks every signal and restores the default action of the three the script
            // traps before it runs bash: the script starts as from a shell, whatever signals the test process blocks
            // or ignores (a child inherits both across exec). In the Linux job of CI, without this, the tool did not
            // end on SIGTERM and slept until its own end
            process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            process.arguments = ["-c", """
                import os, signal, sys
                signal.pthread_sigmask(signal.SIG_SETMASK, [])
                for s in (signal.SIGTERM, signal.SIGHUP, signal.SIGINT):
                    signal.signal(s, signal.SIG_DFL)
                os.execv("/bin/bash", ["bash"] + sys.argv[1:])
                """, Self.script, "Sources/MutatorCore/DiffFilter.swift"]
            process.environment = ProcessInfo.processInfo.environment.merging(Self.clean.merging([
                "XCMUTATE_BIN": fake.path, "SELF_MUTATION_OUT": out.path, "FAKE_CALLS": calls.path,
                "FAKE_REPORT": report.path, "FAKE_WAIT": pidFile.path, "FAKE_STATUS": "0",
            ]) { $1 }) { $1 }
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            let deadline = Date().addingTimeInterval(30)
            while !FileManager.default.fileExists(atPath: calls.path), Date() < deadline { usleep(50_000) }
            let tool = try #require(Int32(try String(contentsOf: pidFile, encoding: .utf8)))
            kill(process.processIdentifier, SIGTERM)   // to the script only
            usleep(300_000)
            #expect(process.isRunning, "the script waits for the tool")
            kill(tool, SIGTERM)
            process.waitUntilExit()
            #expect(process.terminationStatus == 130)
            #expect(try Self.record(out)["exitStatus"] as? Int == 130)
            let judged = try Self.judge(out)
            #expect(judged.output.contains("INCOMPLETE"), "\(judged.output)")
        }
    }

    /// A file that the tool could not mutate was not checked: the run does not pass, also as a part with nothing else.
    @Test(arguments: [["Killed"], []])
    func aFileNotMutatedFails(statuses: [String]) throws {
        try withTemporaryDirectory { out in
            _ = try Self.selfMutation(["--since", "HEAD", "Sources/MutatorCore/StableKey.swift"], out: out,
                                      report: try Self.report(statuses, ["skippedFiles": ["Sources/MutatorCore/StableKey.swift": "parse"]]))
            let judged = try Self.judge(out)
            #expect(judged.status == 1)
            #expect(judged.output.contains("files not mutated: Sources/MutatorCore/StableKey.swift"), "\(judged.output)")
        }
    }

    /// The runner decides the options of the run: xcodebuild (the default) gets the scheme, the destination, shared
    /// processes and the reach of the tests; --runner swiftpm, which the record keeps among the arguments, gets none of
    /// them. With nothing but the runner, the run takes the lines the branch changed, as without arguments, and
    /// --resume runs the recorded runner again.
    @Test func theRunnerDecidesTheOptionsOfTheRun() throws {
        guard Self.hasParent else { return }
        let roots = try #require(runProcess("/usr/bin/git", ["-C", repositoryRoot.path, "rev-list", "--max-parents=0", "HEAD"]))
        let root = try #require(roots.output.split(separator: "\n").first.map(String.init))
        try withTemporaryDirectory { directory in
            let file = "Sources/MutatorCore/DiffFilter.swift"
            let xcodebuild = try Self.selfMutation([file], out: directory.appendingPathComponent("x"),
                                                   report: try Self.report(["Killed"]))
            let defaultCall = try #require(xcodebuild.calls.only)
            for option in ["--scheme", "--destination", "--shared-process", "--select-tests"] {
                #expect(defaultCall.contains(option), "\(defaultCall)")
            }
            #expect(!defaultCall.contains("--runner"))
            // The tests of the scripts are left out with either runner
            #expect(defaultCall.contains("ScriptTests"))

            let out = directory.appendingPathComponent("s")
            let interrupted = try Self.report(["Killed"], ["interrupted": true, "pendingKeys": ["k"]])
            let swiftpm = try Self.selfMutation(["--runner", "swiftpm"], out: out, report: interrupted, status: 130,
                                                environment: ["SELF_MUTATION_BASE": root])
            let call = try #require(swiftpm.calls.only)
            for option in ["--scheme", "--destination", "--shared-process", "--select-tests"] {
                #expect(!call.contains(option), "\(call)")
            }
            #expect(Array(call.suffix(4)) == ["--runner", "swiftpm", "--since", root], "\(call)")
            #expect(call.contains("ScriptTests"))
            #expect((try Self.record(out)["arguments"] as? [String])?.prefix(2) == ["--runner", "swiftpm"])
            let resumed = try Self.selfMutation(["--resume"], out: out, report: try Self.report(["Killed"]))
            #expect(resumed.status == 0, "\(resumed.output)")
            #expect(try #require(resumed.calls.only).filter { $0 != "--resume" } == call)

            let equals = try Self.selfMutation(["--runner=swiftpm", file], out: directory.appendingPathComponent("e"),
                                               report: try Self.report(["Killed"]))
            #expect(!(try #require(equals.calls.only)).contains("--scheme"))
            // Such a run decides only Killed (scripts/self-mutation-linux.py): it never passes as the check of macOS
            let judged = try Self.judge(directory.appendingPathComponent("e"))
            #expect(judged.status == 1 && judged.output.contains("--runner swiftpm is not this check"), "\(judged.output)")
        }
    }

    /// One run at a time in a directory: a second one is refused before it touches the reports or the record, and
    /// goes ahead once the first has ended.
    @Test func aSecondRunInTheSameDirectoryIsRefused() throws {
        try withTemporaryDirectory { out in
            _ = try Self.selfMutation(["Sources/MutatorCore/DiffFilter.swift"], out: out,
                                      report: try Self.report(["Killed"], ["interrupted": true, "pendingKeys": ["k"]]), status: 130)
            // The lock of a run that is going on
            let descriptor = open(out.appendingPathComponent(".lock").path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0o644)
            try #require(descriptor >= 0)
            try #require(flock(descriptor, LOCK_EX | LOCK_NB) == 0)
            let before = try Data(contentsOf: out.appendingPathComponent("selection.json"))
            for arguments in [["--resume"], ["Sources/MutatorCore/StableKey.swift"]] {
                let refused = try Self.selfMutation(arguments, out: out, report: try Self.report(["Killed", "Killed"]))
                #expect(refused.status == 2, "\(refused.output)")
                #expect(refused.calls.isEmpty)
                #expect(refused.output.contains("another run"), "\(refused.output)")
                #expect(try Data(contentsOf: out.appendingPathComponent("selection.json")) == before)
                #expect(FileManager.default.fileExists(atPath: out.appendingPathComponent("report.json").path))
            }
            #expect(try Self.inUse(out) == "True", "run-checks.py sees the lock before it builds or opens its log")
            close(descriptor)
            #expect(try Self.inUse(out) == "False")
            let resumed = try Self.selfMutation(["--resume"], out: out, report: try Self.report(["Killed", "Killed"]))
            #expect(resumed.status == 0, "\(resumed.output)")
            #expect(try Self.judge(out).status == 0)
        }
    }

    /// The check goes on to the fallback file only after a whole run that found no mutant: not after one that was cut
    /// short, nor after one that could not mutate a file.
    @Test(arguments: [(#"{"results": []}"#, true), (#"{"results": [], "skippedFiles": {"A.swift": "parse"}}"#, false),
                      (#"{"results": [], "pendingKeys": ["k"]}"#, false), (#"{"results": [], "interrupted": true}"#, false),
                      (#"{"results": [{"status": "Killed"}]}"#, false)])
    func theFallbackFollowsOnlyARunWithoutMutants(json: String, fallback: Bool) throws {
        try withTemporaryDirectory { out in
            try json.write(to: out.appendingPathComponent("report.json"), atomically: true, encoding: .utf8)
            let code = """
            import importlib.util, sys
            spec = importlib.util.spec_from_file_location("run_checks", sys.argv[1])
            module = importlib.util.module_from_spec(spec)
            spec.loader.exec_module(module)
            print(module.nothing_to_mutate(sys.argv[2]))
            """
            let result = try #require(runProcess("/usr/bin/python3", ["-I", "-c", code, Self.runChecks, out.path]))
            #expect(result.output.trimmingCharacters(in: .whitespacesAndNewlines) == (fallback ? "True" : "False"), "\(result.output)")
        }
    }

    /// run_self_mutation of scripts/run-checks.py with the fake tool, on what changed since HEAD~1: its status and result
    /// line (`None`: the log's last line), and whether it kept reports; `|refused` when the line is REFUSED, the value that
    /// main() leaves out of results.jsonl.
    static func check(_ out: URL, report: [String: Any], base: String = "HEAD~1", scriptStatus: Int? = nil,
                      runChecks: String = Self.runChecks, environment extra: [String: String] = [:]) throws -> String {
        let fake = out.appendingPathComponent("fake-xcmutate")
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        try writeExecutable(fakeTool, to: fake)
        let reportPath = out.appendingPathComponent("fake-report.json")
        try write(report, to: reportPath)
        let code = """
        import importlib.util, os, sys
        out = sys.argv[2]
        os.environ["SELF_MUTATION_OUT"] = out
        spec = importlib.util.spec_from_file_location("run_checks", sys.argv[1])
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        module.REPORTS = os.path.join(out, "kept")
        if sys.argv[4]:
            # The script fails after the tool wrote its report (its last step, the record of the exit status)
            original = module.run_logged
            module.run_logged = lambda *a, **k: (original(*a, **k), int(sys.argv[4]))[1]
        status, line = module.run_self_mutation(sys.argv[3], dict(os.environ), os.path.join(out, "check.log"))
        with open(os.path.join(out, "last-since"), "w") as f:
            f.write(module.LAST_SINCE or "")
        print(status, line, os.path.exists(os.path.join(out, "kept", "self-mutation", "report.json")), sep="|", end="")
        print("|refused" if line is module.REFUSED else "")
        """
        let environment = clean.merging(["XCMUTATE_BIN": fake.path, "FAKE_REPORT": reportPath.path, "FAKE_STATUS": "0",
                                         "FAKE_WAIT": "", "FAKE_CALLS": out.appendingPathComponent("calls.jsonl").path]) { $1 }
            .merging(extra) { $1 }
        let result = try #require(runProcess("/usr/bin/python3", ["-I", "-c", code, runChecks, out.path, base,
                                                                  scriptStatus.map(String.init) ?? ""], environment: environment))
        return result.output.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "\n").last.map(String.init) ?? ""
    }

    static func commit(_ ref: String) throws -> String {
        let result = try #require(runProcess("/usr/bin/git", ["-C", repositoryRoot.path, "rev-parse", ref]))
        return result.output.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Without arguments, the script mutates what the branch changed since it left SELF_MUTATION_BASE: --since their
    /// merge base, recorded as such, so that --resume does not move with the base. A base that git cannot read stops it.
    @Test func withoutArgumentsItRunsOnWhatTheBranchChanged() throws {
        guard Self.hasParent else { return }
        // The first commit of the clone: Sources/ changed since it
        let roots = try #require(runProcess("/usr/bin/git", ["-C", repositoryRoot.path, "rev-list", "--max-parents=0", "HEAD"]))
        let root = try #require(roots.output.split(separator: "\n").first.map(String.init))
        try withTemporaryDirectory { out in
            let run = try Self.selfMutation([], out: out, report: try Self.report(["Killed"]),
                                            environment: ["SELF_MUTATION_BASE": root])
            #expect(run.status == 0, "\(run.output)")
            #expect(run.calls.first.map { Array($0.suffix(2)) } == ["--since", root], "\(run.calls)")
            #expect(try Self.record(out)["sinceCommit"] as? String == root)
            // Nothing in Sources/ changed since HEAD (unless the checkout has changes there): no run, not a pass
            let dirty = try #require(runProcess("/usr/bin/git", ["-C", repositoryRoot.path, "status", "--porcelain", "--", "Sources"]))
            if dirty.output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let none = try Self.selfMutation([], out: out, report: nil, environment: ["SELF_MUTATION_BASE": "HEAD"])
                #expect(none.status == 2 && none.calls.isEmpty, "\(none.output)")
                #expect(none.output.contains("nothing in Sources/ changed since the merge base"), "\(none.output)")
            }
            let missing = try Self.selfMutation([], out: out, report: nil,
                                                environment: ["SELF_MUTATION_BASE": "refs/heads/no-such-branch-394"])
            #expect(missing.status == 2 && missing.calls.isEmpty, "\(missing.output)")
            #expect(missing.output.contains("no merge base of refs/heads/no-such-branch-394 and HEAD"), "\(missing.output)")
        }
    }

    /// The check gives the tool a commit of HEAD's history as it is (a branch, its merge base with HEAD), and a whole run
    /// that fails on its survivors alone says so in a line of its own, whose keys run-checks.py records for verify-pr.py.
    @Test func theCheckRunsSinceTheMergeBaseAndNamesItsSurvivors() throws {
        guard Self.hasParent else { return }
        try withTemporaryDirectory { out in
            let line = try Self.check(out, report: try Self.report(["Killed", "Survived", "Survived"]))
            #expect(line.hasPrefix("1|self-mutation: 3 mutants: 1 Killed, 2 Survived (Survived: add a test, accept an"
                                   + " equivalent mutant, or explain it in the pull request: its stable key, then \"Reason:\" and why;"),
                    "\(line)")
            let calls = try String(contentsOf: out.appendingPathComponent("calls.jsonl"), encoding: .utf8)
            let first = try #require(calls.split(separator: "\n").first.flatMap {
                try JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String] })
            #expect(Array(first.suffix(2)) == ["--since", "HEAD~1"], "\(first)")
            // The commit that results.json records as "since", for verify-pr.py
            #expect(try String(contentsOf: out.appendingPathComponent("last-since"), encoding: .utf8) == (try Self.commit("HEAD~1")))
            let code = """
            import importlib.util, os, sys
            os.environ["SELF_MUTATION_OUT"] = sys.argv[2]
            spec = importlib.util.spec_from_file_location("run_checks", sys.argv[1])
            module = importlib.util.module_from_spec(spec)
            spec.loader.exec_module(module)
            print(" ".join(module.survived_keys()))
            """
            let keys = try #require(runProcess("/usr/bin/python3", ["-I", "-c", code, Self.runChecks, out.path]))
            #expect(keys.output.trimmingCharacters(in: .whitespacesAndNewlines)
                    == "Sources/A.swift::f()::op::1 Sources/A.swift::f()::op::2", "\(keys.output)")
            // A script that failed as well: its line no longer ends with the note of survivors alone
            let failed = try Self.check(out, report: try Self.report(["Killed", "Survived"]), scriptStatus: 3)
            #expect(failed.hasPrefix("1|") && failed.contains("(scripts/self-mutation.sh ended with exit 3; see the log)"), "\(failed)")
            #expect(!failed.contains("see reports/self-mutation/report.md)|"), "\(failed)")
        }
    }

    /// A tag (the previous release) is given to the tool as it is, as release-readiness.py compares it with the tag.
    @Test func aTagIsGivenAsItIs() throws {
        // A tag of an earlier commit: one on HEAD (a release commit) is refused before the tool runs
        guard Self.hasParent, let found = runProcess("/usr/bin/git", ["-C", repositoryRoot.path, "describe", "--tags",
                                                                      "--abbrev=0", "--match", "v*", "HEAD~1"]),
              found.status == 0 else { return }
        let tag = found.output.trimmingCharacters(in: .whitespacesAndNewlines)
        try withTemporaryDirectory { out in
            _ = try Self.check(out, report: try Self.report(["Killed"]), base: tag)
            let calls = try String(contentsOf: out.appendingPathComponent("calls.jsonl"), encoding: .utf8)
            let first = try #require(calls.split(separator: "\n").first.flatMap {
                try JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String] })
            #expect(Array(first.suffix(2)) == ["--since", tag], "\(first)")
        }
    }

    static var hasParent: Bool {
        runProcess("/usr/bin/git", ["-C", repositoryRoot.path, "rev-parse", "--verify", "--quiet", "HEAD~1^{commit}"])?.status == 0
    }

    /// The check judges its own run; when another run holds the directory, the script stops before writing anything,
    /// and the check reports that (the log's last line), not the other run's reports.
    @Test func theCheckJudgesItsOwnRunOnly() throws {
        guard Self.hasParent else { return }   // a shallow clone
        try withTemporaryDirectory { out in
            #expect(try Self.check(out, report: try Self.report(["Killed"])) == "0|self-mutation: 1 mutants: 1 Killed|True")
            // An interrupted run of someone else, going on in the directory
            try Self.write(try Self.report(["Killed"], ["interrupted": true, "pendingKeys": ["k"]]),
                           to: out.appendingPathComponent("report.json"))
            try FileManager.default.removeItem(at: out.appendingPathComponent("kept"))
            let descriptor = open(out.appendingPathComponent(".lock").path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0o644)
            try #require(descriptor >= 0)
            defer { close(descriptor) }
            try #require(flock(descriptor, LOCK_EX | LOCK_NB) == 0)
            // Refused before anything ran (REFUSED, empty): the log's line is shown, and results.jsonl records nothing
            #expect(try Self.check(out, report: try Self.report(["Killed"])) == "2||False|refused")
        }
    }

    /// No mutant in what changed: the check runs the fallback file, whose survivors do not fail it.
    @Test func theCheckFallsBackWhenNothingChangedHasAMutant() throws {
        try withTemporaryDirectory { directory in
            // A repository of its own, whatever the commit that the tests run on changed: the scripts of the check and
            // the fallback file in a base commit, then a commit that changes no file of Sources/. Only these files are
            // copied: other tests write scripts/__pycache__ while they run
            let repository = directory.appendingPathComponent("repository"), out = directory.appendingPathComponent("out")
            let files = FileManager.default
            for folder in ["scripts", "Sources/MutatorCore"] {
                try files.createDirectory(at: repository.appendingPathComponent(folder), withIntermediateDirectories: true)
            }
            for file in ["scripts/run-checks.py", "scripts/self-mutation.sh", "scripts/self-mutation-record.py",
                         "scripts/checks-for-change.py", "Sources/MutatorCore/DiffFilter.swift"] {
                try copyExecutable(from: repositoryRoot.appendingPathComponent(file), to: repository.appendingPathComponent(file))
            }
            // git, the check and the scripts it runs read this repository, whatever GIT_DIR, GIT_WORK_TREE or
            // GIT_INDEX_FILE the tests were started with (a git hook, git rebase -x)
            let isolated = ["GIT_DIR": repository.appendingPathComponent(".git").path, "GIT_WORK_TREE": repository.path,
                       "GIT_INDEX_FILE": repository.appendingPathComponent(".git/index").path]
            let identity = isolated.merging(["GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@example.com", "GIT_COMMITTER_NAME": "t",
                                        "GIT_COMMITTER_EMAIL": "t@example.com", "GIT_CONFIG_GLOBAL": "/dev/null",
                                        "GIT_CONFIG_NOSYSTEM": "1"]) { $1 }
            func git(_ arguments: [String]) throws -> String {
                let result = try #require(runProcess("/usr/bin/git", ["-C", repository.path] + arguments, environment: identity))
                try #require(result.status == 0, "git \(arguments): \(result.output)")
                return result.output.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            _ = try git(["init", "-q"])
            _ = try git(["add", "-A"])
            _ = try git(["commit", "-q", "-m", "base"])
            let base = try git(["rev-parse", "HEAD"])
            try "A change outside Sources/\n".write(to: repository.appendingPathComponent("NOTES.md"), atomically: true,
                                                    encoding: .utf8)
            _ = try git(["add", "-A"])
            _ = try git(["commit", "-q", "-m", "head"])
            // The fake gives the same report to both runs: first none, so the fallback is run; it too finds none
            let report = try Self.report([], commit: try git(["rev-parse", "HEAD"]))
            let none = try Self.check(out, report: report, base: base,
                                      runChecks: repository.appendingPathComponent("scripts/run-checks.py").path,
                                      environment: isolated)
            #expect(none.hasPrefix("1|self-mutation: no mutant in Sources/MutatorCore/DiffFilter.swift either"), "\(none)")
            let calls = try String(contentsOf: out.appendingPathComponent("calls.jsonl"), encoding: .utf8)
            #expect(calls.split(separator: "\n").count == 2, "\(calls)")
        }
    }

    /// A commit that HEAD does not contain is refused: neither it nor the merge base is the diff that it names.
    @Test func aCommitOutsideTheHistoryOfHEADIsRefused() throws {
        // A commit of HEAD's tree without a parent: an object of the repository that no ref names
        let made = try #require(runProcess("/usr/bin/git", ["-C", repositoryRoot.path, "commit-tree", "HEAD^{tree}",
                                                            "-m", "outside"],
                                           environment: ["GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@example.com",
                                                         "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@example.com"]))
        let outside = made.output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard made.status == 0, outside.count == 40 else { return }
        try withTemporaryDirectory { out in
            let line = try Self.check(out, report: try Self.report(["Killed"]), base: outside)
            #expect(line == "1||False|refused", "\(line)")
            let log = try String(contentsOf: out.appendingPathComponent("check.log"), encoding: .utf8)
            #expect(log.contains("is not in the history of HEAD"), "\(log)")
        }
    }

    /// Swift code of Sources/ changed and none of its lines has a mutant (lines removed, a declaration): that is the
    /// check's result, without the fallback file, and the judgement of the reports says the same.
    @Test func aChangeOfSourcesWithoutAMutantNeedsNoFallback() throws {
        guard Self.hasParent else { return }
        let roots = try #require(runProcess("/usr/bin/git", ["-C", repositoryRoot.path, "rev-list", "--max-parents=0", "HEAD"]))
        let root = try #require(roots.output.split(separator: "\n").first.map(String.init))
        try withTemporaryDirectory { out in
            let line = try Self.check(out, report: try Self.report([]), base: root)
            #expect(line.hasPrefix("0|self-mutation: no mutant in the lines of Sources/ that changed since \(root.prefix(12))|"),
                    "\(line)")
            let calls = try String(contentsOf: out.appendingPathComponent("calls.jsonl"), encoding: .utf8)
            #expect(calls.split(separator: "\n").count == 1, "\(calls)")
            let judged = try Self.judge(out)
            #expect(judged.status == 0 && judged.output.contains("no mutant in the lines of Sources/"), "\(judged.output)")
            // A run narrowed to files next to --since is not the check's whole run, whatever else changed
            let narrowed = try Self.selfMutation(["--since", root, "Sources/MutatorCore/DiffFilter.swift"], out: out,
                                                 report: try Self.report([]), environment: ["SELF_MUTATION_CHECK_BASE": root])
            #expect(narrowed.status == 0, "\(narrowed.output)")
            let part = try Self.judge(out)
            #expect(part.status == 1 && part.output.contains("no mutant: the run did not mutate anything"), "\(part.output)")
            #expect(!part.output.contains("no mutant in the lines of Sources/"), "\(part.output)")
        }
    }

    @Test func aMissingReportFails() throws {
        try withTemporaryDirectory { out in
            let run = try Self.selfMutation(["Sources/MutatorCore/DiffFilter.swift"], out: out, report: nil, status: 2)
            #expect(run.status == 2)
            let judged = try Self.judge(out)
            #expect(judged.status == 1)
            #expect(judged.output.contains("no report"), "\(judged.output)")
            #expect(judged.output.contains("exit 2"), "\(judged.output)")
        }
    }

    /// A new run removes the reports of the one before, so that a run that writes none is not judged by them.
    @Test func aNewRunDoesNotKeepTheReportOfTheRunBefore() throws {
        try withTemporaryDirectory { out in
            _ = try Self.selfMutation(["Sources/MutatorCore/DiffFilter.swift"], out: out, report: try Self.report(["Killed"]))
            #expect(try Self.judge(out).status == 0)
            _ = try Self.selfMutation(["Sources/MutatorCore/StableKey.swift"], out: out, report: nil, status: 2)
            let judged = try Self.judge(out)
            #expect(judged.status == 1)
            #expect(judged.output.contains("no report"), "\(judged.output)")
        }
    }

    @Test func aReportOfAnotherCommitFails() throws {
        try withTemporaryDirectory { out in
            _ = try Self.selfMutation(["Sources/MutatorCore/DiffFilter.swift"], out: out,
                                      report: try Self.report(["Killed"], commit: String(repeating: "0", count: 40)))
            let judged = try Self.judge(out)
            #expect(judged.status == 1)
            #expect(judged.output.contains("not at HEAD"), "\(judged.output)")
        }
    }

    @Test func aRecordOfAnotherCommitFailsAndIsNotResumed() throws {
        try withTemporaryDirectory { out in
            _ = try Self.selfMutation(["Sources/MutatorCore/DiffFilter.swift"], out: out,
                                      report: try Self.report(["Killed"], ["interrupted": true, "pendingKeys": ["k"]]), status: 130)
            var record = try Self.record(out)
            record["head"] = String(repeating: "0", count: 40)
            try Self.write(record, to: out.appendingPathComponent("selection.json"))
            let judged = try Self.judge(out)
            #expect(judged.status == 1)
            #expect(judged.output.contains("not at HEAD"), "\(judged.output)")
            let resumed = try Self.selfMutation(["--resume"], out: out, report: try Self.report(["Killed", "Killed"]))
            #expect(resumed.status == 2)
            #expect(resumed.calls.isEmpty)
            #expect(resumed.output.contains("start the run without --resume"), "\(resumed.output)")
        }
    }

    @Test func aMovedSinceIsNotResumed() throws {
        try withTemporaryDirectory { out in
            _ = try Self.selfMutation(["--since", "HEAD"], out: out,
                                      report: try Self.report(["Killed"], ["interrupted": true, "pendingKeys": ["k"]]), status: 130)
            var record = try Self.record(out)
            record["sinceCommit"] = String(repeating: "0", count: 40)
            try Self.write(record, to: out.appendingPathComponent("selection.json"))
            let resumed = try Self.selfMutation(["--resume"], out: out, report: try Self.report(["Killed", "Killed"]))
            #expect(resumed.status == 2)
            #expect(resumed.calls.isEmpty)
            #expect(resumed.output.contains("--since HEAD names"), "\(resumed.output)")
        }
    }

    @Test func nothingToResume() throws {
        try withTemporaryDirectory { out in
            let none = try Self.selfMutation(["--resume"], out: out, report: nil)
            #expect(none.status == 2)
            #expect(none.calls.isEmpty)
            #expect(none.output.contains("nothing to resume"), "\(none.output)")

            _ = try Self.selfMutation(["Sources/MutatorCore/DiffFilter.swift"], out: out, report: try Self.report(["Killed"]))
            let finished = try Self.selfMutation(["--resume"], out: out, report: nil)
            #expect(finished.status == 2)
            #expect(finished.calls.isEmpty)
            #expect(finished.output.contains("left no mutant to run"), "\(finished.output)")
            #expect(try Self.judge(out).status == 0, "the refusal leaves the record of the finished run")

            let more = try Self.selfMutation(["--resume", "Sources/A.swift"], out: out, report: nil)
            #expect(more.status == 64)
            #expect(more.calls.isEmpty)
        }
    }

    /// The policy of the check stays: Survived fails, NotReached and Accepted do not; the run on the fallback file
    /// (a note in the record) is not gated on its survivors; another exit code than 0 fails.
    @Test(arguments: [
        (["Killed", "Survived"], nil, Int32(0), Int32(1)),
        (["Killed", "NotReached", "Accepted"], nil, 0, 0),
        (["Killed", "Survived"], "self-mutation: no mutant in what changed; ran on a file instead", 0, 0),
        (["Killed", "RunnerError"], nil, 7, 1),
    ] as [([String], String?, Int32, Int32)])
    func theVerdictsThatFailTheCheck(statuses: [String], note: String?, exit: Int32, expected: Int32) throws {
        try withTemporaryDirectory { out in
            let fake = out.appendingPathComponent("fake-xcmutate")
            try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
            try writeExecutable(Self.fakeTool, to: fake)
            let report = out.appendingPathComponent("fake-report.json")
            try Self.write(try Self.report(statuses), to: report)
            var environment = Self.clean.merging(["XCMUTATE_BIN": fake.path, "SELF_MUTATION_OUT": out.path, "FAKE_STATUS": "\(exit)",
                                                  "FAKE_REPORT": report.path, "FAKE_WAIT": "",
                                                  "FAKE_CALLS": out.appendingPathComponent("calls.jsonl").path]) { $1 }
            if let note { environment["SELF_MUTATION_NOTE"] = note }
            _ = try #require(runProcess("/bin/bash", [Self.script, "Sources/MutatorCore/DiffFilter.swift"], environment: environment))
            let judged = try Self.judge(out)
            #expect(judged.status == expected, "\(judged.output)")
            if let note { #expect(judged.output.hasPrefix(note), "\(judged.output)") }
        }
    }

    @Test func resumeNeedsTheSelfMutationCheck() throws {
        let result = try #require(runProcess("/usr/bin/python3", [Self.runChecks, "--resume", "init"]))
        #expect(result.status == 64, "\(result.output)")
    }
}
