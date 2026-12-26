#!/usr/bin/python3
"""Takes and releases one of a few slots for a heavy local check, so that the agents and people who share a Mac run
only a few heavy checks at a time (fixtures, regressions, Muter and the like).

    scripts/heavy-slot.py acquire <label>     # waits for a free slot and a load below the limit; prints the slot
    scripts/heavy-slot.py acquire --class background <label>    # a long job, which leaves the last slot to others
    scripts/heavy-slot.py acquire --class short <label>         # a rerun of minutes, which may take the short lane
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
  above the limit, for `--class background` while background owners hold as many slots as they may, or, for a caller
  that is not short, while the short lane (below) keeps the free slots; `--no-wait`
  exits 1 instead. Each caller holds at most one slot: `acquire` refuses a second.
- Classes: `foreground` (the default: the checks of a pull request) and `background` (long jobs such as the parts of a
  self-mutation run). With N slots, live background owners hold at most N - XCMUTATE_HEAVY_RESERVE of them (at least
  one), so that a pull request that arrives while long jobs run finds a slot; with one slot, either class takes it. A
  slot taken without a class (by an earlier version of this script or by a shell loop) counts as foreground. No owner
  is ever interrupted: the reservation only keeps background jobs from taking the last slots.
- Short reruns: a third class, `short`, is for reruns that take minutes (`self-mutation --only` of a few mutants, the
  unit tests, a short verify script), which are often the last step before a pull request merges. Short waiters are
  served before the others, oldest first, so that a short rerun waits for the next slot that is freed and not for
  every whole check that asked before it; among the others the order of arrival stays. A short caller is never held
  back by the reservation. XCMUTATE_HEAVY_SHORT_LANE (default 0) also keeps slots for short owners: with N slots, the
  owners that are not short hold at most N - XCMUTATE_HEAVY_SHORT_LANE, and the background limit is counted from that
  number; the lane takes no slot that the reservation keeps (it is at most N - 1 - XCMUTATE_HEAVY_RESERVE), so that a
  pull request still finds a slot while background jobs run. Such a lane makes short reruns start at once but leaves its slot idle between them, which
  on a busy day costs the whole checks more than the reruns gain (scripts/heavy-slot-replay.py --short-lane on
  scripts/fixtures/heavy-slot/short-reruns.txt). A short owner that holds its slot longer than
  XCMUTATE_HEAVY_SHORT_MINUTES (default 30) is logged (`overrun`) when it releases the slot (not when the slot of an
  owner that ended is reclaimed: when it ended is not known), `status` marks it while it runs, and `summary` counts
  such owners, so that the class is not used for long checks unnoticed. An earlier version of this script serves short
  waiters in the order of arrival and keeps no lane. Each waiter's ticket names its lane, and others judge it by that
  lane, as they do with its reservation.
- Waiting callers are served in the order they arrived, short waiters before the others (above). Each `acquire` puts
  a ticket in a queue directory (the first slot's path with `.queue`) and takes a slot only when the callers served
  before it that still wait (every short waiter, then the older others; for a short caller, the older short waiters)
  are not entitled to it: going through them in that order, each ticket that the rule above would let in takes one of
  the free slots, and the caller takes one only if any is left for it. A background ticket that the reservation holds
  back holds nothing, so a foreground check behind it goes first, and so does a waiter whose own load limit or number
  of slots (they may differ between callers) keeps it out. A ticket goes away when its caller takes a slot, gives up
  (`--no-wait`, Ctrl-C, SIGTERM, SIGHUP) or ends; the next caller drops a ticket whose waiting process or owner no
  longer runs, and a waiter whose owner ended stops waiting. A stopped waiter (Ctrl-Z) is passed over and keeps its
  place for when it goes on. `--no-wait` puts no ticket but still lets the waiters served before it go first, and so does a
  waiter that cannot write its ticket. A waiter that cannot queue its ticket tries again at each look, keeping the
  place it took at its first. Callers without a ticket (an earlier version of this script, a shell loop with `mkdir`)
  take a free slot as before, but an earlier version looks only once a minute, so later waiters with tickets may pass
  it until it is run again with this version.
- `release` removes only slots whose owner is the caller.
- Each request, wait, acquisition, refusal and release is appended to a local log (JSON, one line each; the label and
  the PID are in it). `summary` reads it and prints, per class, the time from request to acquisition and the time a
  slot was held, without labels, paths or PIDs, so that its output can be shared. A slot that was reclaimed because its
  owner ended without `release`, or that has no release in the log, has an unknown holding time.

Limits that follow the load: a config file (XCMUTATE_HEAVY_CONF, default the first slot's path with `.conf`), read at
every look, so that callers that already wait follow a change without being started again. It holds four lines
`<key> <value>` (`#` starts a comment):

    min 2       # slots allowed while the 5-minute load average is at or above `low` (at least 1)
    max 6       # slots allowed while the 5-minute load average is below `low` (at least `min`)
    low 20      # the 5-minute load average below which `max` slots are allowed
    high 60     # no new slot while the 1-minute load average is above it (replaces XCMUTATE_HEAVY_MAX_LOAD)

While the file exists, it replaces XCMUTATE_HEAVY_SLOTS and XCMUTATE_HEAVY_MAX_LOAD for every caller of this version,
and every slot in use counts against the limit, also one beyond it (taken while the limit was higher): a lower limit
takes no slot away from its owner, it only gives no new slot until enough are released. The reservation and the
classes apply to the limit of the moment. `status` prints the limit and why. A file that cannot be read, or that
lacks a key, gives one twice or has a value that is not a finite number, is reported once and ignored (the environment
applies) until it is fixed. Write it to another name, make it readable by every user of the Mac (`chmod 644`) and
rename it into place, so that nobody reads it half written. Without the file, the environment applies as before.

Environment: XCMUTATE_HEAVY_SLOTS (number of slots, default 4), XCMUTATE_HEAVY_MAX_LOAD (default 60),
XCMUTATE_HEAVY_RESERVE (slots kept from background owners, default 1; 0 turns the reservation off),
XCMUTATE_HEAVY_SHORT_LANE (slots kept for short owners, default 0), XCMUTATE_HEAVY_SHORT_MINUTES
(how long a short owner may hold its slot before it is logged, default 30),
XCMUTATE_HEAVY_LOCK (the first slot's path, default /tmp/xcmutate-heavy.lock; the queue, the guard file and the config
file sit beside it), XCMUTATE_HEAVY_CONF (the config file above), XCMUTATE_HEAVY_LOG (the log, default the first slot's
path with `.log`; empty: no log).
"""

import argparse
import calendar
import collections
import errno
import fcntl
import glob
import json
import math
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
CONF = os.environ.get("XCMUTATE_HEAVY_CONF", PREFIX + ".conf")
CONF_KEYS = ("min", "max", "low", "high")
QUEUE_INTERVAL = 5    # how often, at most, a waiter with a ticket looks, in seconds
FOREGROUND, BACKGROUND, SHORT = "foreground", "background", "short"
CLASSES = (FOREGROUND, BACKGROUND, SHORT)
REASONS = ("slots", "lane", "reserved", "queue", "load")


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


def load_averages():
    """The load averages of the last minute and of the last five minutes. For tests, XCMUTATE_HEAVY_TEST_LOAD_FILE names
    a file read at each call, else XCMUTATE_HEAVY_TEST_LOAD gives the values: `<1-minute> [<5-minute>]`, one number
    standing for both."""
    fake = None
    path = os.environ.get("XCMUTATE_HEAVY_TEST_LOAD_FILE")
    if path:
        try:
            with open(path) as file:
                fake = file.read()
        except OSError:
            pass
    if not (fake or "").split():
        fake = os.environ.get("XCMUTATE_HEAVY_TEST_LOAD")
    words = (fake or "").split()[:2]
    if words:
        try:
            return float(words[0]), float(words[-1])
        except ValueError:
            sys.exit(f"heavy-slot: the test load {' '.join(words)} is not a number")
    one, five, _ = os.getloadavg()
    return one, five


COMPLAINED = set()    # the problems of the config file already reported by this process


def read_config():
    """The limits of the config file (CONF): a dict with min, max (ints), low and high (floats); None when there is no
    file, or when it cannot be read whole (a missing key, a value that is not a number), which is reported once."""
    try:
        with open(CONF, encoding="utf-8", errors="replace") as file:    # bad bytes: a line that cannot be read
            text = file.read()
    except FileNotFoundError:
        return None
    except OSError as error:
        return complain(f"cannot read {CONF} ({error.strerror})")
    values = {}
    for line in text.splitlines():
        line = line.split("#", 1)[0].strip()
        if not line:
            continue
        match = re.fullmatch(r"(\w+)\s*(?:=|\s)\s*(\S+)", line)
        if not match or match.group(1) not in CONF_KEYS:
            return complain(f"{CONF}: cannot read the line '{line}' (keys: {', '.join(CONF_KEYS)})")
        key, value = match.groups()
        if key in values:
            return complain(f"{CONF}: {key} is given twice")
        try:
            values[key] = int(value) if key in ("min", "max") else float(value)
        except ValueError:
            values[key] = None
        if values[key] is None or not math.isfinite(values[key]):
            return complain(f"{CONF}: {key} {value} is not {'a whole' if key in ('min', 'max') else 'a finite'} number")
    missing = [key for key in CONF_KEYS if key not in values]
    if missing:
        return complain(f"{CONF}: no {', '.join(missing)}")
    if not 1 <= values["min"] <= values["max"]:
        return complain(f"{CONF}: min {values['min']} and max {values['max']} must keep 1 <= min <= max")
    return values


def complain(text):
    if text not in COMPLAINED:
        COMPLAINED.add(text)
        print(f"heavy-slot: {text}; ignoring the config file, the environment applies", file=sys.stderr, flush=True)
    return None


Limits = collections.namedtuple("Limits", "count limit reserve adaptive why")


def current_limits(count, limit, reserve, five=None):
    """The limits of the moment: from the config file when there is one (the number of slots from `five`, the 5-minute
    load average, read when not given), else `count` and `limit` from the environment. `why` says where they come
    from."""
    config = read_config()
    if config is None:
        because = "ignored, see above" if os.path.exists(CONF) else "none"
        return Limits(count, limit, reserve, False, f"fixed: XCMUTATE_HEAVY_SLOTS (config file {CONF}: {because})")
    if five is None:
        five = load_averages()[1]
    if five < config["low"]:
        count, why = config["max"], f"the 5-minute load average {five:.1f} is below low {config['low']:g}: max"
    else:
        count, why = config["min"], f"the 5-minute load average {five:.1f} is not below low {config['low']:g}: min"
    return Limits(count, config["high"], reserve, True, f"{why} {count}, from {CONF}")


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


def long_limit(count, lane, reserve=0):
    """How many owners that are not short may hold slots at once: all but `lane` of `count`, and at least one more
    than the reservation leaves to background owners, so that the lane never takes the slots that the reservation
    keeps for pull requests."""
    if count <= 1:
        return count
    return count - min(max(lane, 0), max(count - 1 - max(reserve, 0), 0))


def refusal(kind, taken, background, count, reserve, short=0, lane=0):
    """Why a caller of class `kind` cannot take a slot now, or None when it can: "slots" when `taken` (the slots in use,
    by any owner) reaches `count`; for a caller that is not short, "lane" when the owners that are not short (`taken`
    less `short`, the live short owners) reach the limit that the short lane leaves them; "reserved" when `background`
    (the live background owners) reaches the limit of background owners, counted from that limit.
    scripts/heavy-slot-replay.py decides with this too."""
    if taken >= count:
        return "slots"
    if kind == SHORT:
        return None
    longs = long_limit(count, lane, reserve)
    if taken - short >= longs:
        return "lane"
    if kind == BACKGROUND and background >= background_limit(longs, reserve):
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


Owner = collections.namedtuple("Owner",
                               "label pid since kind request limits holder started holder_started command adaptive lane",
                               defaults=(None, None, None, None, None, None, None))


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
                 fields.get("started"), fields.get("owner-started"), fields.get("command"), fields.get("adaptive"),
                 int(fields["lane"]) if fields.get("lane", "").isdigit() else None)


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


def owner_text(label, pid, kind, request, ticket=None, follows=False):
    """An owner file, or with `ticket` (the owner's PID, the number of slots, the reservation and the load limit of
    the waiter) a ticket, whose `pid` is the waiting process; `follows`: the waiter follows the config file now."""
    text = (f"{label} {time.strftime('%Y-%m-%d %H:%M:%S %Z')}\npid {pid}\nsince {time.time():.0f}\nclass {kind}\n"
            f"request {request}\n")
    if ticket:
        holder, count, reserve, limit = ticket
        text += f"owner {holder}\nlimits {count} {reserve} {limit:g}\n"
        if follows:
            text += adaptive_line()
        known = processes([pid, holder])
        for name, process in (("started", pid), ("owner-started", holder)):
            begun = known.get(process, ("", None, None))[1]
            if begun:
                text += f"{name} {begun}\n"
        command = known.get(pid, ("", None, None))[2]
        if command:
            text += f"command {' '.join(command.split())}\n"
        text += f"lane {short_lane()}\n"
    return text


def adaptive_line():
    """The line of a ticket whose waiter read the config file at its last look: others that read the same file judge
    it by the limits of the moment, and by `limits` (its environment) otherwise (see `mark`)."""
    return f"adaptive {CONF}\n"


def mark(ticket, follows):
    """Rewrites the `adaptive` line of the caller's ticket when whether it follows the config file changed (the file
    appeared, went away, or became unreadable for this user), keeping its name and so its place."""
    with Guard():
        try:
            with open(ticket) as file:
                lines = file.read().splitlines()
            # The first line is the label, which may start with the same word
            lines = [line + "\n" for number, line in enumerate(lines) if number == 0 or not line.startswith("adaptive ")]
        except OSError:
            return
        draft = ticket + ".new"
        try:
            with open(draft, "w") as file:
                os.fchmod(file.fileno(), 0o644)
                file.write("".join(lines) + (adaptive_line() if follows else ""))
            if os.path.exists(ticket):    # not one removed meanwhile
                os.rename(draft, ticket)
        except OSError:
            pass
        finally:
            dequeue(draft)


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


def ahead_of(kind, place):
    """The tickets (as `queue` gives them) of the waiters served before a caller of class `kind` at `place`: short
    waiters first, oldest first, and for a caller that is not short, then the other waiters older than it."""
    tickets = [ticket for ticket in queue() if os.path.basename(ticket[0]) != place]
    shorts = [ticket for ticket in tickets if ticket[1].kind == SHORT
              and (kind != SHORT or os.path.basename(ticket[0]) < place)]
    if kind == SHORT:
        return shorts
    return shorts + [ticket for ticket in tickets if ticket[1].kind != SHORT and os.path.basename(ticket[0]) < place]


def waiting(tickets):
    """Of `tickets` (from `ahead_of`, served before the caller), those of waiters that wait and are still in the
    queue, as (path, Owner). Drops those that ended and passes over those that are stopped (they keep their place for
    when they go on). Call with the guard."""
    live = []
    for path, info, state in tickets:
        if info.pid == os.getpid():    # not the caller's ticket, so left by a killed waiter whose PID it got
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


def enqueue(options, request, limits, number=None, quiet=False, follows=False):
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
        text = owner_text(options.label, os.getpid(), options.kind, request, (options.pid,) + limits, follows)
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


def requeue(ticket, place, options, request, limits, follows=False):
    """The caller's ticket: a new one at the end of the queue when its own was removed meanwhile (by hand, say), and
    for a waiter that could not queue a ticket, one at the place it took when it first looked, tried again each look."""
    if ticket is not None and os.path.exists(ticket):
        return ticket
    if ticket is not None:
        return enqueue(options, request, limits, follows=follows)
    return enqueue(options, request, limits, number=int(place.split("-")[0]), quiet=True, follows=follows)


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


def queued_refusal(kind, used, background, ahead, count, reserve, load, low=None, every=False, short=(), lane=0):
    """Like `refusal`, after the waiters `ahead` have taken what the rule lets them: ("queue", …) when they leave
    nothing for this caller although the slots alone would let it in. `used` holds the numbers of the slots in use (1
    for the first); `ahead`, oldest first, the class, number of slots, reservation and load limit of each waiter, which
    may differ from the caller's: a waiter whose own limits keep it out takes nothing. A caller or waiter with `every`
    (the limits of the config file) counts every slot in use, also those beyond its number; the others count only the
    slots up to their number. `short` holds the numbers of the slots of live short owners, counted the same way, and
    `lane` is the caller's short lane; a waiter's own follows its `every` in `ahead`, the caller's when it names none. Returns the reason (None: the caller may take a slot) and the slots in use once the waiters ahead took
    theirs."""
    def within(number, used, every):
        return len(used) if every else sum(1 for index in used if index <= number)
    used, short = set(used), set(short)
    alone = refusal(kind, within(count, used, every), background, count, reserve, within(count, short, every), lane)
    for other, its_count, its_reserve, its_limit, *rest in ahead:
        if load > its_limit:
            continue
        its = bool(rest and rest[0])
        its_lane = rest[1] if len(rest) > 1 else lane
        reason = refusal(other, within(its_count, used, its), background, its_count, its_reserve,
                         within(its_count, short, its), its_lane)
        if reason is None:
            taken = pick(used, its_count, its_count if low is None else low)
            used.add(taken)
            background += other == BACKGROUND
            if other == SHORT:
                short.add(taken)
    if alone:
        return alone, used
    return ("queue" if refusal(kind, within(count, used, every), background, count, reserve,
                               within(count, short, every), lane) else None), used


def position(ticket=None):
    """Where a caller stands in the queue: the name of its ticket, or for one without a ticket (--no-wait, or a queue
    that it cannot write) a number after every ticket in the queue now, in the same form, so that those go first."""
    if ticket:
        return os.path.basename(ticket)
    last = last_number()
    return f"{max(time.time_ns(), last + 1):020d}"


def try_take(count, reserve, options, request, ticket=None, place=None, limit=float("inf"), load=0.0, adaptive=False):
    """Takes a free slot (reclaiming stale ones) and returns (its path, None), or (None, the reason of the refusal).
    Waiters whose tickets sort before `place` (the caller's `position`) go first; `ticket` is the caller's own, removed
    when it takes a slot. `limit` is the caller's load limit, for tickets that do not name theirs, and `load` the load
    average now. `adaptive`: `count` and `limit` come from the config file, which waiters of this version follow too,
    and every slot in use counts."""
    slots = [slot_path(index) for index in range(1, count + 1)]
    place = place or position(ticket)
    # The calls of ps run before the guard, so that others are not kept waiting for them: owners and waiters change
    # slowly, and an owner that changed meanwhile is judged as it is now (taken)
    judged = {}
    for path in all_slots(count):
        info = owner(path)
        if info is not None:
            judged[path] = (info, stale(info))
    tickets = ahead_of(options.kind, place)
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
        def number(path):
            return int(re.fullmatch(re.escape(PREFIX) + r"(\d*)", path).group(1) or 1)
        used = {number(path) for path, info in owners.items() if info is not None}
        background = sum(1 for info in owners.values() if info is not None and info.kind == BACKGROUND)
        # Counted over the same slots as those in use (`queued_refusal`): every slot with the config file, else only
        # those up to the caller's number
        short = {number(path) for path, info in owners.items() if info is not None and info.kind == SHORT}
        def its_limits(info):
            """The number of slots, reservation, load limit and `every` of a waiter: the caller's own when both follow
            the config file (or the ticket names none), else those it was started with."""
            if adaptive and info.adaptive == CONF:
                return count, info.limits[1] if info.limits else reserve, limit, True
            return (info.limits or (count, reserve, limit)) + (adaptive and not info.limits,)
        live = waiting(tickets)
        # A short waiter that queued after the tickets were read goes first too: taken as waiting (whether it still
        # runs is judged at the next look), after the short waiters read before it
        seen = {os.path.basename(path) for path, *_ in tickets}
        late = [(os.path.join(QUEUE, name), parse(os.path.join(QUEUE, name))) for name in ticket_names()
                if options.kind != SHORT and name not in seen and name != place]
        late = [(path, info) for path, info in late if info.kind == SHORT]
        shorts = [entry for entry in live if entry[1].kind == SHORT]
        live = shorts + late + [entry for entry in live if entry[1].kind != SHORT]
        # Each waiter with the short lane it was started with (none in a ticket of an earlier version, which keeps none)
        ahead = [(info.kind or FOREGROUND,) + its_limits(info) + (info.lane or 0,) for path, info in live]
        tickets = (parse(os.path.join(QUEUE, name)) for name in ticket_names())
        low = min([count] + [its_limits(info)[0] for info in tickets if info.limits and info.limits[0] >= 1])
        reason, used = queued_refusal(options.kind, used, background, ahead, count, reserve, load, low, adaptive,
                                      short, short_lane())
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


def short_lane():
    """The slots kept for short owners (XCMUTATE_HEAVY_SHORT_LANE), read at each look."""
    return max(setting("XCMUTATE_HEAVY_SHORT_LANE", 0, int), 0)


def short_seconds():
    return setting("XCMUTATE_HEAVY_SHORT_MINUTES", 30.0, float) * 60


def overran(info, at=None):
    """Minutes that a short owner held its slot, when that is longer than a short rerun may take; else None."""
    if info is None or info.kind != SHORT or not info.since:
        return None
    held = (time.time() if at is None else at) - info.since
    return held / 60 if held > short_seconds() else None


def note_overrun(info):
    """Logs a short owner that held its slot too long, on its release (a reclaimed slot is not logged: its owner may
    have ended long before)."""
    minutes = overran(info)
    if minutes is not None:
        record("overrun", id=info.request, minutes=round(minutes, 1), **{"class": SHORT})
    return minutes


def explain(reason, count, reserve, load, limit, why=None):
    if reason == "slots":
        if why:    # the limits of the config file: slots beyond the limit may be in use
            return f"the limit is {count} slots now and as many are taken ({why})"
        return f"all {count} slots are taken"
    if reason == "lane":
        held = long_limit(count, short_lane(), reserve)
        rest = count - held
        return (f"checks that are not short reruns hold {held} of the {count} slots, as many as they may; the other "
                f"{rest} {'is' if rest == 1 else 'are'} kept for short reruns (--class short, XCMUTATE_HEAVY_SHORT_LANE)")
    if reason == "reserved":
        count = long_limit(count, short_lane(), reserve)
        held = background_limit(count, reserve)
        rest = count - held
        return (f"background checks hold {held} of the {count} slots, as many as they may; the other {rest} "
                f"{'is' if rest == 1 else 'are'} kept for other checks (XCMUTATE_HEAVY_RESERVE)")
    if reason == "queue":
        return ("checks that asked earlier, or short reruns, wait for the free slots (short reruns first, then the "
                "others in the order of arrival)")
    return f"the load average is {load:.0f}, above {limit:g}"


def acquire(options, count, limit, reserve):
    environment = (count, limit, reserve)
    count, limit, reserve, adaptive, why = current_limits(*environment)
    mine = held_by_caller(all_slots(count), options)
    if mine:
        print(f"heavy-slot: process {options.pid} already holds {mine[0]}; release it first", file=sys.stderr)
        return 1
    request = uuid.uuid4().hex[:12]
    holder_begun = None if options.no_wait else processes([options.pid]).get(options.pid, ("", None, None))[1]
    kind = {"class": options.kind}
    record("request", id=request, label=options.label, pid=options.pid, slots=count, reserve=reserve, **kind)
    said, said_at, waited, ticket = None, 0.0, [], None
    for number in (signal.SIGTERM, signal.SIGHUP):    # end through `finally`, which removes the ticket
        if signal.getsignal(number) == signal.SIG_DFL:    # not one that nohup or the caller ignores
            signal.signal(number, lambda received, _: sys.exit(128 + received))
    try:
        # The ticket names the limits of the environment: others judge it by them while there is no config file
        limits = (environment[0], environment[2], environment[1])
        if not options.no_wait:
            ticket = enqueue(options, request, limits, follows=adaptive)
        follows = adaptive    # what the ticket says
        place = position(ticket)    # without a ticket: kept from the first look
        while True:
            # An owner that ended (judged as `ticket_state` judges it) would get a slot only to have it reclaimed
            state, begun, _ = (("", None, None) if options.no_wait
                               else processes([options.pid]).get(options.pid, ("Z", None, None)))
            if state == "Z" or moved(begun, holder_begun):
                record("cancel", id=request, **kind)
                print(f"heavy-slot: the owner (pid {options.pid}) ended; no longer waiting", file=sys.stderr)
                return 1
            load, five = load_averages()
            count, limit, reserve, adaptive, why = current_limits(*environment, five=five)
            requeued = ticket if options.no_wait else requeue(ticket, place, options, request, limits, adaptive)
            if requeued != ticket:
                ticket, place, follows = requeued, position(requeued) if requeued else place, adaptive
            if ticket and follows != adaptive:
                mark(ticket, adaptive)
                follows = adaptive
            if load <= limit:
                path, reason = try_take(count, reserve, options, request, ticket, place, limit, load, adaptive)
                if path:
                    record("acquire", id=request, waited=waited, **kind)
                    print(path, flush=True)
                    return 0
            else:
                reason = "load"
            if reason not in waited:
                waited.append(reason)
            text = explain(reason, count, reserve, load, limit, why if adaptive else None)
            if options.no_wait:
                record("busy", id=request, reason=reason, **kind)
                print(f"heavy-slot: {text}", file=sys.stderr)
                return 1
            # A new reason, or new limits from the config file: these at most once a minute, as the 5-minute load
            # may go back and forth across `low`
            new_reason = reason != (said or (None,))[0]
            if new_reason or ((reason, count, limit) != said and time.monotonic() - said_at >= 60):
                if new_reason:
                    record("wait", id=request, reason=reason, **kind)
                print(f"{time.strftime('%H:%M')} heavy-slot: waiting: {text}", file=sys.stderr, flush=True)
                said, said_at = (reason, count, limit), time.monotonic()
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
            minutes = note_overrun(info)
            if minutes is not None:
                print(f"heavy-slot: a short rerun held {path} for {minutes:.0f} minutes, longer than the "
                      f"{short_seconds() / 60:g} of the short lane (XCMUTATE_HEAVY_SHORT_MINUTES); the next time, take "
                      "it as foreground", file=sys.stderr)
    if not mine:
        print(f"heavy-slot: process {options.pid} holds no slot", file=sys.stderr)
        return 0
    for path in mine:
        print(f"released {path}")
    return 0


def status(count, limit, reserve):
    load, five = load_averages()
    count, limit, reserve, adaptive, why = current_limits(count, limit, reserve, five)
    longs = long_limit(count, short_lane(), reserve)
    print(f"load {load:.1f} (limit {limit:g}), {count} slots, {count - longs} kept for short reruns, "
          f"at most {background_limit(longs, reserve)} for background checks")
    print(f"limit: {why}")
    for path in all_slots(count):
        info = owner(path)
        if info is None:
            state = "free"
        elif info.pid is None:
            state = f"taken: {info.label} (no PID: taken by hand, freed only by its owner)"
        else:
            held = f", {max(0, time.time() - info.since) / 60:.0f} min" if info.since else ""
            kind = info.kind or "no class: counts as foreground"
            if not stale(info) and overran(info) is not None:
                kind += f", over the {short_seconds() / 60:g} minutes of a short rerun"
            state = f"{'free (owner ended)' if stale(info) else 'taken'}: {info.label} (pid {info.pid}, {kind}{held})"
        print(f"{path}: {state}")
    tickets = queue()
    print(f"queue: {len(tickets)} waiting, short reruns first, then the others in the order of arrival" if tickets
          else "queue: none waiting")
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
            requests[request] = dict(kind=event.get("class") if event.get("class") in CLASSES else FOREGROUND,
                                     request=at, acquire=None, end=None, ended=None, refused=None, cancelled=False,
                                     waited=[], overrun=False)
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
        elif kind == "overrun":
            entry["overrun"] = True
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
            reasons={reason: reasons[reason] for reason in REASONS if reasons[reason]},
            overrun=sum(1 for entry in acquired if entry["overrun"]))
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
        if data["overrun"]:
            print(f"  {data['overrun']} held the slot longer than a short rerun may "
                  "(XCMUTATE_HEAVY_SHORT_MINUTES)")
    return 0


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    commands = parser.add_subparsers(dest="command", required=True)
    take = commands.add_parser("acquire", help="wait for a slot and take it")
    take.add_argument("label", help="who holds it and for what, e.g. 'PR 123 fixture'")
    take.add_argument("--class", dest="kind", choices=CLASSES, default=FOREGROUND,
                      help="background: a long job, which leaves the reserved slots to others; short: a rerun of minutes, "
                           "which may also take the short lane (default foreground)")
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
