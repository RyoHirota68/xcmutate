import Foundation
import Testing

/// scripts/verify-pr.py --audit-body compares the claims of a pull request's "How it was checked" with the plan's
/// evidence for its head, offline, with the fake `gh` of VerifyPRTests.
@Suite struct VerifyPRBodyAuditTests {
    typealias V = VerifyPRTests

    /// A description in the shape of .github/pull_request_template.md, with `rows` as its section "How it was checked".
    static func body(_ rows: String) -> String {
        "Closes #1\n\n## What this changes\n\nSomething.\n\n## Why\n\nBecause.\n\n## How it was checked\n\n<!-- A typo or a "
            + "documentation-only change: write \"docs only\" and skip the list. -->\n\n" + rows
            + "\n\n## Does it change anything for existing users?\n\nNo.\n"
    }

    static func audit(_ result: V.Result) -> [String: Any] { result.plan["bodyAudit"] as? [String: Any] ?? [:] }

    static func findings(_ result: V.Result) -> [[String: Any]] { audit(result)["findings"] as? [[String: Any]] ?? [] }

    /// The finding of a row (for one item of the plan, when given).
    static func finding(_ result: V.Result, row: Int, item: String? = nil) -> [String: Any]? {
        findings(result).first { $0["row"] as? Int == row && (item == nil || $0["item"] as? String == item) }
    }

    static func kind(_ result: V.Result, row: Int, item: String? = nil) -> String? {
        finding(result, row: row, item: item)?["finding"] as? String
    }

    /// A placeholder is flagged even in a checked row; a claim with evidence for the head matches it.
    @Test func aPlaceholderAndAMatchingResult() throws {
        let rows = """
            - [x] `swift build` and `swift test` pass: 906 tests in 89 suites
            - [x] The checks for this kind of change: `fixture`, 48 of 48 expectations
            - [x] Self-mutation: SELF_MUTATION_RESULT
            - [x] The checks for this kind of change:
            """
        let result = try V.plan(V.responses(diff: "pr-292.diff", checkRuns: V.linuxPassed
                                            + [V.checkRun(3, "unit-tests", "completed", "success")],
                                            pr: ["body": Self.body(rows)], sourcesOnly: true),
                                local: [["check": "fixture", "commit": V.head, "result": "passed", "line": "48 of 48"]],
                                options: ["--audit-body"])
        #expect(result.status == 0, "\(result.output)")
        #expect(Self.audit(result)["rows"] as? Int == 4)
        #expect(Self.kind(result, row: 1) == "supported", "\(result.output)")
        #expect(Self.finding(result, row: 1)?["item"] as? String == "macos-unit-tests")
        #expect(Self.finding(result, row: 1)?["evidence_from"] as? String == "GitHub")
        #expect(Self.kind(result, row: 2) == "supported", "\(result.output)")
        #expect(Self.finding(result, row: 2)?["item"] as? String == "run:fixture")
        #expect(Self.finding(result, row: 2)?["evidence_from"] as? String == "local")
        #expect(Self.kind(result, row: 3) == "placeholder", "\(result.output)")
        #expect((Self.finding(result, row: 3)?["evidence"] as? String)?.contains("SELF_MUTATION_RESULT") == true)
        #expect(Self.kind(result, row: 4) == "placeholder", "\(result.output)")
        #expect(Self.audit(result)["status"] as? String == "findings")
        // The plan itself is that of the evidence: the regressions are still missing
        #expect(result.status(of: "merge:regressions") == "missing")
    }

    /// A claim of `swift test` backed by a local result of swift-test for the head is supported when no runner took
    /// unit-tests; after a rebase the same claim, with the result of the commit before it, is stale.
    @Test func aLocalSwiftTestResultBacksTheClaim() throws {
        let rows = "- [x] `swift test` passed on a Mac: 1034 tests\n"
        let annotations = [["message": "The job was not acquired by Runner of type hosted even after multiple attempts"]]
        let responses = try V.responses(
            diff: "pr-294.diff", checkRuns: V.linuxPassed + [V.checkRun(3, "unit-tests", "completed", "cancelled", annotations: 1)],
            pr: ["body": Self.body(rows)], extra: ["repos/owner/repo/check-runs/3/annotations": annotations])
        let entry: [String: Any] = ["check": "swift-test", "result": "passed", "clean": true, "platform": "macOS",
                                    "full": true, "tests": 1034, "line": "1034 tests"]
        let supported = try V.plan(responses, local: [entry.merging(["commit": V.head]) { $1 }], options: ["--audit-body"])
        #expect(Self.kind(supported, row: 1) == "supported", "\(supported.output)")
        #expect(Self.finding(supported, row: 1)?["item"] as? String == "macos-unit-tests")
        // The local pass, and the link of the job that no runner took
        #expect(Self.finding(supported, row: 1)?["evidence_from"] as? String == "local and GitHub",
                "\(supported.output)")
        let stale = try V.plan(responses, local: [entry.merging(["commit": V.older]) { $1 }], options: ["--audit-body"])
        #expect(Self.kind(stale, row: 1) != "supported", "\(stale.output)")
        #expect(stale.status(of: "macos-unit-tests") == "not-run", "\(stale.output)")
    }

    /// A result for the head before a force push is stale, and a check that failed is not a pass because a row says so.
    @Test func aPriorHeadAndAFailedCheckMarkedPassed() throws {
        let rows = """
            - [x] `swift build` and `swift test` pass
            - [x] `fixture` passed on \(V.older)
            - [x] `scripts/verify-regressions.sh` passed on \(V.head.prefix(12)) and on \(V.other.prefix(7))abc
            """
        let result = try V.plan(V.responses(diff: "pr-292.diff", checkRuns: V.linuxPassed
                                            + [V.checkRun(3, "unit-tests", "completed", "failure")],
                                            regressions: [V.workflowRun(81, "Regressions of fix")],
                                            pr: ["body": Self.body(rows)], sourcesOnly: true),
                                local: [["check": "fixture", "commit": V.older, "result": "passed"]],
                                options: ["--audit-body"])
        #expect(Self.kind(result, row: 1) == "conflicting-result", "\(result.output)")
        #expect(Self.kind(result, row: 2) == "stale-evidence", "\(result.output)")
        #expect((Self.finding(result, row: 2)?["evidence"] as? String)?.contains("names another commit") == true)
        // Evidence for the head passed, but the row names two commits: which one was tested is not known
        #expect(Self.kind(result, row: 3) == "ambiguous-commit", "\(result.output)")
        #expect(result.status(of: "macos-unit-tests") == "failed")
        #expect(result.status(of: "run:fixture") == "stale")
    }

    /// "All checks passed" with a required check missing lists what did not pass; a negated claim is no claim.
    @Test func allPassedWithAMissingRequiredCheck() throws {
        let rows = """
            - [x] `swift build` and `swift test` pass
            - [x] All required checks are green.

            All checks passed. Not all checks of the release ran.
            """
        let result = try V.plan(V.responses(diff: "pr-294.diff", checkRuns: [
                                    V.checkRun(1, "linux (swift 6.3)", "completed", "success"),
                                    V.checkRun(3, "unit-tests", "completed", "success")],
                                            pr: ["body": Self.body(rows)]),
                                options: ["--audit-body"])
        let broad = Self.findings(result).filter { $0["finding"] as? String == "broad-claim" }
        #expect(broad.count == 2, "\(result.output)")
        for finding in broad {
            #expect((finding["evidence"] as? String)?.contains("required:linux (swift 6.4) missing") == true,
                    "\(finding)")
            #expect((finding["evidence"] as? String)?.contains("macos-unit-tests") == false, "\(finding)")
        }
        #expect(broad.contains { $0["row"] as? Int == 2 })
        #expect(broad.contains { $0["row"] is NSNull && $0["line"] as? Int != nil })
        #expect(Self.kind(result, row: 1) == "supported")
    }

    /// A head that changed during the read discards the audit; a description or base that changed asks for a new plan.
    @Test func aChangeDuringTheRead() throws {
        let responses = try V.responses(diff: "pr-294.diff", checkRuns: V.linuxPassed,
                                        pr: ["body": Self.body("- [x] `swift test` passes")])
        let head = try V.plan(responses, heads: [V.head, V.other], options: ["--audit-body"])
        #expect(head.status == 1, "\(head.output)")
        #expect(Self.audit(head)["status"] as? String == "discarded", "\(head.output)")
        #expect(Self.findings(head).isEmpty)

        let edited = try V.plan(responses, bodies: [Self.body("- [x] `swift test` passes"), Self.body("- [ ] edited")],
                                options: ["--audit-body"])
        #expect(edited.status == 0, "\(edited.output)")
        #expect(Self.audit(edited)["status"] as? String == "read-changed", "\(edited.output)")
        #expect(Self.findings(edited).isEmpty)
        let markdown = try V.plan(responses, bodies: [Self.body("a"), Self.body("b")], json: false,
                                  options: ["--audit-body"])
        #expect(markdown.output.contains("Not audited: the description or the base changed"), "\(markdown.output)")
    }

    /// A stacked change's --since base is not the commit tested; a voluntary check needs a matching result; unchecked,
    /// deferred, fenced, quoted, commented and unrecognized text claims nothing; a missing result is not a failure.
    @Test func whatIsNotAClaimAndWhatIsUnverified() throws {
        let rows = """
            - [x] Self-mutation on this commit (`scripts/self-mutation.sh --since \(V.other)`): 40 mutants, 40 Killed
            - [x] `scripts/verify-time-limit.sh` passed
            - [ ] `scripts/verify-regressions.sh`: runs before the merge, results follow in a comment
            - [x] Not run, and why: `scripts/verify-fixture.sh <UDID> --select-tests reach --shared-process` needs a simulator
            - [x] Read the new paragraph of the README twice
            - [x] `fixture` passed
              ```
              - [x] `regressions` passed: REGRESSIONS_RESULT
              ```

            ```
            - [x] `scripts/verify-regressions.sh` passed, SELF_MUTATION_RESULT
            ```
            > - [x] `regressions` passed
            <!-- - [x] `regressions` TODO -->
            """
        let result = try V.plan(V.responses(diff: "pr-292.diff", checkRuns: V.linuxPassed,
                                            pr: ["body": Self.body(rows)], sourcesOnly: true),
                                local: [["check": "time-limit", "commit": V.head, "result": "passed"]],
                                options: ["--audit-body"])
        #expect(Self.audit(result)["rows"] as? Int == 6, "\(result.output)")
        // Self-mutation is needed and has no result for the head: the --since commit is a base, not a tested commit
        #expect(Self.kind(result, row: 1) == "no-evidence", "\(result.output)")
        #expect(Self.finding(result, row: 1)?["check"] as? String == "self-mutation")
        #expect(Self.kind(result, row: 2) == "supported", "\(result.output)")
        #expect(Self.finding(result, row: 2)?["item"] is NSNull)
        #expect(Self.kind(result, row: 6) == "no-evidence", "\(result.output)")
        #expect((Self.finding(result, row: 6)?["evidence"] as? String)?.contains("that is not a failure") == true)
        #expect(Self.findings(result).count == 3, "\(result.output)")
        #expect(!Self.findings(result).contains { $0["finding"] as? String == "conflicting-result" })
        #expect(!Self.findings(result).contains { ($0["check"] as? String) == "regressions" })
        #expect(!Self.findings(result).contains { $0["finding"] as? String == "placeholder" })

        let docs = try V.plan(V.responses(diff: "docs-only.diff", checkRuns: V.linuxPassed,
                                          pr: ["body": Self.body("docs only")]), options: ["--audit-body"])
        #expect(Self.audit(docs)["docs_only"] as? Bool == true, "\(docs.output)")
        #expect(Self.findings(docs).isEmpty)
        #expect(Self.audit(docs)["status"] as? String == "clean")
        let none = try V.plan(V.responses(diff: "docs-only.diff", checkRuns: V.linuxPassed, pr: ["body": NSNull()]),
                              options: ["--audit-body"])
        #expect(Self.audit(none)["status"] as? String == "no-section", "\(none.output)")
    }

    /// Checks listed as nested items of a ticked row are claims; words after a script or a required job still negate
    /// it; a quoted command of the planner claims only the checks it runs; a base that only moved its repository's
    /// counters between the reads is no change.
    @Test func nestedChecksNegationAfterAScriptAndQuotedCommands() throws {
        let rows = """
            - [x] The checks for this kind of change:
              - `fixture`: 48 of 48
              - `scripts/verify-regressions.sh` passed
            - [x] `scripts/verify-time-limit.sh` will run after the merge
            - [x] linux (swift 6.4) failed, fixed later
            - [x] Ran `scripts/heavy-slot.py acquire "#5 fixture" && { scripts/run-checks.py fixture; r=$?; scripts/heavy-slot.py release; (exit $r); }`
              - The replay of an earlier diff has `regressions` and `scripts/verify-time-limit.sh`
            """
        let responses = try V.responses(diff: "pr-292.diff", checkRuns: V.linuxPassed,
                                        regressions: [V.workflowRun(81, "Regressions of fix", conclusion: "failure")],
                                        pr: ["body": Self.body(rows)], sourcesOnly: true)
        // Between the first and the last read someone pushed elsewhere: only the base repository's counter moved
        let base = { (pushed: String) -> [String: Any] in
            ["base": ["ref": "main", "sha": V.baseSHA, "repo": ["pushed_at": pushed]]]
        }
        let result = try V.plan(responses, updates: [base("1"), base("2")],
                                local: [["check": "fixture", "commit": V.older, "result": "passed"]],
                                options: ["--audit-body"])
        #expect(Self.audit(result)["status"] as? String == "findings", "\(result.output)")
        #expect(Self.kind(result, row: 1, item: "run:fixture") == "stale-evidence", "\(result.output)")
        #expect(Self.kind(result, row: 1, item: "merge:regressions") == "conflicting-result", "\(result.output)")
        #expect(Self.finding(result, row: 2) == nil, "\(result.output)")
        #expect(Self.finding(result, row: 3) == nil, "\(result.output)")
        #expect(Self.kind(result, row: 4, item: "run:fixture") == "stale-evidence", "\(result.output)")
        #expect(!Self.findings(result).contains { $0["check"] as? String == "release" }, "\(result.output)")
        // A nested item's prose claims nothing: only a check it starts with
        #expect(Self.findings(result).filter { $0["row"] as? Int == 4 }.count == 1, "\(result.output)")
    }

    /// Syntax of commands is no placeholder, and a placeholder does not hide the row's claim; a negation counts only
    /// in the mention's own clause, not in "no failures"; nested task rows belong to their parent; an indented fence is
    /// a fence; a command with options of no known variant names no check, and a manual check's sentence is no command.
    @Test func secondReviewCases() throws {
        let rows = """
            - [x] `scripts/verify-fixture.sh ${UDID} --select-tests reach --shared-process` passed, `GITHUB_OUTPUT` set, <https://github.com/o/r/commit/abc> SELF_MUTATION_RESULT
            - [x] `swift test` passed with no failures, 0 failed
            - [x] `scripts/verify-regressions.sh` passed but `scripts/verify-time-limit.sh` was not run
            - [x] The checks for this kind of change:
              - [x] `scripts/compare-reports.py one.json shared.json`: no differences
            - [x] Not run, and why:
              - [x] `scripts/verify-init.sh`: needs a simulator
            - [x] `scripts/verify-fixture.sh $UDID --shared-process` passed, `scripts/measure-load.sh` before and after
              - `scripts/verify-impact.sh`:
                ```
                TODO 0123abc4 regressions swift test
                ```
            """
        let result = try V.plan(V.responses(diff: "pr-291.diff", checkRuns: V.linuxPassed
                                            + [V.checkRun(3, "unit-tests", "completed", "failure")],
                                            regressions: [V.workflowRun(81, "Regressions of fix")],
                                            pr: ["body": Self.body(rows)], sourcesOnly: true),
                                local: [["check": "fixture", "commit": V.head, "result": "failed"]],
                                options: ["--audit-body"])
        let placeholder = Self.findings(result).filter { $0["finding"] as? String == "placeholder" }
        #expect(placeholder.count == 1, "\(result.output)")
        #expect(placeholder.first?["evidence"] as? String == "unresolved: SELF_MUTATION_RESULT", "\(result.output)")
        #expect(Self.kind(result, row: 1, item: "run:fixture") == "conflicting-result", "\(result.output)")
        #expect(Self.kind(result, row: 2) == "conflicting-result", "\(result.output)")
        #expect(Self.kind(result, row: 3, item: "merge:regressions") == "supported", "\(result.output)")
        #expect(!Self.findings(result).contains { $0["check"] as? String == "time-limit" }, "\(result.output)")
        #expect(Self.finding(result, row: 4) == nil, "\(result.output)")
        #expect(Self.kind(result, row: 5, item: "run:compare-reports") == "no-evidence", "\(result.output)")
        #expect(Self.finding(result, row: 6) == nil && Self.finding(result, row: 7) == nil, "\(result.output)")
        // Row 8: --shared-process alone is no known variant of verify-fixture.sh; measure-load is a check of a person
        #expect(Self.findings(result).filter { $0["row"] as? Int == 8 }.map { $0["check"] as? String }
                == ["measure-load", "impact"], "\(result.output)")
        #expect(!Self.findings(result).contains { ($0["claim"] as? String)?.contains("TODO") == true }, "\(result.output)")
    }

    /// A placeholder in angle brackets; a subheading inside the section; descriptive "no" after a pass; a result
    /// "from" another commit; a `<!--` in inline code above the section; quoted option values.
    @Test func thirdReviewCases() throws {
        let text = """
            Closes #1

            ## What this changes

            The audit leaves out HTML comments (`<!--`).

            ## How it was checked

            <!-- template note -->

            ### On a Mac

            - [x] The checks for this kind of change: <result line>
            - [x] `swift test` passed and no test was skipped
            - [x] `scripts/verify-regressions.sh` passed (result from 1a2b3c4, before the force push)
            - [x] `MUTER_RUN_ARGS="--shared-process" scripts/verify-muter-fixtures.sh <UDID>` passed, no new survivors
            - [x] `scripts/verify-fixture.sh <UDID> --select-tests "reach" --shared-process` passed: no unexpected verdicts
            - [x] `scripts/verify-pr.py 5 --head "$HEAD_SHA" --plan` read; regressions.yml will run before the merge
            - [x] The checks for this kind of change: `scripts/verify-regressions.sh`
              - `scripts/verify-regressions.sh`: passed at 1111111abc

            ## Does it change anything for existing users?

            - [x] `scripts/verify-init.sh` passed
            """
        let result = try V.plan(V.responses(diff: "pr-292.diff", checkRuns: V.linuxPassed
                                            + [V.checkRun(3, "unit-tests", "completed", "failure")],
                                            regressions: [V.workflowRun(81, "Regressions of fix")],
                                            pr: ["body": text], sourcesOnly: true),
                                options: ["--audit-body"])
        #expect(Self.audit(result)["rows"] as? Int == 7, "\(result.output)")
        #expect(Self.kind(result, row: 1) == "placeholder", "\(result.output)")
        #expect(Self.kind(result, row: 2) == "conflicting-result", "\(result.output)")
        #expect(Self.kind(result, row: 3) == "other-commit", "\(result.output)")
        #expect(Self.finding(result, row: 4)?["check"] as? String == "muter-shared", "\(result.output)")
        #expect(Self.kind(result, row: 5, item: "run:fixture") == "no-evidence", "\(result.output)")
        #expect(!Self.findings(result).contains { $0["check"] as? String == "init" }, "\(result.output)")
        // A shell variable is no placeholder, and "regressions.yml will run" claims nothing
        #expect(Self.finding(result, row: 6) == nil, "\(result.output)")
        // A commit named in a nested item counts for the row's claim of the same check
        #expect(Self.kind(result, row: 7) == "other-commit", "\(result.output)")
    }

    /// "docs only" on a change that needs checks is flagged; a pass said right after a check decides over later words.
    @Test func docsOnlyOnACodeChangeAndAPassBeforeLaterWords() throws {
        let docs = try V.plan(V.responses(diff: "pr-292.diff", checkRuns: V.linuxPassed,
                                          pr: ["body": Self.body("docs only")], sourcesOnly: true),
                              options: ["--audit-body"])
        let claim = Self.findings(docs).first { $0["finding"] as? String == "docs-only-claim" }
        #expect((claim?["evidence"] as? String)?.contains("fixture, self-mutation, regressions, swift-test") == true, "\(docs.output)")
        #expect(Self.audit(docs)["status"] as? String == "findings")

        let rows = "- [x] `swift test` passes with the new test that fails without the fix"
        let failed = try V.plan(V.responses(diff: "pr-294.diff", checkRuns: V.linuxPassed
                                            + [V.checkRun(3, "unit-tests", "completed", "failure")],
                                            pr: ["body": Self.body(rows)]), options: ["--audit-body"])
        #expect(Self.kind(failed, row: 1) == "conflicting-result", "\(failed.output)")
    }

    /// A qualified "all required checks" is compared with the required checks; commits belong to their own check of a
    /// row; "regressions" as a word, a plan of run-checks.py and words before a check claim nothing wrong; `swift test`
    /// with options is the unit tests.
    @Test func seventhReviewCases() throws {
        let rows = """
            - [x] All required checks are green.
            - [x] `swift test` passed at \(V.head.prefix(12)); `scripts/verify-regressions.sh` passed at 1111111abc before a clean rebase
            - [x] `scripts/run-checks.py --plan auto fixture init` estimated 1 job of 90 minutes; the change fixes regressions in a reporter
            - [x] The previously failing `swift test --parallel` now passes
            """
        let result = try V.plan(V.responses(diff: "pr-292.diff", checkRuns: V.linuxPassed
                                            + [V.checkRun(3, "unit-tests", "completed", "success")],
                                            pr: ["body": Self.body(rows)]),
                                options: ["--audit-body"])
        #expect(result.status(of: "merge:regressions") == "missing")
        #expect(Self.kind(result, row: 1) == "supported", "\(result.output)")
        #expect(Self.finding(result, row: 1)?["evidence"] as? String
                == "every required check of the plan passed at 0123456789ab: required:linux (swift 6.3), required:linux (swift 6.4)",
                "\(result.output)")
        #expect(Self.kind(result, row: 2, item: "macos-unit-tests") == "supported", "\(result.output)")
        #expect((Self.finding(result, row: 2, item: "merge:regressions")?["evidence"] as? String)?
                    .contains("names another commit") == true, "\(result.output)")
        #expect(Self.finding(result, row: 3) == nil, "\(result.output)")
        #expect(Self.kind(result, row: 4) == "supported", "\(result.output)")

        let failed = try V.plan(V.responses(diff: "pr-294.diff", checkRuns: V.linuxPassed
                                            + [V.checkRun(3, "unit-tests", "completed", "failure")],
                                            pr: ["body": Self.body("- [x] The previously failing `swift test --parallel` now passes")]),
                                options: ["--audit-body"])
        #expect(Self.kind(failed, row: 1) == "conflicting-result", "\(failed.output)")
    }

    /// "CI is green" is about CI; items that are no check never answer a claim of passes; a parenthesis after a check
    /// and words in code; a broad claim in a nested item; a lazy continuation of a row.
    @Test func eighthReviewCases() throws {
        let rows = """
            - [x] CI is green
            - [x] All checks passed
            - [x] The checks for this kind of change: `fixture` (not run, no simulator)
            - [x] `swift test`: `Executed 906 tests, with 3 tests skipped and 0 failures`
            - [x] The checks for this kind of change:
              - all required checks are green
            - [x] `scripts/verify-regressions.sh` passed on
            1a2b3c4d, before the force push
            """
        // A draft is an item of the pull request (blocked), not a check: it answers no "All checks passed"
        let result = try V.plan(V.responses(diff: "pr-294.diff", checkRuns: [
                                    V.checkRun(1, "linux (swift 6.3)", "completed", "success"),
                                    V.checkRun(2, "linux (swift 6.4)", "completed", "failure"),
                                    V.checkRun(3, "unit-tests", "completed", "failure")],
                                            pr: ["body": Self.body(rows), "draft": true]),
                                options: ["--audit-body"])
        #expect(result.status(of: "pr-draft") == "blocked", "\(result.output)")
        let broad1 = try #require(Self.finding(result, row: 1))
        #expect(broad1["finding"] as? String == "broad-claim", "\(result.output)")
        #expect((broad1["evidence"] as? String)?.contains("pr-draft") == false, "\(broad1)")
        #expect((Self.finding(result, row: 2)?["evidence"] as? String)?.contains("pr-draft") == false, "\(result.output)")
        #expect((Self.finding(result, row: 2)?["evidence"] as? String)?.contains("linux (swift 6.4) failed") == true)
        #expect(Self.finding(result, row: 3) == nil, "\(result.output)")
        #expect(Self.kind(result, row: 4) == "conflicting-result", "\(result.output)")
        #expect(Self.kind(result, row: 5) == "broad-claim", "\(result.output)")
        #expect((Self.finding(result, row: 6)?["evidence"] as? String)?.contains("names another commit") == true,
                "\(result.output)")

        // Only local checks missing: "CI is green" holds
        let green = try V.plan(V.responses(diff: "pr-292.diff", checkRuns: V.linuxPassed
                                           + [V.checkRun(3, "unit-tests", "completed", "success")],
                                           pr: ["body": Self.body("- [x] CI is green")], sourcesOnly: true),
                               options: ["--audit-body"])
        #expect(green.status(of: "run:fixture") == "missing")
        #expect(Self.kind(green, row: 1) == "supported", "\(green.output)")
    }

    /// Counts and verdicts of a result are no negation; a clause goes on after a parenthesis; a ticked task under an
    /// unticked label still claims.
    @Test func ninthReviewCases() throws {
        let rows = """
            - [x] `fixture` (0 survived, 3 not reached)
            - [x] `scripts/verify-fixture.sh <UDID> --select-tests reach --shared-process`: none failed, 3 skipped
            - [x] `scripts/verify-regressions.sh` (48 of 48 before the push) was not run at the head
            - [ ] The checks for this kind of change:
              - [x] `swift test` passed
            """
        let result = try V.plan(V.responses(diff: "pr-292.diff", checkRuns: V.linuxPassed
                                            + [V.checkRun(3, "unit-tests", "completed", "failure")],
                                            pr: ["body": Self.body(rows)], sourcesOnly: true),
                                options: ["--audit-body"])
        #expect(Self.kind(result, row: 1) == "no-evidence", "\(result.output)")
        #expect(Self.kind(result, row: 2) == "no-evidence", "\(result.output)")
        #expect(Self.finding(result, row: 3) == nil, "\(result.output)")
        #expect(Self.finding(result, row: 4) == nil, "\(result.output)")
        #expect(Self.kind(result, row: 5) == "conflicting-result", "\(result.output)")
    }

    /// What is said after a list of checks is said of all; `swift test` in prose with an aside; "the regressions" as a
    /// word; asides and words of a check that could not run.
    @Test func tenthReviewCases() throws {
        let rows = """
            - [x] The checks for this kind of change: `fixture`, `scripts/verify-regressions.sh` (not run, no simulator)
            - [x] swift test (not run on this Mac)
            - [x] A unit test covers the regressions reported in #300
            - [x] `fixture` (no simulator available)
            - [x] `scripts/verify-regressions.sh` timed out after 350 minutes
            - [x] `swift test` passed, `fixture` not run
            """
        let result = try V.plan(V.responses(diff: "pr-292.diff", checkRuns: V.linuxPassed
                                            + [V.checkRun(3, "unit-tests", "completed", "failure")],
                                            pr: ["body": Self.body(rows)], sourcesOnly: true),
                                options: ["--audit-body"])
        for row in 1...5 { #expect(Self.finding(result, row: row) == nil, "row \(row): \(result.output)") }
        #expect(Self.findings(result).filter { $0["row"] as? Int == 6 }.map { $0["item"] as? String }
                == ["macos-unit-tests"], "\(result.output)")
        #expect(Self.kind(result, row: 6) == "conflicting-result", "\(result.output)")
    }

    /// A pass inside the parenthesis after a check is not one at the head; a count of failures is a failure; a
    /// negation before a list of checks covers all of them.
    @Test func eleventhReviewCases() throws {
        let rows = """
            - [x] `fixture` (passed before the rebase) was not run at the head
            - [x] `scripts/verify-regressions.sh`: 2 of 48 failed
            - [x] Skipped `fixture`, `scripts/verify-regressions.sh` and `scripts/verify-init.sh`
            - [x] `swift test`: 1 failure
            - [x] The checks for this kind of change: Skipped `fixture` (needs a simulator)
            """
        let result = try V.plan(V.responses(diff: "pr-292.diff", checkRuns: V.linuxPassed
                                            + [V.checkRun(3, "unit-tests", "completed", "success")],
                                            regressions: [V.workflowRun(81, "Regressions of fix")],
                                            pr: ["body": Self.body(rows)], sourcesOnly: true),
                                options: ["--audit-body"])
        #expect(Self.findings(result).isEmpty, "\(result.output)")
        // Nothing was read as a claim, which is not "clean"
        #expect(Self.audit(result)["status"] as? String == "no-claims", "\(result.output)")
        let markdown = try V.plan(V.responses(diff: "pr-292.diff", checkRuns: V.linuxPassed,
                                              pr: ["body": Self.body("- `fixture`: passed\n- regressions passed")],
                                              sourcesOnly: true),
                                  json: false, options: ["--audit-body"])
        #expect(markdown.output.contains("no claim to compare"), "\(markdown.output)")
        #expect(!markdown.output.contains("nothing to correct"), "\(markdown.output)")

        // A base branch that requires no check: "all required checks" has nothing to be compared with
        let none = try V.plan(V.responses(diff: "pr-292.diff", checkRuns: V.linuxPassed,
                                          pr: ["body": Self.body("- [x] All required checks are green")],
                                          extra: ["repos/owner/repo/branches/main/protection/required_status_checks":
                                                    ["contexts": [] as [String]]],
                                          sourcesOnly: true),
                              options: ["--audit-body"])
        #expect(Self.kind(none, row: 1) == "unverified", "\(none.output)")
    }

    /// A count of failures after a comma; a line after a fence or "docs only" right under the list; a pass that could
    /// not be made; a check with a pass of its own after a negated one; a scope per claim; typographic apostrophes.
    @Test func fourteenthReviewCases() throws {
        let rows = """
            - [x] `swift test`: 906 tests, 3 failed
            - [x] Could not get `fixture` to pass on this Mac
            - [x] Did not run `fixture`, `scripts/verify-regressions.sh` passed
            - [x] All required checks are green and all checks for this change passed
            - [x] `fixture` didn\u{2019}t run (simulator busy)
            - [x] `swift test` passed at 1a2b3c4d5e6f7a8b9c
            - [x] `fixture` (the new test fails without the fix) passed
            - [ ] Not ticked
            ```
            output
            ```
            All checks passed.
            """
        let result = try V.plan(V.responses(diff: "pr-292.diff", checkRuns: V.linuxPassed
                                            + [V.checkRun(3, "unit-tests", "completed", "success")],
                                            regressions: [V.workflowRun(81, "Regressions of fix", conclusion: "failure")],
                                            pr: ["body": Self.body(rows)], sourcesOnly: true),
                                options: ["--audit-body"])
        #expect(Self.finding(result, row: 1) == nil, "\(result.output)")
        #expect(Self.finding(result, row: 2) == nil, "\(result.output)")
        #expect(Self.findings(result).filter { $0["row"] as? Int == 3 }.map { $0["item"] as? String }
                == ["merge:regressions"], "\(result.output)")
        #expect(Self.kind(result, row: 3) == "conflicting-result", "\(result.output)")
        #expect(Self.kind(result, row: 4) == "broad-claim", "\(result.output)")
        #expect((Self.finding(result, row: 4)?["evidence"] as? String)?.contains("run:fixture missing") == true)
        #expect(Self.finding(result, row: 5) == nil, "\(result.output)")
        #expect(Self.kind(result, row: 6) == "other-commit", "\(result.output)")
        #expect(Self.kind(result, row: 7) == "no-evidence", "\(result.output)")
        // The sentence after the fence is prose of the section, not part of the unticked row
        #expect(Self.findings(result).contains { $0["row"] is NSNull && $0["finding"] as? String == "broad-claim" },
                "\(result.output)")

        let docs = try V.plan(V.responses(diff: "pr-292.diff", checkRuns: V.linuxPassed,
                                          pr: ["body": Self.body("- [ ] Files that decide whether a change passes:\ndocs only")],
                                          sourcesOnly: true),
                              options: ["--audit-body"])
        #expect(Self.audit(docs)["docs_only"] as? Bool == true, "\(docs.output)")
        #expect(Self.findings(docs).contains { $0["finding"] as? String == "docs-only-claim" }, "\(docs.output)")
    }

    /// A mutant's stable key or a UUID is no commit; missing evidence comes from nowhere.
    @Test func sixteenthReviewCases() throws {
        let rows = """
            - [x] `swift test` passes; survivors fixed: Sources/MutatorCore/Foo.swift::bar::negate::1a2b3c4d5e6f7a8b
            - [x] `scripts/verify-regressions.sh` passed, run 1a2b3c4d-0e1f-4a2b-8c3d-4e5f6a7b8c9d
            """
        let result = try V.plan(V.responses(diff: "pr-292.diff", checkRuns: V.linuxPassed
                                            + [V.checkRun(3, "unit-tests", "completed", "success")],
                                            pr: ["body": Self.body(rows)], sourcesOnly: true),
                                options: ["--audit-body"])
        #expect(Self.kind(result, row: 1) == "supported", "\(result.output)")
        #expect(Self.kind(result, row: 2) == "no-evidence", "\(result.output)")
        #expect((Self.finding(result, row: 2)?["evidence"] as? String)?.contains("names") == false, "\(result.output)")
        #expect(Self.finding(result, row: 2)?["evidence_from"] as? String == "none", "\(result.output)")

        let missing = try V.plan(V.responses(diff: "pr-294.diff", checkRuns: V.linuxPassed,
                                             pr: ["body": Self.body("- [x] `swift test` passes")]),
                                 options: ["--audit-body"])
        #expect(Self.finding(missing, row: 1)?["evidence_from"] as? String == "none", "\(missing.output)")
    }

    /// Where the evidence of a voluntary check and of a broad claim came from; a bare name in code as a word; a
    /// variable of a command; a broad claim that leaves checks out.
    @Test func seventeenthReviewCases() throws {
        let rows = """
            - [x] `scripts/verify-time-limit.sh` passed
            - [x] `swift test` passes; documented the new `init` option
            - [x] `XCMUTATE_IGNORE_BASELINE_TEST_LINES=1 MUTER_COMMIT=9e46bd62aa scripts/verify-fixture-guards.sh <UDID>` passed
            - [x] All required checks are green

            `fixture`: no simulator. All other checks passed.
            """
        let result = try V.plan(V.responses(diff: "pr-292.diff", checkRuns: V.linuxPassed
                                            + [V.checkRun(3, "unit-tests", "completed", "success")],
                                            pr: ["body": Self.body(rows)], sourcesOnly: true),
                                local: [["check": "time-limit", "commit": V.head, "result": "passed"]],
                                options: ["--audit-body"])
        #expect(Self.kind(result, row: 1) == "supported", "\(result.output)")
        #expect(Self.finding(result, row: 1)?["evidence_from"] as? String == "local", "\(result.output)")
        #expect(Self.findings(result).filter { $0["row"] as? Int == 2 }.map { $0["check"] as? String } == ["swift-test"],
                "\(result.output)")
        #expect(Self.kind(result, row: 3) == "unverified", "\(result.output)")
        #expect(Self.finding(result, row: 4)?["evidence_from"] as? String == "GitHub", "\(result.output)")
        #expect(!Self.findings(result).contains { $0["row"] is NSNull }, "\(result.output)")
    }

    /// What needs a person is not observed by "All checks passed"; "docs only" ticked or with words after it; a base
    /// a few words before a commit; `-f ref=<sha>`; ordered task lists; `links` as a word; run-checks.py with options.
    @Test func eighteenthReviewCases() throws {
        let rows = """
            1. [x] All checks passed
            2. [x] `swift test` passed after I rebased onto origin/main at 1a2b3c4
            3. [x] `gh workflow run checks.yml --ref main -f ref=1111111abc -f checks="fixture"` passed
            4. [x] Moved the `links` test into its own file
            5. [x] `scripts/run-checks.py --results .build/checks/results.json fixture` passed
            6. [x] `fixture`: FIXTURE_RESULT
            """
        // Only Sources/: every item of the plan is a check, and each passes
        let responses = try V.responses(diff: "pr-292.diff", checkRuns: V.linuxPassed
                                        + [V.checkRun(3, "unit-tests", "completed", "success")],
                                        regressions: [V.workflowRun(81, "Regressions of fix")],
                                        checks: [V.workflowRun(71, "Checks of \(String(V.head.prefix(12))): fixture self-mutation",
                                                               sha: V.baseSHA)],
                                        pr: ["body": Self.body(rows)], sourcesOnly: true)
        let result = try V.plan(responses, options: ["--audit-body"])
        #expect(Self.audit(result)["rows"] as? Int == 6, "\(result.output)")
        #expect(result.plan["status"] as? String == "complete", "\(result.output)")
        #expect(Self.kind(result, row: 1) == "supported", "\(result.output)")
        // A draft is no check: every check passed, but the plan is not complete, so the claim is not supported
        var draft = try #require(responses[V.pulls] as? [String: Any])
        draft["draft"] = true
        let drafted = try V.plan(responses.merging([V.pulls: draft]) { $1 }, options: ["--audit-body"])
        #expect(Self.kind(drafted, row: 1) == "unverified", "\(drafted.output)")
        #expect((Self.finding(drafted, row: 1)?["evidence"] as? String)?.contains("pr-draft blocked") == true)
        #expect(Self.kind(result, row: 2) == "supported", "\(result.output)")
        #expect(Self.kind(result, row: 3) == "other-commit", "\(result.output)")
        #expect(Self.finding(result, row: 4) == nil, "\(result.output)")
        #expect(Self.kind(result, row: 5) == "supported", "\(result.output)")
        #expect(Self.kind(result, row: 6) == "placeholder", "\(result.output)")

        for body in ["- [x] Docs only", "Docs only (README typo)"] {
            let docs = try V.plan(V.responses(diff: "pr-292.diff", checkRuns: V.linuxPassed,
                                              pr: ["body": Self.body(body)], sourcesOnly: true),
                                  options: ["--audit-body"])
            #expect(Self.findings(docs).contains { $0["finding"] as? String == "docs-only-claim" }, "\(body): \(docs.output)")
        }
    }

    /// The audit cannot turn missing evidence into a pass, runs nothing of the description, writes nothing, and leaves
    /// the plan and the default output as they are.
    @Test func theAuditChangesNoPlanAndRunsNothing() throws {
        let marker = FileManager.default.temporaryDirectory.appendingPathComponent("verify-pr-\(UUID().uuidString)")
        let rows = """
            - [x] `fixture` passed: `Fixture check passed: 48 of 48` ([run](https://example.com/\(marker.lastPathComponent)))
            - [x] `scripts/verify-regressions.sh` passed $(touch \(marker.path)) `touch \(marker.path)`
            - [x] All checks passed
            """
        let responses = try V.responses(diff: "pr-292.diff", checkRuns: V.linuxPassed,
                                        pr: ["body": Self.body(rows)], sourcesOnly: true)
        let plain = try V.plan(responses)
        let audited = try V.plan(responses, options: ["--audit-body"])
        #expect(plain.status == audited.status)
        #expect(plain.plan["bodyAudit"] == nil)
        var withoutAudit = audited.plan
        withoutAudit.removeValue(forKey: "bodyAudit")
        #expect(try JSONSerialization.data(withJSONObject: withoutAudit, options: .sortedKeys)
                == JSONSerialization.data(withJSONObject: plain.plan, options: .sortedKeys))
        #expect(audited.status(of: "run:fixture") == "missing")
        #expect(audited.status(of: "merge:regressions") == "missing")
        #expect(Self.kind(audited, row: 1) == "no-evidence", "\(audited.output)")
        #expect(Self.kind(audited, row: 2) == "no-evidence", "\(audited.output)")
        #expect(Self.kind(audited, row: 3) == "broad-claim", "\(audited.output)")
        #expect(audited.plan["plan_is_a_pass"] as? Bool == false)
        #expect(plain.calls == audited.calls)
        #expect(!FileManager.default.fileExists(atPath: marker.path))

        let markdown = try V.plan(responses, json: false)
        let markdownAudited = try V.plan(responses, json: false, options: ["--audit-body"])
        #expect(!markdown.output.contains("Claims in the description"))
        #expect(markdownAudited.output.hasPrefix(markdown.output.trimmingCharacters(in: .newlines)), "\(markdownAudited.output)")
        #expect(markdownAudited.output.contains("| 1 | run:fixture | **no-evidence** |"), "\(markdownAudited.output)")
    }
}
