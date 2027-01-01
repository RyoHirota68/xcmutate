import Foundation
import Testing

/// scripts/release-readiness.py, offline: it answers from scripts/fixtures/release-readiness, a base of answers for a
/// candidate with every check passed and cases that change some of them, and the recorded answers of 0.22.0.
@Suite struct ReleaseReadinessTests {
    static let script = repositoryRoot.appendingPathComponent("scripts/release-readiness.py").path
    static let fixtures = repositoryRoot.appendingPathComponent("scripts/fixtures/release-readiness")
    static let release = fixtures.appendingPathComponent("release-0.22.0.json").path
    static let now = "2026-12-30T12:00:00Z"

    struct Fixture {
        let candidate: String
        let other: String
        let base: [String: Any]
        let cases: [String: [String: Any]]
    }

    /// The cases, read from their file each time (a value with `Any` in it cannot be shared between tests).
    static var fixture: Fixture {
        let data = try! Data(contentsOf: fixtures.appendingPathComponent("cases.json"))
        let object = try! JSONSerialization.jsonObject(with: data) as! [String: Any]
        return Fixture(candidate: object["candidate"] as! String, other: object["other"] as! String,
                       base: object["base"] as! [String: Any], cases: object["cases"] as! [String: [String: Any]])
    }

    struct Result {
        let status: Int32
        let output: String
        let report: [String: Any]

        /// Every item of the report by name: version, ci, regressions and the release checks.
        var items: [String: [String: Any]] {
            let sections = report["sections"] as? [String: Any] ?? [:]
            let rows = ["version", "ci", "regressions", "checks"].flatMap { sections[$0] as? [[String: Any]] ?? [] }
            return Dictionary(rows.map { ($0["check"] as! String, $0) }) { a, _ in a }
        }

        /// The rows of the self-mutation of each merged pull request, by label (#<number>, or a short SHA).
        var pulls: [String: [String: Any]] {
            let rows = (report["sections"] as? [String: Any])?["pulls"] as? [[String: Any]] ?? []
            return Dictionary(rows.map { ($0["check"] as! String, $0) }) { a, _ in a }
        }

        func status(_ name: String) -> String? { items[name]?["status"] as? String }
        func reason(_ name: String) -> String { items[name]?["reason"] as? String ?? "" }
        var notPassed: [String: String] { items.filter { $0.value["status"] as? String != "passed" }.mapValues { $0["status"] as! String } }
    }

    /// Writes the base of answers with the case's changes into a directory of its own.
    static func replayFile(_ name: String, in directory: URL) throws -> String {
        let change = try #require(fixture.cases[name], "no case \(name)")
        var answers = fixture.base
        for key in ["facts", "responses"] {
            let merged = (answers[key] as? [String: Any] ?? [:]).merging(change[key] as? [String: Any] ?? [:]) { $1 }
            answers[key] = merged
        }
        // A case can take answers away: an answer that GitHub could not give
        if var responses = answers["responses"] as? [String: Any] {
            for path in change["remove"] as? [String] ?? [] { responses.removeValue(forKey: path) }
            answers["responses"] = responses
        }
        let path = directory.appendingPathComponent("\(name).json")
        try JSONSerialization.data(withJSONObject: answers).write(to: path)
        return path.path
    }

    static func run(_ replay: String, base: String = "v0.22.0", candidate: String? = nil, _ extra: [String] = [])
        throws -> Result {
        let arguments = [script, "--base", base, "--candidate", candidate ?? fixture.candidate, "--replay", replay,
                         "--now", now, "--json", "-"] + extra
        let result = try #require(runProcess("/usr/bin/python3", arguments,
                                             environment: ["RELEASE_READINESS_GH": "/nonexistent/gh"]))
        let object = (try? JSONSerialization.jsonObject(with: Data(result.output.utf8))) as? [String: Any]
        return Result(status: result.status, output: result.output, report: try #require(object, "\(result.output)"))
    }

    static func run(case name: String, _ extra: [String] = []) throws -> Result {
        try withTemporaryDirectory { directory in try run(replayFile(name, in: directory), extra) }
    }

    static func withTemporaryDirectory<T>(_ body: (URL) throws -> T) throws -> T {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("release-readiness-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        return try body(directory)
    }

    @Test func aCandidateWithEveryCheckPassedIsReady() throws {
        let result = try Self.run(case: "full")
        #expect(result.status == 0, "\(result.output)")
        #expect(result.report["ready"] as? Bool == true)
        #expect(result.notPassed.isEmpty, "\(result.notPassed)")
        #expect(result.report["commands"] as? [String] == [])
        let fixture = try #require(result.items["fixture"]?["decided_by"] as? [String: Any])
        #expect(fixture["commit"] as? String == Self.fixture.candidate)
        #expect((fixture["toolchain"] as? String)?.contains("Xcode 26.6") == true)
        #expect((fixture["inputs"] as? [String: Any])?["BASE"] as? String == "v0.22.0")
        #expect(result.reason("compare-reports").contains("fixture-one-process+fixture"))
        #expect(result.reason("compare-reports").contains("muter+muter-shared"))
        #expect(result.report["base_commit"] as? String == "ba5e" + String(repeating: "0", count: 36))
    }

    @Test func selfMutationCountsOnlyWithTheGivenBase() throws {
        let result = try Self.run(case: "changed-base")
        #expect(result.status == 1)
        #expect(result.notPassed == ["self-mutation": "stale"])
        #expect(result.reason("self-mutation").contains("compared with origin/main, not with v0.22.0"))
        // The same answers against another base: every self-mutation result is stale
        try Self.withTemporaryDirectory { directory in
            var answers = Self.fixture.base
            var facts = answers["facts"] as! [String: Any]
            facts["git v0.21.0 \(Self.fixture.candidate)"] = facts["git v0.22.0 \(Self.fixture.candidate)"]
            var git = facts["git v0.21.0 \(Self.fixture.candidate)"] as! [String: Any]
            git["baseCommit"] = Self.fixture.other
            git["baseVersion"] = "0.21.0"
            facts["git v0.21.0 \(Self.fixture.candidate)"] = git
            answers["facts"] = facts
            let path = directory.appendingPathComponent("other-base.json")
            try JSONSerialization.data(withJSONObject: answers).write(to: path)
            let other = try Self.run(path.path, base: "v0.21.0")
            #expect(other.status("self-mutation") == "stale")
            #expect(other.reason("self-mutation").contains("not with v0.21.0"))
        }
    }

    @Test func aJobOnAnotherCommitIsStaleWhateverTheTitle() throws {
        let mixed = try Self.run(case: "mixed-shas")
        #expect(mixed.notPassed == ["generated-programs": "stale", "public-corpus": "stale"])
        #expect(mixed.reason("public-corpus").contains("checked out 0ddba11"))
        let titled = try Self.run(case: "stale-title")
        #expect(titled.status == 1)
        for name in Self.fixture.base["facts"].flatMap({ ($0 as? [String: Any])?["git v0.22.0 \(Self.fixture.candidate)"] })
            .flatMap({ ($0 as? [String: Any])?["releaseNames"] as? [String] }) ?? [] {
            #expect(titled.status(name) == "stale", "\(name)")
        }
        #expect(titled.status("regressions") == "stale")
        let commands = titled.report["commands"] as? [String] ?? []
        #expect(commands.contains { $0.hasPrefix("gh workflow run checks.yml -f ref=\(Self.fixture.candidate) -f base=v0.22.0") })
        #expect(commands.contains("gh workflow run regressions.yml --ref main"))
    }

    @Test func aMissingMacOSResultIsToldApartFromAFailedOne() throws {
        let missing = try Self.run(case: "missing-macos")
        #expect(missing.status("unit-tests (macOS)") == "incomplete")
        #expect(missing.reason("unit-tests (macOS)").contains("never ran"))
        #expect(missing.status("ci") == "incomplete")
        let failed = try Self.run(case: "failed-macos")
        #expect(failed.status("unit-tests (macOS)") == "failed")
        #expect(failed.status("ci") == "failed")
        #expect(failed.status == 1 && missing.status == 1)
    }

    @Test func aRunOfOneFixtureDoesNotStandForTheRegressions() throws {
        let diagnostic = try Self.run(case: "diagnostic-fixture")
        #expect(diagnostic.notPassed == ["regressions": "incomplete"])
        #expect(diagnostic.reason("regressions").contains("one fixture"))
        let fewer = try Self.run(case: "fewer-fixtures")
        #expect(fewer.notPassed == ["regressions": "incomplete"])
        #expect(fewer.reason("regressions").contains("1 of 2 fixtures"))
    }

    @Test func aBatchedRunPassesWithALineForEveryFixtureInTheLogOfItsLastJob() throws {
        let batched = try Self.run(case: "batched")
        #expect(batched.status == 0, "\(batched.output)")
        #expect(batched.reason("regressions").contains("2 fixtures passed"))
        let fewer = try Self.run(case: "batched-fewer")
        #expect(fewer.notPassed == ["regressions": "incomplete"])
        #expect(fewer.reason("regressions").contains("missing: Beta"), "\(fewer.reason("regressions"))")
        // A fixture that failed in a run of it alone on the candidate is not hidden by a run of all that passed
        let failedAlone = try Self.run(case: "batched-one-fixture-failed")
        #expect(failedAlone.notPassed == ["regressions": "failed"], "\(failedAlone.output)")
        #expect(failedAlone.reason("regressions").contains("regressions (1: Beta)"), "\(failedAlone.reason("regressions"))")
        // A run whose job plan refused its inputs tested nothing, and a rerun would fail the same way
        let badInput = try Self.run(case: "batched-one-fixture-bad-input")
        #expect(badInput.status == 0, "\(badInput.output)")
        // Nor does a newest run of all fixtures that its plan refused: the run of all before it decides
        let newestRefused = try Self.run(case: "batched-newest-refused")
        #expect(newestRefused.status == 0, "\(newestRefused.output)")
        // A plan that failed without refusing an input (out of time, a checkout) is a failure
        let planFailed = try Self.run(case: "batched-newest-plan-failed")
        #expect(planFailed.notPassed == ["regressions": "failed"], "\(planFailed.output)")
        // A plan that failed only in a later attempt does not make the run one that tested nothing
        let refusedLater = try Self.run(case: "batched-newest-refused-after-a-failure")
        #expect(refusedLater.status("regressions") != "passed", "\(refusedLater.output)")
        // In a run of one fixture only the jobs of fixtures count: a build that failed ran no fixture
        let buildFailed = try Self.run(case: "batched-one-fixture-build-failed")
        #expect(buildFailed.status == 0, "\(buildFailed.output)")
        // ...but a fixture that failed in an earlier attempt of that run still counts
        let failedBefore = try Self.run(case: "batched-one-fixture-failed-then-build-failed")
        #expect(failedBefore.notPassed == ["regressions": "failed"], "\(failedBefore.output)")
        // ...also when the later attempt of the fixture's job started and was cancelled
        let cancelledLater = try Self.run(case: "batched-one-fixture-failed-then-cancelled")
        #expect(cancelledLater.notPassed == ["regressions": "failed"], "\(cancelledLater.output)")
        // ...while an attempt of it that still runs leaves the item running
        let rerunning = try Self.run(case: "batched-one-fixture-failed-then-rerunning")
        #expect(rerunning.notPassed == ["regressions": "running"], "\(rerunning.output)")
        // ...also when the run was listed as ended just before its rerun started
        let unlisted = try Self.run(case: "batched-one-fixture-failed-then-rerun-unlisted")
        #expect(unlisted.notPassed == ["regressions": "running"], "\(unlisted.output)")
        // The batches of a run older than the build's artifact (7 days) are run again with the build
        let longAgo = try Self.run(case: "batched-one-fixture-failed-long-ago")
        let longAgoCommands = longAgo.report["commands"] as? [String] ?? []
        #expect(longAgoCommands.contains("gh run rerun 199") && !longAgoCommands.contains("gh run rerun 199 --failed"),
                "\(longAgoCommands)")
        #expect((failedAlone.report["commands"] as? [String] ?? []).contains("gh run rerun 199 --failed"))
        // A name with a dot, which scripts/regression-batches.py allows
        let dotted = try Self.run(case: "batched-dotted-name")
        #expect(dotted.status == 0, "\(dotted.output)")
    }

    @Test func aFixtureJobWithoutARunnerIsNotAFailedRegression() throws {
        let result = try Self.run(case: "fixture-no-runner")
        #expect(result.notPassed == ["regressions": "incomplete"])
        #expect(result.reason("regressions").contains("regression (Beta)"))
    }

    @Test func aJobThatSucceededWithoutTheCheckLineLeavesItIncomplete() throws {
        let result = try Self.run(case: "interrupted-exit-0")
        #expect(result.notPassed == ["self-mutation": "incomplete"])
        #expect(result.reason("self-mutation").contains("without the check's line of result"))
        let start = result.report["timing"].flatMap { ($0 as? [String: Any])?["to_start"] as? [String] }
        #expect(start == ["self-mutation"])
    }

    @Test func aFailedOrUnstartedCheckIsNotReady() throws {
        let failed = try Self.run(case: "failed-check")
        #expect(failed.notPassed == ["muter": "failed", "compare-reports": "failed"])
        // A new run would not replace the failure: the failed jobs of its own run are run again, once explained
        let commands = failed.report["commands"] as? [String] ?? []
        #expect(commands.contains("gh run rerun 300 --failed"), "\(commands)")
        #expect(!commands.contains { $0.hasPrefix("gh workflow run checks.yml") }, "\(commands)")
        let never = try Self.run(case: "muter-never-ran")
        #expect(never.notPassed == ["muter": "incomplete", "muter-shared": "incomplete", "compare-reports": "incomplete"])
        #expect(never.reason("compare-reports").contains("not yet muter+muter-shared"))
        // Both halves of the pair and compare-reports start again together
        let timing = try #require(never.report["timing"] as? [String: Any])
        #expect(timing["to_start"] as? [String] == ["muter", "muter-shared", "compare-reports"])
        #expect(timing["machine_minutes_to_start"] as? Int == 81)
    }

    @Test func whatIsRunningCountsTowardsTheTimeLeft() throws {
        let result = try Self.run(case: "running")
        #expect(result.notPassed == ["self-mutation": "running"])
        let timing = try #require(result.report["timing"] as? [String: Any])
        // 120 estimated minutes, started an hour before --now
        #expect(timing["elapsed_minutes_left"] as? Int == 60)
        #expect(timing["to_start"] as? [String] == [])
        #expect(timing["machine_minutes_of_evidence"] as? Int == 17 + 160 + 10 + 10 + 2 + 6)
    }

    @Test func aRunningJobOfABranchRunIsNotCountedForTheCandidate() throws {
        let result = try Self.run(case: "running-branch")
        #expect(result.notPassed == ["self-mutation": "missing"], "\(result.notPassed)")
        let timing = try #require(result.report["timing"] as? [String: Any])
        #expect(timing["to_start"] as? [String] == ["self-mutation"])
    }

    @Test func aQueuedCIRunIsRunningNotPassed() throws {
        let result = try Self.run(case: "ci-queued")
        #expect(result.status("ci") == "running")
        #expect(!(result.report["commands"] as? [String] ?? []).contains { $0.contains("ci.yml") })
    }

    @Test func aCIRunWithoutJobsIsIncompleteAndStartedAgain() throws {
        let result = try Self.run(case: "ci-no-jobs")
        #expect(result.status("ci") == "incomplete")
        #expect((result.report["commands"] as? [String] ?? []).contains("gh workflow run ci.yml --ref main"))
    }

    @Test func aRunWaitingForItsPlanIsRunning() throws {
        let result = try Self.run(case: "plan-pending")
        #expect(result.status("fixture") == "running")
        #expect(result.status("self-mutation") == "running")
        let timing = try #require(result.report["timing"] as? [String: Any])
        #expect(timing["to_start"] as? [String] == [])
    }

    @Test func eachCheckIsDatedByItsOwnLineOfResult() throws {
        // fixture passed at 11:02 in a job that ended at 12:00; it failed on a Mac at 11:30, which is newer
        try Self.withTemporaryDirectory { directory in
            let replay = try Self.replayFile("full", in: directory)
            let path = directory.appendingPathComponent("results.jsonl")
            try (Self.record("fixture", result: "failed") + "\n").write(to: path, atomically: true, encoding: .utf8)
            #expect(try Self.run(replay, ["--local", path.path]).status("fixture") == "failed")
        }
    }

    @Test func aCheckCutShortOnGitHubIsIncompleteNotFailed() throws {
        let result = try Self.run(case: "cut-on-github")
        #expect(result.notPassed == ["self-mutation": "incomplete"])
    }

    @Test func badInputEndsWithItsExitCode() throws {
        let replay = Self.release
        let now = try #require(runProcess("/usr/bin/python3", [Self.script, "--base", "v0.21.0", "--candidate",
                                                               "3a1c4a0f86833d20742a3603d739833a83f5cc08", "--replay",
                                                               replay, "--now", "tomorrow"]))
        #expect(now.status == 2, "\(now.output)")
        let gh = try #require(runProcess("/usr/bin/python3", [Self.script, "--base", "v0.21.0", "--candidate",
                                                              "3a1c4a0f86833d20742a3603d739833a83f5cc08"],
                                         environment: ["RELEASE_READINESS_GH": "/nonexistent/gh"]))
        #expect(gh.status == 3, "\(gh.output)")
        #expect(gh.output.contains("cannot run gh"), "\(gh.output)")
    }

    @Test func aRunGivenMainWhileItWasTheCandidateIsRunning() throws {
        let result = try Self.run(case: "main-ref-running")
        #expect(result.notPassed == ["self-mutation": "running"], "\(result.notPassed)")
        #expect(result.reason("self-mutation").contains("its log decides"))
    }

    @Test func anEarlierFailureOnTheCandidateIsNotHiddenByALaterPass() throws {
        let result = try Self.run(case: "earlier-regressions-failure")
        #expect(result.notPassed == ["regressions": "failed"])
        #expect((result.report["commands"] as? [String] ?? []).contains("gh run rerun 199 --failed"))
        #expect(result.reason("regressions").contains("regression (Beta)"))
    }

    @Test func anEarlierFailureDecidesAlsoWhenTheNewestRunIsIncomplete() throws {
        // A new run of regressions.yml would not replace the failure of run 199: its rerun is the command
        let result = try Self.run(case: "earlier-regressions-failure-then-incomplete")
        #expect(result.status("regressions") == "failed")
        let commands = result.report["commands"] as? [String] ?? []
        #expect(commands.contains("gh run rerun 199 --failed"), "\(commands)")
        #expect(!commands.contains { $0.hasPrefix("gh workflow run regressions.yml") }, "\(commands)")
    }

    @Test func anOlderRunThatHasNotEndedCountsWithTheJobsThatFailedInIt() throws {
        // Run 199 still waits for its last job, but regression (Beta) failed in it already
        let failed = try Self.run(case: "earlier-regressions-going-failed")
        #expect(failed.status("regressions") == "failed")
        #expect(failed.report["ready"] as? Bool == false)
        // Without a failure yet, the newer run's pass does not decide while run 199 goes on
        let going = try Self.run(case: "earlier-regressions-going")
        #expect(going.status("regressions") == "running", "\(going.reason("regressions"))")
        #expect(going.report["ready"] as? Bool == false)
    }

    @Test func aPassDoesNotDecideWhileAnotherJobOfTheCheckRuns() throws {
        // fixture passed in run 300; run 303, given the SHA, runs it again and may fail
        let result = try Self.run(case: "passed-then-running")
        #expect(result.status("fixture") == "running", "\(result.reason("fixture"))")
        #expect(result.report["ready"] as? Bool == false)
    }

    @Test func everyFailedRunOfRegressionsOnTheCandidateGetsItsRerun() throws {
        let result = try Self.run(case: "two-failed-regressions")
        #expect(result.status("regressions") == "failed")
        let commands = result.report["commands"] as? [String] ?? []
        #expect(commands.contains("gh run rerun 199 --failed") && commands.contains("gh run rerun 200 --failed"),
                "\(commands)")
    }

    @Test func aFailureGivenTheSHAIsRunAgainAlsoWhenABranchRunFailedLater() throws {
        // fixture failed in run 302 (given the SHA), then in run 300 (given main): a new run would not replace the
        // first failure, so the command is its rerun, and fixture is not started again
        let result = try Self.run(case: "sha-then-branch-failure")
        #expect(result.status("fixture") == "failed")
        let commands = result.report["commands"] as? [String] ?? []
        #expect(commands.contains("gh run rerun 302 --failed"), "\(commands)")
        let timing = try #require(result.report["timing"] as? [String: Any])
        #expect((timing["to_start"] as? [String])?.contains("fixture") == false, "\(timing)")
    }

    @Test func aResultLineThatNamesASwiftVersionIsAResult() throws {
        let result = try Self.run(case: "swift-version-in-result")
        #expect(result.notPassed == ["generated-programs": "failed"])
        let decided = result.items["generated-programs"]?["decided_by"] as? [String: Any]
        #expect((decided?["toolchain"] as? String)?.contains("6.3.3") == true)
    }

    @Test func aFailureInARunGivenABranchStaysWhenALaterAttemptCheckedAnotherCommit() throws {
        let result = try Self.run(case: "branch-rerun")
        #expect(result.status("fixture") == "failed")
        let commands = result.report["commands"] as? [String] ?? []
        #expect(!commands.contains { $0.hasPrefix("gh run rerun") }, "\(commands)")
        #expect(commands.contains { $0.contains("given a branch: fixture") }, "\(commands)")
    }

    @Test func aFailureInARunGivenABranchIsReplacedByALaterPassGivenTheSHA() throws {
        let branch = try Self.run(case: "branch-rerun")
        let timing = try #require(branch.report["timing"] as? [String: Any])
        #expect((timing["to_start"] as? [String])?.contains("fixture") == true)
        #expect(try Self.run(case: "branch-then-sha").status("fixture") == "passed")
    }

    @Test func aComparisonReplacedByALaterPassGivenTheSHAIsNotStartedAgain() throws {
        // compare-reports failed in a run given a branch and passed later in a run given the SHA: only Muter's pair
        // is left to compare, so fixture and fixture-one-process are not run again
        let result = try Self.run(case: "branch-compare-then-sha")
        #expect(result.status("compare-reports") == "incomplete", "\(result.reason("compare-reports"))")
        let timing = try #require(result.report["timing"] as? [String: Any])
        #expect(timing["to_start"] as? [String] == ["muter", "muter-shared", "compare-reports"], "\(timing)")
    }

    @Test func aCommitThatIsNotOnMainIsRefusedBeforeItsScriptRuns() throws {
        let result = try Self.withTemporaryDirectory { directory in
            try #require(runProcess("/usr/bin/python3", [Self.script, "--base", "v0.22.0", "--candidate",
                                                          Self.fixture.candidate, "--replay",
                                                          try Self.replayFile("not-on-main", in: directory)]))
        }
        #expect(result.status == 3)
        #expect(result.output.contains("not on origin/main"), "\(result.output)")
    }

    @Test func aPairWithAFailedHalfIsNotStartedAgain() throws {
        let result = try Self.run(case: "failed-half")
        #expect(result.status("fixture") == "failed")
        let timing = try #require(result.report["timing"] as? [String: Any])
        #expect(timing["to_start"] as? [String] == ["fixture-one-process"], "\(timing)")
    }

    @Test func aBranchFailureRunningAgainGivenTheSHAIsNotStartedTwice() throws {
        let result = try Self.run(case: "branch-failed-rerunning")
        let timing = try #require(result.report["timing"] as? [String: Any])
        #expect(timing["to_start"] as? [String] == [], "\(timing)")
    }

    @Test func aRunCreatedTheDayBeforeAndRunAgainOnTheCandidateCounts() throws {
        // Created before the candidate's day, its second attempt checked out the candidate and failed muter
        let result = try Self.run(case: "older-run-rerun")
        #expect(result.status("muter") == "failed")
        #expect(result.report["ready"] as? Bool == false)
    }

    @Test func aRunNotUpdatedSinceTheDayBeforeTheCandidateIsNotRead() throws {
        let result = try Self.run(case: "older-run")
        #expect(result.status("muter") == "missing")
    }

    @Test func aRunOnTheSecondPageOfTheListingIsRead() throws {
        // The newest run passed everything; the earlier one, on page 2, failed muter on the candidate
        let result = try Self.run(case: "second-page")
        #expect(result.status("muter") == "failed")
        #expect(result.report["ready"] as? Bool == false)
    }

    @Test func aListingThatCannotBeReadWholeIsNotReady() throws {
        let code = """
        import importlib.util, json, sys
        spec = importlib.util.spec_from_file_location("readiness", sys.argv[1])
        m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
        m.MAX_PAGES = 2
        class Source:
            repo = "o/r"
            def api(self, path, keep):
                return keep({"total_count": 500, "workflow_runs": [{"id": len(path)}]})
        unread = []
        runs = m.listed_runs(Source(), m.CHECKS, "2026-12-30", unread)
        # The API stops at 1,000 runs of a filtered listing: an empty page before the total
        class Capped(Source):
            def api(self, path, keep):
                return keep({"total_count": 1500, "workflow_runs": [] if "page=" in path else [{"id": 1}]})
        capped = []
        m.listed_runs(Capped(), m.CHECKS, "2026-12-30", capped)
        print(json.dumps([len(runs), len(unread), len(capped)]))
        """
        let result = try #require(runProcess("/usr/bin/python3", ["-c", code, Self.script]))
        // Two pages of the runs created since the day, and two of the older ones (not updated since: left out)
        #expect(result.output.contains("[2, 2, 2]"), "\(result.output)")
    }

    @Test func aLogThatCannotBeReadIsNotReady() throws {
        // The job of muter ended on the candidate, but its log could not be read: a failure may be in it
        let result = try Self.run(case: "unreadable-log")
        #expect(result.status("muter") == "incomplete")
        #expect(result.report["ready"] as? Bool == false)
        #expect((result.report["warnings"] as? [String])?.contains { $0.contains("its log could not be read") } == true)
    }

    @Test func aShortenedLabelKeepsCompareReportsRunning() throws {
        let result = try Self.run(case: "shortened-label")
        #expect(result.status("fixture") == "running")
        let timing = try #require(result.report["timing"] as? [String: Any])
        #expect(timing["to_start"] as? [String] == [], "\(timing)")
    }

    @Test func namesSeparatedByCommasInTheTitleAreRead() throws {
        #expect(try Self.run(case: "comma-title").status == 0)
    }

    @Test func aCheckThatRunsAgainIsNotStartedASecondTime() throws {
        let result = try Self.run(case: "rerun-running")
        #expect(result.status("muter") == "failed")
        let timing = try #require(result.report["timing"] as? [String: Any])
        #expect(timing["to_start"] as? [String] == [])
        // 40 + 40 + 1 estimated minutes, started half an hour before --now
        #expect(timing["elapsed_minutes_left"] as? Int == 51)
    }

    @Test func aTimeWithoutAnOffsetIsUTC() throws {
        let result = try Self.run(case: "running", ["--now", "2026-12-30T11:30:00"])
        let timing = try #require(result.report["timing"] as? [String: Any])
        #expect(timing["now"] as? String == "2026-12-30T11:30:00Z")
        #expect(timing["elapsed_minutes_left"] as? Int == 90)
        let offset = try Self.run(case: "running", ["--now", "2026-12-30T20:30:00+09:00"])
        #expect((offset.report["timing"] as? [String: Any])?["now"] as? String == "2026-12-30T11:30:00Z")
    }

    @Test func aLogThatCannotBeReadLeavesItsChecksIncomplete() throws {
        try Self.withTemporaryDirectory { directory in
            var answers = Self.fixture.base
            answers["responses"] = (answers["responses"] as! [String: Any]).filter { !$0.key.contains("/jobs/313/logs") }
            let path = directory.appendingPathComponent("no-log.json")
            try JSONSerialization.data(withJSONObject: answers).write(to: path)
            let result = try Self.run(path.path)
            #expect(result.notPassed == ["self-mutation": "incomplete"], "\(result.notPassed)")
            #expect((result.report["warnings"] as? [String])?.contains { $0.contains("job 313") } == true)
        }
    }

    @Test func theCommandsUseMainOnlyWhileGitHubsMainIsTheCandidate() throws {
        let result = try Self.run(case: "main-moved")
        #expect(result.notPassed == ["regressions": "missing"])
        let commands = result.report["commands"] as? [String] ?? []
        let branch = "release-candidate-" + String(Self.fixture.candidate.prefix(12))
        #expect(commands.contains("git push origin \(Self.fixture.candidate):refs/heads/\(branch)"))
        #expect(commands.contains("gh workflow run regressions.yml --ref \(branch)"))
        #expect((result.report["warnings"] as? [String])?.contains { $0.contains("git fetch origin") } == true)
    }

    @Test func theVersionAndTheChangelogOfTheCandidateAreChecked() throws {
        let result = try Self.run(case: "not-collected")
        #expect(result.notPassed == ["version": "failed", "unreleased": "failed", "changelog.d": "failed"])
        #expect(result.reason("changelog.d").contains("301.md"))
    }

    // --- local evidence ---------------------------------------------------------------------------------------

    static func record(_ check: String, head: String? = nil, result: String = "passed", dirty: Bool = false,
                       base: String = "v0.22.0", baseCommit: String? = nil, checks: [String]? = nil,
                       builtFromHead: Bool = true) -> String {
        let object: [String: Any] = ["builtFromHead": builtFromHead,
            "check": check, "result": result, "exit": result == "passed" ? 0 : 1, "line": "\(check): \(result)",
            "minutes": 3, "started": "2026-12-30T10:30:00Z", "ended": "2026-12-30T11:30:00Z",
            "head": head ?? fixture.candidate, "dirty": dirty, "base": base,
            "baseCommit": baseCommit ?? "ba5e" + String(repeating: "0", count: 36), "checks": checks ?? [check],
            "toolchain": ["xcode": "Xcode 27.2", "swift": "swift-driver version: 1.0"],
        ]
        let data = try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        return String(decoding: data, as: UTF8.self)
    }

    @Test func aLocalRecordCountsOnlyAtTheCandidateOnACleanTree() throws {
        try Self.withTemporaryDirectory { directory in
            let replay = try Self.replayFile("no-self-mutation", in: directory)
            func judged(_ lines: [String]) throws -> Result {
                let path = directory.appendingPathComponent("results-\(UUID().uuidString).jsonl")
                try (lines.joined(separator: "\n") + "\n").write(to: path, atomically: true, encoding: .utf8)
                return try Self.run(replay, ["--local", path.path])
            }
            #expect(try judged([Self.record("self-mutation")]).status == 0)
            let stale = try judged([Self.record("self-mutation", head: Self.fixture.other)])
            #expect(stale.status("self-mutation") == "stale")
            let dirty = try judged([Self.record("self-mutation", dirty: true)])
            #expect(dirty.reason("self-mutation").contains("uncommitted"))
            let otherBase = try judged([Self.record("self-mutation", base: "origin/main", baseCommit: Self.fixture.other)])
            #expect(otherBase.reason("self-mutation").contains("not with v0.22.0"))
            let otherTool = try judged([Self.record("self-mutation", builtFromHead: false)])
            #expect(otherTool.status("self-mutation") == "incomplete")
            let interrupted = try judged([Self.record("self-mutation", result: "interrupted")])
            #expect(interrupted.status("self-mutation") == "incomplete")
            // The check's judgement found the run cut short: run-checks.py records it as failed, with INCOMPLETE
            let cut = try judged([Self.record("self-mutation", result: "failed").replacingOccurrences(
                of: "self-mutation: failed", with: "self-mutation: INCOMPLETE, 40 of 90 mutants have a result")])
            #expect(cut.status("self-mutation") == "incomplete")
            // A failure on the candidate decides; a stale result never does
            let later = try judged([Self.record("self-mutation"), Self.record("self-mutation", head: Self.fixture.other),
                                    Self.record("self-mutation", result: "failed").replacingOccurrences(
                                        of: "2026-12-30T11:30:00Z", with: "2026-12-30T11:45:00Z")])
            #expect(later.status("self-mutation") == "failed")
            // A failure is not hidden by a later pass on the candidate either
            let passedAfter = try judged([Self.record("self-mutation", result: "failed"),
                                          Self.record("self-mutation").replacingOccurrences(
                                              of: "2026-12-30T11:30:00Z", with: "2026-12-30T11:45:00Z")])
            #expect(passedAfter.status("self-mutation") == "failed")
        }
    }

    static let pullHead = "4ead" + String(repeating: "0", count: 36)
    static let pullSince = "3e46e" + String(repeating: "0", count: 35)

    /// A line of results.jsonl for self-mutation on the head of pull request #501 of the fixture.
    /// A line of plans.jsonl, as `scripts/self-mutation.sh --plan` appends it at the merged head (#558).
    static func plan(_ keys: [String], change: [String: Any] = [:]) -> [String: Any] {
        ["head": pullHead, "since": pullSince, "sinceCommit": pullSince, "arguments": ["--since", pullSince],
         "builtFromHead": true, "dirty": false, "runOptionsOf": "head", "exitStatus": 0, "status": "ready", "keys": keys,
         "candidates": keys.count, "selected": keys.count, "skipped": [String: String]()].merging(change) { $1 }
    }

    /// `--self-mutation-dir` of a folder with those lines in plans.jsonl, or nothing for none.
    static func plansFolder(_ plans: [[String: Any]], in directory: URL) throws -> [String] {
        guard !plans.isEmpty else { return [] }
        let folder = directory.appendingPathComponent("plans-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let lines = try plans.map { String(decoding: try JSONSerialization.data(withJSONObject: $0), as: UTF8.self) }
        try (lines.joined(separator: "\n") + "\n").write(to: folder.appendingPathComponent("plans.jsonl"), atomically: true, encoding: .utf8)
        return ["--self-mutation-dir", folder.path]
    }

    static func pullRecord(result: String = "passed", since: String? = pullSince, survived: [String]? = nil,
                           line: String? = nil, dirty: Bool = false, builtFromHead: Bool = true,
                           baseCommit: String = String(repeating: "7", count: 40)) -> String {
        var object = (try! JSONSerialization.jsonObject(with: Data(record("self-mutation", head: pullHead, result: result,
                                                                          dirty: dirty, base: "origin/main",
                                                                          baseCommit: baseCommit,
                                                                          builtFromHead: builtFromHead).utf8))) as! [String: Any]
        object["since"] = since
        object["survived"] = survived
        if let line { object["line"] = line }
        let data = try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        return String(decoding: data, as: UTF8.self)
    }

    /// A pull request merged by scripts/merge-batch.py counts with the self-mutation of its batch commit, which mutated
    /// its lines with the tests of the whole batch, once every pull request of the batch is merged (#436).
    @Test func theSelfMutationOfABatchCountsForItsPullRequests() throws {
        try Self.withTemporaryDirectory { directory in
            let batchBase = String(repeating: "6", count: 40)
            func judged(_ change: [String: Any] = [:], run: [String: Any] = [:], replay: String = "per-pull",
                        whole: ((Result) -> Void)? = nil) throws -> [String: Any] {
                var selfMutation: [String: Any] = ["result": "passed", "since": batchBase, "dirty": false,
                                                   "builtFromHead": true, "line": "self-mutation: 3 mutants: 3 Killed",
                                                   "ended": "2026-12-30T12:00:00Z", "killed": [String: [String]]()]
                selfMutation.merge(run) { $1 }
                var record: [String: Any] = ["id": "batch-1", "base": batchBase, "commit": String(repeating: "8", count: 40),
                                             "prs": [500, 501], "heads": [String(repeating: "9", count: 40), Self.pullHead],
                                             "result": "passed", "merged": [500, 501], "selfMutation": selfMutation]
                record.merge(change) { $1 }
                let path = directory.appendingPathComponent("batches-\(UUID().uuidString).jsonl")
                let data = try JSONSerialization.data(withJSONObject: record)
                try (String(decoding: data, as: UTF8.self) + "\n").write(to: path, atomically: true, encoding: .utf8)
                let result = try Self.run(Self.replayFile(replay, in: directory), ["--batches", path.path])
                whole?(result)
                return try #require(result.pulls["#501"])
            }
            let counted = try judged()
            #expect(counted["status"] as? String == "passed", "\(counted)")
            #expect((counted["reason"] as? String)?.contains("batch commit") == true)
            // Only part of the batch merged: tests of the others may have killed its mutants
            #expect(try judged(["merged": [501]])["status"] as? String == "incomplete")
            #expect(try judged(["unchecked": "main holds #501 without #500"])["status"] as? String == "incomplete")
            // Not its batch, not merged by it, or a run that does not count
            #expect(try judged(["heads": [String(repeating: "9", count: 40), Self.pullSince]])["status"] as? String == "missing")
            #expect(try judged(["merged": [500]])["status"] as? String == "missing")
            #expect(try judged(["result": "failed"])["status"] as? String == "missing")
            #expect(try judged(["selfMutation": NSNull()])["status"] as? String == "missing")
            #expect(try judged(run: ["dirty": true])["status"] as? String == "stale")
            #expect(try judged(run: ["since": Self.pullSince])["status"] as? String == "stale")
            #expect(try judged(run: ["builtFromHead": false])["status"] as? String == "incomplete")
            #expect(try judged(run: ["fallback": true])["status"] as? String == "incomplete")
            // The tests of another pull request of the same batch were in the batch's run: not a later change (#435)
            let killing = ["Sources/A.swift::f()::op::1": ["ATests/keepsTheLine()"]]
            _ = try judged(run: ["killed": killing], replay: "per-pull-tests-changed-batch") { result in
                let retests = (result.report["sections"] as? [String: Any])?["retests"] as? [[String: Any]]
                #expect(retests?.isEmpty == true, "\(retests ?? [])")
            }
            _ = try judged(run: ["killed": killing], replay: "per-pull-tests-changed") { result in
                let retests = (result.report["sections"] as? [String: Any])?["retests"] as? [[String: Any]]
                #expect(retests?.first?["keys"] as? [String] == ["Sources/A.swift::f()::op::1"], "\(retests ?? [])")
            }
        }
    }

    /// A mutant that a pull request's tests killed on its head is run again at the candidate when a later commit changed
    /// the file of a test that killed it (#435): the run on the head proves nothing about the candidate's tests then.
    @Test func aMutantWhoseKillingTestChangedLaterRunsAgainAtTheCandidate() throws {
        try Self.withTemporaryDirectory { directory in
            let first = "Sources/A.swift::f()::op::1", second = "Sources/A.swift::f()::op::2"
            let record = Self.pullRecord().replacingOccurrences(of: "\"exit\"", with: "\"killed\":{\"\(first)\":"
                + "[\"ATests/keepsTheLine()\"],\"\(second)\":[\"BTests/other()\"]},\"exit\"")
            let path = directory.appendingPathComponent("results.jsonl")
            try (record + "\n").write(to: path, atomically: true, encoding: .utf8)
            func judged(_ name: String, rerun: [String: Any]? = nil, selection: [String: Any] = [:],
                        then: [String: Any]? = nil) throws -> Result {
                var extra = ["--local", path.path]
                for rerun in [rerun, then.map { $0.merging(["finishedAt": "2026-12-30T12:20:00Z"]) { $1 } }].compactMap({ $0 }) {
                    let folder = directory.appendingPathComponent(UUID().uuidString)
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                    var report: [String: Any] = [
                        "commit": ["sha": Self.fixture.candidate, "dirty": false], "interrupted": false,
                        "unevaluatedCount": 0, "pendingKeys": [String](), "startedAt": "2026-12-30T12:00:00Z",
                        "finishedAt": "2026-12-30T12:10:00Z", "results": [[String: Any]]()]
                    report.merge(rerun) { $1 }
                    var chosen: [String: Any] = ["head": Self.fixture.candidate, "builtFromHead": true, "exitStatus": 0,
                                                 "arguments": ["--only", first]]
                    chosen.merge(selection) { $1 }
                    try JSONSerialization.data(withJSONObject: report).write(to: folder.appendingPathComponent("report.json"))
                    try JSONSerialization.data(withJSONObject: chosen).write(to: folder.appendingPathComponent("selection.json"))
                    extra += ["--self-mutation-dir", folder.path]
                }
                return try Self.run(Self.replayFile(name, in: directory), extra)
            }
            func retest(_ result: Result) -> [String: Any]? {
                ((result.report["sections"] as? [String: Any])?["retests"] as? [[String: Any]])?.first
            }
            // Nothing in Tests/ changed after it: nothing to run again
            #expect(retest(try judged("per-pull")) == nil)
            // The file of the test that killed the first changed: that one, not the second
            let changed = try judged("per-pull-tests-changed")
            let row = try #require(retest(changed), "\(changed.output)")
            #expect(row["status"] as? String == "missing" && row["keys"] as? [String] == [first], "\(row)")
            #expect(changed.report["ready"] as? Bool == false)
            #expect((changed.report["commands"] as? [String])?.contains { $0.hasPrefix("scripts/self-mutation.sh --only '\(first)'") } == true,
                    "\(changed.report["commands"] ?? "")")
            // A file of Tests/ that is not Swift (a fixture): every mutant that the pull request's tests killed
            #expect(retest(try judged("per-pull-fixture-changed"))?["keys"] as? [String] == [first, second])
            // The run again at the candidate decides
            let killed = ["mutant": ["key": first], "status": "Killed"] as [String: Any]
            #expect(retest(try judged("per-pull-tests-changed", rerun: ["results": [killed]]))?["status"] as? String == "passed")
            let survived = ["mutant": ["key": first], "status": "Survived"] as [String: Any]
            #expect(retest(try judged("per-pull-tests-changed", rerun: ["results": [survived]]))?["status"] as? String == "failed")
            // A survivor at the candidate is not hidden by a later run there that detected it
            #expect(retest(try judged("per-pull-tests-changed", rerun: ["results": [survived]],
                                      then: ["results": [killed]]))?["status"] as? String == "failed")
            // A mutant that no longer compiles there is no answer: the run since the merge base is printed
            let compileError = ["mutant": ["key": first], "status": "CompileError"] as [String: Any]
            let notCompiled = try judged("per-pull-tests-changed", rerun: ["results": [compileError]])
            #expect(retest(notCompiled)?["status"] as? String == "incomplete")
            #expect((notCompiled.report["commands"] as? [String])?.contains { $0.contains("base=\(Self.pullSince)") } == true)
            // A key that names no mutant at the candidate (its code, file or declaration changed) proves nothing: the
            // run at the candidate since the merge base answers it
            let goneRun = try judged("per-pull-tests-changed", rerun: [:])
            #expect(retest(goneRun)?["status"] as? String == "incomplete", "\(retest(goneRun) ?? [:])")
            #expect((goneRun.report["commands"] as? [String])?.contains { $0.contains("base=\(Self.pullSince)") } == true)
            let atCandidate = Self.pullRecord().replacingOccurrences(of: Self.pullHead, with: Self.fixture.candidate)
                .replacingOccurrences(of: "2026-12-30T11:30:00Z", with: "2026-12-30T12:30:00Z")
            try ([record, atCandidate].joined(separator: "\n") + "\n").write(to: path, atomically: true, encoding: .utf8)
            #expect(retest(try judged("per-pull-tests-changed")) == nil)
            try (record + "\n").write(to: path, atomically: true, encoding: .utf8)
            // One command runs the mutants of every row again (each run replaces the reports of the one before)
            #expect((changed.report["commands"] as? [String])?.filter { $0.hasPrefix("scripts/self-mutation.sh") }.count == 1)
            // A run with a changed config is not the candidate's
            #expect(retest(try judged("per-pull-tests-changed", rerun: [
                "results": [killed], "commit": ["sha": Self.fixture.candidate, "dirty": false, "configChanged": true]]))?["status"]
                    as? String == "missing")
            // Not a run that counts: other keys, another commit, an unfinished run, a tool not built from it
            for (rerun, selection) in [([String: Any](), ["arguments": ["--only", second]] as [String: Any]),
                                       (["commit": ["sha": Self.pullHead, "dirty": false]], [:]),
                                       ([:], ["exitStatus": NSNull()]), ([:], ["builtFromHead": false]),
                                       (["interrupted": true], [:])] {
                #expect(retest(try judged("per-pull-tests-changed", rerun: rerun, selection: selection))?["status"]
                        as? String == "missing", "\(rerun) \(selection)")
            }
            // A commit that the head had, or one of the pull request's own (a rebase merge), is not a later change
            #expect(retest(try judged("per-pull-tests-changed-own")) == nil)
            #expect(retest(try judged("per-pull-tests-changed-in-head")) == nil)
            // A test named as a raw identifier
            let rawRecord = record.replacingOccurrences(of: "ATests/keepsTheLine()", with: "S/`parses an empty file`()")
            try (rawRecord + "\n").write(to: path, atomically: true, encoding: .utf8)
            #expect(retest(try judged("per-pull-tests-changed-raw"))?["keys"] as? [String] == [first])
            let parenthesized = record.replacingOccurrences(of: "ATests/keepsTheLine()", with: "S/`parses f(x) / y`()")
            try (parenthesized + "\n").write(to: path, atomically: true, encoding: .utf8)
            #expect(retest(try judged("per-pull-tests-changed-paren"))?["keys"] as? [String] == [first])
            // The killing tests of an older pass at the head count when a newer pass records none
            let newer = Self.pullRecord().replacingOccurrences(of: "2026-12-30T11:30:00Z", with: "2026-12-30T11:50:00Z")
            try ([record, newer].joined(separator: "\n") + "\n").write(to: path, atomically: true, encoding: .utf8)
            #expect(retest(try judged("per-pull-tests-changed"))?["keys"] as? [String] == [first])
            try (record + "\n").write(to: path, atomically: true, encoding: .utf8)
            // A run again that ended without a report (the tool refuses --only when no key names a mutant any more)
            let refused = directory.appendingPathComponent("refused")
            try FileManager.default.createDirectory(at: refused, withIntermediateDirectories: true)
            try JSONSerialization.data(withJSONObject: ["head": Self.fixture.candidate, "exitStatus": 1,
                                                        "arguments": ["--only", first]] as [String: Any])
                .write(to: refused.appendingPathComponent("selection.json"))
            let stopped = try Self.run(Self.replayFile("per-pull-tests-changed", in: directory),
                                       ["--local", path.path, "--self-mutation-dir", refused.path])
            #expect(retest(stopped)?["status"] as? String == "incomplete", "\(retest(stopped) ?? [:])")
            #expect((stopped.report["commands"] as? [String])?.contains { $0.contains("base=\(Self.pullSince)") } == true)
            // A run that records no killing tests cannot be checked: it is named, and does not stop the release
            let plain = directory.appendingPathComponent("plain.jsonl")
            try (Self.pullRecord() + "\n").write(to: plain, atomically: true, encoding: .utf8)
            let unchecked = try Self.run(Self.replayFile("per-pull-tests-changed", in: directory), ["--local", plain.path])
            #expect(unchecked.report["retests_unchecked"] as? [String] == ["#501"], "\(unchecked.report["retests_unchecked"] ?? "")")
            #expect(retest(unchecked) == nil)
        }
    }

    /// The keys of a row of runs again may be covered by several runs of --only at the candidate together (#617): each
    /// key is decided by the newest run that names it, a survivor in any run that names a key fails the row, and the
    /// row names the runs that decided it.
    @Test func theKeysOfARunAgainMayBeCoveredBySeveralRunsAtTheCandidate() throws {
        try Self.withTemporaryDirectory { directory in
            let first = "Sources/A.swift::f()::op::1", second = "Sources/A.swift::f()::op::2"
            let record = Self.pullRecord().replacingOccurrences(of: "\"exit\"", with: "\"killed\":{\"\(first)\":"
                + "[\"ATests/keepsTheLine()\"],\"\(second)\":[\"BTests/other()\"]},\"exit\"")
            let path = directory.appendingPathComponent("results.jsonl")
            try (record + "\n").write(to: path, atomically: true, encoding: .utf8)
            struct Run {
                var results: [String: String]
                var only: [String]
                var finishedAt = "2026-12-30T12:10:00Z"
                var report: [String: Any] = [:]
                var selection: [String: Any] = [:]
                var noReport = false
            }
            func documents(_ run: Run) -> (report: [String: Any], selection: [String: Any]) {
                var report: [String: Any] = [
                    "commit": ["sha": Self.fixture.candidate, "dirty": false], "interrupted": false,
                    "unevaluatedCount": 0, "pendingKeys": [String](), "startedAt": "2026-12-30T12:00:00Z",
                    "finishedAt": run.finishedAt,
                    "results": run.results.sorted { $0.key < $1.key }.map { ["mutant": ["key": $0.key], "status": $0.value] }]
                report.merge(run.report) { $1 }
                var chosen: [String: Any] = ["head": Self.fixture.candidate, "builtFromHead": true,
                                             "exitStatus": run.noReport ? 1 : 0, "finishedAt": run.finishedAt,
                                             "arguments": run.only.flatMap { ["--only", $0] }]
                chosen.merge(run.selection) { $1 }
                return (report, chosen)
            }
            func judged(_ runs: [Run], folder name: ((Int) -> String)? = nil, log: [Run] = [],
                        givingTheLog: Bool = false) throws -> [String: Any] {
                var extra = ["--local", path.path]
                let top = directory.appendingPathComponent(UUID().uuidString)
                for (i, run) in runs.enumerated() {
                    let folder = top.appendingPathComponent(name?(i) ?? "part-\(i)-\(UUID().uuidString.prefix(8))")
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                    let (report, chosen) = documents(run)
                    if !log.isEmpty {
                        let lines = try log.map { run -> String in
                            let (report, chosen) = documents(run)
                            let entry: [String: Any] = ["selection": chosen, "report": run.noReport ? NSNull() : report]
                            return String(decoding: try JSONSerialization.data(withJSONObject: entry), as: UTF8.self)
                        }
                        try (lines.joined(separator: "\n") + "\n").write(to: folder.appendingPathComponent("only-runs.jsonl"),
                                                                        atomically: true, encoding: .utf8)
                    }
                    if !run.noReport {
                        try JSONSerialization.data(withJSONObject: report).write(to: folder.appendingPathComponent("report.json"))
                    }
                    try JSONSerialization.data(withJSONObject: chosen).write(to: folder.appendingPathComponent("selection.json"))
                    extra += ["--self-mutation-dir", givingTheLog ? folder.appendingPathComponent("only-runs.jsonl").path : folder.path]
                }
                let result = try Self.run(Self.replayFile("per-pull-fixture-changed", in: directory), extra)
                let row = ((result.report["sections"] as? [String: Any])?["retests"] as? [[String: Any]])?.first
                return try #require(row, "\(result.output)")
            }
            let one = Run(results: [first: "Killed"], only: [first])
            let two = Run(results: [second: "Killed"], only: [second], finishedAt: "2026-12-30T12:20:00Z")
            // Two runs that together name both keys, each detected: passed, and the row names both runs
            let passed = try judged([one, two])
            #expect(passed["keys"] as? [String] == [first, second] && passed["status"] as? String == "passed", "\(passed)")
            let runs = try #require(passed["runs"] as? [[String: Any]], "\(passed)")
            #expect(runs.map { $0["keys"] as? [String] ?? [] } == [[first], [second]], "\(runs)")
            #expect((passed["source"] as? String)?.hasPrefix("self-mutation directories part-0-") == true, "\(passed)")
            #expect((passed["source"] as? String)?.contains("part-1-") == true, "\(passed)")
            // One run that names both keys, as before
            #expect(try judged([Run(results: [first: "Killed", second: "Killed"], only: [first, second])])["status"]
                    as? String == "passed")
            // A survivor in either run fails the row, also when a later run that names that key detected it
            #expect(try judged([one, Run(results: [second: "Survived"], only: [second])])["status"] as? String == "failed")
            #expect(try judged([Run(results: [first: "Survived"], only: [first]), two,
                                Run(results: [first: "Killed"], only: [first], finishedAt: "2026-12-30T12:30:00Z")])["status"]
                    as? String == "failed")
            // A survivor in a run that names only some keys fails the row, even when the others were not run again
            let partial = try judged([Run(results: [second: "Survived"], only: [second])])
            #expect(partial["status"] as? String == "failed" && (partial["reason"] as? String)?.contains("named by no run") == true,
                    "\(partial)")
            // A key that no run names: missing
            let half = try judged([one])
            #expect(half["status"] as? String == "missing" && (half["reason"] as? String)?.contains("1 of them named by no run") == true,
                    "\(half)")
            // A run that does not count covers nothing: another commit, a dirty tree, a tool not built from the
            // candidate, an interrupted run
            for broken in [Run(results: [second: "Killed"], only: [second], report: ["commit": ["sha": Self.pullHead, "dirty": false]]),
                           Run(results: [second: "Killed"], only: [second], report: ["commit": ["sha": Self.fixture.candidate, "dirty": true]]),
                           Run(results: [second: "Killed"], only: [second], selection: ["builtFromHead": false]),
                           Run(results: [second: "Killed"], only: [second], report: ["interrupted": true])] {
                #expect(try judged([one, broken])["status"] as? String == "missing")
            }
            // The newest run that names a key decides it: one that ended without a report, or names no mutant there
            #expect(try judged([one, two, Run(results: [:], only: [second], finishedAt: "2026-12-30T12:30:00Z", noReport: true)])["status"]
                    as? String == "incomplete")
            #expect(try judged([one, two, Run(results: [:], only: [second], finishedAt: "2026-12-30T12:30:00Z")])["status"]
                    as? String == "incomplete")
            #expect(try judged([one, Run(results: [second: "CompileError"], only: [second])])["status"] as? String == "incomplete")
            // A key with two different results in one run has no verdict
            let doubled = Run(results: [second: "Killed"], only: [second],
                              report: ["results": [["mutant": ["key": second], "status": "Killed"],
                                                   ["mutant": ["key": second], "status": "Timeout"]]])
            #expect(try judged([one, doubled])["status"] as? String == "incomplete")
            // A newer run that names a key and detects it decides it over an older one that did not judge it
            #expect(try judged([one, Run(results: [second: "CompileError"], only: [second]), two])["status"] as? String == "passed")
            // A survivor in a run cut short fails the row too

            #expect(try logged([Run(results: [first: "Survived"], only: [first], report: ["interrupted": true])],
                               then: Run(results: [first: "Killed", second: "Killed"], only: [first, second],
                                         finishedAt: "2026-12-30T12:20:00Z"))["status"] as? String == "failed")
            let timeout = ["arguments": ["--only", second, "--timeout-multiplier", "0.01"]]
            // Only a run given nothing but --only decides: another option may narrow the tests or their time, so it
            // detects nothing, and a key it did not detect leaves the row incomplete, also after a run that detected it
            let scope = ["arguments": ["--only", second, "--test-scope", "OtherSuite"]]
            for other in [Run(results: [second: "Timeout"], only: [second], selection: timeout),
                          Run(results: [second: "Survived"], only: [second], selection: timeout),
                          Run(results: [second: "NotReached"], only: [second], selection: scope)] {
                #expect(try judged([one, other])["status"] as? String == "missing", "\(other.results)")
            }
            #expect(try judged([one, Run(results: [second: "Killed"], only: [second], selection: timeout), two])["status"]
                    as? String == "passed")
            for other in [Run(results: [second: "Survived"], only: [second], selection: timeout),
                          Run(results: [second: "NotReached"], only: [second], selection: scope)] {
                let doubted = try judged([one, other, two])
                #expect(doubted["status"] as? String == "incomplete"
                        && (doubted["reason"] as? String)?.contains("given other options than --only") == true, "\(doubted)")
            }
            // Two runs that ended at the same time: the one given later decides the key (#646). Their selections differ
            // (reruns_at counts two equal selections as one run)
            let undecided = Run(results: [second: "CompileError"], only: [second], selection: ["startedAt": "2026-12-30T12:05:00Z"])
            let detected = Run(results: [second: "Killed"], only: [second])
            let sameTime = try judged([one, detected, undecided])
            #expect(sameTime["status"] as? String == "incomplete", "\(sameTime)")
            #expect(try judged([one, undecided, detected])["status"] as? String == "passed")
            // --only=<key> is --only too
            #expect(try judged([one, Run(results: [second: "Killed"], only: [second], selection: ["arguments": ["--only=\(second)"]])])["status"]
                    as? String == "passed")
            // Two folders of the same name (the .build/self-mutation of two worktrees)
            let same = try judged([one, two], folder: { i in "worktree-\(i)/self-mutation" })
            #expect(same["status"] as? String == "passed", "\(same)")
            // ... by the position of their --self-mutation-dir, not by a local path
            #expect((same["runs"] as? [[String: Any]])?.compactMap { $0["directory"] as? String }
                        == ["self-mutation (--self-mutation-dir number 1)", "self-mutation (--self-mutation-dir number 2)"], "\(same)")
            #expect((same["source"] as? String)?.contains(directory.path) == false, "\(same)")
            // Runs of --only one after another in one folder: the earlier ones are in its only-runs.jsonl
            func logged(_ earlier: [Run], then last: Run) throws -> [String: Any] {
                try judged([last], log: earlier)
            }
            let inOneFolder = try logged([one], then: two)
            #expect(inOneFolder["status"] as? String == "passed", "\(inOneFolder)")
            #expect((inOneFolder["source"] as? String)?.contains("only-runs.jsonl, the run that ended 2026-12-30T12:10:00Z") == true,
                    "\(inOneFolder)")
            // ... also when the log is given by itself, which holds the newest run as its last line
            #expect(try judged([two], log: [one, two], givingTheLog: true)["status"] as? String == "passed")
            #expect(try judged([two], log: [one], givingTheLog: true)["status"] as? String == "missing")
            // ... the newest run is also the last line of the log: counted once
            #expect((try logged([one, two], then: two)["runs"] as? [[String: Any]])?.count == 2)
            #expect(try logged([Run(results: [first: "Survived"], only: [first])], then: two)["status"] as? String == "failed")
            #expect(try logged([Run(results: [first: "Killed"], only: [first], report: ["interrupted": true])], then: two)["status"]
                    as? String == "missing")
        }
    }

    /// The decision for one key of a row of runs again, from the runs that name it (#646), and the index of the runs
    /// again: each run's arguments and results are read once, for every row that needs its keys, however the keys are
    /// spread over the runs (counted by the elements visited, not by time).
    @Test func eachKeyIsDecidedFromAnIndexReadOnceOfTheRunsAgain() throws {
        let code = #"""
        import importlib.util, json, sys
        spec = importlib.util.spec_from_file_location("rr", sys.argv[1])
        m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
        def run(results, only=("K",), finished="12:10", whole=True, plain=True, name="a", position=1, report=True):
            selection = {"arguments": [a for k in only for a in ("--only", k)] + ([] if plain else ["--test-scope", "X"]),
                         "exitStatus": 0 if report else 1}
            got = {"finishedAt": finished, "results": [{"mutant": {"key": k}, "status": s} for k, s in results]}
            return (got if report else None, dict(selection, finishedAt=finished), (name, position), whole, plain)
        def decided(runs, unreached=False):
            index = m.rerun_index(runs)
            d = m.retest_decision("K", index.get("K", ()), unreached)
            order = lambda r: None if r is None else r.order
            return [order(d.survivor), order(d.deciding), d.status, d.doubted, d.weakness]
        cases = {
            # A later pass after a survivor does not hide it
            "survivor then pass": decided([run([("K", "Survived")]), run([("K", "Killed")], finished="12:20")]),
            # A survivor of a run cut short counts; a detection there decides nothing
            "cut short survivor": decided([run([("K", "Survived")], whole=False)]),
            "cut short pass": decided([run([("K", "Killed")], whole=False)]),
            # A run given other options decides nothing; its miss leaves the key doubted
            "other options miss": decided([run([("K", "Killed")]), run([("K", "Survived")], plain=False, finished="12:20")]),
            "other options pass": decided([run([("K", "Killed")], plain=False)]),
            # Two results of one run that differ are no verdict; a result of another key is no evidence
            "conflicting": decided([run([("K", "Killed"), ("K", "Timeout")])]),
            "missing result": decided([run([("L", "Killed")], only=("K", "L"))]),
            "other run": decided([run([("L", "Survived")], only=("L",))]),
            "no report": decided([run([], report=False)]),
            # A key that no test reached on the earlier head: NotReached is no weakness there
            "unreached": decided([run([("K", "NotReached")])], unreached=True),
            "reached": decided([run([("K", "NotReached")])]),
            # Runs that ended at the same time: the one given later decides
            "equal times": decided([run([("K", "Killed")]), run([("K", "CompileError")])]),
            "equal times swapped": decided([run([("K", "CompileError")]), run([("K", "Killed")])]),
            # A malformed run (a status that is a list, a finish time that is a number) that names no key of the row
            # stops nothing
            "malformed other run": decided([run([("K", "Killed")]), run([("L", ["x"])], only=("L",), finished=5)]),
        }
        print(json.dumps(cases, sort_keys=True))
        # Lists that count the elements visited
        class Counted(list):
            visits = 0
            def __iter__(self):
                for element in list.__iter__(self):
                    Counted.visits += 1
                    yield element
        def counted(sizes):
            keys = [f"Sources/A.swift::f()::op::{i}" for i in range(sum(sizes))]
            runs, at = [], 0
            for i, size in enumerate(sizes):
                mine = keys[at:at + size]; at += size
                selection = {"arguments": Counted(f"--only={k}" for k in mine), "finishedAt": "12:10"}
                report = {"finishedAt": "12:10", "results": Counted({"mutant": {"key": k}, "status": "Killed"} for k in mine)}
                runs.append((report, selection, (f"run-{i}", i + 1), True, True))
            Counted.visits = 0
            index = m.rerun_index(runs)
            # Two rows that need the same keys
            rows = [[m.retest_decision(k, index.get(k, ()), False).status for k in keys] for _ in range(2)]
            return [Counted.visits, all(s == "Killed" for row in rows for s in row)]
        print(json.dumps([counted([500]), counted([10] * 50), counted([1] * 500)]))
        """#
        let result = try #require(runProcess("/usr/bin/python3", ["-c", code, Self.script]))
        let lines = result.output.split(separator: "\n").map(String.init)
        let cases = try #require(try JSONSerialization.jsonObject(with: Data((lines.first ?? "").utf8)) as? [String: [Any]],
                                 "\(result.output)")
        func expect(_ name: String, _ expected: [Any?]) {
            let got = (cases[name] ?? []).map { $0 is NSNull ? "nil" : "\($0)" }
            #expect(got == expected.map { $0.map { "\($0)" } ?? "nil" }, "\(name): \(cases[name] ?? [])")
        }
        // [survivor, deciding (the position of the run), status, doubted, weakness]
        expect("survivor then pass", [0, 0, "Survived", 0, "Survived"])
        expect("cut short survivor", [0, 0, "Survived", 0, "Survived"])
        expect("cut short pass", [nil, nil, nil, 0, nil])
        expect("other options miss", [nil, 0, "Killed", 1, nil])
        expect("other options pass", [nil, nil, nil, 0, nil])
        expect("conflicting", [nil, 0, "conflicting results", 0, nil])
        expect("missing result", [nil, 0, nil, 0, nil])
        expect("other run", [nil, nil, nil, 0, nil])
        expect("no report", [nil, 0, nil, 0, nil])
        expect("unreached", [nil, 0, "NotReached", 0, nil])
        expect("reached", [0, 0, "NotReached", 0, "NotReached"])
        expect("equal times", [nil, 1, "CompileError", 0, nil])
        expect("equal times swapped", [nil, 1, "Killed", 0, nil])
        expect("malformed other run", [nil, 0, "Killed", 0, nil])
        // 500 keys, each given once and with one result: one run of 500, 50 of 10, 500 of one. Each argument and each
        // result is visited once (1,000 in all), also for two rows
        #expect(lines.dropFirst().first == "[[1000, true], [1000, true], [1000, true]]", "\(result.output)")
    }

    /// A key of a run again whose declaration was renamed or moved within its file names no mutant at the candidate.
    /// It stands for one mutant there only when plans of the whole file at the head and at the candidate each have
    /// exactly one mutant of that file with its operator and hash (#595); anything else leaves the key as it was.
    @Test func aKeyWhoseDeclarationMovedIsMappedOnlyOneToOne() throws {
        try Self.withTemporaryDirectory { directory in
            let hash = "00000000000000aa", candidate = Self.fixture.candidate
            let old = "Sources/A.swift::S.f()::negate-conditional::\(hash)"
            let renamed = "Sources/A.swift::S.g()::negate-conditional::\(hash)"
            let inExtension = "Sources/A.swift::extension S.f()::negate-conditional::\(hash)"
            let other = "Sources/A.swift::S.h()::negate-conditional::00000000000000bb"
            let path = directory.appendingPathComponent("results.jsonl")
            func write(_ killed: [String]) throws {
                let list = killed.map { "\"\($0)\":[\"ATests/keepsTheLine()\"]" }.joined(separator: ",")
                let record = Self.pullRecord().replacingOccurrences(of: "\"exit\"", with: "\"killed\":{\(list)},\"exit\"")
                try (record + "\n").write(to: path, atomically: true, encoding: .utf8)
            }
            try write([old])
            /// A line of plans.jsonl of the whole files given.
            func filePlan(_ keys: [String], at head: String = Self.pullHead, files: [String] = ["Sources/A.swift"],
                          change: [String: Any] = [:]) -> [String: Any] {
                Self.plan(keys, change: ["head": head, "arguments": files, "since": NSNull(), "sinceCommit": NSNull()])
                    .merging(change) { $1 }
            }
            func judged(_ plans: [[String: Any]], rerun: [String: Any]? = nil, only: [String]? = nil,
                        paths: [String: Any] = [:]) throws -> Result {
                var extra = ["--local", path.path] + (try Self.plansFolder(plans, in: directory))
                if let rerun {
                    let folder = directory.appendingPathComponent(UUID().uuidString)
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                    var report: [String: Any] = [
                        "commit": ["sha": candidate, "dirty": false], "interrupted": false, "unevaluatedCount": 0,
                        "pendingKeys": [String](), "startedAt": "2026-12-30T12:00:00Z",
                        "finishedAt": "2026-12-30T12:10:00Z", "results": [[String: Any]]()]
                    report.merge(rerun) { $1 }
                    let selection: [String: Any] = ["head": candidate, "builtFromHead": true, "exitStatus": 0,
                                                    "arguments": (only ?? [renamed]).flatMap { ["--only", $0] }]
                    try JSONSerialization.data(withJSONObject: report).write(to: folder.appendingPathComponent("report.json"))
                    try JSONSerialization.data(withJSONObject: selection).write(to: folder.appendingPathComponent("selection.json"))
                    extra += ["--self-mutation-dir", folder.path]
                }
                // Where each file of the head is at the candidate, as git tells it
                let replay = try Self.replayFile("per-pull-tests-changed", in: directory)
                var answers = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: replay))) as? [String: Any])
                var facts = answers["facts"] as? [String: Any] ?? [:]
                facts["path at \(Self.pullHead) \(candidate) Sources/A.swift"] = "Sources/A.swift"
                facts.merge(paths) { $1 }
                answers["facts"] = facts
                try JSONSerialization.data(withJSONObject: answers).write(to: URL(fileURLWithPath: replay))
                return try Self.run(replay, extra)
            }
            func retest(_ result: Result) -> [String: Any]? {
                ((result.report["sections"] as? [String: Any])?["retests"] as? [[String: Any]])?.first
            }
            let atHead = filePlan([old, other]), atCandidate = filePlan([renamed, other], at: candidate)
            // A declaration with more mutants moves with all of them
            let second = "Sources/A.swift::S.f()::boundary::00000000000000ee"
            #expect(retest(try judged([filePlan([old, second, other]),
                                       filePlan([renamed, "Sources/A.swift::S.g()::boundary::00000000000000ee", other], at: candidate)]))?["keys"]
                    as? [String] == [renamed])

            // Renamed: the run again names the mutant under its key at the candidate
            let mapped = try judged([atHead, atCandidate])
            let row = try #require(retest(mapped), "\(mapped.output)")
            #expect(row["status"] as? String == "missing" && row["keys"] as? [String] == [renamed], "\(row)")
            #expect(row["moved"] as? [String: String] == [old: renamed], "\(row)")
            #expect((mapped.report["commands"] as? [String])?.contains { $0.hasPrefix("scripts/self-mutation.sh --only '\(renamed)'") } == true,
                    "\(mapped.report["commands"] ?? "")")
            // ... and its verdict there decides
            let killed = ["mutant": ["key": renamed], "status": "Killed"] as [String: Any]
            let passed = try #require(retest(try judged([atHead, atCandidate], rerun: ["results": [killed]])))
            #expect(passed["status"] as? String == "passed", "\(passed)")
            #expect((passed["reason"] as? String)?.contains("\(old) -> \(renamed)") == true, "\(passed)")
            let survived = ["mutant": ["key": renamed], "status": "Survived"] as [String: Any]
            #expect(retest(try judged([atHead, atCandidate], rerun: ["results": [survived]]))?["status"] as? String == "failed")
            // A run again that named the old key is not a run of the mutant at the candidate
            #expect(retest(try judged([atHead, atCandidate], rerun: [:], only: [old]))?["status"] as? String == "missing")
            // Moved into an extension of the same type: the same
            #expect(retest(try judged([atHead, filePlan([inExtension, other], at: candidate)]))?["keys"] as? [String] == [inExtension])

            // Not one to one: the key stays, and a run again of it that finds no mutant is incomplete
            let twin = "Sources/A.swift::S.k()::negate-conditional::\(hash)"
            for plans in [[atHead, filePlan([renamed, twin, other], at: candidate)],
                          [atHead, filePlan([renamed, "\(twin)#2", other], at: candidate)],
                          [filePlan([old, twin]), filePlan([renamed, other], at: candidate)],
                          // Still a mutant at the candidate, or two plans there that disagree
                          [atHead, filePlan([old, renamed], at: candidate)],
                          [atHead, atCandidate, filePlan([inExtension], at: candidate)],
                          // No plan at one end, or one that does not count
                          [atCandidate], [atHead],
                          [filePlan([old, other], change: ["arguments": ["--since", Self.pullSince], "since": Self.pullSince,
                                                           "sinceCommit": Self.pullSince]), atCandidate],
                          [filePlan([old, other], change: ["builtFromHead": false]), atCandidate],
                          [filePlan([old, other], change: ["dirty": true]), atCandidate],
                          [filePlan([old, other], change: ["maxMutants": 5]), atCandidate],
                          [filePlan([old, other], change: ["skipped": ["Sources/A.swift": "syntax error"]]), atCandidate],
                          [filePlan([old, other], at: Self.fixture.other), atCandidate],
                          [filePlan([other]), atCandidate],
                          [atHead, filePlan([renamed, other], at: candidate, change: ["status": "needsInput"])],
                          [atHead, filePlan([renamed], at: candidate, files: ["Sources/B.swift"])],
                          // Two declarations whose code changed, not a rename: the old one still has mutants at the
                          // candidate, and the other had some at the head
                          [filePlan([old, "Sources/A.swift::T.g()::negate-conditional::00000000000000cc"]),
                           filePlan(["Sources/A.swift::S.f()::negate-conditional::00000000000000dd",
                                     "Sources/A.swift::T.g()::negate-conditional::\(hash)"], at: candidate)],
                          [atHead, filePlan([renamed, "Sources/A.swift::S.f()::boundary::00000000000000dd"], at: candidate)],
                          [filePlan([old, "Sources/A.swift::S.g()::boundary::00000000000000ee"]), atCandidate],
                          // Only part of the declaration moved: it lost a mutant, or gained one
                          [filePlan([old, "Sources/A.swift::S.f()::boundary::00000000000000ee"]), atCandidate],
                          [atHead, filePlan([renamed, "Sources/A.swift::S.g()::boundary::00000000000000ee"], at: candidate)]] {
                #expect(retest(try judged(plans))?["keys"] as? [String] == [old], "\(plans)")
            }
            #expect(retest(try judged([atHead, filePlan([renamed, twin], at: candidate)], rerun: [:], only: [old]))?["status"]
                    as? String == "incomplete")

            // A file renamed, as git tells it: the mutant of its new path
            let moved = "Sources/B.swift::S.f()::negate-conditional::\(hash)"
            let gone = ["path at \(Self.pullHead) \(candidate) Sources/A.swift": "Sources/B.swift"]
            #expect(retest(try judged([atHead, filePlan([moved], at: candidate, files: ["Sources/B.swift"])], paths: gone))?["keys"]
                    as? [String] == [moved])
            #expect(retest(try judged([atHead, filePlan([moved], at: candidate, files: ["Sources/B.swift"])],
                                      paths: ["path at \(Self.pullHead) \(candidate) Sources/A.swift": NSNull()]))?["keys"]
                    as? [String] == [old])
            // ... renamed too, but not the declaration of the key, which is still there with other code
            #expect(retest(try judged([atHead, filePlan(["Sources/B.swift::S.f()::boundary::00000000000000dd",
                                                         "Sources/B.swift::S.g()::negate-conditional::\(hash)"],
                                                        at: candidate, files: ["Sources/B.swift"])], paths: gone))?["keys"]
                    as? [String] == [old])
            #expect(retest(try judged([atHead, filePlan(["Sources/B.swift::S.g()::negate-conditional::\(hash)"], at: candidate,
                                                        files: ["Sources/B.swift"])], paths: gone))?["keys"]
                    as? [String] == ["Sources/B.swift::S.g()::negate-conditional::\(hash)"])

            // Two keys of the row that would name the same mutant: neither is mapped
            let elsewhere = "Sources/C.swift::S.f()::negate-conditional::\(hash)"
            try write([old, elsewhere])
            let both = try judged([atHead, filePlan([elsewhere], files: ["Sources/C.swift"]), atCandidate],
                                  paths: ["path at \(Self.pullHead) \(candidate) Sources/C.swift": "Sources/A.swift"])
            #expect(retest(both)?["keys"] as? [String] == [old, elsewhere].sorted(), "\(retest(both) ?? [:])")
            // ... nor one whose mutant at the candidate is another key of the row
            try write([old, renamed])
            #expect(retest(try judged([atHead, atCandidate]))?["keys"] as? [String] == [old, renamed].sorted())
        }
    }

    /// A pass of checks.yml records its killing tests in the report of its artifact, which GitHub keeps 14 days: read
    /// when a later commit changed tests, the pull request is checked as a local pass is (#435); once it expired, the
    /// pull request is named as not checked.
    @Test func readsTheKillingTestsOfARunOfChecksYmlFromItsArtifact() throws {
        let first = "Sources/A.swift::f()::op::1"
        let kept = try Self.run(case: "per-pull-github-tests-changed")
        let row = try #require(((kept.report["sections"] as? [String: Any])?["retests"] as? [[String: Any]])?.first,
                               "\(kept.output)")
        #expect(row["status"] as? String == "missing" && row["keys"] as? [String] == [first], "\(row)")
        #expect((kept.report["retests_unchecked"] as? [String])?.isEmpty == true)
        let expired = try Self.run(case: "per-pull-github-tests-changed-expired")
        #expect(expired.report["retests_unchecked"] as? [String] == ["#501"], "\(expired.output)")
        #expect(((expired.report["sections"] as? [String: Any])?["retests"] as? [[String: Any]])?.isEmpty != false)
        // Without a later change of tests, the artifact is not read (the replay has no answer for it)
        #expect(try Self.run(case: "per-pull-github").pulls["#501"]?["status"] as? String == "passed")
    }

    /// A run at the candidate since a merged pull request's merge base also mutates the lines that later pull requests
    /// changed: a survivor there is that pull request's to answer, in its own row, which fails on it unless its
    /// description explains it. The run counts for this pull request when every survivor is on such lines (git blame at
    /// the candidate); one on its own lines, on a line of a commit that no row of the release checks, or where git
    /// cannot tell, still fails it (#435).
    @Test func aRunAtTheCandidateLeavesToLaterPullRequestsTheSurvivorsOnTheirLines() throws {
        try Self.withTemporaryDirectory { directory in
            let replay = try Self.replayFile("per-pull-survivors-later", in: directory)
            func judged(_ spans: [String: (Int, Int)]) throws -> [String: Any] {
                let keys = spans.keys.sorted()
                let line = "self-mutation: \(keys.count) mutants: \(keys.count) Survived (Survived: add a test, accept an"
                    + " equivalent mutant, or explain it in the pull request: its stable key, then \"Reason:\" and why; see"
                    + " reports/self-mutation/report.md)"
                var object = try #require(try JSONSerialization.jsonObject(with: Data(Self.pullRecord(
                    result: "failed", survived: keys, line: line).utf8)) as? [String: Any])
                object["head"] = Self.fixture.candidate
                object["ended"] = "2026-12-30T12:30:00Z"
                object["survivedLines"] = spans.mapValues { ["Sources/A.swift", $0.0, $0.1] as [Any] }
                let atCandidate = String(decoding: try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
                                         as: UTF8.self)
                let path = directory.appendingPathComponent("results.jsonl")
                try ([Self.pullRecord(result: "failed"), atCandidate].joined(separator: "\n") + "\n")
                    .write(to: path, atomically: true, encoding: .utf8)
                lastPulls = try Self.run(replay, ["--local", path.path]).pulls
                return try #require(lastPulls["#501"])
            }
            var lastPulls: [String: [String: Any]] = [:]
            // On the lines of the candidate's own commit (another row): the run passes for #501, and the survivor goes
            // to that row, which fails on it (it has no description to explain it)
            let theirs = try judged(["Sources/A.swift::f()::op::1": (10, 12)])
            #expect(theirs["status"] as? String == "passed", "\(theirs)")
            #expect((theirs["reason"] as? String)?.contains("changed last (5ca1ab1e0000): handed to its row") == true, "\(theirs)")
            let other = try #require(lastPulls["5ca1ab1e0000"])
            #expect(other["status"] as? String == "failed", "\(other)")
            #expect((other["reason"] as? String)?.contains("in the run for #501: Sources/A.swift::f()::op::1") == true, "\(other)")
            // A line not changed since the merge base does not make it the pull request's own
            #expect(try judged(["Sources/A.swift::f()::op::4": (40, 41)])["status"] as? String == "passed")
            // On its own lines, or on a line of a commit that no row checks: it still fails
            #expect(try judged(["Sources/A.swift::f()::op::2": (20, 20)])["status"] as? String == "failed")
            #expect(try judged(["Sources/A.swift::f()::op::3": (30, 30)])["status"] as? String == "failed")
            #expect(try judged(["Sources/A.swift::f()::op::1": (10, 12), "Sources/A.swift::f()::op::2": (20, 20)])["status"]
                    as? String == "failed")
        }
    }

    /// A survivor of a run at the candidate since a merged pull request's merge base counts as explained by its
    /// description only as on its head (#601): the description explains that key, a deciding pass on the head counted
    /// it as explained there, and the declaration that encloses it has the same text in that run's commit and at the
    /// candidate. Each counterexample keeps the run failed.
    @Test func aRunAtTheCandidateUsesTheDescriptionOnlyAsOnTheHead() throws {
        let key = "Sources/A.swift::S.f()::boundary::00000000000000aa"
        let other = "Sources/A.swift::S.g()::boundary::00000000000000bb"
        let later = "Sources/A.swift::T.h()::boundary::00000000000000cc"
        let own = "Sources/A.swift::T.k()::boundary::00000000000000dd"
        let declaration = "    /// Whether it is positive.\n    @inline(__always) func f() -> Bool {\n        let a = 1\n        return a > 0\n    }\n"
        let atHead = "struct S {\n" + declaration + "}\n"
        // At the candidate, four lines were added before the declaration: the survivor is on line 9, not 5
        let atCandidate = "import Foundation\n\n// Added later\nstruct S {\n    var x = 0\n" + declaration + "}\n"
        let survivedLine = { (count: Int) in
            "self-mutation: \(count) mutants: \(count) Survived (Survived: add a test, accept an equivalent mutant, or"
                + " explain it in the pull request: its stable key, then \"Reason:\" and why; see reports/self-mutation/report.md)"
        }
        try Self.withTemporaryDirectory { directory in
            /// The row of #501 and its run at the candidate, with the head's run explaining `headSpans` (nil: the
            /// head's run does not say where they are) and the candidate's run failing on `candidateSpans`.
            func judged(headSpans: [String: (Int, Int)]?, headKeys: [String]? = nil, candidateSpans: [String: (Int, Int)],
                        body: String? = nil, head: String = atHead, candidate: String = atCandidate)
                throws -> (row: [String: Any], atCandidate: [String: Any], pulls: [String: [String: Any]]) {
                var answers = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath:
                    try Self.replayFile("per-pull-survivors-later", in: directory)))) as? [String: Any])
                var facts = try #require(answers["facts"] as? [String: Any])
                facts["show \(Self.pullHead) Sources/A.swift"] = head
                facts["show \(Self.fixture.candidate) Sources/A.swift"] = candidate
                // The lines of the survivor at the candidate were changed last by #501 itself
                for line in [1, 9, 10] {
                    facts["blame \(Self.fixture.candidate) Sources/A.swift \(line) \(line)"] = [String(repeating: "a1", count: 20)]
                }
                answers["facts"] = facts
                var responses = try #require(answers["responses"] as? [String: Any])
                let pullsPath = "repos/RyoHirota68/xcmutate/commits/a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1/pulls"
                var pull = try #require((responses[pullsPath] as? [[String: Any]])?.first)
                pull["body"] = body ?? "Fixes a bug.\n\n- `\(key)` is equivalent. Reason: `a` is 1, so `>` and `>=` agree\n"
                responses[pullsPath] = [pull]
                answers["responses"] = responses
                let replay = directory.appendingPathComponent("replay-\(UUID().uuidString).json")
                try JSONSerialization.data(withJSONObject: answers).write(to: replay)

                let keys = headKeys ?? (headSpans ?? [:]).keys.sorted()
                var onHead = try #require(try JSONSerialization.jsonObject(with: Data(Self.pullRecord(
                    result: "failed", survived: keys, line: survivedLine(keys.count)).utf8)) as? [String: Any])
                if let headSpans {
                    onHead["survivedLines"] = headSpans.mapValues { ["Sources/A.swift", $0.0, $0.1] as [Any] }
                }
                let candidateKeys = candidateSpans.keys.sorted()
                var there = try #require(try JSONSerialization.jsonObject(with: Data(Self.pullRecord(
                    result: "failed", survived: candidateKeys, line: survivedLine(candidateKeys.count)).utf8)) as? [String: Any])
                there["head"] = Self.fixture.candidate
                there["ended"] = "2026-12-30T12:30:00Z"
                there["survivedLines"] = candidateSpans.mapValues { ["Sources/A.swift", $0.0, $0.1] as [Any] }
                let lines = try [onHead, there].map {
                    String(decoding: try JSONSerialization.data(withJSONObject: $0, options: [.sortedKeys]), as: UTF8.self)
                }
                let path = directory.appendingPathComponent("results-\(UUID().uuidString).jsonl")
                try (lines.joined(separator: "\n") + "\n").write(to: path, atomically: true, encoding: .utf8)
                let pulls = try Self.run(replay.path, ["--local", path.path]).pulls
                let row = try #require(pulls["#501"])
                let evidence = try #require(row["evidence"] as? [[String: Any]])
                let found = try #require(evidence.first { $0["atCandidate"] as? Bool == true }, "\(row)")
                return (row, found, pulls)
            }
            func status(_ result: (row: [String: Any], atCandidate: [String: Any], pulls: [String: [String: Any]])) -> String? {
                result.atCandidate["status"] as? String
            }

            // The same declaration at both ends, explained on the head: the run at the candidate passes for #501
            let carried = try judged(headSpans: [key: (5, 5)], candidateSpans: [key: (9, 9)])
            #expect(carried.row["status"] as? String == "passed", "\(carried.row)")
            #expect(status(carried) == "passed", "\(carried.atCandidate)")
            #expect((carried.atCandidate["reason"] as? String)?.contains("explains \(key) as on its head") == true,
                    "\(carried.atCandidate)")
            #expect(carried.atCandidate["carried"] as? [String] == [key])

            // A line of the declaration's body changed (not the mutated one, so the key is the same), or its comment
            let changedBody = atCandidate.replacingOccurrences(of: "let a = 1", with: "let a = 2")
            #expect(status(try judged(headSpans: [key: (5, 5)], candidateSpans: [key: (9, 9)], candidate: changedBody))
                    == "failed")
            let changedComment = atCandidate.replacingOccurrences(of: "let a = 1", with: "let a = 1 // one")
            #expect(status(try judged(headSpans: [key: (5, 5)], candidateSpans: [key: (9, 9)], candidate: changedComment))
                    == "failed")
            // Its documentation comment, from the end of the declaration before it
            let changedDocumentation = atCandidate.replacingOccurrences(of: "Whether it is positive", with: "Whether it is above 0")
            #expect(status(try judged(headSpans: [key: (5, 5)], candidateSpans: [key: (9, 9)],
                                      candidate: changedDocumentation)) == "failed")
            // An attribute on a line of its own, with parentheses in its arguments
            let attributed = { (text: String, help: String) in
                text.replacingOccurrences(of: "@inline(__always) ", with: "@Option(help: Help(\"\(help)\"))\n    ")
            }
            #expect(status(try judged(headSpans: [key: (6, 6)], candidateSpans: [key: (10, 10)], head: attributed(atHead, "n"),
                                      candidate: attributed(atCandidate, "n"))) == "passed")
            #expect(status(try judged(headSpans: [key: (6, 6)], candidateSpans: [key: (10, 10)], head: attributed(atHead, "n"),
                                      candidate: attributed(atCandidate, "m"))) == "failed")
            // An attribute of the declaration changed
            let changedAttribute = atCandidate.replacingOccurrences(of: "@inline(__always) ", with: "")
            #expect(status(try judged(headSpans: [key: (5, 5)], candidateSpans: [key: (9, 9)],
                                      candidate: changedAttribute)) == "failed")
            // The description does not explain the key (the head's run then fails too)
            let unexplained = try judged(headSpans: [key: (5, 5)], candidateSpans: [key: (9, 9)], body: "Fixes a bug.\n")
            #expect(status(unexplained) == "failed")
            #expect(unexplained.row["status"] as? String == "failed")
            // The description explains it, but the head's run did not have it among its survivors: the explanation was
            // not written for that mutant's run
            let both = "Fixes a bug.\n\n- `\(key)` Reason: both values agree here\n- `\(other)` Reason: both values agree here\n"
            let notOnHead = try judged(headSpans: [other: (5, 5)], candidateSpans: [key: (9, 9)], body: both)
            #expect(notOnHead.row["status"] as? String == "passed", "\(notOnHead.row)")
            #expect(status(notOnHead) == "failed")
            // The head's run does not say where its survivors are
            #expect(status(try judged(headSpans: nil, headKeys: [key], candidateSpans: [key: (9, 9)])) == "failed")
            // The lines are outside any declaration
            let topLevel = "_ = 1 > 0\n"
            #expect(status(try judged(headSpans: [key: (1, 1)], candidateSpans: [key: (1, 1)], head: topLevel,
                                      candidate: topLevel)) == "failed")
            // The file may hold a regex literal, which the reader of declarations does not parse
            let regex = atCandidate + "let pattern = /a+/\n"
            #expect(status(try judged(headSpans: [key: (5, 5)], candidateSpans: [key: (9, 9)], head: atHead + "let pattern = /a+/\n",
                                      candidate: regex)) == "failed")
            // The declaration around the lines is not the key's (`S.f()`)
            let renamed = { (text: String) in text.replacingOccurrences(of: "func f()", with: "func g()") }
            #expect(status(try judged(headSpans: [key: (5, 5)], candidateSpans: [key: (9, 9)], head: renamed(atHead),
                                      candidate: renamed(atCandidate))) == "failed")
            // Another survivor on the pull request's own lines: the run still fails
            #expect(status(try judged(headSpans: [key: (5, 5)], candidateSpans: [key: (9, 9), own: (20, 20)])) == "failed")
            // Another survivor on lines that a later pull request changed last: passed, and that one is handed to its row
            let mixed = try judged(headSpans: [key: (5, 5)], candidateSpans: [key: (9, 9), later: (10, 12)])
            #expect(status(mixed) == "passed", "\(mixed.atCandidate)")
            #expect((mixed.atCandidate["handed"] as? [String: [String]])?["5ca1ab1e0000"] == [later], "\(mixed.atCandidate)")
            #expect(mixed.atCandidate["carried"] as? [String] == [key])
            // #501 passed on its head, and this run answers the tests changed later: the survivor handed on still
            // fails the row of the pull request that changed its lines last
            #expect(mixed.row["status"] as? String == "passed")
            #expect(mixed.pulls["5ca1ab1e0000"]?["status"] as? String == "failed", "\(String(describing: mixed.pulls["5ca1ab1e0000"]))")
        }
    }

    /// What a run at the candidate reads of the head (#601): only the pass that decided the row on the head, the
    /// declaration around the survivor past a protocol's requirement, and a run of checks.yml at the candidate too.
    @Test func theExplanationAtTheCandidateComesFromTheDecidingPassAndReachesRunsOnGitHub() throws {
        let code = #"""
        import importlib.util, json, sys
        spec = importlib.util.spec_from_file_location("rr", sys.argv[1])
        m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
        key = "Sources/A.swift::S.f()::boundary::00000000000000aa"
        span = ["Sources/A.swift", 5, 5]
        passed = {"status": "passed", "commit": "c" * 40, "explained": {key: span}}
        # Only a pass that decided the row: not a failure, not a run at the candidate, not a pass without the spans
        print(json.dumps([sorted(m.explained_on_head(d)) for d in (
            passed, dict(passed, status="failed"), dict(passed, atCandidate=True), {"status": "passed", "commit": "c" * 40},
            None, dict(passed, explained={key: None}))]))
        # A protocol's requirement before the type: not the declaration around the survivor
        class Source:
            def __init__(self, texts): self.texts = texts
            def fact(self, name, compute): return self.texts[name]
        text = "protocol P {\n    func run()\n}\nstruct S {\n    func f() -> Bool {\n        return 1 > 0\n    }\n}\n"
        source = Source({"show c Sources/A.swift": text})
        print(json.dumps(m.declaration_text(source, "c", "Sources/A.swift", 6, 6, key)))
        # A run of checks.yml at the candidate that failed on that survivor alone
        line = ("self-mutation: 1 mutants: 1 Survived (Survived: add a test, accept an equivalent mutant, or explain it"
                " in the pull request: its stable key, then \"Reason:\" and why; see reports/self-mutation/report.md)")
        candidate, since = "5" * 40, "3" * 40
        m.jobs_of = lambda source, run_id, every_attempt=False: [
            {"name": "checks", "id": 7, "runner_name": "r", "status": "completed", "completed_at": "2026-12-30T12:00:00Z",
             "started_at": "2026-12-30T11:00:00Z", "html_url": "u"}]
        m.pull_log = lambda source, job_id: {"commit": candidate, "checks": ["self-mutation"], "xcode": None, "swift": None,
                                             "base": since, "results": {"self-mutation": ("failed", 60, line, None)}}
        m.resolve = lambda source, ref: ref
        m.artifact_results = lambda source, kept: [{"key": key, "status": "Survived", "killedBy": [],
                                                   "file": "Sources/A.swift", "start": 9, "end": 9}]
        run = {"id": 1, "event": "workflow_dispatch", "head_branch": "main", "status": "completed",
               "display_title": f"Checks of {candidate}: self-mutation (since {since})", "created_at": "2026-12-30T10:00:00Z",
               "html_url": "u"}
        target = {"head": "4" * 40, "since": since, "since_is": "its merge base", "merged": None, "head_in_main": True}
        for carried in (lambda k, f, a, b: k == key and (f, a, b) == ("Sources/A.swift", 9, 9), None):
            got = m.github_pull_items(None, [run], target, [], candidate, None, carried)
            print(json.dumps([(e["status"], e.get("carried")) for e in got]))
        """#
        let result = try #require(runProcess("/usr/bin/python3", ["-c", code, Self.script]))
        let lines = result.output.split(separator: "\n").map(String.init)
        #expect(lines == ["[[\"Sources/A.swift::S.f()::boundary::00000000000000aa\"], [], [], [], [], []]",
                          "\"    func f() -> Bool {\\n        return 1 > 0\\n    }\"",
                          "[[\"passed\", [\"Sources/A.swift::S.f()::boundary::00000000000000aa\"]]]",
                          "[[\"failed\", null]]"], "\(result.output)")
    }

    /// A helper of tests changed in another file than the tests that use it reaches them by name: the tests of every
    /// file that names what the changed file declares, and the tests that name those, and so on. Comments and text do
    /// not count, and what a file keeps private is looked for only there (#435).
    @Test func aHelperChangedInAnotherFileReachesTheTestsThatUseIt() throws {
        let code = #"""
        import importlib.util, json, sys
        spec = importlib.util.spec_from_file_location("rr", sys.argv[1])
        m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
        old = 'struct Support {\n    static func make(_ s: String) -> String { "a{" + s }\n    private static func hidden() {}\n}\n'
        new = old.replace('"a{"', '"b"')
        files = {
            "ATests.swift": 'import Testing\n@Suite struct ATests {\n    @Test func usesTheHelper() {\n'
                            '        let value = Support.make("x") // Other\n        #expect(value == "bx")\n    }\n'
                            '    @Test func `raw name`() { switch 1 { case let n: _ = n } }\n'
                            '    @Test func callsHidden() { _ = 1 }\n}\n',
            "BTests.swift": 'struct BTests {\n    func helper() -> String { Support.make("") }\n'
                            '    func usesHelperOfHelper() { _ = helper() }\n'
                            '    func other() { /* Support.make */ _ = "Support.make" }\n}\n',
            "Support.swift": new,
        }
        print(json.dumps(sorted(m.tests_reaching({"Support.swift": [old, new]}, files))))
        # A name used outside any declaration: any test may use it
        files["CTests.swift"] = 'let shared = Support.make("")\n_ = shared\n'
        print(json.dumps(sorted(m.tests_reaching({"Support.swift": [old, new]}, files))))
        # An initializer is named by its type
        init = 'struct Maker {\n    init(_ x: Int) {}\n}\n'
        print(json.dumps(sorted(m.tests_reaching({"Maker.swift": [init, init + "\n"]},
                                                 {"D.swift": 'struct D {\n    func usesMaker() { _ = Maker(1) }\n}\n'}))))
        # What the review found: an initializer called in an expression, an interpolation, a class function, a helper
        # inherited from a base class, a property with a private setter, a change outside any declaration
        sup = {"S.swift": [old, new]}
        reach = lambda files, changed=sup: json.dumps(sorted(m.tests_reaching(changed, files)))
        print(reach({"A.swift": 'struct A {\n    func t1() { let v = Foo.init(1); if true { _ = Support.make("x") } }\n}\n'}))
        print(reach({"C.swift": 'struct C {\n    func t3() { _ = "a\\(Support.make("y"))b" }\n}\n'}))
        print(json.dumps([d["name"] for d in m.swift_declarations('class H {\n    class func make() -> Int { 1 }\n}\n')]))
        base = 'class BaseCase {\n    func helper() -> Int { 1 }\n}\n'
        print(reach({"F.swift": 'class FooTests: BaseCase {\n    func testA() { _ = helper() }\n}\n'},
                    {"B.swift": [base, base.replace("1", "2")]}))
        fixtures = 'extension Fixtures {\n    private(set) static var sample = "a"\n}\n'
        print(reach({"T.swift": 'struct T {\n    func usesSample() { _ = sample }\n}\n'},
                    {"F.swift": [fixtures, fixtures.replace('"a"', '"b"')]}))
        print(reach({}, dict(sup, **{"E.swift": ['@_exported import Foo\n', '@_exported import Bar\n']})))
        print(reach({}, {"E.swift": ['// a\nimport Foo\n', '// b\nimport Foo\n']}))
        # Not a change outside the declarations: a file added with its imports, a class added with its attributes
        # and modifiers, a constant over several lines
        a = 'import Testing\n@Suite struct A {\n    @Test func a() {}\n}\n'
        print(reach({}, {"A.swift": [a, a + '@MainActor final class B {\n    func b() {}\n}\n']}))
        print(reach({}, {"N.swift": [None, 'import Foundation\n@testable import X\nstruct N {\n    func n() {}\n}\n']}))
        samples = 'let samples = [\n    "a",\n    1,\n]\nstruct T {\n    func testX() { _ = samples }\n}\n'
        print(reach({"S.swift": samples.replace("1,", "2,")}, {"S.swift": [samples, samples.replace("1,", "2,")]}))
        # Still a change outside the declarations: after a regex literal whose brackets do not close, an
        # `@_exported` after another attribute, top-level code that changes a word that is also a modifier or an
        # attribute
        print(reach({}, {"R.swift": ['let r = /\\(/\nfunc h() {}\nrunAll()\n', 'let r = /\\(/\nfunc h() {}\nrunSome()\n']}))
        print(reach({}, {"A.swift": ['func h() {}\n', '@testable @_exported import Foo\nfunc h() {}\n']}))
        print(reach({}, {"M.swift": ['func h() {}\nconfigure(.public)\n', 'func h() {}\nconfigure(.private)\n']}))
        print(reach({}, {"M.swift": ['func h() {}\nrun(@MainActor { a() })\n', 'func h() {}\nrun(@Sendable { a() })\n']}))
        # A regex literal whose bracket a later line closes, and a member access before a declaration
        helper = 'func helper() -> Int { 1 }\n'
        print(reach({"T.swift": 'struct T {\n    let r = /\\(/\n    let samples = [helper()]\n    func testX() { _ = samples }\n}\n'},
                    {"H.swift": [helper, helper.replace("1", "2")]}))
        print(reach({}, {"M.swift": ['let a = /\\(/\nrunAll()\nlet b = /\\)/\n', 'let a = /\\(/\nrunSome()\nlet b = /\\)/\n']}))
        print(reach({}, {"M.swift": ['level = .private\nfunc h() {}\n', 'level = .public\nfunc h() {}\n']}))
        # A regex literal that opens a brace, or one that a statement closes: the file is read as a whole; a member
        # access or a word spelled like a modifier is not taken for one
        print(reach({"T.swift": 'struct T {\n    let r = /\\{/\n    let samples = [helper()]\n    func testX() { _ = samples }\n}\n'},
                    {"H.swift": [helper, helper.replace("1", "2")]}))
        print(reach({}, {"M.swift": ['let a = /\\(/\nrunAll()\n_ = s.firstMatch(of: /\\)/)\n',
                                     'let a = /\\(/\nrunSome()\n_ = s.firstMatch(of: /\\)/)\n']}))
        private = 'let mode = Access.private; func helper() -> Int { 1 }\n'
        print(reach({"T.swift": 'struct T {\n    func testX() { _ = helper() }\n}\n'}, {"H.swift": [private, private.replace("1", "2")]}))
        print(reach({}, {"M.swift": ['mode = open\nfunc h() {}\n', 'mode = package\nfunc h() {}\n']}))
        print(reach({}, {"D.swift": ['let x = a / b\nlet y = c/d\nfunc h() { 1 }\n', 'let x = a / b\nlet y = c/d\nfunc h() { 2 }\n']}))
        # Regex literals after a keyword or at the start of a line are found, and a file with one is read from its text
        # (a quote or `/*` in it is not a string or a comment)
        print(json.dumps([m.has_regex(t) for t in ['let a = try /\\(x/', 'case /\\(x/: break', '{ s in /\\(x/ }',
                                                   'let r = #/ a+ /#', 'foo()\n/x/.firstMatch(in: s)', 'let x = a / b',
                                                   'let y = c/d', 'let z = (a)/b', 'let p = "a/b"', '// a/b']]))
        print(reach({"T.swift": 'struct T {\n    let r = /"/\n    func testX() { _ = helper() }\n}\n'},
                    {"H.swift": [helper, helper.replace("1", "2")]}))
        print(reach({"T.swift": 'struct T {\n    let r = #/a/*b/#\n    func testX() { _ = helper() }\n}\n'},
                    {"H.swift": [helper, helper.replace("1", "2")]}))
        # An operator in a file with a regex literal: used without its name, so every test may use it
        print(reach({"O.swift": 'let re = /x/\nfunc +(a: Box, b: Box) -> Int { helper() }\n',
                     "T.swift": 'struct T {\n    func testY() { _ = Box() + Box() }\n}\n'},
                    {"H.swift": [helper, helper.replace("1", "2")]}))
        # A plain import counts with the imports of its whole test target (test_names_changed compares them)
        print(json.dumps({k: sorted(v) for k, v in sorted(m.imported_modules({
            "r:Tests/X/A.swift": 'import Foundation\n@testable import Y\n// import Z\n',
            "r:Tests/W/B.swift": 'import struct Ops.Plus\n'}).items())}))
        # Survivors handed on are collected before any row changes: the order of the rows does not matter
        for order in ([0, 1, 2], [1, 0, 2]):
            rows = [{"check": "A", "status": "passed", "decided_by": {"handed": {"B": ["k1"]}}},
                    {"check": "B", "status": "passed", "decided_by": {"handed": {"C": ["k2"]}}},
                    {"check": "C", "status": "passed", "decided_by": {}}]
            rows = [rows[i] for i in order]
            m.hand_survivors(rows, [{"label": l, "body": ""} for l in "ABC"], lambda line, key: False)
            print(json.dumps(sorted((r["check"], r["status"]) for r in rows)))
        """#
        let result = try #require(runProcess("/usr/bin/python3", ["-c", code, Self.script]))
        let lines = result.output.split(separator: "\n").map(String.init)
        #expect(lines.first == "[\"helper\", \"hidden\", \"make\", \"usesHelperOfHelper\", \"usesTheHelper\"]", "\(result.output)")
        #expect(lines.dropFirst().first == "[\"*\"]", "\(result.output)")
        #expect(lines.dropFirst(2).first == "[\"usesMaker\"]", "\(result.output)")
        #expect(Array(lines.dropFirst(3)) == ["[\"hidden\", \"make\", \"t1\"]", "[\"hidden\", \"make\", \"t3\"]", "[\"H\", \"make\"]",
                                             "[\"helper\", \"testA\"]", "[\"usesSample\"]", "[\"*\"]", "[]",
                                             "[\"a\", \"b\"]", "[\"n\"]", "[\"testX\"]",
                                             "[\"*\"]", "[\"*\"]", "[\"*\"]", "[\"*\"]",
                                             "[\"helper\", \"testX\"]", "[\"*\"]", "[\"*\"]",
                                             "[\"helper\", \"testX\"]", "[\"*\"]", "[\"helper\", \"testX\"]", "[\"*\"]", "[\"h\"]",
                                             "[true, true, true, true, true, false, false, false, false, false]",
                                             "[\"helper\", \"testX\"]", "[\"helper\", \"testX\"]",
                                             "[\"*\"]",
                                             "{\"W\": [\"Ops\"], \"X\": [\"Foundation\", \"Y\"]}",
                                             "[[\"A\", \"passed\"], [\"B\", \"failed\"], [\"C\", \"failed\"]]",
                                             "[[\"A\", \"passed\"], [\"B\", \"failed\"], [\"C\", \"failed\"]]"],
                "\(result.output)")
    }

    /// A line of results.jsonl written by a run-checks.py before #433 records no survivor keys: they are read from
    /// the report that the same run kept next to it, and only when that report is provably this run's (#434).
    @Test func anOlderRecordReadsItsSurvivorsFromTheReportItKept() throws {
        try Self.withTemporaryDirectory { directory in
            let replay = try Self.replayFile("per-pull", in: directory)
            let key = "Sources/A.swift::f()::op::1"
            let line = "self-mutation: 3 mutants: 2 Killed, 1 Survived (Survived: add a test, or accept an equivalent"
                + " mutant; see reports/self-mutation/report.md)"
            func judged(report: [String: Any]? = [:], selection: [String: Any] = [:], survivors: [String] = [key],
                        line: String = line) throws -> [String: Any] {
                let folder = directory.appendingPathComponent(UUID().uuidString)
                let reports = folder.appendingPathComponent("reports/self-mutation")
                try FileManager.default.createDirectory(at: reports, withIntermediateDirectories: true)
                let path = folder.appendingPathComponent("results.jsonl")
                try (Self.pullRecord(result: "failed", line: line) + "\n").write(to: path, atomically: true, encoding: .utf8)
                if let report {
                    var whole: [String: Any] = [
                        "commit": ["sha": Self.pullHead, "dirty": false], "interrupted": false, "unevaluatedCount": 0,
                        "pendingKeys": [String](), "startedAt": "2026-12-30T10:31:00Z", "finishedAt": "2026-12-30T11:29:00Z",
                        "results": [["status": "Killed", "mutant": ["key": "Sources/A.swift::f()::op::0"]],
                                    ["status": "Killed", "mutant": ["key": "Sources/A.swift::f()::op::2"]]]
                            + survivors.map { ["status": "Survived", "mutant": ["key": $0]] }]
                    whole.merge(report) { $1 }
                    try JSONSerialization.data(withJSONObject: whole).write(to: reports.appendingPathComponent("report.json"))
                    var chosen: [String: Any] = ["head": Self.pullHead, "sinceCommit": Self.pullSince]
                    chosen.merge(selection) { $1 }
                    try JSONSerialization.data(withJSONObject: chosen).write(to: reports.appendingPathComponent("selection.json"))
                }
                return try #require(try Self.run(replay, ["--local", folder.path]).pulls["#501"])
            }
            let read = try judged()
            #expect(read["status"] as? String == "passed", "\(read)")
            #expect((read["reason"] as? String)?.contains("explains each survivor") == true, "\(read)")
            // Not this run's report, or not all of it: the line stays failed
            #expect(try judged(report: nil)["status"] as? String == "failed")
            #expect(try judged(report: ["startedAt": "2026-12-30T11:40:00Z", "finishedAt": "2026-12-30T12:20:00Z"])["status"]
                    as? String == "failed")
            #expect(try judged(report: ["commit": ["sha": Self.pullSince, "dirty": false]])["status"] as? String == "failed")
            #expect(try judged(report: ["commit": ["sha": Self.pullHead, "dirty": true]])["status"] as? String == "failed")
            #expect(try judged(report: ["interrupted": true])["status"] as? String == "failed")
            #expect(try judged(report: ["unevaluatedCount": 2])["status"] as? String == "failed")
            #expect(try judged(selection: ["sinceCommit": String(repeating: "9", count: 40)])["status"] as? String == "failed")
            #expect(try judged(survivors: [key, "Sources/A.swift::f()::op::3"])["status"] as? String == "failed")
            // A survivor that the description does not explain, and a line that failed for another reason
            #expect(try judged(survivors: ["Sources/A.swift::f()::op::3"])["status"] as? String == "failed")
            #expect(try judged(line: "self-mutation: FAILED (exit 1): 3 mutants: 2 Killed, 1 Survived")["status"]
                    as? String == "failed")
        }
    }

    /// Without self-mutation among the release checks, each commit of main since the base that changed code of
    /// Sources/ needs a self-mutation of its own: a merged pull request on its head since its merge base with main
    /// before the merge, a commit pushed without one since its parent. A commit that changed no code needs none.
    @Test func eachMergedPullRequestNeedsItsOwnSelfMutation() throws {
        let result = try Self.run(case: "per-pull")
        #expect(result.status == 1, "\(result.output)")
        #expect(result.report["ready"] as? Bool == false)
        #expect(result.items["self-mutation"] == nil)
        #expect(Set(result.pulls.keys) == ["#501", "5ca1ab1e0000"], "\(result.pulls.keys)")
        let pull = try #require(result.pulls["#501"])
        #expect(pull["status"] as? String == "missing")
        #expect(pull["head"] as? String == Self.pullHead && pull["since"] as? String == Self.pullSince)
        let pushed = try #require(result.pulls["5ca1ab1e0000"])
        #expect(pushed["since"] as? String == "b2" + String(repeating: "b2", count: 19))
        #expect((pushed["reason"] as? String)?.contains("its parent") == true, "\(pushed)")
        let commands = result.report["commands"] as? [String] ?? []
        #expect(commands.contains { $0.hasPrefix("gh workflow run checks.yml -f ref=\(Self.pullHead) -f base=\(Self.pullSince)"
                                                 + " -f checks=\"self-mutation\"") }, "\(commands)")
        #expect(commands.contains { $0.contains("scripts/run-checks.py --base \(Self.pullSince) self-mutation") }, "\(commands)")
        let timing = try #require(result.report["timing"] as? [String: Any])
        #expect(timing["pulls_to_run"] as? [String] == ["#501", "5ca1ab1e0000"])
    }

    /// A pull request brought up to date with main before its merge gets a new head without a change of its own lines:
    /// a local run on the earlier head counts when what it changed since its merge base has the same patch-id as what
    /// the merged head changed since its own (#534). The description explains its survivors as for a run on the head,
    /// and the tests that main changed after the earlier merge base count as changed later (#435).
    @Test func aRunOnAnEarlierHeadOfTheSameChangeCounts() throws {
        try Self.withTemporaryDirectory { directory in
            let earlier = "e0e0" + String(repeating: "0", count: 36), other = "f0f0" + String(repeating: "0", count: 36)
            let earlierSince = "ba5e" + String(repeating: "0", count: 36)
            let a1 = String(repeating: "a1", count: 20), b2 = String(repeating: "b2", count: 20)
            func replay(_ facts: [String: Any], _ name: String) throws -> String {
                let path = try Self.replayFile(name, in: directory)
                var answers = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: path))) as? [String: Any])
                var merged = answers["facts"] as? [String: Any] ?? [:]
                merged["change \(Self.pullSince) \(Self.pullHead)"] = ["base": Self.pullSince, "id": "1d"]
                merged["change \(earlierSince) \(earlier)"] = ["base": earlierSince, "id": "1d"]
                merged["change \(earlierSince) \(other)"] = ["base": earlierSince, "id": "2d"]
                // Main changed no code between the two merge bases (#557)
                merged["code diff \(earlierSince) \(Self.pullSince)"] = ""
                for commit in [a1, b2, Self.fixture.candidate] { merged["contains \(earlier) \(commit)"] = false }
                merged["contains \(earlier) 4dffaf741c4934ddf5e05de591dc251b84b4bdc8"] = true
                merged.merge(facts) { $1 }
                answers["facts"] = merged
                let file = directory.appendingPathComponent("replay-\(UUID().uuidString).json")
                try JSONSerialization.data(withJSONObject: answers).write(to: file)
                return file.path
            }
            func on(_ head: String, _ record: String) -> String {
                record.replacingOccurrences(of: Self.pullHead, with: head)
            }
            func judged(_ lines: [String], facts: [String: Any] = [:], replay name: String = "per-pull",
                        plans: [[String: Any]] = [], extra: [String] = []) throws -> Result {
                let path = directory.appendingPathComponent("results-\(UUID().uuidString).jsonl")
                try (lines.joined(separator: "\n") + "\n").write(to: path, atomically: true, encoding: .utf8)
                return try Self.run(replay(facts, name), ["--local", path.path] + (try Self.plansFolder(plans, in: directory))
                                    + extra)
            }
            // A run of --only at the candidate with those results: its --self-mutation-dir
            func rerun(_ statuses: [String: String]) throws -> [String] {
                let folder = directory.appendingPathComponent("rerun-\(UUID().uuidString)")
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let report: [String: Any] = [
                    "commit": ["sha": Self.fixture.candidate, "dirty": false], "interrupted": false, "unevaluatedCount": 0,
                    "pendingKeys": [String](), "startedAt": "2026-12-30T12:00:00Z", "finishedAt": "2026-12-30T12:10:00Z",
                    "results": statuses.sorted { $0.key < $1.key }.map { ["mutant": ["key": $0.key], "status": $0.value] }]
                let selection: [String: Any] = ["head": Self.fixture.candidate, "builtFromHead": true, "exitStatus": 0,
                                                "arguments": statuses.keys.sorted().flatMap { ["--only", $0] }]
                try JSONSerialization.data(withJSONObject: report).write(to: folder.appendingPathComponent("report.json"))
                try JSONSerialization.data(withJSONObject: selection).write(to: folder.appendingPathComponent("selection.json"))
                return ["--self-mutation-dir", folder.path]
            }
            func row(_ lines: [String]) throws -> [String: Any] { try #require(try judged(lines).pulls["#501"]) }

            let counted = try row([on(earlier, Self.pullRecord(since: earlierSince))])
            #expect(counted["status"] as? String == "passed", "\(counted)")
            #expect((counted["reason"] as? String)?.contains("on e0e000000000, which changed the same since its merge base") == true,
                    "\(counted)")
            // Another change, a head whose change git cannot tell, or a run that would not count on the head either
            #expect(try row([on(other, Self.pullRecord(since: earlierSince))])["status"] as? String == "missing")
            let unknown = "c0c0" + String(repeating: "0", count: 36)
            #expect(try row([on(unknown, Self.pullRecord(since: earlierSince))])["status"] as? String == "missing")
            #expect(try row([on(earlier, Self.pullRecord(since: earlierSince, dirty: true))])["status"] as? String == "stale")
            #expect(try row([on(earlier, Self.pullRecord(since: earlierSince, builtFromHead: false))])["status"] as? String
                    == "incomplete")
            // The earlier head's scripts passed self-mutation whatever survived (before #226): its line proves nothing
            let oldScripts = try #require(try judged([on(earlier, Self.pullRecord(since: earlierSince))],
                                                     facts: ["contains \(earlier) 4dffaf741c4934ddf5e05de591dc251b84b4bdc8": false]).pulls["#501"])
            #expect(oldScripts["status"] as? String == "incomplete", "\(oldScripts)")
            // The description explains the survivors of the earlier head's run, as it would those of the head's
            let note = "self-mutation: 2 mutants: 1 Killed, 1 Survived (Survived: add a test, ...)"
            let explained = try row([on(earlier, Self.pullRecord(result: "failed", since: earlierSince,
                                                                 survived: ["Sources/A.swift::f()::op::1"], line: note))])
            #expect(explained["status"] as? String == "passed", "\(explained)")
            #expect((explained["reason"] as? String)?.contains("explains each survivor") == true)
            #expect(try row([on(earlier, Self.pullRecord(result: "failed", since: earlierSince,
                                                         survived: ["Sources/A.swift::f()::op::2"], line: note))])["status"]
                    as? String == "failed")
            // The newest run of the same change decides, on whichever head
            let later = { (record: String) in record.replacingOccurrences(of: "2026-12-30T11:30:00Z", with: "2026-12-30T11:45:00Z") }
            #expect(try row([on(earlier, Self.pullRecord(result: "failed", since: earlierSince)), later(Self.pullRecord())])["status"]
                    as? String == "passed")
            #expect(try row([Self.pullRecord(), later(on(earlier, Self.pullRecord(result: "failed", since: earlierSince)))])["status"]
                    as? String == "failed")

            // A pass on the head itself on GitHub (at 09:45) decides over an older failure on the earlier head, not over
            // a newer one
            let at = { (time: String, record: String) in record.replacingOccurrences(of: "2026-12-30T11:30:00Z", with: time) }
            let failedEarlier = { (time: String) in at(time, on(earlier, Self.pullRecord(result: "failed", since: earlierSince))) }
            #expect(try judged([failedEarlier("2026-12-26T08:00:00Z")], replay: "per-pull-github").pulls["#501"]?["status"]
                    as? String == "passed")
            #expect(try judged([failedEarlier("2026-12-26T10:00:00Z")], replay: "per-pull-github").pulls["#501"]?["status"]
                    as? String == "failed")
            // A run of the same change never replaces a failure on the head itself, even a newer pass
            #expect(try row([at("2026-12-30T10:00:00Z", Self.pullRecord(result: "failed")),
                             at("2026-12-30T11:00:00Z", on(earlier, Self.pullRecord(since: earlierSince)))])["status"]
                    as? String == "failed")

            // A test that main changed in b2, which the merged head has and the earlier head did not
            let key = "Sources/A.swift::f()::op::1"
            let killing = { (record: String) in record.replacingOccurrences(of: "\"exit\"", with: "\"killed\":{\"\(key)\":"
                + "[\"ATests/keepsTheLine()\"]},\"exit\"") }
            let testsChanged: [String: Any] = ["contains \(Self.pullHead) \(b2)": true]
            func retests(_ result: Result) -> [[String: Any]] {
                (result.report["sections"] as? [String: Any])?["retests"] as? [[String: Any]] ?? []
            }
            #expect(retests(try judged([killing(Self.pullRecord())], facts: testsChanged, replay: "per-pull-tests-changed")).isEmpty)
            let fromEarlier = try judged([killing(on(earlier, Self.pullRecord(since: earlierSince)))], facts: testsChanged,
                                         replay: "per-pull-tests-changed")
            #expect(retests(fromEarlier).first?["keys"] as? [String] == [key], "\(retests(fromEarlier))")

            // Main changed code between the two merge bases (#557): the code is the tool that makes and judges the
            // mutants of the pull request's lines, so the run before the rebase stands for no run of the merged head
            for file in ["Sources/Other.swift", "Sources/MutatorCore/Operators.swift", "xcmutate.yml", "scripts/self-mutation.sh"] {
                let row = try judged([killing(on(earlier, Self.pullRecord(since: earlierSince)))],
                                     facts: ["code diff \(earlierSince) \(Self.pullSince)": "\(file)\n"])
                #expect(row.pulls["#501"]?["status"] as? String == "incomplete", "\(file): \(row.pulls)")
                #expect((row.pulls["#501"]?["reason"] as? String)?.contains("main changed code") == true, "\(row.pulls)")
            }
            // ... nor when git cannot tell what main changed there
            #expect(try judged([on(earlier, Self.pullRecord(since: earlierSince))],
                               facts: ["code diff \(earlierSince) \(Self.pullSince)": NSNull()]).pulls["#501"]?["status"]
                    as? String == "incomplete")
            // ... where a newer pass of such a run leaves the row incomplete, not an older failure of it
            #expect(try judged([on(earlier, Self.pullRecord(result: "failed", since: earlierSince)),
                                later(on(earlier, Self.pullRecord(since: earlierSince)))],
                               facts: ["code diff \(earlierSince) \(Self.pullSince)": "Sources/Other.swift\n"])
                    .pulls["#501"]?["status"] as? String == "incomplete")
            // ... unless a plan at the merged head, since its merge base, makes the same mutants as the run (#558): then
            // the run counts, and every mutant it detected runs again at the candidate, whether a test changed or not
            let counting = { (line: String) in killing(on(earlier, Self.pullRecord(since: earlierSince, line: line))) }
            let one = "self-mutation: 1 mutants: 1 Killed"
            let moved: [String: Any] = ["code diff \(earlierSince) \(Self.pullSince)": "Sources/Other.swift\n",
                                        "contains \(earlier) \(a1)": true, "contains \(earlier) \(b2)": true,
                                        "test names changed \(earlier) \(Self.pullHead)": [String]()]
            let agreed = try judged([counting(one)], facts: moved, replay: "per-pull-tests-changed", plans: [Self.plan([key])])
            #expect(agreed.pulls["#501"]?["status"] as? String == "passed", "\(agreed.pulls)")
            let again = try #require(retests(agreed).first)
            #expect(again["keys"] as? [String] == [key] && again["status"] as? String == "missing", "\(again)")
            #expect((again["reason"] as? String)?.contains("main changed code after the run's merge base") == true, "\(again)")
            // ... also when the plan makes others than the run named (#586): those run again at the candidate too, as
            // NotReached ones would; so do the run's NotReached and other mutants, whose keys need not be recorded
            for (plans, line) in [([Self.plan([key, "Sources/A.swift::f()::op::9"])], one),
                                  ([Self.plan([key, "Sources/A.swift::f()::op::9"])], "self-mutation: 2 mutants: 1 Killed, 1 NotReached"),
                                  ([Self.plan([key, "Sources/A.swift::f()::op::9"])], "self-mutation: 2 mutants: 1 Killed, 1 CompileError")] {
                let row = try judged([counting(line)], facts: moved, replay: "per-pull-tests-changed", plans: plans)
                #expect(row.pulls["#501"]?["status"] as? String == "passed", "\(line): \(row.pulls)")
                let again = try #require(retests(row).first)
                #expect(again["keys"] as? [String] == [key, "Sources/A.swift::f()::op::9"].sorted(), "\(again)")
                #expect((again["reason"] as? String)?.contains("killed or did not reach") == true, "\(again)")
            }
            // The run again at the candidate decides: a mutant of the plan that did not compile there is an answer, as it
            // is at the head itself (#586), but not one that the run detected, nor one that could not be run
            let nine = "Sources/A.swift::f()::op::9"
            for (statuses, status) in [([key: "Killed", nine: "CompileError"], "passed"),
                                       ([key: "Killed", nine: "NotReached"], "passed"),
                                       ([key: "Killed", nine: "Survived"], "failed"),
                                       ([key: "CompileError", nine: "Killed"], "incomplete"),
                                       ([key: "Killed", nine: "RunnerError"], "incomplete")] {
                let result = try judged([counting(one)], facts: moved, replay: "per-pull-tests-changed",
                                        plans: [Self.plan([key, nine])], extra: try rerun(statuses))
                #expect(retests(result).first?["status"] as? String == status, "\(statuses): \(retests(result))")
            }
            // ... not when the plan lacks a mutant that the run detected, nor a plan that does not count, another head
            for (plans, line) in [([Self.plan(["Sources/A.swift::f()::op::9"])], one),
                                  ([Self.plan([key], change: ["dirty": true])], one),
                                  ([Self.plan([key], change: ["builtFromHead": false])], one),
                                  ([Self.plan([key], change: ["runOptionsOf": NSNull()])], one),
                                  ([Self.plan([key], change: ["status": "needsInput"])], one),
                                  ([Self.plan([key], change: ["head": earlier])], one),
                                  ([Self.plan([key], change: ["arguments": ["--since", Self.pullSince, "--max-mutants", "1"]])], one),
                                  ([Self.plan([key]), Self.plan([key, "Sources/A.swift::f()::op::9"])], one)] {
                let row = try judged([counting(line)], facts: moved, replay: "per-pull-tests-changed", plans: plans)
                #expect(row.pulls["#501"]?["status"] as? String == "incomplete", "\(plans) \(line): \(row.pulls)")
            }
            // ... and when neither made a mutant of the pull request's lines: the run mutated nothing, and the plan at
            // the merged head says so too (`xcmutate plan` exits with 4); nothing runs again
            let none = "self-mutation: no mutant in the lines of Sources/ that changed since \(earlierSince.prefix(12))"
            let noCandidates = Self.plan([], change: ["status": "noCandidates", "exitStatus": 4])
            let empty = try judged([on(earlier, Self.pullRecord(since: earlierSince, line: none))], facts: moved,
                                   replay: "per-pull-tests-changed", plans: [noCandidates])
            #expect(empty.pulls["#501"]?["status"] as? String == "passed", "\(empty.pulls)")
            #expect(retests(empty).isEmpty, "\(retests(empty))")
            // ... and when the plan makes a mutant there that the run did not: it runs again at the candidate
            let grown = try judged([on(earlier, Self.pullRecord(since: earlierSince, line: none))], facts: moved,
                                   replay: "per-pull-tests-changed", plans: [Self.plan([key])])
            #expect(grown.pulls["#501"]?["status"] as? String == "passed", "\(grown.pulls)")
            #expect(retests(grown).first?["keys"] as? [String] == [key], "\(retests(grown))")
            // ... but not a plan that exits with 4 and names keys
            let named = try judged([on(earlier, Self.pullRecord(since: earlierSince, line: none))], facts: moved,
                                   replay: "per-pull-tests-changed",
                                   plans: [Self.plan([key], change: ["status": "noCandidates", "exitStatus": 4])])
            #expect(named.pulls["#501"]?["status"] as? String == "incomplete", "\(named.pulls)")
            // The row says why a plan did not count the run
            func why(_ lines: [String], _ plans: [[String: Any]]) throws -> String {
                let row = try judged(lines, facts: moved, replay: "per-pull-tests-changed", plans: plans)
                return (row.pulls["#501"]?["reason"] as? String) ?? ""
            }
            #expect(try why([counting(one)], []).contains("no usable plan at the merged head"))
            #expect(try why([counting(one)], [Self.plan(["Sources/A.swift::f()::op::9"])])
                        .contains("1 of the 1 mutant that the run detected or that Survived is not among the 1 of the plan at the merged head"))
            #expect(try why([counting(one)], [Self.plan([key]), Self.plan([key, "Sources/A.swift::f()::op::9"])])
                        .contains("two plans at the merged head"))
            #expect(try why([counting("self-mutation: the run did not finish")], [Self.plan([key])])
                        .contains("its line counts no mutants of a whole run"))
            // ... a record that names fewer detected or Survived mutants than its line counts (Killed, Crash, Timeout,
            // Survived), whose missing keys the plan's others would hide
            for line in ["self-mutation: 2 mutants: 2 Killed", "self-mutation: 2 mutants: 1 Killed, 1 Timeout",
                         "self-mutation: 3 mutants: 1 Killed, 1 Crash, 1 NotReached"] {
                #expect(try why([counting(line)], [Self.plan([key, "Sources/A.swift::f()::op::9"])])
                            .contains("its line counts 2 mutants detected or Survived, its record names 1"), "\(line)")
            }
            #expect(try why([on(earlier, Self.pullRecord(since: earlierSince, line: one))], [Self.plan([key])])
                        .contains("does not name the mutants that its tests detected"))
            // ... and a failure of such a run still fails the row: a newer failure is not hidden behind an older pass
            #expect(try judged([Self.pullRecord(), later(on(earlier, Self.pullRecord(result: "failed", since: earlierSince)))],
                               facts: ["code diff \(earlierSince) \(Self.pullSince)": "Sources/Other.swift\n"])
                    .pulls["#501"]?["status"] as? String == "failed")
        }
    }

    /// The id of what a head changed is the same after a rebase that changed none of its lines, whatever the git config
    /// says about diffs, and differs when a line of context or a binary file's contents differ (#534).
    @Test func whatAHeadChangedSurvivesARebaseOnly() throws {
        let code = #"""
        import importlib.util, json, os, subprocess, sys, tempfile
        spec = importlib.util.spec_from_file_location("rr", sys.argv[1])
        m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
        repo = tempfile.mkdtemp()
        def git(*args):
            return subprocess.run(["git", "-C", repo, "-c", "user.name=t", "-c", "user.email=t@example.invalid", *args],
                                  check=True, capture_output=True, text=True).stdout.strip()
        def write(name, text):
            with open(os.path.join(repo, name), "wb") as f:
                f.write(text if isinstance(text, bytes) else text.encode())
        def commit(message):
            git("add", "-A"); git("commit", "-q", "-m", message); return git("rev-parse", "HEAD")
        lines = [f"line {n}" for n in range(1, 21)]
        git("init", "-q", "-b", "main")
        git("config", "diff.context", "0")
        write("f.swift", "\n".join(lines) + "\n"); write("blob.dat", b"\x00\x01")
        base = commit("base")
        def change(at, text, blob=None):
            copy = list(lines)
            for n, t in zip(at, text): copy[n] = t
            write("f.swift", "\n".join(copy) + "\n")
            if blob is not None: write("blob.dat", blob)
        # The pull request changes line 10 and the binary file
        git("checkout", "-q", "-b", "pr", base); change([9], ["changed 10"], b"\x00\x02"); earlier = commit("pr")
        # main changes line 1, far from it: a rebase changes none of the pull request's lines
        git("checkout", "-q", "main"); change([0], ["main 1"]); far = commit("far")
        git("checkout", "-q", "-b", "rebased", far); change([0, 9], ["main 1", "changed 10"], b"\x00\x02"); rebased = commit("pr")
        # main changes line 8, a line of the pull request's context
        git("checkout", "-q", "-b", "near", base); change([7], ["main 8"]); near = commit("near")
        git("checkout", "-q", "-b", "context", near); change([7, 9], ["main 8", "changed 10"], b"\x00\x02"); context = commit("pr")
        # main changes line 6, just above the context: the line that git names in the hunk's header, which counts
        git("checkout", "-q", "-b", "above", base); change([5], ["main 6"]); above = commit("above")
        git("checkout", "-q", "-b", "header", above); change([5, 9], ["main 6", "changed 10"], b"\x00\x02"); header = commit("pr")
        # The same lines, another binary content
        git("checkout", "-q", "-b", "binary", far); change([0, 9], ["main 1", "changed 10"], b"\x00\x03"); binary = commit("pr")
        m.REPO = repo
        class Source:
            def fact(self, key, compute): return compute()
        ids = {name: m.change_id(Source(), since, head)
               for name, since, head in [("earlier", base, earlier), ("rebased", far, rebased),
                                         ("context", near, context), ("binary", far, binary), ("header", above, header)]}
        print(json.dumps([ids["earlier"]["id"] == ids["rebased"]["id"], ids["rebased"]["base"] == far,
                          ids["earlier"]["id"] == ids["context"]["id"], ids["earlier"]["id"] == ids["binary"]["id"],
                          ids["earlier"]["id"] == ids["header"]["id"], m.change_id(Source(), far, far)]))
        """#
        let result = try #require(runProcess("/usr/bin/python3", ["-c", code, Self.script]))
        #expect(result.status == 0, "\(result.output)")
        #expect(result.output.split(separator: "\n").last == "[true, true, false, false, false, null]", "\(result.output)")
    }

    /// A whole run on an earlier head counts with runs of --only for its survivors when, from that head on, the pull
    /// request changed no code (#542): each survivor is detected by a later run of --only at a head with the same code,
    /// or explained, and the tests that changed from that head on are read as changed later (#435).
    @Test func aWholeRunCountsWithRunsOfOnlyAfterTestOnlyChanges() throws {
        try Self.withTemporaryDirectory { directory in
            let earlier = "a0a0" + String(repeating: "0", count: 36), only = "0b0b" + String(repeating: "0", count: 36)
            let base = "ba5e" + String(repeating: "0", count: 36), candidate = Self.fixture.candidate
            let explained = "Sources/A.swift::f()::op::1", detected = "Sources/A.swift::f()::op::2"
            let killed = "Sources/A.swift::f()::op::3", second = "0c0c" + String(repeating: "0", count: 36)
            let line = "self-mutation: 3 mutants: 1 Killed, 2 Survived (Survived: add a test, accept an equivalent mutant,"
                + " or explain it in the pull request: its stable key, then \"Reason:\" and why; see reports/self-mutation/report.md)"
            let paths = "Sources/ Package.swift Package.resolved xcmutate.accepted.json xcmutate.yml xcmutate.yaml"
                + " xcmutate.config.json scripts/self-mutation.sh"
            func facts(_ change: [String: Any]) -> [String: Any] {
                var facts: [String: Any] = [
                    "merge base \(base) \(earlier)": base, "merge base \(Self.pullSince) \(earlier)": base,
                    "contains \(earlier) 4dffaf741c4934ddf5e05de591dc251b84b4bdc8": true,
                    "code diff \(earlier) \(Self.pullHead)": "", "code diff \(only) \(Self.pullHead)": "",
                    "test names changed \(earlier) \(Self.pullHead)": ["addedLater"],
                    "test names changed \(only) \(Self.pullHead)": [String](),
                    "test names changed \(earlier) \(only)": ["addedLater"], "test names changed \(earlier) \(second)": ["addedLater"],
                    "code diff \(second) \(Self.pullHead)": "", "test names changed \(second) \(Self.pullHead)": [String]()]
                for commit in [String(repeating: "a1", count: 20), String(repeating: "b2", count: 20), candidate] {
                    facts["contains \(earlier) \(commit)"] = false
                }
                // The code that each head changed since its merge base: the same base, other diffs (so the diff between
                // the heads decides)
                for (commit, id) in [(Self.pullHead, "h"), (earlier, "a"), (only, "o"), (second, "s")] {
                    facts["change \(Self.pullSince) \(commit) \(paths)"] = ["base": base, "id": id]
                }
                // An earlier head that main does not have, and the tests declared at each head
                facts["contains \(Self.pullHead) \(earlier)"] = false
                facts["contains \(candidate) \(earlier)"] = false
                facts["test functions \(earlier)"] = ["keepsTheLine"]
                facts["test functions \(only)"] = ["keepsTheLine", "addedLater"]
                facts["test functions \(second)"] = ["keepsTheLine", "addedLater"]
                return facts.merging(change) { $1 }
            }
            func record(result: String = "failed", survived: [String]? = [explained, detected], change: [String: Any] = [:]) -> String {
                var object = try! JSONSerialization.jsonObject(with: Data(Self.pullRecord(
                    result: result, since: base, survived: survived, line: result == "failed" ? line : nil).utf8)) as! [String: Any]
                object["head"] = earlier
                object["killed"] = [killed: ["ATests/keepsTheLine()"]]
                object.merge(change) { $1 }
                return String(decoding: try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), as: UTF8.self)
            }
            func onlyRun(_ status: String = "Killed", head: String? = nil, started: String = "2026-12-30T11:40:00Z",
                         finished: String = "2026-12-30T11:50:00Z", arguments: [String] = ["--only", detected],
                         interrupted: Bool = false, logged: Bool = true) throws -> String {
                let folder = directory.appendingPathComponent(UUID().uuidString)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let at = head ?? only
                let report: [String: Any] = [
                    "commit": ["sha": at, "dirty": false], "interrupted": interrupted, "unevaluatedCount": 0,
                    "pendingKeys": [String](), "startedAt": started, "finishedAt": finished,
                    "results": [["status": status, "mutant": ["key": detected], "killedBy": ["BTests/addedLater()"]]]]
                let selection: [String: Any] = ["head": at, "builtFromHead": true, "exitStatus": 0, "arguments": arguments]
                if logged {
                    // A line of only-runs.jsonl, as scripts/self-mutation-record.py appends it
                    let log = folder.appendingPathComponent("only-runs.jsonl")
                    let line = try JSONSerialization.data(withJSONObject: ["report": report, "selection": selection])
                    try (String(decoding: line, as: UTF8.self) + "\n").write(to: log, atomically: true, encoding: .utf8)
                    return log.path
                }
                try JSONSerialization.data(withJSONObject: report).write(to: folder.appendingPathComponent("report.json"))
                try JSONSerialization.data(withJSONObject: selection).write(to: folder.appendingPathComponent("selection.json"))
                return folder.path
            }
            func judged(_ lines: [String], runs: [String], facts change: [String: Any] = [:],
                        replay name: String = "per-pull") throws -> Result {
                let path = try Self.replayFile(name, in: directory)
                var answers = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: path))) as? [String: Any])
                answers["facts"] = (answers["facts"] as? [String: Any] ?? [:]).merging(facts(change)) { $1 }
                let replay = directory.appendingPathComponent("replay-\(UUID().uuidString).json")
                try JSONSerialization.data(withJSONObject: answers).write(to: replay)
                let results = directory.appendingPathComponent("results-\(UUID().uuidString).jsonl")
                try (lines.joined(separator: "\n") + "\n").write(to: results, atomically: true, encoding: .utf8)
                return try Self.run(replay.path, ["--local", results.path] + runs.flatMap { ["--self-mutation-dir", $0] })
            }
            func status(_ lines: [String], runs: [String], facts change: [String: Any] = [:]) throws -> String? {
                try judged(lines, runs: runs, facts: change).pulls["#501"]?["status"] as? String
            }

            let counted = try #require(try judged([record()], runs: [onlyRun()]).pulls["#501"])
            #expect(counted["status"] as? String == "passed", "\(counted)")
            #expect((counted["reason"] as? String)?.contains("1 survivor detected by --only on 0b0b00000000; 1 explained") == true,
                    "\(counted)")
            // A whole run that passed needs no run of --only
            #expect(try status([record(result: "passed", survived: nil)], runs: []) == "passed")
            // (3) A survivor that no run of --only detects, that ran before the whole run, at another code, with another
            // option, or none at all: the whole run proves nothing more
            #expect(try status([record()], runs: [onlyRun("Survived")]) == "incomplete")
            #expect(try status([record()], runs: [onlyRun(started: "2026-12-30T11:00:00Z")]) == "incomplete")
            #expect(try status([record()], runs: []) == "incomplete")
            #expect(try status([record()], runs: [onlyRun()], facts: ["code diff \(only) \(Self.pullHead)": "Sources/A.swift\n"])
                    == "incomplete")
            #expect(try status([record()], runs: [onlyRun(arguments: ["--only", detected, "--timeout-factor", "0.01"])])
                    == "incomplete")
            // A run of --only with the tests of the whole run says nothing new; at one head, a run that did not detect
            // it decides over a later one that did; a later head with more tests decides
            #expect(try status([record()], runs: [onlyRun(head: earlier)]) == "incomplete")
            #expect(try status([record()], runs: [onlyRun("Survived"), onlyRun(finished: "2026-12-30T11:55:00Z")]) == "incomplete")
            // ... or at another head with the same code that has the test that detected it; a head without that test
            // does not
            #expect(try status([record()], runs: [onlyRun("Survived"), onlyRun(head: second, finished: "2026-12-30T11:55:00Z")])
                    == "incomplete")
            #expect(try status([record()], runs: [onlyRun("Survived"), onlyRun(head: second, finished: "2026-12-30T11:55:00Z")],
                               facts: ["test functions \(only)": ["keepsTheLine"]]) == "passed")
            // ... also a run at that head with another option, or from before the whole run
            #expect(try status([record()], runs: [onlyRun("Survived", arguments: ["--only", detected, "--timeout-factor", "5"]),
                                                  onlyRun()]) == "incomplete")
            #expect(try status([record()], runs: [onlyRun("Survived", started: "2026-12-30T11:00:00Z",
                                                          finished: "2026-12-30T11:10:00Z"), onlyRun()]) == "incomplete")
            // A detection only in a folder of reports, which a later run replaces: the log of every run is needed; a
            // miss in such a folder still decides
            #expect(try status([record()], runs: [onlyRun(logged: false)]) == "incomplete")
            #expect(try status([record()], runs: [onlyRun("Survived", logged: false), onlyRun()]) == "incomplete")
            // A newer whole run since the same commit that git cannot place keeps the older one from deciding
            let lost = "0e0e" + String(repeating: "0", count: 36)
            #expect(try status([record(result: "passed", survived: nil),
                                record(change: ["head": lost, "ended": "2026-12-30T11:35:00Z"])], runs: [],
                               facts: ["merge base \(base) \(lost)": NSNull(), "merge base \(Self.pullSince) \(lost)": NSNull(),
                                       "contains \(Self.pullHead) \(lost)": false, "contains \(candidate) \(lost)": false])
                    == "incomplete")
            // ... a run cut short, and a run at a head that git cannot read (the replay has no fact of it)
            #expect(try status([record()], runs: [onlyRun("Survived", interrupted: true), onlyRun()]) == "incomplete")
            let unknown = "0d0d" + String(repeating: "0", count: 36)
            #expect(try status([record()], runs: [onlyRun("Survived", head: unknown), onlyRun()]) == "incomplete")
            // A head that is not a full SHA is not read
            #expect(try status([record()], runs: [onlyRun(head: "--output=x")]) == "incomplete")
            // The newest whole run at that code decides, also when it does not count: a later one with a survivor that
            // nothing detects, or one that failed for another reason
            #expect(try status([record(result: "passed", survived: nil),
                                record(change: ["ended": "2026-12-30T11:45:00Z"])], runs: [onlyRun()]) == "incomplete")
            #expect(try status([record(result: "passed", survived: nil),
                                record(change: ["ended": "2026-12-30T11:35:00Z",
                                                "line": "self-mutation: FAILED (exit 1): the build failed"])], runs: [])
                    == "incomplete")
            // A line without its base or its end cannot be placed; one without its killing tests does not count
            #expect(try status([record(change: ["since": NSNull(), "baseCommit": NSNull()])], runs: [onlyRun()]) == "missing")
            #expect(try status([record(change: ["ended": NSNull()])], runs: [onlyRun()]) == "missing")
            #expect(try status([record(change: ["killed": NSNull()])], runs: [onlyRun()]) == "incomplete")
            // Rebased onto a later main without a change of its code: the whole run counts with the run of --only, and
            // its own line, read as a run of the same change, does not keep the row failed
            let rebased: [String: Any] = [
                "code diff \(earlier) \(Self.pullHead)": "Sources/B.swift\n",
                "change \(Self.pullSince) \(Self.pullHead) \(paths)": ["base": Self.pullSince, "id": "c0de"],
                "change \(Self.pullSince) \(earlier) \(paths)": ["base": base, "id": "c0de"],
                "change \(Self.pullSince) \(only) \(paths)": ["base": base, "id": "c0de"],
                "code diff \(base) \(Self.pullSince)": "",
                "change \(Self.pullSince) \(Self.pullHead)": ["base": Self.pullSince, "id": "1d"],
                "change \(base) \(earlier)": ["base": base, "id": "1d"]]
            let afterRebase = try #require(try judged([record()], runs: [onlyRun()], facts: rebased).pulls["#501"])
            #expect(afterRebase["status"] as? String == "passed", "\(afterRebase)")
            // A miss at a head of the same change whose merge base main changed code after still decides over a
            // detection (#557): which of the two the merged head would give is not known; a head of another change does not
            let otherBase = "0b5e" + String(repeating: "0", count: 36)
            let missAt: (String) -> [String: Any] = { id in
                ["change \(Self.pullSince) \(second) \(paths)": ["base": otherBase, "id": id],
                 "code diff \(otherBase) \(base)": "Sources/C.swift\n"]
            }
            let missThenHit = [try onlyRun("Survived", head: second, finished: "2026-12-30T11:45:00Z"), try onlyRun()]
            #expect(try status([record()], runs: missThenHit, facts: missAt("h")) == "incomplete")
            #expect(try status([record()], runs: missThenHit, facts: missAt("x")) == "passed")
            // ... nor when main changed code between the two merge bases (#557): the whole run's own line (the same
            // whole change) then keeps its survivors and the row fails; a pass of it leaves the row incomplete
            #expect(try status([record()], runs: [onlyRun()],
                               facts: rebased.merging(["code diff \(base) \(Self.pullSince)": "Sources/C.swift\n"]) { $1 })
                    == "failed")
            let passedBefore = try #require(try judged([record(result: "passed", survived: nil)], runs: [],
                                                       facts: rebased.merging(["code diff \(base) \(Self.pullSince)": "Sources/C.swift\n"]) { $1 })
                                                .pulls["#501"])
            #expect(passedBefore["status"] as? String == "incomplete", "\(passedBefore)")
            #expect((passedBefore["reason"] as? String)?.contains("main changed code") == true, "\(passedBefore)")
            // ... unless a plan at the merged head makes the same mutants as the whole run (#558): then it counts with
            // the run of --only, and every mutant detected runs again at the candidate
            let movedFacts = rebased.merging(["code diff \(base) \(Self.pullSince)": "Sources/C.swift\n"]) { $1 }
            let planned = try Self.plansFolder([Self.plan([explained, detected, killed])], in: directory)[1]
            let afterPlan = try judged([record()], runs: [onlyRun(), planned], facts: movedFacts)
            let planRow = try #require(afterPlan.pulls["#501"])
            #expect(planRow["status"] as? String == "passed", "\(planRow)")
            #expect((planRow["reason"] as? String)?.contains("a plan at the merged head makes the 3 mutants that the run detected or that Survived") == true, "\(planRow)")
            let planRetests = (afterPlan.report["sections"] as? [String: Any])?["retests"] as? [[String: Any]] ?? []
            #expect(planRetests.first?["keys"] as? [String] == [detected, killed].sorted(), "\(planRetests)")
            // ... also when the plan makes another mutant, which runs again at the candidate too (#586)
            let otherPlan = try Self.plansFolder([Self.plan([explained, detected, killed, "Sources/A.swift::f()::op::9"])], in: directory)[1]
            let grownPlan = try judged([record()], runs: [onlyRun(), otherPlan], facts: movedFacts)
            #expect(grownPlan.pulls["#501"]?["status"] as? String == "passed", "\(grownPlan.pulls)")
            let grownRetests = (grownPlan.report["sections"] as? [String: Any])?["retests"] as? [[String: Any]] ?? []
            #expect(grownRetests.first?["keys"] as? [String] == [detected, killed, "Sources/A.swift::f()::op::9"].sorted(), "\(grownRetests)")
            // ... not when the plan lacks a mutant of the whole run (here a survivor)
            let lacking = try Self.plansFolder([Self.plan([detected, killed])], in: directory)[1]
            #expect(try status([record()], runs: [onlyRun(), lacking], facts: movedFacts) == "failed")
            // ... but not when the pull request's own change of the code differs after the rebase
            #expect(try status([record()], runs: [onlyRun()],
                               facts: rebased.merging(["change \(Self.pullSince) \(Self.pullHead) \(paths)":
                                                        ["base": Self.pullSince, "id": "c0dd"]]) { $1 })
                    == "failed")
            // A folder of reports holds the log of its runs of --only
            let logged = try onlyRun()
            #expect(try status([record()], runs: [URL(fileURLWithPath: logged).deletingLastPathComponent().path]) == "passed")
            // ... but not on the same files alone: after a rebase, a line of main that the rebase kept as it was is a
            // change of the merged head, and the whole run's own line (the same whole change) keeps its survivors
            var kept = rebased
            kept["code diff \(earlier) \(Self.pullHead)"] = ""
            kept["change \(Self.pullSince) \(Self.pullHead) \(paths)"] = ["base": Self.pullSince, "id": "other"]
            let keptRow = try #require(try judged([record()], runs: [onlyRun()], facts: kept).pulls["#501"])
            #expect(keptRow["status"] as? String == "failed", "\(keptRow)")
            // (2) The code changed after the whole run
            #expect(try status([record()], runs: [onlyRun()], facts: ["code diff \(earlier) \(Self.pullHead)": "Sources/A.swift\n"])
                    == "missing")
            // (1) Not the whole diff of the pull request: not that pull request's run. Scripts that pass whatever survives,
            // or a run that does not count: the newest run at that code proves nothing
            #expect(try status([record()], runs: [onlyRun()], facts: ["merge base \(base) \(earlier)": String(repeating: "9", count: 40)])
                    == "missing")
            #expect(try status([record()], runs: [onlyRun()], facts: ["contains \(earlier) 4dffaf741c4934ddf5e05de591dc251b84b4bdc8": false])
                    == "incomplete")
            #expect(try status([record(change: ["dirty": true])], runs: [onlyRun()]) == "incomplete")
            #expect(try status([record(change: ["builtFromHead": false])], runs: [onlyRun()]) == "incomplete")
            #expect(try status([record(survived: nil)], runs: [onlyRun()]) == "incomplete")
            // A line that failed for another reason than its survivors
            #expect(try status([record(change: ["line": "self-mutation: FAILED (exit 1): 3 mutants: 1 Killed, 2 Survived"])],
                               runs: [onlyRun()]) == "incomplete")
            // A detection by a test that the whole run had already, which let it survive there
            #expect(try status([record()], runs: [onlyRun()], facts: ["test functions \(earlier)": ["keepsTheLine", "addedLater"]])
                    == "incomplete")
            // A whole run on a commit of main that the merged head does not have (the candidate) is no head of it
            #expect(try status([record()], runs: [onlyRun()], facts: ["contains \(candidate) \(earlier)": true]) == "missing")
            // (4) A test that the pull request changed after the whole run: what it killed is run again at the candidate
            let retested = try judged([record()], runs: [onlyRun()],
                                      facts: ["test names changed \(earlier) \(Self.pullHead)": ["keepsTheLine", "addedLater"]])
            let rows = (retested.report["sections"] as? [String: Any])?["retests"] as? [[String: Any]] ?? []
            #expect(rows.first?["keys"] as? [String] == [killed], "\(rows)")
            // A test that killed a survivor in the run of --only and that the merged head does not have
            let dropped = try judged([record()], runs: [onlyRun()],
                                     facts: ["test names changed \(only) \(Self.pullHead)": ["addedLater"]])
            let droppedRows = (dropped.report["sections"] as? [String: Any])?["retests"] as? [[String: Any]] ?? []
            #expect(droppedRows.first?["keys"] as? [String] == [detected], "\(droppedRows)")
            // The mutants that no test reached in the whole run, when tests changed after it: run again at the candidate,
            // where NotReached still counts; without their keys the whole run does not count
            let notReached = "Sources/A.swift::f()::op::4"
            let reaching = try judged([record(change: ["notReached": [notReached]])], runs: [onlyRun()])
            let reachingRows = (reaching.report["sections"] as? [String: Any])?["retests"] as? [[String: Any]] ?? []
            #expect(reachingRows.first?["keys"] as? [String] == [notReached], "\(reachingRows)")
            #expect(try status([record(change: ["line": line.replacingOccurrences(of: "2 Survived", with: "2 Survived, 1 NotReached")])],
                               runs: [onlyRun()]) == "incomplete")
            let untouched = try judged([record()], runs: [onlyRun()])
            #expect(((untouched.report["sections"] as? [String: Any])?["retests"] as? [[String: Any]] ?? []).isEmpty)
        }
    }

    /// A local run counts for a pull request only on its head, on a clean tree, with the tool built from it and --since
    /// its merge base; survivors count as passed only when the description explains each one, as verify-pr.py reads it.
    @Test func aLocalRunCountsForThePullRequestItRanOn() throws {
        try Self.withTemporaryDirectory { directory in
            let replay = try Self.replayFile("per-pull", in: directory)
            func judged(_ lines: [String]) throws -> [String: Any] {
                let path = directory.appendingPathComponent("results-\(UUID().uuidString).jsonl")
                try (lines.joined(separator: "\n") + "\n").write(to: path, atomically: true, encoding: .utf8)
                return try #require(try Self.run(replay, ["--local", path.path]).pulls["#501"])
            }
            #expect(try judged([Self.pullRecord()])["status"] as? String == "passed")
            #expect(try judged([Self.pullRecord(dirty: true)])["status"] as? String == "stale")
            #expect(try judged([Self.pullRecord(builtFromHead: false)])["status"] as? String == "incomplete")
            let otherSince = try judged([Self.pullRecord(since: String(repeating: "9", count: 40))])
            #expect(otherSince["status"] as? String == "stale")
            #expect((otherSince["reason"] as? String)?.contains("not with its merge base 3e46e0000000") == true, "\(otherSince)")
            // A line written before results.jsonl recorded --since: its base commit stands for it
            #expect(try judged([Self.pullRecord(since: nil)])["status"] as? String == "stale")
            #expect(try judged([Self.pullRecord(since: nil, baseCommit: Self.pullSince)])["status"] as? String == "passed")
            let note = "self-mutation: 2 mutants: 1 Killed, 1 Survived (Survived: add a test, ...)"
            let explained = try judged([Self.pullRecord(result: "failed", survived: ["Sources/A.swift::f()::op::1"], line: note)])
            #expect(explained["status"] as? String == "passed", "\(explained)")
            #expect((explained["reason"] as? String)?.contains("explains each survivor") == true)
            // The description of an author who cannot push could be edited after the merge: it explains nothing
            let outside = try Self.replayFile("per-pull-outside-author", in: directory)
            let outsidePath = directory.appendingPathComponent("outside.jsonl")
            try (Self.pullRecord(result: "failed", survived: ["Sources/A.swift::f()::op::1"], line: note) + "\n")
                .write(to: outsidePath, atomically: true, encoding: .utf8)
            #expect(try Self.run(outside, ["--local", outsidePath.path]).pulls["#501"]?["status"] as? String == "failed")
            let unexplained = try judged([Self.pullRecord(result: "failed", survived: ["Sources/A.swift::f()::op::2"], line: note)])
            #expect(unexplained["status"] as? String == "failed")
            #expect(try judged([Self.pullRecord(result: "failed")])["status"] as? String == "failed")
            // As verify-pr.py reads results.json, the newest run at the head decides: a failure that a later pass
            // replaced before the merge does not count, and a later failure does
            let later = { (record: String) in record.replacingOccurrences(of: "2026-12-30T11:30:00Z", with: "2026-12-30T11:45:00Z") }
            #expect(try judged([Self.pullRecord(result: "failed"), later(Self.pullRecord())])["status"] as? String == "passed")
            #expect(try judged([Self.pullRecord(), later(Self.pullRecord(result: "failed"))])["status"] as? String == "failed")
            // A later line that proves nothing (Ctrl-C) does not hide a pass
            #expect(try judged([Self.pullRecord(), later(Self.pullRecord(result: "interrupted"))])["status"] as? String
                    == "passed")
            // A run on the fallback file is not the pull request's self-mutation
            let fallback = Self.pullRecord().replacingOccurrences(of: "\"exit\"", with: "\"fallback\":true,\"exit\"")
            #expect(try judged([fallback])["status"] as? String == "incomplete")
            // A failure on the head is answered by a pass at the candidate since the same merge base, which mutates
            // those lines with the candidate's tests; a failure there decides as well
            let atCandidate = { (result: String) in
                Self.pullRecord(result: result).replacingOccurrences(of: Self.pullHead, with: Self.fixture.candidate)
                    .replacingOccurrences(of: "2026-12-30T11:30:00Z", with: "2026-12-30T12:30:00Z")
            }
            let answered = try judged([Self.pullRecord(result: "failed"), atCandidate("passed")])
            #expect(answered["status"] as? String == "passed", "\(answered)")
            #expect((answered["reason"] as? String)?.hasPrefix("at the candidate since its merge base") == true, "\(answered)")
            #expect(try judged([atCandidate("passed")])["status"] as? String == "passed")
            // A failure there may be a later pull request's survivor: over a head without a run it does not decide
            #expect(try judged([atCandidate("failed")])["status"] as? String == "missing")
            // A later run at the candidate for another pull request (another merge base) hides nothing, also when it
            // ran on the fallback file
            let otherPull = atCandidate("passed").replacingOccurrences(of: Self.pullSince, with: String(repeating: "8", count: 40))
                .replacingOccurrences(of: "2026-12-30T12:30:00Z", with: "2026-12-30T13:30:00Z")
                .replacingOccurrences(of: "\"exit\"", with: "\"fallback\":true,\"exit\"")
            #expect(try judged([Self.pullRecord(result: "failed"), atCandidate("passed"), otherPull])["status"] as? String
                    == "passed")
            // It never overrides a head that passed: it also fails on the survivors of later pull requests
            #expect(try judged([Self.pullRecord(), atCandidate("failed")])["status"] as? String == "passed")
            #expect(try judged([Self.pullRecord(result: "failed"), atCandidate("failed")])["status"] as? String == "failed")
            // A failure on the head while a run at the candidate since the merge base goes on: running, and no second
            // run is suggested
            let going = try Self.replayFile("per-pull-github-waiting-at-candidate", in: directory)
            let goingPath = directory.appendingPathComponent("going.jsonl")
            try (Self.pullRecord(result: "failed") + "\n").write(to: goingPath, atomically: true, encoding: .utf8)
            let goingResult = try Self.run(going, ["--local", goingPath.path])
            #expect(goingResult.pulls["#501"]?["status"] as? String == "running", "\(goingResult.pulls)")
            #expect(!(goingResult.report["commands"] as? [String] ?? []).contains { $0.contains("ref=\(Self.fixture.candidate) -f base=\(Self.pullSince)") })
            // The advice for a failure: the run at the candidate that would replace it
            let failedPath = directory.appendingPathComponent("failed.jsonl")
            try (Self.pullRecord(result: "failed") + "\n").write(to: failedPath, atomically: true, encoding: .utf8)
            let commands = try Self.run(replay, ["--local", failedPath.path]).report["commands"] as? [String] ?? []
            #expect(commands.contains { $0.hasPrefix("gh workflow run checks.yml -f ref=\(Self.fixture.candidate) -f base=\(Self.pullSince)") },
                    "\(commands)")
            // Every commit that needs one has a pass: the report is ready
            let pushed = Self.record("self-mutation", base: "b2" + String(repeating: "b2", count: 19),
                                     baseCommit: "b2" + String(repeating: "b2", count: 19))
            let path = directory.appendingPathComponent("both.jsonl")
            try ([Self.pullRecord(), pushed].joined(separator: "\n") + "\n").write(to: path, atomically: true, encoding: .utf8)
            let ready = try Self.run(replay, ["--local", path.path])
            #expect(ready.status == 0 && ready.report["ready"] as? Bool == true, "\(ready.output)")
            // A directory of kept records: each *.jsonl in it is read (one per pull request), nothing else
            let kept = directory.appendingPathComponent("kept")
            try FileManager.default.createDirectory(at: kept, withIntermediateDirectories: true)
            try (Self.pullRecord() + "\n").write(to: kept.appendingPathComponent("pr-501-4ead000-results.jsonl"),
                                                 atomically: true, encoding: .utf8)
            try (pushed + "\n").write(to: kept.appendingPathComponent("main-5ca1ab1-results.jsonl"), atomically: true,
                                      encoding: .utf8)
            try "{\"results\": []}".write(to: kept.appendingPathComponent("pr-501-4ead000-results.json"), atomically: true,
                                          encoding: .utf8)
            let fromDirectory = try Self.run(replay, ["--local", kept.path])
            #expect(fromDirectory.status == 0, "\(fromDirectory.output)")
            try FileManager.default.removeItem(at: kept.appendingPathComponent("main-5ca1ab1-results.jsonl"))
            #expect(try Self.run(replay, ["--local", kept.path]).pulls["5ca1ab1e0000"]?["status"] as? String == "missing")
        }
    }

    /// A run of checks.yml counts for a pull request when its job checked out the head with the merge base as BASE.
    @Test func aRunOfChecksYmlCountsForThePullRequestItCheckedOut() throws {
        let result = try Self.run(case: "per-pull-github")
        let pull = try #require(result.pulls["#501"])
        #expect(pull["status"] as? String == "passed", "\(pull)")
        #expect(((pull["decided_by"] as? [String: Any])?["source"] as? String)?.hasPrefix("checks.yml run 600") == true)
        let other = try #require(try Self.run(case: "per-pull-github-other-base").pulls["#501"])
        #expect(other["status"] as? String == "stale", "\(other)")
        #expect((other["reason"] as? String)?.contains("compared with v0.22.0") == true, "\(other)")
        // Dispatched with the default base before the merge: the job compared the head with its merge base with main
        let byDefault = try #require(try Self.run(case: "per-pull-github-default-base").pulls["#501"])
        #expect(byDefault["status"] as? String == "passed", "\(byDefault)")
        // After a squash merge main does not hold the head, so the merge base is the same; after a merge that put the
        // head into main, such a run compared it with itself
        let after = try #require(try Self.run(case: "per-pull-github-default-base-after-merge").pulls["#501"])
        #expect(after["status"] as? String == "passed", "\(after)")
        let merged = try #require(try Self.run(case: "per-pull-github-default-base-after-true-merge").pulls["#501"])
        #expect(merged["status"] as? String == "stale", "\(merged)")
        // A run on the fallback file mutated none of the lines that changed
        let fallbackResult = try Self.run(case: "per-pull-github-fallback")
        let fallback = try #require(fallbackResult.pulls["#501"])
        #expect(fallback["status"] as? String == "incomplete", "\(fallback)")
        // Its head's scripts would run on the fallback file again: the command runs at the candidate instead
        let fallbackCommands = fallbackResult.report["commands"] as? [String] ?? []
        #expect(fallbackCommands.contains { $0.hasPrefix("gh workflow run checks.yml -f ref=\(Self.fixture.candidate) -f base=\(Self.pullSince)") },
                "\(fallbackCommands)")
        // A run given a branch whose log is gone names no commit: it is not counted, and does not keep the report from
        // being ready
        // Given the head's SHA, a job whose log is gone is incomplete evidence of the row, not a block of the report
        let shaGone = try Self.run(case: "per-pull-github-log-gone")
        #expect(shaGone.pulls["#501"]?["status"] as? String == "incomplete", "\(shaGone.pulls)")
        #expect((shaGone.report["warnings"] as? [String] ?? []).allSatisfy { !$0.contains("job 611") })
        // A run given a branch whose first attempt failed (the baseline) and whose rerun passed at the same head
        let rerun = try Self.run(case: "per-pull-github-rerun-branch")
        #expect(rerun.pulls["#501"]?["status"] as? String == "passed", "\(rerun.pulls)")
        let gone = try Self.run(case: "per-pull-github-branch-log-gone")
        #expect(gone.pulls["#501"]?["status"] as? String == "missing", "\(gone.pulls)")
        #expect((gone.report["warnings"] as? [String] ?? []).allSatisfy { !$0.contains("job 611") }, "\(gone.report["warnings"] ?? "")")
        // A run that waits for its plan, given the head or a branch now at it, is running: no second run is started
        for name in ["per-pull-github-waiting", "per-pull-github-waiting-branch", "per-pull-github-running-branch"] {
            let result = try Self.run(case: name)
            #expect(result.pulls["#501"]?["status"] as? String == "running", "\(name): \(result.pulls)")
            let commands = result.report["commands"] as? [String] ?? []
            #expect(!commands.contains { $0.contains("ref=\(Self.pullHead)") }, "\(name): \(commands)")
        }
    }

    /// A run that goes on counts only for the base its title names; a run started from another branch than main ran
    /// that branch's checks.yml and never counts; a listing cut short and a merge base that GitHub does not give make
    /// only that row incomplete; the commits of a rebase merge are the pull request's one row.
    @Test func whatARowOfAPullRequestReadsAndWhatItDoesNot() throws {
        let otherBase = try Self.run(case: "per-pull-github-waiting-other-base")
        #expect(otherBase.pulls["#501"]?["status"] as? String == "missing", "\(otherBase.pulls)")
        // Without a base in its title, after a merge that put the head into main, it compares the head with itself
        let afterMerge = try Self.run(case: "per-pull-github-waiting-after-true-merge")
        #expect(afterMerge.pulls["#501"]?["status"] as? String == "missing", "\(afterMerge.pulls)")
        let otherBranch = try Self.run(case: "per-pull-github-other-branch")
        #expect(otherBranch.pulls["#501"]?["status"] as? String == "missing", "\(otherBranch.pulls)")
        let cut = try Self.run(case: "per-pull-listing-cut")
        #expect(cut.pulls["#501"]?["status"] as? String == "incomplete", "\(cut.pulls)")
        #expect((cut.report["warnings"] as? [String] ?? []).allSatisfy { !$0.contains("only 0 could be read") },
                "\(cut.report["warnings"] ?? "")")
        let noBase = try Self.run(case: "per-pull-no-merge-base")
        #expect(noBase.pulls["#501"]?["status"] as? String == "incomplete", "\(noBase.pulls)")
        #expect(noBase.pulls["5ca1ab1e0000"]?["status"] as? String == "missing", "\(noBase.pulls)")
        // A head whose run-checks.py passed self-mutation whatever survived (before #226): its pass is no evidence,
        // and the command runs at the candidate
        let old = try Self.run(case: "per-pull-github-old-runner")
        #expect(old.pulls["#501"]?["status"] as? String == "incomplete", "\(old.pulls)")
        #expect((old.report["commands"] as? [String] ?? []).contains {
            $0.hasPrefix("gh workflow run checks.yml -f ref=\(Self.fixture.candidate) -f base=\(Self.pullSince)") },
                "\(old.report["commands"] ?? "")")
        // Merged as its own commits (a fast-forward): since the parent of its earliest commit on main
        let forward = try Self.run(case: "per-pull-fast-forward")
        #expect(forward.pulls["#501"]?["since"] as? String == "ba5e" + String(repeating: "0", count: 36), "\(forward.pulls)")
        // A run whose plan ended before its checks' jobs were made, and one given base=origin/main before the merge,
        // are running
        for name in ["per-pull-github-waiting-after-plan", "per-pull-github-waiting-origin-main"] {
            #expect(try Self.run(case: name).pulls["#501"]?["status"] as? String == "running", "\(name)")
        }
        // GitHub does not tell whether the head fails on survivors, gives no jobs of a run, or does not tell which pull
        // request merged a commit: that row is incomplete, and the report is still made
        let unknown = try Self.run(case: "per-pull-github-runner-unknown")
        #expect(unknown.pulls["#501"]?["status"] as? String == "incomplete", "\(unknown.pulls)")
        #expect((unknown.pulls["#501"]?["reason"] as? String)?.contains("did not tell") == true, "\(unknown.pulls)")
        for name in ["per-pull-github-jobs-gone", "per-pull-pulls-gone"] {
            let result = try Self.run(case: name)
            #expect(result.status == 1, "\(name): \(result.output)")
            #expect(result.pulls.values.contains { $0["status"] as? String == "incomplete" }, "\(name): \(result.pulls)")
        }
        // A merge commit on main that is no pull request's merge commit brings commits the first-parent line hides
        let byHand = try Self.run(case: "per-pull-merge-by-hand")
        #expect(byHand.pulls[String(repeating: "a1", count: 6)]?["status"] as? String == "incomplete", "\(byHand.pulls)")
        // One that brought no code of Sources/ (its diff from its first parent holds all it brings) needs nothing
        let noCode = try Self.run(case: "per-pull-merge-by-hand-no-code")
        #expect(noCode.pulls[String(repeating: "a1", count: 6)] == nil, "\(noCode.pulls)")
        // Of the attempts of one run, one cut short replaces nothing: the earlier failure stays
        let cutAttempt = try Self.run(case: "per-pull-github-rerun-cut")
        #expect(cutAttempt.pulls["#501"]?["status"] as? String == "failed", "\(cutAttempt.pulls)")
        // A run that goes on again (a rerun) is running, whatever its earlier attempt left
        let going = try Self.run(case: "per-pull-github-rerun-going")
        #expect(going.pulls["#501"]?["status"] as? String == "running", "\(going.pulls)")
        let rebased = try Self.run(case: "per-pull-rebase-merged")
        #expect(Set(rebased.pulls.keys) == ["#501", "5ca1ab1e0000"], "\(rebased.pulls.keys)")
        #expect(rebased.pulls["#501"]?["commit"] as? String == String(repeating: "a1", count: 20))
    }

    /// When git cannot list the commits since the base, the report stops instead of finding none to check.
    @Test func anUnreadableHistoryIsNotAnEmptyOne() throws {
        let result = try Self.withTemporaryDirectory { directory in
            try #require(runProcess("/usr/bin/python3", [Self.script, "--base", "v0.22.0", "--candidate", Self.fixture.candidate,
                                                         "--replay", try Self.replayFile("per-pull-unreadable-log", in: directory),
                                                         "--now", Self.now],
                                    environment: ["RELEASE_READINESS_GH": "/nonexistent/gh"]))
        }
        #expect(result.status == 3, "\(result.output)")
        #expect(result.output.contains("git log --first-parent"), "\(result.output)")
    }

    @Test func theNewestComparisonOfEachPairDecides() throws {
        try Self.withTemporaryDirectory { directory in
            let replay = try Self.replayFile("full", in: directory)
            let muter = ["muter", "muter-shared", "compare-reports"]
            let fixture = ["fixture-one-process", "fixture", "compare-reports"]
            // After both pairs passed on GitHub, Muter's pair failed on a Mac, and then the fixture's pair passed
            let lines = [
                Self.record("compare-reports", result: "failed", checks: muter),
                Self.record("compare-reports", checks: fixture).replacingOccurrences(
                    of: "2026-12-30T11:30:00Z", with: "2026-12-30T13:00:00Z"),
            ].map { $0.replacingOccurrences(of: "2026-12-30T11:30:00Z", with: "2026-12-30T12:30:00Z") }
            let path = directory.appendingPathComponent("results.jsonl")
            try (lines.joined(separator: "\n") + "\n").write(to: path, atomically: true, encoding: .utf8)
            let result = try Self.run(replay, ["--local", path.path])
            #expect(result.notPassed == ["compare-reports": "failed"], "\(result.notPassed)")
            // A failure on a Mac is for a person to explain, not a run to start again
            let timing = try #require(result.report["timing"] as? [String: Any])
            #expect(timing["to_start"] as? [String] == [])
            #expect((result.report["commands"] as? [String] ?? []).contains { $0.hasPrefix("# failed on a Mac: compare-reports") })
        }
    }

    @Test func aResumedRunRecordsTheBaseItWasStartedWith() throws {
        try Self.withTemporaryDirectory { directory in
            try JSONSerialization.data(withJSONObject: ["checkBase": "v0.22.0", "head": "x"])
                .write(to: directory.appendingPathComponent("selection.json"))
            let code = """
            import importlib.util, json, sys
            spec = importlib.util.spec_from_file_location("run_checks", sys.argv[1])
            m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
            print(json.dumps([m.run_record(None, ["self-mutation"], True)["base"],
                              m.run_record(None, ["self-mutation"])["base"]]))
            """
            let runChecks = repositoryRoot.appendingPathComponent("scripts/run-checks.py").path
            let result = try #require(runProcess("/usr/bin/python3", ["-c", code, runChecks],
                                                 environment: ["SELF_MUTATION_OUT": directory.path]))
            #expect(result.status == 0, "\(result.output)")
            #expect(result.output.contains("[\"v0.22.0\", \"origin/main\"]"), "\(result.output)")
        }
    }

    @Test func anUntrackedFileAnywhereMakesTheStartDirtyButNotTheReadingsAroundACheck() throws {
        try Self.withTemporaryDirectory { directory in
            let code = """
            import importlib.util, json, os, subprocess, sys
            spec = importlib.util.spec_from_file_location("run_checks", sys.argv[1])
            m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
            m.REPO = sys.argv[2]
            git = lambda *a: subprocess.run(["git", "-C", m.REPO, *a], check=True, capture_output=True)
            git("init", "-q"); open(m.REPO + "/a", "w").write("a")
            git("add", "a"); git("-c", "user.name=t", "-c", "user.email=t", "commit", "-qm", "a")
            clean = m.tree_state()[1]
            os.makedirs(m.REPO + "/Fixtures"); open(m.REPO + "/Fixtures/Extra.swift", "w").write("")
            print(json.dumps([clean, m.tree_state()[1], m.tree_state(untracked=False)[1]]))
            """
            let runChecks = repositoryRoot.appendingPathComponent("scripts/run-checks.py").path
            let result = try #require(runProcess("/usr/bin/python3", ["-c", code, runChecks, directory.path]))
            #expect(result.output.contains("[false, true, false]"), "\(result.output)")
        }
    }

    @Test func aRecordSaysDirtyWhenTheTreeChangedDuringTheCheck() throws {
        try Self.withTemporaryDirectory { directory in
            // The tree as read when the invocation began, when the check began and when it ended
            let code = """
            import importlib.util, json, sys
            spec = importlib.util.spec_from_file_location("run_checks", sys.argv[1])
            m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
            m.OUT, m.RELEASE_RESULTS, m.SELF_MUTATION_OUT = sys.argv[2], sys.argv[2] + "/results.jsonl", sys.argv[2]
            m.tree_state = lambda untracked=True: ("a" * 40, False)
            record = {"head": "a" * 40, "dirty": False}
            m.write_record(record, "fixture", 0, 0, 1, "ok", ("a" * 40, False))
            m.write_record(record, "muter", 0, 0, 1, "ok", ("b" * 40, False))
            m.tree_state = lambda untracked=True: ("a" * 40, True)
            m.write_record(record, "self-mutation", 0, 0, 1, "ok", ("a" * 40, False))
            m.tree_state = lambda untracked=True: ("a" * 40, False)
            json.dump({"builtFromHead": True}, open(sys.argv[2] + "/selection.json", "w"))
            json.dump({"results": [], "commit": {"sha": "a" * 40, "dirty": False, "configChanged": True}},
                      open(sys.argv[2] + "/report.json", "w"))
            m.write_record(record, "self-mutation", 0, 0, 1, "ok", ("a" * 40, False))
            lines = [json.loads(l) for l in open(m.RELEASE_RESULTS)]
            print(json.dumps([l["dirty"] for l in lines] + [lines[-1].get("builtFromHead")]))
            """
            let runChecks = repositoryRoot.appendingPathComponent("scripts/run-checks.py").path
            let result = try #require(runProcess("/usr/bin/python3", ["-c", code, runChecks, directory.path]))
            // The last: a self-mutation report made with a changed config file
            #expect(result.output.contains("[false, true, true, true, true]"), "\(result.output)")
        }
    }

    /// A line of self-mutation records the commit that --since was given, and the survivors of a run that failed on
    /// them alone, for the self-mutation of each merged pull request.
    @Test func aRecordOfSelfMutationKeepsItsSinceAndSurvivors() throws {
        try Self.withTemporaryDirectory { directory in
            let code = """
            import importlib.util, json, sys
            spec = importlib.util.spec_from_file_location("run_checks", sys.argv[1])
            m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
            m.OUT, m.RELEASE_RESULTS, m.SELF_MUTATION_OUT = sys.argv[2], sys.argv[2] + "/results.jsonl", sys.argv[2]
            m.tree_state = lambda untracked=True: ("a" * 40, False)
            record = {"head": "a" * 40, "dirty": False}
            json.dump({"builtFromHead": True}, open(sys.argv[2] + "/selection.json", "w"))
            json.dump({"results": [{"status": "Survived", "mutant": {"key": "Sources/A.swift::f()::op::1",
                                    "file": "Sources/A.swift", "start": {"line": 3, "column": 1}, "end": {"line": 4, "column": 2}}},
                                   {"status": "Killed", "mutant": {"key": "Sources/A.swift::f()::op::2"},
                                    "killedBy": ["ATests/keepsTheLine()"]},
                                   {"status": "Crash", "mutant": {"key": "Sources/A.swift::f()::op::3"}}],
                       "commit": {"sha": "a" * 40}}, open(sys.argv[2] + "/report.json", "w"))
            m.LAST_SINCE = "c" * 40
            m.write_record(record, "self-mutation", 1, 0, 1, "self-mutation: 2 mutants " + m.SURVIVED_NOTE, ("a" * 40, False))
            m.write_record(record, "self-mutation", 1, 0, 1, "self-mutation: 2 mutants (exit 3)", ("a" * 40, False))
            json.dump({"builtFromHead": True, "note": "a note"}, open(sys.argv[2] + "/selection.json", "w"))
            m.write_record(record, "self-mutation", 0, 0, 1, "self-mutation: on the fallback file", ("a" * 40, False))
            # Without a report, the killing tests are not known (not "none")
            import os; os.remove(sys.argv[2] + "/report.json")
            json.dump({"builtFromHead": True}, open(sys.argv[2] + "/selection.json", "w"))
            m.write_record(record, "self-mutation", 0, 0, 1, "self-mutation: passed", ("a" * 40, False))
            lines = [json.loads(l) for l in open(m.RELEASE_RESULTS)]
            print(json.dumps([[l.get("since"), l.get("survived")] for l in lines[:2]]), [l.get("fallback") for l in lines])
            print("killed", json.dumps([l.get("killed") for l in lines]))
            print("lines", json.dumps([l.get("survivedLines") for l in lines]))
            """
            let runChecks = repositoryRoot.appendingPathComponent("scripts/run-checks.py").path
            let result = try #require(runProcess("/usr/bin/python3", ["-c", code, runChecks, directory.path]))
            let since = String(repeating: "c", count: 40)
            #expect(result.output.contains("[[\"\(since)\", [\"Sources/A.swift::f()::op::1\"]], [\"\(since)\", null]]"),
                    "\(result.output)")
            // The run on the fallback file says so
            #expect(result.output.contains("[None, None, True, None]"), "\(result.output)")
            // The tests that killed each mutant, for a run again at the candidate when they change later (#435); none
            // for the fallback file
            // (a crash of the tests counts: a test reached the mutant, though the report names none)
            let killed = "{\"Sources/A.swift::f()::op::2\": [\"ATests/keepsTheLine()\"], \"Sources/A.swift::f()::op::3\": []}"
            #expect(result.output.contains("killed [\(killed), \(killed), null, null]"), "\(result.output)")
            // Where each survivor is, for a run at the candidate since a merged pull request's merge base (#435)
            #expect(result.output.contains("lines [{\"Sources/A.swift::f()::op::1\": [\"Sources/A.swift\", 3, 4]}, null, null, null]"),
                    "\(result.output)")
        }
    }

    /// A directory of scripts/self-mutation.sh: its selection.json and report.json.
    static func selfMutationDirectory(in parent: URL, _ name: String, head: String? = nil, checkBase: String? = "v0.22.0",
                                      arguments: [String] = ["--since", "v0.22.0"], note: String? = nil,
                                      exitStatus: Int? = 0, builtFromHead: Bool = true, mergedParts: Int? = nil,
                                      report extra: [String: Any] = [:]) throws -> String {
        let directory = parent.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let head = head ?? fixture.candidate
        let since = arguments.contains("--since")
        var selection: [String: Any] = ["arguments": arguments, "head": head, "finishedAt": "2026-12-30T11:00:00Z",
                                        "builtFromHead": builtFromHead]
        if let exitStatus { selection["exitStatus"] = exitStatus }
        if since {
            selection["since"] = "v0.22.0"
            selection["sinceCommit"] = "ba5e" + String(repeating: "0", count: 36)
        }
        if let checkBase { selection["checkBase"] = checkBase }
        if let note { selection["note"] = note }
        if let mergedParts { selection["mergedParts"] = mergedParts }
        let results: [[String: Any]] = [["status": "Killed", "mutant": ["key": "Sources/A.swift::f()::op::1"]],
                                        ["status": "NotReached", "mutant": ["key": "Sources/A.swift::f()::op::2"]]]
        let report: [String: Any] = ["results": results, "commit": ["sha": head], "interrupted": false,
                                     "pendingKeys": [String]()].merging(extra) { $1 }
        try JSONSerialization.data(withJSONObject: selection).write(to: directory.appendingPathComponent("selection.json"))
        try JSONSerialization.data(withJSONObject: report).write(to: directory.appendingPathComponent("report.json"))
        return directory.path
    }

    @Test func aSelfMutationDirectoryIsJudgedAsTheCheckJudgesIt() throws {
        try Self.withTemporaryDirectory { directory in
            let replay = try Self.replayFile("no-self-mutation", in: directory)
            func judged(_ path: String) throws -> Result { try Self.run(replay, ["--self-mutation-dir", path]) }
            let whole = try judged(Self.selfMutationDirectory(in: directory, "whole"))
            #expect(whole.status == 0, "\(whole.output)")
            #expect(whole.reason("self-mutation").contains("2 mutants: 1 Killed, 1 NotReached"))
            // A run cut short that ended with 0 is not a finished check
            let cut = try judged(Self.selfMutationDirectory(in: directory, "cut", report: [
                "interrupted": true, "pendingKeys": ["Sources/A.swift::f()::op::3"]]))
            #expect(cut.status("self-mutation") == "incomplete")
            #expect(cut.reason("self-mutation").contains("INCOMPLETE"))
            // A shard, or a part of a run split by file, does not stand for the whole run
            let shard = try judged(Self.selfMutationDirectory(in: directory, "shard", report: ["shard": ["index": 1, "count": 2]]))
            #expect(shard.status("self-mutation") == "incomplete")
            let part = try judged(Self.selfMutationDirectory(in: directory, "part", checkBase: nil,
                                                             arguments: ["--since", "v0.22.0", "Sources/A.swift"]))
            #expect(part.status("self-mutation") == "incomplete")
            #expect(part.reason("self-mutation").contains("#264"))
            // A merged result of scripts/self-mutation-queue.py without its plan and parts does not count
            let merged = try judged(Self.selfMutationDirectory(in: directory, "merged", checkBase: nil, mergedParts: 6))
            #expect(merged.status("self-mutation") == "incomplete", "\(merged.reason("self-mutation"))")
            #expect(merged.reason("self-mutation").contains("6 parts") && merged.reason("self-mutation").contains("no manifest.json"))
            // A whole run by hand since the base, and the check's run on the fallback file, count as the check does
            let byHand = try judged(Self.selfMutationDirectory(in: directory, "by-hand", checkBase: nil))
            #expect(byHand.status("self-mutation") == "passed", "\(byHand.reason("self-mutation"))")
            let note = "self-mutation: no mutant in what changed since v0.22.0; ran on"
                + " Sources/MutatorCore/DiffFilter.swift instead, which only shows that the tool runs on its source"
            let fallbackDirectory = try Self.selfMutationDirectory(
                in: directory, "fallback", arguments: ["Sources/MutatorCore/DiffFilter.swift"], note: note, report: [
                    "results": [["status": "Survived", "mutant": ["key": "Sources/A.swift::f()::op::1"]]]])
            let fallback = try judged(fallbackDirectory)
            #expect(fallback.status("self-mutation") == "passed", "\(fallback.reason("self-mutation"))")
            // When Swift files of Sources/ changed since the base, the directory does not show that they had no mutant
            let changed = try Self.run(try Self.replayFile("sources-changed", in: directory),
                                       ["--self-mutation-dir", fallbackDirectory])
            #expect(changed.status("self-mutation") == "incomplete", "\(changed.reason("self-mutation"))")
            // The check's run without a mutant: its result when Swift files of Sources/ changed, as run-checks.py takes it
            let noMutant = try Self.selfMutationDirectory(in: directory, "no-mutant", report: ["results": [] as [Any]])
            let withSources = try Self.run(try Self.replayFile("sources-changed", in: directory),
                                           ["--self-mutation-dir", noMutant])
            #expect(withSources.status("self-mutation") == "passed", "\(withSources.reason("self-mutation"))")
            #expect(try judged(noMutant).status("self-mutation") != "passed")
            // A report of another commit is not the check's run of the candidate
            let otherReport = try Self.selfMutationDirectory(in: directory, "no-mutant-other", report: [
                "results": [] as [Any], "commit": ["sha": String(repeating: "0", count: 40)]])
            #expect(try Self.run(try Self.replayFile("sources-changed", in: directory),
                                 ["--self-mutation-dir", otherReport]).status("self-mutation") != "passed")
            // A note on another selection (a run by hand with the note left set) is not the check's fallback run
            let otherFile = try judged(Self.selfMutationDirectory(
                in: directory, "other-file", arguments: ["Sources/A.swift"], note: note, report: [
                    "results": [["status": "Survived", "mutant": ["key": "Sources/A.swift::f()::op::1"]]]]))
            #expect(otherFile.status("self-mutation") != "passed", "\(otherFile.reason("self-mutation"))")
            let survived = try judged(Self.selfMutationDirectory(in: directory, "survived", report: [
                "results": [["status": "Survived", "mutant": ["key": "Sources/A.swift::f()::op::1"]]]]))
            #expect(survived.status("self-mutation") == "failed")
            // Uncommitted changes, a run without its exit status, a narrowed selection and a run without a mutant
            let dirty = try judged(Self.selfMutationDirectory(in: directory, "dirty", report: [
                "commit": ["sha": Self.fixture.candidate, "dirty": true]]))
            #expect(dirty.status("self-mutation") == "stale")
            let config = try judged(Self.selfMutationDirectory(in: directory, "config", report: [
                "commit": ["sha": Self.fixture.candidate, "dirty": false, "configChanged": true]]))
            #expect(config.status("self-mutation") == "stale")
            let otherTool = try judged(Self.selfMutationDirectory(in: directory, "other-tool", builtFromHead: false))
            #expect(otherTool.status("self-mutation") == "incomplete")
            let unfinished = try judged(Self.selfMutationDirectory(in: directory, "unfinished", exitStatus: nil))
            #expect(unfinished.status("self-mutation") == "incomplete")
            let narrowed = try judged(Self.selfMutationDirectory(in: directory, "narrowed", checkBase: nil, arguments: [
                "--since", "v0.22.0", "--exclude", "Sources/MutatorRunner/**"]))
            #expect(narrowed.status("self-mutation") == "incomplete")
            let nothing = try judged(Self.selfMutationDirectory(in: directory, "nothing", checkBase: nil,
                                                                report: ["results": [[String: Any]]()]))
            #expect(nothing.status("self-mutation") == "incomplete", "\(nothing.reason("self-mutation"))")
            // A run that failed before its report (a build or the baseline) does not show the tree's state
            let noReport = try Self.selfMutationDirectory(in: directory, "no-report", exitStatus: 1)
            try FileManager.default.removeItem(atPath: noReport + "/report.json")
            let early = try judged(noReport)
            #expect(early.status("self-mutation") == "incomplete", "\(early.reason("self-mutation"))")
            let stale = try judged(Self.selfMutationDirectory(in: directory, "stale", head: Self.fixture.other))
            #expect(stale.status("self-mutation") == "stale")
            // A run that holds the lock of its directory is running, and counts towards the time left
            let going = try Self.selfMutationDirectory(in: directory, "going", exitStatus: nil)
            let lock = FileHandle(forWritingAtPath: {
                FileManager.default.createFile(atPath: going + "/.lock", contents: nil)
                return going + "/.lock"
            }())!
            defer { try? lock.close() }
            #expect(flock(lock.fileDescriptor, LOCK_EX) == 0)
            let running = try judged(going)
            #expect(running.status("self-mutation") == "running", "\(running.reason("self-mutation"))")
            let left = (running.report["timing"] as? [String: Any])?["elapsed_minutes_left"] as? Int
            #expect(left == 120)
            let empty = directory.appendingPathComponent("empty")
            try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
            #expect(try judged(empty.path).status("self-mutation") == "incomplete")
        }
    }

    // --- merged results of scripts/self-mutation-queue.py ------------------------------------------------------

    /// SHA-256 of nothing: the digest of a checkout without uncommitted changes in a plan of the queue
    static let cleanTree = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
    static let baseCommit = "ba5e" + String(repeating: "0", count: 36)

    /// The directory of a split into two parts as scripts/self-mutation-queue.py leaves it after `merge`: plan.json,
    /// part-1 and part-2 (selection.json, report.json), merged (selection.json, report.json) and the manifest, which
    /// scripts/self-mutation-evidence.py writes as the queue does. `change` alters the files before the manifest is
    /// written (it binds them then: only the other checks can find the change); returns <queue>/merged.
    static func mergedQueue(in parent: URL, _ name: String, status: String = "Killed", keysPerPart: Int = 2,
                            change: (URL) throws -> Void = { _ in }) throws -> String {
        let queue = parent.appendingPathComponent(name)
        let fm = FileManager.default
        func write(_ object: Any, _ path: String) throws {
            let url = queue.appendingPathComponent(path)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONSerialization.data(withJSONObject: object).write(to: url)
        }
        let arguments = ["--since", "v0.22.0"]
        let tool = queue.appendingPathComponent("xcmutate").path
        try write(["parts": 2, "arguments": arguments, "head": fixture.candidate, "tool": tool, "since": "v0.22.0",
                   "sinceCommit": baseCommit, "toolDigest": String(repeating: "7", count: 64),
                   "builtFrom": fixture.candidate, "treeDigest": cleanTree, "createdAt": "2026-12-30T01:00:00Z"],
                  "plan.json")
        var all: [[String: Any]] = []
        for index in 1...2 {
            let results: [[String: Any]] = (0..<keysPerPart).map {
                ["status": status, "mutant": ["key": "Sources/A.swift::f()::op::\(index)-\($0)"], "durationSeconds": 3]
            }
            all += results
            try write(["arguments": arguments + ["--shard", "\(index)/2"], "head": fixture.candidate, "since": "v0.22.0",
                       "sinceCommit": baseCommit, "builtFromHead": true, "exitStatus": 0, "note": NSNull(),
                       "checkBase": NSNull(), "startedAt": "2026-12-30T01:00:00Z", "resumedAt": [String](),
                       "finishedAt": "2026-12-30T05:00:00Z"], "part-\(index)/selection.json")
            try write(["results": results, "commit": ["sha": fixture.candidate, "dirty": false],
                       "interrupted": false, "pendingKeys": [String](),
                       "shard": ["index": index, "count": 2, "candidates": 2 * keysPerPart, "candidatesDigest": "d"]],
                      "part-\(index)/report.json")
        }
        try write(["arguments": arguments, "head": fixture.candidate, "since": "v0.22.0", "sinceCommit": baseCommit,
                   "note": NSNull(), "checkBase": NSNull(), "builtFromHead": true, "startedAt": "2026-12-30T01:00:00Z",
                   "resumedAt": [String](), "finishedAt": "2026-12-30T05:00:00Z", "exitStatus": 0, "mergedParts": 2],
                  "merged/selection.json")
        try write(["results": all, "commit": ["sha": fixture.candidate, "dirty": false], "interrupted": false,
                   "pendingKeys": [String](), "mergedShards": 2], "merged/report.json")
        try change(queue)
        let code = """
            import importlib.machinery, importlib.util, json, sys
            loader = importlib.machinery.SourceFileLoader("evidence", sys.argv[1])
            spec = importlib.util.spec_from_file_location("evidence", sys.argv[1], loader=loader)
            m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
            json.dump(m.manifest_of(sys.argv[2], "2026-12-30T05:01:00Z"), open(sys.argv[2] + "/merged/manifest.json", "w"))
            """
        let evidence = repositoryRoot.appendingPathComponent("scripts/self-mutation-evidence.py").path
        let result = try #require(runProcess("/usr/bin/python3", ["-c", code, evidence, queue.path]))
        try #require(result.status == 0, "\(result.output)")
        return queue.appendingPathComponent("merged").path
    }

    /// Edits the JSON file at `path` of a queue's directory.
    static func edit(_ queue: URL, _ path: String, _ body: (inout [String: Any]) throws -> Void) throws {
        let url = queue.appendingPathComponent(path)
        var object = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        try body(&object)
        try JSONSerialization.data(withJSONObject: object).write(to: url)
    }

    /// A merged result of the queue is validated read-only. A valid one is judged as a whole run is: a Survived fails,
    /// and a pass is reported once, as incomplete, while the release does not count merged results (#362). None of the
    /// invalid sets passes.
    @Test func aMergedResultOfTheQueueIsValidatedBeforeItIsJudged() throws {
        try Self.withTemporaryDirectory { directory in
            let replay = try Self.replayFile("no-self-mutation", in: directory)
            func judged(_ path: String) throws -> Result { try Self.run(replay, ["--self-mutation-dir", path]) }
            func expectIncomplete(_ name: String, _ expected: String, change: (URL) throws -> Void) throws {
                let result = try judged(Self.mergedQueue(in: directory, name, change: change))
                #expect(result.status("self-mutation") == "incomplete", "\(name): \(result.reason("self-mutation"))")
                #expect(result.reason("self-mutation").contains(expected), "\(name): \(result.reason("self-mutation"))")
            }

            // A complete split whose first part was cut short and continued: valid, and not counted yet
            let valid = try judged(Self.mergedQueue(in: directory, "valid") { queue in
                try Self.edit(queue, "part-1/selection.json") { $0["resumedAt"] = ["2026-12-30T03:00:00Z"] }
            })
            #expect(valid.status == 1)
            #expect(valid.status("self-mutation") == "incomplete", "\(valid.reason("self-mutation"))")
            #expect(valid.reason("self-mutation").contains("4 mutants: 4 Killed")
                    && valid.reason("self-mutation").contains("a valid merged result of 2 parts")
                    && valid.reason("self-mutation").contains("#362"), "\(valid.reason("self-mutation"))")
            let rows = ((valid.report["sections"] as? [String: Any])?["checks"] as? [[String: Any]]) ?? []
            #expect(rows.filter { $0["check"] as? String == "self-mutation" }.count == 1)
            // A Survived in a complete merged result fails as in a whole run
            let survived = try judged(Self.mergedQueue(in: directory, "survived", status: "Survived"))
            #expect(survived.status("self-mutation") == "failed", "\(survived.reason("self-mutation"))")
            #expect(survived.reason("self-mutation").contains("Survived"))

            // Records of a merge older than the manifest
            let old = try Self.mergedQueue(in: directory, "old")
            try FileManager.default.removeItem(atPath: old + "/manifest.json")
            let oldResult = try judged(old)
            #expect(oldResult.status("self-mutation") == "incomplete" && oldResult.reason("self-mutation")
                .contains("no manifest.json"), "\(oldResult.reason("self-mutation"))")
            // A part missing or named twice in the manifest, and files changed after the merge
            for (name, indices) in [("missing", [1]), ("repeated", [1, 1])] {
                let merged = try Self.mergedQueue(in: directory, name)
                try Self.edit(URL(fileURLWithPath: merged).deletingLastPathComponent(), "merged/manifest.json") { manifest in
                    let parts = try #require(manifest["parts"] as? [[String: Any]])
                    manifest["parts"] = indices.map { parts[$0 - 1] }
                }
                let result = try judged(merged)
                #expect(result.status("self-mutation") == "incomplete" && result.reason("self-mutation")
                    .contains("not each of 1 … 2 once"), "\(name): \(result.reason("self-mutation"))")
            }
            let changed = try Self.mergedQueue(in: directory, "changed")
            try Self.edit(URL(fileURLWithPath: changed).deletingLastPathComponent(), "part-2/report.json") {
                $0["results"] = [["status": "Killed", "mutant": ["key": "Sources/A.swift::f()::op::2-0"]]]
            }
            #expect(try judged(changed).reason("self-mutation").contains("part 2: report.json changed after the merge"))

            // Another head, base or tool in the plan than the merged records say, a dirty config in a part
            try expectIncomplete("other-head", "another commit or another --since than the plan") { queue in
                try Self.edit(queue, "plan.json") { $0["head"] = Self.fixture.other }
            }
            try expectIncomplete("other-base", "another commit or another --since than the plan") { queue in
                try Self.edit(queue, "plan.json") { $0["sinceCommit"] = Self.fixture.other }
            }
            try expectIncomplete("other-tool", "not built from the candidate") { queue in
                try Self.edit(queue, "plan.json") { $0["builtFrom"] = NSNull() }
            }
            try expectIncomplete("dirty-plan", "not built from the candidate") { queue in
                try Self.edit(queue, "plan.json") { $0["treeDigest"] = String(repeating: "1", count: 64) }
            }
            try expectIncomplete("part-tool", "part 1: the record does not show the tool") { queue in
                try Self.edit(queue, "part-1/selection.json") { $0["builtFromHead"] = false }
            }
            try expectIncomplete("dirty-config", "part 2: run on a tree with uncommitted changes") { queue in
                try Self.edit(queue, "part-2/report.json") { $0["commit"] = ["sha": Self.fixture.candidate, "configChanged": true] }
            }
            // A part that was a sample, or cut short with keys not run
            try expectIncomplete("sampling", "part 1: not a whole run of its share (sampled)") { queue in
                try Self.edit(queue, "part-1/report.json") { $0["sampling"] = ["limit": 2, "candidates": 4] }
            }
            try expectIncomplete("pending", "part 2: not a whole run of its share (interrupted, pending)") { queue in
                try Self.edit(queue, "part-2/report.json") { report in
                    var results = try #require(report["results"] as? [[String: Any]])
                    let last = results.removeLast()
                    report["results"] = results
                    report["pendingKeys"] = [(last["mutant"] as? [String: Any])?["key"] as? String ?? ""]
                    report["interrupted"] = true
                }
            }
            // A selection narrowed by files, in the plan and in every record
            try expectIncomplete("files", "not only --since <base>") { queue in
                let narrowed = ["--since", "v0.22.0", "Sources/A.swift"]
                try Self.edit(queue, "plan.json") { $0["arguments"] = narrowed }
                try Self.edit(queue, "merged/selection.json") { $0["arguments"] = narrowed }
                for index in 1...2 {
                    try Self.edit(queue, "part-\(index)/selection.json") { $0["arguments"] = narrowed + ["--shard", "\(index)/2"] }
                }
            }
            // A merged verdict that is no part's
            try expectIncomplete("verdict", "not the union of the parts' results") { queue in
                try Self.edit(queue, "merged/report.json") { report in
                    var results = try #require(report["results"] as? [[String: Any]])
                    results[1]["status"] = "NotReached"
                    report["results"] = results
                }
            }
            // A selection without a mutant goes on to the fallback file, as for a whole run
            let empty = try judged(Self.mergedQueue(in: directory, "empty", keysPerPart: 0))
            #expect(empty.status("self-mutation") == "incomplete" && empty.reason("self-mutation").contains("fallback"),
                    "\(empty.reason("self-mutation"))")
            // Merged records of another base or candidate are stale, as for a whole run
            let otherBase = try judged(Self.mergedQueue(in: directory, "stale-base") { queue in
                try Self.edit(queue, "merged/selection.json") { $0["sinceCommit"] = Self.fixture.other }
            })
            #expect(otherBase.status("self-mutation") == "stale", "\(otherBase.reason("self-mutation"))")
        }
    }

    // --- the recorded release -------------------------------------------------------------------------------

    @Test func replaysTheRecordedRelease() throws {
        let result = try Self.run(Self.release, base: "v0.21.0", candidate: "3a1c4a0f86833d20742a3603d739833a83f5cc08")
        #expect(result.status == 1)
        #expect(result.notPassed == ["regressions": "stale", "self-mutation": "missing", "muter": "incomplete",
                                     "muter-shared": "incomplete", "compare-reports": "incomplete"], "\(result.notPassed)")
        #expect(result.status("unit-tests (macOS)") == "passed")
        #expect(result.reason("fixture-one-process").contains("526/526"))
        let timing = try #require(result.report["timing"] as? [String: Any])
        #expect(timing["machine_minutes_of_evidence"] as? Int == 192)
        #expect(timing["to_start"] as? [String] == ["self-mutation", "muter", "muter-shared", "compare-reports"])
    }

    @Test func refusesAShortOrSymbolicCandidate() throws {
        let result = try #require(runProcess("/usr/bin/python3", [Self.script, "--base", "v0.22.0", "--candidate", "main",
                                                                  "--replay", Self.release]))
        #expect(result.status == 2)
        #expect(result.output.contains("full commit SHA"))
    }

    @Test func writesNothingAndStartsNothing() throws {
        // A replay reads nothing but the file: a missing answer stops it instead of asking GitHub or git
        try Self.withTemporaryDirectory { directory in
            var answers = Self.fixture.base
            var responses = answers["responses"] as! [String: Any]
            responses = responses.filter { !$0.key.contains("/runs/100/jobs") }
            answers["responses"] = responses
            let path = directory.appendingPathComponent("partial.json")
            try JSONSerialization.data(withJSONObject: answers).write(to: path)
            let result = try #require(runProcess("/usr/bin/python3", [Self.script, "--base", "v0.22.0", "--candidate",
                                                                      Self.fixture.candidate, "--replay", path.path],
                                                 environment: ["RELEASE_READINESS_GH": "/nonexistent/gh"]))
            #expect(result.status == 3)
            #expect(result.output.contains("no answer for"))
        }
        // Every command it can run reads: `gh api` without a method (GET; also for an artifact's zip), `gh repo view`,
        // git show, ls-tree, rev-parse, diff (also with the fixed options of CHANGE_DIFF), log, blame and merge-base, and
        // checks-for-change.py --release-names
        let source = try String(contentsOfFile: Self.script, encoding: .utf8)
        let allowed = ["[self.gh, \"repo\", \"view\"", "[self.gh, \"api\", *flags, \"-H\", \"Accept: application/vnd.github+json\", path]",
                       "[self.gh, \"api\", path]", "[\"git\", \"-C\", REPO, *args]", "[\"git\", \"-C\", REPO, \"merge-base\", \"--is-ancestor\"",
                       "[\"git\", \"-C\", REPO, *CHANGE_DIFF, base.strip(), head, \"--\", *paths]",
                       "[sys.executable, \"-I\", path, \"--release-names\"]"]
        let calls = source.components(separatedBy: "\n").filter { $0.contains("subprocess.run(") }
        #expect(calls.count == allowed.count)
        for call in calls {
            #expect(allowed.contains { call.contains("subprocess.run(\($0)") }, "\(call)")
        }
        // Its flags are none or --allow-escape-sequences, which only lets gh 2.102 and later print a log (#678)
        #expect(source.contains("ALLOW_ESCAPES = \"--allow-escape-sequences\"\n"))
        let flagged = source.components(separatedBy: "\n").filter { $0.contains("call(") && !$0.contains("def call(") }
        #expect(!flagged.isEmpty && flagged.allSatisfy { $0.contains("call()") || $0.contains("call(ALLOW_ESCAPES)") },
                "\(flagged)")
        // The fixed options of the diff that change_id hashes: a diff that writes nothing
        let changeDiff = try #require(source.components(separatedBy: "\nCHANGE_DIFF = [").dropFirst().first?
            .prefix { $0 != "]" })
        let options = changeDiff.components(separatedBy: CharacterSet(charactersIn: ", \n")).filter { !$0.isEmpty }
        #expect(options == ["-c", "diff.noprefix=false", "-c", "diff.mnemonicPrefix=false", "-c", "diff.suppressBlankEmpty=false",
                            "-c", "diff.relative=false", "-c", "core.quotePath=true", "diff", "--no-color", "--no-ext-diff",
                            "--no-textconv", "--binary", "--full-index", "--no-renames", "-U3", "--diff-algorithm=myers",
                            "--indent-heuristic", "--src-prefix=a/", "--dst-prefix=b/", "-O/dev/null"].map { "\"\($0)\"" },
                "\(options)")
        let gitCalls = source.components(separatedBy: "git(\"").dropFirst().map { $0.prefix { $0 != "\"" } }
        #expect(!gitCalls.isEmpty)
        #expect(Set(gitCalls).isSubset(of: ["show", "ls-tree", "rev-parse", "diff", "log", "blame", "merge-base"]), "\(Set(gitCalls))")
    }
}
