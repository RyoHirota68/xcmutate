#!/usr/bin/env python3
"""Checks scripts/benchmark/report.py on made-up runs of scripts/benchmark-xcmutate.sh. No build, no simulator.

    scripts/verify-benchmark-report.py

Each case writes an output directory with expected.json and runs, runs the report on it, and compares its exit
status, its problems and its medians with what the case expects: a complete set of runs, a missing edit, a duplicate
edit, a verdict that differs, a run that failed quickly (which must not lower a median), and a run without a report.
"""

import copy
import json
import os
import subprocess
import sys
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
REPORT = os.path.join(ROOT, "scripts", "benchmark", "report.py")

EDITS = [
    {"path": "Bench/Checkout.swift", "line": 17, "column": 22, "original": "==", "replacement": "!=",
     "before": "Killed", "after": "Killed"},
    {"path": "Bench/Checkout.swift", "line": 29, "column": 25, "original": "==", "replacement": "!=",
     "before": "Survived", "after": "Killed"},
]
EXPECTED = {"parts": {"matched": {"description": "two edits", "assertion": "matched", "edits": EDITS}}}


def result(edit, status, reused=False):
    r = {"status": status, "mutant": {"file": edit["path"], "start": {"line": edit["line"], "column": edit["column"]},
                                      "original": edit["original"], "replacement": edit["replacement"]}}
    if reused:
        r["reused"] = True
    return r


def good_results(phase):
    field = "after" if phase == "assertion" else "before"
    return [result(e, e[field], reused=(phase != "cold" and e["before"] == "Killed")) for e in EDITS]


def write_run(out, round_number, phase, seconds, results=None, exit_status=0, report=True):
    run_dir = os.path.join(out, "runs", "matched-shared-%d" % round_number, phase)
    os.makedirs(run_dir, exist_ok=True)
    with open(os.path.join(run_dir, "run.json"), "w") as f:
        json.dump({"phase": phase, "start": 1000.0, "end": 1000.0 + seconds, "exitStatus": exit_status}, f)
    with open(os.path.join(run_dir, "progress.jsonl"), "w") as f:
        for name, part in (("build", 0.5), ("baseline", 0.1), ("mutants", 0.3)):
            f.write(json.dumps({"event": "phaseEnd", "phase": name, "seconds": seconds * part}) + "\n")
    if not report:
        if os.path.exists(os.path.join(run_dir, "xcmutate.json")):
            os.remove(os.path.join(run_dir, "xcmutate.json"))
    else:
        with open(os.path.join(run_dir, "xcmutate.json"), "w") as f:
            json.dump({"results": good_results(phase) if results is None else results}, f)


def complete(out, times=((100, 40, 50), (110, 42, 52), (90, 38, 48))):
    with open(os.path.join(out, "expected.json"), "w") as f:
        json.dump(EXPECTED, f)
    for round_number, (cold, repeat, assertion) in enumerate(times, start=1):
        write_run(out, round_number, "cold", cold)
        write_run(out, round_number, "repeat", repeat)
        write_run(out, round_number, "assertion", assertion)


def run_report(out):
    proc = subprocess.run([sys.executable, REPORT, out], capture_output=True, text=True)
    with open(os.path.join(out, "summary.json")) as f:
        return proc.returncode, json.load(f)


def phase(summary, name):
    return summary["parts"]["matched"]["configs"]["shared"][name]


def case_complete(out):
    complete(out)
    status, summary = run_report(out)
    assert status == 0, summary["problems"]
    assert summary["problems"] == []
    cold = phase(summary, "cold")
    assert (cold["n"], cold["medianSeconds"], cold["failedRuns"]) == (3, 100.0, 0), cold
    assert phase(summary, "repeat")["medianSeconds"] == 40.0
    assert phase(summary, "assertion")["runs"][0]["counts"] == {"Killed": 2}
    assert phase(summary, "repeat")["runs"][0]["reused"] == 1


def case_missing(out):
    complete(out)
    write_run(out, 2, "cold", 110, results=[result(EDITS[0], "Killed")])
    status, summary = run_report(out)
    assert status == 1
    assert any("matched-shared-2/cold: missing edit: Bench/Checkout.swift:29:25" in p for p in summary["problems"]), \
        summary["problems"]
    assert phase(summary, "cold")["medianSeconds"] is None


def case_duplicate(out):
    complete(out)
    write_run(out, 1, "repeat", 40, results=good_results("repeat") + [result(EDITS[0], "Killed")])
    status, summary = run_report(out)
    assert status == 1
    assert any("matched-shared-1/repeat: duplicate edit (2 times): Bench/Checkout.swift:17:22" in p
               for p in summary["problems"]), summary["problems"]


def case_extra(out):
    complete(out)
    extra = dict(EDITS[0], line=40)
    write_run(out, 3, "cold", 90, results=good_results("cold") + [result(extra, "Killed")])
    status, summary = run_report(out)
    assert status == 1
    assert any("matched-shared-3/cold: extra edit: Bench/Checkout.swift:40:22" in p for p in summary["problems"])


def case_disagreement(out):
    complete(out)
    # The assertion did not catch the survivor in round 3; and a Crash is not read as Killed.
    write_run(out, 3, "assertion", 48, results=[result(EDITS[0], "Crash"), result(EDITS[1], "Survived")])
    status, summary = run_report(out)
    assert status == 1
    problems = summary["problems"]
    assert any("matched-shared-3/assertion: verdict Survived, expected Killed: Bench/Checkout.swift:29:25" in p
               for p in problems), problems
    assert any("verdict Crash, expected Killed: Bench/Checkout.swift:17:22" in p for p in problems), problems
    assert phase(summary, "assertion")["medianSeconds"] is None
    assert phase(summary, "cold")["medianSeconds"] == 100.0


def case_failed_fast(out):
    complete(out)
    # A run that stopped after 5 s with exit status 2 and a partial report must not make the median 5 or 90.
    write_run(out, 1, "cold", 5, results=good_results("cold"), exit_status=2)
    status, summary = run_report(out)
    assert status == 1
    cold = phase(summary, "cold")
    assert cold["medianSeconds"] is None and cold["failedRuns"] == 1, cold
    assert any("matched-shared-1/cold: exit status 2" in p for p in summary["problems"])
    with open(os.path.join(out, "summary.md")) as f:
        assert "— (1 of 3 runs failed)" in f.read()


def case_no_report(out):
    complete(out)
    write_run(out, 2, "repeat", 42, report=False)
    status, summary = run_report(out)
    assert status == 1
    assert any("matched-shared-2/repeat: the JSON report is missing" in p for p in summary["problems"])


def case_no_runs(out):
    with open(os.path.join(out, "expected.json"), "w") as f:
        json.dump(copy.deepcopy(EXPECTED), f)
    status, summary = run_report(out)
    assert status == 1 and summary["problems"][0].startswith("no runs under"), summary["problems"]


CASES = [case_complete, case_missing, case_duplicate, case_extra, case_disagreement, case_failed_fast,
         case_no_report, case_no_runs]


def main():
    failures = 0
    for case in CASES:
        with tempfile.TemporaryDirectory() as out:
            try:
                case(out)
                print("ok   %s" % case.__name__)
            except AssertionError as error:
                failures += 1
                print("FAIL %s: %s" % (case.__name__, error))
    print("%d of %d cases passed" % (len(CASES) - failures, len(CASES)))
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
