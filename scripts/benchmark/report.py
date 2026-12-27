#!/usr/bin/env python3
"""Summarizes the runs of scripts/benchmark-xcmutate.sh and checks them against expected.json.

    scripts/benchmark/report.py <output-dir>

Reads <output-dir>/expected.json and <output-dir>/runs/<part>-<config>-<round>/<phase>/ (run.json, xcmutate.json,
progress.jsonl), and writes <output-dir>/summary.md and summary.json. Exits with 1 when any of these holds, and says
which run and which edit:

- a run failed: its exit status is not 0, its JSON report is missing or cannot be read, or the copy of the fixture or
  the assertion could not be made;
- a run's edits are not those of expected.json: an edit is missing, extra, or appears more than once (edits are
  joined by path, line, column, original text and replacement);
- a verdict differs from expected.json (before the assertion for the runs cold and repeat, after it for the run
  assertion). Verdicts are kept as the report gives them: a Crash, a Timeout or a RunnerError is not read as Killed.

A failed run has no time in the medians, and a group (part, configuration, phase) with a failed run gets no median at
all, so a run that stopped early cannot look like a faster one.
"""

import json
import os
import statistics
import sys
from collections import Counter, defaultdict

PHASES = ("cold", "repeat", "assertion")
PHASE_NAMES = ("build", "baseline", "mutants", "final baseline")


def load_json(path):
    try:
        with open(path) as f:
            return json.load(f), None
    except FileNotFoundError:
        return None, "missing"
    except (OSError, ValueError) as error:
        return None, "unreadable (%s)" % error


def edit_key(path, line, column, original, replacement):
    return (path, int(line), int(column), original, replacement)


def fmt_edit(key):
    path, line, column, original, replacement = key
    return "%s:%d:%d `%s` -> `%s`" % (path, line, column, original, replacement)


def report_edits(report):
    """(edit key, status, reused) of each result of an xcmutate JSON report."""
    out = []
    for result in report.get("results", []):
        m = result["mutant"]
        key = edit_key(m["file"], m["start"]["line"], m["start"]["column"], m["original"], m["replacement"])
        out.append((key, result["status"], bool(result.get("reused"))))
    return out


def phase_times(run_dir, total):
    phases = defaultdict(float)
    try:
        with open(os.path.join(run_dir, "progress.jsonl")) as f:
            for line in f:
                event = json.loads(line)
                if event.get("event") == "phaseEnd":
                    phases[event["phase"]] += event["seconds"]
    except (OSError, ValueError):
        return None
    out = {name: round(phases.get(name, 0.0), 1) for name in PHASE_NAMES}
    out["other"] = round(total - sum(out.values()), 1)
    return out


def check_run(run_dir, expected_edits, verdict_field):
    """One run: its time, verdicts and the problems found. A run with problems is not timed."""
    problems = []
    run, error = load_json(os.path.join(run_dir, "run.json"))
    if run is None:
        return {"problems": ["run.json is %s: the run did not finish" % error], "failed": True}
    total = round(run["end"] - run["start"], 1)
    entry = {"seconds": total, "exitStatus": run["exitStatus"], "failed": False}
    if run["exitStatus"] != 0:
        problems.append("exit status %s" % run["exitStatus"])
        entry["failed"] = True
    report, error = load_json(os.path.join(run_dir, "xcmutate.json"))
    if report is None or not isinstance(report.get("results"), list):
        problems.append("the JSON report is %s" % (error or "without results"))
        entry["failed"] = True
        entry["problems"] = problems
        return entry
    edits = report_edits(report)
    counts = Counter(key for key, _, _ in edits)
    expected = {edit_key(e["path"], e["line"], e["column"], e["original"], e["replacement"]): e[verdict_field]
                for e in expected_edits}
    for key in sorted(k for k, n in counts.items() if n > 1):
        problems.append("duplicate edit (%d times): %s" % (counts[key], fmt_edit(key)))
    for key in sorted(set(expected) - set(counts)):
        problems.append("missing edit: %s" % fmt_edit(key))
    for key in sorted(set(counts) - set(expected)):
        problems.append("extra edit: %s" % fmt_edit(key))
    verdicts = {}
    for key, status, reused in edits:
        verdicts[fmt_edit(key)] = status
        if key in expected and status != expected[key]:
            problems.append("verdict %s, expected %s: %s" % (status, expected[key], fmt_edit(key)))
    entry["verdicts"] = verdicts
    entry["counts"] = dict(sorted(Counter(status for _, status, _ in edits).items()))
    entry["reused"] = sum(1 for _, _, reused in edits if reused)
    entry["phases"] = phase_times(run_dir, total)
    if entry["phases"] is None:
        problems.append("progress.jsonl is missing or unreadable")
    entry["problems"] = problems
    return entry


def group_runs(out_dir):
    """{(part, config): {round: run_dir}} from the names <part>-<config>-<round> under runs/."""
    groups = defaultdict(dict)
    runs_dir = os.path.join(out_dir, "runs")
    for name in sorted(os.listdir(runs_dir)) if os.path.isdir(runs_dir) else []:
        part, _, rest = name.partition("-")
        config, _, round_text = rest.rpartition("-")
        if not part or not config or not round_text.isdigit():
            continue
        groups[(part, config)][int(round_text)] = os.path.join(runs_dir, name)
    return groups


def median(values):
    return round(statistics.median(values), 1) if values else None


def summarize(out_dir):
    expected, error = load_json(os.path.join(out_dir, "expected.json"))
    if expected is None:
        return {"problems": ["expected.json is %s" % error], "parts": {}}
    problems = []
    parts = {}
    groups = group_runs(out_dir)
    if not groups:
        problems.append("no runs under %s" % os.path.join(out_dir, "runs"))
    for (part, config), rounds in sorted(groups.items()):
        spec = expected["parts"].get(part)
        if spec is None:
            problems.append("%s-%s: no part %r in expected.json" % (part, config, part))
            continue
        configs = parts.setdefault(part, {"description": spec.get("description", ""), "configs": {}})["configs"]
        phases = {}
        for phase in PHASES:
            runs = []
            for round_number, run_dir in sorted(rounds.items()):
                label = "%s-%s-%d/%s" % (part, config, round_number, phase)
                for marker in ("setup-failed.json", "assertion-failed.json"):
                    if os.path.exists(os.path.join(run_dir, marker)) and (
                            marker == "setup-failed.json" or phase == "assertion"):
                        info, _ = load_json(os.path.join(run_dir, marker))
                        runs.append({"round": round_number, "failed": True,
                                     "problems": [(info or {}).get("error", marker)]})
                        break
                else:
                    entry = check_run(os.path.join(run_dir, phase), spec["edits"],
                                      "after" if phase == "assertion" else "before")
                    entry["round"] = round_number
                    runs.append(entry)
                for problem in runs[-1]["problems"]:
                    problems.append("%s: %s" % (label, problem))
            good = [r for r in runs if not r["problems"]]
            complete = len(good) == len(runs) and runs
            phases[phase] = {
                "runs": runs,
                "n": len(runs),
                "medianSeconds": median([r["seconds"] for r in good]) if complete else None,
                "medianPhases": ({name: median([r["phases"][name] for r in good])
                                  for name in PHASE_NAMES + ("other",)} if complete else None),
                "failedRuns": len(runs) - len(good),
            }
        configs[config] = phases
    return {"problems": problems, "parts": parts}


def fmt_seconds(value):
    return "—" if value is None else "%.0f" % value


def markdown(summary, environment):
    lines = ["# xcmutate on Fixtures/Benchmark", ""]
    if environment:
        lines += ["```", environment.rstrip(), "```", ""]
    for part, info in summary["parts"].items():
        lines += ["## %s" % part, "", info["description"], ""]
        lines += ["| Configuration | Run | Times (s), by round | Median (s) | n | Median phases (s) | Verdicts | Reused |",
                  "|---|---|---|---|---|---|---|---|"]
        for config, phases in info["configs"].items():
            for phase in PHASES:
                p = phases[phase]
                times = ", ".join("—" if r.get("problems") else fmt_seconds(r.get("seconds")) for r in p["runs"])
                counts = sorted({json.dumps(r.get("counts", {}), sort_keys=True) for r in p["runs"] if "counts" in r})
                verdicts = "; ".join(", ".join("%d %s" % (n, s) for s, n in json.loads(c).items()) for c in counts)
                reused = ", ".join(str(r["reused"]) for r in p["runs"] if "reused" in r)
                mp = p["medianPhases"]
                phase_text = ", ".join("%s %s" % (k, fmt_seconds(v)) for k, v in mp.items()) if mp else "—"
                median_text = fmt_seconds(p["medianSeconds"])
                if p["failedRuns"]:
                    median_text = "— (%d of %d runs failed)" % (p["failedRuns"], p["n"])
                lines.append("| %s | %s | %s | %s | %d | %s | %s | %s |"
                             % (config, phase, times, median_text, p["n"], phase_text, verdicts or "—", reused or "—"))
        lines.append("")
    lines += ["## Problems", ""]
    lines += ["- %s" % p for p in summary["problems"]] or ["None: every run passed, with the edits and verdicts of "
                                                           "expected.json."]
    return "\n".join(lines) + "\n"


def main(argv):
    if len(argv) != 2:
        print(__doc__.strip().splitlines()[2].strip(), file=sys.stderr)
        return 64
    out_dir = argv[1]
    summary = summarize(out_dir)
    try:
        with open(os.path.join(out_dir, "environment.txt")) as f:
            environment = f.read()
    except OSError:
        environment = ""
    with open(os.path.join(out_dir, "summary.json"), "w") as f:
        json.dump(summary, f, indent=2, sort_keys=True)
        f.write("\n")
    text = markdown(summary, environment)
    with open(os.path.join(out_dir, "summary.md"), "w") as f:
        f.write(text)
    print(text, end="")
    return 1 if summary["problems"] else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
