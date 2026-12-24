#!/usr/bin/python3
"""Takes and releases one of a few slots for a heavy local check, so that the agents and people who share a Mac run
only a few heavy checks at a time (fixtures, regressions, Muter and the like).

    scripts/heavy-slot.py acquire <label>     # waits for a free slot and a load below the limit; prints the slot
    scripts/heavy-slot.py acquire --class background <label>    # a long job, which leaves the last slot to others
    scripts/heavy-slot.py release             # frees the slot of the caller
    scripts/heavy-slot.py status              # every slot, its owner and whether that owner still runs
    scripts/heavy-slot.py summary             # how long requests waited and slots were held, from the log

Take, run and release in one shell, so that the slot belongs to the shell that runs the check:

    scripts/heavy-slot.py acquire "PR 123 regressions" && { scripts/verify-regressions.sh; scripts/heavy-slot.py release; }

A slot is a directory, /tmp/xcmutate-heavy.lock for the first and /tmp/xcmutate-heavy.lock2 … lockN for the others,
taken with `mkdir` and holding a file `owner`: its first line is the label and the time, the next lines the PID of the
owner, the time in seconds, the class and the id of the request. A shell loop that takes a slot with `mkdir` and writes
only the first line works alongside this script: such a slot counts as taken until its owner removes it.

- The owner is the process that called the script (its parent; `--pid` names another). A slot whose owner no longer
  runs, or whose PID now belongs to a process that started after the slot was taken, is free: a check that crashed,
  or a shell that ended without `release`, holds nothing. `release` also accepts the script's own PID as the owner's,
  for a shell such as zsh that replaces itself with the last command of `-c`.
- `acquire` waits (checking once a minute) while every slot is taken, while the load average of the last minute is
  above the limit, or, for `--class background`, while background owners hold as many slots as they may; `--no-wait`
  exits 1 instead. Each caller holds at most one slot: `acquire` refuses a second.
- Classes: `foreground` (the default: the checks of a pull request) and `background` (long jobs such as the parts of a
  self-mutation run). With N slots, live background owners hold at most N - XCMUTATE_HEAVY_RESERVE of them (at least
  one), so that a pull request that arrives while long jobs run finds a slot; with one slot, either class takes it. A
  slot taken without a class (by an earlier version of this script or by a shell loop) counts as foreground. No owner
  is ever interrupted: the reservation only keeps background jobs from taking the last slots.
- `release` removes only slots whose owner is the caller.
- Each request, wait, acquisition, refusal and release is appended to a local log (JSON, one line each; the label and
  the PID are in it). `summary` reads it and prints, per class, the time from request to acquisition and the time a
  slot was held, without labels, paths or PIDs, so that its output can be shared. A slot that was reclaimed because its
  owner ended without `release`, or that has no release in the log, has an unknown holding time.

Environment: XCMUTATE_HEAVY_SLOTS (number of slots, default 4), XCMUTATE_HEAVY_MAX_LOAD (default 60),
XCMUTATE_HEAVY_RESERVE (slots kept from background owners, default 1; 0 turns the reservation off),
XCMUTATE_HEAVY_LOCK (the first slot's path, default /tmp/xcmutate-heavy.lock), XCMUTATE_HEAVY_LOG (the log, default
the first slot's path with `.log`; empty: no log).
"""

import argparse
import collections
import errno
import fcntl
import glob
import json
import os
import re
import shutil
import subprocess
import sys
import time
import uuid

PREFIX = os.environ.get("XCMUTATE_HEAVY_LOCK", "/tmp/xcmutate-heavy.lock")
LOG = os.environ.get("XCMUTATE_HEAVY_LOG", PREFIX + ".log")
FOREGROUND, BACKGROUND = "foreground", "background"
CLASSES = (FOREGROUND, BACKGROUND)
REASONS = ("slots", "reserved", "load")


def setting(name, default, kind):
    value = os.environ.get(name)
    try:
        return kind(value) if value else default
    except ValueError:
        sys.exit(f"heavy-slot: {name}={value} is not a number")


def now():
    """The time for the log; XCMUTATE_HEAVY_TEST_NOW fixes it for tests."""
    fake = os.environ.get("XCMUTATE_HEAVY_TEST_NOW")
    return float(fake) if fake else time.time()


def load_average():
    """The load average of the last minute; XCMUTATE_HEAVY_TEST_LOAD replaces it for tests."""
    fake = os.environ.get("XCMUTATE_HEAVY_TEST_LOAD")
    return float(fake) if fake else os.getloadavg()[0]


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


def background_limit(count, reserve):
    """How many live background owners may hold slots at once: all but `reserve` of `count`, and at least one."""
    if count <= 1:
        return count
    return count - min(max(reserve, 0), count - 1)


def refusal(kind, taken, background, count, reserve):
    """Why a caller of class `kind` cannot take a slot now, or None when it can: "slots" when `taken` (the slots in use,
    by any owner) reaches `count`, "reserved" when `background` (the live background owners) reaches the limit of
    background owners. scripts/heavy-slot-replay.py decides with this too."""
    if taken >= count:
        return "slots"
    if kind == BACKGROUND and background >= background_limit(count, reserve):
        return "reserved"
    return None


def alive(pid):
    """Whether `pid` runs. A zombie (a process that has ended and that its parent has not reaped) does not: an owner
    whose parent ended before it is reaped by PID 1, and a PID 1 that reaps nothing (`tail -f /dev/null` in a Docker
    container, as in GitHub's container jobs) leaves it a zombie for good, which `kill(pid, 0)` still finds."""
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    return not zombie(pid)


def zombie(pid):
    """Whether `pid` is a zombie, or has ended since `kill(pid, 0)` found it: from /proc where there is one (Linux),
    else from ps; False when unknown."""
    try:
        with open(f"/proc/{pid}/stat") as file:
            # pid (command) state ...: the command may hold spaces and parentheses
            return file.read().rpartition(")")[2].split()[:1] == ["Z"]
    except FileNotFoundError:
        if os.path.isdir("/proc/self"):
            return True
    except OSError:
        return False
    try:
        state = subprocess.run(["ps", "-o", "stat=", "-p", str(pid)], capture_output=True, text=True).stdout.strip()
    except OSError:
        return False
    return state.startswith("Z")


Owner = collections.namedtuple("Owner", "label pid since kind request")


def owner(path):
    """The owner of a taken slot (label line, pid, since, class, request id; None where unknown); None when the slot
    is free. Indexes 0 to 2 are the label, the PID and the time, as scripts/simulator-pool.py reads them."""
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
    kind = fields.get("class") if fields.get("class") in CLASSES else None
    return Owner(lines[0] if lines else "(no owner file)", pid, since, kind, fields.get("request"))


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


def record(event, **fields):
    """Appends one event to the log. The log is optional: one that cannot be written never stops a check."""
    if not LOG:
        return
    line = json.dumps(dict(time=round(now(), 3), event=event, **fields)) + "\n"
    try:
        descriptor = os.open(LOG, os.O_WRONLY | os.O_APPEND | os.O_CREAT, 0o666)
        try:
            try:
                os.fchmod(descriptor, 0o666)    # other users of the Mac append to it too
            except OSError:
                pass
            os.write(descriptor, line.encode())
        finally:
            os.close(descriptor)
    except OSError:
        pass


class Guard:
    """Serializes the scripts that take, reclaim and release slots, so that two of them never remove the same stale
    slot or one that another has just taken, and so that the number of background owners does not change while one of
    them decides. Shell loops only `mkdir` and remove their own: they need no guard."""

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


def try_take(count, reserve, options, request):
    """Takes a free slot (reclaiming stale ones) and returns (its path, None), or (None, the reason of the refusal)."""
    slots = [slot_path(index) for index in range(1, count + 1)]
    with Guard():
        owners = {}
        for path in all_slots(count):
            info = owner(path)
            if info is not None and stale(info):
                if path in slots:
                    shutil.rmtree(path, ignore_errors=True)
                    record("reclaim", id=info.request, **{"class": info.kind})
                    info = None
                else:
                    continue    # beyond the slots in use: left in place, as before, but holds nothing
            owners[path] = info
        taken = sum(1 for path in slots if owners.get(path) is not None)
        background = sum(1 for info in owners.values() if info is not None and info.kind == BACKGROUND)
        reason = refusal(options.kind, taken, background, count, reserve)
        if reason:
            return None, reason
        for path in slots:
            try:
                os.mkdir(path)
            except FileExistsError:
                continue
            except OSError as error:
                if error.errno == errno.EEXIST:
                    continue
                raise
            with open(os.path.join(path, "owner"), "w") as file:
                file.write(f"{options.label} {time.strftime('%Y-%m-%d %H:%M:%S %Z')}\npid {options.pid}\n"
                           f"since {time.time():.0f}\nclass {options.kind}\nrequest {request}\n")
            return path, None
    return None, "slots"    # a shell loop took the last one meanwhile


def held_by(slots, pid):
    return [path for path in slots if (owner(path) or (None, None))[1] == pid]


def held_by_caller(slots, options):
    """The caller's slots: those of the PID given, else of this process (a shell such as zsh replaces itself with the
    last command of -c, which keeps its PID), and only when it holds none, of the parent."""
    if options.pid_given:
        return held_by(slots, options.pid)
    return held_by(slots, os.getpid()) or held_by(slots, os.getppid())


def explain(reason, count, reserve, load, limit):
    if reason == "slots":
        return f"all {count} slots are taken"
    if reason == "reserved":
        held = background_limit(count, reserve)
        rest = count - held
        return (f"background checks hold {held} of the {count} slots, as many as they may; the other {rest} "
                f"{'is' if rest == 1 else 'are'} kept for other checks (XCMUTATE_HEAVY_RESERVE)")
    return f"the load average is {load:.0f}, above {limit:g}"


def acquire(options, count, limit, reserve):
    mine = held_by_caller(all_slots(count), options)
    if mine:
        print(f"heavy-slot: process {options.pid} already holds {mine[0]}; release it first", file=sys.stderr)
        return 1
    request = uuid.uuid4().hex[:12]
    kind = {"class": options.kind}
    record("request", id=request, label=options.label, pid=options.pid, slots=count, reserve=reserve, **kind)
    said, waited = None, []
    try:
        while True:
            load = load_average()
            if load <= limit:
                path, reason = try_take(count, reserve, options, request)
                if path:
                    record("acquire", id=request, waited=waited, **kind)
                    print(path, flush=True)
                    return 0
            else:
                reason = "load"
            if reason not in waited:
                waited.append(reason)
            text = explain(reason, count, reserve, load, limit)
            if options.no_wait:
                record("busy", id=request, reason=reason, **kind)
                print(f"heavy-slot: {text}", file=sys.stderr)
                return 1
            if reason != said:
                record("wait", id=request, reason=reason, **kind)
                print(f"{time.strftime('%H:%M')} heavy-slot: waiting: {text}", file=sys.stderr, flush=True)
                said = reason
            time.sleep(options.interval)
    except KeyboardInterrupt:
        record("cancel", id=request, **kind)
        raise


def release(options, count):
    with Guard():
        mine = held_by_caller(all_slots(count), options)
        for path in mine:
            info = owner(path)
            shutil.rmtree(path, ignore_errors=True)
            record("release", id=info.request if info else None, **{"class": info.kind if info else None})
    if not mine:
        print(f"heavy-slot: process {options.pid} holds no slot", file=sys.stderr)
        return 0
    for path in mine:
        print(f"released {path}")
    return 0


def status(count, limit, reserve):
    print(f"load {os.getloadavg()[0]:.1f} (limit {limit:g}), {count} slots, "
          f"at most {background_limit(count, reserve)} for background checks")
    for path in all_slots(count):
        info = owner(path)
        if info is None:
            state = "free"
        elif info.pid is None:
            state = f"taken: {info.label} (no PID: taken by hand, freed only by its owner)"
        else:
            held = f", {max(0, time.time() - info.since) / 60:.0f} min" if info.since else ""
            kind = info.kind or "no class: counts as foreground"
            state = f"{'free (owner ended)' if stale(info) else 'taken'}: {info.label} (pid {info.pid}, {kind}{held})"
        print(f"{path}: {state}")
    return 0


def read_log(path):
    """The requests of a log, in the order they were made: dicts with kind (the class), request, acquire and end
    (times; end is that of the release, None when there is none or the slot was reclaimed), ended ("release",
    "reclaim" or None), refused (the reason of --no-wait's refusal), cancelled and waited (the reasons)."""
    requests = {}
    try:
        with open(path) as file:
            lines = file.read().splitlines()
    except OSError as error:
        sys.exit(f"heavy-slot: cannot read the log {path}: {error.strerror}")
    for line in lines:
        try:
            event = json.loads(line)
            kind, at, request = event["event"], float(event["time"]), event.get("id")
        except (ValueError, KeyError, TypeError):
            continue
        if not isinstance(request, str):
            continue
        if kind == "request":
            requests[request] = dict(kind=BACKGROUND if event.get("class") == BACKGROUND else FOREGROUND, request=at,
                                     acquire=None, end=None, ended=None, refused=None, cancelled=False, waited=[])
            continue
        entry = requests.get(request)
        if entry is None:
            continue
        if kind == "acquire":
            entry["acquire"] = at
            entry["waited"] = [reason for reason in event.get("waited") or [] if reason in REASONS]
        elif kind == "busy":
            entry["refused"] = event.get("reason") if event.get("reason") in REASONS else "slots"
        elif kind == "cancel":
            entry["cancelled"] = True
        elif kind in ("release", "reclaim") and entry["ended"] is None:
            entry["ended"] = kind
            entry["end"] = at if kind == "release" else None
    return list(requests.values())


def percentile(values, fraction):
    ordered = sorted(values)
    return ordered[min(len(ordered) - 1, int(fraction * len(ordered)))] if ordered else None


def summarize(requests):
    """Per class: counts, waits (request to acquisition) and holding times, in minutes. No labels, paths or PIDs."""
    result = {}
    for kind in CLASSES:
        mine = [entry for entry in requests if entry["kind"] == kind]
        acquired = [entry for entry in mine if entry["acquire"] is not None]
        waits = [(entry["acquire"] - entry["request"]) / 60 for entry in acquired]
        held = [(entry["end"] - entry["acquire"]) / 60 for entry in acquired if entry["end"] is not None]
        reasons = collections.Counter(reason for entry in acquired for reason in entry["waited"])
        reasons.update(entry["refused"] for entry in mine if entry["refused"])
        result[kind] = dict(
            requests=len(mine), acquired=len(acquired),
            waited=sum(1 for entry in acquired if entry["waited"]),
            refused=sum(1 for entry in mine if entry["refused"]),
            cancelled=sum(1 for entry in mine if entry["cancelled"] and entry["acquire"] is None),
            pending=sum(1 for entry in mine
                        if entry["acquire"] is None and not entry["refused"] and not entry["cancelled"]),
            wait=dict(median=percentile(waits, 0.5), p90=percentile(waits, 0.9), longest=max(waits, default=None),
                      total=sum(waits)),
            held=dict(median=percentile(held, 0.5), longest=max(held, default=None), total=sum(held),
                      unknown=len(acquired) - len(held)),
            reasons={reason: reasons[reason] for reason in REASONS if reasons[reason]})
    return result


def minutes(value):
    return "-" if value is None else f"{value:.1f} min"


def summary(options):
    requests = read_log(options.log)
    result = summarize(requests)
    if options.json:
        print(json.dumps(result, indent=2, sort_keys=True))
        return 0
    print(f"{len(requests)} requests in the log")
    for kind, data in result.items():
        if not data["requests"]:
            continue
        wait, held = data["wait"], data["held"]
        print(f"{kind}: {data['requests']} requests, {data['acquired']} acquired ({data['waited']} after waiting), "
              f"{data['refused']} refused (--no-wait), {data['cancelled']} cancelled while waiting, "
              f"{data['pending']} not acquired (still waiting, or ended without a record)")
        print(f"  wait from request to slot: median {minutes(wait['median'])}, 90th percentile {minutes(wait['p90'])}, "
              f"longest {minutes(wait['longest'])}, total {minutes(wait['total'])}")
        if data["reasons"]:
            print("  waited or refused because of: "
                  + ", ".join(f"{reason} {number}" for reason, number in data["reasons"].items()))
        print(f"  held: median {minutes(held['median'])}, longest {minutes(held['longest'])}, "
              f"total {minutes(held['total'])}; unknown for {held['unknown']} (no release in the log, or the owner "
              "ended without one)")
    return 0


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    commands = parser.add_subparsers(dest="command", required=True)
    take = commands.add_parser("acquire", help="wait for a slot and take it")
    take.add_argument("label", help="who holds it and for what, e.g. 'PR 123 fixture'")
    take.add_argument("--class", dest="kind", choices=CLASSES, default=FOREGROUND,
                      help="background: a long job, which leaves the reserved slots to others (default foreground)")
    take.add_argument("--no-wait", action="store_true", help="exit 1 instead of waiting")
    take.add_argument("--interval", type=float, default=60, help=argparse.SUPPRESS)
    free = commands.add_parser("release", help="free the caller's slot")
    for command in (take, free):
        command.add_argument("--pid", type=int, help="the owner's PID (default: the process that called this script)")
    commands.add_parser("status", help="list the slots")
    report = commands.add_parser("summary", help="waits and holding times from the log, without labels or PIDs")
    report.add_argument("--log", default=LOG, help="the log to read (default: XCMUTATE_HEAVY_LOG or its default)")
    report.add_argument("--json", action="store_true", help="print JSON")
    options = parser.parse_args()
    options.pid_given = getattr(options, "pid", None) is not None
    if options.command in ("acquire", "release") and not options.pid_given:
        options.pid = os.getppid()
    count = setting("XCMUTATE_HEAVY_SLOTS", 4, int)
    limit = setting("XCMUTATE_HEAVY_MAX_LOAD", 60.0, float)
    reserve = setting("XCMUTATE_HEAVY_RESERVE", 1, int)
    if count < 1:
        sys.exit("heavy-slot: XCMUTATE_HEAVY_SLOTS must be at least 1")
    if options.command == "acquire":
        return acquire(options, count, limit, reserve)
    if options.command == "release":
        return release(options, count)
    if options.command == "summary":
        if not options.log:
            sys.exit("heavy-slot: no log (XCMUTATE_HEAVY_LOG is empty); name one with --log")
        return summary(options)
    return status(count, limit, reserve)


if __name__ == "__main__":
    try:
        sys.exit(main())
    except KeyboardInterrupt:
        sys.exit(130)
