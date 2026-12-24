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
- `acquire` waits (checking every few seconds) while every slot is taken, while the load average of the last minute is
  above the limit, or, for `--class background`, while background owners hold as many slots as they may; `--no-wait`
  exits 1 instead. Each caller holds at most one slot: `acquire` refuses a second.
- Classes: `foreground` (the default: the checks of a pull request) and `background` (long jobs such as the parts of a
  self-mutation run). With N slots, live background owners hold at most N - XCMUTATE_HEAVY_RESERVE of them (at least
  one), so that a pull request that arrives while long jobs run finds a slot; with one slot, either class takes it. A
  slot taken without a class (by an earlier version of this script or by a shell loop) counts as foreground. No owner
  is ever interrupted: the reservation only keeps background jobs from taking the last slots.
- Waiting callers are served in the order they arrived. Each `acquire` puts a ticket in a queue directory (the first
  slot's path with `.queue`) and takes a slot only when the callers whose tickets are older and still wait are not
  entitled to it: going through the queue from the oldest, each ticket that the rule above would let in takes one of
  the free slots, and the caller takes one only if any is left for it. A background ticket that the reservation holds
  back holds nothing, so a foreground check behind it goes first, and so does a waiter whose own load limit or number
  of slots (they may differ between callers) keeps it out. A ticket goes away when its caller takes a slot, gives up
  (`--no-wait`, Ctrl-C, SIGTERM, SIGHUP) or ends; the next caller drops a ticket whose waiting process or owner no
  longer runs, and a waiter whose owner ended stops waiting. A stopped waiter (Ctrl-Z) is passed over and keeps its
  place for when it goes on. `--no-wait` puts no ticket but still lets the older waiters go first, and so does a
  waiter that cannot write its ticket. A waiter that cannot queue its ticket tries again at each look, keeping the
  place it took at its first. Callers without a ticket (an earlier version of this script, a shell loop with `mkdir`)
  take a free slot as before, but an earlier version looks only once a minute, so later waiters with tickets may pass
  it until it is run again with this version.
- `release` removes only slots whose owner is the caller.
- Each request, wait, acquisition, refusal and release is appended to a local log (JSON, one line each; the label and
  the PID are in it). `summary` reads it and prints, per class, the time from request to acquisition and the time a
  slot was held, without labels, paths or PIDs, so that its output can be shared. A slot that was reclaimed because its
  owner ended without `release`, or that has no release in the log, has an unknown holding time.

Environment: XCMUTATE_HEAVY_SLOTS (number of slots, default 4), XCMUTATE_HEAVY_MAX_LOAD (default 60),
XCMUTATE_HEAVY_RESERVE (slots kept from background owners, default 1; 0 turns the reservation off),
XCMUTATE_HEAVY_LOCK (the first slot's path, default /tmp/xcmutate-heavy.lock; the queue and the guard file sit beside
it), XCMUTATE_HEAVY_LOG (the log, default
the first slot's path with `.log`; empty: no log).
"""

import argparse
import calendar
import collections
import errno
import fcntl
import glob
import json
import os
import re
import shutil
import signal
import subprocess
import sys
import time
import uuid

PREFIX = os.environ.get("XCMUTATE_HEAVY_LOCK", "/tmp/xcmutate-heavy.lock")
LOG = os.environ.get("XCMUTATE_HEAVY_LOG", PREFIX + ".log")
QUEUE = PREFIX + ".queue"
QUEUE_INTERVAL = 5    # how often, at most, a waiter with a ticket looks, in seconds
FOREGROUND, BACKGROUND = "foreground", "background"
CLASSES = (FOREGROUND, BACKGROUND)
REASONS = ("slots", "reserved", "queue", "load")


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


Owner = collections.namedtuple("Owner", "label pid since kind request limits holder started holder_started command",
                               defaults=(None, None, None, None, None))


def owner(path):
    """The owner of a taken slot (label line, pid, since, class, request id; None where unknown); None when the slot
    is free. Indexes 0 to 2 are the label, the PID and the time, as scripts/simulator-pool.py reads them."""
    if not os.path.isdir(path):
        return None
    return parse(os.path.join(path, "owner"))


def parse(path):
    """The fields of an owner file or a ticket: the label line, then lines `pid`, `since`, `class` and `request`."""
    try:
        with open(path) as file:
            lines = file.read().splitlines()
    except OSError:
        lines = []
    fields = dict(line.split(" ", 1) for line in lines[1:] if " " in line)
    pid = int(fields["pid"]) if fields.get("pid", "").isdigit() else None
    since = float(fields["since"]) if re.fullmatch(r"[\d.]+", fields.get("since", "")) else None
    kind = fields.get("class") if fields.get("class") in CLASSES else None
    holder = int(fields["owner"]) if fields.get("owner", "").isdigit() else None
    limits = fields.get("limits", "").split()
    try:
        limits = (int(limits[0]), int(limits[1]), float(limits[2])) if len(limits) == 3 else None
    except ValueError:
        limits = None
    return Owner(lines[0] if lines else "(no owner file)", pid, since, kind, fields.get("request"), limits, holder,
                 fields.get("started"), fields.get("owner-started"), fields.get("command"))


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


def owner_text(label, pid, kind, request, ticket=None):
    """An owner file, or with `ticket` (the owner's PID, the number of slots, the reservation and the load limit of
    the waiter) a ticket, whose `pid` is the waiting process."""
    text = (f"{label} {time.strftime('%Y-%m-%d %H:%M:%S %Z')}\npid {pid}\nsince {time.time():.0f}\nclass {kind}\n"
            f"request {request}\n")
    if ticket:
        holder, count, reserve, limit = ticket
        text += f"owner {holder}\nlimits {count} {reserve} {limit:g}\n"
        known = processes([pid, holder])
        for name, process in (("started", pid), ("owner-started", holder)):
            begun = known.get(process, ("", None, None))[1]
            if begun:
                text += f"{name} {begun}\n"
        command = known.get(pid, ("", None, None))[2]
        if command:
            text += f"command {' '.join(command.split())}\n"
    return text


def processes(pids):
    """For each running PID of `pids`, from one call of ps: (its state letter, "T" stopped and "Z" a zombie among them;
    when it started, as ps prints it to the second in UTC, or on Linux as clock ticks since boot, or None; its command
    line, or None). A PID that ps does not list but `kill` finds (a process that this ps may not see, or a system
    without ps) is given as ("", None, None); the others are missing."""
    pids = sorted({pid for pid in pids if pid is not None})
    if not pids:
        return {}
    # Linux: the state, and the start in clock ticks since boot, which no change of the clock moves
    if os.path.isdir("/proc/self"):
        result = {}
        for pid in pids:
            try:
                with open(f"/proc/{pid}/stat") as file:
                    fields = file.read().rsplit(")", 1)[1].split()
                with open(f"/proc/{pid}/cmdline", "rb") as file:
                    command = file.read().replace(b"\0", b" ").decode(errors="replace").strip()
                result[pid] = (fields[0], f"ticks {fields[19]}", command or None)
            except (OSError, IndexError):
                if alive(pid):
                    result[pid] = ("", None, None)
        return result
    try:
        lines = subprocess.run(["ps", "-ww", "-o", "pid=,stat=,lstart=,command=", "-p", ",".join(map(str, pids))],
                               capture_output=True, text=True, errors="replace",
                               env=dict(os.environ, LC_ALL="C", TZ="UTC0")).stdout.splitlines()
    except OSError:
        lines = []
    result = {}
    for line in lines:
        fields = line.split()    # the start is five words: Fri Dec 25 01:19:23 2026
        if len(fields) >= 7 and fields[0].isdigit():
            result[int(fields[0])] = (fields[1][:1], " ".join(fields[2:7]), " ".join(fields[7:]) or None)
    for pid in pids:
        if pid not in result and alive(pid):
            result[pid] = ("", None, None)
    return result


def moved(now, then):
    """Whether two start times from `processes` are those of different processes: clock ticks since boot (Linux)
    that differ, or times that ps printed in UTC more than 120 seconds apart, the slack that `stale` allows for slots
    (a clock adjusted since moves nothing that much, and a PID is not used again within two minutes). False when
    either is unknown or unreadable."""
    if now and then and (now.startswith("ticks ") or then.startswith("ticks ")):
        return now != then
    try:
        first, second = (calendar.timegm(time.strptime(text, "%a %b %d %H:%M:%S %Y")) for text in (now, then))
    except (TypeError, ValueError):
        return False
    return abs(first - second) > 120


def ticket_state(info, known):
    """"ended" when the waiting process no longer runs (or is a zombie, or its PID is another process now: one whose
    start time is not the one in the ticket, see `moved`, or whose command line is not the one in the ticket) or the
    owner it waits for has ended (judged the same way, but for the command line);
    "stopped" while it is stopped, or when the ticket cannot be read (it then holds nothing, but is not removed); else
    "waiting". `known` is the result of `processes` for the PIDs of the tickets and their owners."""
    if info.pid is None:
        return "stopped"
    state, begun, command = known.get(info.pid, ("Z", None, None))
    # A command line in parentheses is only the name: ps shows no more of another user's process
    another = command and info.command and not command.startswith("(") and " ".join(command.split()) != info.command
    if state == "Z" or moved(begun, info.started) or another:
        return "ended"
    holder, holder_begun, _ = known.get(info.holder, ("Z", None, None)) if info.holder is not None else ("", None, None)
    if holder == "Z" or moved(holder_begun, info.holder_started):
        return "ended"
    return "stopped" if state == "T" else "waiting"


def ticket_names():
    try:
        return sorted(name for name in os.listdir(QUEUE) if re.fullmatch(r"\d+-\w+", name))
    except OSError:
        return []


def last_number():
    """The number of the newest ticket in the queue (0 when there is none)."""
    names = ticket_names()
    return int(names[-1].split("-")[0]) if names else 0


def queue(before=None):
    """The tickets in the queue, oldest first: (path, Owner, its `ticket_state`); with `before`, only those whose names
    sort before it."""
    tickets = []
    for name in ticket_names():
        if before is not None and name >= before:
            break
        path = os.path.join(QUEUE, name)
        tickets.append((path, parse(path)))
    known = processes([pid for _, info in tickets for pid in (info.pid, info.holder)])
    return [(path, info, ticket_state(info, known)) for path, info in tickets]


def waiting(tickets):
    """Of `tickets` (from `queue`, older than the caller's place), those of waiters that wait and are still in the
    queue, as (path, Owner). Drops those that ended and passes over those that are stopped (they keep their place for
    when they go on). Call with the guard."""
    live = []
    for path, info, state in tickets:
        if info.pid == os.getpid():    # older than the caller's ticket, so left by a killed waiter whose PID it got
            state = "ended"
        if state == "stopped" or not os.path.exists(path):
            continue
        if state == "waiting":
            live.append((path, info))
            continue
        try:
            os.remove(path)
        except OSError:
            continue
        record("drop", id=info.request, **{"class": info.kind})
    return live


def enqueue(options, request, limits, number=None, quiet=False):
    """Puts a ticket for this process at the end of the queue and returns its path. The name starts with a number
    larger than any in the queue, so that the names sort in the order of arrival. Returns None when the queue cannot
    be written (another user's directory, for example): the caller then waits without a ticket, as before the queue."""
    with Guard():
        mask = os.umask(0)
        try:
            os.mkdir(QUEUE, 0o777)
            # Other users of the Mac queue too; as in /tmp, each removes only its own tickets (others' that ended are
            # passed over)
            os.chmod(QUEUE, 0o1777)
        except FileExistsError:
            pass
        except OSError:
            return None
        finally:
            os.umask(mask)
        last = last_number()
        number = number or max(time.time_ns(), last + 1)    # `number`: a place taken before (see `requeue`)
        path = os.path.join(QUEUE, f"{number:020d}-{request}")
        draft = path + ".new"    # written whole, then renamed: a ticket is never half written
        text = owner_text(options.label, os.getpid(), options.kind, request, (options.pid,) + limits)
        if "\nstarted " not in text or "\ncommand " not in text:
            # Without them, nobody could tell this ticket from one left by a killed waiter whose PID runs again
            if not quiet:
                print("heavy-slot: cannot read the start and command line of this process; waiting without a ticket"
                      " for now", file=sys.stderr)
            return None
        try:
            with open(draft, "w") as file:
                os.fchmod(file.fileno(), 0o644)    # others read it, whatever the umask
                file.write(text)
            os.rename(draft, path)
        except OSError as error:
            if not quiet:
                print(f"heavy-slot: cannot write a ticket in {QUEUE} ({error.strerror}); waiting without one for now",
                      file=sys.stderr)
            return None
        finally:
            dequeue(draft)
    return path


def requeue(ticket, place, options, request, limits):
    """The caller's ticket: a new one at the end of the queue when its own was removed meanwhile (by hand, say), and
    for a waiter that could not queue a ticket, one at the place it took when it first looked, tried again each look."""
    if ticket is not None and os.path.exists(ticket):
        return ticket
    if ticket is not None:
        return enqueue(options, request, limits)
    return enqueue(options, request, limits, number=int(place.split("-")[0]), quiet=True)


def dequeue(ticket):
    if ticket:
        try:
            os.remove(ticket)
        except OSError:
            pass


def pick(used, count, low):
    """The slot (its number) that a caller with `count` slots takes: the first free one above `low`, the fewest slots
    of any waiter, which leaves the first slots to waiters that may use only those; else the first free one."""
    free = [index for index in range(1, count + 1) if index not in used]
    above = [index for index in free if index > low]
    return (above or free or [None])[0]


def queued_refusal(kind, used, background, ahead, count, reserve, load, low=None):
    """Like `refusal`, after the waiters `ahead` have taken what the rule lets them: ("queue", …) when they leave
    nothing for this caller although the slots alone would let it in. `used` holds the numbers of the slots in use (1
    for the first); `ahead`, oldest first, the class, number of slots, reservation and load limit of each waiter, which
    may differ from the caller's: a waiter whose own limits keep it out takes nothing. Returns the reason (None: the
    caller may take a slot) and the slots in use once the waiters ahead took theirs."""
    def within(number, used):
        return sum(1 for index in used if index <= number)
    used = set(used)
    alone = refusal(kind, within(count, used), background, count, reserve)
    for other, its_count, its_reserve, its_limit in ahead:
        if load > its_limit:
            continue
        reason = refusal(other, within(its_count, used), background, its_count, its_reserve)
        if reason is None:
            used.add(pick(used, its_count, its_count if low is None else low))
            background += other == BACKGROUND
    if alone:
        return alone, used
    return ("queue" if refusal(kind, within(count, used), background, count, reserve) else None), used


def position(ticket=None):
    """Where a caller stands in the queue: the name of its ticket, or for one without a ticket (--no-wait, or a queue
    that it cannot write) a number after every ticket in the queue now, in the same form, so that those go first."""
    if ticket:
        return os.path.basename(ticket)
    last = last_number()
    return f"{max(time.time_ns(), last + 1):020d}"


def try_take(count, reserve, options, request, ticket=None, place=None, limit=float("inf"), load=0.0):
    """Takes a free slot (reclaiming stale ones) and returns (its path, None), or (None, the reason of the refusal).
    Waiters whose tickets sort before `place` (the caller's `position`) go first; `ticket` is the caller's own, removed
    when it takes a slot. `limit` is the caller's load limit, for tickets that do not name theirs, and `load` the load
    average now."""
    slots = [slot_path(index) for index in range(1, count + 1)]
    place = place or position(ticket)
    # The calls of ps run before the guard, so that others are not kept waiting for them: owners and waiters change
    # slowly, and an owner that changed meanwhile is judged as it is now (taken)
    judged = {}
    for path in all_slots(count):
        info = owner(path)
        if info is not None:
            judged[path] = (info, stale(info))
    tickets = queue(place)
    with Guard():
        owners = {}
        for path in all_slots(count):
            info = owner(path)
            if info is not None and judged.get(path) == (info, True):
                if path in slots:
                    shutil.rmtree(path, ignore_errors=True)
                    if not os.path.isdir(path):    # another user's slot may resist: then it is still in use
                        record("reclaim", id=info.request, **{"class": info.kind})
                        info = None
                else:
                    continue    # beyond the slots in use: left in place, as before, but holds nothing
            owners[path] = info
        used = {int(re.fullmatch(re.escape(PREFIX) + r"(\d*)", path).group(1) or 1)
                for path, info in owners.items() if info is not None}
        background = sum(1 for info in owners.values() if info is not None and info.kind == BACKGROUND)
        ahead = [(info.kind or FOREGROUND,) + (info.limits or (count, reserve, limit))
                 for path, info in waiting(tickets)]
        tickets = (parse(os.path.join(QUEUE, name)) for name in ticket_names())
        low = min([count] + [info.limits[0] for info in tickets if info.limits and info.limits[0] >= 1])
        reason, used = queued_refusal(options.kind, used, background, ahead, count, reserve, load, low)
        if reason:
            return None, reason
        # A slot that the waiters ahead leave, the first above `low` first (see `pick`)
        free = [index for index in range(1, count + 1) if index not in used]
        for path in [slot_path(index) for index in sorted(free, key=lambda index: (index <= low, index))]:
            try:
                os.mkdir(path)
            except FileExistsError:
                continue
            except OSError as error:
                if error.errno == errno.EEXIST:
                    continue
                raise
            with open(os.path.join(path, "owner"), "w") as file:
                file.write(owner_text(options.label, options.pid, options.kind, request))
            dequeue(ticket)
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
    if reason == "queue":
        return "checks that asked earlier wait for the free slots (served in the order of arrival)"
    return f"the load average is {load:.0f}, above {limit:g}"


def acquire(options, count, limit, reserve):
    mine = held_by_caller(all_slots(count), options)
    if mine:
        print(f"heavy-slot: process {options.pid} already holds {mine[0]}; release it first", file=sys.stderr)
        return 1
    request = uuid.uuid4().hex[:12]
    holder_begun = None if options.no_wait else processes([options.pid]).get(options.pid, ("", None, None))[1]
    kind = {"class": options.kind}
    record("request", id=request, label=options.label, pid=options.pid, slots=count, reserve=reserve, **kind)
    said, waited, ticket = None, [], None
    for number in (signal.SIGTERM, signal.SIGHUP):    # end through `finally`, which removes the ticket
        if signal.getsignal(number) == signal.SIG_DFL:    # not one that nohup or the caller ignores
            signal.signal(number, lambda received, _: sys.exit(128 + received))
    try:
        limits = (count, reserve, limit)
        if not options.no_wait:
            ticket = enqueue(options, request, limits)
        place = position(ticket)    # without a ticket: kept from the first look
        while True:
            # An owner that ended (judged as `ticket_state` judges it) would get a slot only to have it reclaimed
            state, begun, _ = (("", None, None) if options.no_wait
                               else processes([options.pid]).get(options.pid, ("Z", None, None)))
            if state == "Z" or moved(begun, holder_begun):
                record("cancel", id=request, **kind)
                print(f"heavy-slot: the owner (pid {options.pid}) ended; no longer waiting", file=sys.stderr)
                return 1
            requeued = ticket if options.no_wait else requeue(ticket, place, options, request, limits)
            if requeued != ticket:
                ticket, place = requeued, position(requeued) if requeued else place
            load = load_average()
            if load <= limit:
                path, reason = try_take(count, reserve, options, request, ticket, place, limit, load)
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
            # Look often: a slot freed waits for the first waiters entitled to it, which others may not take (one look
            # runs one ps for the whole queue)
            time.sleep(min(options.interval, QUEUE_INTERVAL))
    except (KeyboardInterrupt, SystemExit):
        record("cancel", id=request, **kind)
        raise
    finally:
        dequeue(ticket)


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
    tickets = queue()
    print(f"queue: {len(tickets)} waiting, served in the order of arrival" if tickets else "queue: none waiting")
    for number, (_, info, running) in enumerate(tickets, 1):
        age = f", {max(0, time.time() - info.since) / 60:.0f} min" if info.since else ""
        ended = {"waiting": "", "stopped": "; stopped or unreadable: passed over until it goes on",
                 "ended": "; ended: dropped by the next caller"}[running]
        print(f"  {number}. {info.label} (pid {info.pid}, {info.kind or FOREGROUND}{age}{ended})")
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
