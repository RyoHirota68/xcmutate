#!/usr/bin/python3
"""A pool of booted temporary iOS simulators that local checks borrow and give back, so that checks running at the
same time on one Mac do not each create and boot a simulator (boots that overlap load the Mac heavily).
scripts/temp-simulator.sh runs this script for its commands lend, return, drain, pool, get and put:

    scripts/temp-simulator.sh pool start             # turns the pool on (no simulator yet: they are made on demand)
    scripts/temp-simulator.sh pool                   # every simulator of the pool, its state and holder
    udid="$(scripts/temp-simulator.sh lend --pid $$)"
    scripts/temp-simulator.sh return "$udid"
    scripts/temp-simulator.sh drain                  # shuts down and deletes the simulators no one holds; the pool
                                                     # is off once it is empty

- `lend` prints the UDID of a booted simulator of the pool that no one holds and marks it held by the caller. When
  none is free it creates one with `temp-simulator.sh create` (named xcmutate-tmp-pool-<random>, booted, privacy
  granted), up to XCMUTATE_SIM_POOL_SIZE simulators; when the pool is full it waits (`--no-wait`: exits 1 instead).
- The holder is a process: the caller (its parent; `--pid` names another, such as `$$` of a shell script, whose
  command substitutions run in subshells). As with scripts/heavy-slot.py, a simulator whose holder no longer runs, or
  whose PID now belongs to a process that started later, is free again, unless a process still has its UDID in
  its command line (a check or test run that outlived its shell); since its state is unknown, the
  next `lend` resets it before lending it. So borrow, check and give back in one shell: an agent whose tool runs each
  command in a new shell runs `get`, the check and `put` in one command.
- `return <UDID>` resets the simulator and marks it free. Only its holder returns it (the caller, or `--pid`); a
  simulator that another running process holds is refused. The reset keeps it booted: it uninstalls every app that was
  not on it when the pool created it (with its data and App Group containers), resets the privacy settings and grants
  again what `lend` granted, resets the keychain, clears the pasteboard and the status bar overrides. `--erase`
  instead shuts it down, erases it and boots it again (a new device; this is a boot, which the light reset avoids).
  A reset that fails deletes the simulator, and the pool creates another when one is needed. While a process still
  has the UDID in its command line (a run that outlived a check that was killed), it is not reset nor lent: it stays
  held until that process ends.
- `get` and `put` are for checks that run with or without a pool: `get` lends when the pool is on and otherwise
  creates a simulator of its own (`temp-simulator.sh create`); `put <UDID>` returns a simulator of the pool and
  deletes any other (which must be named xcmutate-tmp-*).
- `drain` turns the pool off first (`get` then creates its own simulators, and `lend` refuses), and never touches a
  simulator that a running holder has; it says which ones it left, which are returned as usual and deleted by the next
  `drain`. `--wait` waits for them. `pool start` turns the pool on again.
- Each simulator of the pool has the device type and runtime that `temp-simulator.sh create` chooses with the Xcode
  that made it; `lend` takes only one that matches the choice of the Xcode in use (DEVELOPER_DIR), and deletes a free
  one that does not when the pool is full.

The pool is on after `pool start` and until `drain` (its directory is XCMUTATE_SIM_POOL_DIR, default
~/Library/Caches/xcmutate/sim-pool: one per user, and outside /tmp, which macOS cleans), unless XCMUTATE_SIM_POOL=off.
Only `pool start` turns it on (it writes the file `on` there); no other command does. Only simulators this pool
created are in it; nothing else is booted, shut down or deleted. Environment: XCMUTATE_SIM_POOL_SIZE (default 4, the
number of slots of scripts/heavy-slot.py).
"""

import argparse
import fcntl
import glob
import importlib.machinery
import json
import os
import re
import shutil
import signal
import subprocess
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))
TEMP_SIMULATOR = os.path.join(HERE, "temp-simulator.sh")
# Simulators belong to a user, so the pool does too. Not in /tmp, which macOS empties of files not read for days: a
# pool that lost its files would leave its simulators booted with nothing that knows them.
POOL = os.environ.get("XCMUTATE_SIM_POOL_DIR") or os.path.expanduser("~/Library/Caches/xcmutate/sim-pool")
RECORD = os.path.join(POOL, "record")          # TEMP_SIMULATOR_RECORD of the simulators the pool creates
ON = os.path.join(POOL, "on")                  # written by `pool start` only, removed by drain
PREFIX = "xcmutate-tmp-"
DEFAULT_GRANT = "dev.xcmutate.SampleApp"       # what temp-simulator.sh create grants by default
heavy = importlib.machinery.SourceFileLoader("heavy_slot", os.path.join(HERE, "heavy-slot.py")).load_module()


def say(text):
    print(f"simulator-pool: {text}", file=sys.stderr, flush=True)


def started():
    return os.path.isfile(ON)


def pool_on():
    switch = os.environ.get("XCMUTATE_SIM_POOL", "")
    return switch != "off" and started()


def simctl(*arguments, check=True, input=None):
    result = subprocess.run(["xcrun", "simctl", *arguments], input=input, capture_output=True, text=True)
    if check and result.returncode != 0:
        raise RuntimeError(f"simctl {' '.join(arguments)}: {(result.stderr or result.stdout).strip()}")
    return result


def device(udid):
    """The simulator's entry of `simctl list devices -j`, None when there is none with this UDID."""
    for devices in json.loads(simctl("list", "devices", "-j").stdout)["devices"].values():
        for entry in devices:
            if entry["udid"].upper() == udid.upper():
                return entry
    return None


def wanted():
    """(device type, runtime) that `temp-simulator.sh create` chooses with the Xcode in use: the newest iOS runtime that
    is not one for a single device model, and its first iPhone. Another Xcode (DEVELOPER_DIR) may choose another."""
    runtimes = [r for r in json.loads(simctl("list", "runtimes", "available", "-j").stdout)["runtimes"]
                if r.get("platform") == "iOS" and re.fullmatch(r".*\.iOS-[0-9]+(-[0-9]+)*", r["identifier"])]
    for runtime in sorted(runtimes, key=lambda r: tuple(map(int, r["version"].split("."))), reverse=True):
        for kind in runtime.get("supportedDeviceTypes", []):
            if kind.get("productFamily") == "iPhone":
                return kind["identifier"], runtime["identifier"]
    raise RuntimeError("no available iOS runtime with an iPhone")


def installed_apps(udid):
    """Bundle identifiers of the apps on a booted simulator."""
    listed = simctl("listapps", udid).stdout
    converted = subprocess.run(["plutil", "-convert", "json", "-o", "-", "-"], input=listed, capture_output=True,
                               text=True)
    if converted.returncode != 0:
        raise RuntimeError(f"could not read the apps of {udid}: {converted.stderr.strip()}")
    return sorted(json.loads(converted.stdout))


# MARK: The pool's files: one JSON file per simulator (<UDID>.json), and one per simulator being created


class Guard:
    """Serializes every change to the pool's files."""

    def __enter__(self):
        os.makedirs(POOL, exist_ok=True)
        descriptor = os.open(os.path.join(POOL, ".guard"), os.O_RDONLY | os.O_CREAT, 0o666)
        self.file = os.fdopen(descriptor)
        fcntl.flock(self.file, fcntl.LOCK_EX)
        return self

    def __exit__(self, *_):
        fcntl.flock(self.file, fcntl.LOCK_UN)
        self.file.close()


def entries():
    found = []
    for path in sorted(glob.glob(os.path.join(POOL, "*.json"))):
        try:
            with open(path) as file:
                found.append({**json.load(file), "path": path})
        except (OSError, ValueError):
            continue
    return found


def entry_files():
    """UDIDs that have an entry file, also one that cannot be read: such a simulator is not an orphan."""
    return {os.path.basename(path)[:-len(".json")] for path in glob.glob(os.path.join(POOL, "*.json"))}


def write(entry):
    data = {key: value for key, value in entry.items() if key != "path"}
    temporary = entry["path"] + ".new"
    with open(temporary, "w") as file:
        json.dump(data, file)
    os.replace(temporary, entry["path"])


def remove(entry):
    try:
        os.remove(entry["path"])
    except FileNotFoundError:
        pass


def in_use(udid):
    """Whether a process names the simulator in its command line (`id=<UDID>` of xcodebuild and xcmutate, the UDID
    argument of the fixture scripts: a whole argument), such as a check that outlived the shell that borrowed the
    simulator. A path that holds the UDID (the simulator's own processes, its logs) does not count, nor do this script
    and Simulator.app."""
    udid = udid.upper()
    rows = {}
    for row in subprocess.run(["ps", "-axww", "-o", "pid=,ppid=,command="], capture_output=True, text=True).stdout.splitlines():
        fields = row.split(None, 2)
        if len(fields) == 3 and fields[0].isdigit() and fields[1].isdigit():
            rows[int(fields[0])] = (int(fields[1]), fields[2])
    # This process and the shells that started it (such as `zsh -c "... put <UDID>"`) are not users
    mine, pid = set(), os.getpid()
    while pid in rows and pid not in mine and pid > 1:
        mine.add(pid)
        pid = rows[pid][0]
    for pid, (_, line) in rows.items():
        line = line.upper()
        if pid in mine or "SIMULATOR-POOL.PY" in line or "SIMULATOR.APP" in line:
            continue
        if any(token == udid or token.endswith(f"ID={udid}") for token in line.split()):
            return True
    return False


def holder_running(entry):
    """Whether the process that holds the simulator (or creates or returns it) still runs, or a run still uses it."""
    if entry.get("pid") is not None and not heavy.stale(("", entry["pid"], entry.get("since"))):
        return True
    return entry.get("state") == "held" and bool(entry.get("udid")) and in_use(entry["udid"])


def hold(entry, pid, label):
    entry.update(pid=pid, since=time.time(), label=label, at=time.strftime("%Y-%m-%d %H:%M:%S %Z"))


def tidy(found):
    """Under the guard: forgets simulators being created by a process that ended, and marks those held by a process
    that ended as needing a reset. Returns the entries that remain."""
    remaining = []
    for entry in found:
        if entry["state"] == "creating" and not holder_running(entry):
            remove(entry)   # what it may have created is in the record, for drain
            continue
        if entry["state"] in ("held", "returning") and not holder_running(entry):
            entry.update(state="dirty", pid=None)
            write(entry)
        remaining.append(entry)
    # Simulators the pool created but never entered (a lend that was killed between create and its entry): with no
    # lend creating one now, those of the record that no entry knows are deleted
    if not any(e["state"] == "creating" for e in remaining) and os.path.exists(RECORD):
        known = entry_files()
        for line in open(RECORD).read().splitlines():
            udid = line.split(" ", 1)[0]
            if udid and udid not in known and device(udid):
                say(f"deleting {udid}, which the pool created but never entered")
                delete(udid)
    return remaining


# MARK: Commands


def create(label, grants, kind):
    command = [TEMP_SIMULATOR, "create", "--label", label, "--device-type", kind[0], "--runtime", kind[1]]
    for bundle in grants:
        command += ["--grant", bundle]
    return subprocess.run(command, check=True, stdout=subprocess.PIPE, text=True,
                          env={**os.environ, "TEMP_SIMULATOR_RECORD": RECORD}).stdout.strip()


def boot(udid):
    state = (device(udid) or {}).get("state")
    if state != "Booted":
        simctl("boot", udid, check=False)   # fails when it is already booting; bootstatus waits for either
    simctl("bootstatus", udid, "-b")


def reset(entry, erase):
    udid = entry["udid"]
    if erase:
        simctl("shutdown", udid, check=False)
        simctl("erase", udid)
        boot(udid)
        entry["apps"] = installed_apps(udid)
    else:
        boot(udid)
        for bundle in sorted(set(installed_apps(udid)) - set(entry["apps"])):
            simctl("terminate", udid, bundle, check=False)
            simctl("uninstall", udid, bundle)
        simctl("privacy", udid, "reset", "all")
        simctl("keychain", udid, "reset")
        simctl("pbcopy", udid, input="")
        simctl("status_bar", udid, "clear", check=False)   # fails when there is nothing to clear on some versions
    for bundle in entry["grants"]:
        simctl("privacy", udid, "grant", "all", bundle)


OFF_STATUS = 3   # lend: the pool was turned off (by drain) meanwhile


def lend(options):
    """Prints the UDID of a booted, reset simulator of the pool, now held by options.pid."""
    said = False
    grants = options.grant or [DEFAULT_GRANT]
    if not pool_on():
        return OFF_STATUS
    kind = list(wanted())
    failed = set()   # simulators that could not be prepared nor deleted in this call: tried again after a wait
    while True:
        chosen = creating = spare = None
        with Guard():
            if not started():
                return OFF_STATUS
            found = tidy(entries())
            # Only one of the device type and runtime that create would choose now; a free one first, and one whose
            # holder ended needs a reset
            fitting = [e for e in found if e.get("kind") == kind and e.get("udid") not in failed]
            # Never one that a process still names (a run left over from a check that was killed)
            chosen = next((e for e in fitting if e["state"] == "free" and not in_use(e["udid"])), None) or \
                next((e for e in fitting if e["state"] == "dirty" and not in_use(e["udid"])), None)
            if not chosen and len(found) >= options.size:
                # Full, but one that does not fit (made with another Xcode) is free: it makes room
                spare = next((e for e in found if e["state"] in ("free", "dirty") and e.get("kind") != kind
                              and e.get("udid") not in failed and not in_use(e["udid"])), None)
                if spare:
                    spare["state"] = "returning"
                    hold(spare, os.getpid(), "replaced")
                    write(spare)
            if chosen:
                dirty = chosen["state"] == "dirty"
                chosen["state"] = "held"
                hold(chosen, options.pid, options.label)
                write(chosen)
            elif len(found) < options.size:
                creating = {"state": "creating", "path": os.path.join(POOL, f"creating-{os.getpid()}.json")}
                hold(creating, os.getpid(), options.label)
                write(creating)
        if spare:
            say(f"deleting {spare['name']} ({' '.join(spare.get('kind') or ['?'])}) to make room for {' '.join(kind)}")
            if not discard(spare):
                failed.add(spare["udid"])
            continue   # created on the next pass, in the room it made
        if chosen:
            try:
                if not device(chosen["udid"]):
                    say(f"{chosen['udid']} no longer exists: forgotten")
                    with Guard():
                        remove(chosen)
                    continue
                if dirty:
                    say(f"resetting {chosen['name']}: its last holder ended without returning it")
                    reset(chosen, erase=False)
                else:
                    boot(chosen["udid"])
                if chosen["grants"] != grants:
                    simctl("privacy", chosen["udid"], "reset", "all")
                    for bundle in grants:
                        simctl("privacy", chosen["udid"], "grant", "all", bundle)
                    chosen["grants"] = grants
                    with Guard():
                        write(chosen)
            except BaseException as error:
                if not isinstance(error, Exception):
                    # Interrupted (Ctrl-C, a kill): no UDID was printed, so it must not stay held by the caller
                    with Guard():
                        chosen.update(state="dirty", pid=None)
                        write(chosen)
                    raise
                say(f"{chosen['name']} could not be prepared ({error}): deleting it")
                if not discard(chosen):
                    failed.add(chosen["udid"])
                continue
            say(f"lent {chosen['name']} ({chosen['udid']}) to process {options.pid}")
            print(chosen["udid"], flush=True)
            return 0
        if creating:
            udid = None
            try:
                udid = create("pool", grants, kind)
                entry = {"udid": udid, "name": device(udid)["name"], "state": "held", "grants": grants, "kind": kind,
                         "apps": installed_apps(udid), "path": os.path.join(POOL, f"{udid}.json")}
                hold(entry, options.pid, options.label)
                with Guard():
                    write(entry)
                    remove(creating)
            except BaseException:
                if udid:   # created but not entered: no pool would know it
                    delete(udid)
                with Guard():
                    remove(creating)
                raise
            say(f"lent {entry['name']} ({udid}), new, to process {options.pid}")
            print(udid, flush=True)
            return 0
        reason = (f"all {options.size} simulators of the pool are held"
                  + (f" or could not be prepared ({', '.join(sorted(failed))})" if failed else ""))
        if options.no_wait:
            say(reason)
            return 1
        if not said:
            say(f"{time.strftime('%H:%M')} waiting: {reason}")
            said = True
        time.sleep(options.interval)
        failed.clear()


def delete(udid):
    """Deletes a simulator that the pool created; whether it is gone."""
    subprocess.run([TEMP_SIMULATOR, "delete", udid], env={**os.environ, "TEMP_SIMULATOR_RECORD": RECORD})
    return device(udid) is None


def discard(entry):
    """Deletes a simulator of the pool and forgets it. One that could not be deleted stays in the pool, to be reset
    before it is lent again, so that it still counts and drain still finds it."""
    gone = delete(entry["udid"])
    with Guard():
        if gone:
            remove(entry)
        else:
            say(f"{entry['name']} could not be deleted: kept, to be reset before it is lent")
            entry.update(state="dirty", pid=None)
            write(entry)
    return gone


def find(udid):
    return next((e for e in entries() if e.get("udid", "").upper() == udid.upper()), None)


def give_back(udid, erase, caller):
    with Guard():
        entry = find(udid)
        if entry is None:
            say(f"{udid} is not a simulator of the pool {POOL}")
            return 1
        if entry["state"] != "held":
            say(f"{entry['name']} is not lent ({entry['state']}): nothing to return")
            return 0
        # Only its holder returns it: after the holder ended, the pool may have lent it to another check
        # (zsh replaces itself with the last command of -c, and temp-simulator.sh with this script: then the holder,
        # $$ of that shell, is this process)
        if entry.get("pid") not in (caller, os.getpid()) and holder_running(entry):
            say(f"{entry['name']} is held by process {entry['pid']} ({entry.get('label')}), not by {caller}: "
                "not returned (pass --pid with the PID that get or lend was given)")
            return 1
        # A run that outlived its check (a kill that reached only the check's shell) still uses it: not reset now.
        # Held by no process, it stays held while that run names it, and is reset by the lend after it ends.
        if in_use(udid):
            say(f"{entry['name']} is still used by a process that names it: left held, to be reset when that ends")
            entry.update(pid=None, label="in use after its holder")
            write(entry)
            return 0
        # Returning, held by this process: lend and tidy leave it alone until it is free (or this process ends)
        entry["state"] = "returning"
        hold(entry, os.getpid(), "returning")
        write(entry)
    try:
        reset(entry, erase)
    except Exception as error:
        say(f"{entry['name']} could not be reset ({error}): deleting it")
        discard(entry)
        return 0
    with Guard():
        current = find(udid)
        if current is None or current["state"] != "returning" or current.get("pid") != os.getpid():
            say(f"{entry['name']} changed while it was reset: left as it is")
            return 1
        entry.update(state="free", pid=None, label=None, path=current["path"])
        write(entry)
    say(f"returned {entry['name']} ({entry['udid']})" + (", erased" if erase else ""))
    return 0


def drain(options):
    # Off first, so that no check borrows or creates while drain waits for the holders: get creates its own instead
    with Guard():
        if os.path.exists(ON):
            os.remove(ON)
    while True:
        left = []
        with Guard():
            found = tidy(entries())
            for entry in found:
                if entry["state"] in ("held", "creating", "returning") and holder_running(entry):
                    left.append(entry)
                    continue
                if delete(entry["udid"]):
                    remove(entry)
                else:
                    left.append(entry)
            if not left and os.path.exists(RECORD):
                # Simulators that a creator recorded but never entered (it was killed): delete those that remain
                known = entry_files()
                for line in open(RECORD).read().splitlines():
                    udid = line.split(" ", 1)[0]
                    if udid and udid not in known and device(udid) and not delete(udid):
                        left.append({"name": udid, "udid": udid, "state": "dirty", "pid": None})
            if not left:
                # The directory and its lock stay: a process waiting for the lock must find the pool off, not gone
                for name in os.listdir(POOL):
                    if name != ".guard":
                        shutil.rmtree(os.path.join(POOL, name), ignore_errors=True)
                say("drained: the pool is off")
                return 0
        holders = ", ".join(f"{e.get('name', 'a new simulator')} "
                            + (f"(process {e['pid']}, {e.get('label')})" if holder_running(e) else "(could not be deleted)")
                            for e in left)
        if not options.wait:
            say(f"left: {holders}; run drain again later (or drain --wait)")
            return 1
        say(f"{time.strftime('%H:%M')} waiting for: {holders}")
        time.sleep(options.interval)


def status():
    found = []
    if os.path.isdir(POOL):
        with Guard():
            found = entries()
    if not started():
        print(f"the pool is off ({POOL}: `scripts/temp-simulator.sh pool start` turns it on)")
        if not found:
            return 0
    print(f"pool {POOL}: {len(found)} of up to {setting_size()} simulators"
          + ("" if pool_on() else " (XCMUTATE_SIM_POOL=off: checks do not use it)"))
    for entry in found:
        state = entry["state"]
        if state in ("held", "creating", "returning"):
            running = holder_running(entry)
            state = (f"{state} by process {entry['pid']} ({entry.get('label')}, since {entry.get('at')})"
                     + ("" if running else ", which ended: reset at the next lend"))
        print(f"{entry.get('udid', '(being created)')} {entry.get('name', '')} {state}")
    return 0


def get(options):
    if pool_on():
        result = lend(options)
        if result != OFF_STATUS:
            return result
        say("the pool was turned off: creating a simulator instead")
    command = [TEMP_SIMULATOR, "create", "--label", options.label]
    for bundle in options.grant:
        command += ["--grant", bundle]
    return subprocess.run(command).returncode


def put(options):
    if os.path.isdir(os.path.join(POOL)) and glob.glob(os.path.join(POOL, "*.json")):
        with Guard():
            entry = find(options.udid)
        if entry is not None:
            return give_back(options.udid, options.erase, options.pid)
    return subprocess.run([TEMP_SIMULATOR, "delete", options.udid]).returncode


def setting_size():
    value = os.environ.get("XCMUTATE_SIM_POOL_SIZE", "4")
    if not value.isdigit() or int(value) < 1:
        sys.exit(f"simulator-pool: XCMUTATE_SIM_POOL_SIZE={value} is not a number of at least 1")
    return int(value)


def main():
    parser = argparse.ArgumentParser(prog="temp-simulator.sh", description=__doc__,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    commands = parser.add_subparsers(dest="command", required=True)
    borrowing = []
    for name, text in (("lend", "lend a booted simulator of the pool"),
                       ("get", "lend one when the pool is on, else create one")):
        command = commands.add_parser(name, help=text)
        command.add_argument("--pid", type=int, help="the holder's PID (default: the caller)")
        command.add_argument("--label", default=os.path.basename(os.path.dirname(HERE)),
                             help="who holds it, for `pool` (default: the checkout's directory)")
        command.add_argument("--grant", action="append", default=[], metavar="BUNDLE",
                             help=f"grant every privacy service to this app (default: {DEFAULT_GRANT})")
        command.add_argument("--no-wait", action="store_true", help="exit 1 instead of waiting for a simulator")
        command.add_argument("--interval", type=float, default=10, help=argparse.SUPPRESS)
        borrowing.append(command)
    for name, text in (("return", "reset a lent simulator and give it back"),
                       ("put", "return a simulator of the pool, delete any other")):
        command = commands.add_parser(name, help=text)
        command.add_argument("udid")
        command.add_argument("--erase", action="store_true", help="erase it instead of the light reset")
        command.add_argument("--pid", type=int, help="the holder's PID, as given to lend or get (default: the caller)")
    drained = commands.add_parser("drain", help="shut down and delete the simulators that no one holds")
    drained.add_argument("--wait", action="store_true", help="wait for the holders to return theirs")
    drained.add_argument("--interval", type=float, default=30, help=argparse.SUPPRESS)
    pool = commands.add_parser("pool", help="list the pool, or turn it on with `pool start`")
    pool.add_argument("action", nargs="?", choices=["start"])
    options = parser.parse_args()
    if options.command in ("lend", "get", "return", "put"):
        options.pid = options.pid or os.getppid()
    if options.command in ("lend", "get"):
        options.size = setting_size()
        options.label = re.sub(r"[^A-Za-z0-9.-]", "-", options.label)[:40]
    if options.command == "lend":
        result = lend(options)
        if result == OFF_STATUS:
            say("the pool is off: run `scripts/temp-simulator.sh pool start` first")
            return 1
        return result
    if options.command == "get":
        return get(options)
    if options.command == "return":
        return give_back(options.udid, options.erase, options.pid)
    if options.command == "put":
        return put(options)
    if options.command == "drain":
        if not os.path.isdir(POOL) or (not started() and not glob.glob(os.path.join(POOL, "*.json"))
                                       and not os.path.exists(RECORD)):
            say("the pool is off: nothing to drain")
            return 0
        return drain(options)
    if options.action == "start":
        with Guard():
            open(ON, "w").close()
        say(f"the pool is on ({POOL}, up to {setting_size()} simulators); checks borrow from it")
        return 0
    return status()


if __name__ == "__main__":
    # A kill by a time limit or a cancelled job runs the clean-ups of `finally` and `except BaseException` too
    for number in (signal.SIGTERM, signal.SIGHUP):
        signal.signal(number, lambda received, _: sys.exit(128 + received))
    try:
        sys.exit(main())
    except KeyboardInterrupt:
        sys.exit(130)
    except (RuntimeError, subprocess.CalledProcessError) as error:
        sys.exit(f"simulator-pool: {error}")
