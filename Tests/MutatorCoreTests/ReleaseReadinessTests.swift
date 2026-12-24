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
            // The merged parts of scripts/self-mutation-queue.py are not counted yet, though their judgement passes
            let merged = try judged(Self.selfMutationDirectory(in: directory, "merged", checkBase: nil, mergedParts: 6))
            #expect(merged.status("self-mutation") == "incomplete", "\(merged.reason("self-mutation"))")
            #expect(merged.reason("self-mutation").contains("6 parts") && merged.reason("self-mutation").contains("#305"))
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
        // Every command it can run reads: `gh api` without a method (GET), `gh repo view`, git show, ls-tree,
        // rev-parse, diff --name-only and merge-base, and checks-for-change.py --release-names
        let source = try String(contentsOfFile: Self.script, encoding: .utf8)
        let allowed = ["[self.gh, \"repo\", \"view\"", "[self.gh, \"api\", \"-H\", \"Accept: application/vnd.github+json\", path]",
                       "[\"git\", \"-C\", REPO, *args]", "[\"git\", \"-C\", REPO, \"merge-base\", \"--is-ancestor\"",
                       "[sys.executable, \"-I\", path, \"--release-names\"]"]
        let calls = source.components(separatedBy: "\n").filter { $0.contains("subprocess.run(") }
        #expect(calls.count == allowed.count)
        for call in calls {
            #expect(allowed.contains { call.contains("subprocess.run(\($0)") }, "\(call)")
        }
        let gitCalls = source.components(separatedBy: "git(\"").dropFirst().map { $0.prefix { $0 != "\"" } }
        #expect(!gitCalls.isEmpty)
        #expect(Set(gitCalls).isSubset(of: ["show", "ls-tree", "rev-parse", "diff"]), "\(Set(gitCalls))")
    }
}
