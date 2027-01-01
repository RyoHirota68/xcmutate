#!/usr/bin/python3
"""The minutes of each regression fixture, measured in runs of .github/workflows/regressions.yml, for the weights that
scripts/regression-batches.py plans the batches with.

    scripts/regression-minutes.py fetch [--out DIR] [--limit N]          # records recent runs (needs gh), one file each
    scripts/regression-minutes.py weights [--recordings DIR] [--out FILE] # a weight map from the records; plans before/after
    scripts/regression-minutes.py replay [--recordings DIR] [--json FILE] # each run planned with only earlier runs' data

`fetch` lists the completed runs of regressions.yml and writes, for each run not recorded yet, DIR/run-<id>.json
(default .build/regression-minutes): the run's conclusion, title, attempt and times; the plan, from the lines
"batch N: ..." of the job `plan`; for each batch, its job's times, runner image and Xcode version (from the job's log)
and its results (the artifact regression-results-<N>, whose minutes are those of each fixture's
scripts/verify-regressions.sh, without the job's queue and setup); and the git tree of each fixture's directory at the
run's commit, with a hash of each fixture's runs in scripts/verify-regressions.sh. A run that did not succeed is recorded without the rest, and a batch whose artifact has expired (after
14 days) without results. When a call that a run needs fails (a log, an artifact, the fixtures' trees), the run is not
recorded, and the next `fetch` tries it again. A file already there is kept, except one of an earlier attempt of the run. Only `fetch`
needs the network; the others read the records.

A record counts only when the run was of `main` (--all-branches: of any branch; a pull request's branch may
change the tool that the fixtures run), succeeded, checked every fixture (not a run of one fixture, `fixture` input), and
its plan and results agree: every fixture planned once, with exactly one result in its batch, passed with exit status
0 and a finite number of minutes, 0 or more, and the runner image and Xcode of each batch known. The others are listed
with the reason. Two records of one run count once, the later attempt; a re-run batch's artifact replaces its first
one, so a run gives at most one sample per fixture.

`weights` takes, for each fixture of Fixtures/Regression, the samples of the counted runs that were measured on the
same runner image and Xcode as the newest counted run (or --image and --xcode) and with the fixture's directory, and its
runs in scripts/verify-regressions.sh (the body of its `fixture_<name>()`), as in the tree at --ref (default HEAD; a fixture not committed there has no samples; outside a git repository, the
fixture's directory as in the newest record that has it). With at least
--min-samples (default 3) of the newest --window (default 5) such samples, the fixture's minutes become their median;
otherwise it keeps its minutes in MINUTES of regression-batches.py, or the fallback there when it has none. A name
that only the records have (a fixture removed or renamed) is left out. It prints a JSON document: "minutes", the map
of every fixture, and for each fixture where the minutes
came from, with the samples and their runs. --map FILE writes the map alone, without the fixtures that only have the
fallback (the plan then lists them as not measured), which
`regression-batches.py plan --minutes FILE` reads; on stderr come the plan with the current minutes and that plan
with these, both from regression-batches.py.

`replay` takes the counted runs in the order they were measured and plans each one's fixtures, in as many batches as
it had, twice: with the current MINUTES, and with the weights that `weights` would have made from the runs before it
only (on the toolchain of the newest of them). Both are measured with that run's own minutes: the longest batch, the difference between the longest and the
shortest, and the fixture-minutes of all batches. It also shows the plan as it ran and, for reference, the plan made
from the run's own minutes (in-sample, the lowest longest batch the algorithm reaches), and apart from those the
run's elapsed time and the queue delay of its batches. The last line says whether the records support new weights:
at least 3 runs of two or more batches that the new weights planned differently, the longest batch never longer than
with the current minutes in them and shorter in total. It never changes MINUTES; adopting a weight map is a reviewed change of MINUTES
(docs/development/regression-batches.md).
"""
import argparse
import hashlib
import importlib.util
import io
import json
import math
import os
import re
import statistics
import subprocess
import sys
import tempfile
import zipfile

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
FIXTURES = os.path.join(REPO, "Fixtures", "Regression")
RECORDINGS = os.path.join(REPO, ".build", "regression-minutes")
GITHUB_REPO = os.environ.get("XCMUTATE_REPO", "RyoHirota68/xcmutate")
WORKFLOW = "regressions.yml"
FORMAT = 1
WINDOW = 5
MIN_SAMPLES = 3
# Runs with a changed weight that replay needs before it supports new weights
MIN_HELD_OUT = 3

_spec = importlib.util.spec_from_file_location("regression_batches", os.path.join(REPO, "scripts", "regression-batches.py"))
batches_module = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(batches_module)
MINUTES = batches_module.MINUTES
FALLBACK_MINUTES = batches_module.FALLBACK_MINUTES
NAME = batches_module.NAME

PLAN_LINE = re.compile(r"^batch (\d+): (\S.*?) \(about ([0-9.]+) min, timeout (\d+) min")
ONLY_LINE = re.compile(r"^only (\S+): a run to look into one fixture")
ALLOW_ESCAPES = "--allow-escape-sequences"
TIMESTAMP = re.compile(r"^\d{4}-\d\d-\d\dT[0-9:.]+Z ")


# --- Reading the records (offline) ---------------------------------------------------------------------------------

class Run:
    """A counted run: its samples by fixture, each (minutes, (image, xcode), revision), and what replay shows."""

    def __init__(self, record):
        self.id = record["run"]
        self.attempt = record.get("attempt", 1)
        self.title = record.get("title", "")
        self.plan = [list(b["fixtures"]) for b in record["plan"]["batches"]]
        self.planned_minutes = [b.get("minutes") for b in record["plan"]["batches"]]
        # A fixture's revision: the git tree of its directory, and its runs in scripts/verify-regressions.sh
        runs = record.get("runs") or {}
        self.revisions = {n: revision_key(t, runs.get(n)) for n, t in (record.get("revisions") or {}).items()}
        self.samples = {}
        for b in record["plan"]["batches"]:
            job = record["jobs"][str(b["index"])]
            group = (job["image"], job["xcode"])
            for row in record["results"][str(b["index"])]:
                self.samples[row["fixture"]] = (float(row["minutes"]), group, self.revisions.get(row["fixture"]))
        jobs = [record["jobs"][str(b["index"])] for b in record["plan"]["batches"]]
        self.measured_at = max((j.get("completed_at") or "" for j in jobs), default="") or record.get("created_at", "")
        self.created_at = record.get("created_at", "")
        self.started_at = record.get("run_started_at", "")
        self.updated_at = record.get("updated_at", "")
        self.queue = [seconds_between(j.get("created_at"), j.get("started_at")) for j in jobs]
        groups = [(j["image"], j["xcode"]) for j in jobs]
        self.group = max(sorted(set(groups)), key=groups.count)

    def minutes(self):
        return {n: s[0] for n, s in self.samples.items()}


def revision_key(tree, runs):
    """What a sample must match: the fixture directory's git tree and, when known, the hash of its runs."""
    return f"{tree}:{runs}" if runs else tree


def runs_hashes(script):
    """The SHA-1 of the body of each `fixture_<name>()` of scripts/verify-regressions.sh (its runs), by name."""
    found = {}
    for m in re.finditer(r"^fixture_([A-Za-z0-9._-]+)\(\) \{\n(.*?)^\}", script or "", re.M | re.S):
        found[m.group(1)] = hashlib.sha1(m.group(2).encode()).hexdigest()
    return found


def seconds_between(start, end):
    from datetime import datetime
    try:
        a = datetime.fromisoformat(start.replace("Z", "+00:00"))
        b = datetime.fromisoformat(end.replace("Z", "+00:00"))
    except (AttributeError, ValueError):
        return None
    return (b - a).total_seconds()


def problem(record):
    """Why a record does not count, or None when it does."""
    if not isinstance(record, dict) or record.get("format") != FORMAT:
        return f"not a record of format {FORMAT}"
    if not isinstance(record.get("run"), int):
        return "no run id"
    if record.get("conclusion") != "success":
        return f"the run's conclusion was {record.get('conclusion') or 'unknown'}"
    plan = record.get("plan")
    if not isinstance(plan, dict) or not plan.get("batches"):
        return "no plan (the log of the job `plan` had no line \"batch N: ...\")"
    if plan.get("only") or "(only " in record.get("title", ""):
        return f"a run of one fixture ({plan.get('only') or record.get('title')})"
    planned = []
    for b in plan["batches"]:
        if not isinstance(b, dict) or not isinstance(b.get("index"), int) or not isinstance(b.get("fixtures"), list):
            return "a batch of the plan is not readable"
        for n in b["fixtures"]:
            if not isinstance(n, str) or not NAME.match(n):
                return f"the plan names {n!r}, not a fixture's name"
        planned += b["fixtures"]
    if len(planned) < 2:
        return "a plan of one fixture"
    twice = sorted({n for n in planned if planned.count(n) > 1})
    if twice:
        return "the plan names a fixture twice: " + ", ".join(twice)
    results, jobs = record.get("results") or {}, record.get("jobs") or {}
    seen = set()
    for b in plan["batches"]:
        key = str(b["index"])
        job = jobs.get(key)
        if not isinstance(job, dict) or job.get("conclusion") != "success":
            return f"batch {key}: its job did not succeed"
        if not job.get("image") or not job.get("xcode"):
            return f"batch {key}: runner image or Xcode unknown"
        rows = results.get(key)
        if not isinstance(rows, list):
            return f"batch {key}: no results (the artifact regression-results-{key} was missing or expired)"
        for row in rows:
            if not isinstance(row, dict):
                return f"batch {key}: a result is not readable"
            name = row.get("fixture")
            if name not in b["fixtures"]:
                return f"batch {key}: a result for {name!r}, which the batch did not plan"
            if name in seen:
                return f"{name}: more than one result"
            seen.add(name)
            if row.get("status") != "passed" or row.get("exit") != 0:
                return f"{name}: not passed"
            m = row.get("minutes")
            # 0.0: a fixture that took less than 3 seconds (the results round to 0.1)
            if isinstance(m, bool) or not isinstance(m, (int, float)) or not math.isfinite(m) or m < 0:
                return f"{name}: minutes {m!r} are not a finite number of 0 or more"
    missing = [n for n in planned if n not in seen]
    if missing:
        return "no result for " + ", ".join(missing)
    return None


def load(directory, branches=("main",), out=sys.stderr):
    """The counted runs of the records in `directory`, in the order they were measured; lists the others on `out`.
    Only runs of the branches `branches` count (None: of any branch)."""
    if not os.path.isdir(directory):
        raise SystemExit(f"{directory}: no records (scripts/regression-minutes.py fetch --out {directory})")
    best = {}
    for name in sorted(os.listdir(directory)):
        if not name.endswith(".json"):
            continue
        path = os.path.join(directory, name)
        try:
            with open(path) as f:
                record = json.load(f)
        except (OSError, ValueError) as e:
            print(f"{name}: left out: not readable ({e})", file=out)
            continue
        reason = problem(record)
        if not reason and branches is not None and record.get("head_branch") not in branches:
            reason = (f"a run of {record.get('head_branch') or 'an unknown branch'}, not of {', '.join(branches)} "
                      "(its code may not be what the batches run; --all-branches counts it)")
        if reason:
            print(f"{name}: left out: {reason}", file=out)
            continue
        earlier = best.get(record["run"])
        if earlier is None or record.get("attempt", 1) > earlier[1].get("attempt", 1):
            if earlier:
                print(f"{earlier[0]}: left out: attempt {earlier[1].get('attempt', 1)} of run {record['run']}, "
                      f"replaced by attempt {record.get('attempt', 1)}", file=out)
            best[record["run"]] = (name, record)
        else:
            print(f"{name}: left out: attempt {record.get('attempt', 1)} of run {record['run']}, replaced by attempt "
                  f"{earlier[1].get('attempt', 1)}", file=out)
    runs = [Run(r) for _, r in best.values()]
    return sorted(runs, key=lambda r: (r.measured_at, r.id))


# --- Weights -------------------------------------------------------------------------------------------------------

def weights(runs, names, current, group, revisions, window=WINDOW, min_samples=MIN_SAMPLES):
    """The weight map of the fixtures `names` from `runs` (in the order measured), as a document."""
    doc = {"minutes": {}, "fallback": FALLBACK_MINUTES,
           "basis": {"image": group[0] if group else None, "xcode": group[1] if group else None,
                     "window": window, "min_samples": min_samples}, "fixtures": {}}
    for n in names:
        target = revisions.get(n)
        samples = [(r.id, r.samples[n][0]) for r in runs
                   if n in r.samples and r.samples[n][1] == group and target is not None and r.samples[n][2] == target]
        recent = samples[-window:]
        entry = {"samples": len(recent), "runs": [i for i, _ in recent], "observed": [m for _, m in recent]}
        if len(recent) >= min_samples:
            value, entry["source"] = round(statistics.median(m for _, m in recent), 1), "measured"
        elif n in current:
            value, entry["source"] = float(current[n]), f"current (only {len(recent)} of {min_samples} samples)"
        else:
            value, entry["source"] = float(FALLBACK_MINUTES), f"fallback (only {len(recent)} of {min_samples} samples)"
        entry["minutes"] = value
        doc["minutes"][n] = value
        doc["fixtures"][n] = entry
    return doc


def tree_revisions(root, names, ref):
    """The git tree of each fixture's directory at `ref`, by name, a fixture not committed there left out; None when
    `root` is not in a git repository or git cannot run."""
    try:
        inside = subprocess.run(["git", "-C", root, "rev-parse", "--is-inside-work-tree"], capture_output=True,
                                text=True, timeout=30)
    except (OSError, subprocess.SubprocessError):
        return None
    if inside.returncode != 0 or inside.stdout.strip() != "true":
        return None
    resolved = subprocess.run(["git", "-C", root, "rev-parse", "--verify", "-q", f"{ref}^{{commit}}"], capture_output=True,
                              text=True, timeout=30)
    if resolved.returncode != 0:
        raise SystemExit(f"--ref {ref}: not a commit of the repository of {root}")
    script = subprocess.run(["git", "-C", root, "show", f"{ref}:./../../scripts/verify-regressions.sh"],
                            capture_output=True, text=True, timeout=30)
    runs = runs_hashes(script.stdout) if script.returncode == 0 else {}
    found = {}
    for n in names:
        try:
            out = subprocess.run(["git", "-C", root, "rev-parse", "--verify", "-q", f"{ref}:./{n}"],
                                 capture_output=True, text=True, timeout=30)
        except (OSError, subprocess.SubprocessError):
            break
        if out.returncode == 0 and out.stdout.strip():
            found[n] = revision_key(out.stdout.strip(), runs.get(n))
    return found


def batch_sums(plan_batches, minutes):
    return [round(sum(minutes[n] for n in b), 1) for b in plan_batches]


def plan_lists(names, count, minutes):
    return [b["fixtures"].split() for b in batches_module.plan(names, count, minutes)]


def describe(label, sums):
    return (f"{label}: {' / '.join(f'{s:g}' for s in sums)} min "
            f"(longest {max(sums):g}, difference {round(max(sums) - min(sums), 1):g})")


def command_weights(args):
    runs = load(args.recordings, None if args.all_branches else ("main",))
    names = batches_module.fixtures(args.root)
    if not runs:
        print("no counted run: every fixture keeps its current minutes", file=sys.stderr)
    group = (args.image or (runs[-1].group[0] if runs else None), args.xcode or (runs[-1].group[1] if runs else None))
    revisions = tree_revisions(args.root, names, args.ref)
    if revisions is None:
        # Without git: each fixture's newest recorded revision stands for the tree
        print("the fixtures are not in a git repository: the samples of each fixture's newest recorded revision count",
              file=sys.stderr)
        revisions = {}
        for n in names:
            newest = next((r.revisions.get(n) for r in reversed(runs) if r.revisions.get(n)), None)
            if newest:
                revisions[n] = newest
    else:
        for n in names:
            if n not in revisions:
                print(f"{n}: not committed at {args.ref}: no sample counts", file=sys.stderr)
    doc = weights(runs, names, MINUTES, group, revisions, args.window, args.min_samples)
    gone = sorted({n for r in runs for n in r.samples} - set(names))
    if gone:
        doc["left_out"] = {n: "not a fixture of the tree (removed or renamed)" for n in gone}
    text = json.dumps(doc, indent=1, sort_keys=True) + "\n"
    if args.out:
        with open(args.out, "w") as f:
            f.write(text)
    else:
        sys.stdout.write(text)
    print(f"basis: {len(runs)} counted run(s); image {group[0]}, Xcode {group[1]}; the median of at least "
          f"{args.min_samples} of the newest {args.window} samples", file=sys.stderr)
    for n in names:
        e = doc["fixtures"][n]
        old = MINUTES.get(n, FALLBACK_MINUTES)
        change = "" if e["minutes"] == old else f" (was {old:g})"
        print(f"  {n}: {e['minutes']:g}{change}, {e['source']}" + (f", runs {', '.join(map(str, e['runs']))}" if e["runs"] else ""),
              file=sys.stderr)
    # The plan before and after, as regressions.yml would make it: regression-batches.py plan, with --minutes after
    with tempfile.TemporaryDirectory() as scratch:
        map_file = args.map or os.path.join(scratch, "minutes.json")
        # Without the fixtures that only have the fallback, so that the plan lists them as not measured
        measured = {n: m for n, m in doc["minutes"].items() if not doc["fixtures"][n]["source"].startswith("fallback")}
        with open(map_file, "w") as f:
            json.dump(measured, f, indent=1, sort_keys=True)
            f.write("\n")
        for label, extra in (("before", []), ("after", ["--minutes", map_file])):
            out = subprocess.run([sys.executable, os.path.join(REPO, "scripts", "regression-batches.py"), "--root", args.root,
                                  "plan", "--batches", str(args.batches)] + extra, capture_output=True, text=True)
            if out.returncode != 0:
                print(f"{label}: regression-batches.py plan failed: {out.stdout}{out.stderr}", file=sys.stderr)
                return 1
            for line in out.stderr.splitlines():
                print(f"{label} {line}", file=sys.stderr)
    return 0


# --- Replay --------------------------------------------------------------------------------------------------------

def replay(runs, current=None, window=WINDOW, min_samples=MIN_SAMPLES):
    current = MINUTES if current is None else current
    rows = []
    for k, run in enumerate(runs):
        names = sorted(run.samples)
        count = len(run.plan)
        observed = run.minutes()
        # As `weights` would have made them before this run: the toolchain of the newest earlier run
        group = runs[k - 1].group if k else run.group
        candidate = weights(runs[:k], names, current, group, run.revisions, window, min_samples)["minutes"]
        changed = sorted(n for n in names if candidate[n] != float(current.get(n, FALLBACK_MINUTES)))
        plans = {"as run": run.plan, "current": plan_lists(names, count, current),
                 "candidate": plan_lists(names, count, candidate), "in-sample": plan_lists(names, count, observed)}
        row = {"run": run.id, "planned_differently": False, "attempt": run.attempt, "measured_at": run.measured_at, "batches": count,
               "image": run.group[0], "xcode": run.group[1], "changed": changed,
               "planned": run.planned_minutes, "total": round(sum(observed.values()), 1),
               "elapsed_minutes": None, "queue_minutes": None}
        for label, p in plans.items():
            sums = batch_sums(p, observed)
            row[label] = {"batches": [" ".join(b) for b in p], "minutes": sums, "longest": max(sums),
                          "difference": round(max(sums) - min(sums), 1)}
        # Evidence only when the new weights changed the plan of two or more batches
        # (the same groups of fixtures in another order or under other numbers are the same plan)
        groups = lambda p: sorted(sorted(b) for b in p)
        row["planned_differently"] = count > 1 and groups(plans["candidate"]) != groups(plans["current"])
        elapsed = seconds_between(run.started_at, run.updated_at)
        row["elapsed_minutes"] = None if elapsed is None else round(elapsed / 60, 1)
        queue = [q for q in run.queue if q is not None]
        row["queue_minutes"] = round(max(queue) / 60, 1) if queue else None
        rows.append(row)
    held = [r for r in rows if r["planned_differently"]]
    worse = [r["run"] for r in held if r["candidate"]["longest"] > r["current"]["longest"]]
    gain = round(sum(r["current"]["longest"] - r["candidate"]["longest"] for r in held), 1)
    if len(held) < MIN_HELD_OUT:
        verdict = (f"keep the current minutes: the new weights planned {len(held)} run(s) of two or more batches "
                   f"differently, {MIN_HELD_OUT} are needed")
        supported = False
    elif worse:
        verdict = "keep the current minutes: with the new weights the longest batch was longer in run(s) " + \
                  ", ".join(map(str, worse))
        supported = False
    elif gain <= 0:
        verdict = "keep the current minutes: the new weights did not shorten the longest batch"
        supported = False
    else:
        verdict = (f"the new weights shortened the longest batch by {gain:g} min in all over {len(held)} run(s) and "
                   "lengthened it in none: a weight map from `weights` may be proposed")
        supported = True
    return {"runs": rows, "held_out": len(held), "supported": supported, "verdict": verdict}


def command_replay(args):
    runs = load(args.recordings, None if args.all_branches else ("main",))
    result = replay(runs, window=args.window, min_samples=args.min_samples)
    for r in result["runs"]:
        planned = " / ".join(f"{m:g}" for m in r["planned"] if m is not None)
        print(f"run {r['run']} (attempt {r['attempt']}, {r['measured_at']}, {r['image']}, Xcode {r['xcode']}): "
              f"{r['batches']} batches, {r['total']:g} fixture-minutes")
        print("  " + describe("as run", r["as run"]["minutes"]) + (f"; planned {planned}" if planned else ""))
        print("  " + describe("current minutes", r["current"]["minutes"]))
        changed = f"{len(r['changed'])} changed: {', '.join(r['changed'])}" if r["changed"] else "none changed"
        if r["changed"] and not r["planned_differently"]:
            changed += " (the same plan: not counted)"
        print("  " + describe("weights from earlier runs", r["candidate"]["minutes"]) + f"; {changed}")
        print("  " + describe("in-sample (its own minutes, not held out)", r["in-sample"]["minutes"]))
        elapsed = "unknown" if r["elapsed_minutes"] is None else f"{r['elapsed_minutes']:g} min"
        queue = "unknown" if r["queue_minutes"] is None else f"up to {r['queue_minutes']:g} min"
        print(f"  workflow, apart from the above: elapsed {elapsed} (its last attempt), queue of the batches {queue}")
    if args.json:
        with open(args.json, "w") as f:
            json.dump(result, f, indent=1, sort_keys=True)
    print(result["verdict"])
    return 0


# --- Fetch (network) -----------------------------------------------------------------------------------------------

def gh(*args, binary=False):
    try:
        out = subprocess.run(["gh", *args], capture_output=True, timeout=300)
    except (OSError, subprocess.SubprocessError) as e:
        raise RuntimeError(f"gh {' '.join(args)}: {e}")
    if out.returncode != 0:
        raise RuntimeError(f"gh {' '.join(args)}: {out.stderr.decode(errors='replace').strip()}")
    return out.stdout if binary else out.stdout.decode(errors="replace")


def api(path, binary=False):
    return gh("api", path, binary=binary) if binary else json.loads(gh("api", path))


def log_lines(job_id):
    """The lines of a job's log without their timestamps; a log that cannot be read raises (the run is not recorded,
    so that the next fetch tries it again)."""
    path = f"repos/{GITHUB_REPO}/actions/jobs/{job_id}/logs"
    # gh 2.102 and later refuse to print a text answer that holds terminal escape sequences (a job's log holds the
    # colors of the script of each step) unless given the flag; an older gh answers "unknown flag" (#678). The text
    # is then the same as an older gh printed.
    try:
        text = gh("api", ALLOW_ESCAPES, path, binary=True).decode(errors="replace")
    except RuntimeError as e:
        if f"unknown flag: {ALLOW_ESCAPES}" not in str(e):
            raise
        text = api(path, binary=True).decode(errors="replace")
    return [TIMESTAMP.sub("", line) for line in text.splitlines()]


def parse_plan(lines):
    batches, only = [], ""
    for line in lines:
        m = PLAN_LINE.match(line)
        if m:
            batches.append({"index": int(m.group(1)), "fixtures": m.group(2).split(), "minutes": float(m.group(3)),
                            "timeout": int(m.group(4))})
        m = ONLY_LINE.match(line)
        if m:
            only = m.group(1)
    return {"batches": batches, "only": only} if batches else None


def parse_toolchain(lines):
    image = image_version = xcode = None
    for i, line in enumerate(lines):
        if image is None and line.startswith("Image: "):
            image = line[len("Image: "):].strip()
            if i + 1 < len(lines) and lines[i + 1].startswith("Version: "):
                image_version = lines[i + 1][len("Version: "):].strip()
        m = re.match(r"^Xcode (\d[0-9.]*)\s*$", line)
        if m:
            xcode = m.group(1)   # the last one: after "Select Xcode", if any
    return image, image_version, xcode


def record_run(run):
    record = {"format": FORMAT, "run": run["id"], "attempt": run.get("run_attempt", 1), "title": run.get("display_title", ""),
              "conclusion": run.get("conclusion"), "head_sha": run.get("head_sha"),
              "head_branch": run.get("head_branch"), "created_at": run.get("created_at"),
              "run_started_at": run.get("run_started_at"), "updated_at": run.get("updated_at")}
    if run.get("conclusion") != "success" or "(only " in record["title"]:
        return record
    artifacts = api(f"repos/{GITHUB_REPO}/actions/runs/{run['id']}/artifacts?per_page=100").get("artifacts", [])
    results = {a["name"][len("regression-results-"):]: a for a in artifacts
               if a["name"].startswith("regression-results-") and not a.get("expired")}
    if not results and not any(a["name"].startswith("regression-results-") for a in artifacts):
        record["note"] = "no artifact regression-results-*: not a run in batches"
        return record
    jobs = api(f"repos/{GITHUB_REPO}/actions/runs/{run['id']}/jobs?per_page=100").get("jobs", [])
    plan_job = next((j for j in jobs if j["name"] == "plan"), None)
    record["plan"] = parse_plan(log_lines(plan_job["id"])) if plan_job else None
    record["jobs"], record["results"] = {}, {}
    for j in jobs:
        m = re.match(r"^regressions \((\d+): ", j["name"])
        if not m:
            continue
        image, image_version, xcode = parse_toolchain(log_lines(j["id"]))
        record["jobs"][m.group(1)] = {"id": j["id"], "conclusion": j.get("conclusion"), "created_at": j.get("created_at"),
                                      "started_at": j.get("started_at"), "completed_at": j.get("completed_at"),
                                      "image": image, "image_version": image_version, "xcode": xcode}
    for index, artifact in results.items():
        data = api(f"repos/{GITHUB_REPO}/actions/artifacts/{artifact['id']}/zip", binary=True)
        with zipfile.ZipFile(io.BytesIO(data)) as z:
            record["results"][index] = json.loads(z.read(f"results-{index}.json"))
    tree = api(f"repos/{GITHUB_REPO}/contents/Fixtures/Regression?ref={run['head_sha']}")
    record["revisions"] = {e["name"]: e["sha"] for e in tree if e.get("type") == "dir"}
    script = gh("api", "-H", "Accept: application/vnd.github.raw",
                f"repos/{GITHUB_REPO}/contents/scripts/verify-regressions.sh?ref={run['head_sha']}")
    record["runs"] = runs_hashes(script)
    return record


def command_fetch(args):
    os.makedirs(args.out, exist_ok=True)
    try:
        runs = api(f"repos/{GITHUB_REPO}/actions/workflows/{WORKFLOW}/runs?status=completed&per_page={args.limit}")
    except (RuntimeError, ValueError) as e:
        raise SystemExit(f"the runs of {WORKFLOW} could not be listed: {e}")
    written = 0
    for run in runs.get("workflow_runs", []):
        path = os.path.join(args.out, f"run-{run['id']}.json")
        if os.path.exists(path):
            try:
                with open(path) as f:
                    if json.load(f).get("attempt", 1) >= run.get("run_attempt", 1):
                        continue
            except (OSError, ValueError):
                pass
        try:
            record = record_run(run)
        except (RuntimeError, ValueError, KeyError, zipfile.BadZipFile) as e:
            print(f"run {run['id']}: not recorded ({e})", file=sys.stderr)
            continue
        with open(path + ".tmp", "w") as f:
            json.dump(record, f, indent=1, sort_keys=True)
        os.replace(path + ".tmp", path)
        written += 1
        reason = problem(record)
        print(f"run {run['id']}: recorded" + (f", does not count: {reason}" if reason else ""), file=sys.stderr)
    print(f"{written} record(s) written to {args.out}", file=sys.stderr)
    return 0


def main(argv):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--root", default=FIXTURES, help=argparse.SUPPRESS)
    sub = parser.add_subparsers(dest="command", required=True)
    f = sub.add_parser("fetch")
    f.add_argument("--out", default=RECORDINGS)
    f.add_argument("--limit", type=int, default=50, help="the newest completed runs to look at (at most 100)")
    for name in ("weights", "replay"):
        p = sub.add_parser(name)
        p.add_argument("--recordings", default=RECORDINGS)
        p.add_argument("--window", type=int, default=WINDOW)
        p.add_argument("--min-samples", type=int, default=MIN_SAMPLES)
        p.add_argument("--all-branches", action="store_true", help="count runs of every branch, not only of main")
    w = sub.choices["weights"]
    w.add_argument("--out", help="the document, instead of stdout")
    w.add_argument("--map", help="also the map alone, as regression-batches.py plan --minutes reads it")
    w.add_argument("--ref", default="HEAD")
    w.add_argument("--image")
    w.add_argument("--xcode")
    w.add_argument("--batches", type=int, default=2)
    sub.choices["replay"].add_argument("--json")
    args = parser.parse_args(argv)
    if getattr(args, "min_samples", 1) < 1 or getattr(args, "window", 1) < getattr(args, "min_samples", 1):
        raise SystemExit("--min-samples must be 1 or more and --window at least --min-samples")
    if args.command == "fetch" and not 1 <= args.limit <= 100:
        raise SystemExit("--limit must be 1 to 100")
    return {"fetch": command_fetch, "weights": command_weights, "replay": command_replay}[args.command](args)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
