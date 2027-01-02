#!/usr/bin/python3
"""Lists the checks that CONTRIBUTING.md ("What to run for which change") asks for, for the files a branch changed.

    scripts/checks-for-change.py                    # the changes of HEAD since it left origin/main
    scripts/checks-for-change.py --base <ref>       # since it left <ref> (git diff <ref>...HEAD)
    scripts/checks-for-change.py --base A --head B  # what B changed since it left A
    scripts/checks-for-change.py --diff-file <file> # the changes of a diff (- for standard input), e.g. gh pr diff
    scripts/checks-for-change.py --files a b ...    # for these paths (no diff: only the rules by path apply)
    scripts/checks-for-change.py --names            # only the names of the checks to run, on one line
    scripts/checks-for-change.py --json             # the five groups, each check's command and reasons, the notes
    scripts/checks-for-change.py --release-names    # the names of the checks that run before a release, on one line
    scripts/checks-for-change.py --regression-first # the regression fixtures to run first (empty: the default order)
    scripts/checks-for-change.py --check-table      # compare the rules below with the table of CONTRIBUTING.md

The rules below follow the rows of the table. Each rule names its row by the text of its first cell, and
--check-table (run by `swift test`, in ChecksForChangeTests) fails when a row has no rule, a rule has no row, or a
script or option that a row's second cell names is not in the command of one of its rule's checks.

A rule applies when a changed path matches one of its patterns, or, for files under Sources/, when the code of an added
or removed line of the diff contains one of its words (an option such as --time-limit shows up as timeLimit in the
code). The code of a line is the line without its `//` comment and without the text of help and progress lines (see
code_of), so a word there does not count.

The long checks (LONG below: the fixture checks, Muter, the generated programs, the public corpus, self-mutation,
measure-load) are for changes that can change a verdict or what a run does: the files of the rule "What a run does",
the narrower rules that name them, and the narrower rules whose words the changed code has (code with those words gets
the fixture check too). A file under Sources/ that
none of these matches gets `swift test`, and is listed with a note, because the change may still belong to one of the
narrower rows: read the table for those. A file under Sources/ whose diff changes only `//` comments and the text of
help and progress lines cannot change a verdict: it gets neither a long check nor the regressions (they compare the
JSON reports of their fixtures, which hold neither), but keeps the short checks of its rules (by path, and by the words of the code of its changed lines, for checks that look for a
message). The text of warnings and errors is code here: the tool also searches it, compares it and writes it into
reports. Lines inside a multi-line literal or with a raw or regex literal, and every change of the files that write
code into the project or the test host (WRITES_CODE), count as code. Which lines are inside a multi-line literal is read
from the files before and after the change; with --diff-file, from the files of this checkout (for a file that is not
there, every line with a comment or shown text counts as code).

The checks that take hours and measure the tool as a whole rather than one change (RELEASE below: Muter both ways, the
fixture with one process per mutant, the generated programs, the public corpus) are not run for each pull request.
They are listed under their own heading, as checks that the release runs once on its commit, for all the changes since
the last release (docs/development/releasing.md); --names leaves them out, and --release-names prints them, with the
others that the release runs (RELEASE_RUN). Self-mutation runs on each pull request whose diff changes code of a Swift
file under Sources/, on the lines that the pull request changes (`scripts/run-checks.py self-mutation`: --since the
merge base with the base branch), which take minutes to an hour rather than the hours of a whole release; before a
release, scripts/release-readiness.py looks for such a run on the head of each merged pull request.

Output: the checks that CI runs anyway (no need to run them by hand), the checks to run, the workflows to start by
hand before the merge (`regressions`: .github/workflows/regressions.yml, for a change to what decides a verdict), the
checks that the release runs, and the checks that need a person (a second repository, a measurement before and
after). Under the regressions it shows an advisory order of the regression fixtures (REGRESSION_HINTS below), which
--json gives as the regressions entry's "order"; --regression-first prints its first group for
`scripts/verify-regressions.sh --first`. --names prints the second group only, separated by spaces, ready for `gh workflow run checks.yml -f
checks="..."` or `scripts/run-checks.py`. --json prints the same selection as data: {"schema": 1, "files": [...],
"groups": {"ci", "run", "merge", "release", "manual"}, each a list of {"name", "command", "reasons"}, and "warnings",
a list of {"kind": "messages-only" or "general-row-only", "message", "paths"}}; every group is there, empty or not.
scripts/verify-pr.py reads it through plan(). --list prints every name that it can print there or with --release-names;
scripts/run-checks.py --list must print the same (ChecksForChangeTests).
"""

import argparse
import fnmatch
import json
import os
import re
import subprocess
import sys

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

# name: (command, how it runs). "ci": CI runs it on every pull request. "run": runs from this repository alone
# (<UDID> is a simulator of your own). "merge": a workflow started by hand on GitHub, which must pass before the merge.
# "manual": needs something else, which the command says.
CHECKS = {
    "swift-test": ("swift build && swift test", "ci"),
    "regressions": ("gh workflow run regressions.yml --ref <branch> (scripts/verify-regressions.sh for each fixture,"
                    " on GitHub's runners)", "merge"),
    "action-compare": ("scripts/verify-action-compare.sh", "ci"),
    "links": ("swift test --filter DocumentationLinkTests (the links of every Markdown file)", "ci"),
    "publish-release": ("scripts/verify-publish-release.py", "ci"),
    "assemble-release": ("scripts/verify-assemble-release.py", "ci"),
    "benchmark-report": ("scripts/verify-benchmark-report.py", "ci"),
    "fixture": ("scripts/verify-fixture.sh <UDID> --select-tests reach --shared-process", "run"),
    "fixture-one-process": ("scripts/verify-fixture.sh <UDID>", "run"),
    "fixture-units": ("scripts/verify-fixture-units.sh <UDID>", "run"),
    "fixture-units-shared": ("scripts/verify-fixture-units.sh <UDID> --shared-process", "run"),
    "fixture-unit-order": ("scripts/verify-fixture-unit-order.sh <UDID>", "run"),
    "fixture-crash-reports": ("scripts/verify-fixture.sh <UDID> --shared-process --remove-crash-reports", "run"),
    "fixture-restore": ("scripts/verify-fixture.sh <UDID> --confirm-kills restore", "run"),
    "fixture-guards": ("scripts/verify-fixture-guards.sh <UDID>", "run"),
    "generated-programs": ("scripts/verify-generated-programs.sh", "run"),
    "public-corpus": ("scripts/verify-public-corpus.sh", "run"),
    # The script first, without options: verify-pr.py reads a description's `scripts/self-mutation.sh` as this check
    "self-mutation": ("scripts/self-mutation.sh, as scripts/run-checks.py self-mutation runs it (since the merge base"
                      " with origin/main: the lines that the branch changed)", "run"),
    "muter": ("scripts/verify-muter-fixtures.sh <UDID>", "run"),
    "muter-shared": ("MUTER_RUN_ARGS=--shared-process scripts/verify-muter-fixtures.sh <UDID>", "run"),
    "compare-reports": ("scripts/compare-reports.py <report of one process per mutant> <report with --shared-process>"
                        " for the fixture, the units and each Muter project", "run"),
    "reuse": ("scripts/verify-reuse.sh <UDID>", "run"),
    "swiftpm-runner": ("scripts/verify-swiftpm-runner.sh", "run"),
    "agent-report": ("scripts/verify-agent-report.sh", "run"),
    "time-limit": ("scripts/verify-time-limit.sh", "run"),
    "impact": ("scripts/verify-impact.sh", "run"),
    "test-scope": ("scripts/verify-test-scope.sh", "run"),
    "ios-test-scope": ("scripts/verify-ios-test-scope.sh <UDID>", "run"),
    "retry-unresolved": ("scripts/verify-retry-unresolved.sh", "run"),
    "init": ("scripts/verify-init.sh", "run"),
    "init-fixture": ("xcmutate init on a copy of Fixtures/SampleApp with a simulator of your own", "run"),
    "action": ("scripts/verify-action.sh", "run"),
    "release": ("scripts/make-release.sh", "run"),
    "measure-load": ("scripts/measure-load.sh before and after the change, with and without --shared-process,"
                     " and scripts/compare-reports.py on each pair", "manual"),
    "crash-cleanup": ("scripts/verify-crash-cleanup.sh <checkout of xcmutate-action-test>"
                      " (or the workflow verify-crash-cleanup.yml)", "manual"),
    "ci-services": ("scripts/verify-ci-services.sh <UDID> <checkout of xcmutate-action-test>", "manual"),
    "action-on-github": ("a run of the changed action in a test repository (verify-action.sh cannot check action.yml's"
                         " expressions, caches and artifacts)", "manual"),
}

SOURCES = "Sources/*"

# Files that the narrower rows below are about, by area.
OPERATORS_AND_EMBEDDING = [
    "Sources/MutatorCore/*Operators.swift", "Sources/MutatorCore/OperatorDeclarations.swift",
    "Sources/MutatorCore/MutantGenerator.swift", "Sources/MutatorCore/Instrumenter.swift",
    "Sources/MutatorCore/Flattener.swift", "Sources/MutatorCore/StatementCollector.swift",
    "Sources/MutatorCore/SingleMutation.swift", "Sources/MutatorCore/Infection.swift",
    "Sources/MutatorCore/FileProcessor.swift", "Sources/MutatorCore/IfConfigEvaluator.swift",
    "Sources/MutatorCore/ExclusionRules.swift", "Sources/MutatorCore/TestDeclarations.swift",
    "Sources/MutatorCore/Models.swift", "Sources/MutatorCore/ToolNaming.swift",
    "scripts/verify-generated-programs.sh", "scripts/verify-public-corpus.sh", "scripts/fuzz/*",
]
VERDICT_WORDS = ["classify(", "Verdict", "stableKey", "StableKey", "gate", "Gate"]
VERDICTS = [
    "Sources/MutatorRunner/Judgement.swift", "Sources/MutatorRunner/ControlLedger.swift",
    "Sources/MutatorRunner/Journal.swift", "Sources/MutatorCore/StableKey.swift",
    "Sources/MutatorCore/Verification.swift", "Sources/MutatorRunner/MutantExecutor.swift",
    "Sources/MutatorRunner/LikelyKillers.swift", "Sources/MutatorRunner/ScoreHistory.swift",
]
TEST_SELECTION = [
    "Sources/MutatorRunner/TestSelector.swift", "Sources/MutatorRunner/TestReach.swift",
    "Sources/MutatorRunner/ImpactMap.swift",
]
SHARED_PROCESSES = [
    "Sources/MutatorRunner/SharedProcess*.swift", "Sources/MutatorRunner/SimulatorWorkers.swift",
    "Sources/MutatorRunner/DestinationBoot.swift", "Sources/MutatorRunner/MutantExecutor.swift",
    "Sources/MutatorRunner/Xcode.swift", "Sources/MutatorRunner/SimulatorCheck.swift",
    "scripts/verify-fixture-units.sh", "scripts/verify-direct-workers.sh", "scripts/verify-fixture-unit-order.sh",
    "Fixtures/SampleApp/SampleAppUnit*", "Fixtures/SampleApp/*.xctestplan", "Fixtures/SampleApp/SampleApp/Units/*",
]
RUN_ORDER = [
    "Sources/MutatorRunner/RunSession.swift", "Sources/MutatorRunner/MutantExecutor.swift",
    "Sources/MutatorRunner/SharedProcess*.swift", "Sources/MutatorRunner/ControlLedger.swift",
    "Sources/MutatorRunner/TestReach.swift", "Sources/MutatorRunner/Subprocess.swift",
    "scripts/measure-load.sh", "scripts/make-load-fixture.sh",
]

# What a run does, end to end: the files above, and those that choose the files and mutants of a run, make its work
# copy, and read its options. A change to them gets the fixture check.
RUN = sorted({p for p in OPERATORS_AND_EMBEDDING + VERDICTS + TEST_SELECTION + SHARED_PROCESSES + RUN_ORDER
              if p.startswith("Sources/")} | {
    "Sources/MutatorCore/DiffFilter.swift", "Sources/MutatorRunner/FileSelection.swift",
    "Sources/MutatorRunner/WorkCopy.swift", "Sources/MutatorRunner/WorkCopyLeftovers.swift",
    "Sources/MutatorRunner/WorkDirectories.swift", "Sources/MutatorRunner/WorkDirectoryGuard.swift",
    "Sources/MutatorRunner/MachOBuildVersion.swift", "Sources/MutatorRunner/Platform.swift",
    "Sources/MutatorRunner/Progress.swift",
    "Sources/MutatorRunner/Config.swift", "Sources/MutatorRunner/ConfigFile.swift", "Sources/MutatorRunner/RunProfile.swift",
    "Sources/MutatorRunner/RunModels.swift", "Sources/xcmutate/XCMutate.swift",
})
RUN_ROW = ("What a run does: operators, embedding, verdicts, test selection, the order of runs, test hosts, the files"
           " and mutants of a run, its work copy and options, `Package.swift`")

# The checks that take long on a runner (most of them a simulator and an hour or more): only for a change that can
# change a verdict or what a run does, never for a change of messages or comments only
LONG = {"fixture", "fixture-one-process", "fixture-units", "fixture-units-shared", "fixture-unit-order", "fixture-crash-reports",
        "fixture-restore", "fixture-guards", "generated-programs", "public-corpus", "self-mutation", "muter",
        "muter-shared", "compare-reports", "measure-load", "ios-test-scope"}
# What a change of comments and of the text of help and progress lines alone does not get: the long checks, and the
# regressions, which compare the JSON report of each fixture with its expected.json (the text of warnings and errors,
# which a report can hold, is code)
NOT_FOR_MESSAGES = LONG | {"regressions"}

# The checks that take hours and measure the tool as a whole: they run before a release, on its commit, not for each
# pull request. A row of the table that names one of them says "before the release" (--check-table).
RELEASE = {"muter", "muter-shared", "fixture-one-process", "generated-programs", "public-corpus"}
# What the release runs: those, with the fixture check and compare-reports, which compares the pairs of reports
# (one process per mutant and --shared-process: the fixture, each Muter project). Not self-mutation: it runs on each
# pull request, and scripts/release-readiness.py looks for a run of it on the head of each merged pull request (#394)
RELEASE_RUN = sorted(RELEASE | {"fixture", "compare-reports"})

# The words of the narrower rules below whose checks are long: code with them gets the fixture check as well
RUN_WORDS = (VERDICT_WORDS + ["selectTests", "TestSelection"]
             + ["sharedProcess", "SharedProcess", "launchDirectly", "workers", "Workers", "testHost"]
             + ["timeout", "Timeout", "control", "Control", "baseline", "Baseline"])

WHAT_DECIDES_A_VERDICT_ROW = ("What decides a verdict: `Sources/MutatorCore/`, `Sources/MutatorRunner/`,"
                              " `Sources/xcmutate/` (its defaults), `Fixtures/Regression/`")

# Self-mutation of the lines that a pull request changes: every Swift file of Sources/ but those of NOT_A_VERDICT (the
# generated texts of the agent guide and the version, whose lines are literals without a mutant)
SWIFT_SOURCES_ROW = "Swift code of `Sources/`"

# (first cell of the row, path patterns, words in changed lines of Sources/, checks)
RULES = [
    ("Documentation only",
     ["*.md", "docs/*"], [], ["links"]),
    ("`Sources/`, `Tests/`, `scripts/`",
     [SOURCES, "Tests/*", "scripts/*", "Package.swift", "Package.resolved"], [],
     ["swift-test"]),
    (RUN_ROW,
     RUN + ["Package.swift", "Package.resolved"], RUN_WORDS, ["swift-test", "fixture"]),
    (WHAT_DECIDES_A_VERDICT_ROW,
     ["Sources/MutatorCore/*", "Sources/MutatorRunner/*", "Sources/xcmutate/*", "Package.swift", "Package.resolved", "Fixtures/Regression/*",
      "scripts/verify-regressions.sh", "scripts/check-regression.py", "scripts/regression-batches.py",
      ".github/workflows/regressions.yml"], [],
     ["regressions"]),
    ("Operators, embedding (what is mutated and how it is written)",
     OPERATORS_AND_EMBEDDING, [], ["generated-programs", "public-corpus"]),
    (SWIFT_SOURCES_ROW,
     ["Sources/*.swift"], [], ["self-mutation"]),
    ("Operators, embedding, verdicts, test selection",
     OPERATORS_AND_EMBEDDING + VERDICTS + TEST_SELECTION + ["Fixtures/muter/*", "scripts/verify-muter-fixtures.sh",
                                                            "scripts/muter/*"],
     VERDICT_WORDS + ["selectTests", "TestSelection"], ["muter"]),
    ("Shared processes, starting test hosts, workers",
     SHARED_PROCESSES, ["sharedProcess", "SharedProcess", "launchDirectly", "workers", "Workers", "testHost"],
     ["fixture-one-process", "fixture", "fixture-units", "fixture-units-shared", "fixture-unit-order", "muter",
      "muter-shared", "compare-reports"]),
    ("The order of runs, the runs without mutants, timeouts (anything whose cost grows with the length of the tests)",
     RUN_ORDER, ["timeout", "Timeout", "control", "Control", "baseline", "Baseline"],
     ["measure-load"]),
    ("`--reuse`",
     ["Sources/MutatorRunner/Reuse.swift", "scripts/verify-reuse.sh", "Fixtures/LogicKit/*"], ["reuse", "Reuse"],
     ["reuse"]),
    ("`--remove-crash-reports`, `Sources/MutatorRunner/CrashReportCleanup.swift`",
     ["Sources/MutatorRunner/CrashReportCleanup.swift", "scripts/verify-crash-cleanup.sh",
      ".github/workflows/verify-crash-cleanup.yml"], ["removeCrashReports", "CrashReport"],
     ["crash-cleanup", "fixture-crash-reports"]),
    ("`--runner swiftpm`, `Sources/MutatorRunner/SwiftPMResults.swift`, `Sources/MutatorRunner/SwiftPMAttempt.swift`",
     ["Sources/MutatorRunner/SwiftPMResults.swift", "Sources/MutatorRunner/SwiftPMAttempt.swift", "scripts/verify-swiftpm-runner.sh", "scripts/swiftpm-runner/*",
      "Fixtures/LogicKit/*"], ["swiftpm", "SwiftPM"],
     ["swiftpm-runner"]),
    ("The agent report (`--reporter agent`), unknown `--only` keys, `incompleteReasons`",
     ["scripts/verify-agent-report.sh", "scripts/check-agent-report.py", "Fixtures/LogicKit/*"],
     ["AgentReport", "unknownKey", "incompleteReasons"], ["agent-report"]),
    ("Interrupting, `--time-limit`, `--resume`, `--max-mutants`",
     ["scripts/verify-time-limit.sh"], ["timeLimit", "TimeLimit", "resume", "Resume", "maxMutants", "interrupt",
                                        "Interrupt", "SIGINT", "SIGTERM"],
     ["time-limit"]),
    ("`--select-tests impact`, `--write-impact-map`",
     ["Sources/MutatorRunner/ImpactMap.swift", "scripts/verify-impact.sh", "scripts/verify-ios-impact.sh",
      "Fixtures/Impact/*", ".github/workflows/verify-ios-impact.yml"], ["impact", "Impact"], ["impact"]),
    ("`test-scope`, `compare`",
     ["Sources/MutatorRunner/TestScope.swift", "Sources/MutatorRunner/DetectionComparison.swift",
      "Sources/xcmutate/TestOnlyCommands.swift", "scripts/verify-test-scope.sh", "scripts/verify-ios-test-scope.sh"],
     ["testScope", "TestScope"], ["test-scope", "ios-test-scope"]),
    ("`--retry-unresolved`",
     ["Sources/MutatorRunner/RetryUnresolved.swift", "scripts/verify-retry-unresolved.sh"],
     ["retryUnresolved", "RetryUnresolved", "retryingGaps"], ["retry-unresolved"]),
    ("`init`, run options in the config file",
     ["Sources/MutatorRunner/ProjectSetup.swift", "Sources/MutatorRunner/ConfigFile.swift",
      "Sources/MutatorRunner/RunProfile.swift", "Sources/MutatorRunner/Config.swift", "scripts/verify-init.sh"],
     ["ProjectSetup", "configFile", "ConfigFile", "RunProfile"], ["init", "init-fixture"]),
    ("`--confirm-kills restore`",
     ["Sources/MutatorRunner/SimulatorRestore.swift"], ["confirmKills", "ConfirmKills", "SimulatorRestore"],
     ["fixture-restore"]),
    ("`examples/ci.sh`, `examples/ci-services/`",
     ["examples/ci.sh", "examples/ci-services/*", "scripts/verify-ci-services.sh"], [], ["ci-services"]),
    # verify-ios-test-scope.sh runs the action's comparison on an iOS app, from a copy of the fixture's local package
    ("The comparison of `test-only-pull-requests` on an iOS app",
     ["action/compare-tests.py", "action/comparison-gate.sh", "Fixtures/SampleApp/Packages/SampleKit/Package.swift"], [],
     ["ios-test-scope"]),
    ("`action.yml`, `action/`, `examples/`",
     ["action.yml", "action/*", "examples/*", "scripts/verify-action.sh", "scripts/verify-action-compare.sh",
      "scripts/verify-action-gate.py", "scripts/verify-action-scope.py"], [],
     ["action", "action-compare", "action-on-github"]),
    ("`scripts/make-release.sh`, `scripts/publish-release.py`, `scripts/assemble-release.py`, `packaging/`, "
     "`.github/workflows/release.yml`, `Package.swift`",
     ["scripts/make-release.sh", "scripts/make-linux-release.sh", "scripts/make-formula.sh", "packaging/*",
      ".github/workflows/release.yml", "Package.swift", "Package.resolved", "scripts/publish-release.py",
      "scripts/verify-publish-release.py", "scripts/assemble-release.py", "scripts/verify-assemble-release.py"], [],
     ["release", "publish-release", "assemble-release"]),
    ("`Fixtures/SampleApp`",
     ["Fixtures/SampleApp/*", "scripts/verify-fixture.sh", "scripts/build-fixture.sh", "scripts/compare-fixture.py"],
     [], ["swift-test", "fixture"]),
    ("`scripts/benchmark-xcmutate.sh`, `scripts/benchmark/`, `Fixtures/Benchmark`",
     ["scripts/benchmark-xcmutate.sh", "scripts/benchmark/*", "scripts/verify-benchmark-report.py",
      "Fixtures/Benchmark/*"], [], ["benchmark-report"]),
]

RELEASE_SCRIPT_ROW = "a changed check of the release"

# Rules beyond the table: a changed check script or fixture is run itself. Fixtures/GuardCases is what
# verify-fixture-guards.sh adds to the fixture.
EXTRA_RULES = [
    ("a changed check of the guards", ["Fixtures/GuardCases/*", "scripts/verify-fixture-guards.sh",
                                       "scripts/make-guard-fixture.sh", "scripts/check-regression.py"], [],
     ["fixture-guards"]),
    # The simulator of every check that needs one, with the permissions of the fixture app
    ("a changed simulator of the checks", ["scripts/temp-simulator.sh", "scripts/simulator-pool.py"], [], ["fixture"]),
    # The shortest pair of reports that compare-reports compares
    ("a changed comparison of reports", ["scripts/compare-reports.py"], [],
     ["fixture-units", "fixture-units-shared", "compare-reports", "reuse"]),
    # verify-fixture-units.sh compares its results with compare-fixture.py --units
    ("a changed comparison of the fixture's units", ["scripts/compare-fixture.py"], [], ["fixture-units"]),
] + [
    # A changed script or fixture of a check that runs before the release is run in its own pull request, so that the
    # release does not find it broken
    (RELEASE_SCRIPT_ROW, patterns, [], checks) for patterns, checks in [
        (["scripts/verify-generated-programs.sh", "scripts/fuzz/gen.py", "scripts/fuzz/exec_check.py"],
         ["generated-programs"]),
        (["scripts/verify-public-corpus.sh", "scripts/fuzz/corpus_check.py"], ["public-corpus"]),
        (["scripts/self-mutation.sh", "scripts/self-mutation-record.py"], ["self-mutation"]),
        # Both ways, with their reports compared, as the release runs them
        (["Fixtures/muter/*", "scripts/verify-muter-fixtures.sh", "scripts/muter/*"],
         ["muter", "muter-shared", "compare-reports"]),
        # The fixture's unit tests and test plans: one process per mutant reads them differently from shared processes
        (["Fixtures/SampleApp/SampleAppUnit*", "Fixtures/SampleApp/*.xctestplan", "Fixtures/SampleApp/expected.json",
          "scripts/verify-fixture.sh", "scripts/build-fixture.sh", "scripts/compare-fixture.py"],
         ["fixture-one-process", "compare-reports"]),
        # How self-mutation runs and passes (its base, the file it falls back on) is decided in run-checks.py
        (["scripts/run-checks.py"], ["self-mutation"]),
    ]
]

# The fixtures of Fixtures/Regression that a change of an area most likely breaks: when a change needs the
# regressions, these run first (`scripts/verify-regressions.sh --first`), so that a failure shows up early. The order is
# advisory: every fixture still runs, each once, with all its modes, and whether the regressions are needed does not
# change. These are hypotheses, measured with scripts/regression-order-replay.py (docs/development/regression-order.md).
# (area, path patterns, words in changed code of Sources/, fixtures)
REGRESSION_HINTS = [
    ("work-copy cleanup",
     ["Sources/MutatorRunner/WorkCopy*.swift", "Sources/MutatorRunner/WorkDirectories.swift",
      "Sources/MutatorRunner/WorkDirectoryGuard.swift"], ["leftover", "Leftover"],
     ["WorkCopyLeftover", "LeftoverElsewhere"]),
    ("shared state",
     ["Sources/MutatorRunner/SharedProcess*.swift"], ["sharedProcess", "SharedProcess"],
     ["SharedState", "StateLeak"]),
    ("reach selection",
     ["Sources/MutatorRunner/TestSelector.swift", "Sources/MutatorRunner/TestReach.swift"],
     ["selectTests", "TestReach", "reach"], ["DependentSuites", "HiddenByOtherSuite"]),
]
# Changes after which no fixture is more likely than another to fail: the default order. Verdict logic (the files and
# words of the rule for verdicts), the fixtures and their expectations, and what decides how they run and pass.
DEFAULT_ORDER_PATHS = VERDICTS + ["Fixtures/Regression/*", "scripts/verify-regressions.sh", "scripts/check-regression.py",
                                  ".github/workflows/regressions.yml"]

# Files of the rule above that cannot change a verdict: text generated from the documents, the version
# Documents that scripts/generate-agent-guide.py compiles into the tool as string literals. Their words describe the
# tool and change nothing it does, so the words of the rows are not looked for in them (the documents they are made
# from have rows of their own); unit tests and `generate-agent-guide.py --check` compare them with those documents.
GENERATED_TEXTS = ["Sources/MutatorRunner/AgentGuideText.swift", "Sources/MutatorRunner/AgentSkillText.swift",
                   "Sources/MutatorRunner/AgentTaskText.swift"]
NOT_A_VERDICT = GENERATED_TEXTS + ["Sources/MutatorRunner/ToolInfo.swift"]

# Rows of the table whose rule is the general one: a file only they match gets a note
GENERAL_ROW = "`Sources/`, `Tests/`, `scripts/`"
# Rows that cover every file of a folder: they do not count as narrower rows for the note
BROAD_ROWS = [GENERAL_ROW, WHAT_DECIDES_A_VERDICT_ROW, SWIFT_SOURCES_ROW]
NARROW_HINT_PATHS = [SOURCES]


def match(path, patterns):
    return any(fnmatch.fnmatchcase(path, p) for p in patterns)


def git(*args):
    return subprocess.run(["git", "-C", REPO, *args], check=True, capture_output=True, text=True,
                          errors="replace").stdout


def diff_path(text):
    """The path of a ---/+++ line's file name (a/x or b/x, maybe quoted by git); None for /dev/null."""
    text = text.rstrip("\t")
    if text.startswith('"') and text.endswith('"'):
        text = text[1:-1].encode("latin-1", "backslashreplace").decode("unicode_escape").encode("latin-1").decode("utf-8")
    return text[2:] if text[:2] in ("a/", "b/") else None


def changes_by_file(diff):
    """The changes of a diff, per file: a list of blocks, each the removed and the added lines of one run of + and -
    lines, as (line number, text): the number in the file before for a removed line, after for an added one. A file
    that the diff names without a block of lines (binary, mode only) has an empty list. Raises ValueError for a file
    whose path cannot be read (a diff without the a/ and b/ prefixes) and for a diff that names no file."""
    changes = {}
    current, in_header, block, header, numbers = None, False, None, None, [0, 0]

    def end_of_header():
        if header and current is None:
            raise ValueError(f"no path in: {header}")

    for line in diff.splitlines():
        if line.startswith("diff --git "):
            end_of_header()
            in_header, block, header = True, None, line
            # Binary and mode changes have no ---/+++ lines: their paths are those of this line
            quoted = r'"(?:[^"\\]|\\.)*"'
            m = (re.match(rf"diff --git ({quoted}) ({quoted})$", line) or re.match(r"diff --git (a/\S+) (b/\S+)$", line)
                 or re.match(r"diff --git (a/(.+)) (b/\2)$", line))
            names = [diff_path(m.group(1)), diff_path(m.group(m.lastindex))] if m else [None]
            current = names[-1]
            for path in names:
                if path:
                    changes.setdefault(path, [])
        elif in_header and line.startswith(("rename from ", "rename to ", "copy from ", "copy to ")):
            # A rename or copy without a change of content has no ---/+++ lines
            path = line.split(" ", 2)[2]
            path = diff_path("a/" + path) if not path.startswith('"') else diff_path('"a/' + path[1:])
            if path:
                current = path
                changes.setdefault(path, [])
        elif in_header and line.startswith(("--- ", "+++ ")):
            path = diff_path(line[4:])
            if path:
                current = path
                changes.setdefault(path, [])
        elif line.startswith("@@"):
            end_of_header()
            in_header, block, header = False, None, None
            m = re.match(r"@@ -(\d+)(?:,\d+)? \+(\d+)", line)
            numbers = [int(m.group(1)), int(m.group(2))] if m else [0, 0]
        elif current and not in_header and line.startswith(("+", "-")):
            if block is None:
                block = ([], [])
                changes[current].append(block)
            side = 0 if line[0] == "-" else 1
            block[side].append((numbers[side], line[1:]))
            numbers[side] += 1
        elif not line.startswith("\\"):   # "\ No newline at end of file" belongs to the line before it
            block = None   # a line of context ends a block
            if line.startswith(" ") and not in_header:
                numbers = [numbers[0] + 1, numbers[1] + 1]
    end_of_header()
    if not changes:
        raise ValueError("no file in the diff (no diff --git line)")
    return changes


# The code before a string literal whose text is only shown: help text of an option or a command, a progress line
SHOWN_ONLY = re.compile(r"(?:\bhelp:|\babstract:|\bdiscussion:|ArgumentHelp\(|\bprogress\()\s*$")
# Files that write code into the project or the test host: every change of theirs is code
WRITES_CODE = [p for p in OPERATORS_AND_EMBEDDING if p.startswith("Sources/")] + [
    "Sources/MutatorRunner/SharedProcess*.swift"]


def code_of(line):
    """The code of a line of Swift: without its `//` comment and without the text of the string literals that are
    passed straight to help text or a progress line (SHOWN_ONLY; their interpolations stay code). Any other literal is
    code: in this tool, the text of a warning or an error is also searched, compared or written into reports. A line
    with a multi-line, raw or regex literal counts as code as it is."""
    s = line.strip()
    if s.startswith("//"):
        return ""
    if '"""' in s or '#"' in s or "#/" in s:
        return s
    out, literals, interpolations, in_string, i = [], [], [], False, 0
    while i < len(s):
        c = s[i]
        if in_string:
            shown = literals[-1]
            if c == "\\" and s[i + 1:i + 2] == "(":
                out.append("\\(")
                interpolations.append(0)
                in_string = False
                i += 2
                continue
            if c == '"':
                out.append('"')
                literals.pop()
                in_string = False
            elif not shown:
                out.append(s[i:i + 2] if c == "\\" else c)
            i += 2 if c == "\\" else 1
            continue
        if c == "/" and s[i + 1:i + 2] == "/":
            break
        if c == '"':
            literals.append(bool(SHOWN_ONLY.search("".join(out))))
            in_string = True
        elif interpolations and c == "(":
            interpolations[-1] += 1
        elif interpolations and c == ")":
            if interpolations[-1] == 0:
                interpolations.pop()
                in_string = True
            else:
                interpolations[-1] -= 1
        out.append(c)
        i += 1
    return "".join(out).strip()


def literal_lines(content):
    """The numbers of the lines inside multi-line string literals of a Swift file (not those with the quotes); None
    when the file is not known."""
    if content is None:
        return None
    inside, lines = False, set()
    for number, line in enumerate(content.splitlines(), start=1):
        quotes = line.count('"""')
        if inside and not quotes:
            lines.add(number)
        if quotes % 2:
            inside = not inside
    return lines


def changed_code(blocks, writes_code=False, inside=(set(), set())):
    """(whether only comments and shown text changed, the code for the words of the rules). A block whose code is the
    same in the same order before and after changed comments or shown text only, and the code of its lines counts for
    the words (a short check may look for the message). For the other blocks, the lines of code that are not on both
    sides count (all of the block's code when it only moved lines). In a file that writes code, and on a line with a
    multi-line literal's quotes or inside one (`inside`: literal_lines of the file before and after; None: not known,
    then every line that code_of would shorten), a line counts as code as it is, with its spaces."""
    if not blocks:
        return False, ""

    def code(side, number, line):
        lines = inside[side]
        if writes_code or (number in lines if lines is not None else code_of(line) != line.strip()):
            return "\0" + line   # as it is, with its spaces, and kept when blank
        return code_of(line)

    text, shown = [], []
    for removed, added in blocks:
        before = [c for c in (code(0, n, line) for n, line in removed) if c]
        after = [c for c in (code(1, n, line) for n, line in added) if c]
        if before == after:
            shown += before + after   # its words still count: a short check may look for the message
            continue
        changed = [c for c in before if c not in after] + [c for c in after if c not in before]
        text += changed or before + after
    return not text, "\n".join(c.lstrip("\0") for c in text + shown)


def has_word(code, words):
    """The first of the words that the code has at the start of an identifier's part ("gate" in "gateFailed" or
    "scoreGate", not in "delegate"), or None."""
    return next((w for w in words if re.search(r"(?<![a-z])" + re.escape(w), code)), None)


def regression_order(paths, codes):
    """The advisory order of the regression fixtures for the paths that need the regressions; `codes`: the code of
    their changed lines (code_of) for the files under Sources/ whose diff is known. Returns (first group, why there is
    none): the first group is a list of (fixture, reasons) in the order of REGRESSION_HINTS, combined over the paths;
    it is empty, with the reason, when a path is about verdict logic, a fixture, its expectations or how the fixtures
    run, or matches no area (an unknown path, or a file whose diff is not known and whose path names no area)."""
    first = {}
    for path in paths:
        code = codes.get(path, "")
        if match(path, DEFAULT_ORDER_PATHS):
            return [], f"{path} can change any fixture's result"
        word = has_word(code, VERDICT_WORDS)
        if word:
            return [], f"{path}: a changed line has \"{word}\" (verdict logic)"
        areas = []
        for area, patterns, words, fixtures in REGRESSION_HINTS:
            if match(path, patterns):
                areas.append((area, fixtures, f"{path} ({area})"))
            else:
                word = has_word(code, words)
                if word:
                    areas.append((area, fixtures, f"{path} ({area}; a changed line has \"{word}\")"))
        if not areas:
            return [], f"{path} is in no area of REGRESSION_HINTS"
        for _, fixtures, reason in areas:
            for fixture in fixtures:
                first.setdefault(fixture, []).append(reason)
    order = [f for _, _, _, fixtures in REGRESSION_HINTS for f in fixtures if f in first]
    order = list(dict.fromkeys(order))
    return [(f, first[f]) for f in order], ("" if order else "no path")


def select(paths, changes, contents=lambda path: (None, None)):
    """`contents(path)`: the text of the file before and after the change (None when not known). Returns the checks
    with their reasons, the files that only the general row matched, the files whose change is comments and shown
    text only, the release checks to run now, and the code of the changed lines of each file under Sources/."""
    chosen = {}   # check name -> reasons
    codes = {}   # path -> the code of its changed lines
    only_general, messages_only = [], []
    now = set()   # checks of the release whose own script or fixture changed: run for this change
    for path in paths:
        rows = []
        message_only, code = False, ""
        if path.startswith("Sources/") and changes.get(path) and not match(path, GENERATED_TEXTS):
            message_only, code = changed_code(changes[path], writes_code=match(path, WRITES_CODE),
                                              inside=tuple(map(literal_lines, contents(path))))
        if message_only:
            messages_only.append(path)
        codes[path] = code
        for row, patterns, words, checks in RULES + EXTRA_RULES:
            reason = row if match(path, patterns) else None
            if row in (WHAT_DECIDES_A_VERDICT_ROW, SWIFT_SOURCES_ROW) and match(path, NOT_A_VERDICT):
                reason = None
            if not reason and words and code:
                word = has_word(code, words)
                reason = word and f"{row}; a changed line has \"{word}\""
            if reason:
                rows.append(row)
                if row == RELEASE_SCRIPT_ROW:
                    now.update(checks)
                for c in checks:
                    if message_only and c in NOT_FOR_MESSAGES:
                        continue
                    chosen.setdefault(c, []).append(f"{path} ({reason})")
        if not message_only and set(rows) <= set(BROAD_ROWS) and match(path, NARROW_HINT_PATHS):
            only_general.append(path)
    return chosen, only_general, messages_only, now, codes


def table_rows(text):
    """(first cell, second cell) of each row of the table under "## What to run for which change"."""
    section = text.split("## What to run for which change", 1)[1].split("\n## ", 1)[0]
    rows = []
    for line in section.splitlines():
        if not line.startswith("|") or line.startswith("|--") or line.startswith("| Change"):
            continue
        cells = [c.strip() for c in line.strip().strip("|").split("|")]
        rows.append((cells[0], cells[1]))
    return rows


def check_table():
    with open(os.path.join(REPO, "CONTRIBUTING.md"), encoding="utf-8") as f:
        rows = table_rows(f.read())
    problems = []
    rules = {row: checks for row, _, _, checks in RULES}
    if len(rules) != len(RULES):
        problems.append("two rules name the same row")
    for first, second in rows:
        if first not in rules:
            problems.append(f"the row \"{first}\" has no rule in scripts/checks-for-change.py")
            continue
        commands = " ".join(CHECKS[c][0] for c in rules[first])
        for script in sorted(set(re.findall(r"scripts/[A-Za-z0-9_.-]+\.(?:sh|py)", second))):
            if script not in commands:
                problems.append(f"the row \"{first}\" names {script}, which none of its checks runs")
        for option in sorted(set(re.findall(r"--[a-z][a-z-]+", second))):
            if option not in commands:
                problems.append(f"the row \"{first}\" names {option}, which none of its checks passes")
        if "swift test" in second and "swift-test" not in rules[first]:
            problems.append(f"the row \"{first}\" names swift test, which its rule does not list")
        if "full fixture check" in second and not any(c.startswith("fixture") for c in rules[first]):
            problems.append(f"the row \"{first}\" names the full fixture check, which its rule does not list")
        release = sorted(set(rules[first]) & RELEASE)
        if release and "before the release" not in second.lower():
            problems.append(f"the row \"{first}\" does not say \"before the release\" for {', '.join(release)}")
    for row in rules:
        if row not in [first for first, _ in rows]:
            problems.append(f"the rule for \"{row}\" has no row in CONTRIBUTING.md")
    for _, _, _, checks in RULES + EXTRA_RULES:
        for c in checks:
            if c not in CHECKS:
                problems.append(f"no check named {c}")
    for c in sorted(RELEASE | set(RELEASE_RUN)):
        if CHECKS.get(c, ("", ""))[1] != "run":
            problems.append(f"the release check {c} is not a check to run")
    for p in problems:
        print(f"checks-for-change: {p}", file=sys.stderr)
    if problems:
        return 1
    print(f"checks-for-change: {len(rows)} rows of CONTRIBUTING.md, each with its rule")
    return 0


KINDS = ("ci", "run", "merge", "release", "manual")
TITLES = {"ci": "CI runs these on the pull request:", "run": "Run these:",
          "merge": "Start these on GitHub by hand; they must pass before the merge:",
          "release": "The release runs these on its commit, for every change since the last release (not needed"
                     " for this pull request; docs/development/releasing.md):",
          "manual": "These need something outside this repository:"}
MESSAGES_ONLY_NOTE = ("Only comments and the text of help and progress lines changed in these files: no long check and"
                      " no regressions are listed for them:")
GENERAL_ROW_NOTE = ("Only the general row of the table matched these files. If the change is about one of the narrower"
                    " rows (verdicts, shared processes, timeouts, an option with its own script), add that row's"
                    " checks:")


def inputs_from_git(base, head):
    """(paths, changes, contents) of what `head` changed since it left `base`."""
    # --no-renames: a moved file counts under its old path as well as its new one
    paths = [p for p in git("diff", "--name-only", "-z", "--no-renames", f"{base}...{head}").split("\0") if p]
    diff = git("diff", "--unified=0", "--no-color", "--no-renames", "--no-ext-diff", "--src-prefix=a/",
               "--dst-prefix=b/", f"{base}...{head}", "--", "Sources")
    changes = changes_by_file(diff) if diff.strip() else {}
    merge_base = git("merge-base", base, head).strip()

    def contents(path):
        def show(ref):
            result = subprocess.run(["git", "-C", REPO, "show", f"{ref}:{path}"], capture_output=True, text=True,
                                    errors="replace")
            return result.stdout if result.returncode == 0 else ""   # a file that is new or removed: no lines
        return show(merge_base), show(head)
    return paths, changes, contents


def inputs_from_diff(diff):
    """(paths, changes, contents) of a diff; raises ValueError when the diff cannot be read."""
    changes = changes_by_file(diff)

    def contents(path):
        # The file of this checkout stands for both sides: where it differs, lines inside multi-line literals may
        # be missed or taken for more
        try:
            with open(os.path.join(REPO, path), encoding="utf-8", errors="replace") as f:
                text = f.read()
            return text, text
        except OSError:
            return None, None
    return list(changes), changes, contents


def plan(paths, changes, contents=lambda path: (None, None)):
    """The checks for a change, in the five groups of KINDS, as data: what --json prints and the text is made of."""
    chosen, only_general, messages_only, now, codes = select(paths, changes, contents)

    def kind_of(c):
        return "release" if c in RELEASE and c not in now else CHECKS[c][1]

    def entry(c):
        command = CHECKS[c][0]
        result = {"name": c, "command": command, "reasons": list(chosen[c])}
        if c == "regressions":
            # The paths that need the regressions (each reason is "<path> (<row>)"), and the advisory order for them:
            # "first", the fixtures to run first with their reasons (empty: the default order, for "default")
            needing = [p for p in paths if any(r.startswith(p + " (") for r in chosen[c])]
            first, default = regression_order(needing, codes)
            result["order"] = {"first": [{"fixture": f, "reasons": why} for f, why in first], "default": default}
        return result
    groups = {kind: [entry(c) for c in CHECKS if c in chosen and kind_of(c) == kind] for kind in KINDS}
    warnings = []
    if messages_only:
        warnings.append({"kind": "messages-only", "message": MESSAGES_ONLY_NOTE, "paths": list(messages_only)})
    if only_general:
        warnings.append({"kind": "general-row-only", "message": GENERAL_ROW_NOTE, "paths": list(only_general)})
    return {"schema": 1, "files": list(paths), "groups": groups, "warnings": warnings}


def render_text(selection):
    """The lines that the script prints without --names and --json."""
    if not selection["files"]:
        return ["no changed files"]
    lines = [f"{len(selection['files'])} changed file(s)"]
    for kind in KINDS:
        if not selection["groups"][kind]:
            continue
        lines += ["", TITLES[kind]]
        for check in selection["groups"][kind]:
            lines.append(f"  {check['name']:22} {check['command']}")
            reasons = check["reasons"]
            lines.append(f"  {'':22} because of {reasons[0]}"
                         + (f" and {len(reasons) - 1} more" if len(reasons) > 1 else ""))
            order = check.get("order")
            if order and order["first"]:
                # Advisory: the fixtures that most likely fail first; every fixture still runs
                names = " ".join(f["fixture"] for f in order["first"])
                lines.append(f"  {'':22} order (advisory, every fixture still runs once): first {names}, then the rest;"
                             f" locally: scripts/verify-regressions.sh --first \"{names}\"")
                for f in order["first"]:
                    why = f["reasons"]
                    lines.append(f"  {'':24} {f['fixture']}: {why[0]}" + (f" and {len(why) - 1} more" if len(why) > 1 else ""))
            elif order:
                lines.append(f"  {'':22} order: the default order ({order['default']})")
    for warning in selection["warnings"]:
        lines += ["", warning["message"]] + [f"  {p}" for p in warning["paths"]]
    return lines


def main():
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--base", default="origin/main")
    parser.add_argument("--head", default="HEAD")
    parser.add_argument("--files", nargs="+")
    parser.add_argument("--diff-file", help="a diff to read instead of git's (- for standard input; best without"
                                             " renames: git diff --no-renames)")
    output = parser.add_mutually_exclusive_group()
    output.add_argument("--names", action="store_true")
    output.add_argument("--json", action="store_true",
                        help="the five groups with each check's command and reasons, and the notes, as JSON")
    output.add_argument("--regression-first", action="store_true",
                        help="the regression fixtures to run first, for scripts/verify-regressions.sh --first (empty"
                             " when the change needs no regressions or gets the default order)")
    parser.add_argument("--release-names", action="store_true",
                        help="the names of the checks that run before a release (for scripts/run-checks.py)")
    parser.add_argument("--check-table", action="store_true")
    parser.add_argument("--list", action="store_true", help="the names of the checks to run (what --names can print)")
    args = parser.parse_args()
    if args.check_table:
        return check_table()
    if args.list:
        print(" ".join(c for c in CHECKS if CHECKS[c][1] == "run"))
        return 0
    if args.release_names:
        print(" ".join(c for c in CHECKS if c in RELEASE_RUN))
        return 0

    if args.files:
        paths, changes, contents = args.files, {}, lambda path: (None, None)
    elif args.diff_file:
        if args.diff_file == "-":
            diff = sys.stdin.buffer.read().decode("utf-8", errors="replace")
        else:
            with open(args.diff_file, encoding="utf-8", errors="replace") as f:
                diff = f.read()
        try:
            paths, changes, contents = inputs_from_diff(diff)
        except ValueError as error:
            print(f"checks-for-change: {error} (make the diff with git diff, with the a/ and b/ prefixes)",
                  file=sys.stderr)
            return 2
    else:
        paths, changes, contents = inputs_from_git(args.base, args.head)
    selection = plan(paths, changes, contents)
    if args.names:
        print(" ".join(check["name"] for check in selection["groups"]["run"]))
    elif args.json:
        print(json.dumps(selection, indent=1))
    elif args.regression_first:
        regressions = [c for c in selection["groups"]["merge"] if c["name"] == "regressions"]
        print(" ".join(f["fixture"] for c in regressions for f in c["order"]["first"]))
    else:
        print("\n".join(render_text(selection)))
    return 0


if __name__ == "__main__":
    sys.exit(main())
