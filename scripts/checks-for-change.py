#!/usr/bin/python3
"""Lists the checks that CONTRIBUTING.md ("What to run for which change") asks for, for the files a branch changed.

    scripts/checks-for-change.py                    # the changes of HEAD since it left origin/main
    scripts/checks-for-change.py --base <ref>       # since it left <ref> (git diff <ref>...HEAD)
    scripts/checks-for-change.py --base A --head B  # what B changed since it left A
    scripts/checks-for-change.py --files a b ...    # for these paths (no diff: only the rules by path apply)
    scripts/checks-for-change.py --names            # only the names of the checks to run, on one line
    scripts/checks-for-change.py --check-table      # compare the rules below with the table of CONTRIBUTING.md

The rules below follow the rows of the table. Each rule names its row by the text of its first cell, and
--check-table (run by `swift test`, in ChecksForChangeTests) fails when a row has no rule, a rule has no row, or a
script or option that a row's second cell names is not in the command of one of its rule's checks.

A rule applies when a changed path matches one of its patterns, or, for files under Sources/, when an added or removed
line of the diff contains one of its words (an option such as --time-limit shows up as timeLimit in the code). The
selection leans towards more checks: a file that matches only the general rule for Sources/ is listed with a note,
because it may still belong to one of the narrower rows. Read the table for those.

Output: the checks that CI runs anyway (no need to run them by hand), the checks to run, the workflows to start by
hand before the merge (`regressions`: .github/workflows/regressions.yml, for a change to what decides a verdict), and
the checks that need a person (a second repository, a measurement before and after). --names prints the second
group only, separated by spaces, ready for `gh workflow run checks.yml -f checks="..."` or `scripts/run-checks.py`.
--list prints every name that it can print there; scripts/run-checks.py --list must print the same (ChecksForChangeTests).
"""

import argparse
import fnmatch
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
    "fixture": ("scripts/verify-fixture.sh <UDID> --select-tests reach --shared-process", "run"),
    "fixture-one-process": ("scripts/verify-fixture.sh <UDID>", "run"),
    "fixture-units": ("scripts/verify-fixture-units.sh <UDID>", "run"),
    "fixture-units-shared": ("scripts/verify-fixture-units.sh <UDID> --shared-process", "run"),
    "fixture-crash-reports": ("scripts/verify-fixture.sh <UDID> --shared-process --remove-crash-reports", "run"),
    "fixture-restore": ("scripts/verify-fixture.sh <UDID> --confirm-kills restore", "run"),
    "fixture-guards": ("scripts/verify-fixture-guards.sh <UDID>", "run"),
    "generated-programs": ("scripts/verify-generated-programs.sh", "run"),
    "public-corpus": ("scripts/verify-public-corpus.sh", "run"),
    "self-mutation": ("scripts/self-mutation.sh <the changed files>", "run"),
    "muter": ("scripts/verify-muter-fixtures.sh <UDID>", "run"),
    "muter-shared": ("MUTER_RUN_ARGS=--shared-process scripts/verify-muter-fixtures.sh <UDID>", "run"),
    "compare-reports": ("scripts/compare-reports.py <report of one process per mutant> <report with --shared-process>"
                        " for the fixture, the units and each Muter project", "run"),
    "reuse": ("scripts/verify-reuse.sh <UDID>", "run"),
    "swiftpm-runner": ("scripts/verify-swiftpm-runner.sh", "run"),
    "time-limit": ("scripts/verify-time-limit.sh", "run"),
    "impact": ("scripts/verify-impact.sh", "run"),
    "test-scope": ("scripts/verify-test-scope.sh", "run"),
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
    "Tests/*ExecutionOracle*", "Tests/*Operator*", "Tests/*Instrument*",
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
    "scripts/verify-fixture-units.sh", "scripts/verify-direct-workers.sh",
    "Fixtures/SampleApp/SampleAppUnit*", "Fixtures/SampleApp/*.xctestplan",
]
RUN_ORDER = [
    "Sources/MutatorRunner/RunSession.swift", "Sources/MutatorRunner/MutantExecutor.swift",
    "Sources/MutatorRunner/SharedProcess*.swift", "Sources/MutatorRunner/ControlLedger.swift",
    "Sources/MutatorRunner/TestReach.swift", "Sources/MutatorRunner/Subprocess.swift",
    "scripts/measure-load.sh", "scripts/make-load-fixture.sh",
]

WHAT_DECIDES_A_VERDICT_ROW = ("What decides a verdict: `Sources/MutatorCore/`, `Sources/MutatorRunner/`,"
                              " `Sources/xcmutate/` (its defaults), `Fixtures/Regression/`")

# (first cell of the row, path patterns, words in changed lines of Sources/, checks)
RULES = [
    ("Documentation only",
     ["*.md", "docs/*"], [], ["links"]),
    ("`Sources/`, `Tests/`, `scripts/`",
     [SOURCES, "Tests/*", "scripts/*", "Package.swift", "Package.resolved"], [],
     ["swift-test", "fixture"]),
    (WHAT_DECIDES_A_VERDICT_ROW,
     ["Sources/MutatorCore/*", "Sources/MutatorRunner/*", "Sources/xcmutate/*", "Package.swift", "Package.resolved", "Fixtures/Regression/*",
      "scripts/verify-regressions.sh", "scripts/check-regression.py", ".github/workflows/regressions.yml"], [],
     ["regressions"]),
    ("Operators, embedding (what is mutated and how it is written)",
     OPERATORS_AND_EMBEDDING, [], ["generated-programs", "public-corpus"]),
    ("Verdicts, the journal, the stable key, gates",
     VERDICTS, VERDICT_WORDS, ["self-mutation"]),
    ("Operators, embedding, verdicts, test selection",
     OPERATORS_AND_EMBEDDING + VERDICTS + TEST_SELECTION + ["Fixtures/muter/*", "scripts/verify-muter-fixtures.sh",
                                                            "scripts/muter/*"],
     VERDICT_WORDS + ["selectTests", "TestSelection"], ["muter"]),
    ("Shared processes, starting test hosts, workers",
     SHARED_PROCESSES, ["sharedProcess", "SharedProcess", "launchDirectly", "workers", "Workers", "testHost"],
     ["fixture-one-process", "fixture", "fixture-units", "fixture-units-shared", "muter", "muter-shared",
      "compare-reports"]),
    ("The order of runs, the runs without mutants, timeouts (anything whose cost grows with the length of the tests)",
     RUN_ORDER, ["timeout", "Timeout", "control", "Control", "baseline", "Baseline"],
     ["measure-load", "compare-reports"]),
    ("`--reuse`",
     ["Sources/MutatorRunner/Reuse.swift", "scripts/verify-reuse.sh", "Fixtures/LogicKit/*"], ["reuse", "Reuse"],
     ["reuse"]),
    ("`--remove-crash-reports`, `Sources/MutatorRunner/CrashReportCleanup.swift`",
     ["Sources/MutatorRunner/CrashReportCleanup.swift", "scripts/verify-crash-cleanup.sh",
      ".github/workflows/verify-crash-cleanup.yml"], ["removeCrashReports", "CrashReport"],
     ["crash-cleanup", "fixture-crash-reports"]),
    ("`--runner swiftpm`, `Sources/MutatorRunner/SwiftPMResults.swift`",
     ["Sources/MutatorRunner/SwiftPMResults.swift", "scripts/verify-swiftpm-runner.sh"], ["swiftpm", "SwiftPM"],
     ["swiftpm-runner"]),
    ("Interrupting, `--time-limit`, `--resume`, `--max-mutants`",
     ["scripts/verify-time-limit.sh"], ["timeLimit", "TimeLimit", "resume", "Resume", "maxMutants", "interrupt",
                                        "Interrupt", "SIGINT", "SIGTERM"],
     ["time-limit"]),
    ("`--select-tests impact`, `--write-impact-map`",
     ["Sources/MutatorRunner/ImpactMap.swift", "scripts/verify-impact.sh", "scripts/verify-ios-impact.sh",
      "Fixtures/Impact/*", ".github/workflows/verify-ios-impact.yml"], ["impact", "Impact"], ["impact"]),
    ("`test-scope`, `compare`",
     ["Sources/MutatorRunner/TestScope.swift", "Sources/MutatorRunner/DetectionComparison.swift",
      "Sources/xcmutate/TestOnlyCommands.swift", "scripts/verify-test-scope.sh"], ["testScope", "TestScope"],
     ["test-scope"]),
    ("`init`, run options in the config file",
     ["Sources/MutatorRunner/ProjectSetup.swift", "Sources/MutatorRunner/ConfigFile.swift",
      "Sources/MutatorRunner/RunProfile.swift", "Sources/MutatorRunner/Config.swift", "scripts/verify-init.sh"],
     ["ProjectSetup", "configFile", "ConfigFile", "RunProfile"], ["init", "init-fixture"]),
    ("`--confirm-kills restore`",
     ["Sources/MutatorRunner/SimulatorRestore.swift"], ["confirmKills", "ConfirmKills", "SimulatorRestore"],
     ["fixture-restore"]),
    ("`examples/ci.sh`, `examples/ci-services/`",
     ["examples/ci.sh", "examples/ci-services/*", "scripts/verify-ci-services.sh"], [], ["ci-services"]),
    ("`action.yml`, `action/`, `examples/`",
     ["action.yml", "action/*", "examples/*", "scripts/verify-action.sh", "scripts/verify-action-compare.sh"], [],
     ["action", "action-compare", "action-on-github"]),
    ("`scripts/make-release.sh`, `packaging/`, `.github/workflows/release.yml`, `Package.swift`",
     ["scripts/make-release.sh", "scripts/make-linux-release.sh", "scripts/make-formula.sh", "packaging/*",
      ".github/workflows/release.yml", "Package.swift", "Package.resolved"], [], ["release"]),
    ("`Fixtures/SampleApp`",
     ["Fixtures/SampleApp/*", "scripts/verify-fixture.sh", "scripts/build-fixture.sh", "scripts/compare-fixture.py"],
     [], ["swift-test", "fixture"]),
]

# Rules beyond the table: a changed check script or fixture is run itself. Fixtures/GuardCases is what
# verify-fixture-guards.sh adds to the fixture.
EXTRA_RULES = [
    ("a changed check of the guards", ["Fixtures/GuardCases/*", "scripts/verify-fixture-guards.sh",
                                       "scripts/make-guard-fixture.sh"], [], ["fixture-guards"]),
]

# Files of the rule above that cannot change a verdict: text generated from the documents, the version
NOT_A_VERDICT = ["Sources/MutatorRunner/AgentGuideText.swift", "Sources/MutatorRunner/AgentSkillText.swift",
                 "Sources/MutatorRunner/ToolInfo.swift"]

# Rows of the table whose rule is the general one: a file only they match gets a note
GENERAL_ROW = "`Sources/`, `Tests/`, `scripts/`"
NARROW_HINT_PATHS = [SOURCES]


def match(path, patterns):
    return any(fnmatch.fnmatchcase(path, p) for p in patterns)


def git(*args):
    return subprocess.run(["git", "-C", REPO, *args], check=True, capture_output=True, text=True).stdout


def changed_lines_by_file(base, head):
    """Added and removed lines of the diff, per file (only for files under Sources/)."""
    out = git("diff", "--unified=0", "--no-color", "--no-renames", f"{base}...{head}", "--", "Sources")
    lines = {}
    current = None
    for line in out.splitlines():
        if line.startswith("+++ b/"):
            current = line[6:]
            lines.setdefault(current, [])
        elif line.startswith("--- a/"):
            lines.setdefault(line[6:], [])
            current = line[6:]
        elif current and line[:1] in "+-" and not line.startswith(("+++", "---")):
            lines[current].append(line[1:])
    return lines


def select(paths, changed_lines):
    chosen = {}   # check name -> reasons
    only_general = []
    for path in paths:
        rows = []
        for row, patterns, words, checks in RULES + EXTRA_RULES:
            reason = row if match(path, patterns) else None
            if row == WHAT_DECIDES_A_VERDICT_ROW and match(path, NOT_A_VERDICT):
                reason = None
            if not reason and words and path.startswith("Sources/"):
                text = "\n".join(changed_lines.get(path, []))
                # A word counts at the start of an identifier's part: "gate" in "gateFailed" or "scoreGate", not in
                # "delegate"
                word = next((w for w in words if re.search(r"(?<![a-z])" + re.escape(w), text)), None)
                reason = word and f"{row}; a changed line has \"{word}\""
            if reason:
                rows.append(row)
                for c in checks:
                    chosen.setdefault(c, []).append(f"{path} ({reason})")
        # The row of the regressions covers every file of those folders: it does not count as a narrower row
        if [r for r in rows if r != WHAT_DECIDES_A_VERDICT_ROW] == [GENERAL_ROW] and match(path, NARROW_HINT_PATHS):
            only_general.append(path)
    return chosen, only_general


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
    for row in rules:
        if row not in [first for first, _ in rows]:
            problems.append(f"the rule for \"{row}\" has no row in CONTRIBUTING.md")
    for _, _, _, checks in RULES + EXTRA_RULES:
        for c in checks:
            if c not in CHECKS:
                problems.append(f"no check named {c}")
    for p in problems:
        print(f"checks-for-change: {p}", file=sys.stderr)
    if problems:
        return 1
    print(f"checks-for-change: {len(rows)} rows of CONTRIBUTING.md, each with its rule")
    return 0


def main():
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--base", default="origin/main")
    parser.add_argument("--head", default="HEAD")
    parser.add_argument("--files", nargs="+")
    parser.add_argument("--names", action="store_true")
    parser.add_argument("--check-table", action="store_true")
    parser.add_argument("--list", action="store_true", help="the names of the checks to run (what --names can print)")
    args = parser.parse_args()
    if args.check_table:
        return check_table()
    if args.list:
        print(" ".join(c for c in CHECKS if CHECKS[c][1] == "run"))
        return 0

    if args.files:
        paths, changed_lines = args.files, {}
    else:
        # --no-renames: a moved file counts under its old path as well as its new one
        paths = [p for p in git("diff", "--name-only", "--no-renames", f"{args.base}...{args.head}").splitlines() if p]
        changed_lines = changed_lines_by_file(args.base, args.head)
    chosen, only_general = select(paths, changed_lines)

    order = list(CHECKS)
    kinds = ("ci", "run", "merge", "manual")
    by_kind = {kind: [c for c in order if c in chosen and CHECKS[c][1] == kind] for kind in kinds}
    if args.names:
        print(" ".join(by_kind["run"]))
        return 0
    if not paths:
        print("no changed files")
        return 0
    print(f"{len(paths)} changed file(s)")
    titles = {"ci": "CI runs these on the pull request:", "run": "Run these:",
              "merge": "Start these on GitHub by hand; they must pass before the merge:",
              "manual": "These need something outside this repository:"}
    for kind in kinds:
        if not by_kind[kind]:
            continue
        print(f"\n{titles[kind]}")
        for c in by_kind[kind]:
            command = CHECKS[c][0]
            if c == "self-mutation":
                # The files that made the rule apply, by path or by a word of their changed lines
                verdict_files = sorted({r.split(" (", 1)[0] for r in chosen[c]})
                command = "scripts/self-mutation.sh " + (" ".join(verdict_files) or "<the changed files>")
            print(f"  {c:22} {command}")
            reasons = chosen[c]
            print(f"  {'':22} because of {reasons[0]}" + (f" and {len(reasons) - 1} more" if len(reasons) > 1 else ""))
    if only_general:
        print("\nOnly the general row of the table matched these files. If the change is about one of the narrower rows"
              " (verdicts, shared processes, timeouts, an option with its own script), add that row's checks:")
        for p in only_general:
            print(f"  {p}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
