import Foundation
import Testing

/// scripts/regression-minutes.py: the minutes of each regression fixture from records of runs of regressions.yml, the
/// weight map made from them, and the replay of each run with only earlier runs' data.
@Suite struct RegressionMinutesTests {
    static let script = repositoryRoot.appendingPathComponent("scripts/regression-minutes.py").path

    /// A record of a run of `branch` whose batches ran these fixtures with these minutes; `planned` gives the planned
    /// minutes of each batch (default: none), `revisions` the git tree of each fixture's directory (default "r1").
    static func record(_ id: Int, attempt: Int = 1, conclusion: String = "success", title: String = "Regressions of main",
                       branch: String = "main", at time: String, image: String = "macos-26-arm64", xcode: String = "26.6",
                       batches: [[(String, Double)]], planned: [Double]? = nil,
                       revisions: [String: String] = [:]) -> [String: Any] {
        var jobs: [String: Any] = [:], results: [String: Any] = [:], plan: [[String: Any]] = [], allRevisions: [String: String] = [:]
        for (i, batch) in batches.enumerated() {
            let index = String(i + 1)
            var entry: [String: Any] = ["index": i + 1, "fixtures": batch.map(\.0)]
            if let planned { entry["minutes"] = planned[i] }
            plan.append(entry)
            jobs[index] = ["conclusion": "success", "created_at": "2026-12-24T10:00:00Z", "started_at": "2026-12-24T10:05:00Z",
                           "completed_at": time, "image": image, "image_version": "1", "xcode": xcode]
            results[index] = batch.map { ["fixture": $0.0, "status": "passed", "exit": 0, "minutes": $0.1, "line": "all regression checks passed"] }
            for (name, _) in batch { allRevisions[name] = revisions[name] ?? "r1" }
        }
        return ["format": 1, "run": id, "attempt": attempt, "conclusion": conclusion, "title": title, "head_branch": branch,
                "created_at": time, "run_started_at": "2026-12-24T10:00:00Z", "updated_at": "2026-12-24T10:50:00Z",
                "plan": ["batches": plan, "only": ""], "jobs": jobs, "results": results, "revisions": allRevisions]
    }

    static func write(_ records: [[String: Any]], to directory: URL) throws -> URL {
        let dir = directory.appendingPathComponent("records")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for (i, r) in records.enumerated() {
            try JSONSerialization.data(withJSONObject: r).write(to: dir.appendingPathComponent("run-\(i).json"))
        }
        return dir
    }

    /// A tree of fixtures with these names, outside git (the newest record's revisions count).
    static func tree(_ names: [String], in directory: URL) throws -> URL {
        let root = directory.appendingPathComponent("Regression")
        for name in names {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        return root
    }

    static func run(_ arguments: [String]) throws -> (status: Int32, output: String) {
        try #require(runProcess("/usr/bin/python3", [script] + arguments))
    }

    /// `weights`: its document (stdout) and the messages (stderr), apart.
    static func weights(_ root: URL, _ records: URL, _ extra: [String] = [], in directory: URL) throws -> (doc: [String: Any], output: String) {
        let out = directory.appendingPathComponent("weights.json")
        let result = try run(["--root", root.path, "weights", "--recordings", records.path, "--out", out.path] + extra)
        #expect(result.status == 0, "\(result.output)")
        let doc = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: out)) as? [String: Any])
        return (doc, result.output)
    }

    static func minutes(_ doc: [String: Any]) -> [String: Double] { doc["minutes"] as? [String: Double] ?? [:] }
    static func source(_ doc: [String: Any], _ name: String) -> String {
        ((doc["fixtures"] as? [String: Any])?[name] as? [String: Any])?["source"] as? String ?? ""
    }

    /// The run of #275 (two batches, run again once): planned 40.6 and 40.7 minutes, ran 34.0 and 22.9, and 28.5 and
    /// 28.4 when planned longest first with its own minutes.
    static var run275: [String: Any] { record(51667835469, attempt: 2, title: "Regressions of regressions-batches",
                                              branch: "regressions-batches", at: "2026-12-24T23:18:32Z", batches: [
        [("KillerSuitesFirst", 12.4), ("UnevenInOneTarget", 5.3), ("Shapes", 4.5), ("OnceOutsideGate", 3.6),
         ("DependentSuites", 3.1), ("StateAcrossSuites", 3.1), ("WorkCopyLeftover", 2.0)],
        [("FlakyOutsideReach", 3.0), ("InfectionWitness", 1.5), ("InlinableBodies", 5.4), ("LeftoverElsewhere", 4.2),
         ("SharedState", 3.3), ("HiddenByOtherSuite", 2.7), ("StateLeak", 1.7), ("ToolEnvironment", 1.1)],
    ], planned: [40.6, 40.7]) }

    @Test func reproducesTheArithmeticOfTheRunOf275() throws {
        try withTemporaryDirectory { directory in
            let records = try Self.write([Self.run275], to: directory)
            // A run of a pull request's branch counts only when asked for
            let mainOnly = try Self.run(["replay", "--recordings", records.path])
            #expect(mainOnly.output.contains("run-0.json: left out: a run of regressions-batches, not of main"), "\(mainOnly.output)")
            #expect(!mainOnly.output.contains("run 51667835469"), "\(mainOnly.output)")
            let result = try Self.run(["replay", "--recordings", records.path, "--all-branches"])
            #expect(result.status == 0, "\(result.output)")
            #expect(result.output.contains("run 51667835469 (attempt 2, 2026-12-24T23:18:32Z, macos-26-arm64, Xcode 26.6): 2 batches, 56.9 fixture-minutes"),
                    "\(result.output)")
            #expect(result.output.contains("as run: 34 / 22.9 min (longest 34, difference 11.1); planned 40.6 / 40.7"), "\(result.output)")
            #expect(result.output.contains("in-sample (its own minutes, not held out): 28.5 / 28.4 min (longest 28.5, difference 0.1)"),
                    "\(result.output)")
            // No earlier run: nothing to plan it with but the current minutes
            #expect(result.output.contains("none changed"), "\(result.output)")
            #expect(result.output.contains("elapsed 50 min (its last attempt), queue of the batches up to 5 min"), "\(result.output)")
            #expect(result.output.hasSuffix("keep the current minutes: the new weights planned 0 run(s) of two or more batches differently, 3 are needed\n"),
                    "\(result.output)")
        }
    }

    @Test func takesTheMedianOfEnoughSamplesAndKeepsTheRestAsTheyAre() throws {
        try withTemporaryDirectory { directory in
            // KillerSuitesFirst has current minutes (12.5); New has none
            let root = try Self.tree(["KillerSuitesFirst", "Shapes", "New", "Sparse"], in: directory)
            let runs = (1...4).map { i in
                Self.record(i, at: "2026-12-2\(i)T12:00:00Z", batches: [
                    [("KillerSuitesFirst", [9.0, 9.4, 30.0, 9.2][i - 1]), ("Sparse", 1.0)].filter { $0.0 != "Sparse" || i == 4 },
                    [("New", [2.0, 2.2, 2.2, 2.4][i - 1]), ("Shapes", 4.0), ("Gone", 1.0)],
                ])
            }
            let records = try Self.write(runs, to: directory)
            let (doc, output) = try Self.weights(root, records, in: directory)
            let minutes = Self.minutes(doc)
            // The median of the newest five: one outlier (30) does not move it
            #expect(minutes["KillerSuitesFirst"] == 9.3, "\(output)")
            #expect(Self.source(doc, "KillerSuitesFirst") == "measured")
            #expect(minutes["New"] == 2.2, "\(output)")
            // One sample: its current minutes; none and no current ones: the fallback
            #expect(minutes["Sparse"] == 8, "\(output)")
            #expect(Self.source(doc, "Sparse") == "fallback (only 1 of 3 samples)")
            // A name of the records that is not in the tree is left out; every fixture of the tree is in the map
            #expect(Set(minutes.keys) == ["KillerSuitesFirst", "Shapes", "New", "Sparse"])
            #expect((doc["left_out"] as? [String: String])?.keys.sorted() == ["Gone"])
            #expect(output.contains("KillerSuitesFirst: 9.3 (was 12.5), measured, runs 1, 2, 3, 4"), "\(output)")
            #expect(output.contains("before batch 1:") && output.contains("after batch 1:"), "\(output)")

            // --window 3: the newest three; --min-samples 5: more than there are
            let (narrow, _) = try Self.weights(root, records, ["--window", "3", "--min-samples", "3"], in: directory)
            #expect(Self.minutes(narrow)["KillerSuitesFirst"] == 9.4)
            let (few, _) = try Self.weights(root, records, ["--min-samples", "5"], in: directory)
            #expect(Self.minutes(few)["KillerSuitesFirst"] == 12.5)
            #expect(Self.source(few, "KillerSuitesFirst") == "current (only 4 of 5 samples)")
        }
    }

    @Test func countsOnlySamplesOfTheSameToolchainAndRevision() throws {
        try withTemporaryDirectory { directory in
            let root = try Self.tree(["Shapes", "StateLeak"], in: directory)
            var runs = (1...3).map { i in
                Self.record(i, at: "2026-12-2\(i)T12:00:00Z", xcode: "26.5", batches: [[("Shapes", 3.0)], [("StateLeak", 1.0)]])
            }
            // The newest run: another Xcode, and StateLeak changed
            runs += (4...6).map { i in
                Self.record(i, at: "2026-12-2\(i)T12:00:00Z", batches: [[("Shapes", 5.0)], [("StateLeak", 2.0)]],
                            revisions: ["StateLeak": i == 6 ? "r2" : "r1"])
            }
            let records = try Self.write(runs, to: directory)
            let (doc, output) = try Self.weights(root, records, in: directory)
            // Xcode 26.6 only: 5.0 three times
            #expect(Self.minutes(doc)["Shapes"] == 5, "\(output)")
            // Revision r2 (the newest record's) has one sample: StateLeak keeps its current minutes
            #expect(Self.minutes(doc)["StateLeak"] == 2.7, "\(output)")
            #expect(output.contains("the fixtures are not in a git repository: the samples of each fixture's newest recorded revision count"),
                    "\(output)")
            // Asked for the earlier toolchain
            let (earlier, _) = try Self.weights(root, records, ["--xcode", "26.5"], in: directory)
            #expect(Self.minutes(earlier)["Shapes"] == 3)
        }
    }

    /// In a git repository the tree at --ref decides: a fixture not committed there has no samples, whatever the records
    /// say, and a sample counts only while the fixture's runs in scripts/verify-regressions.sh are those it ran.
    @Test func countsOnlyTheRevisionCommittedAtTheRef() throws {
        try withTemporaryDirectory { directory in
            let repo = directory.appendingPathComponent("repo")
            let root = try Self.tree(["Shapes", "StateLeak"], in: repo.appendingPathComponent("Fixtures"))
            try "a\n".write(to: root.appendingPathComponent("Shapes/file"), atomically: true, encoding: .utf8)
            try "b\n".write(to: root.appendingPathComponent("StateLeak/file"), atomically: true, encoding: .utf8)
            let script = repo.appendingPathComponent("scripts/verify-regressions.sh")
            try FileManager.default.createDirectory(at: script.deletingLastPathComponent(), withIntermediateDirectories: true)
            let body = "  run Shapes reach Shapes --select-tests reach\n"
            try "#!/bin/sh\nfixture_Shapes() {\n\(body)}\n".write(to: script, atomically: true, encoding: .utf8)
            let git = { (arguments: [String]) throws -> String in
                let result = try #require(runProcess("/usr/bin/git", ["-C", repo.path, "-c", "user.name=t", "-c", "user.email=t@t"] + arguments))
                #expect(result.status == 0, "\(result.output)")
                return result.output.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            _ = try git(["init", "-q"])
            _ = try git(["add", "Fixtures/Regression/Shapes", "scripts"])
            _ = try git(["commit", "-q", "-m", "fixtures"])
            let shapes = try git(["rev-parse", "HEAD:Fixtures/Regression/Shapes"])
            let hash = try #require(runProcess("/usr/bin/python3", ["-c", "import hashlib,sys; print(hashlib.sha1(sys.argv[1].encode()).hexdigest())", body]))
                .output.trimmingCharacters(in: .whitespacesAndNewlines)
            let runs: [[String: Any]] = (1...3).map { i in
                var r = Self.record(i, at: "2026-12-2\(i)T12:00:00Z", batches: [[("Shapes", 3.0)], [("StateLeak", 1.0)]],
                                    revisions: ["Shapes": shapes, "StateLeak": "r1"])
                r["runs"] = ["Shapes": hash]
                return r
            }
            let records = try Self.write(runs, to: directory)
            let (doc, output) = try Self.weights(root, records, in: directory)
            #expect(Self.minutes(doc)["Shapes"] == 3, "\(output)")
            // Not committed: its current minutes, although three records have one revision of it
            #expect(Self.minutes(doc)["StateLeak"] == 2.7, "\(output)")
            #expect(output.contains("StateLeak: not committed at HEAD: no sample counts"), "\(output)")

            // Shapes gains a run: the samples measured before no longer count
            try "#!/bin/sh\nfixture_Shapes() {\n\(body)  run Shapes full Shapes\n}\n".write(to: script, atomically: true, encoding: .utf8)
            _ = try git(["commit", "-q", "-am", "another run"])
            let (after, afterOutput) = try Self.weights(root, records, in: directory)
            #expect(Self.minutes(after)["Shapes"] == 6, "\(afterOutput)")
            // The commit before still has the runs that were measured
            let (before, _) = try Self.weights(root, records, ["--ref", "HEAD~1"], in: directory)
            #expect(Self.minutes(before)["Shapes"] == 3)
            // A ref that names no commit stops the command instead of keeping every minute
            let wrong = try Self.run(["--root", root.path, "weights", "--recordings", records.path, "--ref", "no-such-ref"])
            #expect(wrong.status != 0 && wrong.output.contains("--ref no-such-ref: not a commit"), "\(wrong.output)")
        }
    }

    @Test func leavesOutRecordsThatDoNotCountWithTheReason() throws {
        try withTemporaryDirectory { directory in
            let good: [[(String, Double)]] = [[("A", 2.0)], [("B", 3.0)]]
            func with(_ change: (inout [String: Any]) -> Void) -> [String: Any] {
                var r = Self.record(1, at: "2026-12-21T12:00:00Z", batches: good)
                change(&r)
                return r
            }
            func results(_ rows: [[String: Any]]) -> (inout [String: Any]) -> Void {
                { r in var all = r["results"] as! [String: Any]; all["2"] = rows; r["results"] = all }
            }
            let row: (Any) -> [String: Any] = { ["fixture": "B", "status": "passed", "exit": 0, "minutes": $0] }
            let records: [(String, [String: Any])] = [
                ("the run's conclusion was failure", with { $0["conclusion"] = "failure" }),
                ("a run of one fixture", with { $0["title"] = "Regressions of main (only A)" }),
                ("a plan of one fixture", Self.record(1, at: "2026-12-21T12:00:00Z", batches: [[("A", 2.0)]])),
                ("batch 2: no results (the artifact regression-results-2 was missing or expired)",
                 with { r in var all = r["results"] as! [String: Any]; all["2"] = nil; r["results"] = all }),
                ("B: minutes -1.5 are not a finite number of 0 or more", with(results([row(-1.5)]))),
                ("B: minutes '3' are not a finite number of 0 or more", with(results([row("3")]))),
                ("B: not passed", with(results([["fixture": "B", "status": "failed", "exit": 1, "minutes": 3.0]]))),
                ("B: more than one result", with(results([row(3.0), row(3.0)]))),
                ("batch 2: a result for 'C', which the batch did not plan",
                 with(results([row(3.0), ["fixture": "C", "status": "passed", "exit": 0, "minutes": 1.0]]))),
                ("no result for B", with(results([]))),
                ("batch 2: runner image or Xcode unknown",
                 with { r in var jobs = r["jobs"] as! [String: Any]; var j = jobs["2"] as! [String: Any]; j["xcode"] = NSNull()
                     jobs["2"] = j; r["jobs"] = jobs }),
                ("the plan names a fixture twice: A",
                 with { r in r["plan"] = ["batches": [["index": 1, "fixtures": ["A"]], ["index": 2, "fixtures": ["A", "B"]]], "only": ""] }),
            ]
            let dir = directory.appendingPathComponent("records")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            for (i, (_, r)) in records.enumerated() {
                try JSONSerialization.data(withJSONObject: r).write(to: dir.appendingPathComponent(String(format: "run-%02d.json", i)))
            }
            // Not a number at all: JSON has no NaN, but Python reads one
            try #"{"format": 1, "run": 9, "conclusion": "success", "title": "", "plan": {"batches": [{"index": 1, "fixtures": ["A", "B"]}]}, "jobs": {"1": {"conclusion": "success", "image": "i", "xcode": "x"}}, "results": {"1": [{"fixture": "A", "status": "passed", "exit": 0, "minutes": NaN}]}}"#
                .write(to: dir.appendingPathComponent("run-nan.json"), atomically: true, encoding: .utf8)
            let result = try Self.run(["replay", "--recordings", dir.path])
            #expect(result.status == 0, "\(result.output)")
            for (i, (reason, _)) in records.enumerated() {
                #expect(result.output.contains(String(format: "run-%02d.json: left out: ", i) + reason), "\(reason)\n\(result.output)")
            }
            #expect(result.output.contains("run-nan.json: left out: A: minutes nan are not a finite number of 0 or more"), "\(result.output)")
            #expect(result.output.contains("keep the current minutes: the new weights planned 0 run(s)"), "\(result.output)")

            // A fixture that took less than 3 seconds has 0.0 minutes, and its run counts
            let fast = try Self.write([Self.record(1, at: "2026-12-21T12:00:00Z", batches: [[("A", 2.0)], [("B", 0.0)]])],
                                      to: directory.appendingPathComponent("fast"))
            let counted = try Self.run(["replay", "--recordings", fast.path])
            #expect(counted.output.contains("run 1 (attempt 1") && !counted.output.contains("left out"), "\(counted.output)")
        }
    }

    @Test func countsARunThatWasRunAgainOnce() throws {
        try withTemporaryDirectory { directory in
            let root = try Self.tree(["Shapes", "StateLeak"], in: directory)
            var runs = [Self.record(1, attempt: 1, at: "2026-12-21T12:00:00Z", batches: [[("Shapes", 1.0)], [("StateLeak", 1.0)]])]
            runs += (1...3).map { i in
                Self.record(i, attempt: 2, at: "2026-12-2\(i)T13:00:00Z", batches: [[("Shapes", 3.0)], [("StateLeak", 1.0)]])
            }
            let records = try Self.write(runs, to: directory)
            let (doc, output) = try Self.weights(root, records, in: directory)
            #expect(Self.minutes(doc)["Shapes"] == 3, "\(output)")
            #expect(((doc["fixtures"] as? [String: Any])?["Shapes"] as? [String: Any])?["runs"] as? [Int] == [1, 2, 3])
            #expect(output.contains("run-0.json: left out: attempt 1 of run 1, replaced by attempt 2"), "\(output)")
        }
    }

    @Test func replaysEachRunWithOnlyEarlierRunsAndSaysWhetherTheyImprove() throws {
        try withTemporaryDirectory { directory in
            // The current minutes put KillerSuitesFirst (12.5) alone against the rest; it really takes 4 minutes, and
            // New (not measured, 8) really takes 10
            let fixtures: [(String, Double)] = [("KillerSuitesFirst", 4.0), ("New", 10.0), ("Shapes", 6.0), ("StateLeak", 3.0),
                                                 ("ToolEnvironment", 2.0)]
            let runs = (1...6).map { i in
                Self.record(i, at: "2026-12-1\(i)T12:00:00Z", batches: [Array(fixtures.prefix(2)), Array(fixtures.dropFirst(2))])
            }
            let records = try Self.write(runs, to: directory)
            let json = directory.appendingPathComponent("replay.json")
            let result = try Self.run(["replay", "--recordings", records.path, "--json", json.path])
            #expect(result.status == 0, "\(result.output)")
            let doc = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: json)) as? [String: Any])
            let rows = try #require(doc["runs"] as? [[String: Any]])
            // The first three have fewer than three earlier samples: planned as with the current minutes
            #expect(rows.map { ($0["changed"] as? [String])?.isEmpty } == [true, true, true, false, false, false])
            #expect(rows.map { $0["planned_differently"] as? Bool } == [false, false, false, true, true, true])
            for row in rows.prefix(3) {
                #expect((row["candidate"] as? [String: Any])?["batches"] as? [String] == (row["current"] as? [String: Any])?["batches"] as? [String])
            }
            let longest: ([String: Any], String) -> Double? = { ($0[$1] as? [String: Any])?["longest"] as? Double }
            // The current minutes: KillerSuitesFirst and StateLeak against New, Shapes and ToolEnvironment, 7 / 18 as
            // measured; the measured minutes: New and StateLeak against the rest, 13 / 12
            #expect(rows.map { longest($0, "current") } == Array(repeating: 18, count: 6))
            #expect(rows.suffix(3).map { longest($0, "candidate") } == [13, 13, 13])
            #expect(rows.map { $0["total"] as? Double } == Array(repeating: 25, count: 6))
            #expect(doc["supported"] as? Bool == true)
            #expect(result.output.hasSuffix("the new weights shortened the longest batch by 15 min in all over 3 run(s) and lengthened it in none: a weight map from `weights` may be proposed\n"),
                    "\(result.output)")
        }
    }

    /// A stand-in for `gh api` with one run of main in two batches; with FAIL_LOG set, the log of that job fails.
    static func fakeGH(in directory: URL) throws -> URL {
        let bin = directory.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let gh = bin.appendingPathComponent("gh")
        try #"""
        #!/usr/bin/python3
        import io, json, os, sys, zipfile
        path = sys.argv[-1]
        def zipped(index, rows):
            buf = io.BytesIO()
            with zipfile.ZipFile(buf, "w") as z:
                z.writestr(f"results-{index}.json", json.dumps(rows))
            return buf.getvalue()
        row = lambda n, m: {"fixture": n, "status": "passed", "exit": 0, "minutes": m, "line": "ok"}
        ts = "2026-12-24T10:00:00.0000000Z "
        answers = {
            "workflows/regressions.yml/runs": {"workflow_runs": [{"id": 7, "run_attempt": 1, "display_title": "Regressions of main",
                "conclusion": "success", "head_sha": "abc", "head_branch": "main", "created_at": "2026-12-24T09:00:00Z",
                "run_started_at": "2026-12-24T09:00:00Z", "updated_at": "2026-12-24T10:00:00Z"}]},
            "runs/7/artifacts": {"artifacts": [{"name": "regression-results-1", "id": 51}, {"name": "regression-results-2", "id": 52},
                                               {"name": "xcmutate", "id": 50}]},
            "runs/7/jobs": {"jobs": [{"id": 1, "name": "plan", "conclusion": "success"},
                {"id": 2, "name": "regressions (1: A)", "conclusion": "success", "created_at": "2026-12-24T09:05:00Z",
                 "started_at": "2026-12-24T09:06:00Z", "completed_at": "2026-12-24T09:30:00Z"},
                {"id": 3, "name": "regressions (2: B)", "conclusion": "success", "created_at": "2026-12-24T09:05:00Z",
                 "started_at": "2026-12-24T09:07:00Z", "completed_at": "2026-12-24T09:20:00Z"}]},
            "jobs/1/logs": ts + "batch 1: A (about 5 min, timeout 30 min)\n" + ts + "batch 2: B (about 4 min, timeout 28 min)\n",
            "jobs/2/logs": ts + "Image: macos-26-arm64\n" + ts + "Version: 1.2\n" + ts + "Xcode 26.6\n",
            "jobs/3/logs": ts + "Image: macos-26-arm64\n" + ts + "Version: 1.2\n" + ts + "Xcode 26.6\n",
            "artifacts/51/zip": zipped(1, [row("A", 4.5)]),
            "artifacts/52/zip": zipped(2, [row("B", 3.5)]),
            "contents/scripts/verify-regressions.sh": "#!/bin/sh\nfixture_A() {\n  run A reach A\n}\n",
            "contents/Fixtures/Regression": [{"name": "A", "type": "dir", "sha": "ta"}, {"name": "B", "type": "dir", "sha": "tb"}],
        }
        for key, value in answers.items():
            if path.split("?")[0].endswith("/" + key):
                if key == "jobs/3/logs" and os.environ.get("FAIL_LOG"):
                    print("HTTP 502: Bad Gateway", file=sys.stderr)
                    sys.exit(1)
                out = value if isinstance(value, bytes) else (value if isinstance(value, str) else json.dumps(value)).encode()
                sys.stdout.buffer.write(out)
                sys.exit(0)
        print(f"unexpected: {path}", file=sys.stderr)
        sys.exit(1)
        """#.write(to: gh, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: gh.path)
        return bin
    }

    @Test func fetchRecordsARunOnlyWhenEveryCallItNeedsAnswered() throws {
        try withTemporaryDirectory { directory in
            let bin = try Self.fakeGH(in: directory)
            let out = directory.appendingPathComponent("records")
            let path = "\(bin.path):\(ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin")"
            let failed = try #require(runProcess("/usr/bin/python3", [Self.script, "fetch", "--out", out.path],
                                                 environment: ["PATH": path, "FAIL_LOG": "1"]))
            #expect(failed.status == 0, "\(failed.output)")
            #expect(failed.output.contains("run 7: not recorded (gh api ") && failed.output.contains("HTTP 502"), "\(failed.output)")
            #expect(!FileManager.default.fileExists(atPath: out.appendingPathComponent("run-7.json").path))

            // The next fetch tries it again
            let fetched = try #require(runProcess("/usr/bin/python3", [Self.script, "fetch", "--out", out.path], environment: ["PATH": path]))
            #expect(fetched.status == 0, "\(fetched.output)")
            #expect(fetched.output.contains("run 7: recorded\n"), "\(fetched.output)")
            let record = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: out.appendingPathComponent("run-7.json"))) as? [String: Any])
            #expect(record["revisions"] as? [String: String] == ["A": "ta", "B": "tb"])
            // The SHA-1 of the body of fixture_A(); B has no runs in it
            #expect((record["runs"] as? [String: String])?.keys.sorted() == ["A"])
            #expect(((record["jobs"] as? [String: Any])?["2"] as? [String: Any])?["xcode"] as? String == "26.6")
            let root = try Self.tree(["A", "B"], in: directory)
            let (doc, output) = try Self.weights(root, out, ["--min-samples", "1", "--window", "1"], in: directory)
            #expect(Self.minutes(doc) == ["A": 4.5, "B": 3.5], "\(output)")
        }
    }

    /// A run on a new toolchain is planned with the weights of the toolchain before it, as an adoption would plan it;
    /// a run of one batch says nothing about the weights and does not count.
    @Test func replaysWithTheEarlierToolchainAndLeavesOutRunsOfOneBatch() throws {
        try withTemporaryDirectory { directory in
            let fixtures: [(String, Double)] = [("KillerSuitesFirst", 4.0), ("New", 10.0), ("Shapes", 6.0), ("StateLeak", 3.0),
                                                 ("ToolEnvironment", 2.0)]
            var runs = (1...3).map { i in
                Self.record(i, at: "2026-12-1\(i)T12:00:00Z", xcode: "26.5", batches: [Array(fixtures.prefix(2)), Array(fixtures.dropFirst(2))])
            }
            runs.append(Self.record(4, at: "2026-12-14T12:00:00Z", xcode: "26.5", batches: [fixtures]))
            // Xcode 26.6 first appears here: its plan uses the samples of 26.5
            runs.append(Self.record(5, at: "2026-12-15T12:00:00Z", batches: [Array(fixtures.prefix(2)), Array(fixtures.dropFirst(2))]))
            let records = try Self.write(runs, to: directory)
            let json = directory.appendingPathComponent("replay.json")
            let result = try Self.run(["replay", "--recordings", records.path, "--json", json.path])
            let doc = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: json)) as? [String: Any])
            let rows = try #require(doc["runs"] as? [[String: Any]])
            #expect(rows.map { ($0["changed"] as? [String])?.isEmpty } == [true, true, true, false, false], "\(result.output)")
            #expect(rows.map { $0["planned_differently"] as? Bool } == [false, false, false, false, true], "\(result.output)")
            #expect(result.output.contains("(the same plan: not counted)"), "\(result.output)")
            #expect(doc["held_out"] as? Int == 1)
        }
    }

    @Test func fetchStopsWithAMessageWhenGHCannotRun() throws {
        try withTemporaryDirectory { directory in
            let result = try #require(runProcess("/usr/bin/python3", [Self.script, "fetch", "--out", directory.path],
                                                 environment: ["PATH": directory.path]))
            #expect(result.status != 0 && result.output.contains("the runs of regressions.yml could not be listed"), "\(result.output)")
            #expect(!result.output.contains("Traceback"), "\(result.output)")
        }
    }

    @Test func refusesAWindowSmallerThanTheSamplesNeeded() throws {
        let result = try Self.run(["weights", "--window", "2", "--min-samples", "3"])
        #expect(result.status != 0 && result.output.contains("--window at least --min-samples"), "\(result.output)")
    }
}
