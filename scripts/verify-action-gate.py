#!/usr/bin/env python3
"""Checks the input fail-on-lost of the GitHub Action (action.yml) without building or running anything: the decisions of
action/compare-tests.py, action/comparison-gate.sh, action/result.sh and action/comment.sh for each kind of
comparison, in seconds. `swift test` runs it (ActionGateTests).

The scripts of action/ are copied into a temporary directory next to a stand-in run.sh, which writes the report and
the exit code that a case asks for, and a stand-in `xcmutate` (test-scope and compare) and `gh` on PATH. A git
repository holds a base branch and a pull request of tests only (or one that also changes production code). Each
case runs compare-tests.py as run.sh would start it, then result.sh and comment.sh with the outputs it recorded, and
checks the outputs, the exit status of the last step, the job summary and the comment.

The real runs, with xcodebuild and Fixtures/Impact, are in scripts/verify-action-compare.sh.

    scripts/verify-action-gate.py            (every case; prints one line per case)
"""
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parent.parent
FAILURES = []

STUB_RUN = r'''#!/bin/bash
# Stand-in for action/run.sh: records what it was given and writes what the case asks for
set -uo pipefail
side=after
[[ "$PWD" != "$STUB_REPO" ]] && side=before
env | grep -E '^INPUT_(FAIL_ON_LOST|TEST_ONLY_PULL_REQUESTS|FAIL_ON_SURVIVED|SINCE)=' | sed "s/^/$side /" >>"$STUB_DIR/runs.log"
echo "$side run" >>"$STUB_DIR/runs.log"
reports="${INPUT_REPORT_DIRECTORY:-mutation-report}"
mkdir -p "$reports"
if [[ "$side" == before ]]; then report="${STUB_BEFORE_REPORT:-valid}" code="${STUB_BEFORE_EXIT:-0}"
else report="${STUB_AFTER_REPORT:-valid}" code="${STUB_AFTER_EXIT:-0}"; fi
case "$report" in
  valid) echo '{"results": []}' >"$reports/mutation.json" ;;
  invalid) echo 'not json' >"$reports/mutation.json" ;;
  none) ;;
esac
if [[ "${INPUT_PULL_REQUEST_COMMENT:-false}" == true && "$report" != none ]]; then
  printf '<!-- xcmutate: pull request comment -->\n## Mutation testing\n' >"$reports/comment.md"
fi
echo "exit-code=$code" >>"$GITHUB_OUTPUT"
[[ "$report" != none ]] && echo "report=$reports/mutation.json" >>"$GITHUB_OUTPUT"
exit 0
'''

STUB_XCMUTATE = r'''#!/usr/bin/env python3
import json, os, subprocess, sys
if sys.argv[1] == "test-scope":
    since = sys.argv[sys.argv.index("--since") + 1]
    changed = subprocess.check_output(["git", "diff", "--name-only", since, "HEAD"], text=True).split()
    tests = [path for path in changed if path.startswith("Tests/")]
    print(json.dumps({"plan": {"files": ["Sources/Shop/Price.swift"], "testFiles": [{"path": p} for p in tests]}}))
elif sys.argv[1] == "compare":
    try:
        json.load(open(sys.argv[2]))
    except ValueError:
        print("xcmutate: compare: the report is not JSON", file=sys.stderr)
        sys.exit(2)
    sys.stdout.write(open(os.environ["STUB_COMPARISON"]).read())
else:
    sys.exit(2)
'''

STUB_GH = r'''#!/bin/bash
# Stand-in for gh: no earlier comment; a new comment's body goes to a file
for argument in "$@"; do
  if [[ "$argument" == body=* ]]; then printf '%s' "${argument#body=}" >"$STUB_DIR/comment.txt"; fi
done
exit 0
'''


def entry(key, outcome, before, after, reason=None):
    return {"key": f"Sources/Shop/Price.swift::discounted(_:)::{key}", "file": "Sources/Shop/Price.swift", "line": 3,
            "before": before, "after": after, "outcome": outcome, "reason": reason, "killedBy": []}


def comparison(entries, problems=()):
    counts = {name: sum(1 for item in entries if item["outcome"] == name)
              for name in ("added", "kept", "lost", "undetected", "unavailable", "skipped", "unmatched")}
    return {"entries": entries, "counts": counts, "problems": list(problems), "notes": [], "selectedTests": [],
            "detectedBySelectedTests": 0, "detectedOtherwise": 0, "detectedUnattributed": 0}


KEPT = entry("ternary-swap#0", "kept", "Killed", "Killed")
GAP = entry("boundary#0", "undetected", "Survived", "Survived")
ADDED = entry("boundary#0", "added", "Survived", "Killed")
LOST = entry("ternary-swap#0", "lost", "Killed", "Survived")
ACCEPTED = entry("arithmetic#0", "skipped", "Accepted", "Accepted", "no verdict in one of the runs (Accepted, Accepted)")
DETECTED_THEN_ERROR = entry("arithmetic#0", "skipped", "Killed", "RunnerError",
                            "no verdict in one of the runs (Killed, RunnerError)")
SELECTION = "the runs selected tests differently (before: none; after: reach)"


def git(repo, *args):
    subprocess.run(["git", "-c", "user.name=fixture", "-c", "user.email=fixture@example.invalid", *args], cwd=repo,
                   check=True, stdout=subprocess.DEVNULL)


def outputs(path):
    """The outputs of a GITHUB_OUTPUT file, each key with every value it was given."""
    found = {}
    for line in Path(path).read_text().splitlines() if Path(path).is_file() else []:
        key, _, value = line.partition("=")
        found.setdefault(key, []).append(value)
    return found


def check(name, condition, detail):
    if not condition:
        FAILURES.append(f"{name}: {detail}")
    return condition


class Bench:
    def __init__(self, tmp):
        self.tmp = tmp
        self.action = tmp / "action"
        self.action.mkdir()
        for name in ("compare-tests.py", "comparison-gate.sh", "result.sh", "comment.sh"):
            shutil.copy(ROOT / "action" / name, self.action / name)
        (self.action / "run.sh").write_text(STUB_RUN)
        self.bin = tmp / "bin"
        self.bin.mkdir()
        (self.bin / "xcmutate").write_text(STUB_XCMUTATE)
        (self.bin / "gh").write_text(STUB_GH)
        for file in (self.action / "run.sh", self.bin / "xcmutate", self.bin / "gh"):
            file.chmod(0o755)
        self.repo = tmp / "repo"
        for path, text in (("Sources/Shop/Price.swift", "func discounted(_ total: Int) -> Int { total > 100 ? total - 10 : total }\n"),
                           ("Tests/ShopTests/PriceTests.swift", "// tests\n")):
            (self.repo / path).parent.mkdir(parents=True, exist_ok=True)
            (self.repo / path).write_text(text)
        git(self.repo, "init", "-q", "-b", "main")
        git(self.repo, "add", ".")
        git(self.repo, "commit", "-qm", "base")
        git(self.repo, "switch", "-qc", "tests", "main")
        (self.repo / "Tests/ShopTests/PriceTests.swift").write_text("// tests, changed\n")
        git(self.repo, "commit", "-qam", "Change a test")
        git(self.repo, "switch", "-qc", "production", "main")
        (self.repo / "Sources/Shop/Price.swift").write_text("func discounted(_ total: Int) -> Int { total }\n")
        git(self.repo, "commit", "-qam", "Change production code")

    def run(self, name, branch="tests", result=None, fail_on_lost="true", event="pull_request", **stub):
        """compare-tests.py, then comment.sh and result.sh as action.yml runs them; what each left behind."""
        case = self.tmp / name
        case.mkdir()
        git(self.repo, "switch", "-q", branch)
        shutil.rmtree(self.repo / "mutation-report", ignore_errors=True)
        (case / "comparison.json").write_text(json.dumps(result or comparison([KEPT, GAP])))
        env = dict(os.environ, PATH=f"{self.bin}{os.pathsep}{os.environ['PATH']}", STUB_DIR=str(case),
                   STUB_REPO=str(self.repo.resolve()), STUB_COMPARISON=str(case / "comparison.json"),
                   GITHUB_EVENT_NAME=event, GITHUB_BASE_REF="main", INPUT_SINCE="main",
                   INPUT_TEST_ONLY_PULL_REQUESTS="compare", INPUT_FAIL_ON_LOST=fail_on_lost,
                   INPUT_FAIL_ON_SURVIVED="true", INPUT_PACKAGE=".", INPUT_PULL_REQUEST_COMMENT="true",
                   GITHUB_OUTPUT=str(case / "output"), GITHUB_STEP_SUMMARY=str(case / "summary-run.md"),
                   **{f"STUB_{key.upper()}": value for key, value in stub.items()})
        (case / "summary-run.md").write_text("")
        log = subprocess.run([sys.executable, str(self.action / "compare-tests.py")], cwd=self.repo, env=env,
                             capture_output=True, text=True)
        out = outputs(case / "output")
        first = lambda key: (out.get(key) or [""])[0]
        steps = dict(os.environ, PATH=env["PATH"], STUB_DIR=str(case), EXIT_CODE=first("exit-code"),
                     FAIL_ON_LOST=fail_on_lost, COMPARISON_STATUS=first("comparison-status"),
                     COMPARISON_LOST=first("comparison-lost"), COMPARISON_REASON=first("comparison-reason"),
                     GITHUB_STEP_SUMMARY=str(case / "summary-result.md"))
        comment = subprocess.run(["bash", str(self.action / "comment.sh")], cwd=self.repo, capture_output=True, text=True,
                                 env=dict(steps, COMMENT_FILE=str(self.repo / "mutation-report/comment.md"),
                                          GITHUB_EVENT_NAME="pull_request", GITHUB_REF="refs/pull/7/merge",
                                          GITHUB_REPOSITORY="owner/repo", GATES_REQUESTED=""))
        final = subprocess.run(["bash", str(self.action / "result.sh")], cwd=self.repo, env=steps,
                               capture_output=True, text=True)
        read = lambda path: path.read_text() if path.is_file() else ""
        return {"log": log.stdout + log.stderr, "outputs": out, "status": first("comparison-status"),
                "lost": first("comparison-lost"), "exit": first("exit-code"), "final": final.returncode,
                "final_log": final.stdout + final.stderr, "comment": read(case / "comment.txt"),
                "comment_log": comment.stdout + comment.stderr, "summary": read(case / "summary-result.md"),
                "summary_run": read(case / "summary-run.md"), "runs": read(case / "runs.log")}


def expect(name, got, status, final, lost=None, exit_code="0", comment=(), final_text=(), runs=2):
    """The common checks of a case: the state, the outputs written once, the last step and the comment."""
    ok = check(name, got["status"] == status, f"comparison-status {got['status']!r}, not {status!r}\n{got['log']}")
    for key in ("exit-code", "comparison-status", "comparison-lost", "comparison-reason", "comparison-scope"):
        ok &= check(name, len(got["outputs"].get(key, [])) == 1, f"{key} recorded {got['outputs'].get(key)}")
    ok &= check(name, got["exit"] == exit_code, f"exit-code {got['exit']!r}, not {exit_code}")
    if lost is not None:
        ok &= check(name, got["lost"] == str(lost), f"comparison-lost {got['lost']!r}, not {lost}")
    ok &= check(name, got["final"] == final, f"the last step ended with {got['final']}, not {final}\n{got['final_log']}")
    for text in comment:
        ok &= check(name, text in got["comment"], f"the comment lacks {text!r}:\n{got['comment']}\n{got['comment_log']}")
    for text in final_text:
        ok &= check(name, text in got["final_log"], f"the last step does not say {text!r}:\n{got['final_log']}")
    ok &= check(name, got["runs"].count(" run\n") == runs, f"{got['runs'].count(' run')} runs, not {runs}")
    # The runs never see the inputs of the comparison, and run without the gates of the inputs when compared
    ok &= check(name, "INPUT_FAIL_ON_LOST" not in got["runs"] and "INPUT_TEST_ONLY" not in got["runs"],
                f"a run saw an input of the comparison:\n{got['runs']}")
    if runs == 2:
        ok &= check(name, "INPUT_FAIL_ON_SURVIVED=true" not in got["runs"], "a compared run had fail-on-survived")
    if ok:
        print(f"  ok: {name}: {status}, last step {final}")


def main():
    with tempfile.TemporaryDirectory() as temp:
        bench = Bench(Path(temp).resolve())

        got = bench.run("unchanged-gaps", result=comparison([KEPT, GAP]))
        expect("unchanged gaps", got, "passed", 0, lost=0, comment=["Every requested gate passed.", "fail-on-lost passed"],
               final_text=["fail-on-lost passed"])
        check("unchanged gaps", "fail-on-lost passed" in got["summary"], f"job summary: {got['summary']!r}")

        got = bench.run("additions", result=comparison([KEPT, ADDED]))
        expect("additions only", got, "passed", 0, lost=0, comment=["Detected now, not before: 1"])

        got = bench.run("gain-and-loss", result=comparison([ADDED, LOST]))
        expect("a gain and a loss", got, "lost", 1, lost=1,
               comment=["**Gate failed**: fail-on-lost: the tests of this pull request no longer detect 1 mutant",
                        "**Detected before, not now: 1**", "`Sources/Shop/Price.swift::discounted(_:)::ternary-swap#0`"],
               final_text=["::error::xcmutate: fail-on-lost: the tests of this pull request no longer detect 1 mutant"])
        check("a gain and a loss", got["comment"].count("::ternary-swap#0`") == 1, "the lost key is not listed once")
        check("a gain and a loss", "**Gate failed**" in got["summary"], f"job summary: {got['summary']!r}")

        got = bench.run("excluded", result=comparison([KEPT, ACCEPTED]))
        expect("an accepted key", got, "passed", 0, lost=0)

        got = bench.run("detected-then-error", result=comparison([KEPT, DETECTED_THEN_ERROR]))
        expect("a detected mutant without a verdict now", got, "incomplete", 1, lost=0,
               comment=["the comparison is incomplete", "1 mutants that were detected or not examined before have no conclusion now",
                        "**Detected or not examined before, no conclusion now: 1**"])

        got = bench.run("sampled", result=comparison([KEPT, entry("arithmetic#0", "skipped", None, None,
                                                                 "not run in the before run (left for --resume, or left out by a sample)")]))
        expect("a mutant that the runs did not examine", got, "incomplete", 1, lost=0,
               comment=["1 mutants that were detected or not examined before have no conclusion now"])

        got = bench.run("runner-error-before", result=comparison([KEPT, entry("arithmetic#0", "skipped", "RunnerError", "Survived",
                                                                             "no verdict in one of the runs (RunnerError, Survived)")]))
        expect("a mutant without an observation before", got, "incomplete", 1, lost=0)

        got = bench.run("compile-error", result=comparison([KEPT, entry("arithmetic#0", "skipped", "CompileError", "CompileError",
                                                                       "no verdict in one of the runs (CompileError, CompileError)")]))
        expect("a mutant that does not compile", got, "passed", 0, lost=0)

        got = bench.run("unreadable-base", before_report="invalid", result=comparison([LOST]))
        expect("an unreadable base report", got, "incomplete", 1,
               comment=["the comparison is incomplete", "the comparison failed"])
        check("an unreadable base report", got["lost"] == "", f"comparison-lost {got['lost']!r} of no comparison")

        got = bench.run("no-base-report", before_report="none")
        expect("no base report", got, "incomplete", 1, comment=["wrote no report"])

        got = bench.run("base-failed", before_exit="6")
        expect("a failed run of the base", got, "incomplete", 1,
               comment=["the run with the tests before the change ended with exit code 6"])

        got = bench.run("selections", result=comparison(
            [dict(KEPT, outcome="unavailable", reason=SELECTION), dict(LOST, key=LOST["key"] + "x", outcome="unavailable",
                                                                      reason=SELECTION)], problems=[SELECTION]))
        expect("different test selections", got, "incomplete", 1, lost=0,
               comment=["the runs cannot be compared: " + SELECTION, "Not comparable: "])

        got = bench.run("checkout-failed", after_exit="6", result=comparison([LOST]))
        expect("a failed run of the checkout", got, "incomplete", 6, exit_code="6",
               final_text=["::error::xcmutate: the tests fail without any mutant"],
               comment=["The run ended with exit code 6"])
        check("a failed run of the checkout", "fail-on-lost" not in got["final_log"],
              f"the last step adds the comparison to the failure:\n{got['final_log']}")

        got = bench.run("profile-gate-and-loss", after_exit="3", result=comparison([LOST]))
        expect("a gate of a profile and a loss", got, "lost", 3, lost=1, exit_code="3",
               final_text=["mutants were not detected (--fail-on-survived)", "no longer detect 1 mutant"],
               comment=["mutants were not detected (fail-on-survived)", "no longer detect 1 mutant"])

        got = bench.run("production", branch="production", result=comparison([LOST]))
        expect("a change to production code", got, "not-applicable", 0, runs=1,
               comment=["fail-on-lost was not applied: the pull request changes Swift files that are not tests"])
        check("a change to production code", "INPUT_FAIL_ON_SURVIVED=true" in got["runs"],
              f"the usual run lost the gates of the inputs:\n{got['runs']}")

        got = bench.run("production-gate", branch="production", after_exit="3")
        expect("a change to production code whose gate fails", got, "not-applicable", 3, exit_code="3", runs=1,
               final_text=["mutants were not detected (--fail-on-survived)"])

        got = bench.run("advisory", fail_on_lost="false", result=comparison([ADDED, LOST]))
        expect("a loss without fail-on-lost", got, "lost", 0, lost=1, comment=["No gate was requested."],
               final_text=["every requested gate passed"])
        check("a loss without fail-on-lost", "fail-on-lost" not in got["comment"] + got["summary"],
              "the advisory comparison names the gate")

        got = bench.run("advisory-incomplete", fail_on_lost="false", before_report="invalid")
        expect("an incomplete comparison without fail-on-lost", got, "incomplete", 0,
               final_text=["every requested gate passed"])
        check("an incomplete comparison without fail-on-lost", "::warning::" in got["log"], "no warning in the log")

    # run.sh: the inputs, before it starts anything
    for name, values, text in (
            ("fail-on-lost without compare", {"INPUT_FAIL_ON_LOST": "true"}, "fail-on-lost needs test-only-pull-requests: compare"),
            ("fail-on-lost with since: none", {"INPUT_FAIL_ON_LOST": "true", "INPUT_TEST_ONLY_PULL_REQUESTS": "compare",
                                               "INPUT_SINCE": "none"}, "fail-on-lost needs a base to compare with"),
            ("fail-on-lost with max-mutants", {"INPUT_FAIL_ON_LOST": "true", "INPUT_TEST_ONLY_PULL_REQUESTS": "compare",
                                                "INPUT_MAX_MUTANTS": "20"}, "cannot be combined with max-mutants"),
            ("fail-on-lost with since: none on a push", {"INPUT_FAIL_ON_LOST": "true", "INPUT_SINCE": "none",
                                                       "INPUT_TEST_ONLY_PULL_REQUESTS": "compare", "GITHUB_EVENT_NAME": "push"},
             None),
            ("an unknown value of fail-on-lost", {"INPUT_FAIL_ON_LOST": "yes", "INPUT_TEST_ONLY_PULL_REQUESTS": "compare"},
             "fail-on-lost is true or false")):
        with tempfile.TemporaryDirectory() as temp:
            output = Path(temp) / "output"
            run = subprocess.run(["bash", str(ROOT / "action/run.sh")], cwd=temp, capture_output=True, text=True,
                                 env=dict(os.environ, GITHUB_OUTPUT=str(output), **{"GITHUB_EVENT_NAME": "pull_request", **values}))
            got = outputs(output)
            if text is None:   # not a wrong input: the usual run starts (and fails here, without a container input)
                if check(name, got.get("comparison-status") == ["not-applicable"] and "fail-on-lost" not in run.stdout,
                         f"{got} {run.stdout}"):
                    print(f"  ok: {name}: not-applicable, the usual run")
            elif check(name, got.get("exit-code") == ["64"] and text in run.stdout, f"{got} {run.stdout}"):
                print(f"  ok: {name}: exit code 64")
    # fail-on-lost on a runner without python3: a wrong input at once, not a failure of every pull request after a run
    with tempfile.TemporaryDirectory() as temp:
        empty = Path(temp) / "bin"
        empty.mkdir()
        for tool in ("dirname", "sed", "cat", "rm", "mkdir"):
            if shutil.which(tool):
                os.symlink(shutil.which(tool), empty / tool)
        output = Path(temp) / "output"
        run = subprocess.run([shutil.which("bash"), str(ROOT / "action/run.sh")], cwd=temp, capture_output=True, text=True,
                             env={"PATH": str(empty), "GITHUB_OUTPUT": str(output), "GITHUB_EVENT_NAME": "pull_request",
                                  "INPUT_TEST_ONLY_PULL_REQUESTS": "compare", "INPUT_FAIL_ON_LOST": "true"})
        name = "fail-on-lost without python3"
        if check(name, outputs(output).get("exit-code") == ["64"] and "needs python3" in run.stdout,
                 f"{outputs(output)} {run.stdout} {run.stderr}"):
            print(f"  ok: {name}: exit code 64")
    # The decision of a run step that recorded nothing (it failed before): never a pass
    final = subprocess.run(["bash", str(ROOT / "action/result.sh")], capture_output=True, text=True,
                           env=dict(os.environ, EXIT_CODE="0", FAIL_ON_LOST="true", COMPARISON_STATUS=""))
    if check("no state recorded", final.returncode == 1 and "recorded no state" in final.stdout, final.stdout):
        print("  ok: no state recorded: the last step fails")

    if FAILURES:
        print("\n".join(f"FAIL: {failure}" for failure in FAILURES))
        return 1
    print("all checks of fail-on-lost passed")
    return 0


if __name__ == "__main__":
    sys.exit(main())
