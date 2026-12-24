#!/usr/bin/python3
"""The regression fixtures (Fixtures/Regression) in batches, for .github/workflows/regressions.yml.

    scripts/regression-batches.py plan [--batches N] [--only FIXTURE]   # the batches (JSON); the plan on stderr
    scripts/regression-batches.py run --results FILE FIXTURE...           # each fixture in turn, results in FILE
    scripts/regression-batches.py check --plan FILE RESULTS...            # every planned fixture passed, once

`plan` takes the fixtures from the directories of Fixtures/Regression and spreads them over at most N batches (default
2), the longest first, each to the batch with the fewest minutes so far. The minutes are those of MINUTES below; a
fixture without them counts FALLBACK_MINUTES. `--only` makes one batch of one fixture, to look into it alone.

`run` runs `scripts/verify-regressions.sh <fixture>` for each fixture in the given order, also after one failed, and
writes after each the results so far to FILE (a list of {fixture, status, exit, minutes, line}); each fixture's output
goes to .build/regression/<fixture>.out, beside its reports and logs. It exits with 1 if any fixture failed. XCMUTATE_BIN is passed on to the
script; REGRESSION_VERIFY names another command to run instead of it (the tests use that).

`check` reads the plan and the result files of all batches and fails unless every planned fixture has exactly one
result and it passed, no result is for a fixture outside the plan, and the plan names every fixture of the tree; a
plan of `--only` therefore never passes (its batch's job says whether the fixture passed). It prints a line per
fixture and, with GITHUB_STEP_SUMMARY set, a table there.
"""
import argparse
import json
import math
import os
import re
import subprocess
import sys
import time

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
FIXTURES = os.path.join(REPO, "Fixtures", "Regression")

# Minutes of a fixture's job on macos-latest (Xcode 26.6): the median of the successful jobs of regressions.yml from
# 2026-12-21 to 2026-12-22 (21 to 30 jobs each), checkout and setup included. Measure again when a fixture gains runs.
MINUTES = {
    "KillerSuitesFirst": 12.5,
    "UnevenInOneTarget": 6.9,
    "InlinableBodies": 6.2,
    "Shapes": 6.0,
    "LeftoverElsewhere": 5.3,
    "OnceOutsideGate": 4.9,
    "SharedState": 4.4,
    "DependentSuites": 3.9,
    "HiddenByOtherSuite": 3.8,
    "StateAcrossSuites": 3.7,
    "StateLeak": 2.7,
    "WorkCopyLeftover": 2.7,
    "ToolEnvironment": 2.3,
}
# A fixture that has not been measured: more than most measured ones, so that a batch does not get too many of them
FALLBACK_MINUTES = 8.0
# A batch's job may take this many times its planned minutes, plus the margin, before GitHub stops it; at most the
# 360 minutes of a job on a GitHub-hosted runner
TIMEOUT_FACTOR = 2
TIMEOUT_MARGIN = 20
TIMEOUT_MAX = 360
NAME = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]*$")
# The start of a line that says the plan refused an input of the dispatch (scripts/release-readiness.py reads it):
# not for a problem of the tree, which a change fixes
REFUSED = "refused input: "


def fixtures(root=FIXTURES):
    """The fixtures: the directories of Fixtures/Regression, sorted."""
    names = sorted(d for d in os.listdir(root) if os.path.isdir(os.path.join(root, d)) and not d.startswith("."))
    for n in names:
        if not NAME.match(n):
            raise SystemExit(f"Fixtures/Regression/{n}: a fixture's name has only letters, digits, '.', '_' and '-'")
    return names


def plan(names, batches, minutes=None):
    """At most `batches` batches of the fixtures `names`, each a dict with its fixtures in the order to run them
    (longest first), its planned minutes and the timeout of its job."""
    minutes = MINUTES if minutes is None else minutes
    weight = {n: float(minutes.get(n, FALLBACK_MINUTES)) for n in names}
    groups = [[] for _ in range(max(1, min(batches, len(names))))]
    # Longest first, each to the batch with the fewest minutes so far (the first such batch on a tie)
    for n in sorted(names, key=lambda n: (-weight[n], n)):
        min(groups, key=lambda g: sum(weight[x] for x in g)).append(n)
    result = []
    for i, g in enumerate(groups):
        total = sum(weight[n] for n in g)
        label = ", ".join(g) if len(", ".join(g)) <= 60 else f"{g[0]} and {len(g) - 1} more"
        result.append({"index": i + 1, "fixtures": " ".join(g), "label": f"{i + 1}: {label}",
                       "minutes": round(total, 1),
                       "timeout": min(TIMEOUT_MAX, math.ceil(total * TIMEOUT_FACTOR + TIMEOUT_MARGIN)),
                       "unmeasured": [n for n in g if n not in minutes]})
    return result


def command_plan(args):
    names = fixtures(args.root)
    if args.batches < 1:
        raise SystemExit(f"{REFUSED}--batches must be 1 or more")
    minutes = None
    if args.minutes:
        with open(args.minutes) as f:
            minutes = json.load(f)
    if args.only:
        if args.only not in names:
            raise SystemExit(f"{REFUSED}--only {args.only}: no such fixture in Fixtures/Regression ({', '.join(names)})")
        batches = plan([args.only], 1, minutes)
    else:
        batches = plan(names, args.batches, minutes)
    doc = {"only": args.only or "", "fixtures": [args.only] if args.only else names, "batches": batches}
    print(json.dumps(doc))
    for b in batches:
        extra = f"; not measured, {FALLBACK_MINUTES:g} min each: {', '.join(b['unmeasured'])}" if b["unmeasured"] else ""
        print(f"batch {b['index']}: {b['fixtures']} (about {b['minutes']:g} min, timeout {b['timeout']} min{extra})",
              file=sys.stderr)
        if b["timeout"] >= TIMEOUT_MAX:
            print(f"::warning::batch {b['index']} needs about {b['minutes']:g} min: run again with more batches",
                  file=sys.stderr)
    if args.only:
        print(f"only {args.only}: a run to look into one fixture, not the check of all of them", file=sys.stderr)
    return 0


def run_one(verify, name, out):
    """Runs the check of one fixture, its output to stdout and to the file `out` as it comes (a batch that is stopped
    keeps what came before): its exit status and last line that is not empty. A check that cannot be started, or
    whose output cannot be read, fails with a status of 127 and the reason as its line."""
    last = ""
    try:
        # Line by line, and bytes that are not UTF-8 replaced, so that no output stops the batch
        with open(out, "w", buffering=1, errors="replace") as log, \
                subprocess.Popen([verify, name], cwd=REPO, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                                 text=True, errors="replace", bufsize=1) as proc:
            for line in proc.stdout:
                sys.stdout.write(line)
                sys.stdout.flush()
                log.write(line)
                if line.strip():
                    last = line.strip()
            return proc.wait(), last
    except (OSError, ValueError) as e:
        print(f"{name}: {e}", flush=True)
        return 127, f"not run: {e}"


def command_run(args):
    out_dir = args.logs
    os.makedirs(out_dir, exist_ok=True)
    verify = os.environ.get("REGRESSION_VERIFY") or os.path.join(REPO, "scripts", "verify-regressions.sh")
    results = []
    if os.path.dirname(args.results):
        os.makedirs(os.path.dirname(args.results), exist_ok=True)

    def write():
        tmp = args.results + ".tmp"
        with open(tmp, "w") as f:
            json.dump(results, f, indent=1)
        os.replace(tmp, args.results)

    write()   # an empty list: a batch that ends before its first fixture still leaves its file
    for name in args.fixtures:
        if not NAME.match(name):
            raise SystemExit(f"{name}: not a fixture's name")
        print(f"::group::{name}", flush=True)
        start = time.time()
        status, last = run_one(verify, name, os.path.join(out_dir, f"{name}.out"))
        minutes = (time.time() - start) / 60
        print("::endgroup::", flush=True)
        results.append({"fixture": name, "status": "passed" if status == 0 else "failed", "exit": status,
                        "minutes": round(minutes, 1), "line": last})
        write()
        print(f"{name}: {'passed' if status == 0 else f'FAILED (exit {status})'}, {minutes:.1f} min", flush=True)
    failed = [r["fixture"] for r in results if r["status"] != "passed"]
    if failed:
        print(f"{len(failed)} of {len(results)} fixture(s) failed: {', '.join(failed)}")
        return 1
    print(f"all {len(results)} fixture(s) passed")
    return 0


def command_check(args):
    try:
        with open(args.plan) as f:
            doc = json.load(f)
        doc["batches"]
    except (OSError, ValueError, KeyError, TypeError) as e:
        print(f"not passed: no plan to check against ({args.plan}: {e})")
        return 1
    planned = [n for b in doc["batches"] for n in b["fixtures"].split()]
    problems = []
    if len(set(planned)) != len(planned):
        problems.append("the plan names a fixture twice: " + ", ".join(sorted({n for n in planned if planned.count(n) > 1})))
    if not doc.get("only"):
        tree = fixtures(args.root)
        left_out = [n for n in tree if n not in planned]
        if left_out:
            problems.append("the plan leaves out: " + ", ".join(left_out))
    results = {}
    for path in args.results:
        try:
            with open(path) as f:
                rows = json.load(f)
        except (OSError, ValueError) as e:
            problems.append(f"{path}: cannot be read ({e})")
            continue
        for r in rows:
            results.setdefault(r["fixture"], []).append(r)
    rows = []
    for n in planned:
        got = results.get(n, [])
        if not got:
            rows.append((n, "MISSING (its batch did not run it: cancelled, timed out or stopped)", None))
            problems.append(f"{n}: no result")
        elif len(got) > 1:
            rows.append((n, f"DUPLICATED ({len(got)} results)", None))
            problems.append(f"{n}: {len(got)} results")
        elif got[0]["status"] != "passed":
            rows.append((n, f"FAILED (exit {got[0]['exit']}): {got[0]['line']}", got[0]["minutes"]))
            problems.append(f"{n}: failed")
        else:
            rows.append((n, "passed", got[0]["minutes"]))
    for n in sorted(set(results) - set(planned)):
        rows.append((n, "NOT IN THE PLAN", None))
        problems.append(f"{n}: a result for a fixture outside the plan")
    for n, status, minutes in rows:
        print(f"{n}: {status}" + (f", {minutes:g} min" if minutes is not None else ""))
    summary = os.environ.get("GITHUB_STEP_SUMMARY")
    if summary:
        with open(summary, "a") as f:
            f.write("| Fixture | Result | Minutes |\n|---|---|---|\n")
            for n, status, minutes in rows:
                f.write(f"| `{n}` | {status.replace('|', '/')} | {'' if minutes is None else f'{minutes:g}'} |\n")
            if doc.get("only"):
                f.write(f"\nOnly `{doc['only']}`: a run to look into one fixture, not the check of all of them.\n")
    total = len(fixtures(args.root))
    covered = len([1 for _, s, _ in rows if s == "passed"])
    if problems:
        print("not passed: " + "; ".join(problems))
        return 1
    if doc.get("only"):
        # Its own job says whether the fixture passed; this job, which merges and releases wait for, must not pass
        print(f"only {doc['only']} passed: a run to look into one fixture, not the check of all {total}, which this "
              "job does not pass")
        return 1
    print(f"all {covered} planned fixture(s) passed ({covered} of {total} in the tree)")
    return 0


def main(argv):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--root", default=FIXTURES, help=argparse.SUPPRESS)
    sub = parser.add_subparsers(dest="command", required=True)
    p = sub.add_parser("plan")
    p.add_argument("--batches", type=int, default=2)
    p.add_argument("--only", default="")
    p.add_argument("--minutes", help="a JSON object of minutes per fixture instead of the measured ones")
    r = sub.add_parser("run")
    r.add_argument("--results", required=True)
    r.add_argument("--logs", default=os.path.join(REPO, ".build", "regression"), help=argparse.SUPPRESS)
    r.add_argument("fixtures", nargs="+")
    c = sub.add_parser("check")
    c.add_argument("--plan", required=True)
    c.add_argument("results", nargs="*")
    args = parser.parse_args(argv)
    return {"plan": command_plan, "run": command_run, "check": command_check}[args.command](args)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
