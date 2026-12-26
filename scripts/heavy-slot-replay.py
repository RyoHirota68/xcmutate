#!/usr/bin/python3
"""Replays arrivals of heavy local checks against the slots of scripts/heavy-slot.py, with the reservation for
foreground checks and without it (or, with --short-lane, with the short lane and without it), and compares how long pull requests wait, when the background jobs finish and how
many slot-minutes stay idle while a job waits.

    scripts/heavy-slot-replay.py <arrivals>                     # simulated, in minutes, with no time passing
    scripts/heavy-slot-replay.py --from-log [<log>]             # the requests of heavy-slot.py's log as arrivals
    scripts/heavy-slot-replay.py <arrivals> --live --seconds-per-minute 1   # the real heavy-slot.py, with sleeps

Arrivals are lines `<minute> <foreground|background|short> <minutes held>`, with `#` for comments; the minute counts from
the start of the replay. scripts/fixtures/heavy-slot/release-pilot.txt is an example: the parts of a self-mutation run
and the pull requests that arrive meanwhile. With --from-log, a request's arrival is its time and its length the time
it held a slot; requests that were refused, cancelled or have no release are left out, and the output says how many.

The simulation decides with heavy-slot.py's own rule (`refusal`). A job that is refused waits, and every waiting job
that the rule allows starts as soon as a slot is freed, short jobs first and the others in the order they arrived; the load limit is not simulated,
and the real script looks only once a minute, so real waits are up to a minute longer. --live runs heavy-slot.py in a
temporary directory instead, each job a shell that takes a slot, sleeps for its length and releases it, and reads
the times from the script's log; a minute of the arrivals lasts --seconds-per-minute seconds, the script looks every
quarter of that, and the load limit is set out of reach, so that only the slots decide.

Options: --slots N (default 4, as heavy-slot.py), --reserve R (the reservation to compare with none; default 1),
--short-lane L (compare the short lane L with none instead, both with the reservation R), --json.
scripts/fixtures/heavy-slot/short-reruns.txt is a day on which short reruns waited behind whole checks.
"""

import argparse
import importlib.machinery
import importlib.util
import json
import os
import shutil
import subprocess
import sys
import tempfile
import time

HERE = os.path.dirname(os.path.abspath(__file__))
SCRIPT = os.path.join(HERE, "heavy-slot.py")
_spec = importlib.util.spec_from_file_location("heavy_slot", SCRIPT,
                                               loader=importlib.machinery.SourceFileLoader("heavy_slot", SCRIPT))
heavy = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(heavy)


def read_arrivals(path):
    jobs = []
    with open(path) as file:
        for number, line in enumerate(file, 1):
            words = line.split("#", 1)[0].split()
            if not words:
                continue
            try:
                start, kind, length = float(words[0]), words[1], float(words[2])
            except (IndexError, ValueError):
                sys.exit(f"heavy-slot-replay: {path}:{number}: expected `<minute> <class> <minutes>`")
            if kind not in heavy.CLASSES or start < 0 or length <= 0 or len(words) != 3:
                sys.exit(f"heavy-slot-replay: {path}:{number}: expected `<minute> <class> <minutes>`")
            jobs.append(dict(arrive=start, kind=kind, length=length))
    return sorted(jobs, key=lambda job: job["arrive"])


def arrivals_from_log(path):
    """The arrivals of a log of heavy-slot.py, and the number of requests left out (no known holding time)."""
    requests = heavy.read_log(path)
    usable = [entry for entry in requests if entry["acquire"] is not None and entry["end"] is not None]
    if not usable:
        sys.exit(f"heavy-slot-replay: no request in {path} has both an acquisition and a release")
    first = min(entry["request"] for entry in usable)
    jobs = [dict(arrive=(entry["request"] - first) / 60, kind=entry["kind"], length=(entry["end"] - entry["acquire"]) / 60)
            for entry in usable]
    return sorted(jobs, key=lambda job: job["arrive"]), len(requests) - len(usable)


def simulate(jobs, count, reserve, lane=0):
    """Starts and ends of `jobs` (minutes) under the rule of heavy-slot.py: a list of dicts with arrive, start, end."""
    pending = [dict(job) for job in jobs]
    waiting, running, done = [], [], []
    clock = 0.0
    while pending or waiting or running:
        times = [job["arrive"] for job in pending[:1]] + [job["end"] for job in running]
        clock = min(times) if times else clock
        for job in [job for job in running if job["end"] <= clock]:
            running.remove(job)
            done.append(job)
        while pending and pending[0]["arrive"] <= clock:
            waiting.append(pending.pop(0))
        # Short jobs first, as heavy-slot.py serves them; the others in the order of arrival
        for job in sorted(waiting, key=lambda job: (job["kind"] != heavy.SHORT, job["arrive"])):
            background = sum(1 for other in running if other["kind"] == heavy.BACKGROUND)
            short = sum(1 for other in running if other["kind"] == heavy.SHORT)
            if heavy.refusal(job["kind"], len(running), background, count, reserve, short, lane) is None:
                waiting.remove(job)
                job["start"], job["end"] = clock, clock + job["length"]
                running.append(job)
        if not pending and not running and waiting:
            sys.exit("heavy-slot-replay: jobs wait with no slot in use; the rule never lets them start")
    return sorted(done, key=lambda job: (job["arrive"], job["start"]))


def live(jobs, count, reserve, scale, lane=0):
    """Runs `jobs` with the real heavy-slot.py in a temporary directory; returns them with arrive, start and end in
    minutes, read from the script's log."""
    directory = tempfile.mkdtemp(prefix="heavy-slot-replay-")
    try:
        log = os.path.join(directory, "log")
        environment = dict(os.environ, XCMUTATE_HEAVY_LOCK=os.path.join(directory, "lock"), XCMUTATE_HEAVY_LOG=log,
                           XCMUTATE_HEAVY_SLOTS=str(count), XCMUTATE_HEAVY_RESERVE=str(reserve),
                           XCMUTATE_HEAVY_SHORT_LANE=str(lane),
                           XCMUTATE_HEAVY_MAX_LOAD="1e12")
        for name in ("XCMUTATE_HEAVY_TEST_NOW", "XCMUTATE_HEAVY_TEST_LOAD", "XCMUTATE_HEAVY_TEST_LOAD_FILE",
                     "XCMUTATE_HEAVY_CONF"):    # the config file of the temporary slots: none
            environment.pop(name, None)
        shell = ('"$1" acquire --class "$2" --pid $$ --interval "$4" "replay $2" >/dev/null &&'
                 ' { sleep "$3"; "$1" release --pid $$ >/dev/null; }')
        begin = time.time()
        processes = []
        for job in jobs:
            delay = begin + job["arrive"] * scale - time.time()
            if delay > 0:
                time.sleep(delay)
            processes.append(subprocess.Popen(
                ["/bin/sh", "-c", shell, "sh", SCRIPT, job["kind"], f"{job['length'] * scale:.3f}", f"{scale / 4:.3f}"],
                env=environment, stderr=subprocess.DEVNULL))
        failed = sum(1 for process in processes if process.wait() != 0)
        if failed:
            sys.exit(f"heavy-slot-replay: {failed} of the live jobs failed")
        requests = heavy.read_log(log)
        if len(requests) != len(jobs) or any(entry["end"] is None for entry in requests):
            sys.exit("heavy-slot-replay: the log of the live run does not hold every job's request and release")
        return [dict(kind=entry["kind"], arrive=(entry["request"] - begin) / scale,
                     start=(entry["acquire"] - begin) / scale, end=(entry["end"] - begin) / scale)
                for entry in requests]
    finally:
        shutil.rmtree(directory, ignore_errors=True)


def idle_while_waiting(jobs, count):
    """Slot-minutes free while at least one job waited for a slot."""
    times = sorted({value for job in jobs for value in (job["arrive"], job["start"], job["end"])})
    idle = 0.0
    for before, after in zip(times, times[1:]):
        held = sum(1 for job in jobs if job["start"] <= before < job["end"])
        waits = any(job["arrive"] <= before < job["start"] for job in jobs)
        if waits:
            idle += max(0, count - held) * (after - before)
    return idle


def measure(jobs, count):
    def waits(kind):
        values = [job["start"] - job["arrive"] for job in jobs if job["kind"] == kind]
        return dict(jobs=len(values), waited=sum(1 for value in values if value >= 1),    # the real script looks once a minute
                    mean=sum(values) / len(values) if values else None, longest=max(values, default=None))
    background = [job for job in jobs if job["kind"] == heavy.BACKGROUND]
    return dict(
        foreground=waits(heavy.FOREGROUND), background=waits(heavy.BACKGROUND), short=waits(heavy.SHORT),
        background_done=max((job["end"] for job in background), default=None),
        all_done=max((job["end"] for job in jobs), default=None),
        idle_slot_minutes_while_waiting=idle_while_waiting(jobs, count))


def number(value):
    return "-" if value is None else f"{value:.1f}"


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("arrivals", nargs="?", help="the file of arrivals (with --from-log: the log)")
    parser.add_argument("--from-log", action="store_true", help="take the arrivals from a log of heavy-slot.py")
    parser.add_argument("--live", action="store_true", help="run the real heavy-slot.py with sleeps")
    parser.add_argument("--seconds-per-minute", type=float, default=1.0, help="with --live: a minute's length")
    parser.add_argument("--slots", type=int, default=heavy.setting("XCMUTATE_HEAVY_SLOTS", 4, int))
    parser.add_argument("--reserve", type=int, default=1, help="the reservation to compare with none (default 1)")
    parser.add_argument("--short-lane", type=int, help="compare this short lane with none, with the reservation")
    parser.add_argument("--json", action="store_true", help="print JSON")
    options = parser.parse_args()
    if options.slots < 1 or options.seconds_per_minute <= 0:
        parser.error("--slots must be at least 1 and --seconds-per-minute above 0")
    left_out = 0
    if options.from_log:
        jobs, left_out = arrivals_from_log(options.arrivals or heavy.LOG)
    elif options.arrivals:
        jobs = read_arrivals(options.arrivals)
    else:
        parser.error("give a file of arrivals, or --from-log")
    if not jobs:
        sys.exit("heavy-slot-replay: no arrivals")
    results = {}
    if options.short_lane is not None:
        compared = [(f"lane {lane}", options.reserve, lane) for lane in (options.short_lane, 0)]
    else:
        compared = [(f"reserve {reserve}", reserve, 0) for reserve in (options.reserve, 0)]
    for name, reserve, lane in compared:
        if options.live:
            replayed = live(jobs, options.slots, reserve, options.seconds_per_minute, lane)
        else:
            replayed = simulate(jobs, options.slots, reserve, lane)
        results[name] = measure(replayed, options.slots)
    if options.json:
        print(json.dumps(dict(slots=options.slots, mode="live" if options.live else "simulated", jobs=len(jobs),
                              left_out=left_out, results=results), indent=2, sort_keys=True))
        return 0
    mode = f"live, {options.seconds_per_minute:g} s per minute" if options.live else "simulated"
    print(f"{len(jobs)} jobs ({sum(1 for job in jobs if job['kind'] == heavy.BACKGROUND)} background), "
          f"{options.slots} slots, {mode}; times in minutes from the first arrival"
          + (f"; {left_out} requests of the log left out (no holding time)" if left_out else ""))
    names = list(results)
    rows = [
        ("foreground jobs that waited 1 min or more", lambda r: f"{r['foreground']['waited']} of {r['foreground']['jobs']}"),
        ("foreground wait, mean", lambda r: number(r["foreground"]["mean"])),
        ("foreground wait, longest", lambda r: number(r["foreground"]["longest"])),
        ("background wait, mean", lambda r: number(r["background"]["mean"])),
    ] + ([
        ("short jobs that waited 1 min or more", lambda r: f"{r['short']['waited']} of {r['short']['jobs']}"),
        ("short wait, mean", lambda r: number(r["short"]["mean"])),
        ("short wait, longest", lambda r: number(r["short"]["longest"])),
    ] if any(job["kind"] == heavy.SHORT for job in jobs) else []) + [
        ("background jobs done at", lambda r: number(r["background_done"])),
        ("all jobs done at", lambda r: number(r["all_done"])),
        ("idle slot-minutes while a job waited", lambda r: number(r["idle_slot_minutes_while_waiting"])),
    ]
    width = max(len(row[0]) for row in rows)
    print(f"{'':{width}}  " + "  ".join(f"{name:>10}" for name in names))
    for title, value in rows:
        print(f"{title:{width}}  " + "  ".join(f"{value(results[name]):>10}" for name in names))
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except KeyboardInterrupt:
        sys.exit(130)
