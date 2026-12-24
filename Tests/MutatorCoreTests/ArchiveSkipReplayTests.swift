import Foundation
import Testing

/// scripts/archive-skip-replay.py: which pull requests a rule could exempt from the Linux archive jobs. Offline: it
/// answers from the files of scripts/fixtures/archive-skip, or reads diffs of a git repository made by the test.
@Suite struct ArchiveSkipReplayTests {
    static let script = repositoryRoot.appendingPathComponent("scripts/archive-skip-replay.py").path
    static let fixtures = repositoryRoot.appendingPathComponent("scripts/fixtures/archive-skip")
    /// Twenty pull requests merged before 0.22.0, as recorded (only the archive and required jobs kept)
    static let sample = fixtures.appendingPathComponent("sample-20.json").path
    static let sampleNumbers = [294, 285, 291, 279, 293, 292, 288, 287, 283, 277, 274, 276, 281, 268, 269, 272, 258,
                                271, 252, 256]
    static let cases = fixtures.appendingPathComponent("cases.json").path
    /// Closed pull requests in pages of 2, one of them merged long ago and updated since
    static let merged = fixtures.appendingPathComponent("merged.json").path

    static func run(_ arguments: [String], pageSize: Int = 100) throws -> (status: Int32, output: String) {
        try #require(runProcess("/usr/bin/python3", [script] + arguments, environment: [
            "CI_TIMING_GH": "/nonexistent/gh", "CI_TIMING_PAGE_SIZE": String(pageSize),
        ]))
    }

    static func json(_ arguments: [String], pageSize: Int = 100) throws -> [String: Any] {
        let result = try run(arguments + ["--json", "-"], pageSize: pageSize)
        #expect(result.status == 0, "\(result.output)")
        // Warnings on standard error ("ci-timing: ... the cause stays unknown") come first in the same output
        let json = result.output.split(separator: "\n", omittingEmptySubsequences: false)
            .drop { !$0.hasPrefix("{") }.joined(separator: "\n")
        return try #require(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
    }

    static func pulls(_ report: [String: Any]) -> [Int: [String: Any]] {
        Dictionary(uniqueKeysWithValues: (report["pulls"] as? [[String: Any]] ?? []).map { ($0["number"] as! Int, $0) })
    }

    static func rule(_ report: [String: Any], _ name: String) -> [String: Any] {
        ((report["totals"] as? [String: Any])?["rules"] as? [String: Any])?[name] as? [String: Any] ?? [:]
    }

    static func decision(_ item: [String: Any]?, _ rule: String) -> String? {
        ((item?["rules"] as? [String: Any])?[rule] as? [String: Any])?["decision"] as? String
    }

    static func reasons(_ item: [String: Any]?, _ rule: String) -> [String] {
        (((item?["rules"] as? [String: Any])?[rule] as? [String: Any])?["reasons"] as? [[String: Any]] ?? []).map {
            "\($0["why"] as? String ?? ""): \($0["path"] as? String ?? "-")"
        }
    }

    static func number(_ value: Any?) -> Int? { (value as? NSNumber).map { Int($0.doubleValue) } }

    @Test func theRecordedSampleSplitsAsReviewed() throws {
        let report = try Self.json(["--replay", Self.sample] + Self.sampleNumbers.flatMap { ["--pr", String($0)] })
        let pulls = Self.pulls(report)
        #expect(report["required"] as? [String] == ["linux (swift 6.3)", "linux (swift 6.4)"])
        #expect(Self.rule(report, "narrow")["eligible_pulls"] as? [Int] == [294, 285])
        #expect(Self.rule(report, "wide")["eligible_pulls"] as? [Int] == [294, 285, 277, 281, 269, 272, 258, 271, 252, 256])
        // Changes only to tests and the changelog leave out the archives under both rules
        for number in [294, 285] {
            #expect(Self.decision(pulls[number], "narrow") == "omit")
        }
        // Sources/, the workflow that runs the archive jobs, and a file that no rule names need them
        #expect(Self.reasons(pulls[291], "wide").contains("packaging input: Sources/MutatorRunner/Xcode.swift"))
        #expect(Self.reasons(pulls[279], "wide").contains("packaging input: .github/workflows/ci.yml"))
        #expect(Self.reasons(pulls[293], "wide") == ["not covered by the rule: xcmutate.accepted.json"])
        for number in [291, 279, 293] {
            #expect(Self.decision(pulls[number], "narrow") == "build")
            #expect(Self.decision(pulls[number], "wide") == "build")
        }
        // Twelve runs were on commits that a rebase replaced: they are counted, each decided by its own diff
        #expect((report["totals"] as? [String: Any])?["runs_on_replaced_commits"] as? Int == 12)
        let replaced = (pulls[277]?["runs"] as? [[String: Any]] ?? []).filter { $0["replaced_commit"] as? Bool == true }
        #expect(replaced.count == 2)
        let wide = Self.rule(report, "wide")
        #expect(wide["omitted_runs"] as? Int == 19)
        #expect(wide["omitted_archive_jobs"] as? Int == 40)
        #expect(Self.number(wide["omitted_archive_execution"]) == 18822)
        #expect((wide["hidden_failures"] as? [Any])?.isEmpty == true)
    }

    @Test func aFailedArchiveJobOfAnEligibleRunIsReported() throws {
        let report = try Self.json(["--replay", Self.cases, "--pr", "1"])
        let rule = Self.rule(report, "narrow")
        #expect(rule["eligible_pulls"] as? [Int] == [1])
        // A job that hit its time limit counts as a failure, also when it ended as cancelled with the annotation of
        // the limit, and also on a commit that a rebase replaced; so does a failure whose start time is missing.
        // Cancelled for another cause: one with an annotation of a cancellation (a newer push), one that ended long
        // before the limit. Not told apart: one cancelled long enough to have reached the limit with no annotation or
        // with one that names no cause, one still running, and a failure without a runner that no annotation explains.
        // One that its annotation says no runner took never ran, and is none of these
        let hidden = try #require(rule["hidden_failures"] as? [[String: Any]])
        #expect(hidden.map { $0["job"] as? Int } == [123, 124, 103, 108])
        #expect(hidden.map { $0["conclusion"] as? String } == ["timed_out", "cancelled at its time limit", "failure", "failure"])
        #expect(rule["cancelled_archive_jobs"] as? Int == 2)
        #expect((rule["unknown_archive_jobs"] as? [[String: Any]])?.map { $0["job"] as? Int } == [107, 113, 111, 109])
        // Execution only: the failed job 103 waited 3 minutes and ran 10; the later attempts count too
        #expect(Self.number(rule["omitted_archive_execution"]) == (45 + 45 + 10 + 8 + 9 + 1 + 44 + 1 + 44) * 60 + 60)
        #expect(rule["omitted_archive_jobs"] as? Int == 13)
        // Runs of the same branch name that are another pull request's are not counted: two of an earlier one (one of
        // them on the same commit) and two from a fork (one of them on the same commit)
        #expect(Self.pulls(report)[1]?["runs_left_out"] as? Int == 4)
        // Nor are those that could be another one's, counted apart: one that lists another pull request (a closed one
        // is no longer listed), one that lists this and another, and one that lists none and one that lists only this
        // one while another pull request from the same branch was open
        #expect(Self.pulls(report)[1]?["runs_not_told_apart"] as? Int == 4)
        // A run whose diff cannot be read is decided by no rule, and its failed archive job is listed apart
        let withoutDiff = try #require(((report["totals"] as? [String: Any])?["runs_without_diff"] as? [[String: Any]])?.only)
        #expect(withoutDiff["run"] as? Int == 21)
        #expect(withoutDiff["failed"] as? [Int] == [211])
        let runs = try #require(Self.pulls(report)[1]?["runs"] as? [[String: Any]])
        #expect(runs.map { $0["id"] as? Int } == [12, 10, 21])
        #expect(runs.map { $0["replaced_commit"] as? Bool } == [true, false, true])
        #expect(Self.number(runs[1]["to_required"]) == 7 * 60)
        #expect(runs[1]["to_archives"] is NSNull)    // an archive job had not ended
    }

    /// The script tells a cancellation from a stop at the time limit by the job's timeout-minutes in ci.yml
    @Test func theTimeLimitMatchesTheWorkflow() throws {
        let workflow = try String(contentsOf: repositoryRoot.appendingPathComponent(".github/workflows/ci.yml"), encoding: .utf8)
        let script = try String(contentsOfFile: Self.script, encoding: .utf8)
        let job = try #require(workflow.components(separatedBy: "\n  linux-archive:\n").dropFirst().first)
        let block = job.components(separatedBy: "\n  unit-tests:").first ?? job
        let minutes = try #require(block.split(separator: "\n").first { $0.contains("timeout-minutes:") }?
            .split(separator: ":").last?.trimmingCharacters(in: .whitespaces))
        #expect(script.contains("ARCHIVE_TIME_LIMIT = \(minutes) * 60"))
    }

    @Test func theRunsOfADeletedForkAreNotToldApart() throws {
        let pull = try #require(Self.pulls(Self.json(["--replay", Self.cases, "--pr", "4"]))[4])
        #expect((pull["runs"] as? [Any])?.isEmpty == true)
        #expect(pull["runs_not_told_apart"] as? Int == 1)
        #expect(Self.decision(pull, "narrow") == "omit")    // its diff is still decided
    }

    /// A file recorded from a replay holds the git results too, and gives the same report
    @Test func aReplayRecordedAgainGivesTheSameReport() throws {
        let copy = FileManager.default.temporaryDirectory.appendingPathComponent("archive-skip-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: copy) }
        let first = try Self.json(["--replay", Self.cases, "--pr", "1", "--pr", "3", "--record", copy.path])
        let again = try Self.json(["--replay", copy.path, "--pr", "1", "--pr", "3"])
        #expect(NSDictionary(dictionary: first["totals"] as? [String: Any] ?? [:])
                == NSDictionary(dictionary: again["totals"] as? [String: Any] ?? [:]))
        #expect(Self.rule(again, "narrow")["eligible_pulls"] as? [Int] == [1])
    }

    @Test func theLastMergedAreFoundPastAnOldPullRequestUpdatedLater() throws {
        let report = try Self.json(["--replay", Self.merged, "--merged", "2", "--required", "linux"], pageSize: 2)
        #expect((report["pulls"] as? [[String: Any]])?.map { $0["number"] as? Int } == [2, 1])
    }

    @Test func aDiffThatCannotBeReadOrAMissingRequiredJobIsNotGuessed() throws {
        let report = try Self.json(["--replay", Self.cases, "--merged", "2", "--pr", "3"])
        let pulls = Self.pulls(report)
        #expect(Array(pulls.keys).sorted() == [1, 2, 3])
        #expect(Self.decision(pulls[2], "wide") == "build")
        #expect(Self.reasons(pulls[2], "wide").first?.hasPrefix("diff unavailable: ") == true)
        #expect(Self.reasons(pulls[3], "narrow") == ["packaging input: Package.resolved"])
        // The open pull request's run has no job of 6.4: its time until required CI completed is unknown
        let run = try #require((pulls[3]?["runs"] as? [[String: Any]])?.only)
        #expect(run["to_required"] is NSNull)
    }

    // --- diffs of a repository made here -----------------------------------------------------------------------------

    final class Repository {
        let directory: URL

        init() throws {
            directory = FileManager.default.temporaryDirectory.appendingPathComponent("archive-skip-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try git(["init", "-q", "-b", "main"])
            try write("Sources/MutatorCore/A.swift", "let a = 1\n")
            try write("Package.resolved", "{}\n")
            try write("Tests/MutatorCoreTests/ATests.swift", "// a\n")
            try commit("base")
        }

        deinit { try? FileManager.default.removeItem(at: directory) }

        @discardableResult
        func git(_ arguments: [String]) throws -> String {
            // Without the machine's git configuration: signing or hooks there must not change what is committed here
            let result = try #require(runProcess("/usr/bin/git", ["-C", directory.path, "-c", "user.email=test@example.com",
                                                                  "-c", "user.name=Test", "-c", "commit.gpgsign=false"] + arguments,
                                                 environment: ["GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1"]))
            #expect(result.status == 0, "git \(arguments): \(result.output)")
            return result.output
        }

        func write(_ path: String, _ text: String) throws {
            let url = directory.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try text.write(to: url, atomically: true, encoding: .utf8)
        }

        func commit(_ message: String) throws {
            try git(["add", "-A"])
            try git(["commit", "-qm", message])
        }

        func classify(_ base: String = "main", _ head: String = "HEAD") throws -> [String: Any] {
            try ArchiveSkipReplayTests.json(["--clone", directory.path, "--base", base, "--head", head])
        }
    }

    @Test func aRenameFromSourcesToTestsCountsBothSides() throws {
        let repository = try Repository()
        try repository.git(["checkout", "-qb", "change"])
        try repository.git(["mv", "Sources/MutatorCore/A.swift", "Tests/MutatorCoreTests/A.swift"])
        try repository.commit("move")
        let result = try repository.classify()
        #expect(result["paths"] as? [String] == ["Sources/MutatorCore/A.swift", "Tests/MutatorCoreTests/A.swift"])
        #expect(Self.decision(result, "narrow") == "build")
        #expect(Self.reasons(result, "wide") == ["packaging input: Sources/MutatorCore/A.swift"])
    }

    @Test func aRenameInsideTestsLeavesOutTheArchives() throws {
        let repository = try Repository()
        try repository.git(["checkout", "-qb", "change"])
        try repository.git(["mv", "Tests/MutatorCoreTests/ATests.swift", "Tests/MutatorCoreTests/BTests.swift"])
        try repository.write("docs/usage.md", "usage\n")
        try repository.commit("move")
        let result = try repository.classify()
        #expect(Self.decision(result, "narrow") == "omit")
        #expect(Self.decision(result, "wide") == "omit")
    }

    @Test func aChangedLockfileOrThePolicyItselfNeedsTheArchives() throws {
        let repository = try Repository()
        try repository.git(["checkout", "-qb", "change"])
        try repository.write("Package.resolved", "{\"pins\": []}\n")
        try repository.write("Tests/MutatorCoreTests/ArchiveSkipReplayTests.swift", "// changed\n")
        try repository.write("scripts/run-checks.py", "# changed\n")
        try repository.commit("lockfile")
        let result = try repository.classify()
        #expect(Self.reasons(result, "wide") == ["packaging input: Package.resolved",
                                                 "the policy itself: Tests/MutatorCoreTests/ArchiveSkipReplayTests.swift"])
        #expect(Self.reasons(result, "narrow").contains("not covered by the rule: scripts/run-checks.py"))
    }

    @Test func noMergeBaseMeansTheDiffIsUnavailable() throws {
        let repository = try Repository()
        try repository.git(["checkout", "-q", "--orphan", "unrelated"])
        try repository.git(["rm", "-rqf", "."])
        try repository.write("docs/usage.md", "usage\n")
        try repository.commit("unrelated")
        let result = try repository.classify()
        #expect(result["paths"] is NSNull)
        #expect(Self.decision(result, "narrow") == "build")
        #expect(Self.reasons(result, "wide").only?.hasPrefix("diff unavailable: no merge base of ") == true)
    }

    @Test func anEmptyDiffDecidesNothing() throws {
        let repository = try Repository()
        let result = try repository.classify("main", "main")
        #expect(Self.reasons(result, "wide") == ["no changed path: -"])
    }
}
