#!/usr/bin/python3
"""Runs a self-mutation selection split into n parts (`--shard k/n`) on the background slots of scripts/heavy-slot.py:
workers take a slot, claim the next part that is not done, run it with scripts/self-mutation.sh in its own directory,
release the slot and take the next one, until every part is done. Then `merge` checks that every part is there once
and complete, merges their reports with `xcmutate merge` and judges the merged result as the check judges a run.

    scripts/self-mutation-queue.py run <dir> --parts 6 -- --since v0.21.0     # plan the split, start workers
    scripts/self-mutation-queue.py run <dir>                                   # continue the recorded split
    scripts/self-mutation-queue.py work <dir>                                  # one more worker (another shell)
    scripts/self-mutation-queue.py status <dir> [--json]                       # each part, and the times of the run
    scripts/self-mutation-queue.py merge <dir>                                 # <dir>/merged, judged

The arguments after `--` are those of scripts/self-mutation.sh (files, --since <tag>, options of `xcmutate run`).

- `run` writes <dir>/plan.json with the number of parts, the arguments, HEAD and the SHA-256 of the tool, which it
  builds once (`swift build`, copied to <dir>/xcmutate; XCMUTATE_BIN names another build). Every part runs that tool
  at that commit with those arguments; `run` and `work` refuse when HEAD, the tool or the arguments differ from the
  plan, and a plan's number of parts never changes: a split that is going is continued, not renumbered.
- Part k runs in <dir>/part-k (SELF_MUTATION_OUT): its own work directory, journal, reports and selection.json.
  A part that was cut short (a signal, a worker that ended) is continued there with `self-mutation.sh --resume`. A
  part whose run ended without a report (a failed build or baseline) is `failed` and is not taken again; with
  --retry-failed, `run` and `work` start it again from the beginning.
- A worker takes a slot with `heavy-slot.py acquire --class background` only while a part waits, claims a part under a
  lock of <dir> (so that two workers never claim the same part), and releases the slot after each part: it holds no
  slot while it has nothing to run, a pull request gets the reserved slot, and a part never interrupts anything. A
  claim belongs to the worker's process: when that ends, the part can be claimed again.
- `run` starts --workers workers (default: the slots that background checks may hold, XCMUTATE_HEAVY_SLOTS minus
  XCMUTATE_HEAVY_RESERVE) and waits for them; `work` adds one when more slots become free. A signal (Ctrl-C, SIGTERM)
  reaches the parts that run; they write their reports, and the workers take no further part.
- Each claim, start and end is appended to <dir>/queue.log (JSON lines). `status` reads it: the wall time from the
  first claim to the last end, the machine time of the parts, the time workers waited for a slot, how many times a part
  was started (each start builds and runs the baseline again) and the slot-minutes the workers sat without a part
  while the last parts ran.
- `merge` refuses (exit 2) unless every part 1 … n is done, at the plan's HEAD, with the plan's arguments and the
  same --since commit; `xcmutate merge` then refuses a shard that is missing, given twice or of another split. It
  writes <dir>/merged (report.json, report.md, gaps.json, selection.json) and prints the judgement of
  `scripts/run-checks.py --judge-self-mutation <dir>/merged`, with its exit status. selection.json there records the
  plan's arguments without --shard and `mergedParts`; scripts/release-readiness.py does not count a merged result yet.

Environment: XCMUTATE_HEAVY_* as scripts/heavy-slot.py reads them. For tests: SELF_MUTATION_QUEUE_COMMAND replaces
scripts/self-mutation.sh, SELF_MUTATION_QUEUE_INTERVAL the seconds between looks at the slots (default 60).
"""

import argparse
import datetime
import fcntl
import hashlib
import importlib.machinery
import importlib.util
import json
import os
import shutil
import signal
import subprocess
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(HERE)
SLOTS = os.path.join(HERE, "heavy-slot.py")
_spec = importlib.util.spec_from_file_location("heavy_slot", SLOTS,
                                               loader=importlib.machinery.SourceFileLoader("heavy_slot", SLOTS))
heavy = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(heavy)

PENDING, RUNNING, INTERRUPTED, FAILED, DONE = "pending", "running", "interrupted", "failed", "done"
# A part that ends cut short this many times while its worker was not asked to stop is failed, not taken again
CUT_LIMIT = 2
stopping = False


def fail(message, status=2):
    print(f"self-mutation-queue: {message}", file=sys.stderr)
    sys.exit(status)


def now():
    return time.time()


def stamp(seconds=None):
    moment = datetime.datetime.fromtimestamp(seconds if seconds is not None else now(), datetime.timezone.utc)
    return moment.strftime("%Y-%m-%dT%H:%M:%SZ")


def read_json(path):
    try:
        with open(path) as file:
            return json.load(file)
    except (OSError, ValueError):
        return None


def write_json(path, data):
    with open(path + ".tmp", "w") as file:
        json.dump(data, file, indent=2)
        file.write("\n")
    os.replace(path + ".tmp", path)


def git(*arguments):
    done = subprocess.run(["git", "-C", REPO, *arguments], capture_output=True, text=True)
    return done.stdout.strip() if done.returncode == 0 else None


def digest(path):
    hasher = hashlib.sha256()
    with open(path, "rb") as file:
        for block in iter(lambda: file.read(1 << 20), b""):
            hasher.update(block)
    return hasher.hexdigest()


def log(directory, event, **fields):
    with open(os.path.join(directory, "queue.log"), "a") as file:
        file.write(json.dumps(dict(time=round(now(), 3), event=event, **fields)) + "\n")


def read_log(directory):
    entries = []
    try:
        with open(os.path.join(directory, "queue.log")) as file:
            for line in file:
                try:
                    entries.append(json.loads(line))
                except ValueError:
                    pass
    except OSError:
        pass
    return entries


class Lock:
    """flock(2) on <dir>/.queue.lock: one worker at a time reads and changes the claims."""

    def __init__(self, directory):
        self.path = os.path.join(directory, ".queue.lock")

    def __enter__(self):
        self.file = open(self.path, "a")
        fcntl.flock(self.file, fcntl.LOCK_EX)
        return self

    def __exit__(self, *_):
        fcntl.flock(self.file, fcntl.LOCK_UN)
        self.file.close()


def part_directory(directory, index):
    return os.path.join(directory, f"part-{index}")


def shard_arguments(plan, index):
    return list(plan["arguments"]) + ["--shard", f"{index}/{plan['parts']}"]


def claim_of(path):
    """(pid, since) of a live claim of the part in `path`, or None when nobody runs it."""
    claim = read_json(os.path.join(path, "claim.json"))
    if not isinstance(claim, dict) or not isinstance(claim.get("pid"), int):
        return None
    info = (None, claim["pid"], claim.get("since"))
    return None if heavy.stale(info) else (claim["pid"], claim.get("since"))


def in_use(path):
    """Whether a self-mutation.sh holds the lock of the part's directory (its flock on .lock): a run that outlived the
    worker that claimed it."""
    try:
        descriptor = os.open(os.path.join(path, ".lock"), os.O_RDONLY)
    except OSError:
        return False
    try:
        fcntl.flock(descriptor, fcntl.LOCK_EX | fcntl.LOCK_NB)
        return False
    except OSError:
        return True
    finally:
        os.close(descriptor)


def part_state(plan, directory, index, cut=0):
    """(state, why) of part `index`: pending, running, interrupted (to continue with --resume), failed or done. `cut`
    is how many times a worker saw the part end cut short while nothing asked it to stop."""
    path = part_directory(directory, index)
    if claim_of(path):
        return RUNNING, "a worker runs it"
    if in_use(path):
        return RUNNING, "a self-mutation.sh without a worker runs it"
    record = read_json(os.path.join(path, "selection.json"))
    if record is None:
        return PENDING, "not started"
    if record.get("arguments") != shard_arguments(plan, index):
        return FAILED, "its selection.json records other arguments than the plan's"
    status = record.get("exitStatus")
    report = read_json(os.path.join(path, "report.json"))
    if report is None:
        if status is None:
            if cut >= CUT_LIMIT:
                return FAILED, (f"ended {cut} times without an exit status or a report (see part-{index}/"
                                "queue-part.log); --retry-failed starts it again")
            return INTERRUPTED, "ended before it recorded an exit status"
        return FAILED, f"ended with exit {status} without a report (see its log)"
    if status is None:
        return INTERRUPTED, "ended before it recorded an exit status"
    if report.get("interrupted") or report.get("pendingKeys") or report.get("timeLimitReached"):
        if cut >= CUT_LIMIT:
            return FAILED, (f"cut short {cut} times without a signal to its worker (see part-{index}/queue-part.log);"
                            " --retry-failed starts it again")
        return INTERRUPTED, f"cut short (exit {status}); continued with --resume"
    if record.get("head") != plan["head"] or (report.get("commit") or {}).get("sha") != plan["head"]:
        return FAILED, "made at another commit than the plan's"
    return DONE, f"exit {status}"


def states(plan, directory):
    cut = {}
    for entry in read_log(directory):
        if entry.get("event") == "start" and not entry.get("resume"):
            cut[entry.get("part")] = 0     # started from the beginning: earlier cuts do not count
        elif entry.get("event") == "end" and entry.get("state") == INTERRUPTED and not entry.get("stopped"):
            cut[entry.get("part")] = cut.get(entry.get("part"), 0) + 1
    return {index: part_state(plan, directory, index, cut.get(index, 0)) for index in range(1, plan["parts"] + 1)}


def claimable(index, state, retry):
    """Whether a worker may claim the part: pending, interrupted, or failed and in `retry` (the parts that had failed
    when the worker started with --retry-failed, so that a part that fails again is not started over and over)."""
    return state in (PENDING, INTERRUPTED) or (state == FAILED and index in retry)


def build_tool(directory):
    """The tool every part runs: XCMUTATE_BIN, or a build of this checkout copied into `directory`. Returns (path,
    the commit it was built from when the tree had no uncommitted change, else None)."""
    given = os.environ.get("XCMUTATE_BIN")
    if given:
        return os.path.abspath(given), None
    print("self-mutation-queue: building the tool", flush=True)
    if subprocess.run(["swift", "build", "--product", "xcmutate"], cwd=REPO, stdout=subprocess.DEVNULL).returncode:
        fail("swift build failed", 1)
    target = os.path.join(directory, "xcmutate")
    shutil.copy2(os.path.join(REPO, ".build", "debug", "xcmutate"), target + ".new")
    os.replace(target + ".new", target)
    clean = git("status", "--porcelain", "--untracked-files=normal") == ""
    return target, git("rev-parse", "HEAD") if clean else None


def plan_for(directory, parts, arguments):
    """The plan of `directory`: written when there is none (with `parts`), else checked against `parts` and
    `arguments` when they are given."""
    path = os.path.join(directory, "plan.json")
    plan = read_json(path)
    if plan is None:
        if parts is None:
            fail(f"no plan in {directory}: give --parts N and the arguments of self-mutation.sh after --")
        if parts < 1:
            fail("--parts must be at least 1")
        if any(word == "--shard" or word.startswith("--shard=") or word == "--resume" for word in arguments):
            fail("the arguments take no --shard or --resume: the queue gives them")
        os.makedirs(directory, exist_ok=True)
        tool, built_from = build_tool(directory)
        plan = dict(parts=parts, arguments=arguments, head=git("rev-parse", "HEAD"), tool=tool,
                    toolDigest=digest(tool), builtFrom=built_from, createdAt=stamp())
        write_json(path, plan)
        log(directory, "plan", parts=parts)
        return plan
    if parts is not None and parts != plan["parts"]:
        fail(f"{directory} holds a split into {plan['parts']} parts; it is continued as it is, never renumbered"
             " (use another directory for another split)")
    if arguments and arguments != plan["arguments"]:
        fail(f"{directory} holds a split of {' '.join(plan['arguments'])}; give no arguments to continue it")
    return plan


def check_plan(plan):
    head = git("rev-parse", "HEAD")
    if head != plan["head"]:
        fail(f"HEAD is {head}, but the split was planned at {plan['head']}: its parts must all run at one commit")
    if not os.path.exists(plan["tool"]) or digest(plan["tool"]) != plan["toolDigest"]:
        fail(f"{plan['tool']} is not the tool the split was planned with")


def slot(action, label=None):
    command = [sys.executable, SLOTS, action, "--pid", str(os.getpid())]
    if action == "acquire":
        command += ["--class", heavy.BACKGROUND, "--interval", os.environ.get("SELF_MUTATION_QUEUE_INTERVAL", "60"),
                    label]
    return subprocess.run(command, stdout=subprocess.DEVNULL).returncode


def claim(plan, directory, retry, worker):
    """Claims the first part that waits and returns (its index, its state), or None when no part waits."""
    with Lock(directory):
        for index, (state, _) in states(plan, directory).items():
            if claimable(index, state, retry):
                if state == FAILED:
                    retry.discard(index)
                path = part_directory(directory, index)
                os.makedirs(path, exist_ok=True)
                write_json(os.path.join(path, "claim.json"),
                           dict(pid=os.getpid(), since=now(), worker=worker))
                return index, state
    return None


def run_part(plan, directory, index, state):
    path = part_directory(directory, index)
    command = os.environ.get("SELF_MUTATION_QUEUE_COMMAND") or os.path.join(REPO, "scripts", "self-mutation.sh")
    arguments = ["--resume"] if state == INTERRUPTED else shard_arguments(plan, index)
    environment = dict(os.environ, SELF_MUTATION_OUT=path, XCMUTATE_BIN=plan["tool"])
    environment.pop("SELF_MUTATION_BUILT_FROM", None)
    if plan.get("builtFrom"):
        environment["SELF_MUTATION_BUILT_FROM"] = plan["builtFrom"]
    with open(os.path.join(path, "queue-part.log"), "a") as output:
        output.write(f"--- {stamp()} {command} {' '.join(arguments)}\n")
        output.flush()
        return subprocess.run([command, *arguments], cwd=REPO, env=environment, stdout=output,
                              stderr=subprocess.STDOUT).returncode


def work(directory, retry_failed, worker):
    """One worker: takes parts until none waits. Returns 0, or 1 when it stopped on a signal."""
    plan = plan_for(directory, None, [])
    label = f"self-mutation part of {os.path.basename(os.path.abspath(directory))}"
    with Lock(directory):
        retry = {index for index, (state, _) in states(plan, directory).items() if state == FAILED} if retry_failed \
            else set()
    while not stopping:
        check_plan(plan)
        with Lock(directory):
            waiting = any(claimable(index, state, retry) for index, (state, _) in states(plan, directory).items())
        if not waiting:
            break
        requested = now()
        if slot("acquire", label) != 0:
            if stopping:
                break
            fail("heavy-slot.py acquire failed", 1)
        acquired = now()
        try:
            taken = claim(plan, directory, retry, worker) if not stopping else None
            if taken is None:
                log(directory, "idle", worker=worker, waited=round(acquired - requested, 3))
                break
            index, state = taken
            log(directory, "start", worker=worker, part=index, resume=state == INTERRUPTED,
                waited=round(acquired - requested, 3))
            status = run_part(plan, directory, index, state)
            with Lock(directory):
                os.remove(os.path.join(part_directory(directory, index), "claim.json"))
                after, why = part_state(plan, directory, index)
                if after == RUNNING:
                    after, why = INTERRUPTED, "its self-mutation.sh still holds the lock of its directory"
            log(directory, "end", worker=worker, part=index, status=status, state=after, stopped=stopping)
            print(f"self-mutation-queue: part {index}/{plan['parts']}: {after} ({why})", flush=True)
        finally:
            slot("release")
    return 1 if stopping else 0


def on_signal(number, _):
    global stopping
    stopping = True


def command_run(options):
    plan = plan_for(options.directory, options.parts, options.arguments)
    check_plan(plan)
    count = options.workers or heavy.background_limit(heavy.setting("XCMUTATE_HEAVY_SLOTS", 4, int),
                                                      heavy.setting("XCMUTATE_HEAVY_RESERVE", 1, int))
    workers = []
    for number in range(1, count + 1):
        command = [sys.executable, os.path.abspath(__file__), "work", options.directory, "--worker", f"w{number}"]
        if options.retry_failed:
            command.append("--retry-failed")
        workers.append(subprocess.Popen(command))
    signal.signal(signal.SIGINT, on_signal)
    signal.signal(signal.SIGTERM, on_signal)
    statuses = [worker.wait() for worker in workers]
    print_status(plan, options.directory)
    left = [index for index, (state, _) in states(plan, options.directory).items() if state != DONE]
    if left:
        print(f"self-mutation-queue: parts not done: {', '.join(map(str, left))}", file=sys.stderr)
        return 1
    return 0 if not any(statuses) else 1


def command_work(options):
    signal.signal(signal.SIGINT, on_signal)
    signal.signal(signal.SIGTERM, on_signal)
    return work(options.directory, options.retry_failed, options.worker or f"pid{os.getpid()}")


def timings(plan, directory):
    """The times of the run from queue.log, in minutes."""
    entries = read_log(directory)
    starts = [entry for entry in entries if entry["event"] == "start"]
    ends = [entry for entry in entries if entry["event"] == "end"]
    if not starts:
        return None
    first, last = min(entry["time"] for entry in starts), max([entry["time"] for entry in ends] or [now()])
    open_starts = {}
    machine = 0.0
    for entry in sorted(starts + ends, key=lambda entry: entry["time"]):
        key = (entry["worker"], entry["part"])
        if entry["event"] == "start":
            open_starts[key] = entry["time"]
        elif key in open_starts:
            machine += entry["time"] - open_starts.pop(key)
    # Workers that had no part while others still ran: from their last end (or idle) to the last end of all
    last_of_worker = {}
    for entry in entries:
        if entry["event"] in ("end", "idle") and "worker" in entry:
            last_of_worker[entry["worker"]] = max(last_of_worker.get(entry["worker"], 0), entry["time"])
    idle = sum(max(0.0, last - moment) for moment in last_of_worker.values())
    return dict(wall=(last - first) / 60, machine=machine / 60,
                slot_wait=sum(entry.get("waited", 0) for entry in starts) / 60,
                starts=len(starts), resumes=sum(1 for entry in starts if entry.get("resume")),
                idle_at_end=idle / 60)


def print_status(plan, directory, as_json=False):
    parts = states(plan, directory)
    times = timings(plan, directory)
    if as_json:
        print(json.dumps(dict(parts=plan["parts"], arguments=plan["arguments"], head=plan["head"],
                              states={str(index): dict(state=state, why=why) for index, (state, why) in parts.items()},
                              times=times), indent=2, sort_keys=True))
        return
    print(f"split into {plan['parts']} parts of {' '.join(plan['arguments']) or '(the default files)'}"
          f" at {plan['head'][:12]}")
    for index, (state, why) in parts.items():
        print(f"  part {index}: {state} ({why})")
    if times:
        print(f"  wall {times['wall']:.1f} min, machine {times['machine']:.1f} min, waited for slots"
              f" {times['slot_wait']:.1f} min, {times['starts']} starts ({times['resumes']} resumed),"
              f" workers without a part at the end {times['idle_at_end']:.1f} slot-min")


def command_status(options):
    plan = read_json(os.path.join(options.directory, "plan.json"))
    if plan is None:
        fail(f"no plan in {options.directory}")
    print_status(plan, options.directory, options.json)
    return 0


def command_merge(options):
    directory = options.directory
    plan = read_json(os.path.join(directory, "plan.json"))
    if plan is None:
        fail(f"no plan in {directory}")
    parts = states(plan, directory)
    left = {index: f"{state} ({why})" for index, (state, why) in parts.items() if state != DONE}
    if left:
        fail("not every part is done: " + "; ".join(f"part {index} {what}" for index, what in left.items()))
    records = [read_json(os.path.join(part_directory(directory, index), "selection.json"))
               for index in range(1, plan["parts"] + 1)]
    since = {(record.get("since"), record.get("sinceCommit")) for record in records}
    if len(since) != 1:
        fail("the parts compared with different commits (--since)")
    if not os.path.exists(plan["tool"]) or digest(plan["tool"]) != plan["toolDigest"]:
        fail(f"{plan['tool']} is not the tool the split was planned with")
    merged = os.path.join(directory, "merged")
    shutil.rmtree(merged, ignore_errors=True)
    os.makedirs(merged)
    reports = [os.path.join(part_directory(directory, index), "report.json") for index in range(1, plan["parts"] + 1)]
    done = subprocess.run([plan["tool"], "merge", *reports, "--root", REPO,
                           "--report", "json:" + os.path.join(merged, "report.json"),
                           "--report", "markdown:" + os.path.join(merged, "report.md"),
                           "--report", "agent:" + os.path.join(merged, "gaps.json")], cwd=REPO)
    if done.returncode != 0 or not os.path.exists(os.path.join(merged, "report.json")):
        fail(f"xcmutate merge refused the parts (exit {done.returncode})")
    statuses = [record.get("exitStatus") for record in records]
    (ref, commit), = since
    write_json(os.path.join(merged, "selection.json"), dict(
        arguments=plan["arguments"], head=plan["head"], since=ref, sinceCommit=commit, note=None, checkBase=None,
        builtFromHead=all(record.get("builtFromHead") is True for record in records),
        startedAt=min(record.get("startedAt") or "" for record in records),
        resumedAt=[], finishedAt=max(record.get("finishedAt") or "" for record in records),
        exitStatus=next((status for status in statuses if status != 0), 0), mergedParts=plan["parts"]))
    judged = subprocess.run([sys.executable, os.path.join(HERE, "run-checks.py"), "--judge-self-mutation", merged],
                            cwd=REPO)
    return judged.returncode


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    commands = parser.add_subparsers(dest="command", required=True)
    run = commands.add_parser("run", help="plan or continue a split and run it with workers")
    run.add_argument("directory")
    run.add_argument("--parts", type=int, help="the number of parts (only when planning)")
    run.add_argument("--workers", type=int, help="workers to start (default: the background slots)")
    run.add_argument("--retry-failed", action="store_true", help="start failed parts again")
    one = commands.add_parser("work", help="one worker for a planned split")
    one.add_argument("directory")
    one.add_argument("--retry-failed", action="store_true", help="start failed parts again")
    one.add_argument("--worker", help=argparse.SUPPRESS)
    status = commands.add_parser("status", help="the parts and the times of the run")
    status.add_argument("directory")
    status.add_argument("--json", action="store_true")
    merge = commands.add_parser("merge", help="merge the parts and judge the result")
    merge.add_argument("directory")
    words = sys.argv[1:]
    # The arguments of self-mutation.sh follow `--` and are not parsed here
    split = words.index("--") if "--" in words else len(words)
    options = parser.parse_args(words[:split])
    options.arguments = words[split + 1:]
    if options.arguments and options.command != "run":
        parser.error("only run takes the arguments of self-mutation.sh")
    options.directory = os.path.abspath(options.directory)
    if options.command == "run":
        if options.workers is not None and options.workers < 1:
            parser.error("--workers must be at least 1")
        return command_run(options)
    return dict(work=command_work, status=command_status, merge=command_merge)[options.command](options)


if __name__ == "__main__":
    try:
        sys.exit(main())
    except KeyboardInterrupt:
        sys.exit(130)
