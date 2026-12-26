import Foundation
import Testing

/// scripts/self-mutation-queue.py: the parts of a split self-mutation run, taken by workers as background slots of
/// scripts/heavy-slot.py become free. The parts are run by a stand-in for scripts/self-mutation.sh and merged by a
/// stand-in for `xcmutate merge` (scripts/fixtures/self-mutation-queue), so that no test builds or mutates anything.
/// Each test copies the scripts into a git repository of its own (`repository`): the queue reads HEAD and the
/// uncommitted changes of the checkout its script is in, and this checkout is not a git repository in the work copy
/// of a self-mutation run, nor stays the same while other tests run.
@Suite struct SelfMutationQueueTests {
    static let fixtures = repositoryRoot.appendingPathComponent("scripts/fixtures/self-mutation-queue")
    /// The keys of the stand-in's selection
    static let keys = Set((0..<30).map { "K\($0)" })

    /// <directory>/repo: a git repository with one commit that holds the scripts the queue runs.
    @discardableResult
    static func repository(_ directory: URL) throws -> URL {
        let repository = directory.appendingPathComponent("repo")
        let scripts = repository.appendingPathComponent("scripts")
        if FileManager.default.fileExists(atPath: scripts.path) {
            return repository
        }
        try FileManager.default.createDirectory(at: scripts, withIntermediateDirectories: true)
        for name in ["self-mutation-queue.py", "heavy-slot.py", "self-mutation-record.py", "run-checks.py",
                     "self-mutation-evidence.py"] {
            try FileManager.default.copyItem(at: repositoryRoot.appendingPathComponent("scripts/\(name)"),
                                             to: scripts.appendingPathComponent(name))
        }
        try ".build/\n".write(to: repository.appendingPathComponent(".gitignore"), atomically: true, encoding: .utf8)
        for arguments in [["init", "-q"], ["add", "-A"], ["-c", "user.name=t", "-c", "user.email=t@example.invalid", "commit", "-qm", "scripts"]] {
            let result = try #require(runProcess("/usr/bin/git", ["-C", repository.path] + arguments))
            try #require(result.status == 0, "\(result.output)")
        }
        return repository
    }

    static func script(_ directory: URL) -> String {
        directory.appendingPathComponent("repo/scripts/self-mutation-queue.py").path
    }

    static func slots(_ directory: URL) -> String {
        directory.appendingPathComponent("repo/scripts/heavy-slot.py").path
    }

    static func environment(_ directory: URL, slots: Int = 4, seconds: Double = 0.3,
                            extra: [String: String] = [:]) -> [String: String] {
        _ = try? repository(directory)
        return ["XCMUTATE_HEAVY_LOCK": directory.appendingPathComponent("slot").path, "XCMUTATE_HEAVY_SLOTS": "\(slots)",
         "XCMUTATE_HEAVY_RESERVE": "1", "XCMUTATE_HEAVY_MAX_LOAD": "1000000",
         "XCMUTATE_HEAVY_LOG": directory.appendingPathComponent("slot.log").path,
         "XCMUTATE_HEAVY_CONF": directory.appendingPathComponent("slot.conf").path,
         "SELF_MUTATION_QUEUE_COMMAND": fixtures.appendingPathComponent("fake-self-mutation.py").path,
         "SELF_MUTATION_QUEUE_INTERVAL": "0.1", "XCMUTATE_BIN": fixtures.appendingPathComponent("fake-xcmutate.py").path,
         "FAKE_SECONDS": "\(seconds)"].merging(extra) { $1 }
    }

    /// Runs the queue of the repository that `environment` (of `environment(_:)`) belongs to.
    static func run(_ arguments: [String], _ environment: [String: String]) throws -> (status: Int32, output: String) {
        try #require(runProcess("/usr/bin/python3", [script(of: environment)] + arguments, environment: environment))
    }

    static func script(of environment: [String: String]) throws -> String {
        let lock = try #require(environment["XCMUTATE_HEAVY_LOCK"])
        return script(URL(fileURLWithPath: lock).deletingLastPathComponent())
    }

    /// Starts the script in a process group of its own (so that a signal can reach it and its parts as Ctrl-C would),
    /// with every signal unblocked and the default action of those the script handles, as from a shell: a child
    /// inherits the signals that the test process blocks or ignores across exec, and in the Linux jobs of CI the
    /// script did not stop on SIGTERM or SIGINT without this (as in SelfMutationCheckTests).
    static func start(_ arguments: [String], _ environment: [String: String], output: URL? = nil) throws -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-c", """
            import os, signal, sys
            signal.pthread_sigmask(signal.SIG_SETMASK, [])
            for s in (signal.SIGTERM, signal.SIGHUP, signal.SIGINT):
                signal.signal(s, signal.SIG_DFL)
            os.setpgid(0, 0)
            os.execv(sys.executable, [sys.executable] + sys.argv[1:])
            """, try script(of: environment)] + arguments
        process.environment = ProcessInfo.processInfo.environment.merging(environment) { $1 }
        if let output {
            FileManager.default.createFile(atPath: output.path, contents: nil)
            let handle = try FileHandle(forWritingTo: output)
            process.standardOutput = handle
            process.standardError = handle
        } else {
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
        }
        try process.run()
        return process
    }

    static func waitUntil(_ seconds: Double, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition() && Date() < deadline {
            usleep(50_000)
        }
        return condition()
    }

    static func events(_ queue: URL) throws -> [[String: Any]] {
        let text = try String(contentsOf: queue.appendingPathComponent("queue.log"), encoding: .utf8)
        return text.split(separator: "\n").compactMap {
            try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]
        }
    }

    /// The keys of the merged report, each as often as it occurs.
    static func mergedKeys(_ queue: URL) throws -> [String] {
        let data = try Data(contentsOf: queue.appendingPathComponent("merged/report.json"))
        let report = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let results = try #require(report["results"] as? [[String: Any]])
        return results.compactMap { ($0["mutant"] as? [String: Any])?["key"] as? String }
    }

    static func states(_ queue: URL, _ environment: [String: String]) throws -> [String: String] {
        let result = try run(["status", queue.path, "--json"], environment)
        let json = try #require(JSONSerialization.jsonObject(with: Data(result.output.utf8)) as? [String: Any])
        let states = try #require(json["states"] as? [String: [String: String]])
        return states.mapValues { $0["state"] ?? "" }
    }

    /// Several workers that start at once, from `run` and from `work` in other processes, claim every part once.
    @Test func workersThatClaimAtOnceRunEveryPartOnce() throws {
        try withTemporaryDirectory { directory in
            let queue = directory.appendingPathComponent("queue")
            // The parts run until every worker holds one (#507): on a loaded Mac, the first workers could otherwise run
            // every part before the others start
            let hold = directory.appendingPathComponent("hold")
            try Data().write(to: hold)
            let environment = Self.environment(directory, slots: 6, seconds: 0.1, extra: ["FAKE_HOLD": hold.path])
            let log = directory.appendingPathComponent("run.log")
            let runner = try Self.start(["run", queue.path, "--parts", "6", "--workers", "3", "--", "Sources/A.swift"], environment, output: log)
            #expect(Self.waitUntil(30) { FileManager.default.fileExists(atPath: queue.appendingPathComponent("plan.json").path) })
            let extra = try (0..<2).map { _ in try Self.start(["work", queue.path], environment) }
            // Every worker, the two of `work` too, holds a part (a part's shell takes its slot after the queue logs its
            // start): of 6 slots, background parts may hold 5, one per worker
            let taken = { (1...6).filter { FileManager.default.fileExists(atPath: directory.appendingPathComponent($0 == 1 ? "slot" : "slot\($0)").path) }.count }
            #expect(Self.waitUntil(60) { taken() == 5 })
            try FileManager.default.removeItem(at: hold)
            for process in [runner] + extra {
                process.waitUntilExit()
            }
            #expect(runner.terminationStatus == 0, "\((try? String(contentsOf: log, encoding: .utf8)) ?? "")")
            let starts = try Self.events(queue).filter { $0["event"] as? String == "start" }
            let parts = starts.compactMap { $0["part"] as? Int }
            #expect(parts.sorted() == Array(1...6), "\(starts)")
            #expect(Set(starts.compactMap { $0["worker"] as? String }).count > 1)
            #expect(try Self.states(queue, environment).values.allSatisfy { $0 == "done" })

            let merged = try Self.run(["merge", queue.path], environment)
            #expect(merged.status == 0, "\(merged.output)")
            #expect(merged.output.contains("30 mutants: 30 Killed"), "\(merged.output)")
            let keys = try Self.mergedKeys(queue)
            #expect(keys.count == Self.keys.count && Set(keys) == Self.keys)
            let selection = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: queue.appendingPathComponent("merged/selection.json"))) as? [String: Any])
            #expect(selection["arguments"] as? [String] == ["Sources/A.swift"])
            #expect(selection["mergedParts"] as? Int == 6)
            #expect(selection["exitStatus"] as? Int == 0)
        }
    }

    /// Background parts leave the reserved slot to a pull request, which takes it while they run. The parts run until
    /// the test removes the file FAKE_HOLD, so that a loaded Mac, on which the steps below take longer, does not end
    /// them in the middle (#503).
    @Test func aPullRequestTakesTheReservedSlotDuringTheRun() throws {
        try withTemporaryDirectory { directory in
            let queue = directory.appendingPathComponent("queue")
            let hold = directory.appendingPathComponent("hold")
            try Data().write(to: hold)
            let environment = Self.environment(directory, slots: 3, seconds: 0.1, extra: ["FAKE_HOLD": hold.path])
            let runner = try Self.start(["run", queue.path, "--parts", "4", "--workers", "3", "--", "Sources/A.swift"], environment)
            let taken = { ["slot", "slot2", "slot3"].filter { FileManager.default.fileExists(atPath: directory.appendingPathComponent($0).path) }.count }
            // Two of the three slots go to parts; the third stays free while the third part waits for a slot
            #expect(Self.waitUntil(30) { taken() == 2 })
            usleep(300_000)
            #expect(taken() == 2)
            // In a shell that releases what it took, so that a slot taken by mistake does not stay with the test
            let background = try #require(runProcess("/bin/sh", ["-c", "\"$0\" \"$1\" acquire --class background --no-wait 'another part'; r=$?; [ $r = 0 ] && \"$0\" \"$1\" release; exit $r", "/usr/bin/python3", Self.slots(directory)], environment: environment))
            #expect(background.status == 1, "\(background.output)")
            let pull = try #require(runProcess("/bin/sh", ["-c", "\"$0\" \"$1\" acquire --no-wait 'PR 1 checks' && \"$0\" \"$1\" release", "/usr/bin/python3", Self.slots(directory)], environment: environment))
            #expect(pull.status == 0, "\(pull.output)")
            #expect(taken() == 2)
            try FileManager.default.removeItem(at: hold)
            runner.waitUntilExit()
            #expect(runner.terminationStatus == 0)
            #expect(try Self.states(queue, environment).values.allSatisfy { $0 == "done" })
        }
    }

    /// A signal to `run` alone cuts the parts short; `run` again continues them with --resume, and the merged result
    /// holds every key once.
    @Test func anInterruptedRunIsContinuedAndMergedOnce() throws {
        try withTemporaryDirectory { directory in
            let queue = directory.appendingPathComponent("queue")
            // The parts run until the signal (FAKE_HOLD stays), however long a loaded Mac takes to start them (#503)
            let hold = directory.appendingPathComponent("hold")
            try Data().write(to: hold)
            let environment = Self.environment(directory, seconds: 0.1, extra: ["FAKE_HOLD": hold.path])
            let runner = try Self.start(["run", queue.path, "--parts", "6", "--workers", "3", "--", "Sources/A.swift"], environment)
            // Once the three parts have started (each has its selection.json) and the stand-in waits for its end
            #expect(Self.waitUntil(30) {
                (1...6).filter { FileManager.default.fileExists(atPath: queue.appendingPathComponent("part-\($0)/selection.json").path) }.count == 3
            })
            usleep(500_000)
            kill(runner.processIdentifier, SIGTERM)
            runner.waitUntilExit()
            #expect(runner.terminationStatus == 1)
            let cut = try Self.states(queue, environment)
            #expect(cut.values.filter { $0 == "interrupted" }.count == 3 && cut.values.filter { $0 == "pending" }.count == 3, "\(cut)")
            let early = try Self.run(["merge", queue.path], environment)
            #expect(early.status == 2 && early.output.contains("not every part is done"), "\(early.output)")
            #expect(!FileManager.default.fileExists(atPath: queue.appendingPathComponent("merged").path))

            let again = try Self.run(["run", queue.path], Self.environment(directory, seconds: 0.2))
            #expect(again.status == 0, "\(again.output)")
            let starts = try Self.events(queue).filter { $0["event"] as? String == "start" }
            #expect(starts.filter { $0["resume"] as? Bool == true }.count == 3)
            let merged = try Self.run(["merge", queue.path], environment)
            #expect(merged.status == 0, "\(merged.output)")
            let keys = try Self.mergedKeys(queue)
            #expect(keys.count == Self.keys.count && Set(keys) == Self.keys)
            // The parts that were cut short and continued make a merged result that its manifest validates
            let valid = try Self.evidence(["validate", queue.appendingPathComponent("merged").path])
            #expect(valid.status == 0, "\(valid.output)")
        }
    }

    // --- the evidence of a merged result (scripts/self-mutation-evidence.py) -------------------------------------

    static let evidenceScript = repositoryRoot.appendingPathComponent("scripts/self-mutation-evidence.py").path

    static func evidence(_ arguments: [String]) throws -> (status: Int32, output: String) {
        try #require(runProcess("/usr/bin/python3", [evidenceScript] + arguments))
    }

    static func json(_ url: URL) throws -> [String: Any] {
        try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    }

    static func write(_ object: Any, _ url: URL) throws {
        try JSONSerialization.data(withJSONObject: object).write(to: url)
    }

    /// Writes the manifest of `queue` again from its files, as a merge would: a change made before it is then bound
    /// by the digests, so that only the other checks can find it.
    static func rewriteManifest(_ queue: URL) throws {
        let code = """
            import importlib.machinery, importlib.util, json, sys
            loader = importlib.machinery.SourceFileLoader("evidence", sys.argv[1])
            spec = importlib.util.spec_from_file_location("evidence", sys.argv[1], loader=loader)
            m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
            json.dump(m.manifest_of(sys.argv[2], "2026-12-25T00:00:00Z"), open(sys.argv[2] + "/merged/manifest.json", "w"))
            """
        let result = try #require(runProcess("/usr/bin/python3", ["-c", code, evidenceScript, queue.path]))
        try #require(result.status == 0, "\(result.output)")
    }

    /// A merged split of 3 parts in `directory`/queue, and a whole run of the same selection beside it
    /// (`directory`/whole) whose results are those that the stand-in gives every key.
    static func mergedAndWhole(_ directory: URL) throws -> (queue: URL, whole: URL, head: String) {
        let queue = directory.appendingPathComponent("queue")
        let environment = environment(directory, seconds: 0.1)
        let ran = try run(["run", queue.path, "--parts", "3", "--workers", "2", "--", "Sources/A.swift"], environment)
        try #require(ran.status == 0, "\(ran.output)")
        let merged = try run(["merge", queue.path], environment)
        try #require(merged.status == 0, "\(merged.output)")
        let head = try #require(json(queue.appendingPathComponent("plan.json"))["head"] as? String)
        let whole = directory.appendingPathComponent("whole")
        try FileManager.default.createDirectory(at: whole, withIntermediateDirectories: true)
        try write(["arguments": ["Sources/A.swift"], "head": head, "since": NSNull(), "sinceCommit": NSNull(),
                   "builtFromHead": true, "exitStatus": 0], whole.appendingPathComponent("selection.json"))
        // In another order than the merged report's: the order does not count
        let results = keys.sorted().reversed().map { ["mutant": ["key": $0], "status": "Killed", "durationSeconds": 2] }
        try write(["results": results, "commit": ["sha": head], "interrupted": false, "pendingKeys": [String]()],
                  whole.appendingPathComponent("report.json"))
        return (queue, whole, head)
    }

    /// A copy of the merged split, changed by `change`, and what `validate` says of it.
    static func validated(_ directory: URL, _ name: String, _ arguments: [String] = [],
                          _ change: (URL) throws -> Void) throws -> (status: Int32, output: String) {
        let copy = directory.appendingPathComponent(name)
        try FileManager.default.copyItem(at: directory.appendingPathComponent("queue"), to: copy)
        try change(copy)
        return try evidence(["validate", copy.appendingPathComponent("merged").path] + arguments)
    }

    /// A merged result agrees with a whole run of the same selection, key by key, whatever the order; a reference
    /// that was altered on purpose is reported key by key, and results of another commit or selection are refused.
    @Test func aMergedResultIsComparedWithAWholeRun() throws {
        try withTemporaryDirectory { directory in
            let (queue, whole, head) = try Self.mergedAndWhole(directory)
            let merged = queue.appendingPathComponent("merged").path
            let same = try Self.evidence(["compare", whole.path, merged])
            #expect(same.status == 0 && same.output.contains("the results agree"), "\(same.output)")

            // The mismatch report: one verdict changed, one key dropped and one given twice in the reference
            var report = try Self.json(whole.appendingPathComponent("report.json"))
            var results = try #require(report["results"] as? [[String: Any]])
            results = results.filter { ($0["mutant"] as? [String: Any])?["key"] as? String != "K2" }.map { result in
                var result = result
                if (result["mutant"] as? [String: Any])?["key"] as? String == "K1" { result["status"] = "Survived" }
                return result
            }
            results.append(["mutant": ["key": "K3"], "status": "Killed"])
            report["results"] = results
            try Self.write(report, whole.appendingPathComponent("report.json"))
            let json = directory.appendingPathComponent("comparison.json")
            let altered = try Self.evidence(["compare", whole.path, merged, "--json", json.path])
            #expect(altered.status == 1, "\(altered.output)")
            #expect(altered.output.contains("extra: K2") && altered.output.contains("changed: K1: Survived -> Killed")
                    && altered.output.contains("repeated in the reference: K3")
                    && altered.output.contains("the judgement differs"), "\(altered.output)")
            let comparison = try Self.json(json)
            #expect(comparison["equal"] as? Bool == false && comparison["extra"] as? [String] == ["K2"])
            #expect((comparison["changed"] as? [[String: String]])?.first?["key"] == "K1")

            // Another commit, another --since and another selection are refused, not compared
            var selection = try Self.json(whole.appendingPathComponent("selection.json"))
            selection["head"] = String(repeating: "f", count: 40)
            try Self.write(selection, whole.appendingPathComponent("selection.json"))
            let otherHead = try Self.evidence(["compare", whole.path, merged])
            #expect(otherHead.status == 2 && otherHead.output.contains("different commits"), "\(otherHead.output)")
            selection["head"] = head
            selection["sinceCommit"] = String(repeating: "b", count: 40)
            try Self.write(selection, whole.appendingPathComponent("selection.json"))
            #expect(try Self.evidence(["compare", whole.path, merged]).status == 2)
            selection["sinceCommit"] = NSNull()
            selection["arguments"] = ["Sources/A.swift", "Sources/B.swift"]
            try Self.write(selection, whole.appendingPathComponent("selection.json"))
            let otherSelection = try Self.evidence(["compare", whole.path, merged])
            #expect(otherSelection.status == 2 && otherSelection.output.contains("different selections"), "\(otherSelection.output)")
        }
    }

    /// `validate` takes only the merge of every part of the plan, unchanged since the merge; none of the altered sets
    /// passes.
    @Test func onlyTheMergeOfEveryPartIsValid() throws {
        try withTemporaryDirectory { directory in
            let (queue, _, head) = try Self.mergedAndWhole(directory)
            let manifest = try Self.json(queue.appendingPathComponent("merged/manifest.json"))
            #expect(manifest["version"] as? Int == 1)
            #expect((manifest["parts"] as? [[String: Any]])?.compactMap { $0["index"] as? Int } == [1, 2, 3])
            #expect(try Self.evidence(["validate", queue.appendingPathComponent("merged").path]).status == 0)

            func refused(_ name: String, _ expected: String, _ arguments: [String] = [], _ change: (URL) throws -> Void) throws {
                let result = try Self.validated(directory, name, arguments, change)
                #expect(result.status == 1 && result.output.contains(expected), "\(name): \(result.output)")
            }
            // A merge older than the manifest
            try refused("old", "no manifest.json") { try FileManager.default.removeItem(at: $0.appendingPathComponent("merged/manifest.json")) }
            try refused("version", "of version 0") { copy in
                var manifest = try Self.json(copy.appendingPathComponent("merged/manifest.json"))
                manifest["version"] = 0
                try Self.write(manifest, copy.appendingPathComponent("merged/manifest.json"))
            }
            // A part missing from the manifest, or named twice
            for (name, indices) in [("missing", [1, 3]), ("repeated", [1, 1, 3])] {
                try refused(name, "not each of 1 … 3 once") { copy in
                    var manifest = try Self.json(copy.appendingPathComponent("merged/manifest.json"))
                    let parts = try #require(manifest["parts"] as? [[String: Any]])
                    manifest["parts"] = indices.map { parts[$0 - 1] }
                    try Self.write(manifest, copy.appendingPathComponent("merged/manifest.json"))
                }
            }
            // Files changed after the merge: a part's report, the merged report, the plan
            try refused("part-changed", "part 2: report.json changed after the merge") { copy in
                var report = try Self.json(copy.appendingPathComponent("part-2/report.json"))
                report["interrupted"] = false
                report["note"] = "edited"
                try Self.write(report, copy.appendingPathComponent("part-2/report.json"))
            }
            try refused("merged-changed", "merged/report.json changed after the merge") { copy in
                var report = try Self.json(copy.appendingPathComponent("merged/report.json"))
                report["note"] = "edited"
                try Self.write(report, copy.appendingPathComponent("merged/report.json"))
            }
            try refused("plan-changed", "not the plan that was merged") { copy in
                var plan = try Self.json(copy.appendingPathComponent("plan.json"))
                plan["arguments"] = ["Sources/B.swift"]
                try Self.write(plan, copy.appendingPathComponent("plan.json"))
            }
            // Bound again by a manifest written after the change: a verdict that is not a part's
            try refused("verdict", "not the union of the parts' results") { copy in
                var report = try Self.json(copy.appendingPathComponent("merged/report.json"))
                var results = try #require(report["results"] as? [[String: Any]])
                results[0]["status"] = "Survived"
                report["results"] = results
                try Self.write(report, copy.appendingPathComponent("merged/report.json"))
                try Self.rewriteManifest(copy)
            }
            // A part cut short, with keys not run
            try refused("pending", "not a whole run of its share") { copy in
                var report = try Self.json(copy.appendingPathComponent("part-1/report.json"))
                var results = try #require(report["results"] as? [[String: Any]])
                let last = try #require((results.removeLast()["mutant"] as? [String: Any])?["key"] as? String)
                report["results"] = results
                report["pendingKeys"] = [last]
                report["interrupted"] = true
                try Self.write(report, copy.appendingPathComponent("part-1/report.json"))
                try Self.rewriteManifest(copy)
            }
            // A part of another split
            try refused("other-split", "its report is shard 2 of 4") { copy in
                var report = try Self.json(copy.appendingPathComponent("part-2/report.json"))
                report["shard"] = ["index": 2, "count": 4, "candidates": 30]
                try Self.write(report, copy.appendingPathComponent("part-2/report.json"))
                try Self.rewriteManifest(copy)
            }
            // As the release takes it: another candidate, and a tool not built from the candidate (XCMUTATE_BIN)
            try refused("other-candidate", "not at the candidate", ["--candidate", String(repeating: "c", count: 40)]) { _ in }
            try refused("other-tool", "not built from the candidate", ["--candidate", head]) { _ in }
        }
    }

    /// A worker added with more slots runs parts beside the first; a split that is going is never renumbered.
    @Test func moreSlotsAddWorkersButNeverRenumberTheSplit() throws {
        try withTemporaryDirectory { directory in
            let queue = directory.appendingPathComponent("queue")
            // Two slots: one for background parts. The parts run until the added worker holds one too (#507): on a loaded
            // Mac, the first worker could otherwise run every part before the second starts
            let hold = directory.appendingPathComponent("hold")
            try Data().write(to: hold)
            let runner = try Self.start(["run", queue.path, "--parts", "4", "--", "Sources/A.swift"],
                                        Self.environment(directory, slots: 2, seconds: 0.1, extra: ["FAKE_HOLD": hold.path]))
            #expect(Self.waitUntil(30) {
                (try? Self.events(queue).filter { $0["event"] as? String == "start" }.count) == 1
            })
            let renumbered = try Self.run(["run", queue.path, "--parts", "3"], Self.environment(directory))
            #expect(renumbered.status == 2 && renumbered.output.contains("never renumbered"), "\(renumbered.output)")
            let other = try Self.run(["run", queue.path, "--", "Sources/B.swift"], Self.environment(directory))
            #expect(other.status == 2 && other.output.contains("give no arguments to continue it"), "\(other.output)")
            // The first part holds its slot (its shell takes it after the queue logs its start), so that the added
            // worker's part does not take the one slot that the first worker's limit leaves it
            let taken = { ["slot", "slot2", "slot3"].filter { FileManager.default.fileExists(atPath: directory.appendingPathComponent($0).path) }.count }
            #expect(Self.waitUntil(60) { taken() == 1 })
            // Three slots: a second background part may run
            let added = try Self.start(["work", queue.path], Self.environment(directory, slots: 3, seconds: 0.1, extra: ["FAKE_HOLD": hold.path]))
            // Both parts hold their slots
            #expect(Self.waitUntil(60) { taken() == 2 })
            try FileManager.default.removeItem(at: hold)
            added.waitUntilExit()
            #expect(added.terminationStatus == 0)
            runner.waitUntilExit()
            let events = try Self.events(queue)
            // The times parts held slots: from the acquisition to the end
            let held = events.filter { $0["event"] as? String == "end" }.compactMap { event -> (Double, Double)? in
                guard let from = event["acquired"] as? Double, let to = event["time"] as? Double else { return nil }
                return (from, to)
            }
            #expect(held.count == 4, "\(events)")
            let most = held.map { span in held.filter { $0.0 <= span.0 && span.0 < $0.1 }.count }.max()
            #expect(most == 2, "\(events)")
            #expect(Set(events.compactMap { $0["event"] as? String == "start" ? $0["part"] as? Int : nil }) == [1, 2, 3, 4])
        }
    }

    /// A part that fails (no report) or is cut short twice by itself is not taken again until --retry-failed.
    @Test func failedPartsWaitForRetryFailed() throws {
        try withTemporaryDirectory { directory in
            let queue = directory.appendingPathComponent("queue")
            let fail = directory.appendingPathComponent("fail"), cut = directory.appendingPathComponent("cut")
            try "2".write(to: fail, atomically: true, encoding: .utf8)
            try "3 3".write(to: cut, atomically: true, encoding: .utf8)
            let environment = Self.environment(directory, seconds: 0.1, extra: ["FAKE_FAIL": fail.path, "FAKE_CUT": cut.path])
            let first = try Self.run(["run", queue.path, "--parts", "3", "--workers", "1", "--", "Sources/A.swift"], environment)
            #expect(first.status == 1, "\(first.output)")
            #expect(try Self.states(queue, environment) == ["1": "done", "2": "failed", "3": "failed"])
            let status = try Self.run(["status", queue.path], environment)
            #expect(status.output.contains("ended with exit 1 without a report"), "\(status.output)")
            #expect(status.output.contains("cut short 2 times without a signal"), "\(status.output)")
            let refused = try Self.run(["merge", queue.path], environment)
            #expect(refused.status == 2 && refused.output.contains("part 2 failed"), "\(refused.output)")
            // Without --retry-failed nothing waits
            let idle = try Self.run(["run", queue.path, "--workers", "1"], environment)
            #expect(idle.status == 1)
            let retried = try Self.run(["run", queue.path, "--workers", "1", "--retry-failed"], environment)
            #expect(retried.status == 0, "\(retried.output)")
            let merged = try Self.run(["merge", queue.path], environment)
            #expect(merged.status == 0, "\(merged.output)")
            #expect(Set(try Self.mergedKeys(queue)) == Self.keys)
        }
    }

    /// Parts stopped before their report (in a build or baseline) start again from the beginning, not as failed.
    @Test func aPartStoppedBeforeItsReportStartsAgain() throws {
        try withTemporaryDirectory { directory in
            let queue = directory.appendingPathComponent("queue")
            let hold = directory.appendingPathComponent("hold")    // the parts run until the signal (#503)
            try Data().write(to: hold)
            let environment = Self.environment(directory, seconds: 0.1, extra: ["FAKE_STOP_BEFORE_REPORT": "1", "FAKE_HOLD": hold.path])
            let runner = try Self.start(["run", queue.path, "--parts", "2", "--workers", "2", "--", "Sources/A.swift"], environment)
            #expect(Self.waitUntil(30) {
                (1...2).allSatisfy { FileManager.default.fileExists(atPath: queue.appendingPathComponent("part-\($0)/selection.json").path) }
            })
            usleep(500_000)
            kill(runner.processIdentifier, SIGINT)
            runner.waitUntilExit()
            let stopped = try Self.run(["status", queue.path], environment)
            #expect(stopped.output.contains("part 1: interrupted (stopped before its report"), "\(stopped.output)")
            // Part 1's journal records a mutant (killed in its mutant phase without a report): continued from it
            let journal = queue.appendingPathComponent("part-1/work/journal")
            try FileManager.default.createDirectory(at: journal, withIntermediateDirectories: true)
            // The journal of part 2 is that of an earlier attempt (written before the part's last start): not continued
            let earlier = queue.appendingPathComponent("part-2/work/journal")
            try FileManager.default.createDirectory(at: earlier, withIntermediateDirectories: true)
            try #"{"header": {"startedAt": "2000-01-01T00:00:00Z"}}\#n{"settled": {"key": "K1"}}\#n"#.write(to: earlier.appendingPathComponent("observations.jsonl"), atomically: true, encoding: .utf8)
            try #"{"header": {"startedAt": "2999-01-01T00:00:00Z"}}\#n{"settled": {"key": "K0"}}\#n"#.write(to: journal.appendingPathComponent("observations.jsonl"), atomically: true, encoding: .utf8)
            let again = try Self.run(["run", queue.path], Self.environment(directory, seconds: 0.1))
            #expect(again.status == 0, "\(again.output)")
            let starts = try Self.events(queue).filter { $0["event"] as? String == "start" }
            let modes = Dictionary(grouping: starts) { $0["part"] as? Int ?? 0 }.mapValues { $0.compactMap { $0["mode"] as? String } }
            #expect(modes == [1: ["start", "resume"], 2: ["start", "restart"]], "\(modes)")
        }
    }

    /// A part with a whole report but no exit status (its script was killed after the report) cannot be resumed: it
    /// starts again from the beginning, and is failed when that keeps happening.
    @Test func aWholeReportWithoutAnExitStatusStartsAgain() throws {
        try withTemporaryDirectory { directory in
            let queue = directory.appendingPathComponent("queue")
            let environment = Self.environment(directory, seconds: 0.1)
            let first = try Self.run(["run", queue.path, "--parts", "1", "--workers", "1", "--", "Sources/A.swift"], environment)
            #expect(first.status == 0, "\(first.output)")
            // As if the script had been killed between the report and the record of its exit status
            let selection = queue.appendingPathComponent("part-1/selection.json")
            var record = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: selection)) as? [String: Any])
            record.removeValue(forKey: "exitStatus")
            try JSONSerialization.data(withJSONObject: record).write(to: selection)
            #expect(try Self.states(queue, environment) == ["1": "interrupted"])
            let again = try Self.run(["run", queue.path, "--workers", "1"], environment)
            #expect(again.status == 0, "\(again.output)")
            let modes = try Self.events(queue).filter { $0["event"] as? String == "start" }.compactMap { $0["mode"] as? String }
            #expect(modes == ["start", "restart"], "\(modes)")
        }
    }

    /// A part stopped in its last check (`stoppedCheck`) is started again, not continued: --resume cannot complete
    /// that check. A part whose report says that a resume could not repeat it (`checksNotRepeated`) is failed (#474).
    @Test func aPartStoppedInItsLastCheckStartsAgain() throws {
        try withTemporaryDirectory { directory in
            let queue = directory.appendingPathComponent("queue")
            let environment = Self.environment(directory, seconds: 0.1)
            let first = try Self.run(["run", queue.path, "--parts", "1", "--workers", "1", "--", "Sources/A.swift"], environment)
            #expect(first.status == 0, "\(first.output)")
            let path = queue.appendingPathComponent("part-1/report.json")
            var report = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: path)) as? [String: Any])
            report["interrupted"] = true
            report["timeLimitReached"] = true
            report["stoppedCheck"] = "finalBaseline"
            try JSONSerialization.data(withJSONObject: report).write(to: path)
            #expect(try Self.states(queue, environment) == ["1": "interrupted"])
            let again = try Self.run(["run", queue.path, "--workers", "1"], environment)
            #expect(again.status == 0, "\(again.output)")
            let modes = try Self.events(queue).filter { $0["event"] as? String == "start" }.compactMap { $0["mode"] as? String }
            #expect(modes == ["start", "restart"], "\(modes)")

            // Killed in its last checks, without a report: its journal says that it reached them, so it is not resumed
            let journal = queue.appendingPathComponent("part-1/work/journal/observations.jsonl")
            let selection = queue.appendingPathComponent("part-1/selection.json")
            let started = try #require((try JSONSerialization.jsonObject(with: Data(contentsOf: selection)) as? [String: Any])?["startedAt"] as? String)
            try FileManager.default.createDirectory(at: journal.deletingLastPathComponent(), withIntermediateDirectories: true)
            func hasObservations(_ lines: [String]) throws -> String {
                try Data((["{\"header\":{\"startedAt\":\"\(started)\"}}"] + lines).joined(separator: "\n").appending("\n").utf8).write(to: journal)
                let code = """
                import importlib.util, sys
                spec = importlib.util.spec_from_file_location("queue", sys.argv[1])
                module = importlib.util.module_from_spec(spec)
                spec.loader.exec_module(module)
                print(module.journal_has_observations(sys.argv[2], 1))
                """
                let result = try #require(runProcess("/usr/bin/python3", ["-I", "-c", code, try Self.script(of: environment), queue.path]))
                return result.output.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            #expect(try hasObservations([#"{"settled":{"key":"k"}}"#]) == "True")
            #expect(try hasObservations([#"{"settled":{"key":"k"}}"#, #"{"checksStarted":{"workers":[0]}}"#]) == "False")

            var resumed = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: path)) as? [String: Any])
            resumed["checksNotRepeated"] = ["worker 2"]
            try JSONSerialization.data(withJSONObject: resumed).write(to: path)
            #expect(try Self.states(queue, environment) == ["1": "failed"])
        }
    }

    /// A worker that is killed leaves its part running in its shell, which keeps the slot and the claim until the
    /// part ends; then the split goes on.
    @Test func aPartOutlivesItsKilledWorkerAndKeepsItsSlot() throws {
        try withTemporaryDirectory { directory in
            let queue = directory.appendingPathComponent("queue")
            // The part runs until the test has seen it outlive its worker (#507)
            let hold = directory.appendingPathComponent("hold")
            try Data().write(to: hold)
            let environment = Self.environment(directory, seconds: 0.1, extra: ["FAKE_HOLD": hold.path])
            let planned = try Self.run(["run", queue.path, "--parts", "2", "--workers", "1", "--", "Sources/A.swift"],
                                       Self.environment(directory, seconds: 0.1, extra: ["SELF_MUTATION_QUEUE_COMMAND": "/usr/bin/false"]))
            // A command that ends without starting the part: the part fails after two such ends, not in a loop
            #expect(planned.status == 1)
            #expect(try Self.states(queue, environment) == ["1": "failed", "2": "failed"])
            try FileManager.default.removeItem(at: queue.appendingPathComponent("queue.log"))
            for part in ["part-1", "part-2"] {
                try? FileManager.default.removeItem(at: queue.appendingPathComponent(part))
            }
            let worker = try Self.start(["work", queue.path], environment)
            let slot = directory.appendingPathComponent("slot").path
            #expect(Self.waitUntil(30) {
                FileManager.default.fileExists(atPath: queue.appendingPathComponent("part-1/selection.json").path)
            })
            kill(worker.processIdentifier, SIGKILL)
            worker.waitUntilExit()
            #expect(FileManager.default.fileExists(atPath: slot))
            #expect(try Self.states(queue, environment)["1"] == "running")
            try FileManager.default.removeItem(at: hold)
            #expect(Self.waitUntil(60) { !FileManager.default.fileExists(atPath: slot) })
            let rest = try Self.run(["run", queue.path, "--workers", "1"], Self.environment(directory, seconds: 0.1))
            #expect(rest.status == 0, "\(rest.output)")
            #expect(try Self.states(queue, environment).values.allSatisfy { $0 == "done" })
        }
    }

    /// --retry-failed gives a failed part one more start, whatever the number of workers.
    @Test func aRetryIsUsedOnce() throws {
        try withTemporaryDirectory { directory in
            let queue = directory.appendingPathComponent("queue")
            let fail = directory.appendingPathComponent("fail")
            try "2 2 2".write(to: fail, atomically: true, encoding: .utf8)
            let environment = Self.environment(directory, seconds: 0.1, extra: ["FAKE_FAIL": fail.path])
            _ = try Self.run(["run", queue.path, "--parts", "2", "--workers", "1", "--", "Sources/A.swift"], environment)
            let retried = try Self.run(["run", queue.path, "--workers", "3", "--retry-failed"], environment)
            #expect(retried.status == 1, "\(retried.output)")
            let part2 = try Self.events(queue).filter { $0["event"] as? String == "start" && $0["part"] as? Int == 2 }
            #expect(part2.compactMap { $0["mode"] as? String } == ["start", "retry"], "\(part2)")
            #expect(try Self.states(queue, environment)["2"] == "failed")
        }
    }

    /// A part whose run ended with an error after its report (exit 7: mutants not judged) is failed, not done.
    @Test func aPartThatEndedWithAnErrorIsFailed() throws {
        try withTemporaryDirectory { directory in
            let queue = directory.appendingPathComponent("queue")
            let first = try Self.run(["run", queue.path, "--parts", "1", "--workers", "1", "--", "Sources/A.swift"],
                                     Self.environment(directory, seconds: 0.1, extra: ["FAKE_STATUS": "7"]))
            #expect(first.status == 1)
            let status = try Self.run(["status", queue.path], Self.environment(directory))
            #expect(status.output.contains("part 1: failed (ended with exit 7"), "\(status.output)")
            let retried = try Self.run(["run", queue.path, "--retry-failed"], Self.environment(directory, seconds: 0.1))
            #expect(retried.status == 0, "\(retried.output)")
        }
    }

    @Test func refusesArgumentsThatTheQueueGives() throws {
        try withTemporaryDirectory { directory in
            let queue = directory.appendingPathComponent("queue")
            let result = try Self.run(["run", queue.path, "--parts", "2", "--", "--shard", "1/2"], Self.environment(directory))
            #expect(result.status == 2 && result.output.contains("take no --shard or --resume"), "\(result.output)")
            let none = try Self.run(["run", queue.path], Self.environment(directory))
            #expect(none.status == 2 && none.output.contains("no plan"), "\(none.output)")
            // A directory in the checkout that git does not ignore would be copied into the parts' work copies
            let inside = try Self.repository(directory).appendingPathComponent("queue")
            let tracked = try Self.run(["run", inside.path, "--parts", "2", "--", "Sources/A.swift"], Self.environment(directory))
            #expect(tracked.status == 2 && tracked.output.contains("not ignored by git"), "\(tracked.output)")
            #expect(!FileManager.default.fileExists(atPath: inside.path))
            // A directory with files of an earlier split
            let used = directory.appendingPathComponent("used")
            try FileManager.default.createDirectory(at: used.appendingPathComponent("part-1"), withIntermediateDirectories: true)
            let reused = try Self.run(["run", used.path, "--parts", "2", "--", "Sources/A.swift"], Self.environment(directory))
            #expect(reused.status == 2 && reused.output.contains("holds files but no plan"), "\(reused.output)")
            // Options that leave each session of a part cut short or sampled
            let limited = try Self.run(["run", queue.path, "--parts", "2", "--", "Sources/A.swift", "--time-limit=30m"], Self.environment(directory))
            #expect(limited.status == 2 && limited.output.contains("no --time-limit"), "\(limited.output)")
            let gated = try Self.run(["run", queue.path, "--parts", "2", "--", "Sources/A.swift", "--fail-on-survived"], Self.environment(directory))
            #expect(gated.status == 2 && gated.output.contains("no gate (--fail-on-survived;"), "\(gated.output)")
            // self-mutation.sh takes its default files only without arguments, and each part gets --shard
            let defaults = try Self.run(["run", queue.path, "--parts", "2"], Self.environment(directory))
            #expect(defaults.status == 2 && defaults.output.contains("give the files or --since"), "\(defaults.output)")
            let runnerOnly = try Self.run(["plan", queue.path, "--parts", "2", "--", "--runner", "swiftpm"],
                                          Self.environment(directory))
            #expect(runnerOnly.status == 2 && runnerOnly.output.contains("give the files or --since"), "\(runnerOnly.output)")
        }
    }

    /// `plan` and `part`, as the jobs of a CI matrix use them: a plan without workers, then each part run on its own
    /// in the foreground (no slot, no claim), and the merge of a worker's parts, which validates. A part that is done
    /// is not run again, a part outside the plan is refused, and a plan is not made again with another number of
    /// parts.
    @Test func planAndPartRunASplitOneMachinePerPart() throws {
        try withTemporaryDirectory { directory in
            let queue = directory.appendingPathComponent("queue")
            let environment = Self.environment(directory, seconds: 0.1)
            let planned = try Self.run(["plan", queue.path, "--parts", "3", "--", "--runner", "swiftpm", "Sources/A.swift"],
                                       environment)
            #expect(planned.status == 0, "\(planned.output)")
            #expect(planned.output.contains("planned 3 parts of --runner swiftpm Sources/A.swift"), "\(planned.output)")
            #expect(try Self.states(queue, environment).values.allSatisfy { $0 == "pending" })
            for index in 1...3 {
                let part = try Self.run(["part", queue.path, "\(index)"], environment)
                #expect(part.status == 0, "\(part.output)")
                let record = try Self.json(queue.appendingPathComponent("part-\(index)/selection.json"))
                #expect(record["arguments"] as? [String] == ["--runner", "swiftpm", "Sources/A.swift", "--shard", "\(index)/3"])
            }
            // No slot was taken and no worker claimed a part
            #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent("slot.log").path))
            #expect(!FileManager.default.fileExists(atPath: queue.appendingPathComponent("part-1/claim.json").path))
            // Stopped after a whole report and before its exit status was recorded, with a journal: started again,
            // not continued (--resume refuses a run that left no mutant to run)
            let second = queue.appendingPathComponent("part-2")
            var record = try Self.json(second.appendingPathComponent("selection.json"))
            record.removeValue(forKey: "exitStatus")
            try JSONSerialization.data(withJSONObject: record).write(to: second.appendingPathComponent("selection.json"))
            let journal = second.appendingPathComponent("work/journal")
            try FileManager.default.createDirectory(at: journal, withIntermediateDirectories: true)
            try (#"{"header":{"startedAt":"\#(try #require(record["startedAt"] as? String))"}}"# + "\n" + #"{"settled":{"key":"k"}}"# + "\n")
                .write(to: journal.appendingPathComponent("observations.jsonl"), atomically: true, encoding: .utf8)
            let restarted = try Self.run(["part", queue.path, "2"], environment)
            #expect(restarted.status == 0, "\(restarted.output)")
            #expect(try Self.json(second.appendingPathComponent("selection.json"))["arguments"] as? [String]
                    == ["--runner", "swiftpm", "Sources/A.swift", "--shard", "2/3"])
            // A failed part (exit 7: mutants that could not be run) asked for again starts from the beginning, as a
            // rerun of a CI job asks for it
            let third = queue.appendingPathComponent("part-3/selection.json")
            var failed = try Self.json(third)
            failed["exitStatus"] = 7
            try JSONSerialization.data(withJSONObject: failed).write(to: third)
            let retried = try Self.run(["part", queue.path, "3"], environment)
            #expect(retried.status == 0 && retried.output.contains("part 3 failed"), "\(retried.output)")
            #expect(try Self.json(third)["exitStatus"] as? Int == 0)
            let again = try Self.run(["part", queue.path, "2"], environment)
            #expect(again.status == 0 && again.output.contains("part 2 is done already"), "\(again.output)")
            let outside = try Self.run(["part", queue.path, "4"], environment)
            #expect(outside.status == 2 && outside.output.contains("not one of the plan's parts"), "\(outside.output)")
            let renumbered = try Self.run(["plan", queue.path, "--parts", "4"], environment)
            #expect(renumbered.status == 2 && renumbered.output.contains("never renumbered"), "\(renumbered.output)")
            // The parts are merged, but a run with --runner swiftpm is not the check of macOS (exit 1, which the
            // workflow lets through to classify)
            let merged = try Self.run(["merge", queue.path], environment)
            #expect(merged.status == 1 && merged.output.contains("--runner swiftpm is not this check"), "\(merged.output)")
            #expect(Set(try Self.mergedKeys(queue)) == Self.keys)
            let valid = try Self.evidence(["validate", queue.appendingPathComponent("merged").path])
            #expect(valid.status == 0, "\(valid.output)")
        }
    }

    /// A part cut short is continued. A continuation that fails is the call's failure, and does not throw away what
    /// the part judged: the next call continues it again.
    @Test func aContinuationThatFailsIsContinuedAgain() throws {
        try withTemporaryDirectory { directory in
            let queue = directory.appendingPathComponent("queue")
            let cut = directory.appendingPathComponent("cut"), fail = directory.appendingPathComponent("fail")
            try "1".write(to: cut, atomically: true, encoding: .utf8)
            let environment = Self.environment(directory, seconds: 0.1, extra: ["FAKE_CUT": cut.path, "FAKE_FAIL": fail.path])
            #expect(try Self.run(["plan", queue.path, "--parts", "1", "--", "--runner", "swiftpm", "Sources/A.swift"],
                                 environment).status == 0)
            let first = try Self.run(["part", queue.path, "1"], environment)
            #expect(first.status == 130, "\(first.output)")
            // The continuation fails (as a build would) and leaves the run cut short; the next call continues it
            try "1".write(to: fail, atomically: true, encoding: .utf8)
            let failed = try Self.run(["part", queue.path, "1"], environment)
            #expect(failed.status == 1, "\(failed.output)")
            let second = try Self.run(["part", queue.path, "1"], environment)
            #expect(second.status == 0, "\(second.output)")
            let record = try Self.json(queue.appendingPathComponent("part-1/selection.json"))
            #expect((record["resumedAt"] as? [Any])?.count == 2, "\(record)")
            #expect(try Self.json(queue.appendingPathComponent("part-1/selection.json"))["exitStatus"] as? Int == 0)
        }
    }
}

/// scripts/self-mutation-split-replay.py: one selection split into n parts on the slots of heavy-slot.py.
@Suite struct SelfMutationSplitReplayTests {
    static let script = repositoryRoot.appendingPathComponent("scripts/self-mutation-split-replay.py").path

    /// Short arrivals take slots and count among the waits of pull requests; background lines are ignored.
    @Test func shortArrivalsAreReplayedWithThePullRequests() throws {
        try withTemporaryDirectory { directory in
            let arrivals = directory.appendingPathComponent("arrivals.txt")
            try "0 short 5\n0 foreground 5\n0 background 60\n".write(to: arrivals, atomically: true, encoding: .utf8)
            let result = try #require(runProcess("/usr/bin/python3", [Self.script, "--synthetic", "200", "--parts", "2", "--slots", "3",
                                                                       "--arrivals", arrivals.path, "--json"]))
            #expect(result.status == 0, "\(result.output)")
            let json = try #require(JSONSerialization.jsonObject(with: Data(result.output.utf8)) as? [String: Any])
            #expect((json["splits"] as? [[String: Any]])?.first?["pull_requests"] as? Int == 2, "\(result.output)")
        }
    }

    @Test func comparesSplitsOfARecordedSelection() throws {
        try withTemporaryDirectory { directory in
            // Eight mutants of a minute each, in a report of one session whose mutant phase took ten minutes, two of
            // them the first shared test process: the eight minutes are those of the mutants
            let results = (0..<8).map { #"{"mutant": {"key": "K\#($0)"}, "status": "Killed", "durationSeconds": 30}"# }
            let report = directory.appendingPathComponent("report.json")
            try #"{"results": [\#(results.joined(separator: ","))], "durations": {"mutantPhaseSeconds": 600, "breakdown": {"startupRunSeconds": 120}}}"#
                .write(to: report, atomically: true, encoding: .utf8)
            let result = try #require(runProcess("/usr/bin/python3", [Self.script, report.path, "--parts", "1,2,3", "--setup", "5", "--slots", "3", "--reserve", "1", "--json"]))
            #expect(result.status == 0, "\(result.output)")
            let json = try #require(JSONSerialization.jsonObject(with: Data(result.output.utf8)) as? [String: Any])
            #expect(json["mutants"] as? Int == 8)
            #expect(json["mutant_minutes"] as? Double == 8)
            #expect(json["background_slots"] as? Int == 2)
            let splits = try #require(json["splits"] as? [[String: Any]])
            #expect(splits.map { $0["machine"] as? Double } == [13, 18, 23])
            #expect(splits.map { $0["waves"] as? Int } == [1, 1, 2])
            let one = splits[0]
            #expect(one["wall"] as? Double == 13 && one["tail_idle_slot_minutes"] as? Double == 13)
            // Three parts in two background slots: the third starts when the first ends
            let three = splits[2]
            let longest = try #require(three["longest_part"] as? Double)
            #expect(try #require(three["wall"] as? Double) > longest)

            let shard = directory.appendingPathComponent("shard.json")
            try #"{"results": [], "shard": {"index": 1, "count": 2}}"#.write(to: shard, atomically: true, encoding: .utf8)
            let refused = try #require(runProcess("/usr/bin/python3", [Self.script, shard.path]))
            #expect(refused.status != 0 && refused.output.contains("a shard or a merged report"), "\(refused.output)")
        }
    }

    @Test func aSyntheticSelectionHasSlowOutliers() throws {
        let result = try #require(runProcess("/usr/bin/python3", [Self.script, "--synthetic", "200", "--parts", "3", "--json"]))
        #expect(result.status == 0, "\(result.output)")
        let json = try #require(JSONSerialization.jsonObject(with: Data(result.output.utf8)) as? [String: Any])
        #expect(json["mutants"] as? Int == 200)
        let minutes = try #require(json["mutant_minutes"] as? Double)
        // 85 % at 4 s, 13 % at 5 min and 2 % at 25 min would be about 241 minutes; the seed fixes the draw
        #expect(minutes > 180 && minutes < 300, "\(minutes)")
    }
}
