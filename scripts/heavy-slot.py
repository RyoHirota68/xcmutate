#!/usr/bin/python3
"""Takes and releases one of a few slots for a heavy local check, so that the agents and people who share a Mac run
only a few heavy checks at a time (fixtures, regressions, Muter and the like).

    scripts/heavy-slot.py acquire <label>     # waits for a free slot and a load below the limit; prints the slot
    scripts/heavy-slot.py release             # frees the slot of the caller
    scripts/heavy-slot.py status              # every slot, its owner and whether that owner still runs

Take, run and release in one shell, so that the slot belongs to the shell that runs the check:

    scripts/heavy-slot.py acquire "PR 123 regressions" && { scripts/verify-regressions.sh; scripts/heavy-slot.py release; }

A slot is a directory, /tmp/xcmutate-heavy.lock for the first and /tmp/xcmutate-heavy.lock2 … lockN for the others,
taken with `mkdir` and holding a file `owner`: its first line is the label and the time, the next lines the PID of the
owner and the time in seconds. A shell loop that takes a slot with `mkdir` and writes only the first line works
alongside this script: such a slot counts as taken until its owner removes it.

- The owner is the process that called the script (its parent; `--pid` names another). A slot whose owner no longer
  runs, or whose PID now belongs to a process that started after the slot was taken, is free: a check that crashed,
  or a shell that ended without `release`, holds nothing. `release` also accepts the script's own PID as the owner's,
  for a shell such as zsh that replaces itself with the last command of `-c`.
- `acquire` waits (checking once a minute) while every slot is taken or while the load average of the last minute is
  above the limit; `--no-wait` exits 1 instead. Each caller holds at most one slot: `acquire` refuses a second.
- `release` removes only slots whose owner is the caller.

Environment: XCMUTATE_HEAVY_SLOTS (number of slots, default 4), XCMUTATE_HEAVY_MAX_LOAD (default 60),
XCMUTATE_HEAVY_LOCK (the first slot's path, default /tmp/xcmutate-heavy.lock).
"""

import argparse
import errno
import fcntl
import glob
import os
import re
import shutil
import subprocess
import sys
import time

PREFIX = os.environ.get("XCMUTATE_HEAVY_LOCK", "/tmp/xcmutate-heavy.lock")


def setting(name, default, kind):
    value = os.environ.get(name)
    try:
        return kind(value) if value else default
    except ValueError:
        sys.exit(f"heavy-slot: {name}={value} is not a number")


def slot_path(index):
    return PREFIX if index == 1 else f"{PREFIX}{index}"


def all_slots(count):
    """The slots to use (1 … count), and slots beyond them that exist (from an earlier, larger count)."""
    extra = []
    for path in glob.glob(glob.escape(PREFIX) + "*"):
        match = re.fullmatch(re.escape(PREFIX) + r"(\d+)", path)
        if match and int(match.group(1)) > count and os.path.isdir(path):
            extra.append(int(match.group(1)))
    return [slot_path(index) for index in list(range(1, count + 1)) + sorted(extra)]


def alive(pid):
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    return True


def owner(path):
    """(label line, pid or None, since or None) of a taken slot; None when the slot is free."""
    if not os.path.isdir(path):
        return None
    try:
        with open(os.path.join(path, "owner")) as file:
            lines = file.read().splitlines()
    except OSError:
        lines = []
    fields = dict(line.split(" ", 1) for line in lines[1:] if " " in line)
    pid = int(fields["pid"]) if fields.get("pid", "").isdigit() else None
    since = float(fields["since"]) if re.fullmatch(r"[\d.]+", fields.get("since", "")) else None
    return (lines[0] if lines else "(no owner file)", pid, since)


def started(pid):
    """When the process started (seconds since the epoch), from its elapsed time; None when unknown."""
    try:
        elapsed = subprocess.run(["ps", "-o", "etime=", "-p", str(pid)], capture_output=True, text=True).stdout.strip()
    except OSError:
        return None
    match = re.fullmatch(r"(?:(?:(\d+)-)?(\d+):)?(\d+):(\d+)", elapsed)
    if not match:
        return None
    days, hours, minutes, seconds = (int(part or 0) for part in match.groups())
    return time.time() - (((days * 24 + hours) * 60 + minutes) * 60 + seconds)


def stale(info):
    """A slot whose owner, a PID that this script wrote, no longer runs, or is now another process that started after
    the slot was taken. Slots taken by hand have no PID: never stale."""
    if info is None or info[1] is None:
        return False
    if not alive(info[1]):
        return True
    begun = started(info[1]) if info[2] else None
    return begun is not None and begun > info[2] + 120


class Guard:
    """Serializes the scripts that take, reclaim and release slots, so that two of them never remove the same stale
    slot or one that another has just taken. Shell loops only `mkdir` and remove their own: they need no guard."""

    def __enter__(self):
        descriptor = os.open(f"{PREFIX}.guard", os.O_RDONLY | os.O_CREAT, 0o666)
        try:
            os.fchmod(descriptor, 0o666)    # other users of the Mac share it
        except OSError:
            pass
        self.file = os.fdopen(descriptor)
        fcntl.flock(self.file, fcntl.LOCK_EX)
        return self

    def __exit__(self, *_):
        fcntl.flock(self.file, fcntl.LOCK_UN)
        self.file.close()


def try_take(slots, label, pid):
    """Takes a free slot (reclaiming a stale one) and returns its path, or None when all are taken."""
    with Guard():
        for path in slots:
            if stale(owner(path)):
                shutil.rmtree(path, ignore_errors=True)
            try:
                os.mkdir(path)
            except FileExistsError:
                continue
            except OSError as error:
                if error.errno == errno.EEXIST:
                    continue
                raise
            with open(os.path.join(path, "owner"), "w") as file:
                file.write(f"{label} {time.strftime('%Y-%m-%d %H:%M:%S %Z')}\npid {pid}\nsince {time.time():.0f}\n")
            return path
    return None


def held_by(slots, pid):
    return [path for path in slots if (owner(path) or (None, None))[1] == pid]


def held_by_caller(slots, options):
    """The caller's slots: those of the PID given, else of this process (a shell such as zsh replaces itself with the
    last command of -c, which keeps its PID), and only when it holds none, of the parent."""
    if options.pid_given:
        return held_by(slots, options.pid)
    return held_by(slots, os.getpid()) or held_by(slots, os.getppid())


def acquire(options, count, limit):
    slots = [slot_path(index) for index in range(1, count + 1)]
    mine = held_by_caller(all_slots(count), options)
    if mine:
        print(f"heavy-slot: process {options.pid} already holds {mine[0]}; release it first", file=sys.stderr)
        return 1
    said = None
    while True:
        load = os.getloadavg()[0]
        if load <= limit:
            path = try_take(slots, options.label, options.pid)
            if path:
                print(path, flush=True)
                return 0
            kind, reason = "slots", f"all {count} slots are taken"
        else:
            kind, reason = "load", f"the load average is {load:.0f}, above {limit:g}"
        if options.no_wait:
            print(f"heavy-slot: {reason}", file=sys.stderr)
            return 1
        if kind != said:
            print(f"{time.strftime('%H:%M')} heavy-slot: waiting: {reason}", file=sys.stderr, flush=True)
            said = kind
        time.sleep(options.interval)


def release(options, count):
    with Guard():
        mine = held_by_caller(all_slots(count), options)
        for path in mine:
            shutil.rmtree(path, ignore_errors=True)
    if not mine:
        print(f"heavy-slot: process {options.pid} holds no slot", file=sys.stderr)
        return 0
    for path in mine:
        print(f"released {path}")
    return 0


def status(count, limit):
    print(f"load {os.getloadavg()[0]:.1f} (limit {limit:g}), {count} slots")
    for path in all_slots(count):
        info = owner(path)
        if info is None:
            state = "free"
        else:
            label, pid, since = info
            if pid is None:
                state = f"taken: {label} (no PID: taken by hand, freed only by its owner)"
            else:
                held = f", {max(0, time.time() - since) / 60:.0f} min" if since else ""
                state = f"{'free (owner ended)' if stale(info) else 'taken'}: {label} (pid {pid}{held})"
        print(f"{path}: {state}")
    return 0


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    commands = parser.add_subparsers(dest="command", required=True)
    take = commands.add_parser("acquire", help="wait for a slot and take it")
    take.add_argument("label", help="who holds it and for what, e.g. 'PR 123 fixture'")
    take.add_argument("--no-wait", action="store_true", help="exit 1 instead of waiting")
    take.add_argument("--interval", type=float, default=60, help=argparse.SUPPRESS)
    free = commands.add_parser("release", help="free the caller's slot")
    for command in (take, free):
        command.add_argument("--pid", type=int, help="the owner's PID (default: the process that called this script)")
    commands.add_parser("status", help="list the slots")
    options = parser.parse_args()
    options.pid_given = getattr(options, "pid", None) is not None
    if options.command != "status" and not options.pid_given:
        options.pid = os.getppid()
    count = setting("XCMUTATE_HEAVY_SLOTS", 4, int)
    limit = setting("XCMUTATE_HEAVY_MAX_LOAD", 60.0, float)
    if count < 1:
        sys.exit("heavy-slot: XCMUTATE_HEAVY_SLOTS must be at least 1")
    if options.command == "acquire":
        return acquire(options, count, limit)
    if options.command == "release":
        return release(options, count)
    return status(count, limit)


if __name__ == "__main__":
    try:
        sys.exit(main())
    except KeyboardInterrupt:
        sys.exit(130)
