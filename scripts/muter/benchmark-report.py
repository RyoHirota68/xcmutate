#!/usr/bin/env python3
"""Summarizes the runs of scripts/benchmark-muter.sh: times, verdicts, and the mutants of the two tools side by side.

    scripts/muter/benchmark-report.py <output-dir>

Writes <output-dir>/summary.md and <output-dir>/summary.json, and prints the Markdown.

Mutants are matched by file name, line, column, original text and replacement. Both tools put the position of an
operator mutant at the start of the operator token, so `==` -> `!=` at the same place is the same edit. A mutant that
has no partner (another operator, another position, another replacement) is listed as made by one tool only.
"""
import json
import os
import re
import statistics
import sys
from collections import Counter, defaultdict

OUT = sys.argv[1]
RUNS = os.path.join(OUT, "runs")

# Muter's outcomes, in xcmutate's words. Muter counts `failed` and `runtimeError` as killed.
MUTER_STATUS = {
    "failed": "Killed",
    "runtimeError": "Killed",
    "passed": "Survived",
    "timeout": "Timeout",
    "buildError": "CompileError",
    "noCoverage": "NotReached",
}
DETECTED = {"Killed", "Timeout"}


def load_json(path):
    try:
        with open(path) as f:
            return json.load(f)
    except (OSError, ValueError):
        return None


def muter_mutants(report):
    out = []
    for file_report in report.get("fileReports", []):
        for applied in file_report.get("appliedOperators", []):
            point = applied["mutationPoint"]
            snap = applied.get("mutationSnapshot") or {}
            out.append({
                "file": os.path.basename(point.get("filePath", file_report.get("fileName", ""))),
                "line": point["position"]["line"],
                "column": point["position"]["column"],
                "operator": point.get("mutationOperatorId", ""),
                "original": snap.get("before", ""),
                "replacement": snap.get("after", ""),
                "status": MUTER_STATUS.get(applied["testSuiteOutcome"], applied["testSuiteOutcome"]),
                "rawStatus": applied["testSuiteOutcome"],
            })
    return out


def xcmutate_mutants(report):
    out = []
    for r in report.get("results", []):
        m = r["mutant"]
        out.append({
            "file": os.path.basename(m["file"]),
            "path": m["file"],
            "line": m["start"]["line"],
            "column": m["start"]["column"],
            "operator": m["operator"],
            "original": m["original"],
            # The only statement of a `case` has the replacement `break` (after 0.21.0); Muter's removal has ""
            "replacement": "" if m["operator"] in ("side-effect-removal", "closure-statement-removal")
            and m["replacement"] == "break" else m["replacement"],
            "status": r["status"],
            "rawStatus": r["status"],
        })
    return out


def verdict(m):
    """The verdict in xcmutate's words, with Muter's own word when it differs."""
    if m["rawStatus"] == m["status"]:
        return m["status"]
    return f"{m['status']} (Muter: `{m['rawStatus']}`)"


def key(m):
    return (m["file"], m["line"], m["column"], m["original"].strip(), m["replacement"].strip())


def muter_times(run_dir, total, run_end):
    """Muter's phases from the lines that scripts/muter/xcodebuild wrote. An invocation without an "end" line was
    stopped by Muter at its time limit; it is taken to end where the next one starts (or the run ends)."""
    starts, ends = [], {}
    try:
        with open(os.path.join(run_dir, "xcodebuild-times.tsv")) as f:
            for line in f:
                fields = line.rstrip("\n").split("\t")
                if fields[0] == "start":
                    starts.append((fields[1], fields[2], float(fields[3])))
                elif fields[0] == "end":
                    ends[fields[1]] = (float(fields[3]), int(fields[4]))
    except OSError:
        return {}
    starts.sort(key=lambda s: s[2])
    calls = []
    for i, (pid, action, t0) in enumerate(starts):
        if pid in ends:
            calls.append((action, t0, ends[pid][0], False))
        else:
            t1 = starts[i + 1][2] if i + 1 < len(starts) else run_end
            calls.append((action, t0, t1, True))
    sums = defaultdict(float)
    for action, t0, t1, _ in calls:
        sums[action] += t1 - t0
    mutants = [c for c in calls if c[0] == "test-without-building"]
    phases = {
        "coverage run": sums.get("coverage", 0.0),
        "build": sums.get("build-for-testing", 0.0),
        "baseline": sums.get("test", 0.0),
        "mutants": (max(c[2] for c in mutants) - min(c[1] for c in mutants)) if mutants else 0.0,
        "mutant runs": len(mutants),
        "mutant runs stopped at the time limit": sum(1 for c in mutants if c[3]),
    }
    phases["other"] = total - phases["coverage run"] - phases["build"] - phases["baseline"] - phases["mutants"]
    return phases


def xcmutate_times(run_dir, total):
    phases = defaultdict(float)
    try:
        with open(os.path.join(run_dir, "progress.jsonl")) as f:
            for line in f:
                event = json.loads(line)
                if event.get("event") == "phaseEnd":
                    phases[event["phase"]] += event["seconds"]
    except (OSError, ValueError):
        return {}
    out = {
        "build": phases.get("build", 0.0),
        "baseline": phases.get("baseline", 0.0),
        "mutants": phases.get("mutants", 0.0),
        "final baseline": phases.get("final baseline", 0.0),
    }
    out["other"] = total - sum(out.values())
    return out


def changed_lines(diff_path):
    """{file name: set of line numbers} added or changed in the later commit."""
    lines = defaultdict(set)
    current = None
    try:
        with open(diff_path) as f:
            for line in f:
                if line.startswith("+++ "):
                    current = os.path.basename(line[4:].strip())
                m = re.match(r"^@@ -\d+(?:,\d+)? \+(\d+)(?:,(\d+))? @@", line)
                if m and current:
                    start, count = int(m.group(1)), int(m.group(2) or 1)
                    lines[current].update(range(start, start + count))
    except OSError:
        pass
    return lines


def fmt(seconds):
    return f"{seconds:.0f}"


runs = []
for name in sorted(os.listdir(RUNS)) if os.path.isdir(RUNS) else []:
    run_dir = os.path.join(RUNS, name)
    meta = load_json(os.path.join(run_dir, "run.json"))
    if not meta:
        continue
    total = meta["end"] - meta["start"]
    run = dict(meta, dir=name, seconds=total)
    if meta["config"] == "muter":
        report = load_json(os.path.join(run_dir, "muter.json"))
        run["mutants"] = muter_mutants(report) if report else None
        run["phases"] = muter_times(run_dir, total, meta["end"])
    else:
        report = load_json(os.path.join(run_dir, "xcmutate.json"))
        run["mutants"] = xcmutate_mutants(report) if report else None
        run["phases"] = xcmutate_times(run_dir, total)
        if report:
            run["warnings"] = sorted({w.get("kind", "") for w in report.get("warnings", [])})
            run["tests"] = (report.get("baseline") or {}).get("testCount")
            conf = (report.get("durations") or {}).get("confirmation") or {}
            run["confirmation"] = {k: conf[k] for k in ("controlRuns", "repeatedRuns", "notConfirmed") if k in conf}
    runs.append(run)

md = []
summary = {"environment": open(os.path.join(OUT, "environment.txt")).read() if os.path.exists(os.path.join(OUT, "environment.txt")) else "",
           "parts": {}}
md.append("```")
md.append(summary["environment"].strip())
md.append("```")

diff_lines = changed_lines(os.path.join(OUT, "pr.diff"))

for part in ("smoke", "matched", "pr"):
    part_runs = [r for r in runs if r["part"] == part]
    if not part_runs:
        continue
    configs = []
    for r in sorted(part_runs, key=lambda r: (r["round"], r["start"])):
        if r["config"] not in configs:
            configs.append(r["config"])
    md.append(f"\n## {part}\n")
    md.append("| Configuration | Wall time per run (s), in run order | Median (s) | Phases, median (s) | Mutants | Verdicts (first run) | Exit |")
    md.append("|---|---|---:|---|---:|---|---|")
    part_summary = {}
    for config in configs:
        rs = sorted((r for r in part_runs if r["config"] == config), key=lambda r: r["round"])
        times = [r["seconds"] for r in rs]
        phase_names = [k for k in rs[0]["phases"] if not k.startswith("mutant runs")]
        phase_text = ", ".join(f"{k} {fmt(statistics.median(r['phases'].get(k, 0) for r in rs))}" for k in phase_names)
        first = rs[0]["mutants"] or []
        verdicts = Counter(m["status"] for m in first)
        same = all(sorted((key(m), m["status"]) for m in (r["mutants"] or [])) ==
                   sorted((key(m), m["status"]) for m in first) for r in rs)
        verdict_text = ", ".join(f"{k} {v}" for k, v in sorted(verdicts.items()))
        stopped = [r["phases"].get("mutant runs stopped at the time limit") for r in rs]
        if any(stopped):
            verdict_text += f"; runs stopped at Muter's time limit: {', '.join(str(n) for n in stopped)}"
        if len(rs) > 1:
            verdict_text += "; the same in every run" if same else "; **differs between runs**"
        md.append(f"| {config} | {', '.join(fmt(t) for t in times)} | {fmt(statistics.median(times))} | {phase_text} | "
                  f"{len(first)} | {verdict_text} | {', '.join(str(r['exitStatus']) for r in rs)} |")
        part_summary[config] = {
            "seconds": times, "median": statistics.median(times),
            "phases": [r["phases"] for r in rs], "mutants": len(first), "verdicts": dict(verdicts),
            "sameVerdictsInEveryRun": same, "exitStatus": [r["exitStatus"] for r in rs],
            "runs": [r["dir"] for r in rs],
            "tests": [r.get("tests") for r in rs], "warnings": [r.get("warnings") for r in rs],
            "confirmation": [r.get("confirmation") for r in rs],
        }
    summary["parts"][part] = part_summary

    # The mutants of the two tools side by side, from the first run of each.
    def first_run(config):
        rs = sorted((r for r in part_runs if r["config"] == config), key=lambda r: r["round"])
        return rs[0]["mutants"] if rs and rs[0]["mutants"] is not None else None

    muter = first_run("muter")
    for other in [c for c in configs if c != "muter"]:
        mine = first_run(other)
        if muter is None or mine is None:
            continue
        mk = {key(m): m for m in muter}
        xk = {key(m): m for m in mine}
        both = sorted(set(mk) & set(xk))
        only_muter = sorted(set(mk) - set(xk))
        only_x = sorted(set(xk) - set(mk))
        agree = [k for k in both if (mk[k]["status"] in DETECTED) == (xk[k]["status"] in DETECTED)
                 and mk[k]["status"] == xk[k]["status"]]
        disagree = [k for k in both if k not in agree]
        md.append(f"\n**Muter and {other}:** {len(both)} mutants made by both, {len(only_muter)} by Muter only, "
                  f"{len(only_x)} by {other} only. Verdicts of the shared mutants: {len(agree)} the same, {len(disagree)} different.\n")
        if disagree:
            md.append("| Mutant | Muter | " + other + " |")
            md.append("|---|---|---|")
            for k in disagree:
                md.append(f"| {k[0]}:{k[1]}:{k[2]} `{k[3]}` → `{k[4]}` | {mk[k]['rawStatus']} | {xk[k]['status']} |")
        part_summary.setdefault("comparison", {})[other] = {
            "both": len(both), "onlyMuter": [list(k) + [mk[k]["operator"], mk[k]["rawStatus"]] for k in only_muter],
            "onlyOther": [list(k) + [xk[k]["operator"], xk[k]["status"]] for k in only_x],
            "different": [list(k) + [mk[k]["rawStatus"], xk[k]["status"]] for k in disagree],
        }
        if part == "pr":
            def undetected(ms):
                return [m for m in ms if m["status"] not in DETECTED and m["status"] != "CompileError"]
            md.append(f"Undetected mutants (Survived, NotReached, not run) on changed lines and elsewhere in the changed files:\n")
            md.append("| Tool | On changed lines | Outside the diff | Mutants on changed lines | Outside the diff |")
            md.append("|---|---:|---:|---:|---:|")
            for name, ms in (("muter", muter), (other, mine)):
                on = [m for m in ms if m["line"] in diff_lines.get(m["file"], set())]
                off = [m for m in ms if m not in on]
                md.append(f"| {name} | {len(undetected(on))} | {len(undetected(off))} | {len(on)} | {len(off)} |")
            md.append("")
            md.append("| Undetected mutant | Tool | Verdict | Changed line |")
            md.append("|---|---|---|---|")
            for name, ms in (("muter", muter), (other, mine)):
                for m in sorted(undetected(ms), key=lambda m: (m["file"], m["line"], m["column"])):
                    md.append(f"| {m['file']}:{m['line']}:{m['column']} {m['operator']} `{m['original']}` → `{m['replacement']}` | "
                              f"{name} | {verdict(m)} | {'yes' if m['line'] in diff_lines.get(m['file'], set()) else 'no'} |")

text = "\n".join(md) + "\n"
with open(os.path.join(OUT, "summary.md"), "w") as f:
    f.write(text)
with open(os.path.join(OUT, "summary.json"), "w") as f:
    json.dump(summary, f, indent=2, sort_keys=True)
print(text)
