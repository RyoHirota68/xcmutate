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
}
