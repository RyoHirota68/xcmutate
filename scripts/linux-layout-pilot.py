#!/usr/bin/python3
"""Runs the pilot of #359 and compares its two layouts of the required Linux checks.

    scripts/linux-layout-pilot.py dispatch --ref <full SHA> --pairs 3 --out pilot-runs.json
    scripts/linux-layout-pilot.py compare --runs pilot-runs.json [--json pilot.json] > pilot.md
    scripts/linux-layout-pilot.py compare 51700000001 51700000002 ...

.github/workflows/linux-layout-pilot.yml runs the Linux checks of one commit in one of two layouts:

- **serial**, as the job `linux` of ci.yml: per toolchain one job, `scripts/portable-unit-tests.sh` and then
  `scripts/verify-swiftpm-runner.sh`. Its results are the jobs `pilot serial (swift X) / all`.
- **split**: per toolchain a job for each of the two scripts, each with its own checkout and build, and a job
  `pilot linux (swift X)` that passes only when both passed (`scripts/require-jobs.sh`). Its results are those jobs.

`dispatch` starts the layouts on the same commit one after the other, never two at once, and alternates which comes
first (serial, split; split, serial; ...), so that neither always runs at the quieter moment. It waits for each run
to end before it starts the next, looking every --poll seconds (default 300, the polling interval that the repository
asks for: the API's limit is shared), and writes the run ids and layouts to --out after each run. It needs a `gh`
login that can start workflows. A run that does not end within --timeout seconds (default 5,400) stops it.

`compare` only reads. For each run, through scripts/ci-timing.py's reading of the Actions API (every attempt):

- **time to results**: from the run's creation to the end of the last of its two result jobs (their latest attempt).
  This is the wait for the required checks that a pull request would see, with the queue, the result jobs of split
  and any re-run attempt included.
- **longest queue** of its jobs, and the **Linux runner time** (execution of every job of every attempt, the result
  jobs included).
- **coverage**, from the logs of the jobs that ran the scripts (latest attempt): the line
  `portable-unit-tests: listed N, ran M, ...` and the sections `== ...` of verify-swiftpm-runner.sh with its last
  line. Two runs at the same commit cover the same tests when these agree per toolchain.

Runs are paired in their order of creation per commit (the first serial with the first split, and so on). A run of
the layout `both`, one with an injected failure, and one whose result jobs did not all pass are listed and left out of
the medians. The report gives the medians per layout, the difference per pair and of the medians, and whether the
coverage agreed; whether to switch is decided from that (#359), not by this script.

--record FILE keeps the answers read (logs only their matching lines); --replay FILE answers from such a file. The
tests use them.

Exit status: 0 done, 1 a call to GitHub failed or a run did not end, 2 usage.
"""

import argparse
import importlib.util
import json
import os
import re
import statistics
import subprocess
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))
WORKFLOW = "linux-layout-pilot.yml"
TITLE = re.compile(r"^Linux layout pilot: (serial|split|both) at (\S+?)(?:, inject (\S+))?$")
RESULT_JOB = {
    "serial": re.compile(r"^pilot serial \(swift ([0-9.]+)\) / all$"),
    "split": re.compile(r"^pilot linux \(swift ([0-9.]+)\)$"),
}
WORK_JOB = re.compile(r"^pilot (?:serial|unit|runner) \(swift ([0-9.]+)\) / (all|unit|runner)$")
UNIT_LINE = re.compile(r"portable-unit-tests: listed (\d+), ran (\S+), skipped (\d+), of (\d+) tests")
# A section starts its line, after the timestamp of the log (a compiler warning can hold "a == b" too)
SECTION_LINE = re.compile(r"^(?:\S+Z )?(== \S.*)$")
RUNNER_PASSED = "all checks of --runner swiftpm passed"
UNIT_STEP, RUNNER_STEP = "Run scripts/portable-unit-tests.sh", "Run scripts/verify-swiftpm-runner.sh"
LOG_KEEP = re.compile(r"portable-unit-tests: listed |^(?:\S+Z )?== \S|all checks of --runner swiftpm passed"
                      r"|Run scripts/(?:portable-unit-tests|verify-swiftpm-runner)\.sh")


def load_ci_timing():
    spec = importlib.util.spec_from_file_location("ci_timing", os.path.join(HERE, "ci-timing.py"))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


ct = load_ci_timing()


class Failure(Exception):
    pass


# --- dispatch ----------------------------------------------------------------------------------------------------

def gh_json(gh, args):
    result = subprocess.run([gh] + args, capture_output=True, text=True)
    if result.returncode != 0:
        raise Failure(f"gh {' '.join(args)}: {(result.stderr or result.stdout).strip()}")
    return json.loads(result.stdout or "null")


def order_of(pairs, first):
    other = "split" if first == "serial" else "serial"
    layouts = []
    for i in range(pairs):
        layouts += [first, other] if i % 2 == 0 else [other, first]
    return layouts


def dispatch_one(gh, sha, layout, wait_seconds=5, tries=60):
    last = gh_json(gh, ["run", "list", "--workflow", WORKFLOW, "--limit", "1", "--json", "databaseId"])
    last = last[0]["databaseId"] if last else 0
    result = subprocess.run([gh, "workflow", "run", WORKFLOW, "-f", f"ref={sha}", "-f", f"layout={layout}"],
                            capture_output=True, text=True)
    if result.returncode != 0:
        raise Failure(f"gh workflow run {WORKFLOW}: {(result.stderr or result.stdout).strip()}")
    title = f"Linux layout pilot: {layout} at {sha}"
    for _ in range(tries):
        runs = gh_json(gh, ["run", "list", "--workflow", WORKFLOW, "--event", "workflow_dispatch", "--limit", "20",
                            "--json", "databaseId,displayTitle"])
        found = [r["databaseId"] for r in runs or [] if r.get("displayTitle") == title and r["databaseId"] > last]
        if found:
            return min(found)
        time.sleep(wait_seconds)
    raise Failure(f"no run titled '{title}' appeared after the dispatch")


def wait_for(gh, run_id, poll, timeout, clock=time.monotonic):
    start = clock()
    while True:
        view = gh_json(gh, ["run", "view", str(run_id), "--json", "status,conclusion"])
        if view.get("status") == "completed":
            return view.get("conclusion")
        if clock() - start > timeout:
            raise Failure(f"run {run_id} did not end within {timeout} s")
        time.sleep(poll)


def dispatch(args):
    if not re.fullmatch(r"[0-9a-f]{40}", args.ref):
        print("linux-layout-pilot: --ref must be a full commit SHA, so that every run checks the same commit",
              file=sys.stderr)
        return 2
    if args.pairs < 1:
        print("linux-layout-pilot: --pairs must be 1 or more", file=sys.stderr)
        return 2
    gh = os.environ.get("LINUX_LAYOUT_PILOT_GH", "gh")
    done = []
    for layout in order_of(args.pairs, args.first):
        run_id = dispatch_one(gh, args.ref, layout, wait_seconds=min(5, args.poll))
        print(f"linux-layout-pilot: {layout}: run {run_id} started", flush=True)
        conclusion = wait_for(gh, run_id, args.poll, args.timeout)
        print(f"linux-layout-pilot: {layout}: run {run_id} ended: {conclusion}", flush=True)
        done.append({"id": run_id, "layout": layout, "ref": args.ref, "conclusion": conclusion})
        with open(args.out, "w") as f:
            json.dump({"runs": done}, f, indent=1)
            f.write("\n")
    return 0


# --- compare -----------------------------------------------------------------------------------------------------

def latest_attempts(jobs):
    """The jobs of the latest attempt in which each name appears."""
    best = {}
    for job in jobs:
        name = job["name"]
        if name not in best or (job.get("attempt") or 0) >= (best[name].get("attempt") or 0):
            best[name] = job
    return best


def coverage_of(source, job):
    """What the job's log says it ran; None when the log cannot be read."""
    path = f"repos/{source.repo}/actions/jobs/{job['id']}/logs"
    try:
        text = source.get(path, text=True) or ""
    except ct.Failure as e:
        print(f"linux-layout-pilot: {e}; its coverage stays unknown", file=sys.stderr)
        return None
    lines = [line.lstrip("﻿") for line in text.splitlines() if LOG_KEEP.search(line)]
    source.keep(path, "\n".join(lines) + ("\n" if lines else ""))
    # Each line is read only within the step that writes it (the output of the unit tests could hold a line like a
    # section of the runner check): from the line that starts the step to the line that starts the other one
    unit = sections = None
    passed = False
    step = None
    for line in lines:
        if UNIT_STEP in line or RUNNER_STEP in line:
            step = "unit" if UNIT_STEP in line else "runner"
            continue
        m = UNIT_LINE.search(line)
        if m and step == "unit":
            unit = {"listed": int(m.group(1)), "ran": m.group(2), "skipped": int(m.group(3)), "total": int(m.group(4))}
        m = SECTION_LINE.search(line)
        if m and step == "runner":
            sections = (sections or []) + [m.group(1).strip()]
        if RUNNER_PASSED in line and step == "runner":
            passed = True
    return {"unit": unit, "runner_sections": sections, "runner_passed": passed}


def describe(source, run, analysed):
    m = TITLE.match(run.get("display_title") or "")
    layout, sha, inject = (m.group(1), m.group(2), m.group(3)) if m else (None, None, None)
    out = {"id": run["id"], "url": run.get("html_url"), "layout": layout, "sha": sha, "inject": inject,
           "attempts": analysed["attempts"], "created_at": run.get("created_at"), "conclusion": run.get("conclusion"),
           "time_to_results": None, "results_passed": False, "longest_queue": None,
           "linux_runner_time": analysed["runner_time"].get("Linux", 0), "coverage": {}, "excluded": None}
    if layout is None:
        out["excluded"] = "not a run of the pilot (title)"
        return out
    jobs = latest_attempts(analysed["jobs"])
    queues = [j["queue"] for j in analysed["jobs"] if j.get("queue") is not None]
    out["longest_queue"] = max(queues) if queues else None
    if layout in RESULT_JOB:
        results = {RESULT_JOB[layout].match(n).group(1): j for n, j in jobs.items() if RESULT_JOB[layout].match(n)}
        out["results"] = {v: j.get("conclusion") for v, j in sorted(results.items())}
        out["results_passed"] = len(results) == 2 and all(j.get("conclusion") == "success" for j in results.values())
        created = ct.when(run.get("created_at"))
        ends = [ct.when(j.get("completed_at")) for j in results.values()]
        if len(results) == 2 and created and all(ends) and analysed["finished"]:
            out["time_to_results"] = ct.seconds(created, max(ends))
    for name, job in sorted(jobs.items()):
        m = WORK_JOB.match(name)
        if not m or job["class"] != "assigned":
            continue
        found = coverage_of(source, job)
        entry = out["coverage"].setdefault(m.group(1), {"unit": None, "runner_sections": None, "runner_passed": False})
        if found is None:
            entry["unreadable"] = True
            continue
        if m.group(2) in ("all", "unit") and found["unit"]:
            entry["unit"] = found["unit"]
        if m.group(2) in ("all", "runner"):
            entry["runner_sections"] = found["runner_sections"]
            entry["runner_passed"] = found["runner_passed"]
    if layout == "both":
        out["excluded"] = "both layouts at once"
    elif inject:
        out["excluded"] = f"injected: {inject}"
    elif not out["results_passed"]:
        out["excluded"] = "a result job did not pass"
    elif out["time_to_results"] is None:
        out["excluded"] = "unfinished, or a time is missing"
    return out


def coverage_key(run):
    return json.dumps({v: {"unit": c["unit"], "runner_sections": c["runner_sections"],
                           "runner_passed": c["runner_passed"]} for v, c in sorted(run["coverage"].items())},
                      sort_keys=True)


def median(values):
    values = [v for v in values if v is not None]
    return statistics.median(values) if values else None


def compare_runs(described):
    by_sha = {}
    for run in sorted(described, key=lambda r: (r.get("created_at") or "", r["id"])):
        if run["excluded"] is None:
            by_sha.setdefault(run["sha"], {"serial": [], "split": []})[run["layout"]].append(run)
    commits = []
    for sha, layouts in sorted(by_sha.items()):
        pairs = list(zip(layouts["serial"], layouts["split"]))
        diffs = [b["time_to_results"] - a["time_to_results"] for a, b in pairs]
        keys = {coverage_key(r) for r in layouts["serial"] + layouts["split"]}
        unreadable = any(c.get("unreadable") for r in layouts["serial"] + layouts["split"] for c in r["coverage"].values())
        summary = {}
        for layout in ("serial", "split"):
            runs = layouts[layout]
            summary[layout] = {
                "runs": len(runs),
                "median_time_to_results": median(r["time_to_results"] for r in runs),
                "median_longest_queue": median(r["longest_queue"] for r in runs),
                "median_linux_runner_time": median(r["linux_runner_time"] for r in runs),
                "retried_runs": sum(1 for r in runs if (r["attempts"] or 1) > 1),
            }
        a, b = summary["serial"]["median_time_to_results"], summary["split"]["median_time_to_results"]
        ra, rb = summary["serial"]["median_linux_runner_time"], summary["split"]["median_linux_runner_time"]
        commits.append({
            "sha": sha, "pairs": [{"serial": x["id"], "split": y["id"], "difference": d}
                                  for (x, y), d in zip(pairs, diffs)],
            "layouts": summary,
            "median_change": (b - a) if a is not None and b is not None else None,
            "median_pair_difference": median(diffs),
            "runner_time_change": (rb - ra) if ra is not None and rb is not None else None,
            "coverage_agrees": None if unreadable else len(keys) <= 1,
        })
    return commits


def fmt(value):
    return ct.duration(value)


def signed(value):
    if value is None:
        return "—"
    return ("+" if value > 0 else "−" if value < 0 else "±") + ct.duration(abs(value))


def unit_of(run):
    parts = []
    for version, c in sorted(run["coverage"].items()):
        unit = c["unit"]
        parts.append(f"{version}: {unit['ran']}/{unit['listed']}" if unit else f"{version}: —")
    return ", ".join(parts) or "—"


def runner_of(run):
    parts = []
    for version, c in sorted(run["coverage"].items()):
        n = len(c["runner_sections"] or [])
        parts.append(f"{version}: {n} sections, {'passed' if c['runner_passed'] else 'not passed'}")
    return ", ".join(parts) or "—"


def markdown(described, commits):
    lines = ["# Linux layout pilot (#359)", "",
             "| Run | Layout | Commit | Attempts | Results | Time to results | Longest queue | Linux runner time "
             "| Unit tests ran | Runner check | Left out |",
             "|---|---|---|---|---|---|---|---|---|---|---|"]
    for r in sorted(described, key=lambda r: (r.get("created_at") or "", r["id"])):
        results = ", ".join(f"{v}: {c}" for v, c in (r.get("results") or {}).items()) or "—"
        lines.append(f"| [{r['id']}]({r['url']}) | {r['layout'] or '—'} | {(r['sha'] or '—')[:12]} | {r['attempts']} "
                     f"| {results} | {fmt(r['time_to_results'])} | {fmt(r['longest_queue'])} "
                     f"| {fmt(r['linux_runner_time'])} | {unit_of(r)} | {runner_of(r)} | {r['excluded'] or ''} |")
    for c in commits:
        s, p = c["layouts"]["serial"], c["layouts"]["split"]
        agrees = {True: "the same in every run", False: "NOT the same in every run",
                  None: "unknown (a log could not be read)"}[c["coverage_agrees"]]
        lines += ["", f"## Commit {c['sha']}", "",
                  f"{len(c['pairs'])} pairs; coverage (unit tests ran, runner check sections): {agrees}.", "",
                  "| Layout | Runs | Median time to results | Median longest queue | Median Linux runner time | Runs retried |",
                  "|---|---|---|---|---|---|",
                  f"| serial | {s['runs']} | {fmt(s['median_time_to_results'])} | {fmt(s['median_longest_queue'])} "
                  f"| {fmt(s['median_linux_runner_time'])} | {s['retried_runs']} |",
                  f"| split | {p['runs']} | {fmt(p['median_time_to_results'])} | {fmt(p['median_longest_queue'])} "
                  f"| {fmt(p['median_linux_runner_time'])} | {p['retried_runs']} |", "",
                  f"- Change of the median time to results, split against serial: {signed(c['median_change'])}",
                  f"- Median of the differences per pair: {signed(c['median_pair_difference'])}",
                  f"- Change of the median Linux runner time per run: {signed(c['runner_time_change'])}",
                  "- Pairs (split minus serial): " + (", ".join(
                      f"{x['serial']}/{x['split']} {signed(x['difference'])}" for x in c["pairs"]) or "none")]
    if not commits:
        lines += ["", "No commit has a serial and a split run that can be compared."]
    return "\n".join(lines) + "\n"


def compare(args):
    run_ids = list(args.run)
    if args.runs:
        with open(args.runs) as f:
            run_ids += [r["id"] for r in json.load(f)["runs"]]
    if not run_ids:
        print("linux-layout-pilot: compare needs run ids or --runs", file=sys.stderr)
        return 2
    try:
        source = ct.Source(args.repo, replay=args.replay, gh=os.environ.get("LINUX_LAYOUT_PILOT_GH"))
        runs, _ = ct.list_runs(source, argparse.Namespace(run=[int(r) for r in run_ids]))
        analysed = {r["id"]: r for r in ct.analyse(source, runs, logs=False)}
        described = [describe(source, run, analysed[run["id"]]) for run in runs]
    except ct.Failure as e:
        print(f"linux-layout-pilot: {e}", file=sys.stderr)
        return 1
    commits = compare_runs(described)
    if args.record:
        source.write(args.record)
    if args.json:
        data = json.dumps({"runs": described, "commits": commits}, indent=1)
        if args.json == "-":
            print(data)
            return 0
        with open(args.json, "w") as f:
            f.write(data + "\n")
    sys.stdout.write(markdown(described, commits))
    return 0


def main(argv=None):
    parser = argparse.ArgumentParser(description="Runs and compares the Linux layout pilot of #359.")
    sub = parser.add_subparsers(dest="command", required=True)
    d = sub.add_parser("dispatch", help="start pairs of runs on one commit, one after the other")
    d.add_argument("--ref", required=True, help="the full SHA of the commit to check")
    d.add_argument("--pairs", type=int, default=3)
    d.add_argument("--first", choices=["serial", "split"], default="serial", help="the layout that starts the first pair")
    d.add_argument("--out", required=True, help="the JSON file of the runs, written after each run")
    d.add_argument("--poll", type=float, default=300, help="seconds between looks at a running run")
    d.add_argument("--timeout", type=float, default=5400, help="seconds that one run may take")
    c = sub.add_parser("compare", help="compare the runs (only reads)")
    c.add_argument("run", nargs="*", help="run ids")
    c.add_argument("--runs", help="the file that dispatch wrote")
    c.add_argument("--repo", help="OWNER/NAME (default: the repository of the current directory)")
    c.add_argument("--json", metavar="FILE", help="also write the figures as JSON ('-': to standard output only)")
    c.add_argument("--record", metavar="FILE")
    c.add_argument("--replay", metavar="FILE")
    args = parser.parse_args(argv)
    try:
        return dispatch(args) if args.command == "dispatch" else compare(args)
    except Failure as e:
        print(f"linux-layout-pilot: {e}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
