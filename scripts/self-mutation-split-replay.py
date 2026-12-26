#!/usr/bin/python3
"""Replays a self-mutation selection split into n parts (`--shard k/n`) on the slots of scripts/heavy-slot.py, for
several n, and compares the wall time, the machine time, the builds and baselines repeated per part, the time that
background slots sit idle at the end and, with arrivals of pull requests, how long those wait.

    scripts/self-mutation-split-replay.py <report.json>...          # the mutants of recorded runs (one selection)
    scripts/self-mutation-split-replay.py --synthetic 2245           # a made-up selection with slow outliers
    scripts/self-mutation-split-replay.py ... --parts 3,4,6,12,24 --setup 10 --arrivals <file> --json

Each part is a background job of scripts/heavy-slot.py that arrives at minute 0, in the order 1 … n, and holds a slot
for its setup (the build, the baseline and the first shared test process of its own work directory: --setup minutes,
default 10; the runs of #264 measured 7 to 15 on a loaded Mac) plus the time of its mutants. A part goes to the first
free slot that the rule of heavy-slot.py (`refusal`) allows, so this is both the fixed split started at once and a
queue of n parts that workers take as slots become free: both start a part when a background slot is free. Arrivals
of pull requests (foreground and short jobs, the format of scripts/heavy-slot-replay.py; background lines are ignored)
take slots too, short ones first, and the waits of pull requests are those of both.

A mutant is put in a part as the tool does it (ShardAssignment: the first eight bytes of the SHA-256 of its stable key,
modulo n). Its time is its `durationSeconds` in the report. In a report of one session (not resumed), those times are
scaled so that they add up to the mutant phase without its first shared test process, which the setup counts: shared
test processes, controls and rechecks against the whole selection are then spread over the mutants by their time. A
resumed report records the durations of its last session only, so its mutants keep their recorded times, and the
output says so. Several reports are one selection: give the reports of the parts of a run split by file together.

--synthetic M makes M mutants with a fixed seed: 85 % take 4 s (killed in a shared process), 13 % 5 min (a survivor
run again against the whole selection) and 2 % 25 min (slow outliers: a timeout, a mutant run alone).

Times are in minutes. The load limit, the time a check waits between looks at the slots (a minute) and the variation
of the setup with the load are not simulated: the numbers compare splits, they do not predict a run.

Options: --slots N (default XCMUTATE_HEAVY_SLOTS or 4), --reserve R (default XCMUTATE_HEAVY_RESERVE or 1).
"""

import argparse
import hashlib
import importlib.machinery
import importlib.util
import json
import os
import random
import sys

HERE = os.path.dirname(os.path.abspath(__file__))


def load(name, file):
    path = os.path.join(HERE, file)
    spec = importlib.util.spec_from_file_location(name, path, loader=importlib.machinery.SourceFileLoader(name, path))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


replay = load("heavy_slot_replay", "heavy-slot-replay.py")
heavy = replay.heavy


def share(key, count):
    """ShardAssignment.share(of:count:) of Sources/MutatorRunner/RunModels.swift, 0-based."""
    return int.from_bytes(hashlib.sha256(key.encode()).digest()[:8], "big") % count


def mutants_of_reports(paths):
    """{key: seconds} of the reports' mutants, and the notes on how their times were taken."""
    mutants, notes = {}, []
    for path in paths:
        try:
            with open(path) as file:
                report = json.load(file)
            results = report["results"]
        except (OSError, ValueError, KeyError, TypeError):
            sys.exit(f"self-mutation-split-replay: {path} is not a JSON report of xcmutate run")
        if report.get("shard") or report.get("mergedShards"):
            sys.exit(f"self-mutation-split-replay: {path} is a shard or a merged report; give the reports of whole runs")
        times = {result["mutant"]["key"]: float(result.get("durationSeconds") or 0) for result in results}
        durations = report.get("durations") or {}
        startup = (durations.get("breakdown") or {}).get("startupRunSeconds") or 0
        phase = durations.get("mutantPhaseSeconds")
        recorded = sum(times.values())
        if report.get("resumedCount") or report.get("interrupted") or not phase or recorded <= 0:
            notes.append(f"{os.path.basename(os.path.dirname(path)) or path}: times as recorded (a resumed or cut"
                         " report)")
            factor = 1.0
        else:
            factor = max(phase - startup, 0) / recorded
            notes.append(f"{os.path.basename(os.path.dirname(path)) or path}: times scaled by {factor:.2f}")
        for key, seconds in times.items():
            if key in mutants:
                sys.exit(f"self-mutation-split-replay: {key} is in two of the reports")
            mutants[key] = seconds * factor
    return mutants, notes


def synthetic(count, seed=305):
    generator = random.Random(seed)
    mutants = {}
    for index in range(count):
        draw = generator.random()
        mutants[f"Sources/Synthetic.swift::f{index}()::synthetic::{index:016x}"] = (
            4 if draw < 0.85 else 300 if draw < 0.98 else 1500)
    return mutants


def parts_of(mutants, count, setup):
    """The minutes of each of the `count` parts: setup plus the time of its mutants."""
    seconds = [0.0] * count
    sizes = [0] * count
    for key, time in mutants.items():
        index = share(key, count)
        seconds[index] += time
        sizes[index] += 1
    return [setup + value / 60 for value in seconds], sizes


def tail_idle(background, limit):
    """Background slot-minutes left free after the last part started: the slots that wait for the slowest parts."""
    if not background:
        return 0.0
    last_start = max(job["start"] for job in background)
    end = max(job["end"] for job in background)
    times = sorted({last_start, end} | {job["end"] for job in background if job["end"] > last_start})
    idle = 0.0
    for before, after in zip(times, times[1:]):
        running = sum(1 for job in background if job["start"] <= before < job["end"])
        idle += max(0, limit - running) * (after - before)
    return idle


def replay_split(mutants, count, setup, slots, reserve, arrivals):
    lengths, sizes = parts_of(mutants, count, setup)
    jobs = [dict(arrive=0.0, kind=heavy.BACKGROUND, length=length, part=index + 1)
            for index, length in enumerate(lengths)] + [dict(job) for job in arrivals]
    done = replay.simulate(sorted(jobs, key=lambda job: job["arrive"]), slots, reserve)
    background = [job for job in done if job["kind"] == heavy.BACKGROUND]
    foreground = [job["start"] - job["arrive"] for job in done if job["kind"] != heavy.BACKGROUND]
    limit = heavy.background_limit(slots, reserve)
    return dict(
        parts=count, mutants_per_part=[min(sizes), max(sizes)],
        longest_part=max(lengths), shortest_part=min(lengths),
        wall=max(job["end"] for job in background),
        machine=sum(lengths), setup_total=count * setup,
        waves=-(-count // limit),
        tail_idle_slot_minutes=tail_idle(background, limit),
        pull_requests=len(foreground),
        pull_request_wait_mean=sum(foreground) / len(foreground) if foreground else None,
        pull_request_wait_longest=max(foreground, default=None))


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("reports", nargs="*", help="JSON reports of xcmutate run, together one selection")
    parser.add_argument("--synthetic", type=int, metavar="M", help="M made-up mutants instead of reports")
    parser.add_argument("--parts", default="3,4,6,12,24", help="the numbers of parts to compare (default 3,4,6,12,24)")
    parser.add_argument("--setup", type=float, default=10.0, help="minutes of a part's build and baseline (default 10)")
    parser.add_argument("--slots", type=int, default=heavy.setting("XCMUTATE_HEAVY_SLOTS", 4, int))
    parser.add_argument("--reserve", type=int, default=heavy.setting("XCMUTATE_HEAVY_RESERVE", 1, int))
    parser.add_argument("--arrivals", help="pull requests that arrive meanwhile (scripts/heavy-slot-replay.py's format)")
    parser.add_argument("--json", action="store_true", help="print JSON")
    options = parser.parse_args()
    try:
        counts = [int(word) for word in options.parts.split(",")]
    except ValueError:
        parser.error("--parts takes numbers separated by commas")
    if any(count < 1 for count in counts) or options.slots < 1 or options.setup < 0:
        parser.error("--parts and --slots must be at least 1, --setup at least 0")
    if bool(options.reports) == bool(options.synthetic):
        parser.error("give reports or --synthetic M")
    if options.synthetic:
        mutants, notes = synthetic(options.synthetic), [f"synthetic: {options.synthetic} mutants"]
    else:
        mutants, notes = mutants_of_reports(options.reports)
    if not mutants:
        sys.exit("self-mutation-split-replay: no mutants")
    arrivals = []
    if options.arrivals:
        arrivals = [job for job in replay.read_arrivals(options.arrivals) if job["kind"] != heavy.BACKGROUND]
    rows = [replay_split(mutants, count, options.setup, options.slots, options.reserve, arrivals) for count in counts]
    work = sum(mutants.values()) / 60
    if options.json:
        print(json.dumps(dict(mutants=len(mutants), mutant_minutes=work, setup=options.setup, slots=options.slots,
                              reserve=options.reserve, background_slots=heavy.background_limit(options.slots,
                                                                                              options.reserve),
                              notes=notes, splits=rows), indent=2, sort_keys=True))
        return 0
    limit = heavy.background_limit(options.slots, options.reserve)
    print(f"{len(mutants)} mutants, {work:.0f} min of mutant time; {options.slots} slots, {limit} for background;"
          f" setup {options.setup:g} min per part; times in minutes")
    for note in notes:
        print(f"  {note}")
    columns = [("parts", lambda r: str(r["parts"])), ("waves", lambda r: str(r["waves"])),
               ("mutants/part", lambda r: "{}-{}".format(*r["mutants_per_part"])),
               ("longest part", lambda r: replay.number(r["longest_part"])),
               ("wall", lambda r: replay.number(r["wall"])), ("machine", lambda r: replay.number(r["machine"])),
               ("setups", lambda r: replay.number(r["setup_total"])),
               ("idle at end", lambda r: replay.number(r["tail_idle_slot_minutes"]))]
    if arrivals:
        columns += [("PR wait mean", lambda r: replay.number(r["pull_request_wait_mean"])),
                    ("PR wait longest", lambda r: replay.number(r["pull_request_wait_longest"]))]
    widths = [max(len(title), *(len(value(row)) for row in rows)) for title, value in columns]
    print("  ".join(f"{title:>{width}}" for (title, _), width in zip(columns, widths)))
    for row in rows:
        print("  ".join(f"{value(row):>{width}}" for (_, value), width in zip(columns, widths)))
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except KeyboardInterrupt:
        sys.exit(130)
