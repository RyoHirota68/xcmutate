#!/usr/bin/env python3
"""Replays measured runs of xcmutate offline in other orders of their mutants, to see whether an order would give a
reviewer more distinct actionable gaps before a time limit (#490). It changes nothing in the tool.

    scripts/order-replay.py --rows <rows.jsonl> --runs <summary.json> [--validation-rows <rows.jsonl>]
                            [--budget <seconds>]... [--gaps reviewed|survivors] [--confirm today|inline]
                            [--time own|wall] [--json <file>|-]

Inputs are the outputs of scripts/operator-app-campaign.py (#489): --rows, one JSON line per mutant (run, project,
diff, purpose, key, operator, status, kind, shared_process, duration_seconds, reused, review_label, gap,
execution_order), and --runs, its --json summary, of which `runs` gives each run's setup (`setup_seconds`: generation,
copy, builds, baseline, the runs that start shared processes, the final baseline), the final baseline alone
(`final_baseline_seconds`, which comes after the mutants), the runs without mutants that start shared processes
(`startup_run_seconds` over `startup_run_processes`), the number of workers left at the end (`workers`) and of
those that ran side by side (`parallel_workers`), the wall-clock time of the mutant phase (`mutant_phase_seconds`,
the starts of shared processes included) and wall-clock time (`total_seconds`). --validation-rows, the rows of the validation runs
with their labels, are scored and never learned from.

The model, one worker. Time counts from the start of the command: a run's setup first (without the final baseline,
which comes last, and without the start of the shared processes after the first), then the mutants that ran, one after
another, each taking its measured time, and a verdict
stands once the final baseline has passed after it (a time limit covers the final baseline). The starts of the later shared processes (a lost process, another test unit)
come between mutants at times the reports do not give: their time is spread evenly over the mutants that ran
before the waiting queue, an approximation. Mutants that did not run (not reached, not compiled, a verdict taken over
by --reuse) are settled when the setup ends, and a reused survivor is found then; like every verdict, these stand
once the final baseline has passed too. A mutant is complete when its time has passed within the budget; the
others are pending, and a pending mutant is neither examined nor counted as a finding. A finding is a survivor
reviewed `actionable` (--gaps reviewed; Accepted counts as a survivor, as in the campaign); its gap is the review's
gap ID, or its key. A gap that several diffs of a project find counts once in the totals. --gaps survivors counts every
Survived mutant instead, with its declaration (the stable key without its operator and hash) as its gap: a proxy for
runs without a review, said in the output.

--confirm today keeps the queues of the tool: with shared processes (`Schedule.next`) a mutant whose tests passed in a
shared process waits for its confirmation in a new process until every mutant of the shared queue has been taken, so a
survivor's verdict comes after all the other mutants, whatever their order. This applies to a run that used shared
processes (a row whose `shared_process` is true or false; null is a run without them; rows without the field are taken
to come from one), and in it to every mutant whose verdict did not come from a shared process (`shared_process`
false: confirmed or run alone, whatever the verdict; without the field, every mutant not detected). A verdict that
came from a shared process (a kill there, or a survivor with --trust-shared-survivors) keeps its place, and so does
every verdict of a run without shared processes. In a run without them that rechecked survivors (`rechecked_survivors`
above 0, or, in a summary without that field, `reach` in its `test_settings`), every mutant not detected waits in the same way, as
for its recheck against all selected tests: an upper bound, as a report does not mark which survivors were rechecked
(a survivor whose tests reach every suite ran against them all at its place), nor the kills that a recheck found. The waiting verdicts follow one another in the order being
replayed, which approximates the tool: it empties three queues in turn (confirmations, mutants run alone, rechecks with
--select-tests reach), and a mutant run alone while sharing was paused runs at its place; the rows do not say which
queue a mutant waited in. Nor do they show two other waits, which keep their places here: a kill confirmed against
all tests with --confirm-kills full, and a mutant that one test unit of several sent back to the end of the shared
queue. The output says so. --confirm inline gives each survivor its
verdict at its own place in the order: what a policy that confirmed survivors at once would give, before its costs
(a shared process to start again after each confirmation), which this replay does not know.

--time own uses each mutant's own time. The runs spend more than that in their mutant phase (the runs without mutants,
the controls, the rechecks before the last one, launches): --time wall scales each run's mutant times so that setup
and mutants add up to the run's wall-clock time, and the output says how much of the mutant phase the own times leave
out.

Orders, each a total order with ties broken by today's place and then the key:

- today: the order of the rows (the report's order, in which the tool runs its mutants). A sample (`sampled` in
  `incomplete`) may have run in another order (with --time-limit, by the sample's ranks), which the report does not
  keep: for it, today is the journal's order (`execution_order`), and without that the run is not replayed.
- recorded: the order in which the run's journal settled the mutants (`execution_order`); without it, today's.
- cheap-first: the median own time of the operator in the other diffs, lowest first.
- gap-rate: distinct gaps per second of the operator in the other diffs, highest first.
- boundary-first, condition-first: hypotheses, those operators first.

Estimates come only from the other diffs of the inputs (leave one diff out), never from the diff being ordered, and
never from a validation run (its times as well as its labels). A mutant without an estimate keeps today's place after those
that have one; without any estimate an order is today's.

A run is not replayed, and is listed with the reason, when its setup or a part of it is missing (`setup_missing`), it
has a row without a key or an operator, a mutant that ran has no time, its wall-clock time is shorter than its setup,
it ran with several workers (`workers` or `parallel_workers` above 1, or own times that exceed its mutant phase, as when a worker was lost
and the count left at the end is 1: a one-worker replay does not model them), or the
campaign marks its timing as not that of one whole run: it stopped before its end (`incomplete` with timeLimit,
gateDecided or interrupted: its pending mutants have no rows), is one shard, was continued with --resume, or merges
shards. The other reasons of `incomplete` (unevaluated, collateral, skipped files, unknown keys, a check not repeated,
a sample) leave the timing of the mutants that the run took whole.
"""
import argparse
import json
import statistics
import sys
from collections import defaultdict
from pathlib import Path

DETECTED = {"Killed", "Crash", "Timeout"}
# As in scripts/operator-app-campaign.py: Accepted takes the place of Survived (and of NotReached when it never ran)
SURVIVED = {"Survived", "Accepted"}
UNRESOLVED = {"RunnerError", "NotActivated"}
CONDITION_OPERATORS = {"condition-negation", "condition-removal", "negation-removal", "logical-connector",
                       "equality-flip", "boolean-literal", "ternary-swap"}
ORDERS = ("today", "recorded", "cheap-first", "gap-rate", "boundary-first", "condition-first")


class InputError(Exception):
    pass


def read_rows(path):
    """The rows, and per run the number left out for want of a key or an operator."""
    rows, left_out = [], defaultdict(int)
    for number, line in enumerate(Path(path).read_text(encoding="utf-8").splitlines(), 1):
        if not line.strip():
            continue
        try:
            row = json.loads(line)
        except json.JSONDecodeError as error:
            raise InputError(f"{path} line {number}: {error}")
        for field in ("run", "diff", "status"):
            if not row.get(field):
                raise InputError(f"{path} line {number}: no {field}")
        if not row.get("key") or not row.get("operator"):
            left_out[row["run"]] += 1
            continue
        row["_place"] = len(rows)
        rows.append(row)
    return rows, left_out


def kind(row):
    """The campaign's kind of the row: detected, survived, unresolved, not-reached or a compile kind."""
    if row.get("kind"):
        return row["kind"]
    status = row["status"]
    if status in DETECTED:
        return "detected"
    if status == "Accepted" and row.get("duration_seconds") is None and row.get("execution_order") is None:
        return "not-reached"
    if status in SURVIVED:
        return "survived"
    if status in UNRESOLVED:
        return "unresolved"
    return "other"


def ran(row):
    return kind(row) in ("detected", "survived", "unresolved") and not row.get("reused")


def declaration(key):
    """The stable key without its operator and hash: path::declaration."""
    parts = key.split("::")
    return "::".join(parts[:-2]) if len(parts) >= 4 else key


def finding(row, gaps):
    """The gap that the row shows, or None."""
    if gaps == "survivors":
        return f"{row.get('project')}:{declaration(row['key'])}" if row["status"] == "Survived" else None
    if kind(row) == "survived" and row.get("review_label") == "actionable":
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


def shared(rows):
    """Whether the run used shared processes: a row with true or false says so, null says not; without the field in
    any row, taken to be so."""
    marked = [row["shared_process"] for row in rows if "shared_process" in row]
    return any(value is not None for value in marked) if marked else True


def queue(rows, run):
    """Which of the tool's queues make verdicts wait: "shared" (confirmations of shared processes), "recheck" (the
    survivors of narrowed tests, rechecked against all selected tests at the end), or None."""
    if shared(rows):
        return "shared"
    # The survivors rechecked; `recheck_mutants` also counts kills confirmed with --confirm-kills full
    # null: the run did not recheck survivors (--no-recheck-survivors, or no narrowed tests); a summary without the key
    # says nothing, and its test settings tell
    if "rechecked_survivors" in (run or {}):
        rechecks = run["rechecked_survivors"]
        return "recheck" if isinstance(rechecks, int) and rechecks > 0 else None
    return "recheck" if "reach" in ((run or {}).get("test_settings") or "") else None


def waits(row, mode):
    """Whether the verdict of a mutant waits for the queues that the tool takes after the others."""
    if mode == "shared" and "shared_process" in row:
        return row["shared_process"] is False
    return kind(row) != "detected"


def timeline(ordered, setup, scale, confirm, mode, later=0):
    """(row, finish time) for each mutant that ran, in the order in which their verdicts come. The starts of later
    shared processes (`later`) come during the queue that does not wait."""
    waiting = set()
    if confirm == "today" and mode:
        waiting = {id(row) for row in ordered if waits(row, mode)}
        ordered = [row for row in ordered if id(row) not in waiting] + [row for row in ordered if id(row) in waiting]
    over = [row for row in ordered if id(row) not in waiting] or ordered
    spread = later / len(over) if over else 0
    clock, out = setup, []
    for row in ordered:
        clock += row["duration_seconds"] * scale + (spread if id(row) not in waiting or over is ordered else 0)
        out.append((row, clock))
    return out


STOPPED = {"timeLimit", "gateDecided", "interrupted", "shard"}


def replay_run(name, rows, run, all_rows, budgets, gaps, confirm, time_mode, keyless=0):
    first_row = rows[0] if rows else {}
    project, diff = first_row.get("project", (run or {}).get("project")), first_row.get("diff", (run or {}).get("diff"))
    setup = run.get("setup_seconds") if run else None
    base = {"run": name, "project": project, "diff": diff, "purpose": first_row.get("purpose", (run or {}).get("purpose")), "mutants": len(rows)}
    if not isinstance(setup, (int, float)):
        return base | {"skipped": "no setup time"}
    if run.get("setup_missing"):
        return base | {"skipped": "setup without " + ", ".join(run["setup_missing"])}
    if keyless:
        return base | {"skipped": f"rows without a key or an operator: {keyless}"}
    incomplete = run.get("incomplete") or []
    stopped = sorted(STOPPED & set(incomplete if isinstance(incomplete, list) else []))
    partial = [reason for reason, value in (("stopped before its end (" + ", ".join(stopped) + ")" if stopped else "", stopped),
                                             ("continued with --resume", run.get("resumed")),
                                             ("a merge of shards", run.get("merged_shards"))) if value]
    if partial:
        return base | {"skipped": "timing not that of one whole run: " + ", ".join(partial)}
    running = [row for row in rows if ran(row)]
    if "sampled" in (incomplete if isinstance(incomplete, list) else []):
        # The report keeps the order of the files, and a sample may have run by its ranks: today is the journal's order
        if any(row.get("execution_order") is None for row in running):
            return base | {"skipped": "a sample whose run order the rows do not give (no journal)"}
        running.sort(key=lambda row: row["execution_order"])
    untimed = [row["key"] for row in running if not isinstance(row.get("duration_seconds"), (int, float))]
    if untimed:
        return base | {"skipped": f"mutants that ran without a time: {len(untimed)}"}
    own = sum(row["duration_seconds"] for row in running)
    total = run.get("total_seconds")
    # The mutant phase without the starts of shared processes, which the setup holds: from the report when the summary
    # has it, or else what the run spent besides its setup (more than the phase: embedding, the report)
    measured, startups_all = run.get("mutant_phase_seconds"), run.get("startup_run_seconds")
    if isinstance(measured, (int, float)):
        phase = measured - (startups_all if isinstance(startups_all, (int, float)) else 0)
    else:
        phase = total - setup if isinstance(total, (int, float)) else None
    if phase is not None and phase < 0:
        return base | {"skipped": "wall-clock time shorter than the setup"}
    workers = max([value for value in (run.get("workers"), run.get("parallel_workers")) if isinstance(value, int)], default=None)
    if isinstance(workers, int) and workers > 1:
        return base | {"skipped": f"{workers} workers, which one worker does not model"}
    if phase is not None and own > phase * 1.1 + 1:
        return base | {"skipped": "own times exceed the mutant phase: several workers, which one worker does not model"}
    scale = 1.0
    if time_mode == "wall":
        if own > 0:
            if not phase:
                return base | {"skipped": "no wall-clock time to scale to"}
            scale = phase / own
    final = run.get("final_baseline_seconds")
    final = final if isinstance(final, (int, float)) and 0 <= final <= setup else 0
    # Of the starts of shared processes, the first comes before the mutants and the later ones between them
    startups, processes = run.get("startup_run_seconds"), run.get("startup_run_processes")
    later = startups * (processes - 1) / processes \
        if isinstance(startups, (int, float)) and isinstance(processes, int) and processes > 1 and running else 0
    later = min(max(later, 0), setup - final)
    start = setup - final - later
    settled = [row for row in rows if not ran(row)]
    settled_at_setup = len(settled)
    # Reused verdicts are settled with the setup: a reused survivor is found then
    found_at_setup = {finding(row, gaps) for row in settled if finding(row, gaps)}
    mode = queue(rows, run)
    median, rate = learned(all_rows, (project, diff), gaps)
    result = base | {"setup_seconds": setup, "before_mutants_seconds": start, "own_seconds": own, "mutant_phase_seconds": phase,
                     "own_share_of_phase": own / phase if phase else None, "ran": len(running),
                     "settled_at_setup": settled_at_setup, "estimated_operators": sorted(median),
                     "shared_process": mode == "shared", "waiting_queue": mode,
                     "gaps_in_run": len({finding(row, gaps) for row in rows if finding(row, gaps)}), "orders": {}}
    for name in ORDERS:
        # A verdict of a mutant that ran stands once the final baseline after the mutants has passed too
        events = [(row, at + final) for row, at in timeline(order(running, name, median, rate), start, scale, confirm, mode, later)]
        first = start + final if found_at_setup else next((at for row, at in events if finding(row, gaps)), None)
        per_budget = {}
        for budget in budgets:
            done = [(row, at) for row, at in events if at <= budget]
            found = {finding(row, gaps) for row, _ in done if finding(row, gaps)} | (found_at_setup if start + final <= budget else set())
            complete = len(done) + (settled_at_setup if start + final <= budget else 0)
            per_budget[str(budget)] = {"gaps": len(found), "found": sorted(found), "complete": complete, "pending": len(rows) - complete,
                                       "setup_over_budget": start + final > budget}
        result["orders"][name] = {"first_finding_seconds": first, "total_seconds": events[-1][1] if events else start + final,
                                  "verdict_order": [row["key"] for row, _ in events],
                                  "budgets": per_budget}
    return result


def replay(rows, validation_rows, runs, budgets, gaps, confirm, time_mode, left_out=None):
    left_out = left_out or {}
    by_run = {run["run"]: run for run in runs}
    # Learned from the selection runs only: a validation run is held out, its times as well as its labels
    validation_runs = {row["run"] for row in validation_rows}
    learn = [row for row in rows if row.get("purpose") != "validation" and row["run"] not in validation_runs]
    scored = defaultdict(list)
    for row in rows:
        if row["run"] not in validation_runs:
            scored[row["run"]].append(row)
    for row in validation_rows:
        scored[row["run"]].append(row)
    # A run of a diff without mutants has no rows: its setup is all it spends
    for run in runs:
        scored.setdefault(run["run"], [])
    for run in left_out:
        scored.setdefault(run, [])
    results = [replay_run(run, sorted(items, key=lambda row: row["_place"]), by_run.get(run), learn, budgets, gaps, confirm, time_mode,
                          left_out.get(run, 0))
               for run, items in scored.items()]
    def held_out(item):
        return item["run"] in validation_runs or item.get("purpose") == "validation"

    def total(items):
        out = {}
        for name in ORDERS:
            out[name] = {}
            for budget in budgets:
                cells = [item["orders"][name]["budgets"][str(budget)] for item in items if "orders" in item]
                # Distinct gaps over the runs: a gap that two diffs of a project find is one
                out[name][str(budget)] = {"gaps": len(set().union(*(cell["found"] for cell in cells))),
                                          "complete": sum(cell["complete"] for cell in cells),
                                          "pending": sum(cell["pending"] for cell in cells),
                                          "runs_with_setup_over_budget": sum(cell["setup_over_budget"] for cell in cells)}
        return out

    # The selection runs, and apart from them the validation runs, scored only with their labels
    totals = total([item for item in results if not held_out(item)])
    validation_totals = total([item for item in results if held_out(item)]) if validation_rows else None
    return {"gaps": gaps, "confirm": confirm, "time": time_mode, "budgets": budgets, "runs": results, "totals": totals,
            "validation_totals": validation_totals,
            "rows_without_key_or_operator": sum(left_out.values())}


def seconds(value):
    return "-" if value is None else f"{value:.0f}s"


def markdown(summary):
    lines = [f"Order replay: one worker, gaps {summary['gaps']}"
             + (" (a proxy: every survivor, by declaration, without a review)" if summary["gaps"] == "survivors" else "")
             + f", confirmation {summary['confirm']}, time {summary['time']}", ""]
    budgets = summary["budgets"]
    for title, totals in (("Selection runs", summary["totals"]), ("Validation runs (held out)", summary["validation_totals"])):
        if totals is None:
            continue
        lines.append(f"| {title}: order | " + " | ".join(f"gaps by {b}s (complete / pending)" for b in budgets) + " |")
        lines.append("|---|" + "---|" * len(budgets))
        for name in ORDERS:
            cells = [totals[name][str(b)] for b in budgets]
            lines.append(f"| {name} | " + " | ".join(f"{c['gaps']} ({c['complete']} / {c['pending']})" for c in cells) + " |")
        lines.append("")
    over = {b: summary["totals"]["today"][str(b)]["runs_with_setup_over_budget"] for b in budgets}
    lines.append("Runs whose setup alone takes the budget: " + ", ".join(f"{over[b]} at {b}s" for b in budgets))
    if summary["confirm"] == "today":
        lines.append("Verdicts that wait for the tool's later queues follow one another in the replayed order: an "
                     "approximation, as the rows do not say which queue (confirmation, alone, recheck) each waited in, "
                     "and kills confirmed with --confirm-kills full or sent back by a test unit keep their places. In a run "
                     "that rechecked survivors without shared processes, every mutant not detected waits: an upper bound.")
    if summary["rows_without_key_or_operator"]:
        lines.append(f"Rows left out without a key or an operator: {summary['rows_without_key_or_operator']}")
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
        rows, left_out = read_rows(arguments.rows)
        validation_rows, left_out_validation = read_rows(arguments.validation_rows) if arguments.validation_rows else ([], {})
        runs = json.loads(Path(arguments.runs).read_text(encoding="utf-8")).get("runs") or []
    except (InputError, OSError, json.JSONDecodeError) as error:
        print(f"order-replay: {error}", file=sys.stderr)
        return 1
    summary = replay(rows, validation_rows, runs, budgets, arguments.gaps, arguments.confirm, arguments.time,
                     {run: left_out.get(run, 0) + left_out_validation.get(run, 0) for run in set(left_out) | set(left_out_validation)})
    if arguments.json == "-":
        print(json.dumps(summary, indent=2, sort_keys=True))
        return 0
    if arguments.json:
        Path(arguments.json).write_text(json.dumps(summary, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    print(markdown(summary), end="")
    return 0


if __name__ == "__main__":
    sys.exit(main())
