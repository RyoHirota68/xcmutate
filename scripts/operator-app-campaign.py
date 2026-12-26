#!/usr/bin/env python3
"""Summarizes runs of xcmutate on app diffs per project, diff and operator, and exports one row per mutant.

    scripts/operator-app-campaign.py <campaign directory> [--json <file>|-] [--rows <file>] [--validation-rows <file>]

The campaign directory holds:

- runs.tsv: one run per line, tab-separated, with a header line: run, project, diff, purpose (`selection` or
  `validation`), repository, base, head, tool_version, test_settings, exclusions. Empty fields are missing.
- reports/<run>.json: the JSON report of the run (`--report-json`).
- journals/<run>.jsonl, optional: the run's journal (the `journal/observations.jsonl` of its work directory), for
  the order in which its mutants were settled. Without it, the order is missing.
- review.tsv, optional: one reviewed survivor per line, tab-separated, with a header line: project, diff, key, label
  (`actionable`, `equivalent` or `uncertain`), gap, reason, input. A line applies to the survivor of that key in the
  runs of that project and diff only, so that a label given on a validation diff never reaches a selection run. Mutants with the same gap in a project are one gap:
  one missing check that several mutants expose. An actionable survivor without a gap is a gap of its own.

The summary (Markdown on standard output) counts, per project, diff and operator, the mutants made, those that did
not compile (named by the compiler or found by bisection, and those removed with them, separately), reached,
detected (Killed, Crash, Timeout), survived (Accepted included, which counts as equivalent unless the review says
otherwise; one that never ran counts as not reached), not reached and unresolved (RunnerError, NotActivated, anything else). It separates the setup of each run
(generation, copy, builds, baseline, final baseline, the runs that start shared processes) from the time of the
mutants that ran in it; reused verdicts take no time and are left out of the timing. A run whose report covers only
part of its selection (the reasons of `incompleteReasons` in agent.json) is marked, and so is every verdict of the
rule that rests on it. A run continued with --resume holds the results of its earlier part without that part's setup:
it is marked. What the selection runs cost per gap comes from their wall-clock time (`totalSeconds`), a lower bound
when a run lacks it, was resumed or reused verdicts, and summed over shards for a merge of shards. A report of
`--only` or `--retry-unresolved` is refused. A journal whose header names another tool version, or a start after the
report's end, belongs to another run and gives no order. Each diff of a project has one run: a diff listed twice is refused. The review of the survivors of
the selection runs is counted per operator, with the distinct actionable gaps and the own time of the operator's
mutants per gap (a lower bound when some that ran have no time or verdicts were reused), and compared, over all projects and per project,
with the rule of docs/operators.md: at most 5% of the mutants fail to compile (a mutant removed with another one was
not built alone, so it may not compile either), at most 10% of the reached ones are equivalent (unreviewed survivors
may be), and a default changes only on at least 20 reached mutants. Validation runs are counted, but their review
labels are kept out of the summary and of the rows: they are for checking an order chosen from the selection runs.

--json writes the summary as JSON. --rows writes one JSON line per mutant of the selection runs and the validation
runs (the labels of the latter withheld); --validation-rows writes the rows of the validation runs with their labels.
A row's `kind` is how the summary counts the mutant (detected, survived, not-reached,
unresolved, compile-direct, compile-collateral), `shared_process` whether its verdict came from a shared process (null in a run without them), and `narrowed`
whether it rested on narrowed tests (`selectedTests`).
A value that the inputs do not hold is null, and each row lists such fields in `missing`.
"""
import argparse
import json
import re
import sys
from datetime import datetime
from collections import defaultdict
from pathlib import Path

DETECTED = {"Killed", "Crash", "Timeout"}
SURVIVED = {"Survived", "Accepted"}
LABELS = ("actionable", "equivalent", "uncertain")
RUN_FIELDS = ("run", "project", "diff", "purpose", "repository", "base", "head", "tool_version", "test_settings", "exclusions")
REVIEW_FIELDS = ("project", "diff", "key", "label", "gap", "reason", "input")
# The rule of docs/operators.md
MAX_COMPILE_FAILURES = 0.05
MAX_EQUIVALENT = 0.10
MIN_REACHED = 20


class InputError(Exception):
    pass


def read_tsv(path, fields):
    """The lines of a tab-separated file with a header line, as dictionaries; empty fields are None."""
    # With the number of each line in the file, comments and empty lines counted
    # Split on line feeds only, as the tool writes them: other line separators may stand inside a field
    lines = [(number, line.rstrip("\r")) for number, line in enumerate(path.read_text(encoding="utf-8").split("\n"), start=1) if line.strip() and not line.startswith("#")]
    if not lines:
        return []
    header = lines[0][1].split("\t")
    missing = [field for field in fields if field not in header]
    if missing:
        raise InputError(f"{path.name}: the header has no column {', '.join(missing)}")
    rows = []
    for number, line in lines[1:]:
        values = line.split("\t")
        row = {name: (values[index].strip() or None) if index < len(values) else None for index, name in enumerate(header)}
        row["_line"] = number
        rows.append(row)
    return rows


def category(result):
    """One of: compile-direct, compile-collateral, detected, survived, not-reached, unresolved."""
    status = result.get("status")
    if status == "CompileError":
        return "compile-collateral" if result.get("collateral") else "compile-direct"
    if status in DETECTED:
        return "detected"
    if status == "Accepted" and not result.get("attempts") and result.get("durationSeconds") is None:
        # Accepted takes the place of Survived and of NotReached: one that never ran was not reached
        return "not-reached"
    if status in SURVIVED:
        return "survived"
    if status == "NotReached":
        return "not-reached"
    return "unresolved"


def instant(text):
    """A time of the reports and journals (ISO 8601, `Z` or an offset, with or without fractions), or None."""
    if not isinstance(text, str):
        return None
    try:
        return datetime.fromisoformat(re.sub(r"\.\d+", "", text).replace("Z", "+00:00"))
    except ValueError:
        return None


def journal_order(path, report):
    """The place of each key in the order in which the journal settled the mutants (from 0), or None without a
    journal of this run. Read as the tool reads it (`Journal.load`): line by line up to the first line that does not
    decode, a later record of a key taking the place of an earlier one (a resumed run that ran a mutant again)."""
    if not path.exists():
        return None
    # A journal cut in the middle of a character is read up to there
    lines = path.read_text(encoding="utf-8", errors="replace").split("\n")
    records = []
    for line in lines:
        if not line.strip():
            continue
        try:
            records.append(json.loads(line))
        except json.JSONDecodeError:
            break
    header = next((record.get("header") for record in records if isinstance(record, dict) and record.get("header")), None)
    # A journal of another run in the same work directory (a later run starts a new one) says nothing about this one
    if not isinstance(header, dict) or header.get("toolVersion") != (report.get("tool") or {}).get("version"):
        return None
    started, finished = instant(header.get("startedAt")), instant(report.get("finishedAt"))
    if started is None or finished is None or started > finished:
        return None
    settled = [record["settled"]["key"] for record in records
               if isinstance(record, dict) and isinstance(record.get("settled"), dict) and record["settled"].get("key")]
    last = {key: index for index, key in enumerate(settled)}
    return {key: place for place, key in enumerate(sorted(last, key=last.get))}


def incomplete_reasons(report):
    """Why the report covers only part of its selection, as `incompleteReasons` of `agent.json` says it
    (Reporters.swift); empty when it covers all of it. The reasons of `--retry-unresolved` are left out: a campaign
    run is never one."""
    results = report.get("results", [])
    reasons = []
    if report.get("interrupted"):
        reasons.append("timeLimit" if report.get("timeLimitReached") else "gateDecided" if report.get("gateDecidedEarly") else "interrupted")
    elif report.get("pendingKeys"):
        reasons.append("interrupted")
    if report.get("sampling"):
        reasons.append("sampled")
    if report.get("shard"):
        reasons.append("shard")
    if any(result.get("status") in ("RunnerError", "NotActivated") for result in results):
        reasons.append("unevaluated")
    if any(result.get("collateral") for result in results):
        reasons.append("collateral")
    if report.get("skippedFiles"):
        reasons.append("skippedFiles")
    if any(warning.get("kind") == "unknownKey" for warning in report.get("warnings", [])):
        reasons.append("unknownKeys")
    if report.get("checksNotRepeated"):
        reasons.append("checkNotRepeated")
    return reasons


def new_counts():
    return {"generated": 0, "compile_direct": 0, "compile_collateral": 0, "reached": 0, "detected": 0, "survived": 0,
            "not_reached": 0, "unresolved": 0, "seconds": 0.0, "timed": 0, "untimed": 0, "reused": 0}


def add(counts, kind, result):
    counts["generated"] += 1
    field = {"compile-direct": "compile_direct", "compile-collateral": "compile_collateral", "detected": "detected",
             "survived": "survived", "not-reached": "not_reached", "unresolved": "unresolved"}[kind]
    counts[field] += 1
    if kind in ("detected", "survived"):
        counts["reached"] += 1
    if result.get("reused"):
        counts["reused"] += 1
    elif kind in ("detected", "survived", "unresolved"):
        # Only mutants that ran have a time of their own; a reused verdict took none in this run
        duration = result.get("durationSeconds")
        if isinstance(duration, (int, float)):
            counts["seconds"] += duration
            counts["timed"] += 1
        else:
            counts["untimed"] += 1


def share(part, whole):
    return None if whole == 0 else part / whole


def percent(value):
    if value is None:
        return "–"
    value *= 100
    return f"{value:.0f}%" if value == 0 or value >= 10 else f"{value:.1f}%"


def seconds(value):
    return "–" if value is None else f"{value:.0f} s"


def judge(operator_counts, review, incomplete_runs):
    """The rule of docs/operators.md for one operator over the selection runs, with what the review leaves open."""
    reached = operator_counts["reached"]
    compile_share = share(operator_counts["compile_direct"], operator_counts["generated"])
    # A mutant removed with its declaration was not built on its own: it may not compile either
    compile_high = share(operator_counts["compile_direct"] + operator_counts["compile_collateral"], operator_counts["generated"])
    # A survivor that was not reviewed, or could not be settled, does not count as equivalent; it could still be one,
    # so those bound the share from above
    open_survivors = review["unreviewed"] + review["uncertain"]
    equivalent_low = share(review["equivalent"], reached)
    equivalent_high = share(review["equivalent"] + open_survivors, reached)
    if reached < MIN_REACHED:
        verdict = f"too few observations ({reached} reached, the rule needs {MIN_REACHED})"
    elif compile_share is not None and compile_share > MAX_COMPILE_FAILURES:
        verdict = f"revisit: {percent(compile_share)} do not compile (at most {percent(MAX_COMPILE_FAILURES)})"
    elif equivalent_low is not None and equivalent_low > MAX_EQUIVALENT:
        verdict = f"revisit: {percent(equivalent_low)} of the reached are equivalent (at most {percent(MAX_EQUIVALENT)})"
    elif compile_high is not None and compile_high > MAX_COMPILE_FAILURES:
        verdict = (f"unknown: up to {percent(compile_high)} may not compile ({operator_counts['compile_collateral']} removed with another "
                   f"mutant were not built alone; at most {percent(MAX_COMPILE_FAILURES)})")
    elif equivalent_high is not None and equivalent_high > MAX_EQUIVALENT:
        verdict = f"review incomplete: {open_survivors} unreviewed or uncertain survivors could put the equivalent share above {percent(MAX_EQUIVALENT)}"
    else:
        verdict = "meets the rule"
    if incomplete_runs:
        verdict += f" (on incomplete runs: {', '.join(incomplete_runs)})"
    return {"compile_share": compile_share, "compile_share_high": compile_high, "equivalent_low": equivalent_low,
            "equivalent_high": equivalent_high, "verdict": verdict}


def summarize(campaign):
    runs = read_tsv(campaign / "runs.tsv", RUN_FIELDS)
    if not runs:
        raise InputError("runs.tsv lists no run")
    seen, diffs = {}, {}
    for run in runs:
        if run["run"] in seen:
            raise InputError(f"runs.tsv lines {seen[run['run']]} and {run['_line']}: the run {run['run']} is listed twice")
        seen[run["run"]] = run["_line"]
        empty = [name for name in ("run", "project", "diff") if not run[name]]
        if empty:
            raise InputError(f"runs.tsv line {run['_line']}: no {', '.join(empty)}")
        # One run per diff: a second one would count its mutants twice, and a diff with both purposes would let the
        # labels of a validation run into the selection
        if (run["project"], run["diff"]) in diffs:
            raise InputError(f"runs.tsv lines {diffs[(run['project'], run['diff'])]} and {run['_line']}: the diff {run['diff']} of {run['project']} is listed twice")
        diffs[(run["project"], run["diff"])] = run["_line"]
        if run["purpose"] not in ("selection", "validation"):
            raise InputError(f"runs.tsv line {run['_line']}: purpose is `selection` or `validation`, not {run['purpose']!r}")
    review_path = campaign / "review.tsv"
    reviews = {}
    for row in read_tsv(review_path, REVIEW_FIELDS) if review_path.exists() else []:
        empty = [name for name in ("project", "diff", "key") if not row[name]]
        if empty:
            raise InputError(f"review.tsv line {row['_line']}: no {', '.join(empty)}")
        if row["label"] not in LABELS:
            raise InputError(f"review.tsv line {row['_line']}: label is one of {', '.join(LABELS)}, not {row['label']!r}")
        entry = (row["project"], row["diff"], row["key"])
        if entry in reviews:
            raise InputError(f"review.tsv lines {reviews[entry]['_line']} and {row['_line']}: the survivor {row['key']} of {row['diff']} is reviewed twice")
        reviews[entry] = row

    by_cell = defaultdict(new_counts)  # (project, diff, operator)
    by_operator = defaultdict(new_counts)  # selection runs only; also by (project, operator)
    review_counts = defaultdict(lambda: {label: 0 for label in LABELS} | {"unreviewed": 0})
    gaps_by_operator = defaultdict(set)
    all_gaps = set()
    run_costs = []
    rows, validation_rows = [], []
    used_reviews = set()

    for run in runs:
        report_path = campaign / "reports" / f"{run['run']}.json"
        if not report_path.exists():
            raise InputError(f"runs.tsv line {run['_line']}: no report {report_path.relative_to(campaign)}")
        report = json.loads(report_path.read_text(encoding="utf-8"))
        # A run of some keys only (`--only`, `--retry-unresolved`) is not a run of the diff
        if report.get("scope") in ("only", "retry"):
            raise InputError(f"{report_path.relative_to(campaign)}: a report of scope {report['scope']} holds only the mutants it was given; give the run of the whole diff")
        order = journal_order(campaign / "journals" / f"{run['run']}.jsonl", report)
        durations = report.get("durations") or {}
        # What the run spent outside the time of each mutant: the parts every report has (missing when absent), and
        # those that only some runs have (the final baseline, the runs without mutants that start shared processes)
        setup_parts = {name: durations.get(name) for name in ("generationSeconds", "copySeconds", "buildSeconds", "baselineSeconds")}
        optional_parts = [durations.get("finalBaselineSeconds"), (durations.get("breakdown") or {}).get("startupRunSeconds")]
        known_parts = [value for value in list(setup_parts.values()) + optional_parts if isinstance(value, (int, float))]
        incomplete = incomplete_reasons(report)
        # With --resume, the results hold those of the earlier part, whose setup is not in these durations
        resumed = report.get("resumedCount") or 0
        run_counts = new_counts()
        selection = run["purpose"] == "selection"
        for result in report.get("results", []):
            mutant = result.get("mutant") or {}
            key, operator = mutant.get("key"), mutant.get("operator") or "unknown"
            kind = category(result)
            add(run_counts, kind, result)
            add(by_cell[(run["project"], run["diff"], operator)], kind, result)
            review = reviews.get((run["project"], run["diff"], key))
            label = None
            gap = None
            if kind == "survived":
                if review:
                    used_reviews.add((run["project"], run["diff"], key))
                # A mutant that the project accepted (`Accepted`) was judged equivalent there, unless the review says otherwise
                label = review["label"] if review else "equivalent" if result.get("status") == "Accepted" else "unreviewed"
                if review and review["label"] == "actionable":
                    gap = (run["project"], review["gap"] or f"key:{key}")
            if selection:
                for group in (operator, (run["project"], operator)):
                    add(by_operator[group], kind, result)
                    if kind == "survived":
                        review_counts[group][label] += 1
                        if gap:
                            gaps_by_operator[group].add(gap)
                if gap:
                    all_gaps.add(gap)
            duration = result.get("durationSeconds")
            row = {
                "run": run["run"], "project": run["project"], "diff": run["diff"], "purpose": run["purpose"],
                "test_settings": run["test_settings"], "exclusions": run["exclusions"],
                "repository": run["repository"], "base": run["base"], "head": run["head"], "tool_version": run["tool_version"],
                "key": key, "operator": operator, "file": mutant.get("file"), "status": result.get("status"),
                "kind": kind, "shared_process": result.get("sharedProcess"), "narrowed": bool(result.get("selectedTests")),
                "duration_seconds": None if result.get("reused") or not isinstance(duration, (int, float)) else duration,
                "reused": bool(result.get("reused")), "collateral": bool(result.get("collateral")),
                "review_label": label if kind == "survived" else "not a survivor",
                "gap": gap[1] if gap else None,
                "execution_order": None if order is None else order.get(key),
            }
            # A mutant that did not run in this run (it did not compile, was not reached, or took over an earlier verdict)
            # has no time and no place in the order: those are not missing
            ran = kind in ("detected", "survived", "unresolved") and not row["reused"]
            row["missing"] = [name for name in ("repository", "base", "head", "tool_version", "test_settings", "exclusions", "key", "file", "duration_seconds", "execution_order")
                              if row[name] is None and (ran or name not in ("duration_seconds", "execution_order"))]
            if selection:
                rows.append(row)
            else:
                validation_rows.append(dict(row))
                rows.append(row | {"review_label": "withheld" if kind == "survived" else row["review_label"], "gap": None})
        setup = sum(known_parts) if known_parts else None
        run_costs.append({
            "run": run["run"], "project": run["project"], "diff": run["diff"], "purpose": run["purpose"],
            "test_settings": run["test_settings"], "exclusions": run["exclusions"],
            "merged_shards": report.get("mergedShards"),
            "total_seconds": durations.get("totalSeconds") if isinstance(durations.get("totalSeconds"), (int, float)) else None,
            "workers": durations.get("workers") if isinstance(durations.get("workers"), int) else None,
            "startup_run_seconds": (durations.get("breakdown") or {}).get("startupRunSeconds"),
            "startup_run_processes": (durations.get("breakdown") or {}).get("startupRunProcesses"),
            "recheck_mutants": (durations.get("breakdown") or {}).get("recheckMutants"),
            "parallel_workers": (durations.get("breakdown") or {}).get("workers"),
            "mutant_phase_seconds": durations.get("mutantPhaseSeconds") if isinstance(durations.get("mutantPhaseSeconds"), (int, float)) else None,
            "final_baseline_seconds": durations.get("finalBaselineSeconds") if isinstance(durations.get("finalBaselineSeconds"), (int, float)) else None,
            "setup_seconds": setup, "setup_missing": [name for name, value in setup_parts.items() if not isinstance(value, (int, float))],
            "builds": durations.get("buildCount"), "mutant_seconds": run_counts["seconds"], "timed": run_counts["timed"],
            "untimed": run_counts["untimed"], "reused": run_counts["reused"], "generated": run_counts["generated"],
            "order_observed": order is not None, "incomplete": incomplete, "resumed": resumed,
        })

    def incomplete_runs(project=None):
        return [f"{cost['run']} ({', '.join(cost['incomplete'])})" for cost in run_costs
                if cost["purpose"] == "selection" and cost["incomplete"] and project in (None, cost["project"])]
    operators, by_project = {}, []
    for group, counts in sorted(by_operator.items(), key=lambda item: (isinstance(item[0], tuple), item[0])):
        review = review_counts[group]
        gaps = len(gaps_by_operator[group])
        # From the mutants' own times: a lower bound when some that ran have none, or verdicts were taken over from an
        # earlier run instead of running
        data = counts | {"review": dict(review), "distinct_gaps": gaps,
                         "seconds_per_gap": counts["seconds"] / gaps if gaps else None,
                         "seconds_per_gap_is_lower_bound": counts["untimed"] > 0 or counts["reused"] > 0}
        if isinstance(group, tuple):
            by_project.append({"project": group[0], "operator": group[1]} | data | judge(counts, review, incomplete_runs(group[0])))
        else:
            operators[group] = data | judge(counts, review, incomplete_runs())
    selection_runs = [cost for cost in run_costs if cost["purpose"] == "selection"]
    setup_total = sum(cost["setup_seconds"] or 0 for cost in selection_runs)
    mutant_total = sum(cost["mutant_seconds"] for cost in selection_runs)
    # What the runs cost is their wall-clock time: the mutants' own times leave out the runs without mutants between
    # them, the start of shared processes and the earlier runs of a rechecked mutant, and with several workers they
    # add up worker time
    wall_total = sum(cost["total_seconds"] or 0 for cost in selection_runs)
    # Lower: a run without its time, a resumed one, one that reused verdicts instead of running them. Higher: a merge of
    # shards, whose times are added up over shards that ran side by side
    wall_partial = any(cost["total_seconds"] is None or cost["resumed"] or cost["reused"] for cost in selection_runs)
    wall_summed = any(cost["merged_shards"] for cost in selection_runs)
    return {
        "cells": [{"project": project, "diff": diff, "operator": operator} | counts
                  for (project, diff, operator), counts in sorted(by_cell.items())],
        "operators": operators,
        "operators_by_project": by_project,
        "runs": run_costs,
        "gaps": {"distinct": len(all_gaps), "setup_seconds": setup_total, "mutant_seconds": mutant_total,
                 "total_seconds": wall_total, "total_partial": wall_partial, "total_summed_over_shards": wall_summed,
                 "seconds_per_gap": wall_total / len(all_gaps) if all_gaps else None},
        "reviews_not_found": sorted("\t".join(entry) for entry in set(reviews) - used_reviews),
    }, rows, validation_rows


def markdown(summary):
    out = ["# Operators on app diffs", ""]
    out += ["## Runs", "", "| Run | Project | Diff | Purpose | Run time | Setup | Builds | Mutants | Mutant time (timed / untimed / reused) | Order | Incomplete |",
            "|---|---|---|---|---:|---:|---:|---:|---|---|---|"]
    for cost in summary["runs"]:
        notes = ([f"no {', '.join(cost['setup_missing'])}"] if cost["setup_missing"] else []) \
            + ([f"without the earlier part of {cost['resumed']} resumed mutants"] if cost["resumed"] else []) \
            + ([f"summed over {cost['merged_shards']} shards"] if cost["merged_shards"] else [])
        setup = seconds(cost["setup_seconds"]) + (f" ({'; '.join(notes)})" if notes else "")
        out.append(f"| {cost['run']} | {cost['project']} | {cost['diff']} | {cost['purpose']} | {seconds(cost['total_seconds'])} | {setup} | {cost['builds'] if cost['builds'] is not None else '–'} "
                   f"| {cost['generated']} | {seconds(cost['mutant_seconds'])} ({cost['timed']} / {cost['untimed']} / {cost['reused']}) | {'observed' if cost['order_observed'] else 'missing'} | {', '.join(cost['incomplete']) or 'no'} |")
    out += ["", "## Per project, diff and operator", "",
            "| Project | Diff | Operator | Made | CompileError (own / removed with it) | Reached | Detected | Survived | NotReached | Unresolved |",
            "|---|---|---|---:|---|---:|---:|---:|---:|---:|"]
    for cell in summary["cells"]:
        out.append(f"| {cell['project']} | {cell['diff']} | {cell['operator']} | {cell['generated']} | {cell['compile_direct']} / {cell['compile_collateral']} "
                   f"| {cell['reached']} | {cell['detected']} | {cell['survived']} | {cell['not_reached']} | {cell['unresolved']} |")
    out += ["", "## Per operator, selection runs", "",
            "| Operator | Made | Own CompileError | Reached | Survived: actionable / equivalent / uncertain / unreviewed | Distinct gaps | Own time of its mutants per gap | Equivalent of reached | Rule |",
            "|---|---:|---:|---:|---|---:|---:|---|---|"]
    for operator, data in summary["operators"].items():
        review = data["review"]
        equivalent = percent(data["equivalent_low"]) if data["equivalent_low"] == data["equivalent_high"] else f"{percent(data['equivalent_low'])} to {percent(data['equivalent_high'])}"
        compiled = percent(data["compile_share"]) if data["compile_share"] == data["compile_share_high"] else f"{percent(data['compile_share'])} to {percent(data['compile_share_high'])}"
        out.append(f"| {operator} | {data['generated']} | {data['compile_direct']} ({compiled}) | {data['reached']} "
                   f"| {review['actionable']} / {review['equivalent']} / {review['uncertain']} / {review['unreviewed']} | {data['distinct_gaps']} "
                   f"| {('≥ ' if data['seconds_per_gap_is_lower_bound'] and data['seconds_per_gap'] is not None else '') + seconds(data['seconds_per_gap'])} | {equivalent} | {data['verdict']} |")
    out += ["", "## Per project and operator, selection runs", "",
            "| Project | Operator | Reached | Survived: actionable / equivalent / uncertain / unreviewed | Distinct gaps | Equivalent of reached | Rule |",
            "|---|---|---:|---|---:|---|---|"]
    for data in summary["operators_by_project"]:
        review = data["review"]
        equivalent = percent(data["equivalent_low"]) if data["equivalent_low"] == data["equivalent_high"] else f"{percent(data['equivalent_low'])} to {percent(data['equivalent_high'])}"
        out.append(f"| {data['project']} | {data['operator']} | {data['reached']} | {review['actionable']} / {review['equivalent']} / {review['uncertain']} / {review['unreviewed']} "
                   f"| {data['distinct_gaps']} | {equivalent} | {data['verdict']} |")
    gaps = summary["gaps"]
    partial = [cost["run"] for cost in summary["runs"] if cost["purpose"] == "selection" and (cost["total_seconds"] is None or cost["resumed"] or cost["reused"])]
    summed = [cost["run"] for cost in summary["runs"] if cost["purpose"] == "selection" and cost["merged_shards"]]
    out += ["", f"Distinct actionable gaps in the selection runs: {gaps['distinct']}; the runs took {seconds(gaps['total_seconds'])} "
            f"(setup {seconds(gaps['setup_seconds'])}, mutants' own time {seconds(gaps['mutant_seconds'])}), {seconds(gaps['seconds_per_gap'])} per gap"
            + (f" (a lower bound: {', '.join(partial)} did not time all of its mutants here: missing time, resumed or reused)" if partial else "")
            + (f" (with the times of the shards of {', '.join(summed)} added up, though they ran side by side)" if summed else "") + "."]
    if summary["reviews_not_found"]:
        out += ["", f"Review lines that name no survivor of the runs: {len(summary['reviews_not_found'])}."]
    return "\n".join(out) + "\n"


def write_rows(path, rows):
    with open(path, "w", encoding="utf-8") as handle:
        for row in rows:
            handle.write(json.dumps(row, sort_keys=True) + "\n")


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("campaign", type=Path)
    parser.add_argument("--json")
    parser.add_argument("--rows")
    parser.add_argument("--validation-rows")
    arguments = parser.parse_args()
    try:
        summary, rows, validation_rows = summarize(arguments.campaign)
    except (InputError, OSError, json.JSONDecodeError, UnicodeDecodeError) as error:
        print(f"operator-app-campaign: {error}", file=sys.stderr)
        return 1
    if arguments.rows:
        write_rows(arguments.rows, rows)
    if arguments.validation_rows:
        write_rows(arguments.validation_rows, validation_rows)
    if arguments.json == "-":
        print(json.dumps(summary, indent=2, sort_keys=True))
        return 0
    if arguments.json:
        Path(arguments.json).write_text(json.dumps(summary, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    print(markdown(summary), end="")
    return 0


if __name__ == "__main__":
    sys.exit(main())
