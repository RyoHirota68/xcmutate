#!/usr/bin/python3
"""Runs checks of CONTRIBUTING.md by name, one after the other, and prints a line of result for each.

    scripts/run-checks.py [--udid <UDID>] <check>...      # e.g. scripts/run-checks.py $(scripts/checks-for-change.py --names)
    scripts/run-checks.py --list                          # the names it knows
    scripts/run-checks.py --plan <jobs> <check>...        # how .github/workflows/checks.yml spreads them over jobs (JSON)
    scripts/run-checks.py --plan auto <check>...          # the same, with the number of jobs chosen from the estimates
    scripts/run-checks.py --resume self-mutation          # continue a self-mutation run that was cut short
    scripts/run-checks.py --judge-self-mutation [<dir>]   # judge a self-mutation run as the check does (exit 1: failed)

--plan prints the groups as JSON on standard output and, on standard error, the estimated minutes of the plans with 1
to 3 jobs, the reason for the number of jobs and a warning for a job that may not end within its time limit.
--minutes <check>=<N> replaces the estimate of a check for the plan, e.g. self-mutation over many changed lines.

The names are those of scripts/checks-for-change.py. The tool is built once and its executable copied, so a build
during a long check does not replace it. Checks that need a simulator share one: the one given with --udid, or one
that scripts/temp-simulator.sh lends from its pool of booted simulators when the pool is on (`temp-simulator.sh pool
start`) and returns at the end, or else creates and deletes at the end. Each check writes its output to
.build/checks/<check>.log; reports of the fixture, the units and Muter go to .build/checks/reports, where
compare-reports finds the pairs of one process per mutant and --shared-process. Each result is also appended to
.build/checks/results.jsonl, with the commit, whether the tree had uncommitted changes, the base and the toolchain, for
scripts/release-readiness.py --local.

At the end it prints a table: the check, passed or FAILED, the minutes, and the check's last line of result. On GitHub
each row also goes to the job summary as soon as its check ends. Exits 1 if a check failed. A check that fails does not stop the ones after it.

Each result is also written, as soon as its check ends, to .build/checks/results.json (--results names another file),
in the shape that `scripts/verify-pr.py --local` reads:
    {"results": [{"check": "fixture", "commit": "<full SHA>", "result": "passed", "line": "<its result line>",
                  "clean": true, "minutes": 21}]}
`commit` is HEAD when the checks started; `clean` is false when the checkout had uncommitted changes or untracked
files then, or HEAD or a tracked file changed before the check ended: such a result is not evidence for the commit.
`result` is passed, failed or interrupted. A result replaces the file's earlier one for the same check and commit;
those for other commits stay, and verify-pr.py counts them as stale.

`regressions` (scripts/verify-regressions.sh, every fixture of Fixtures/Regression) can be given too, for a run on a
Mac that `scripts/verify-pr.py --run` records; it is not in --list or --plan, as on GitHub regressions.yml runs it.

`swift-test` runs `swift build` and then `swift test` with every unit test (no --filter), on macOS only: the evidence of
the job `unit-tests` (ci.yml) when no hosted runner ran it. Its log is .build/checks/swift-test.log; its entry in
results.json also has `platform` ("macOS"), `full` (true: the whole suite), `tests` (the number of tests that ran, from
the summary lines of Swift Testing and XCTest; null when they cannot be read) and `seconds`. A failed build is a failed
result, and Ctrl-C an interrupted one. It needs no build of the tool, and is not recorded in results.jsonl: the release
runs `unit-tests` on GitHub on its commit. Run it before pushing, and `scripts/verify-pr.py` counts it for that head:

    scripts/heavy-slot.py acquire "<branch> swift-test" && { scripts/run-checks.py swift-test; r=$?; scripts/heavy-slot.py release; (exit $r); }

This runs long checks on this Mac: run one at a time, and prefer .github/workflows/checks.yml, which runs the same on
a GitHub runner.
"""

import argparse
import fcntl
import json
import os
import re
import shlex
import shutil
import subprocess
import sys
import time

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
OUT = os.path.join(REPO, ".build", "checks")
REPORTS = os.path.join(OUT, "reports")
# One line of JSON per check that ended, kept across invocations (scripts/release-readiness.py --local)
RELEASE_RESULTS = os.path.join(OUT, "results.jsonl")


def fixture(name, *options, env=None):
    return dict(command=["scripts/verify-fixture.sh", "{udid}", *options],
                env={"FIXTURE_REPORT": f"{REPORTS}/{name}.json", "FIXTURE_WORK": f"{OUT}/work-{name}", **(env or {})},
                simulator=True, xcodegen=True)


def units(name, *options):
    return dict(command=["scripts/verify-fixture-units.sh", "{udid}", *options],
                env={"UNITS_REPORT": f"{REPORTS}/{name}.json"}, simulator=True, xcodegen=True)


# name: how to run it, and the minutes it takes on a GitHub runner (roughly; for spreading checks over jobs)
CHECKS = {
    "fixture": (fixture("fixture", "--select-tests", "reach", "--shared-process"), 20),
    "fixture-one-process": (fixture("fixture-one-process"), 75),
    "fixture-units": (units("fixture-units"), 15),
    "fixture-units-shared": (units("fixture-units-shared", "--shared-process"), 15),
    "fixture-unit-order": (dict(command=["scripts/verify-fixture-unit-order.sh", "{udid}"], simulator=True, xcodegen=True), 25),
    "fixture-crash-reports": (fixture("fixture-crash-reports", "--shared-process", "--remove-crash-reports"), 20),
    "fixture-restore": (fixture("fixture-restore", "--confirm-kills", "restore"), 75),
    "fixture-guards": (dict(command=["scripts/verify-fixture-guards.sh", "{udid}"], simulator=True, xcodegen=True), 70),
    "generated-programs": (dict(command=["scripts/verify-generated-programs.sh"]), 10),
    "public-corpus": (dict(command=["scripts/verify-public-corpus.sh"]), 10),
    "self-mutation": (dict(command=["scripts/self-mutation.sh", "--since", "{base}"]), 120),
    "muter": (dict(command=["scripts/verify-muter-fixtures.sh", "{udid}"], env={"MUTER_REPORTS": f"{REPORTS}/muter"},
                   simulator=True), 40),
    "muter-shared": (dict(command=["scripts/verify-muter-fixtures.sh", "{udid}"],
                          env={"MUTER_REPORTS": f"{REPORTS}/muter-shared", "MUTER_RUN_ARGS": "--shared-process"},
                          simulator=True), 40),
    "compare-reports": (dict(command=None), 1),
    "reuse": (dict(command=["scripts/verify-reuse.sh", "{udid}"], simulator=True, xcodegen=True), 30),
    "swiftpm-runner": (dict(command=["scripts/verify-swiftpm-runner.sh"]), 15),
    "agent-report": (dict(command=["scripts/verify-agent-report.sh"]), 5),
    "time-limit": (dict(command=["scripts/verify-time-limit.sh"]), 15),
    "impact": (dict(command=["scripts/verify-impact.sh"]), 10),
    "test-scope": (dict(command=["scripts/verify-test-scope.sh"]), 5),
    "ios-test-scope": (dict(command=["scripts/verify-ios-test-scope.sh", "{udid}"], simulator=True, xcodegen=True), 20),
    "retry-unresolved": (dict(command=["scripts/verify-retry-unresolved.sh"]), 5),
    "init": (dict(command=["scripts/verify-init.sh"]), 10),
    "init-fixture": (dict(command=None, simulator=True, xcodegen=True), 20),
    "action": (dict(command=["scripts/verify-action.sh"]), 10),
    "release": (dict(command=["scripts/make-release.sh"]), 15),
}
# Checks it runs on a Mac only, for scripts/verify-pr.py --run: not for checks.yml (regressions.yml runs them there)
MAC_ONLY = {
    "swift-test": dict(command=None, tool=False),
    "regressions": dict(command=["scripts/verify-regressions.sh"]),
}
# swift-test: the commands, one after the other; the second runs only when the first passed. No --filter: the result
# stands for every unit test, as the job unit-tests runs them
SWIFT_TEST_COMMANDS = (["swift", "build"], ["swift", "test"])
SWIFT_TESTING_SUMMARY = re.compile(r"Test run with (\d+) tests? in \d+ suites? (passed|failed)")
XCTEST_SUMMARY = re.compile(r"Executed (\d+) tests?, with (\d+) failures?")
RESULTS = os.path.join(OUT, "results.json")

# self-mutation mutates what changed since --base. When that makes no mutant (no Swift file of Sources/ changed, or
# only lines without mutants: a change of the script itself, a version bump), it runs on this file instead, so that the
# check still runs the tool on its source; its log and result line say so
SELF_MUTATION_FALLBACK = "Sources/MutatorCore/DiffFilter.swift"
# Files of Sources/ without a mutant to look for: the generated texts and the version (NOT_A_VERDICT of
# scripts/checks-for-change.py, which asks for no self-mutation for them)
SELF_MUTATION_NOT_MUTATED = ("Sources/MutatorRunner/AgentGuideText.swift", "Sources/MutatorRunner/AgentSkillText.swift",
                             "Sources/MutatorRunner/ToolInfo.swift")
SELF_MUTATION_OUT = os.path.join(REPO, os.environ.get("SELF_MUTATION_OUT") or os.path.join(".build", "self-mutation"))
SELF_MUTATION_FILES = ("report.json", "report.md", "gaps.json", "selection.json")
# The run on what changed fails when a mutant Survived: a gap of the tool's own tests, or an equivalent mutant that
# `xcmutate accept` records in xcmutate.accepted.json (Accepted). NotReached does not fail it: self-mutation.sh leaves
# out the suites that run the built executable or compile programs, so code that only those reach is NotReached
# there; the result line counts them. The run on SELF_MUTATION_FALLBACK only shows that the tool runs on its source,
# and is not gated on its survivors. Either fails when its result is not that of a whole run of the selection that
# selection.json records (judge_self_mutation).


def read_json(path):
    """The object in a JSON file; None when there is none that can be read."""
    try:
        with open(path, encoding="utf-8") as f:
            value = json.load(f)
        return value if isinstance(value, dict) else None
    except (OSError, ValueError):
        return None


def self_mutation_report(out=None):
    """self-mutation's JSON report, when it can be read and has a list of results."""
    report = read_json(os.path.join(out or SELF_MUTATION_OUT, "report.json"))
    return report if report is not None and isinstance(report.get("results"), list) else None


# The results of a mutant that a test detected (a crash or a hang of the tests counts: a test reached it)
DETECTED_BY_TESTS = ("Killed", "Crash", "Timeout")


def killed_tests(out=None):
    """{stable key: the tests that detected it} of the mutants of self-mutation's report that tests detected (an empty
    list when the report names none), or None without a report."""
    report = self_mutation_report(out)
    if report is None:
        return None
    return {r["mutant"]["key"]: [t for t in r.get("killedBy") or [] if isinstance(t, str)]
            for r in report["results"] if isinstance(r, dict) and r.get("status") in DETECTED_BY_TESTS
            and isinstance(r.get("mutant"), dict) and isinstance(r["mutant"].get("key"), str)}


def survived_keys(out=None):
    """The stable keys of the Survived mutants of self-mutation's report, in its order (empty without a report)."""
    report = self_mutation_report(out) or {"results": []}
    return [r["mutant"]["key"] for r in report["results"] if isinstance(r, dict) and r.get("status") == "Survived"
            and isinstance(r.get("mutant"), dict) and isinstance(r["mutant"].get("key"), str)]


def not_reached_keys(out=None):
    """The stable keys of the NotReached mutants of self-mutation's report, or None without a report: a test that a
    pull request adds after the run may reach them (release-readiness.py, #542)."""
    report = self_mutation_report(out)
    if report is None:
        return None
    return [r["mutant"]["key"] for r in report["results"] if isinstance(r, dict) and r.get("status") == "NotReached"
            and isinstance(r.get("mutant"), dict) and isinstance(r["mutant"].get("key"), str)]


def survived_lines(out=None):
    """{stable key: [file, first line, last line]} of the Survived mutants of self-mutation's report: a run at the
    candidate since a merged pull request's merge base also mutates the lines of later pull requests, and
    release-readiness.py leaves to them the survivors on their lines (#435)."""
    report = self_mutation_report(out) or {"results": []}
    spans = {}
    for r in report["results"]:
        mutant = r.get("mutant") if isinstance(r, dict) else None
        if isinstance(mutant, dict) and r.get("status") == "Survived" and isinstance(mutant.get("key"), str):
            first, last = (mutant.get(k) if isinstance(mutant.get(k), dict) else {} for k in ("start", "end"))
            if isinstance(mutant.get("file"), str) and isinstance(first.get("line"), int) and isinstance(last.get("line"), int):
                spans[mutant["key"]] = [mutant["file"], first["line"], last["line"]]
    return spans


def nothing_to_mutate(out=None):
    """Whether self-mutation's report is that of a whole run that found no mutant in its files (and could mutate all
    of them): then the check goes on to SELF_MUTATION_FALLBACK."""
    report = self_mutation_report(out)
    return (report is not None and not report["results"] and not report.get("pendingKeys")
            and not report.get("interrupted") and not report.get("skippedFiles"))


def swift_sources_changed(since, head=None):
    """Whether code of a Swift file of Sources/ (but SELF_MUTATION_NOT_MUTATED) changed since `since`: up to `head`,
    or in the checkout (uncommitted changes and new files too, as --since takes them) without one. Changes of comments
    and shown text alone do not count, as scripts/checks-for-change.py reads them."""
    def swift(path):
        return path.endswith(".swift") and path not in SELF_MUTATION_NOT_MUTATED
    if not head:
        new = subprocess.run(["git", "-C", REPO, "ls-files", "--others", "--exclude-standard", "--", "Sources"],
                             capture_output=True, text=True).stdout.split("\n")
        if any(swift(path) for path in new):
            return True
    diff = subprocess.run(["git", "-C", REPO, "diff", "--no-color", "--no-ext-diff", since] + ([head] if head else [])
                          + ["--", "Sources"], capture_output=True, text=True).stdout
    if not diff.strip():
        return False
    try:
        changes = checks_for_change().changes_by_file(diff)
    except ValueError:
        return True   # a diff that cannot be read: taken as a change of code
    return any(swift(path) and blocks and not checks_for_change().changed_code(blocks)[0]
               for path, blocks in changes.items())


_CHECKS_FOR_CHANGE = []


def checks_for_change():
    """scripts/checks-for-change.py as a module (its reading of a diff), loaded once."""
    if not _CHECKS_FOR_CHANGE:
        import importlib.util
        spec = importlib.util.spec_from_file_location("checks_for_change",
                                                      os.path.join(REPO, "scripts", "checks-for-change.py"))
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        _CHECKS_FOR_CHANGE.append(module)
    return _CHECKS_FOR_CHANGE[0]


def mutants_in_report(out=None):
    """The number of mutants in self-mutation's report, run or not; None when there is no report that can be read."""
    report = self_mutation_report(out)
    if report is None:
        return None
    return len(report["results"]) + len(report.get("pendingKeys") or [])


def result_counts(results):
    """A line with the count of each kind of result (`12 mutants: 9 Killed, 2 Survived, 1 NotReached`)."""
    counts = {}
    for result in results:
        status = result.get("status", "?") if isinstance(result, dict) else "?"
        counts[status] = counts.get(status, 0) + 1
    order = ["Killed", "Crash", "Timeout", "Survived", "NotReached", "Accepted", "CompileError", "NotActivated",
             "RunnerError"]
    kinds = sorted(counts, key=lambda k: (order.index(k) if k in order else len(order), k))
    return f"{len(results)} mutants" + (": " + ", ".join(f"{counts[k]} {k}" for k in kinds) if kinds else "")


def git_head():
    return subprocess.run(["git", "-C", REPO, "rev-parse", "HEAD"], capture_output=True, text=True).stdout.strip()


def worktree_clean(untracked=True):
    """Whether the checkout has no uncommitted change (and, with `untracked`, no untracked file that is not ignored);
    False when git cannot tell."""
    done = subprocess.run(["git", "-C", REPO, "status", "--porcelain",
                           "--untracked-files=" + ("normal" if untracked else "no")],
                          capture_output=True, text=True)
    return done.returncode == 0 and not done.stdout.strip()


def record_result(path, entry):
    """Writes `entry` into the results file at `path` (verify-pr.py --local reads it), replacing an earlier entry for
    the same check and commit. A file that cannot be read as such is replaced: it holds no result of this run."""
    data = read_json(path) or {}
    kept = [e for e in data.get("results") or [] if isinstance(e, dict)
            and (e.get("check"), e.get("commit")) != (entry["check"], entry["commit"])]
    os.makedirs(os.path.dirname(path) or ".", exist_ok=True)
    temporary = f"{path}.{os.getpid()}.new"
    with open(temporary, "w", encoding="utf-8") as f:
        json.dump({"results": kept + [entry]}, f, indent=1)
        f.write("\n")
    os.replace(temporary, path)


def fallback_note(base):
    """The note of the check's run on SELF_MUTATION_FALLBACK (its selection.json records it)."""
    return (f"self-mutation: no mutant in what changed since {base}; ran on {SELF_MUTATION_FALLBACK} instead, which"
            " only shows that the tool runs on its source")


def self_mutation_runner(arguments):
    """The value of --runner among self-mutation.sh's arguments (`--runner X` or `--runner=X`); xcodebuild without."""
    runner = "xcodebuild"
    for previous, word in zip([None] + list(arguments or []), arguments or []):
        if isinstance(word, str) and word.startswith("--runner="):
            runner = word[len("--runner="):]
        elif previous == "--runner":
            runner = word
    return runner


def judge_self_mutation(out=None, head=None):
    """(status, result line) of the self-mutation run whose reports and selection.json are in `out`. It passes only
    for a whole run of the recorded selection at HEAD (or at `head`, the commit that scripts/release-readiness.py
    judges it for) that ended with exit 0 and, unless the record has a note (the run on SELF_MUTATION_FALLBACK),
    without a Survived. A run cut short (interrupted, a time limit, mutants not run) is not a finished check, whatever
    its exit code: the line says how far it got and how to continue it."""
    out = out or SELF_MUTATION_OUT
    where = os.path.relpath(out, REPO) if out.startswith(REPO + os.sep) else out
    record = read_json(os.path.join(out, "selection.json"))
    if record is None:
        return 1, f"self-mutation: no {where}/selection.json, so no record of what the run was given"
    note = record.get("note")
    prefix = note or "self-mutation"
    if self_mutation_runner(record.get("arguments")) == "swiftpm":
        # Without the tests that run only on macOS and the reach of the tests, such a run decides only Killed
        # (CONTRIBUTING.md); its Survived and the rest are left to a run on macOS
        return 1, (f"{prefix}: a run with --runner swiftpm is not this check; scripts/self-mutation-linux.py classify"
                   " says what it decides")
    exit_status = record.get("exitStatus")
    ended = (" (the run has not ended, or was stopped before it could record its exit status)" if exit_status is None
             else f" (xcmutate run ended with exit {exit_status}; see the log)" if exit_status != 0 else "")
    report = self_mutation_report(out)
    if report is None:
        # A failed build or baseline leaves no report: the log's last line says why
        return 1, f"{prefix}: no report at {where}/report.json{ended}"
    head = head or git_head()
    if record.get("head") != head:
        return 1, (f"{prefix}: the recorded run was made at {str(record.get('head'))[:12]}, not at HEAD"
                   f" {head[:12]}; run it again")
    made_at = (report.get("commit") or {}).get("sha") if isinstance(report.get("commit"), dict) else None
    if made_at != head:
        return 1, f"{prefix}: {where}/report.json was made at {str(made_at)[:12]}, not at HEAD {head[:12]}; run it again"
    skipped = report.get("skippedFiles") or {}
    if skipped:
        # The tool could not mutate these files (it names the reason): what they changed was not checked
        return 1, f"{prefix}: files not mutated: {', '.join(sorted(skipped))}; see the log{ended}"
    results = report["results"]
    counts = result_counts(results)
    pending = report.get("pendingKeys") or []
    # The check for state left by earlier runs was stopped (`stoppedCheck`), or the run that --resume continued had
    # one that cannot be repeated (`checksNotRepeated`): every mutant may have a result, but not a finished check, and
    # --resume cannot complete it (#474)
    unchecked = report.get("stoppedCheck") or report.get("checksNotRepeated")
    if unchecked and not pending:
        return 1, (f"{prefix}: INCOMPLETE, every mutant has a result but the check for state left by earlier runs"
                   f" did not finish ({'stopped in ' + str(report.get('stoppedCheck')) if report.get('stoppedCheck') else 'not repeated after --resume'}):"
                   f" {counts}{ended}; not a finished check: run it again without --resume")
    cut = [reason for reason, present in [
        ("interrupted", report.get("interrupted")),
        ("the time limit was reached", report.get("timeLimitReached")),
        ("stopped when the gate was decided", report.get("gateDecidedEarly")),
        ("a sample (--max-mutants)", report.get("sampling")),
        ("one shard (--shard), not merged", report.get("shard")),
    ] if present]
    if cut or pending:
        partial = (f"{prefix}: INCOMPLETE, {len(results)} of {len(results) + len(pending)} mutants have a result"
                   f" ({', '.join(cut) or 'mutants not run'}): {counts}{ended}; not a finished check")
        if report.get("sampling") or report.get("shard"):
            return 1, partial + ": run it again without --max-mutants and --shard"
        return 1, partial + (": continue it with scripts/run-checks.py --resume self-mutation, or"
                             " scripts/self-mutation.sh --resume")
    if not results:
        since = record.get("since")
        since_commit = record.get("sinceCommit")
        arguments = record.get("arguments") or []
        # Only the check's whole run (`--since <commit>` and nothing else): files or options next to it narrow it
        if (record.get("checkBase") and since_commit and not note and exit_status == 0
                and len(arguments) == 2 and arguments[0] == "--since" and not record.get("mergedParts")
                and swift_sources_changed(since_commit, None if head == git_head() else head)):
            # Swift code of Sources/ changed (lines removed, a declaration, a text), and none of its lines has a
            # mutant: the change has nothing to mutate, which is its check (not the fallback file's run)
            return 0, f"self-mutation: no mutant in the lines of Sources/ that changed since {since_commit[:12]}"
        if since and not record.get("checkBase") and not note and exit_status == 0:
            # A part of a run split by file by hand: none of its files changed a line with a mutant since `since`
            return 0, f"self-mutation: no mutant in what these files changed since {since}; nothing to judge"
        return 1, f"{prefix}: no mutant: the run did not mutate anything{ended}"
    if exit_status != 0:
        return 1, f"{prefix}: {counts}{ended}"
    if note is None and any(isinstance(r, dict) and r.get("status") == "Survived" for r in results):
        return 1, f"self-mutation: {counts} {SURVIVED_NOTE}"
    return 0, f"{prefix}: {counts}"


def self_mutation_in_use():
    """Whether a self-mutation.sh holds the lock of SELF_MUTATION_OUT (its flock on .lock)."""
    try:
        descriptor = os.open(os.path.join(SELF_MUTATION_OUT, ".lock"), os.O_RDONLY)
    except OSError:
        return False
    try:
        fcntl.flock(descriptor, fcntl.LOCK_EX | fcntl.LOCK_NB)
        return False
    except OSError:
        return True
    finally:
        os.close(descriptor)


def keep_self_mutation_reports():
    """Copies self-mutation's reports into the reports of the checks, which checks.yml keeps as an artifact."""
    target = os.path.join(REPORTS, "self-mutation")
    os.makedirs(target, exist_ok=True)
    for name in SELF_MUTATION_FILES:
        path = os.path.join(SELF_MUTATION_OUT, name)
        if os.path.exists(path):
            shutil.copy2(path, target)


# The commit that the last run_self_mutation compared with (--since of the run on what changed), for results.json
LAST_SINCE = None

# Ends the line of a whole run on what changed that ended with exit 0 and failed only because mutants Survived
SURVIVED_NOTE = ("(Survived: add a test, accept an equivalent mutant, or explain it in the pull request: its stable"
                 " key, then \"Reason:\" and why; see reports/self-mutation/report.md)")


# The judged line of a self-mutation that run_self_mutation refused before anything ran (empty: the log's line is shown)
REFUSED = ""


def run_self_mutation(base, env, log, resume=False):
    """(status, result line or None). Fails without running when the base cannot be read, or contains HEAD while
    Sources/ has no uncommitted change (a run on main without the previous release's tag as base would mutate nothing
    of the release). With `resume`, continues the run that selection.json records instead (self-mutation.sh --resume)."""
    global LAST_SINCE
    LAST_SINCE = None
    def refuse(message):
        """Nothing ran: the judged line is REFUSED (the log has the message), and results.jsonl records nothing."""
        with open(log, "w") as f:
            f.write(message + "\n")
        return 1, REFUSED

    report_path = os.path.join(SELF_MUTATION_OUT, "report.json")
    selection_path = os.path.join(SELF_MUTATION_OUT, "selection.json")

    def stamp(path=report_path):
        try:
            st = os.stat(path)
            return st.st_ino, st.st_mtime_ns, st.st_size
        except OSError:
            return None

    report_before = None   # the report as it was before the last run of the script
    selection_before = None   # and selection.json, which self-mutation.sh writes once it starts or continues a run

    def run(command, run_env):
        nonlocal report_before, selection_before
        report_before = stamp()
        selection_before = stamp(selection_path)
        return run_logged("self-mutation", command, run_env, log, True)

    def result(status):
        """The judgement of the reports; a failure of the script itself (a refused --resume) fails it too."""
        if status != 0 and (stamp() is None or stamp() == report_before):
            # The script or the tool stopped before writing a report (a failed build or baseline, the lock of another
            # run, a refused --resume): the log's last line says why, and the reports left there are not this run's.
            # When selection.json is unchanged too, self-mutation.sh refused before a run began (the lock, a refused
            # --resume, usage): nothing ran
            return status, (REFUSED if stamp(selection_path) == selection_before else None)
        keep_self_mutation_reports()
        judged, line = judge_self_mutation()
        if status != 0:
            # Also after a failed judgement: the line then no longer ends with SURVIVED_NOTE, so that a run whose
            # script failed is never taken for one that failed on its survivors alone
            return judged or status, f"{line} (scripts/self-mutation.sh ended with exit {status}; see the log)"
        return judged, line

    record = read_json(os.path.join(SELF_MUTATION_OUT, "selection.json")) or {}
    if resume:
        # Only a run of this check, on the base it was started with: not one made by hand, nor one on another base
        recorded = record.get("checkBase")
        if recorded is None or (base is not None and recorded != base):
            return refuse(f"self-mutation: the run to continue was not started by this check"
                          f"{f' with --base {base}' if base else ''} (its record names base {recorded or 'none'});"
                          " run it without --resume")
        base = recorded
        # The commit of --since of the run on what changed (none for the run on the fallback file, which has no
        # --since; its note decides)
        LAST_SINCE = record.get("sinceCommit") or (subprocess.run(
            ["git", "-C", REPO, "merge-base", base, "HEAD"], capture_output=True, text=True).stdout.strip() or None)
        env = {**env, "SELF_MUTATION_CHECK_BASE": base}
        status = run(["scripts/self-mutation.sh", "--resume"], env)
        # The run on the fallback file (its record has the note) is judged as it is; the run on what changed goes on
        # to the fallback file as a new run would, when it found no mutant
        if record.get("note") or status != 0 or not nothing_to_mutate() or (
                LAST_SINCE and swift_sources_changed(LAST_SINCE)):
            return result(status)
    else:
        base = base or "origin/main"
        if subprocess.run(["git", "-C", REPO, "rev-parse", "--verify", "--quiet", f"{base}^{{commit}}"],
                          capture_output=True).returncode != 0:
            return refuse(f"self-mutation: no commit {base} to compare with (--base)")
        # --since also takes uncommitted changes: refuse only when there are none in Sources/ either
        uncommitted = subprocess.run(["git", "-C", REPO, "status", "--porcelain", "--", "Sources"], capture_output=True,
                                     text=True).stdout.strip()
        if not uncommitted and subprocess.run(["git", "-C", REPO, "merge-base", "--is-ancestor", "HEAD", base]).returncode == 0:
            return refuse(f"self-mutation: {base} already contains HEAD, so nothing changed since it; before a release,"
                          " give the previous release's tag (--base, or base of checks.yml)")
        # The lines that HEAD changed since it left the base. A branch (origin/main, the base of a pull request) moves
        # on: --since its merge base with HEAD, not the branch itself, whose own later changes would be mutated too.
        # A tag (the previous release) or a commit is given as it is, so that results.jsonl's baseCommit is the
        # commit compared with (scripts/release-readiness.py compares it with the tag's): HEAD must contain it, as
        # neither it (its own side would be mutated too) nor the merge base would be the diff it names.
        branch = any(subprocess.run(["git", "-C", REPO, "rev-parse", "--verify", "--quiet", f"refs/{kind}/{base}"],
                                    capture_output=True).returncode == 0 for kind in ("heads", "remotes"))
        if branch:
            since = subprocess.run(["git", "-C", REPO, "merge-base", base, "HEAD"], capture_output=True,
                                   text=True).stdout.strip()
            if not since:
                return refuse(f"self-mutation: no merge base of {base} and HEAD (--base)")
        elif subprocess.run(["git", "-C", REPO, "merge-base", "--is-ancestor", base, "HEAD"]).returncode != 0:
            return refuse(f"self-mutation: {base} is not in the history of HEAD; give --base a commit of it, or the"
                          " branch to compare with")
        else:
            since = base
        LAST_SINCE = subprocess.run(["git", "-C", REPO, "rev-parse", f"{since}^{{commit}}"], capture_output=True,
                                    text=True).stdout.strip() or None
        # self-mutation.sh removes the reports of an earlier run once it holds the lock of the directory
        env = {**env, "SELF_MUTATION_CHECK_BASE": base}
        status = run(["scripts/self-mutation.sh", "--since", since], env)
        # No mutant in what changed: when Swift code of Sources/ changed, that is the check's result; otherwise (a
        # change of the scripts) the run on the fallback file shows that the tool still runs on its source
        if status != 0 or not nothing_to_mutate() or swift_sources_changed(since):
            return result(status)
    note = fallback_note(base)
    first = log + ".since"
    os.replace(log, first)
    status = run(["scripts/self-mutation.sh", SELF_MUTATION_FALLBACK], {**env, "SELF_MUTATION_NOTE": note})
    with open(log, "a") as f, open(first) as since_log:
        f.write(f"\n{note}\n== the run with --since {base}:\n{since_log.read()}")
    os.remove(first)
    if status == 0 and not mutants_in_report():
        keep_self_mutation_reports()
        return 1, f"self-mutation: no mutant in {SELF_MUTATION_FALLBACK} either"
    return result(status)


# A job of .github/workflows/checks.yml stops after JOB_TIMEOUT_MINUTES; the checkout, Xcode, XcodeGen, the build of
# the tool and the simulator take some of them, so a group fits when its estimate is at most FIT_MINUTES.
# `--plan auto` takes the fewest jobs, up to MAX_JOBS, whose longest group is within CLOSE_MINUTES of the shortest:
# macOS jobs of an account run at most five at a time, shared with every pull request, and a job more often waits
# for a runner longer than the few minutes it would save.
JOB_TIMEOUT_MINUTES = 350
FIT_MINUTES = 300
CLOSE_MINUTES = 15
MAX_JOBS = 3

# Pairs that compare-reports compares: (one process per mutant, --shared-process); they stay in one job
PAIRS = [("fixture-one-process", "fixture"), ("fixture-units", "fixture-units-shared"), ("muter", "muter-shared")]


def plan(jobs, names, minutes=None):
    """Groups of checks, at most `jobs`, each with about the same minutes. The two checks of a pair, and
    compare-reports with them, stay in one group. `minutes` replaces the estimates of CHECKS for the checks it names."""
    estimate = {n: CHECKS[n][1] for n in CHECKS} | (minutes or {})
    units_of_work = []
    left = [n for n in names if n != "compare-reports"]
    for a, b in PAIRS:
        if a in left and b in left:
            left.remove(a)
            left.remove(b)
            group = [a, b] + (["compare-reports"] if "compare-reports" in names else [])
            units_of_work.append(group)
    units_of_work += [[n] for n in left]
    if "compare-reports" in names and not any("compare-reports" in u for u in units_of_work):
        units_of_work.append(["compare-reports"])
    units_of_work.sort(key=lambda u: -sum(estimate[n] for n in u))
    groups = [[] for _ in range(max(1, min(jobs, len(units_of_work))))]
    for u in units_of_work:
        min(groups, key=lambda g: sum(estimate[n] for n in g)).extend(u)
    order = list(CHECKS)
    result = []
    for g in groups:
        g[:] = sorted(set(g), key=order.index)   # compare-reports once, after the pairs
        result.append({"checks": " ".join(g),
                       "label": ", ".join(g) if len(", ".join(g)) <= 60 else f"{g[0]} and {len(g) - 1} more",
                       "xcodegen": any(CHECKS[n][0].get("xcodegen") for n in g),
                       "minutes": sum(estimate[n] for n in g)})
    planned = {n for g in result for n in g["checks"].split()}
    assert planned == set(names), f"the plan lost {sorted(set(names) - planned)}"
    return result


def longest(groups):
    return max(g["minutes"] for g in groups)


def choose_jobs(names, minutes=None):
    """The number of jobs for `--plan auto`, the plans of 1 to MAX_JOBS jobs (fewer when there are fewer units of
    work to spread) and the reason for the choice. It takes the fewest jobs whose longest group is within CLOSE_MINUTES
    of the shortest longest group among the plans whose groups all fit (FIT_MINUTES); when none fits, among all."""
    candidates = {}
    for jobs in range(1, MAX_JOBS + 1):
        groups = plan(jobs, names, minutes)
        if len(groups) < jobs:
            break   # no more to spread
        candidates[jobs] = groups
    fitting = [n for n in candidates if longest(candidates[n]) <= FIT_MINUTES]
    pool = fitting or list(candidates)
    best = min(pool, key=lambda n: (longest(candidates[n]), n))
    chosen = min(n for n in pool if longest(candidates[n]) <= longest(candidates[best]) + CLOSE_MINUTES)
    if len(candidates) == 1:
        reason = "the checks cannot be spread over more jobs (a pair and compare-reports stay together)"
    elif chosen == best:
        reason = (f"no plan with fewer jobs comes within {CLOSE_MINUTES} min of its {longest(candidates[best])} min"
                  if chosen > 1 else f"more jobs would not save more than {CLOSE_MINUTES} min")
    else:
        more = best - chosen
        reason = (f"within {CLOSE_MINUTES} min of the shortest, {longest(candidates[best])} min with {best} jobs, "
                  f"which would take {more} more macOS runner{'s' if more > 1 else ''}")
    if not fitting:
        reason += f"; no plan fits {FIT_MINUTES} min, so the shortest was taken"
    return chosen, candidates, reason


def describe_plan(groups, candidates, reason, given, minutes=None):
    """Lines that say why the plan has its jobs and what each runs, with warnings for a group that may not end within
    the time limit of its job."""
    warn = "::warning::" if os.environ.get("GITHUB_ACTIONS") == "true" else "warning: "
    estimate = {n: CHECKS[n][1] for n in CHECKS} | (minutes or {})
    lines = ["plan: the longest job takes about " + "; ".join(
        f"{longest(g)} min with {n} job{'s' if n > 1 else ''}" for n, g in candidates.items())
        + " (estimates of the checks alone; the wait for a runner and the setup come on top)"]
    jobs = len(groups)
    if given is None:
        lines.append(f"plan: {jobs} job{'s' if jobs > 1 else ''}: {reason}")
    else:
        lines.append(f"plan: {jobs} job{'s' if jobs > 1 else ''}, as given" + (f" ({given} asked for)" if given != jobs else ""))
    for i, g in enumerate(groups):
        lines.append(f"job {i + 1}: {g['checks']} (about {g['minutes']} min)")
    for i, g in enumerate(groups):
        if g["minutes"] <= FIT_MINUTES:
            continue
        message = (f"job {i + 1} needs about {g['minutes']} min, more than the {FIT_MINUTES} that leave room for its "
                   f"setup in the {JOB_TIMEOUT_MINUTES} min of a job")
        alone = [n for n in g["checks"].split() if estimate[n] > FIT_MINUTES]
        if alone:
            message += (f": {', '.join(alone)} alone is estimated above that; leave it out and run it on a Mac, or in"
                        " parts (docs/development/releasing.md)")
        elif given is not None and any(longest(c) <= FIT_MINUTES for c in candidates.values()):
            message += ": run again with jobs auto"
        else:
            message += f": even {max(candidates)} jobs do not fit; leave the longest checks out and run them on a Mac"
        lines.append(warn + message)
    return lines


def last_result_line(log):
    """The last line that reads like a result, or else the last line."""
    try:
        with open(log, encoding="utf-8", errors="replace") as f:
            lines = [l.rstrip() for l in f if l.strip()]
    except OSError:
        return ""
    keys = ("passed", "matched", "FAILED", "failed", "finished with status", "error:")
    for line in reversed(lines[-80:]):
        if any(k in line for k in keys):
            return line.strip()[:200]
    return lines[-1].strip()[:200] if lines else ""


def run_logged(name, command, env, log, wait_when_interrupted=False):
    """The exit status of `command`, its output in `log`. With `wait_when_interrupted`, the first Ctrl-C does not kill
    it: it got the signal too and is waited for until it has stopped on its own (self-mutation.sh records how its run
    ended, so that --resume can continue it); a second Ctrl-C stops waiting. KeyboardInterrupt is raised again after."""
    with open(log, "w") as f:
        f.write(f"$ {' '.join(shlex.quote(c) for c in command)}\n")
        f.flush()
        if not wait_when_interrupted:
            return subprocess.run(command, cwd=REPO, env=env, stdout=f, stderr=subprocess.STDOUT).returncode
        process = subprocess.Popen(command, cwd=REPO, env=env, stdout=f, stderr=subprocess.STDOUT)
        try:
            return process.wait()
        except KeyboardInterrupt:
            print(f"run-checks: waiting for {name} to stop and record how its run ended; Ctrl-C again to stop"
                  " waiting", file=sys.stderr, flush=True)
            process.wait()
            raise


def run_swift_test(env, log):
    """The exit status of `swift build` and then, when it passed, `swift test`, both in `log`: the first that fails
    decides. Ctrl-C raises KeyboardInterrupt (the command running then is stopped)."""
    with open(log, "w") as f:
        for command in SWIFT_TEST_COMMANDS:
            f.write(f"$ {' '.join(command)}\n")
            f.flush()
            status = subprocess.run(command, cwd=REPO, env=env, stdout=f, stderr=subprocess.STDOUT).returncode
            if status != 0:
                f.write(f"run-checks: swift-test: `{' '.join(command)}` failed (exit {status})\n")
                return status
    return 0


def swift_test_summary(log):
    """(the number of tests that ran, the line of result) of a log of run_swift_test. The number adds the summary of
    Swift Testing (`Test run with N tests in M suites passed`) and XCTest's last `Executed N tests` (its total); None
    when neither is in the log (the build failed, or the run was stopped before it ended)."""
    try:
        with open(log, encoding="utf-8", errors="replace") as f:
            lines = [l.strip() for l in f if l.strip()]
    except OSError:
        return None, ""
    testing = next((l for l in reversed(lines) if SWIFT_TESTING_SUMMARY.search(l)), None)
    xctest = next((l for l in reversed(lines) if XCTEST_SUMMARY.search(l)), None)
    if testing is None and xctest is None:
        return None, last_result_line(log)
    in_testing = int(SWIFT_TESTING_SUMMARY.search(testing).group(1)) if testing else 0
    in_xctest = int(XCTEST_SUMMARY.search(xctest).group(1)) if xctest else 0
    # XCTest's line only when it ran tests, or alone: `Executed 0 tests` says nothing next to Swift Testing's
    parts = [testing] if testing else []
    parts += [xctest] if xctest and (in_xctest or not testing) else []
    return in_testing + in_xctest, f"{in_testing + in_xctest} tests: {'; '.join(parts)}"[:200]


def muter_status(name, status):
    """verify-muter-fixtures.sh ends with exit 0 whatever happened: a project that ended with another exit code than
    expected is a line with UNEXPECTED in its summary, and the examples a line "examples: exit <n>"."""
    summary = os.path.join(REPORTS, name, "summary.txt")
    if status != 0:
        return status, None
    try:
        with open(summary, encoding="utf-8") as f:
            lines = f.read().splitlines()
    except OSError:
        return 1, "no summary.txt"
    bad = [l for l in lines if "UNEXPECTED" in l or (l.startswith("examples: exit ") and not l.startswith("examples: exit 0 "))]
    if bad:
        return 1, bad[0][:200]
    return 0, f"{len(lines)} summary lines, none UNEXPECTED (regression snapshots: see {name}/summary.txt)"


def read_run_report(path):
    """None if `path` is a JSON report of xcmutate run (compare-reports.py reads its results), else why it is not."""
    try:
        with open(path, encoding="utf-8") as f:
            report = json.load(f)
    except FileNotFoundError:
        return "missing"
    except OSError as error:
        return f"unreadable ({error.strerror or error})"
    except ValueError as error:
        return f"unreadable (not JSON: {error})"
    if not isinstance(report, dict) or not isinstance(report.get("results"), list):
        return "malformed (not a report of xcmutate run: no list of results)"
    return None


MUTER_SCRIPT = os.path.join(REPO, "scripts", "verify-muter-fixtures.sh")
BASELINE_FAILED = 6   # ExitCodes.baselineFailed: the run stops before any mutant and writes no report
MUTER_MODES = {"muter": "one process per mutant", "muter-shared": "--shared-process"}


def muter_cases(script=MUTER_SCRIPT):
    """The reports that verify-muter-fixtures.sh writes, read from the script itself: (case, expected exit or None,
    optional). A case is `run_project <case> <exit>` or a literal `--json-output "$REPORTS/<case>.json"`; it is
    optional when the script can skip it (a line `note "<case>: skipped`). Its other JSON files (examples.json,
    <case>-compare.json) are not reports of xcmutate run."""
    with open(script, encoding="utf-8") as f:
        text = f.read()
    cases = {}
    for name, code in re.findall(r"^\s*run_project\s+([\w.-]+)\s+(\d+)\b", text, re.MULTILINE):
        cases.setdefault(name, int(code))
    for name in re.findall(r'--json-output\s+"\$REPORTS/([\w.-]+)\.json"', text):
        cases.setdefault(name, None)
    skippable = set(re.findall(r'note\s+"([\w.-]+): skipped', text))
    return [(name, code, name in skippable) for name, code in cases.items()]


def muter_summary(reports, side):
    """The lines of a side's summary.txt by case: {case: line}, or None when it cannot be read."""
    try:
        with open(os.path.join(reports, side, "summary.txt"), encoding="utf-8") as f:
            lines = f.read().splitlines()
    except (OSError, ValueError):   # ValueError: not UTF-8
        return None
    return {m.group(1): line for line in lines if (m := re.match(r"([\w.-]+): ", line))}


def muter_pairs(reports, script=MUTER_SCRIPT):
    """The pairs of Muter's reports to compare and the problems that stop the comparison: (pairs, problems, notes).
    Every case that the script schedules must have a report on both sides, unless both summaries say that it was
    skipped or it is expected to fail its baseline."""
    cases = muter_cases(script)
    if not cases:
        return [], [f"no case found in {os.path.relpath(script, REPO)} (did its run_project lines change?)"], []
    summaries = {side: muter_summary(reports, side) for side in MUTER_MODES}
    pairs, problems, notes = [], [], []
    for side, summary in summaries.items():
        if summary is None:
            problems.append(f"{side}/summary.txt ({MUTER_MODES[side]}): missing or unreadable")
    for name, code, optional in cases:
        skipped = {side: optional and summary is not None and summary.get(name, "").startswith(f"{name}: skipped")
                   for side, summary in summaries.items()}
        if all(skipped.values()):
            notes.append(f"{name}: skipped on both sides ({summaries['muter'][name][len(name) + 2:]})")
            continue
        if code == BASELINE_FAILED:
            notes.append(f"{name}: no report expected (its tests fail without any mutant, exit {code})")
            continue
        found = []
        for side, mode in MUTER_MODES.items():
            path = os.path.join(reports, side, f"{name}.json")
            if skipped[side]:
                problems.append(f"{side}/{name}.json ({mode}): skipped there but run on the other side")
            elif (why := read_run_report(path)) is not None:
                problems.append(f"{side}/{name}.json ({mode}): {why}")
            else:
                found.append(path)
        if len(found) == 2:
            pairs.append(tuple(found))
    return pairs, problems, notes


def compare_reports(log, ran, reports=REPORTS, script=MUTER_SCRIPT):
    """compare-reports.py on each pair whose two checks this invocation ran (`ran`). Both reports of such a pair must
    be there and readable: a missing, unreadable or malformed one fails, with the case, the mode and the reason."""
    found, status, allowed = 0, 0, 0
    problems = []
    with open(log, "w") as f:
        def compare(a, b, *options):
            nonlocal found, status, allowed
            found += 1
            f.write(f"== {os.path.relpath(a, reports)} vs {os.path.relpath(b, reports)}\n")
            done = subprocess.run([sys.executable, os.path.join(REPO, "scripts", "compare-reports.py"), *options, a, b],
                                  cwd=REPO, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
            f.write(done.stdout)
            f.flush()
            allowed += done.stdout.count("(allowed: ")
            status = status or done.returncode
        for a, b in [("fixture-one-process", "fixture"), ("fixture-units", "fixture-units-shared")]:
            if a not in ran or b not in ran:
                continue
            paths = {name: os.path.join(reports, f"{name}.json") for name in (a, b)}
            why = {name: read_run_report(path) for name, path in paths.items()}
            problems += [f"{name}.json: {reason}" for name, reason in why.items() if reason is not None]
            if not any(why.values()):
                compare(paths[a], paths[b])
        if "muter" in ran and "muter-shared" in ran:
            pairs, muter_problems, notes = muter_pairs(reports, script)
            problems += muter_problems
            for note in notes:
                f.write(f"compare-reports: {note}\n")
            for pa, pb in pairs:
                # 10 mutants of BonMot and FFCParserCombinator crash with one process per mutant and are Killed by
                # a shared run stopped at an earlier failing test (compare-reports.py --allow-stopped-crash)
                compare(pa, pb, "--allow-stopped-crash")
        for problem in problems:
            f.write(f"compare-reports: {problem}\n")
        if problems:
            f.write(f"compare-reports: {len(problems)} report(s) missing, unreadable or malformed (listed above);"
                    f" {found} pair(s) compared\n")
            return 1
        if found == 0:
            f.write("compare-reports: no pair of reports (run a check of one process per mutant and its"
                    " --shared-process twin first)\n")
            return 1
        same = "all the same" + (f" apart from {allowed} allowed difference(s) of verdict (marked above)"
                                 if allowed else "")
        f.write(f"compare-reports: {found} pair(s), {same if status == 0 else 'DIFFERENT verdicts'}\n")
    return status


def init_fixture(udid, env, log):
    """xcmutate init on a copy of the fixture app with this simulator: it must write xcmutate.yml."""
    work = os.path.join(OUT, "init-fixture")
    shutil.rmtree(work, ignore_errors=True)
    os.makedirs(work)
    archive = work + ".tar"
    # The archive goes to a file first: in a pipe, tar can stop before the archive's trailing padding, and git archive
    # then ends with SIGPIPE, which pipefail reports as a failure (issue #198)
    script = f"""set -euo pipefail
git -C {shlex.quote(REPO)} archive -o {shlex.quote(archive)} HEAD Fixtures/SampleApp
tar -x -f {shlex.quote(archive)} -C {shlex.quote(work)} --strip-components 2
rm -f {shlex.quote(archive)}
cd {shlex.quote(work)}
git init -q -b main && git add -A && git -c user.name=check -c user.email=check@example.invalid commit -qm base
"$XCODEGEN" generate --quiet
"$XCMUTATE_BIN" init --project SampleApp.xcodeproj --scheme SampleApp --destination id={udid} --yes \\
  --prepare "$XCODEGEN generate --quiet"
echo "== xcmutate.yml"; cat xcmutate.yml
echo "init on the fixture app: passed"
"""
    return run_logged("init-fixture", ["/bin/bash", "-c", script], env, log)


def first_line(command):
    """The first line of a command's output, or None when it cannot run."""
    try:
        result = subprocess.run(command, capture_output=True, text=True, timeout=60)
    except (OSError, subprocess.TimeoutExpired):
        return None
    lines = result.stdout.strip().splitlines() if result.returncode == 0 else []
    return lines[0].strip() if lines else None


def run_record(base, names, resume=False):
    """What every line of RELEASE_RESULTS records about this invocation: the commit, whether the tree had changes that
    are not committed, the base of self-mutation and the toolchain (scripts/release-readiness.py reads them). A run
    continued with --resume compares with the base it was started with (its record's checkBase)."""
    recorded = (read_json(os.path.join(SELF_MUTATION_OUT, "selection.json")) or {}).get("checkBase") if resume else None
    given = recorded or base or ("origin/main" if "self-mutation" in names else None)
    base_commit = None
    if given:
        found = subprocess.run(["git", "-C", REPO, "rev-parse", "--verify", "--quiet", f"{given}^{{commit}}"],
                               capture_output=True, text=True)
        base_commit = found.stdout.strip() or None
    head, dirty = tree_state()
    return {"head": head, "dirty": dirty, "base": given,
            "baseCommit": base_commit, "checks": names,
            "toolchain": {"xcode": first_line(["xcodebuild", "-version"]), "swift": first_line(["swift", "--version"])},
            "githubRun": os.environ.get("GITHUB_RUN_ID") or None}


def tree_state(untracked=True):
    """(HEAD, whether the tree has changes that are not committed). With `untracked`, every untracked file that git
    does not ignore counts as well, as for results.json: the tool's copy of the checkout and XcodeGen take them in.
    Without it only tracked files count, for the readings around each check: the checks themselves may leave files
    that git does not ignore."""
    return git_head(), not worktree_clean(untracked)


def write_record(record, name, status, start, minutes, line, before, interrupted=False):
    """Appends the result of one check to RELEASE_RESULTS, one JSON object per line. A check stopped by Ctrl-C is
    recorded as interrupted, not as failed or passed. The tree is read when the invocation began (the tool was built
    then), when the check began (`before`) and now: when HEAD moved or the tree had changes at any of them, the line
    says dirty."""
    when = lambda t: time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(t))
    after = tree_state(untracked=False)
    heads = {record["head"], before[0], after[0]}
    entry = {"check": name, "result": "interrupted" if interrupted else "passed" if status == 0 else "failed",
             "exit": status, "line": line, "minutes": round(minutes), "started": when(start),
             "ended": when(time.time()), **record,
             "dirty": record["dirty"] or before[1] or after[1] or len(heads) > 1}
    if name == "self-mutation":
        # A run continued with --resume may have begun with another tool or on another tree: its record says so
        selection = read_json(os.path.join(SELF_MUTATION_OUT, "selection.json")) or {}
        commit = (self_mutation_report() or {}).get("commit")
        commit = commit if isinstance(commit, dict) else {}
        entry["builtFromHead"] = selection.get("builtFromHead") is True
        entry["dirty"] = entry["dirty"] or bool(commit.get("dirty") or commit.get("configChanged"))
        # The commit that --since was given (a branch's merge base with HEAD), and the survivors of a run that failed
        # on them alone: release-readiness.py counts the run for the lines of a merged pull request, with the
        # survivors that its description explains
        if LAST_SINCE:
            entry["since"] = LAST_SINCE
        if selection.get("note"):
            # The run on the fallback file: none of the lines that changed was mutated
            entry["fallback"] = True
        if entry["result"] == "failed" and (line or "").endswith(SURVIVED_NOTE):
            entry["survived"] = survived_keys()
            entry["survivedLines"] = survived_lines()
        if entry["result"] in ("passed", "failed") and not entry.get("fallback"):
            # The tests that killed each mutant: release-readiness.py runs a mutant again at the candidate when a
            # later commit changed the file of a test that killed it (#435); none without a report
            killed = killed_tests()
            if killed is not None:
                entry["killed"] = killed
            not_reached = not_reached_keys()
            if not_reached is not None:
                entry["notReached"] = not_reached
    os.makedirs(OUT, exist_ok=True)
    with open(RELEASE_RESULTS, "a", encoding="utf-8") as f:
        f.write(json.dumps(entry, sort_keys=True) + "\n")


def main():
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--udid")
    parser.add_argument("--base", help="what self-mutation compares with (default origin/main; with --resume, the base"
                                       " that the run to continue was started with)")
    parser.add_argument("--resume", action="store_true",
                        help="self-mutation: continue the run that was cut short (the selection it recorded)")
    parser.add_argument("--judge-self-mutation", nargs="?", const="", metavar="DIR",
                        help="judge the self-mutation run in DIR (default .build/self-mutation) as the check does")
    parser.add_argument("--list", action="store_true")
    parser.add_argument("--plan", metavar="JOBS", help="a number of jobs, or auto")
    parser.add_argument("--minutes", action="append", default=[], metavar="CHECK=N",
                        help="the estimate of a check for --plan, in minutes")
    parser.add_argument("--results", default=RESULTS, metavar="FILE",
                        help="where to write the results for verify-pr.py --local (default .build/checks/results.json)")
    parser.add_argument("checks", nargs="*")
    args = parser.parse_intermixed_args()
    if args.list:
        print(" ".join(CHECKS))
        return 0
    if args.judge_self_mutation is not None:
        status, line = judge_self_mutation(os.path.abspath(args.judge_self_mutation) if args.judge_self_mutation else None)
        print(line)
        return status
    names = []
    for word in args.checks:
        names += word.replace(",", " ").split()
    unknown = [n for n in names if n not in CHECKS and n not in MAC_ONLY]
    if unknown:
        print(f"run-checks: unknown check(s): {' '.join(unknown)}; known: {' '.join(CHECKS)} {' '.join(MAC_ONLY)}",
              file=sys.stderr)
        return 64
    if not names:
        print("run-checks: no checks given", file=sys.stderr)
        return 64
    mac_only = [n for n in names if n in MAC_ONLY]
    if mac_only and (args.plan is not None or os.environ.get("GITHUB_ACTIONS") == "true"):
        print(f"run-checks: {' '.join(mac_only)} run on a Mac only (on GitHub, with its own workflow)", file=sys.stderr)
        return 64
    if "swift-test" in names and sys.platform != "darwin":
        print("run-checks: swift-test is the evidence of the macOS job unit-tests: run it on a Mac", file=sys.stderr)
        return 64
    # The order of CHECKS (the pairs before compare-reports), then swift-test and the regressions
    names = [n for n in list(CHECKS) + list(MAC_ONLY) if n in names]
    minutes = {}
    for item in args.minutes:
        name, _, value = item.partition("=")
        if name not in CHECKS or not value.isdigit():
            print(f"run-checks: --minutes takes <check>=<minutes>, not {item}", file=sys.stderr)
            return 64
        minutes[name] = int(value)
    if args.resume and "self-mutation" not in names:
        print("run-checks: --resume continues self-mutation; give self-mutation among the checks", file=sys.stderr)
        return 64
    if args.plan is not None:
        if args.plan != "auto" and not (args.plan.isdigit() and int(args.plan) >= 1):
            print(f"run-checks: --plan takes a number of jobs or auto, not {args.plan}", file=sys.stderr)
            return 64
        jobs, candidates, reason = choose_jobs(names, minutes)
        given = None if args.plan == "auto" else int(args.plan)
        groups = candidates[jobs] if given is None else plan(given, names, minutes)
        print("\n".join(describe_plan(groups, candidates, reason, given, minutes)), file=sys.stderr, flush=True)
        print(json.dumps(groups))
        return 0

    # Reports of an earlier invocation must not be compared with those of this one
    for name in names:
        for old in (f"{REPORTS}/{name}.json", f"{REPORTS}/{name}"):
            if os.path.isdir(old):
                shutil.rmtree(old)
            elif os.path.exists(old):
                os.remove(old)
    os.makedirs(REPORTS, exist_ok=True)
    # The commit the results are for, and whether the checkout is that commit alone
    commit = git_head()
    clean_at_start = bool(commit) and worktree_clean()
    if not clean_at_start:
        print("run-checks: the checkout has uncommitted changes or untracked files: its results are recorded as not"
              f" those of {commit[:12] or 'a commit'} (clean: false)", file=sys.stderr, flush=True)
    env = dict(os.environ)
    if "self-mutation" in names and self_mutation_in_use():
        print(f"run-checks: another self-mutation run uses {SELF_MUTATION_OUT}; wait for it to end or stop it",
              file=sys.stderr)
        return 1
    # Read before the build: the tool is built from the tree as it is now (results.jsonl records it)
    record = run_record(args.base, names, args.resume)
    spec_of = lambda name: CHECKS[name][0] if name in CHECKS else MAC_ONLY[name]
    # swift-test builds everything itself: alone, it needs no build of the tool
    if any(spec_of(n).get("tool", True) for n in names):
        print("run-checks: building the tool", flush=True)
        subprocess.run(["swift", "build", "--product", "xcmutate"], cwd=REPO, check=True, stdout=subprocess.DEVNULL)
        binary = os.path.join(OUT, "xcmutate")
        # A new file renamed into place: a run left going (a second Ctrl-C) keeps executing the old one
        shutil.copy2(os.path.join(REPO, ".build", "debug", "xcmutate"), binary + ".new")
        os.replace(binary + ".new", binary)
        env["XCMUTATE_BIN"] = binary
    if not record["dirty"]:
        # The commit the tool was built from, for self-mutation's record (builtFromHead)
        env["SELF_MUTATION_BUILT_FROM"] = record["head"]
    if any(spec_of(n).get("xcodegen") for n in names):
        env["XCODEGEN"] = env.get("XCODEGEN") or shutil.which("xcodegen") or "/opt/homebrew/bin/xcodegen"
        if not os.path.exists(env["XCODEGEN"]):
            print("run-checks: these checks need XcodeGen (set XCODEGEN to its path)", file=sys.stderr)
            return 1

    udid, created = args.udid, False
    if any(spec_of(n).get("simulator") for n in names) and not udid:
        udid = subprocess.run([os.path.join(REPO, "scripts", "temp-simulator.sh"), "get", "--label", "checks",
                               "--pid", str(os.getpid())], check=True, stdout=subprocess.PIPE, text=True).stdout.strip()
        created = True

    summary = os.environ.get("GITHUB_STEP_SUMMARY")
    header = ["| Check | Result | Minutes | Last line of result |", "|---|---|---|---|"]

    def row(name, status, minutes, line):
        return (f"| `{name}` | {'passed' if status == 0 else f'**FAILED** (exit {status})'} | {minutes:.0f} | "
                f"{line.replace('|', '/')} |")

    # On GitHub each row goes to the job summary when its check ends, so that a job stopped by its time limit still
    # shows the checks that finished
    if summary:
        with open(summary, "a") as f:
            f.write("\n".join(header) + "\n")
    results = []
    ran = set()   # checks whose reports this invocation wrote
    stopped = False   # Ctrl-C (or a CI job's SIGINT) during self-mutation: its row is written, then the rest stops
    try:
        for name in names:
            spec = spec_of(name)
            log = os.path.join(OUT, f"{name}.log")
            print(f"run-checks: {name} (log: {os.path.relpath(log, REPO)})", flush=True)
            start = time.time()
            before = tree_state(untracked=False)
            if name == "compare-reports":
                status = compare_reports(log, ran)
            elif name == "init-fixture":
                status = init_fixture(udid, env, log)
            elif name == "swift-test":
                try:
                    status = run_swift_test({**env, **spec.get("env", {})}, log)
                except KeyboardInterrupt:
                    status, stopped = 130, True
            elif name == "self-mutation":
                try:
                    status, judged = run_self_mutation(args.base, {**env, **spec.get("env", {})}, log, args.resume)
                except KeyboardInterrupt:
                    keep_self_mutation_reports()
                    status, judged, stopped = 130, judge_self_mutation()[1], True
            else:
                command = [c.format(udid=udid, base=args.base or "origin/main") for c in spec["command"]]
                status = run_logged(name, command, {**env, **spec.get("env", {})}, log)
            seconds = time.time() - start
            minutes = seconds / 60
            line = last_result_line(log)
            tests = None
            if name == "swift-test":
                tests, line = swift_test_summary(log)
                line = ("interrupted: " if stopped else "") + line
            if name == "self-mutation":
                line = judged or line
            if name in ("muter", "muter-shared"):
                status, judged = muter_status(name, status)
                line = judged or line
            ran.add(name)
            results.append((name, status, minutes, line))
            if name == "swift-test":
                pass   # evidence for a pull request only: the release runs unit-tests on GitHub on its commit
            elif not (name == "self-mutation" and judged is REFUSED):
                # A self-mutation refused before it ran has no result for the release record; a failed build or
                # baseline has
                write_record(record, name, status, start, minutes, line, before, interrupted=stopped)
            # In results.json a refusal is a failure: it replaces an earlier result for the commit, which may have
            # been made with another base (results.json does not record the base)
            # Tracked files only at the end: the checks themselves may leave files that git does not ignore
            clean = clean_at_start and git_head() == commit and worktree_clean(untracked=False)
            result = "interrupted" if stopped else "passed" if status == 0 else "failed"
            entry = {"check": name, "commit": commit, "result": result, "line": line, "clean": clean,
                     "minutes": round(minutes)}
            if name == "swift-test":
                entry.update({"platform": "macOS", "full": True, "tests": tests, "seconds": round(seconds)})
            if name == "self-mutation" and LAST_SINCE:
                # verify-pr.py counts it only for the lines of the pull request: --since where it left its base
                entry["since"] = LAST_SINCE
            if name == "self-mutation" and result == "failed" and line.endswith(SURVIVED_NOTE):
                # It failed on its survivors alone: verify-pr.py counts it as passed when the description of the pull
                # request explains each of them: its stable key, then "Reason:"
                entry["survived"] = survived_keys()
            record_result(args.results, entry)
            if summary:
                with open(summary, "a") as f:
                    f.write(row(name, status, minutes, line) + "\n")
            print(f"run-checks: {name}: {'passed' if status == 0 else f'FAILED (exit {status})'}, "
                  f"{minutes:.0f} min: {line}", flush=True)
            if stopped:
                raise KeyboardInterrupt
    finally:
        if created:
            subprocess.run([os.path.join(REPO, "scripts", "temp-simulator.sh"), "put", udid])

    print("\n" + "\n".join(header + [row(*r) for r in results]))
    return 1 if any(status != 0 for _, status, _, _ in results) else 0


if __name__ == "__main__":
    sys.exit(main())
