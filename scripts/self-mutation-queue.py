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
    scripts/self-mutation-queue.py plan <dir> --parts 16 -- --runner swiftpm --since <sha>   # plan only (CI)
    scripts/self-mutation-queue.py part <dir> 3                                # run part 3 here, without a slot (CI)

The arguments after `--` are those of scripts/self-mutation.sh (files, --since <tag>, options of `xcmutate run`).

- `<dir>` is outside the checkout or in a part of it that git ignores (such as .build/): each part copies the files
  of the checkout that git does not ignore, and would copy the other parts' files.
- `run` writes <dir>/plan.json with the number of parts, the arguments (files or --since: self-mutation.sh's default
  files are not taken with --shard; no --time-limit, --stop-when-gate-decided or --max-mutants, which leave a part
  incomplete, and no gate, since `merge` judges the result), HEAD, a digest of the uncommitted changes and the SHA-256 of the tool, which it
  builds once (`swift build`, copied to <dir>/xcmutate; XCMUTATE_BIN names another build). Every part runs that tool
  on those sources with those arguments: a worker refuses to start a part when HEAD, the uncommitted changes (the
  diff against HEAD and the untracked files that git does not ignore) or the tool differ from the plan, and a plan's
  number of parts never changes: a split that is going is continued, not renumbered.
- Part k runs in <dir>/part-k (SELF_MUTATION_OUT): its own work directory, journal, reports and selection.json.
  A part that was cut short (a signal, a worker that ended) is continued there with `self-mutation.sh --resume`;
  one that stopped before its report is continued from its journal when that records a mutant, and is otherwise
  started again from the beginning (it stopped in its build or baseline). A part is `failed`, and not taken again,
  when its run ended without a report and not on a signal (a failed build or baseline), ended with an exit status
  other than 0, or ended twice cut short or without starting while nothing stopped its worker; --retry-failed gives
  each failed part one more start from the beginning.
- A worker claims the next part that waits under a lock of <dir> (so that two workers never claim the same part) and
  starts a shell for it that takes a slot with `heavy-slot.py acquire --class background`, runs the part and
  releases the slot: nothing holds a slot without a part to run, a pull request gets the reserved slot, and a part
  never interrupts anything. The slot and the claim belong to that shell, so that they stay taken while the part runs
  also when its worker ended; when the shell ends, the part can be claimed again.
- `run` starts --workers workers (default: the slots that background checks may hold, XCMUTATE_HEAVY_SLOTS, or
  the `max` of heavy-slot.py's config file while there is one, minus XCMUTATE_HEAVY_RESERVE) and waits for them and for the parts that other workers run; `work` adds one when more
  slots become free. Workers and parts run in
  sessions of their own: the first signal to `run` or to a worker (Ctrl-C, SIGTERM, SIGHUP) is passed on to each
  part that runs, which writes its reports as after Ctrl-C, and the workers take no further part.
- Each claim, start and end is appended to <dir>/queue.log (JSON lines). `status` reads it: the wall time from the
  first claim to the last end, the machine time of the parts, the time workers waited for a slot, how many times a part
  was started (each start builds and runs the baseline again) and the slot-minutes the workers sat without a part
  while the last parts ran.
- `merge` refuses (exit 2) unless every part 1 … n is done, at the plan's HEAD, with the plan's arguments and the
  same --since commit; `xcmutate merge` then refuses a shard that is missing, given twice or of another split. It
  writes <dir>/merged (report.json, report.md, gaps.json, selection.json, manifest.json) and prints the judgement of
  `scripts/run-checks.py --judge-self-mutation <dir>/merged`, with its exit status. selection.json there records the
  plan's arguments without --shard and `mergedParts`; manifest.json binds the plan, each part's selection.json and
  report.json and the merged files by their SHA-256 (scripts/self-mutation-evidence.py describes it and validates a
  merged result with it). scripts/release-readiness.py validates a merged result, and does not count one yet (#362).

- `plan` and `part` are for machines that each run one part, such as the jobs of a CI matrix
  (.github/workflows/self-mutation-linux.yml): `plan` writes plan.json and builds the tool without starting workers,
  and `part` checks the plan as a worker does and runs part k in the foreground, without a slot, a claim or the
  queue.log entries of a worker. Every machine must see the plan's directory, the checkout and the tool at the paths
  of plan.json; `merge` then takes the parts as it takes those of workers.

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
EVIDENCE = os.path.join(HERE, "self-mutation-evidence.py")
_spec = importlib.util.spec_from_file_location("self_mutation_evidence", EVIDENCE,
                                               loader=importlib.machinery.SourceFileLoader("self_mutation_evidence",
                                                                                           EVIDENCE))
evidence = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(evidence)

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
    """(pid, since) of a live claim of the part in `path`, or None when nobody runs it. A claim lives while its shell
    (`pid`) or its worker (`worker_pid`, which logs the part's end after the shell) runs."""
    claim = read_json(os.path.join(path, "claim.json"))
    if not isinstance(claim, dict):
        return None
    for key in ("pid", "worker_pid"):
        if isinstance(claim.get(key), int) and not heavy.stale((None, claim[key], claim.get("since"))):
            return claim[key], claim.get("since")
    return None


def in_use(path):
    """Whether a self-mutation.sh holds the lock of the part's directory (its flock on .lock): a run that outlived the
    worker that claimed it."""
    try:
        descriptor = os.open(os.path.join(path, ".lock"), os.O_RDONLY)
    except OSError:
        return False
    try:
        # Shared: two looks at once do not take each other for a run
        fcntl.flock(descriptor, fcntl.LOCK_SH | fcntl.LOCK_NB)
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
        if cut >= CUT_LIMIT:
            return FAILED, (f"ended {cut} times without starting (see part-{index}/queue-part.log); --retry-failed"
                            " starts it again")
        return PENDING, "not started"
    if record.get("arguments") != shard_arguments(plan, index):
        return FAILED, "its selection.json records other arguments than the plan's"
    status = record.get("exitStatus")
    report = read_json(os.path.join(path, "report.json"))
    if report is None:
        if status is None or status > 128:
            if cut >= CUT_LIMIT:
                return FAILED, (f"ended {cut} times without a report (see part-{index}/queue-part.log);"
                                " --retry-failed starts it again")
            # Continued from its journal when that records a mutant, else started again from the beginning
            return INTERRUPTED, "stopped before its report"
        # Not ended by a signal (128 + its number: Ctrl-C, SIGTERM, SIGKILL, a crash): a failed build or baseline
        return FAILED, f"ended with exit {status} without a report (see part-{index}/queue-part.log)"
    if status is None:
        if cut >= CUT_LIMIT:
            return FAILED, (f"ended {cut} times before it recorded an exit status (see part-{index}/queue-part.log);"
                            " --retry-failed starts it again")
        return INTERRUPTED, "ended before it recorded an exit status"
    if report.get("interrupted") or report.get("pendingKeys"):
        if cut >= CUT_LIMIT:
            return FAILED, (f"cut short {cut} times without a signal to its worker (see part-{index}/queue-part.log);"
                            " --retry-failed starts it again")
        return INTERRUPTED, f"cut short (exit {status}); continued with --resume"
    if record.get("head") != plan["head"] or (report.get("commit") or {}).get("sha") != plan["head"]:
        return FAILED, "made at another commit than the plan's"
    if status != 0:
        # xcmutate run ended with an error (7: mutants that could not be judged): the check would fail on it
        return FAILED, f"ended with exit {status} (see part-{index}/queue-part.log); --retry-failed starts it again"
    return DONE, f"exit {status}"


def history(directory):
    """From queue.log: {part: times it ended cut short while its worker was not asked to stop, since it was last
    retried}, and the parts with a retry that no start has used yet."""
    cut, retry, mode = {}, set(), {}
    for entry in read_log(directory):
        part = entry.get("part")
        if entry.get("event") == "retry":
            retry.add(part)
        elif entry.get("event") == "start":
            mode[part] = entry.get("mode")
            if entry.get("mode") == "retry":
                cut[part] = 0      # started again by --retry-failed: the earlier cuts do not count
            retry.discard(part)
        elif (entry.get("event") == "end" and mode.get(part) == "retry" and entry.get("state") == FAILED
              and (entry.get("refused") or entry.get("stopped"))):
            # The retry did not run the part (no slot, a changed checkout, a signal before it began): it is not used
            retry.add(part)
        elif (entry.get("event") == "end" and entry.get("state") in (PENDING, INTERRUPTED) and not entry.get("stopped")
              and not entry.get("refused")):
            # Ended without finishing (or without starting: self-mutation.sh refused) while nothing stopped it
            cut[part] = cut.get(part, 0) + 1
    return cut, retry


def states(plan, directory):
    """{part: (state, why)}; the caller holds the lock of the queue (Lock)."""
    cut, _ = history(directory)
    return {index: part_state(plan, directory, index, cut.get(index, 0)) for index in range(1, plan["parts"] + 1)}


def locked_states(plan, directory):
    """states() under the lock of the queue: a claim is written under it, so that a part whose self-mutation.sh is
    about to start is seen as claimed, not looked at with in_use while its script takes its own lock."""
    with Lock(directory):
        return states(plan, directory)


def claimable(index, state, retry):
    """Whether a worker may claim the part: pending, interrupted, or failed with a retry that no start has used
    (`retry`; one per failed part and --retry-failed, so that a part that fails again is not started over and over)."""
    return state in (PENDING, INTERRUPTED) or (state == FAILED and index in retry)


def request_retries(plan, directory):
    """--retry-failed: one retry for each failed part that has none waiting."""
    with Lock(directory):
        _, waiting = history(directory)
        for index, (state, _) in states(plan, directory).items():
            if state == FAILED and index not in waiting:
                log(directory, "retry", part=index)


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
        cutting = [word.split("=")[0] for word in arguments
                   if word.split("=")[0] in ("--time-limit", "--stop-when-gate-decided", "--max-mutants")]
        if cutting:
            # Each session of a part would end cut short or sampled: a part would never be whole
            fail(f"the arguments take no {', '.join(cutting)}: every part runs all of its mutants")
        gates = [word.split("=")[0] for word in arguments
                 if word.split("=")[0] in ("--fail-on-survived", "--fail-under", "--baseline-report", "--baseline",
                                           "--profile", "--config")]
        if gates:
            # A part's run would end with a gate's exit status; the merged result is judged as a whole run is
            # A profile or a config file can set gates and limits as well
            fail(f"the arguments take no gate ({', '.join(gates)}; a profile or --config can set one): `merge` judges"
                 " the merged result")
        if not without_runner(arguments):
            # self-mutation.sh takes its default files only when it gets no argument but the runner, and each part
            # gets --shard
            fail("give the files or --since <tag> after --: self-mutation.sh's default files are not taken with --shard")
        inside = os.path.relpath(directory, REPO)
        if not inside.startswith("..") and subprocess.run(["git", "-C", REPO, "check-ignore", "-q", inside + "/"],
                                                          capture_output=True).returncode != 0:
            # Each part copies the files of the checkout that git does not ignore: the parts' files would be mutated
            fail(f"{directory} is in the checkout and not ignored by git; use a directory below .build/ or outside")
        if os.path.isdir(directory) and os.listdir(directory):
            # The parts of an earlier split would count as done for this one, though run on other sources or tools
            fail(f"{directory} holds files but no plan: plan a split in an empty or new directory")
        os.makedirs(directory, exist_ok=True)
        # SIGTERM and SIGHUP as Ctrl-C while planning, so that the `finally` below cleans up
        for number in (signal.SIGTERM, signal.SIGHUP):
            signal.signal(number, signal.default_int_handler)
        try:
            # Only one `run` plans in the directory: the others see this file and stop
            os.close(os.open(os.path.join(directory, ".planning"), os.O_CREAT | os.O_EXCL | os.O_WRONLY))
        except FileExistsError:
            fail(f"another run plans a split in {directory}")
        try:
            if set(os.listdir(directory)) != {".planning"}:
                fail(f"{directory} holds files but no plan: plan a split in an empty or new directory")
            head, tree = git("rev-parse", "HEAD"), tree_digest(directory)
            tool, built_from = build_tool(directory)
            if git("rev-parse", "HEAD") != head or tree_digest(directory) != tree:
                fail("the checkout changed during the build of the tool; plan the split again")
            ref = since_of(arguments)
            plan = dict(parts=parts, arguments=arguments, head=head, tool=tool,
                        since=ref, sinceCommit=git("rev-parse", "--verify", "--quiet", f"{ref}^{{commit}}") if ref else None,
                        toolDigest=digest(tool), builtFrom=built_from, treeDigest=tree,
                        createdAt=stamp())
            write_json(path, plan)
            log(directory, "plan", parts=parts)
        finally:
            # Also when the build or a check failed, or a signal came: the next `run` may plan again
            if not os.path.exists(path):
                for name in ("xcmutate", "xcmutate.new", "queue.log"):
                    if os.path.exists(os.path.join(directory, name)):
                        os.remove(os.path.join(directory, name))
            os.remove(os.path.join(directory, ".planning"))
        return plan
    if parts is not None and parts != plan["parts"]:
        fail(f"{directory} holds a split into {plan['parts']} parts; it is continued as it is, never renumbered"
             " (use another directory for another split)")
    if arguments and arguments != plan["arguments"]:
        fail(f"{directory} holds a split of {' '.join(plan['arguments'])}; give no arguments to continue it")
    return plan


def without_runner(arguments):
    """The arguments without --runner and its value."""
    out, skip = [], False
    for word in arguments:
        if skip:
            skip = False
        elif word == "--runner":
            skip = True
        elif not word.startswith("--runner="):
            out.append(word)
    return out


def tree_digest(directory):
    """SHA-256 of the checkout's uncommitted changes: the diff against HEAD and the untracked files that git does not
    ignore, with their contents. Each part copies the checkout as it is."""
    hasher = hashlib.sha256()
    diff = subprocess.run(["git", "-C", REPO, "diff", "--no-ext-diff", "--no-textconv", "--no-color", "HEAD", "--binary"],
                          capture_output=True)
    if diff.returncode != 0:
        fail(f"git diff failed: {diff.stderr.decode(errors='replace').strip()}")
    hasher.update(diff.stdout)
    listed = subprocess.run(["git", "-C", REPO, "ls-files", "--others", "--exclude-standard", "-z"], capture_output=True)
    for name in sorted(filter(None, listed.stdout.decode(errors="replace").split("\0"))):
        hasher.update(name.encode() + b"\0")
        path = os.path.join(REPO, name)
        if os.path.isfile(path) and not os.path.islink(path):
            hasher.update(digest(path).encode())
    return hasher.hexdigest()


def since_of(arguments):
    """The ref that --since names in self-mutation.sh's arguments, as scripts/self-mutation-record.py reads it."""
    for position, word in enumerate(arguments):
        if word == "--since" and position + 1 < len(arguments):
            return arguments[position + 1]
        if word.startswith("--since="):
            return word[len("--since="):]
    return None


def check_plan(plan, directory):
    """Refuses (exit 2) to run a part when HEAD, the commit that --since names, the uncommitted changes or the tool
    differ from the plan's."""
    head = git("rev-parse", "HEAD")
    if head != plan["head"]:
        fail(f"HEAD is {head}, but the split was planned at {plan['head']}: its parts must all run at one commit")
    if plan.get("since"):
        since = git("rev-parse", "--verify", "--quiet", f"{plan['since']}^{{commit}}")
        if since != plan.get("sinceCommit"):
            fail(f"--since {plan['since']} names {since}, but {plan.get('sinceCommit')} when the split was planned: its"
                 " parts must all compare with one commit (give a tag or a SHA)")
    if tree_digest(directory) != plan["treeDigest"]:
        fail("the checkout's uncommitted changes differ from those when the split was planned: its parts must all"
             " run on the same sources")
    if not os.path.exists(plan["tool"]) or digest(plan["tool"]) != plan["toolDigest"]:
        fail(f"{plan['tool']} is not the tool the split was planned with")


# The children that a signal is passed on to: (process, whether it leads a process group of its own)
children = []


def signal_child(process, group, number):
    try:
        if group:
            os.killpg(process.pid, number)
        else:
            process.send_signal(number)
    except (ProcessLookupError, PermissionError):
        pass


def adopt(process, group=False):
    """Passes signals on to `process` from now on; one that came while it was being started is passed on now."""
    children.append((process, group))
    if stopping:
        signal_child(process, group, signal.SIGINT)


def wait(process, group=False):
    adopt(process, group)
    try:
        return process.wait()
    finally:
        children.remove((process, group))


def forward(number, _):
    """Ctrl-C, SIGTERM or SIGHUP: take no further part, and pass the first signal on to what runs now. Only the first:
    the tool ends at once on a second one, without its report."""
    global stopping
    if stopping:
        return
    stopping = True
    for process, group in list(children):
        signal_child(process, group, number)


def on_signals():
    for number in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
        signal.signal(number, forward)


def mode_of(plan, directory, index, state):
    """How a claimed part runs: start (not started), resume (cut short, with a report that names mutants not run),
    restart (stopped before its report, or with a whole report but no exit status, which --resume refuses) or retry
    (failed, started again by --retry-failed)."""
    if state == FAILED:
        return "retry"
    if state == PENDING:
        return "start"
    report = read_json(os.path.join(part_directory(directory, index), "report.json"))
    if report is None:
        # Killed without its report (SIGKILL, a reboot): the journal holds what it observed, which --resume keeps
        return "resume" if journal_has_observations(directory, index) else "restart"
    # As scripts/self-mutation-record.py decides whether a run can be continued
    resumable = isinstance(report, dict) and bool(report.get("interrupted") or report.get("pendingKeys"))
    return "resume" if resumable else "restart"


def settled_count(directory, index):
    """The number of results (`settled` lines) in the journal of the part; 0 without one."""
    try:
        with open(os.path.join(part_directory(directory, index), "work", "journal", "observations.jsonl")) as file:
            lines = file.readlines()
    except OSError:
        return 0
    count = 0
    for line in lines:
        try:
            record = json.loads(line)
        except ValueError:
            continue
        count += isinstance(record, dict) and "settled" in record
    return count


def journal_has_observations(directory, index):
    """Whether the tool's journal of the part (<part>/work/journal/observations.jsonl) records a mutant of the part's
    last start: its header was written at or after the start that selection.json records (a start from the beginning
    rewrites that time; the journal of an earlier attempt stays until the new run reaches its own)."""
    path = part_directory(directory, index)
    started = (read_json(os.path.join(path, "selection.json")) or {}).get("startedAt")
    try:
        with open(os.path.join(path, "work", "journal", "observations.jsonl")) as file:
            lines = file.readlines()
    except OSError:
        return False
    try:
        header = json.loads(lines[0]).get("header") or {}
    except (IndexError, ValueError, AttributeError):
        return False
    begun = header.get("startedAt")
    if not isinstance(started, str) or not isinstance(begun, str) or begun < started:
        return False
    # A mutant's result is one line {"settled": {...}} (journal format 3); a half-written last line does not count
    def settled(line):
        try:
            record = json.loads(line)
        except ValueError:
            return False
        return isinstance(record, dict) and "settled" in record
    return any(settled(line) for line in lines[1:])


def claim(plan, directory, worker):
    """Claims the first part that waits, logs the claim and returns (its index, how it runs), or None when no part
    waits."""
    with Lock(directory):
        _, retry = history(directory)
        for index, (state, _) in states(plan, directory).items():
            if claimable(index, state, retry):
                path = part_directory(directory, index)
                os.makedirs(path, exist_ok=True)
                write_json(os.path.join(path, "claim.json"),
                           dict(pid=os.getpid(), since=now(), worker=worker))
                mode = mode_of(plan, directory, index, state)
                log(directory, "start", worker=worker, part=index, mode=mode, resume=mode == "resume")
                return index, mode
    return None


# The shell that runs a part, in a session of its own: it takes the slot (so that the slot belongs to it and stays taken
# while the part runs, also when the worker ended), writes when it got it, checks the plan again (the checkout may have
# changed while it waited), runs self-mutation.sh and releases the slot. A signal from the worker reaches the whole
# session; the shell's own trap only notes it, so that the shell lives on to release the slot when the part has ended,
# and does not start the part when the signal came before it.
PART_SHELL = """
stop=
trap 'stop=1' INT TERM HUP
"$QUEUE_PYTHON" "$QUEUE_SLOTS" acquire --class background --interval "$QUEUE_INTERVAL" "$QUEUE_LABEL" >/dev/null || exit 75
"$QUEUE_PYTHON" -c 'import time; print(time.time())' > "$QUEUE_ACQUIRED"
"$QUEUE_PYTHON" "$QUEUE_SCRIPT" check "$QUEUE_DIRECTORY" || { "$QUEUE_PYTHON" "$QUEUE_SLOTS" release >/dev/null; exit 76; }
# A signal that came after the slot and before the part: the part does not start
[ -z "$stop" ] || { "$QUEUE_PYTHON" "$QUEUE_SLOTS" release >/dev/null; exit 130; }
"$@"
status=$?
"$QUEUE_PYTHON" "$QUEUE_SLOTS" release >/dev/null
exit $status
"""
NO_SLOT, CHANGED = 75, 76


def run_part(plan, directory, index, mode, worker):
    """Runs part `index` in the shell of PART_SHELL; returns (its exit status, when it got its slot or None, the
    shell's PID)."""
    path = part_directory(directory, index)
    command = os.environ.get("SELF_MUTATION_QUEUE_COMMAND") or os.path.join(REPO, "scripts", "self-mutation.sh")
    arguments = ["--resume"] if mode == "resume" else shard_arguments(plan, index)
    acquired = os.path.join(path, ".slot-acquired")
    if os.path.exists(acquired):
        os.remove(acquired)
    environment = dict(os.environ, SELF_MUTATION_OUT=path, XCMUTATE_BIN=plan["tool"], QUEUE_PYTHON=sys.executable,
                       QUEUE_SLOTS=SLOTS, QUEUE_SCRIPT=os.path.abspath(__file__), QUEUE_DIRECTORY=directory,
                       QUEUE_ACQUIRED=acquired, QUEUE_INTERVAL=os.environ.get("SELF_MUTATION_QUEUE_INTERVAL", "60"),
                       QUEUE_LABEL=f"self-mutation part {index}/{plan['parts']} of {os.path.basename(directory)}")
    environment.pop("SELF_MUTATION_BUILT_FROM", None)
    if plan.get("builtFrom"):
        environment["SELF_MUTATION_BUILT_FROM"] = plan["builtFrom"]
    with open(os.path.join(path, "queue-part.log"), "a") as output:
        output.write(f"--- {stamp()} {command} {' '.join(arguments)}\n")
        output.flush()
        process = subprocess.Popen(["/bin/sh", "-c", PART_SHELL, "sh", command, *arguments], cwd=REPO,
                                   env=environment, stdout=output, stderr=subprocess.STDOUT, start_new_session=True)
        # The claim belongs to the shell from now on: it stays while the part runs, also when the worker ended
        with Lock(directory):
            write_json(os.path.join(path, "claim.json"),
                       dict(pid=process.pid, worker_pid=os.getpid(), since=now(), worker=worker))
        status = wait(process, group=True)
    try:
        with open(acquired) as file:
            return status, float(file.read().strip()), process.pid
    except (OSError, ValueError):
        return status, None, process.pid


def work(directory, worker):
    """One worker: takes parts until none waits. Returns 0, or 1 when it stopped on a signal."""
    plan = plan_for(directory, None, [])
    while not stopping:
        check_plan(plan, directory)
        taken = claim(plan, directory, worker)
        if taken is None:
            log(directory, "idle", worker=worker)
            break
        index, mode = taken
        status, acquired, shell = run_part(plan, directory, index, mode, worker)
        with Lock(directory):
            claim_path = os.path.join(part_directory(directory, index), "claim.json")
            owner = read_json(claim_path)
            # Only this worker's claim (or its shell's): another worker may have claimed the part since the shell ended
            if isinstance(owner, dict) and owner.get("pid") in (os.getpid(), shell) or \
                    isinstance(owner, dict) and owner.get("worker_pid") == os.getpid():
                os.remove(claim_path)
            after, why = part_state(plan, directory, index)
            if after == RUNNING:
                after, why = INTERRUPTED, "its self-mutation.sh still holds the lock of its directory"
            # The shell did not run the part: no slot (75), or the plan did not hold any more (76)
            refused = status == NO_SLOT and acquired is None or status == CHANGED and acquired is not None
            # Under the lock that removed the claim: a worker that claims next counts this end
            log(directory, "end", worker=worker, part=index, status=status, state=after, stopped=stopping,
                acquired=acquired, refused=refused)
        if status == CHANGED and acquired is not None:
            check_plan(plan, directory)    # says what changed, and stops the worker
        if status == NO_SLOT and acquired is None and not stopping:
            fail("heavy-slot.py acquire failed", 1)
        print(f"self-mutation-queue: part {index}/{plan['parts']}: {after} ({why})", flush=True)
    return 1 if stopping else 0


def command_run(options):
    plan = plan_for(options.directory, options.parts, options.arguments)
    check_plan(plan, options.directory)
    if options.retry_failed:
        request_retries(plan, options.directory)
    # With heavy-slot.py's config file, enough workers for its `max` slots: they wait for slots, holding none
    config = heavy.read_config()
    count = options.workers or heavy.background_limit(
        config["max"] if config else heavy.setting("XCMUTATE_HEAVY_SLOTS", 4, int),
        heavy.setting("XCMUTATE_HEAVY_RESERVE", 1, int))
    on_signals()
    workers = []
    for number in range(1, count + 1):
        if stopping:
            break
        command = [sys.executable, os.path.abspath(__file__), "work", options.directory, "--worker", f"w{number}"]
        # In sessions of their own: a signal reaches each worker once, from here, and each passes it on to its part
        workers.append(subprocess.Popen(command, start_new_session=True))
        adopt(workers[-1])
    statuses = [process.wait() for process in workers]
    # Parts that workers of `work` still run: the split ends with them
    interval = float(os.environ.get("SELF_MUTATION_QUEUE_INTERVAL", "60"))
    while not stopping and any(state == RUNNING for state, _ in locked_states(plan, options.directory).values()):
        time.sleep(min(interval, 10))
    print_status(plan, options.directory)
    left = [index for index, (state, _) in locked_states(plan, options.directory).items() if state != DONE]
    if left:
        print(f"self-mutation-queue: parts not done: {', '.join(map(str, left))}", file=sys.stderr)
        return 1
    return 0 if not any(statuses) else 1


def command_work(options):
    on_signals()
    if options.retry_failed:
        request_retries(plan_for(options.directory, None, []), options.directory)
    return work(options.directory, options.worker or f"pid{os.getpid()}")


def timings(plan, directory):
    """The times of the run from queue.log, in minutes: wall (from the first claim to the last end, pauses between
    sessions included), machine (the time parts held slots), slot_wait (from a claim to its slot), starts, resumes and
    idle_at_end (the time workers had no part while other parts still ran)."""
    entries = read_log(directory)
    starts = [entry for entry in entries if entry["event"] == "start"]
    ends = [entry for entry in entries if entry["event"] == "end"]
    if not starts:
        return None
    first, last = min(entry["time"] for entry in starts), max([entry["time"] for entry in ends] or [now()])
    claimed = {}
    machine = waited = 0.0
    for entry in sorted(starts + ends, key=lambda entry: entry["time"]):
        key = (entry.get("worker"), entry.get("part"))
        if entry["event"] == "start":
            claimed[key] = entry["time"]
        elif key in claimed:
            begun = claimed.pop(key)
            acquired = entry.get("acquired")
            if isinstance(acquired, (int, float)):
                waited += max(0.0, acquired - begun)
                machine += max(0.0, entry["time"] - acquired)
    # The workers that ran out of parts after the last part was claimed sat without one until the last end; those that
    # ended earlier (in an earlier session) do not count
    last_claim = max(entry["time"] for entry in starts)
    last_of_worker = {}
    for entry in entries:
        if entry["event"] in ("end", "idle") and "worker" in entry:
            last_of_worker[entry["worker"]] = max(last_of_worker.get(entry["worker"], 0), entry["time"])
    idle = sum(max(0.0, last - moment) for moment in last_of_worker.values() if moment >= last_claim)
    return dict(wall=(last - first) / 60, machine=machine / 60, slot_wait=waited / 60, starts=len(starts),
                resumes=sum(1 for entry in starts if entry.get("mode") == "resume"), idle_at_end=idle / 60)


def print_status(plan, directory, as_json=False):
    parts = locked_states(plan, directory)
    times = timings(plan, directory)
    if as_json:
        print(json.dumps(dict(parts=plan["parts"], arguments=plan["arguments"], head=plan["head"],
                              states={str(index): dict(state=state, why=why) for index, (state, why) in parts.items()},
                              times=times), indent=2, sort_keys=True))
        return
    print(f"split into {plan['parts']} parts of {' '.join(plan['arguments'])}"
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


def command_plan(options):
    plan = plan_for(options.directory, options.parts, options.arguments)
    check_plan(plan, options.directory)
    print(f"self-mutation-queue: planned {plan['parts']} parts of {' '.join(plan['arguments'])} at {plan['head']}")
    return 0


def command_part(options):
    """Part k in the foreground: self-mutation.sh in <dir>/part-k with the plan's tool and arguments. Its exit status
    is the run's; a part that is done already is not run again, and one that was cut short is continued."""
    plan = plan_for(options.directory, None, [])
    check_plan(plan, options.directory)
    index = options.index
    if not 1 <= index <= plan["parts"]:
        fail(f"part {index} is not one of the plan's parts 1 … {plan['parts']}")
    state, why = part_state(plan, options.directory, index)
    if state == DONE:
        print(f"self-mutation-queue: part {index} is done already ({why})")
        return 0
    if state == RUNNING:
        fail(f"part {index} is {state} ({why})")
    path = part_directory(options.directory, index)
    if state == FAILED:
        # Asked for by name, as --retry-failed asks a worker: started again from the beginning, without what the failed
        # run left (its exit status, its report and its journal)
        print(f"self-mutation-queue: part {index} failed ({why}); starting it again")
        for name in ("selection.json", "report.json", "report.md", "gaps.json"):
            if os.path.exists(os.path.join(path, name)):
                os.remove(os.path.join(path, name))
        shutil.rmtree(os.path.join(path, "work", "journal"), ignore_errors=True)
    os.makedirs(path, exist_ok=True)
    # As a worker decides: --resume only for a run cut short that it can continue (a whole report without an exit
    # status is started again, which --resume would refuse)
    resume = state == INTERRUPTED and mode_of(plan, options.directory, index, state) == "resume"
    script = os.environ.get("SELF_MUTATION_QUEUE_COMMAND") or os.path.join(REPO, "scripts", "self-mutation.sh")
    command = [script] + (["--resume"] if resume else shard_arguments(plan, index))
    environment = dict(os.environ, SELF_MUTATION_OUT=path, XCMUTATE_BIN=plan["tool"])
    environment.pop("SELF_MUTATION_BUILT_FROM", None)
    if plan.get("builtFrom"):
        environment["SELF_MUTATION_BUILT_FROM"] = plan["builtFrom"]
    # As a worker runs its part: in a session of its own, with the first signal passed on once, so that the script
    # waits for the tool and records its exit status (a second one would end the tool without its report)
    on_signals()
    settled_before = settled_count(options.directory, index)
    status = wait(subprocess.Popen(command, cwd=REPO, env=environment, start_new_session=True), group=True)
    # A --resume that the script or the tool refused (the journal does not match, or is damaged) leaves the report of
    # the run cut short, which would be resumed again on every later call: started again from the beginning once.
    # Refused means that it judged no mutant (the journal holds no more results than before); a continuation that
    # judged some and then failed keeps them for the next call. Not after a signal or exit 7 (a failed part)
    if (resume and not stopping and status not in (0, 7) and 0 < status <= 128
            and settled_count(options.directory, index) <= settled_before):
        print(f"self-mutation-queue: part {index} could not be continued (exit {status}); starting it again")
        status = wait(subprocess.Popen([script] + shard_arguments(plan, index), cwd=REPO, env=environment,
                                       start_new_session=True), group=True)
    return status


def command_merge(options):
    directory = options.directory
    plan = read_json(os.path.join(directory, "plan.json"))
    if plan is None:
        fail(f"no plan in {directory}")
    parts = locked_states(plan, directory)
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
    # What was merged, bound by SHA-256: scripts/release-readiness.py validates the merged result with it
    write_json(os.path.join(merged, evidence.MANIFEST), evidence.manifest_of(directory, stamp()))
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
    planned = commands.add_parser("plan", help="plan a split and build the tool, without workers")
    planned.add_argument("directory")
    planned.add_argument("--parts", type=int, required=True, help="the number of parts")
    one_part = commands.add_parser("part", help="run one part of a planned split here, without a slot")
    one_part.add_argument("directory")
    one_part.add_argument("index", type=int)
    merge = commands.add_parser("merge", help="merge the parts and judge the result")
    merge.add_argument("directory")
    check = commands.add_parser("check", help=argparse.SUPPRESS)
    check.add_argument("directory")
    words = sys.argv[1:]
    # The arguments of self-mutation.sh follow `--` and are not parsed here
    split = words.index("--") if "--" in words else len(words)
    options = parser.parse_args(words[:split])
    options.arguments = words[split + 1:]
    if options.arguments and options.command not in ("run", "plan"):
        parser.error("only run and plan take the arguments of self-mutation.sh")
    options.directory = os.path.abspath(options.directory)
    if options.command == "run":
        if options.workers is not None and options.workers < 1:
            parser.error("--workers must be at least 1")
        return command_run(options)
    if options.command == "check":
        # The shell of a part, before it starts: exit 2 when the plan does not hold any more
        check_plan(plan_for(options.directory, None, []), options.directory)
        return 0
    return dict(work=command_work, status=command_status, merge=command_merge, plan=command_plan,
                part=command_part)[options.command](options)


if __name__ == "__main__":
    try:
        sys.exit(main())
    except KeyboardInterrupt:
        sys.exit(130)
