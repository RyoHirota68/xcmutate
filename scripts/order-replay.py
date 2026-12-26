#!/usr/bin/env python3
"""Replays measured runs of xcmutate offline in other orders of their mutants, to see whether an order would give a
reviewer more distinct actionable gaps before a time limit (#490). It changes nothing in the tool.

    scripts/order-replay.py --rows <rows.jsonl> --runs <summary.json> [--validation-rows <rows.jsonl>]
                            [--budget <seconds>]... [--gaps reviewed|survivors] [--confirm today|inline]
                            [--time own|wall] [--json <file>|-]

Inputs are the outputs of scripts/operator-app-campaign.py (#489): --rows, one JSON line per mutant (run, project,
diff, purpose, key, operator, status, duration_seconds, reused, review_label, gap, execution_order), and --runs, its
--json summary, of which `runs` gives each run's setup (`setup_seconds`: generation, copy, builds, baseline, the runs
that start shared processes) and wall-clock time (`total_seconds`). --validation-rows, the rows of the validation runs
with their labels, are scored and never learned from.

The model, one worker. Time counts from the start of the command: a run's setup first, then the mutants that ran, one
after another, each taking its measured time. Mutants that did not run (not reached, not compiled, a verdict taken over
by --reuse) are settled when the setup ends. A mutant is complete when its time has passed within the budget; the
others are pending, and a pending mutant is neither examined nor counted as a finding. A finding is a survivor
reviewed `actionable` (--gaps reviewed); its gap is the review's gap ID, or its key. --gaps survivors counts every
Survived mutant instead, with its declaration (the stable key without its operator and hash) as its gap: a proxy for
runs without a review, said in the output.

--confirm today keeps the queues of the tool: with shared processes (`Schedule.next`) a mutant whose tests passed in a
shared process waits for its confirmation in a new process until every mutant of the shared queue has been taken, so a
survivor's verdict comes after all the other mutants, whatever their order. --confirm inline gives each survivor its
verdict at its own place in the order: what a policy that confirmed survivors at once would give, before its costs
(a shared process to start again after each confirmation), which this replay does not know.

--time own uses each mutant's own time. The runs spend more than that in their mutant phase (the runs without mutants,
the controls, the rechecks before the last one, launches): --time wall scales each run's mutant times so that setup
and mutants add up to the run's wall-clock time, and the output says how much of the mutant phase the own times leave
out.

Orders, each a total order with ties broken by today's place and then the key:

- today: the order of the rows (the run's selection order; with --time-limit and --max-mutants, today's run order).
- recorded: the order in which the run's journal settled the mutants (`execution_order`); without it, today's.
- cheap-first: the median own time of the operator in the other diffs, lowest first.
- gap-rate: distinct gaps per second of the operator in the other diffs, highest first.
- boundary-first, condition-first: hypotheses, those operators first.

Estimates come only from the other diffs of the inputs (leave one diff out), never from the diff being ordered, and
never from a validation run (its times as well as its labels). A mutant without an estimate keeps today's place after those
that have one; without any estimate an order is today's.

A run is not replayed, and is listed with the reason, when its setup is missing or a mutant that ran has no time.
"""
import argparse
import json
import statistics
import sys
from collections import defaultdict
from pathlib import Path

DETECTED = {"Killed", "Crash", "Timeout"}
SURVIVED = {"Survived"}
# Statuses of mutants that ran in the mutant phase (Accepted ran too, and is not a finding)
RAN = DETECTED | SURVIVED | {"Accepted", "RunnerError", "NotActivated"}
CONDITION_OPERATORS = {"condition-negation", "condition-removal", "negation-removal", "logical-connector",
                       "equality-flip", "boolean-literal", "ternary-swap"}
ORDERS = ("today", "recorded", "cheap-first", "gap-rate", "boundary-first", "condition-first")


class InputError(Exception):
    pass


def read_rows(path):
    rows = []
    for number, line in enumerate(Path(path).read_text(encoding="utf-8").splitlines(), 1):
        if not line.strip():
            continue
        try:
            row = json.loads(line)
        except json.JSONDecodeError as error:
            raise InputError(f"{path} line {number}: {error}")
        for field in ("run", "diff", "key", "operator", "status"):
            if not row.get(field):
                raise InputError(f"{path} line {number}: no {field}")
        row["_place"] = len(rows)
        rows.append(row)
    return rows


def ran(row):
    return row["status"] in RAN and not row.get("reused")


def declaration(key):
    """The stable key without its operator and hash: path::declaration."""
    parts = key.split("::")
    return "::".join(parts[:-2]) if len(parts) >= 4 else key


def finding(row, gaps):
    """The gap that the row shows, or None."""
    if gaps == "survivors":
        return f"{row.get('project')}:{declaration(row['key'])}" if row["status"] in SURVIVED else None
    if row["status"] in SURVIVED and row.get("review_label") == "actionable":
        return f"{row.get('project')}:{row.get('gap') or 'key:' + row['key']}"
    return None


def learned(rows, diff, gaps):
    """Per operator, from the rows of the other diffs: the median own time and the distinct gaps per second."""
    times, seconds, found = defaultdict(list), defaultdict(float), defaultdict(set)
    for row in rows:
        if (row.get("project"), row["diff"]) == diff or not ran(row) or not isinstance(row.get("duration_seconds"), (int, float)):
            continue
        operator = row["operator"]
        times[operator].append(row["duration_seconds"])
        seconds[operator] += row["duration_seconds"]
        gap = finding(row, gaps)
        if gap:
            found[operator].add(gap)
    median = {operator: statistics.median(values) for operator, values in times.items()}
    rate = {operator: len(found[operator]) / seconds[operator] for operator in seconds if seconds[operator] > 0}
    return median, rate


def order(items, name, median, rate):
    today = {row["key"]: index for index, row in enumerate(items)}

    def tie(row):
        return (today[row["key"]], row["key"])

    if name == "today":
        return list(items)
    if name == "recorded":
        return sorted(items, key=lambda row: (row.get("execution_order") is None, row.get("execution_order") or 0) + tie(row))
    if name == "cheap-first":
        return sorted(items, key=lambda row: (row["operator"] not in median, median.get(row["operator"], 0)) + tie(row))
    if name == "gap-rate":
        return sorted(items, key=lambda row: (row["operator"] not in rate, -rate.get(row["operator"], 0)) + tie(row))
    if name == "boundary-first":
        return sorted(items, key=lambda row: (row["operator"] != "boundary",) + tie(row))
    if name == "condition-first":
        return sorted(items, key=lambda row: (row["operator"] not in CONDITION_OPERATORS,) + tie(row))
    raise ValueError(name)


def timeline(ordered, setup, scale, confirm):
    """(row, finish time) for each mutant that ran, in the order in which their verdicts come."""
    if confirm == "today":
        ordered = [row for row in ordered if row["status"] not in SURVIVED] + [row for row in ordered if row["status"] in SURVIVED]
    clock, out = setup, []
    for row in ordered:
        clock += row["duration_seconds"] * scale
        out.append((row, clock))
    return out


def replay_run(name, rows, run, all_rows, budgets, gaps, confirm, time_mode):
    first_row = rows[0] if rows else {}
    project, diff = first_row.get("project", (run or {}).get("project")), first_row.get("diff", (run or {}).get("diff"))
    setup = run.get("setup_seconds") if run else None
    base = {"run": name, "project": project, "diff": diff, "purpose": first_row.get("purpose", (run or {}).get("purpose")), "mutants": len(rows)}
    if not isinstance(setup, (int, float)):
        return base | {"skipped": "no setup time"}
    running = [row for row in rows if ran(row)]
    untimed = [row["key"] for row in running if not isinstance(row.get("duration_seconds"), (int, float))]
    if untimed:
        return base | {"skipped": f"mutants that ran without a time: {len(untimed)}"}
    own = sum(row["duration_seconds"] for row in running)
    total = run.get("total_seconds")
    phase = total - setup if isinstance(total, (int, float)) else None
    scale = 1.0
    if time_mode == "wall":
        if phase is None or own <= 0:
            return base | {"skipped": "no wall-clock time to scale to" if phase is None else "no mutant time to scale"}
        scale = max(phase, 0) / own
    settled_at_setup = len(rows) - len(running)
    median, rate = learned(all_rows, (project, diff), gaps)
    result = base | {"setup_seconds": setup, "own_seconds": own, "mutant_phase_seconds": phase,
                     "own_share_of_phase": own / phase if phase else None, "ran": len(running),
                     "settled_at_setup": settled_at_setup, "estimated_operators": sorted(median),
                     "gaps_in_run": len({finding(row, gaps) for row in running if finding(row, gaps)}), "orders": {}}
    for name in ORDERS:
        events = timeline(order(running, name, median, rate), setup, scale, confirm)
        first = next((at for row, at in events if finding(row, gaps)), None)
        per_budget = {}
        for budget in budgets:
            done = [(row, at) for row, at in events if at <= budget]
            found = {finding(row, gaps) for row, _ in done if finding(row, gaps)}
            complete = len(done) + (settled_at_setup if setup <= budget else 0)
            per_budget[str(budget)] = {"gaps": len(found), "complete": complete, "pending": len(rows) - complete,
                                       "setup_over_budget": setup > budget}
        result["orders"][name] = {"first_finding_seconds": first, "total_seconds": events[-1][1] if events else setup,
                                  "verdict_order": [row["key"] for row, _ in events],
                                  "budgets": per_budget}
    return result


def replay(rows, validation_rows, runs, budgets, gaps, confirm, time_mode):
    by_run = {run["run"]: run for run in runs}
    # Learned from the selection runs only: a validation run is held out, its times as well as its labels
    learn = [row for row in rows if row.get("purpose") != "validation"]
    scored = defaultdict(list)
    validation_runs = {row["run"] for row in validation_rows}
    for row in rows:
        if row["run"] not in validation_runs:
            scored[row["run"]].append(row)
    for row in validation_rows:
        scored[row["run"]].append(row)
    # A run of a diff without mutants has no rows: its setup is all it spends
    for run in runs:
        scored.setdefault(run["run"], [])
    results = [replay_run(run, sorted(items, key=lambda row: row["_place"]), by_run.get(run), learn, budgets, gaps, confirm, time_mode)
               for run, items in scored.items()]
    totals = {}
    for name in ORDERS:
        totals[name] = {}
        for budget in budgets:
            replayed = [item for item in results if "orders" in item]
            cells = [item["orders"][name]["budgets"][str(budget)] for item in replayed]
            totals[name][str(budget)] = {"gaps": sum(cell["gaps"] for cell in cells),
                                         "complete": sum(cell["complete"] for cell in cells),
                                         "pending": sum(cell["pending"] for cell in cells),
                                         "runs_with_setup_over_budget": sum(cell["setup_over_budget"] for cell in cells)}
    return {"gaps": gaps, "confirm": confirm, "time": time_mode, "budgets": budgets, "runs": results, "totals": totals}


def seconds(value):
    return "-" if value is None else f"{value:.0f}s"


def markdown(summary):
    lines = [f"Order replay: one worker, gaps {summary['gaps']}"
             + (" (a proxy: every survivor, by declaration, without a review)" if summary["gaps"] == "survivors" else "")
             + f", confirmation {summary['confirm']}, time {summary['time']}", ""]
    budgets = summary["budgets"]
    lines.append("| Order | " + " | ".join(f"gaps by {b}s (complete / pending)" for b in budgets) + " |")
    lines.append("|---|" + "---|" * len(budgets))
    for name in ORDERS:
        cells = [summary["totals"][name][str(b)] for b in budgets]
        lines.append(f"| {name} | " + " | ".join(f"{c['gaps']} ({c['complete']} / {c['pending']})" for c in cells) + " |")
    over = {b: summary["totals"]["today"][str(b)]["runs_with_setup_over_budget"] for b in budgets}
    lines.append("")
    lines.append("Runs whose setup alone takes the budget: " + ", ".join(f"{over[b]} at {b}s" for b in budgets))
    lines.append("")
    lines.append("| Run | Diff | Mutants (ran) | Setup | Own / phase | Gaps | " + " | ".join(f"first finding: {name}" for name in ORDERS) + " |")
    lines.append("|---|---|---|---|---|---|" + "---|" * len(ORDERS))
    for item in summary["runs"]:
        if "skipped" in item:
            lines.append(f"| {item['run']} | {item['diff']} | {item['mutants']} | not replayed: {item['skipped']} |")
            continue
        share = "-" if item["own_share_of_phase"] is None else f"{item['own_share_of_phase']:.0%}"
        lines.append(f"| {item['run']} | {item['diff']} | {item['mutants']} ({item['ran']}) | {seconds(item['setup_seconds'])} | "
                     f"{seconds(item['own_seconds'])} / {seconds(item['mutant_phase_seconds'])} ({share}) | {item['gaps_in_run']} | "
                     + " | ".join(seconds(item["orders"][name]["first_finding_seconds"]) for name in ORDERS) + " |")
    return "\n".join(lines) + "\n"


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--rows", required=True)
    parser.add_argument("--runs", required=True)
    parser.add_argument("--validation-rows")
    parser.add_argument("--budget", type=float, action="append")
    parser.add_argument("--gaps", choices=("reviewed", "survivors"), default="reviewed")
    parser.add_argument("--confirm", choices=("today", "inline"), default="today")
    parser.add_argument("--time", choices=("own", "wall"), default="own")
    parser.add_argument("--json")
    arguments = parser.parse_args()
    budgets = sorted(set(arguments.budget or [150, 300, 600]))
    budgets = [int(b) if float(b).is_integer() else b for b in budgets]
    try:
        rows = read_rows(arguments.rows)
        validation_rows = read_rows(arguments.validation_rows) if arguments.validation_rows else []
        runs = json.loads(Path(arguments.runs).read_text(encoding="utf-8")).get("runs") or []
    except (InputError, OSError, json.JSONDecodeError) as error:
        print(f"order-replay: {error}", file=sys.stderr)
        return 1
    summary = replay(rows, validation_rows, runs, budgets, arguments.gaps, arguments.confirm, arguments.time)
    if arguments.json == "-":
        print(json.dumps(summary, indent=2, sort_keys=True))
        return 0
    if arguments.json:
        Path(arguments.json).write_text(json.dumps(summary, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    print(markdown(summary), end="")
    return 0


if __name__ == "__main__":
    sys.exit(main())
