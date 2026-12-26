import Foundation
import Testing

/// scripts/self-mutation-linux.py: a self-mutation run on Linux decides only Killed and leaves every other verdict to a
/// run on macOS; `compare` checks its decisions against a run of the same selection on macOS. The results are written
/// by the tests; nothing is built or run. The script is copied into a git repository of its own, whose commits stand
/// for the commits of the runs.
@Suite struct SelfMutationLinuxTests {
    static let script = repositoryRoot.appendingPathComponent("scripts/self-mutation-linux.py")

    static func git(_ repository: URL, _ arguments: [String]) throws -> String {
        let result = try #require(runProcess("/usr/bin/git", ["-C", repository.path, "-c", "user.name=t",
                                                               "-c", "user.email=t@example.invalid"] + arguments))
        try #require(result.status == 0, "\(result.output)")
        return result.output.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// <directory>/repo with the script and Sources/A.swift: (the repository, its first commit).
    static func repository(_ directory: URL) throws -> (URL, String) {
        let repository = directory.appendingPathComponent("repo")
        try FileManager.default.createDirectory(at: repository.appendingPathComponent("scripts"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: repository.appendingPathComponent("Sources"), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: script, to: repository.appendingPathComponent("scripts/self-mutation-linux.py"))
        try "let a = 1\n".write(to: repository.appendingPathComponent("Sources/A.swift"), atomically: true, encoding: .utf8)
        _ = try git(repository, ["init", "-q"])
        _ = try git(repository, ["add", "-A"])
        _ = try git(repository, ["commit", "-qm", "first"])
        return (repository, try git(repository, ["rev-parse", "HEAD"]))
    }

    static func run(_ repository: URL, _ arguments: [String]) throws -> (status: Int32, output: String) {
        try #require(runProcess("/usr/bin/python3", [repository.appendingPathComponent("scripts/self-mutation-linux.py").path]
                                + arguments))
    }

    /// A result directory: selection.json with these arguments and report.json with these verdicts (key: status).
    @discardableResult
    static func result(_ directory: URL, _ name: String, arguments: [String], head: String,
                       verdicts: [(String, String)], record: [String: Any] = [:], report: [String: Any] = [:]) throws -> URL {
        let out = directory.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let selection: [String: Any] = ["arguments": arguments, "head": head, "since": "base", "sinceCommit": "B",
                                        "exitStatus": 0, "startedAt": "2026-12-25T01:00:00Z",
                                        "finishedAt": "2026-12-25T02:30:00Z"]
        try JSONSerialization.data(withJSONObject: selection.merging(record) { $1 })
            .write(to: out.appendingPathComponent("selection.json"))
        let results = verdicts.map { ["mutant": ["key": $0.0, "file": "Sources/A.swift", "start": ["line": 1]], "status": $0.1] }
        let body: [String: Any] = ["results": results, "commit": ["sha": head], "interrupted": false,
                                   "pendingKeys": [String](), "durations": ["totalSeconds": 5400]]
        try JSONSerialization.data(withJSONObject: body.merging(report) { $1 }).write(to: out.appendingPathComponent("report.json"))
        return out
    }

    static let linuxArguments = ["--runner", "swiftpm", "--since", "base"]

    /// Only Killed is decided on Linux; every other verdict is left to macOS with its reason, the keys left are written
    /// for --only, and the candidates in code that Linux does not compile are counted.
    @Test func aRunOnLinuxDecidesOnlyKilled() throws {
        try withTemporaryDirectory { directory in
            let (repository, head) = try Self.repository(directory)
            let verdicts = [("K1", "Killed"), ("K2", "Survived"), ("K3", "NotReached"), ("K4", "Crash"), ("K5", "Timeout"),
                            ("K6", "CompileError"), ("K7", "RunnerError")]
            let inactive: [String: Any] = ["reason": "inactive-if-config", "file": "Sources/A.swift", "start": ["line": 3],
                                           "operator": "boundary", "enclosingDecl": "f()"]
            let out = try Self.result(directory, "linux", arguments: Self.linuxArguments, head: head, verdicts: verdicts,
                                      report: ["ignored": [inactive, ["reason": "arid-call", "file": "Sources/A.swift"]],
                                               "generator": ["operators default", "platform macOS"]])
            let keys = directory.appendingPathComponent("keys.txt"), json = directory.appendingPathComponent("linux.json")
            let classified = try Self.run(repository, ["classify", out.path, "--keys", keys.path, "--json", json.path])
            #expect(classified.status == 0, "\(classified.output)")
            #expect(classified.output.contains("decided on Linux: 1 (Killed)"), "\(classified.output)")
            #expect(classified.output.contains("left to the run on macOS: 6"), "\(classified.output)")
            #expect(classified.output.contains("1 Survived on Linux: every test that runs on Linux passed"), "\(classified.output)")
            #expect(classified.output.contains("1 RunnerError on Linux: no verdict that a run on Linux decides"), "\(classified.output)")
            #expect(classified.output.contains("1 candidates in branches of `#if` that macOS does not compile"), "\(classified.output)")
            #expect(classified.output.contains("`#if` evaluated for macOS:"), "\(classified.output)")
            #expect(try String(contentsOf: keys, encoding: .utf8) == "K2\nK3\nK4\nK5\nK6\nK7\n")
            let written = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: json)) as? [String: Any])
            #expect(written["decided"] as? [String] == ["K1"])
            #expect((written["inactiveOnMacOS"] as? [Any])?.count == 1)
        }
    }

    /// Only a whole run on Linux is classified: not a run with xcodebuild, one that ended with an error, one cut short
    /// or of one shard, nor a report with a key twice.
    @Test func onlyAWholeRunOnLinuxIsClassified() throws {
        try withTemporaryDirectory { directory in
            let (repository, head) = try Self.repository(directory)
            let cases: [(String, [String], [String: Any], [String: Any], [(String, String)], String)] = [
                ("mac", ["--since", "base"], [:], [:], [("K1", "Killed")], "not with swiftpm"),
                ("failed", Self.linuxArguments, ["exitStatus": 7], [:], [("K1", "Killed")], "ended with exit 7"),
                ("cut", Self.linuxArguments, [:], ["interrupted": true, "pendingKeys": ["K2"]], [("K1", "Killed")],
                 "not whole: interrupted, keys left to run"),
                ("shard", Self.linuxArguments, [:], ["shard": ["index": 1, "count": 2]], [("K1", "Killed")], "one shard"),
                ("check", Self.linuxArguments, [:], ["checksNotRepeated": ["worker 2"]], [("K1", "Killed")],
                 "its last check not repeated after --resume"),
                ("twice", Self.linuxArguments, [:], [:], [("K1", "Killed"), ("K1", "Survived")], "given twice"),
                ("elsewhere", Self.linuxArguments, [:], ["commit": ["sha": "other"]], [("K1", "Killed")], "was made at other"),
                ("platform", Self.linuxArguments, [:], ["generator": ["platform linux"]], [("K1", "Killed")],
                 "for the platform linux, not for macOS"),
                ("dirty", Self.linuxArguments, [:], ["commit": ["sha": "HEAD-PLACEHOLDER", "dirty": true]], [("K1", "Killed")],
                 "uncommitted changes"),
                ("built", Self.linuxArguments, ["builtFromHead": false], [:], [("K1", "Killed")], "not built from its commit"),
                // A file the tool could not mutate has no keys among those left to macOS
                ("skipped", Self.linuxArguments, [:], ["skippedFiles": ["Sources/B.swift": "parse"]], [("K1", "Killed")],
                 "did not mutate Sources/B.swift"),
            ]
            for (name, arguments, record, report, verdicts, expected) in cases {
                var report = report
                if var commit = report["commit"] as? [String: Any], commit["sha"] as? String == "HEAD-PLACEHOLDER" {
                    commit["sha"] = head
                    report["commit"] = commit
                }
                let out = try Self.result(directory, name, arguments: arguments, head: head, verdicts: verdicts,
                                          record: record, report: report)
                let refused = try Self.run(repository, ["classify", out.path])
                #expect(refused.status == 2 && refused.output.contains(expected), "\(name): \(refused.output)")
            }
        }
    }

    /// Every key decided on Linux that macOS made too must have the same verdict there. The pairs of verdicts are
    /// counted, a key that only one platform made is listed apart, and the other verdicts on Linux are not compared
    /// as decisions.
    @Test func comparesTheDecisionsWithARunOnMacOS() throws {
        try withTemporaryDirectory { directory in
            let (repository, head) = try Self.repository(directory)
            let mac = try Self.result(directory, "mac", arguments: ["--since", "base"], head: head,
                                      verdicts: [("K1", "Killed"), ("K2", "Killed"), ("K3", "NotReached"), ("K9", "Killed")])
            let linux = try Self.result(directory, "linux", arguments: Self.linuxArguments + ["--shard", "1/1"], head: head,
                                        verdicts: [("K1", "Killed"), ("K2", "Survived"), ("K3", "NotReached"), ("K9", "Killed")])
            let times = directory.appendingPathComponent("times.json")
            try JSONSerialization.data(withJSONObject: ["wallSeconds": 1800, "runnerSeconds": 9000, "jobs": [[String: Any]]()])
                .write(to: times)
            let json = directory.appendingPathComponent("compare.json")
            let agreed = try Self.run(repository, ["compare", mac.path, linux.path, "--linux-times", times.path,
                                                   "--json", json.path])
            #expect(agreed.status == 0, "\(agreed.output)")
            #expect(agreed.output.contains("1  Killed / Survived"), "\(agreed.output)")
            #expect(agreed.output.contains("decided on Linux: 2; of the 2 that macOS made too, 0 with another verdict"),
                    "\(agreed.output)")
            #expect(agreed.output.contains("left to macOS: 2 (the same verdict on both for 1 of them)"), "\(agreed.output)")
            #expect(agreed.output.contains("only on macOS: 0 key(s)"), "\(agreed.output)")
            // Keys that only one run made: no agreement is claimed on another set of keys
            let other = try Self.result(directory, "mac-other", arguments: ["--since", "base"], head: head,
                                        verdicts: [("K1", "Killed"), ("K2", "Killed"), ("K3", "NotReached"), ("K8", "Killed")])
            let otherKeys = try Self.run(repository, ["compare", other.path, linux.path])
            #expect(otherKeys.status == 1, "\(otherKeys.output)")
            #expect(otherKeys.output.contains("only on macOS: 1 key(s)\n  K8"), "\(otherKeys.output)")
            #expect(otherKeys.output.contains("only on Linux: 1 key(s)\n  K9"), "\(otherKeys.output)")
            #expect(otherKeys.output.contains("made different keys"), "\(otherKeys.output)")
            #expect(agreed.output.contains("macOS wall 90.0 min, tool 90.0 min"), "\(agreed.output)")
            #expect(agreed.output.contains("Linux wall 30.0 min, runner 150.0 min"), "\(agreed.output)")
            // A record that does not say how the tool was built is compared, and the output says so
            #expect(agreed.output.contains("does not say that the tool was built from its commit"), "\(agreed.output)")
            let built = try Self.result(directory, "mac-built", arguments: ["--since", "base"], head: head,
                                        verdicts: [("K1", "Killed"), ("K2", "Killed"), ("K3", "NotReached"), ("K9", "Killed")],
                                        record: ["builtFromHead": true])
            let known = try Self.run(repository, ["compare", built.path, linux.path])
            #expect(known.status == 0 && !known.output.contains("does not say"), "\(known.output)")

            let differs = try Self.result(directory, "mac-differs", arguments: ["--since", "base"], head: head,
                                          verdicts: [("K1", "Survived"), ("K2", "Killed"), ("K3", "NotReached"), ("K9", "Killed")])
            let differed = try Self.run(repository, ["compare", differs.path, linux.path])
            #expect(differed.status == 1, "\(differed.output)")
            #expect(differed.output.contains("differs: K1: macOS Survived, Linux Killed"), "\(differed.output)")
        }
    }

    /// Runs of other selections, of another --since commit or at commits whose sources or tests differ are not
    /// compared; commits that differ only elsewhere (the scripts) are.
    @Test func comparesOnlyRunsOfTheSameSelectionAndSources() throws {
        try withTemporaryDirectory { directory in
            let (repository, first) = try Self.repository(directory)
            // Another commit of the same tree
            _ = try Self.git(repository, ["commit", "-q", "--allow-empty", "-m", "the same tree"])
            let sameTree = try Self.git(repository, ["rev-parse", "HEAD"])
            try "let a = 2\n".write(to: repository.appendingPathComponent("Sources/A.swift"), atomically: true, encoding: .utf8)
            _ = try Self.git(repository, ["commit", "-qam", "sources"])
            let sources = try Self.git(repository, ["rev-parse", "HEAD"])
            // The data that the tests read decides verdicts too
            try FileManager.default.createDirectory(at: repository.appendingPathComponent("Fixtures"), withIntermediateDirectories: true)
            try "data\n".write(to: repository.appendingPathComponent("Fixtures/data.txt"), atomically: true, encoding: .utf8)
            _ = try Self.git(repository, ["add", "-A"])
            _ = try Self.git(repository, ["commit", "-qm", "fixtures"])
            let fixtures = try Self.git(repository, ["rev-parse", "HEAD"])
            let verdicts = [("K1", "Killed")]
            let mac = try Self.result(directory, "mac", arguments: ["--since", "base"], head: first, verdicts: verdicts)
            let same = try Self.result(directory, "same", arguments: Self.linuxArguments, head: sameTree, verdicts: verdicts)
            #expect(try Self.run(repository, ["compare", mac.path, same.path]).status == 0)
            // The workflow gives the parts --since as a full SHA: the commit decides, not the name it was given by
            let sha = try Self.result(directory, "sha", arguments: ["--runner", "swiftpm", "--since", String(repeating: "b", count: 40)],
                                      head: sameTree, verdicts: verdicts)
            #expect(try Self.run(repository, ["compare", mac.path, sha.path]).status == 0)
            let cases: [(String, [String], String, [String: Any], String)] = [
                ("files", ["--runner", "swiftpm", "Sources/A.swift"], first, [:], "different selections"),
                ("since", Self.linuxArguments, first, ["sinceCommit": "C"], "different commits (--since)"),
                ("sources", Self.linuxArguments, sources, [:], "differ"),
            ]
            for (name, arguments, head, record, expected) in cases {
                let linux = try Self.result(directory, name, arguments: arguments, head: head, verdicts: verdicts, record: record)
                let refused = try Self.run(repository, ["compare", mac.path, linux.path])
                #expect(refused.status == 2 && refused.output.contains(expected), "\(name): \(refused.output)")
            }
            // Only the fixtures differ between the two commits
            let macAtSources = try Self.result(directory, "mac-sources", arguments: ["--since", "base"], head: sources, verdicts: verdicts)
            let linuxAtFixtures = try Self.result(directory, "fixtures", arguments: Self.linuxArguments, head: fixtures, verdicts: verdicts)
            let refused = try Self.run(repository, ["compare", macAtSources.path, linuxAtFixtures.path])
            #expect(refused.status == 2 && refused.output.contains("differ"), "\(refused.output)")
        }
    }

    /// Stands for `xcmutate list --format json --destination …`: the listing of FAKE_LISTS (JSON) for the destination,
    /// or exit 1 when it has none; its arguments are appended to FAKE_CALLS.
    static let fakeList = #"""
    #!/usr/bin/python3
    import json, os, sys
    args = sys.argv[1:]
    with open(os.environ["FAKE_CALLS"], "a") as f:
        f.write(json.dumps(args) + "\n")
    listing = json.loads(os.environ["FAKE_LISTS"]).get(args[args.index("--destination") + 1])
    if listing is None:
        sys.exit(1)
    print(json.dumps({"files": [listing]}))
    """#

    /// A listing of Sources/A.swift: mutants (key, line) and candidates in branches of `#if` left out (line), which
    /// are not compared (`--since` keeps them by their first line only).
    static func listing(_ mutants: [(String, Int)], inactive: [Int]) -> [String: Any] {
        func place(_ line: Int) -> [String: Any] {
            ["file": "Sources/A.swift", "start": ["line": line, "column": 5], "operator": "boundary", "replacement": ">="]
        }
        return ["file": "Sources/A.swift",
                "mutants": mutants.map { place($0.1).merging(["key": $0.0]) { $1 } },
                "ignored": inactive.map { place($0).merging(["reason": "inactive-if-config"]) { $1 } }
                    + [place(9).merging(["reason": "arid-call"]) { $1 }]]
    }

    /// The SHA-256 of a file, in hexadecimal, as the scripts record it.
    static func sha256(_ url: URL) throws -> String {
        let done = try #require(runProcess("/usr/bin/python3", ["-c", "import hashlib, sys; print(hashlib.sha256(open(sys.argv[1], 'rb').read()).hexdigest())", url.path]))
        return done.output.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The keys that `#if` evaluated for Linux makes and for macOS does not, listed with the plan's tool and selection;
    /// a selection with another option of `run` is not listed, and a checkout at another commit is refused.
    @Test func listsTheKeysOfCodeThatOnlyLinuxCompiles() throws {
        try withTemporaryDirectory { directory in
            let (repository, head) = try Self.repository(directory)
            let queue = directory.appendingPathComponent("queue")
            try FileManager.default.createDirectory(at: queue, withIntermediateDirectories: true)
            let tool = queue.appendingPathComponent("xcmutate")
            try writeExecutable(Self.fakeList, to: tool)
            let calls = directory.appendingPathComponent("calls.jsonl")
            // K1 in code that both compile, M1 and M2 in macOS's branches, L1 and L2 in Linux's; the branches of M2 and
            // L2 hold the same text, so that both have the key X. T at line 9, which macOS leaves out for another
            // reason (as the limit of switches in one expression can, when `#if` inside a closure changes the count),
            // is code that macOS compiles: not decided on Linux
            let lists: [String: Any] = [
                "platform=Linux": Self.listing([("K1", 1), ("L1", 3), ("X", 4), ("T", 9)], inactive: [2, 5]),
                // L1's candidate is not listed here, as when --since keeps the mutant by a later line of it: not
                // compared, and not run
                "platform=macOS": Self.listing([("K1", 1), ("M1", 2), ("X", 5)], inactive: [4]),
            ]
            var environment = ["FAKE_CALLS": calls.path,
                               "FAKE_LISTS": String(decoding: try JSONSerialization.data(withJSONObject: lists), as: UTF8.self)]
            func plan(_ arguments: [String], head: String, toolDigest: String? = nil) throws {
                let digest = try toolDigest ?? Self.sha256(tool)
                try JSONSerialization.data(withJSONObject: ["arguments": arguments, "tool": tool.path, "head": head,
                                                            "builtFrom": head, "toolDigest": digest])
                    .write(to: queue.appendingPathComponent("plan.json"))
            }
            func list() throws -> (status: Int32, output: String, json: [String: Any]?) {
                let json = queue.appendingPathComponent("linux-only-plan.json")
                try? FileManager.default.removeItem(at: json)
                let done = try #require(runProcess("/usr/bin/python3", [repository.appendingPathComponent("scripts/self-mutation-linux.py").path,
                                                                        "linux-only-keys", queue.path, "--json", json.path],
                                                   environment: environment))
                return (done.status, done.output, (try? Data(contentsOf: json)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] })
            }
            try plan(["--runner", "swiftpm", "--since", "abc"], head: head)
            let listed = try list()
            #expect(listed.status == 0 && listed.output.contains("1 mutants; only macOS: 2; not compared: 2"), "\(listed.output)")
            #expect(listed.json?["keys"] as? [String] == ["X"])
            #expect(listed.json?["notCompared"] as? [String] == ["L1", "T"])
            #expect(listed.json?["sameKeyAsMacOS"] as? [String] == ["X"])
            #expect(listed.json?["selection"] as? [String] == ["--since", "abc"])
            #expect(listed.json?["head"] as? String == head && listed.json?["builtFrom"] as? String == head)
            let made = ((try? String(contentsOf: calls, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
            #expect(made == [#"["list", "--format", "json", "--destination", "platform=Linux", "--since", "abc", "--"]"#,
                             #"["list", "--format", "json", "--destination", "platform=macOS", "--since", "abc", "--"]"#])
            try? FileManager.default.removeItem(at: calls)
            try plan(["--runner=swiftpm", "Sources/A.swift"], head: head)
            let files = try list()
            #expect(files.json?["keys"] as? [String] == ["X"] && files.json?["selection"] as? [String] == ["Sources/A.swift"])
            #expect(((try? String(contentsOf: calls, encoding: .utf8)) ?? "").contains(#""--", "Sources/A.swift"]"#))
            // Another option of run could make other mutants than the list: not listed, and the parts go on
            try plan(["--runner", "swiftpm", "--since", "abc", "--operators", "boundary"], head: head)
            let other = try list()
            #expect(other.status == 0 && other.output.contains("not listed, the selection holds --operators"), "\(other.output)")
            #expect(other.json?["keys"] as? [String] == [] && other.json?["notListed"] is String)
            // A listing that fails is not listed either
            environment["FAKE_LISTS"] = #"{"platform=Linux": {"file": "Sources/A.swift", "mutants": []}}"#
            try plan(["--runner", "swiftpm", "--since", "abc"], head: head)
            let failed = try list()
            #expect(failed.status == 0 && failed.output.contains("not listed, xcmutate list for macOS ended with exit 1"),
                    "\(failed.output)")
            // Another tool than the plan's build
            try plan(["--runner", "swiftpm", "--since", "abc"], head: head, toolDigest: String(repeating: "f", count: 64))
            let replaced = try list()
            #expect(replaced.status == 2 && replaced.output.contains("not the tool that the plan built"), "\(replaced.output)")
            try plan(["--runner", "swiftpm", "--since", "abc"], head: String(repeating: "0", count: 40))
            let elsewhere = try list()
            #expect(elsewhere.status == 2 && elsewhere.output.contains("not at the plan's commit"), "\(elsewhere.output)")
        }
    }

    /// The keys run with self-mutation.sh, --runner swiftpm, `#if` evaluated for Linux and --only, with the plan's tool;
    /// no key, no run.
    @Test func runsTheKeysOfCodeThatOnlyLinuxCompiles() throws {
        try withTemporaryDirectory { directory in
            let (repository, head) = try Self.repository(directory)
            let calls = directory.appendingPathComponent("calls.jsonl")
            try writeExecutable(#"""
            #!/usr/bin/python3
            import json, os, sys
            with open(os.environ["FAKE_CALLS"], "a") as f:
                f.write(json.dumps([sys.argv[1:], os.environ["XCMUTATE_BIN"], os.environ.get("SELF_MUTATION_BUILT_FROM"),
                                    os.environ["SELF_MUTATION_OUT"]]) + "\n")
            sys.exit(3)
            """#, to: repository.appendingPathComponent("scripts/self-mutation.sh"))
            let plan = directory.appendingPathComponent("linux-only-plan.json")
            let out = directory.appendingPathComponent("out")
            let tool = directory.appendingPathComponent("xcmutate")
            try "the plan's build\n".write(to: tool, atomically: true, encoding: .utf8)
            func run(_ keys: [String], toolDigest: String? = nil) throws -> (status: Int32, output: String) {
                try JSONSerialization.data(withJSONObject: ["keys": keys, "head": head, "tool": tool.path, "builtFrom": head,
                                                            "toolDigest": try toolDigest ?? Self.sha256(tool),
                                                            "selection": ["--since", "abc"]])
                    .write(to: plan)
                return try #require(runProcess("/usr/bin/python3", [repository.appendingPathComponent("scripts/self-mutation-linux.py").path,
                                                                    "run-linux-only", plan.path, out.path],
                                               environment: ["FAKE_CALLS": calls.path, "SELF_MUTATION_BUILT_FROM": "stale"]))
            }
            let replaced = try run(["L1"], toolDigest: String(repeating: "f", count: 64))
            #expect(replaced.status == 2 && replaced.output.contains("not the tool that the plan built"), "\(replaced.output)")
            #expect(!FileManager.default.fileExists(atPath: calls.path))
            let none = try run([])
            #expect(none.status == 0 && none.output.contains("nothing to run"), "\(none.output)")
            #expect(!FileManager.default.fileExists(atPath: calls.path))
            let two = try run(["L1", "L2"])
            #expect(two.status == 3, "\(two.output)")
            let call = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: calls)) as? [Any])
            #expect(call[0] as? [String] == ["--runner", "swiftpm", "--destination", "platform=Linux", "--since", "abc",
                                             "--only", "L1", "--only", "L2"])
            #expect(call[1] as? String == tool.path && call[2] as? String == head)
            #expect((call[3] as? String).map { URL(fileURLWithPath: $0).lastPathComponent } == "out")
        }
    }

    /// Killed, Survived and NotReached of code that only Linux compiles are decided on Linux; the other verdicts are
    /// listed. Only a whole run with `#if` evaluated for Linux, at the commit of the keys and with exactly those keys
    /// is classified.
    @Test func decidesTheCodeThatOnlyLinuxCompiles() throws {
        try withTemporaryDirectory { directory in
            let (repository, head) = try Self.repository(directory)
            let plan = directory.appendingPathComponent("linux-only-plan.json")
            func write(_ keys: [String], notListed: String? = nil, notCompared: [String] = []) throws {
                var body: [String: Any] = ["keys": keys, "head": head, "tool": "/t/xcmutate", "onlyMacOS": 4,
                                           "sameKeyAsMacOS": keys.contains("L2") ? ["L2"] : [], "selection": ["--since", "abc"]]
                if let notListed { body["notListed"] = notListed }
                body["notCompared"] = notCompared
                try JSONSerialization.data(withJSONObject: body).write(to: plan)
            }
            let verdicts = [("L1", "Killed"), ("L2", "Survived"), ("L3", "NotReached"), ("L4", "Crash")]
            let arguments = ["--runner", "swiftpm", "--destination", "platform=Linux", "--since", "abc"]
                + verdicts.flatMap { ["--only", $0.0] }
            let linux: [String: Any] = ["generator": ["platform Linux"]]
            try write(verdicts.map(\.0))
            let out = try Self.result(directory, "linux-only", arguments: arguments, head: head, verdicts: verdicts, report: linux)
            let json = directory.appendingPathComponent("linux-only.json")
            let decided = try Self.run(repository, ["classify-linux-only", plan.path, out.path, "--json", json.path])
            #expect(decided.status == 0, "\(decided.output)")
            #expect(decided.output.contains(": 4 mutants (and 4 in code that only macOS compiles, left to macOS)"), "\(decided.output)")
            #expect(decided.output.contains("- 1 Killed, decided on Linux\n- 1 Survived, decided on Linux\n  - Sources/A.swift:1  L2\n- 1 NotReached"),
                    "\(decided.output)")
            #expect(decided.output.contains("- not decided: Crash at Sources/A.swift:1"), "\(decided.output)")
            #expect(decided.output.contains("- 1 of them have the key of a mutant in macOS's branch"), "\(decided.output)")
            let written = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: json)) as? [String: Any])
            #expect((written["decided"] as? [String: Any])?.keys.sorted() == ["Killed", "NotReached", "Survived"])
            #expect((written["notDecided"] as? [Any])?.count == 1)

            let cases: [(String, [String: Any], [String: Any], [(String, String)], String)] = [
                ("mac", [:], ["generator": ["platform macOS"]], verdicts, "for the platform macOS, not for Linux"),
                ("elsewhere", ["head": "other"], linux.merging(["commit": ["sha": "other"]]) { $1 }, verdicts,
                 "was made at other, and the keys at"),
                ("fewer", [:], linux, Array(verdicts.dropLast()), "1 missing, 0 not listed; first: L4"),
                ("more", [:], linux, verdicts + [("L5", "Killed")], "0 missing, 1 not listed; first: L5"),
                ("failed", ["exitStatus": 1], linux, verdicts, "ended with exit 1"),
                // Fewer tests than every test that the run keeps: Survived and NotReached would not stand
                ("narrower", ["arguments": arguments + ["--only-testing", "MutatorCoreTests/Foo"]], linux, verdicts,
                 "other arguments than run-linux-only gives"),
                // Without the listing's selection the tool may make other mutants (its limits come after it)
                ("whole files", ["arguments": arguments.filter { $0 != "--since" && $0 != "abc" }], linux, verdicts,
                 "other arguments than run-linux-only gives"),
            ]
            for (name, record, report, verdicts, expected) in cases {
                let out = try Self.result(directory, name, arguments: arguments, head: head, verdicts: verdicts,
                                          record: record, report: report)
                let refused = try Self.run(repository, ["classify-linux-only", plan.path, out.path])
                #expect(refused.status == 2 && refused.output.contains(expected), "\(name): \(refused.output)")
            }
            // Exit 7 of a mutant that could not be run: the others are decided, and it is listed
            let unjudged = verdicts.dropLast() + [("L4", "RunnerError")]
            let seven = try Self.result(directory, "seven", arguments: arguments, head: head, verdicts: Array(unjudged),
                                        record: ["exitStatus": 7], report: linux)
            let taken = try Self.run(repository, ["classify-linux-only", plan.path, seven.path])
            #expect(taken.status == 0 && taken.output.contains("- 1 Survived, decided on Linux")
                    && taken.output.contains("- not decided: RunnerError at Sources/A.swift:1 (the mutant could not be run"),
                    "\(taken.output)")
            // Exit 7 without such a mutant (something else was missing)
            let other = try Self.result(directory, "seven-other", arguments: arguments, head: head, verdicts: verdicts,
                                        record: ["exitStatus": 7], report: linux)
            let refusedSeven = try Self.run(repository, ["classify-linux-only", plan.path, other.path])
            #expect(refusedSeven.status == 2 && refusedSeven.output.contains("exit 7 and no mutant that could not be run"),
                    "\(refusedSeven.output)")
            // No such code in the selection, or a selection that was not listed: nothing to read
            try write([])
            let none = try Self.run(repository, ["classify-linux-only", plan.path, directory.appendingPathComponent("missing").path])
            #expect(none.status == 0 && none.output.contains(": 0 mutants"), "\(none.output)")
            // Mutants that only the Linux listing makes, without a branch that macOS leaves out at their place: named, not run
            try write([], notCompared: ["T"])
            let notCompared = try Self.run(repository, ["classify-linux-only", plan.path, directory.appendingPathComponent("missing").path])
            #expect(notCompared.status == 0 && notCompared.output.contains("not run: 1 mutant(s) that only the Linux listing makes") && notCompared.output.contains("    T\n"), "\(notCompared.output)")
            try write([], notListed: "the selection holds --operators")
            let unlisted = try Self.run(repository, ["classify-linux-only", plan.path, directory.appendingPathComponent("missing").path])
            #expect(unlisted.status == 0 && unlisted.output.contains("not run, the selection holds --operators"), "\(unlisted.output)")
            // Keys were listed, and the run gave nothing
            try write(["L1"])
            let missing = try Self.run(repository, ["classify-linux-only", plan.path, directory.appendingPathComponent("missing").path])
            #expect(missing.status == 2 && missing.output.contains("no readable"), "\(missing.output)")
        }
    }
}
