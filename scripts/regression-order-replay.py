#!/usr/bin/python3
"""Compares the default order of the regression fixtures with the order that a run used, on that run's results.

    scripts/regression-order-replay.py <results.tsv> ...            # a table for each run, and the totals
    scripts/regression-order-replay.py --markdown <results.tsv> ... # the same as Markdown, for a pull request

Each file is the results.tsv that scripts/verify-regressions.sh writes (.build/regression/results.tsv): its first
group (`# first:`), then one line per run with the fixture, the mode, the group, passed or failed, its seconds and
the seconds since the start when it ended. For each file this prints:

- whether it is complete: its runs must be exactly those of `scripts/verify-regressions.sh --list --first <its first
  group>`, each once. A run without a result, a run twice, or a run that the script does not have makes the file
  incomplete, and this script exits 1;
- the failed runs, and those outside the first group (misses: the first group did not show them);
- the time to the first failure in the order of the run, and in the default order, on the same seconds of each run
  (the order changes when a failure shows up, not which runs fail; the seconds of a run do not depend on its place,
  which holds roughly: the first run of a fixture builds it);
- the time of the whole run.

A run without failures says nothing about which fixtures could be left out: every fixture still runs
(docs/development/regression-order.md).
"""

import argparse
import os
import subprocess
import sys

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SCRIPT = os.path.join(REPO, "scripts", "verify-regressions.sh")


def read_results(path):
    """(first group, runs): runs as a list of dicts in the order of the file."""
    first, runs = [], []
    with open(path, encoding="utf-8") as f:
        for line in f:
            line = line.rstrip("\n")
            if line.startswith("# first:"):
                first = line[len("# first:"):].split()
            elif not line or line.startswith("#") or line.startswith("fixture\t"):
                continue
            else:
                fixture, mode, group, result, seconds, end = line.split("\t")
                runs.append({"fixture": fixture, "mode": mode, "group": group, "result": result,
                             "seconds": int(seconds), "end": int(end)})
    return first, runs


def planned(first):
    """The runs of verify-regressions.sh in its order for the first group: (fixture, mode, group)."""
    out = subprocess.run(["/bin/bash", SCRIPT, "--list", "--first", " ".join(first)], capture_output=True, text=True)
    if out.returncode != 0:
        raise SystemExit(f"regression-order-replay: {SCRIPT} --list failed: {out.stdout}{out.stderr}")
    return [tuple(line.split("\t")) for line in out.stdout.splitlines() if line]


def first_failure(order, runs):
    """Seconds until the end of the first failed run, when the runs go in `order` ((fixture, mode) pairs) with the
    seconds of `runs`; None without a failure."""
    by_pair = {(r["fixture"], r["mode"]): r for r in runs}
    elapsed = 0
    for pair in order:
        run = by_pair.get(pair)
        if run is None:
            continue
        elapsed += run["seconds"]
        if run["result"] != "passed":
            return elapsed
    return None


def replay(path):
    first, runs = read_results(path)
    plan = planned(first)
    pairs = [(r["fixture"], r["mode"]) for r in runs]
    wanted = [(f, m) for f, m, _ in plan]
    problems = []
    for pair in wanted:
        if pair not in pairs:
            problems.append(f"no result for {pair[0]} ({pair[1]})")
    for pair in sorted(set(pairs)):
        if pairs.count(pair) > 1:
            problems.append(f"{pairs.count(pair)} results for {pair[0]} ({pair[1]})")
        if pair not in wanted:
            problems.append(f"a result for {pair[0]} ({pair[1]}), which the script does not run")
    groups = {(f, m): g for f, m, g in plan}
    for run in runs:
        want = groups.get((run["fixture"], run["mode"]))
        if want and run["group"] != want:
            problems.append(f"{run['fixture']} ({run['mode']}) is in the group {run['group']}, expected {want}")
        if run["result"] not in ("passed", "failed"):
            problems.append(f"{run['fixture']} ({run['mode']}): result {run['result']}")
    default = [(f, m) for f, m, _ in planned([])]
    failed = [r for r in runs if r["result"] != "passed"]
    misses = [r for r in failed if first and r["group"] != "first"]
    return {
        "path": path, "first": first, "runs": len(runs), "planned": len(wanted), "problems": problems,
        "failed": failed, "misses": misses,
        "first_failure": next((r["end"] for r in runs if r["result"] != "passed"), None),
        "first_failure_replayed": first_failure(pairs, runs),
        "first_failure_default": first_failure(default, runs),
        "total": max((r["end"] for r in runs), default=0),
    }


def seconds(value):
    return "-" if value is None else f"{value} s"


def main():
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("results", nargs="+", help="results.tsv files of scripts/verify-regressions.sh")
    parser.add_argument("--markdown", action="store_true")
    args = parser.parse_args()
    cases = [replay(path) for path in args.results]
    header = ["run", "first group", "complete", "failed", "outside the first group", "first failure (this order)",
              "first failure (default order)", "whole run"]
    rows = []
    for case in cases:
        rows.append([
            os.path.basename(os.path.dirname(case["path"])) + "/" + os.path.basename(case["path"]),
            " ".join(case["first"]) or "(default order)",
            "yes" if not case["problems"] else f"no ({len(case['problems'])} problems)",
            str(len(case["failed"])),
            ", ".join(f"{r['fixture']} ({r['mode']})" for r in case["misses"]) or "none",
            seconds(case["first_failure_replayed"]),
            seconds(case["first_failure_default"]),
            seconds(case["total"]),
        ])
    if args.markdown:
        print("| " + " | ".join(header) + " |")
        print("|" + "---|" * len(header))
        for row in rows:
            print("| " + " | ".join(row) + " |")
    else:
        for row in rows:
            for name, value in zip(header, row):
                print(f"{name:32} {value}")
            print()
    faulty = [c for c in cases if c["failed"]]
    earlier = [c for c in faulty if c["first_failure_replayed"] is not None and c["first_failure_default"] is not None
               and c["first_failure_replayed"] < c["first_failure_default"]]
    later = [c for c in faulty if c["first_failure_replayed"] is not None and c["first_failure_default"] is not None
             and c["first_failure_replayed"] > c["first_failure_default"]]
    print(f"\n{len(cases)} run(s), {len(faulty)} with failures; the first failure came earlier than in the default order"
          f" in {len(earlier)}, later in {len(later)}; {sum(len(c['misses']) for c in cases)} failed run(s) outside the"
          f" first group in {sum(1 for c in cases if c['misses'])} run(s)")
    incomplete = [c for c in cases if c["problems"]]
    for case in incomplete:
        print(f"\n{case['path']}: incomplete", file=sys.stderr)
        for problem in case["problems"]:
            print(f"  {problem}", file=sys.stderr)
    return 1 if incomplete else 0


if __name__ == "__main__":
    sys.exit(main())
