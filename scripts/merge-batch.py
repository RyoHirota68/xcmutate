#!/usr/bin/python3
"""Checks queued pull requests together, in batches, and merges each one after its batch passed (a merge queue for the
checks that run on a Mac).

    scripts/merge-batch.py add <PR> --head <SHA>    # queue a pull request whose checks are left to the batch
    scripts/merge-batch.py remove <PR>              # take it out of the queue
    scripts/merge-batch.py status [--json]          # the queue and the last batches
    scripts/merge-batch.py run [--max 4] [--once]   # the one process that builds, checks and merges the batches
    scripts/merge-batch.py rate [--since <time>] [--until <time>]   # pull requests merged per hour

Each pull request needs the long checks of scripts/checks-for-change.py ("Run these", and the regressions when they
are listed under "must pass before the merge") before its merge, and on a Mac that several sessions share they wait for
a slot of scripts/heavy-slot.py. When several pull requests wait, `run` checks them once together instead of once each.

`add` puts a pull request at the end of the queue with the commit that its author wants merged (`git rev-parse HEAD`
after the push, as for scripts/merge-when-ready.py); it refuses a pull request that GitHub does not give. Adding it
again with another head moves it to the end: a new push is a new arrival. The queue lives in XCMUTATE_MERGE_BATCH_DIR (default /tmp/xcmutate-merge-batch), with a log of the
batches (batches.jsonl) and the checkout the batches are built in.

`run` takes a lock in that directory (a second `run` exits at once) and repeats, every --interval seconds (default 300):

1. It reads each queued pull request on GitHub, in the order they arrived. One that was merged, closed, comes from a
   fork, targets another branch than `main`, or whose head is no longer the commit given to `add`, leaves the queue,
   with the reason in `status`. One whose required checks (the branch protection of `main`) have not all passed on that
   commit stays and waits (also when a required job was cancelled, as when no runner took it: run it again); one with
   a failed required check leaves the queue as failed. One that GitHub does not give for a moment waits too.
2. It takes the ready pull requests in arrival order, up to --max (default 4). A pull request that changes a file which
   decides whether a change passes for every pull request in a batch (anything under scripts/, and the kinds
   `expectations`, `checks` and `workflows` of scripts/changed-gates.py: the fixtures' expected results, the
   workflows), or that weakens a test (the kind `assertions`: an assertion removed or changed, a test skipped, a test
   file deleted) is checked alone, in a batch of its own, at its place in the order; the batch before it ends there. Its own copies of
   those files run its checks, so it is never merged by the queue: when it passes, a comment says so and that a person
   reviews those changes and merges it with scripts/merge-when-ready.py, and it leaves the queue as `checked`.
3. It builds the batch in its checkout: `main` of GitHub, then each pull request squashed onto it in that order
   (`git merge --squash` of its head, which applies the change of the pull request since it left `main`, as GitHub's
   squash merge does). At the first conflict the batch ends there; that pull request stays queued for a later batch.
   One that conflicts with `main` itself is left out of the batch and not tried again until `main` or its head moves
   (rebase it and add it again with the new head); the batch goes on with the others.
4. It runs, once, `swift-test` (every unit test on macOS, the job `unit-tests` that is not required) and the union of
   the checks that scripts/checks-for-change.py (of this clone) selects for each pull request of the batch (its head
   against where it left `main`): `scripts/run-checks.py --base <main> swift-test <names>` of the batch checkout, as
   each pull request's own checkout would run them, in one slot of scripts/heavy-slot.py (foreground class). A check
   passes only with a result in .build/checks/results.json for the batch commit that says passed and was made on a
   clean checkout, and fails only with one that says failed; a check without such a result (run-checks.py stopped,
   the checkout changed) is a failure of the tools, which stops `run`. self-mutation covers the lines that the batch
   changed. When a pull request needs the regressions, the batch commit is pushed to a temporary branch
   merge-batch/<id>, regressions.yml runs on it on GitHub (started before the slot is taken), and
   scripts/watch-regressions.py waits for it with --retry-unassigned (when a check in the slot failed, the run is
   cancelled instead: the batch failed already); the branch is deleted afterwards. With
   --regressions local, or when a pull request of the batch changes regressions.yml or scripts/regression-batches.py
   (a run on GitHub would use its copy, which proves nothing), `run-checks.py regressions`
   (scripts/verify-regressions.sh) runs in the slot instead, with its result recorded the same way.
5. When everything passed, it merges the pull requests one by one, in the order of the batch: for each, it first posts
   a comment that names the batch commit, its base, the other pull requests and the checks with their result, then runs
   `scripts/merge-when-ready.py <PR> --head <SHA>` with the head that was queued (each pull request is squash-merged on
   its own; a batch is never merged as one commit). Before each merge it reads the queue again: one that was removed
   or added again meanwhile is not merged. When merge-when-ready.py stops for one (or one is not merged for that
   reason), that one leaves the queue as failed, and the rest of the batch stays queued: their checks included it, so
   they are checked again in a later batch. When the batch is merged, `status` says whether the tree of `main` is that
   of the batch commit (another merge into `main` meanwhile makes it differ; the release runs its long checks on all
   merged pull requests together), and, when only the first ones were merged, that `main` holds code no check ran on.
6. When a check failed, it splits the batch into halves and checks the first half, then the second, each built again
   on the `main` of that moment, splitting again on a failure, until a batch of one pull request fails. That pull
   request leaves the queue as failed, with a comment that names the failed checks, and the others go on.

What the evidence is: the checks ran on the batch commit, which holds `main` and the pull requests of the batch up to
and including this one, and the ones after it. A pull request merged first is merged without those after it, so its
checks ran on more code than it brings, and a later pull request of the batch can hide its failure (by changing the
same code); when that later one is then not merged, `main` holds code that no check ran on, which `run` says and
batches.jsonl records (`unchecked`). As for a pull request merged on its own (CONTRIBUTING.md, "From a branch to
`main`"), the release runs its long checks on its commit. Self-mutation is not among them: before a release,
scripts/release-readiness.py asks for it on the head of each merged pull request, or at the candidate since the pull
request's merge base; the self-mutation of a batch commit, which batches.jsonl records (`selfMutation`, with the tests
that killed each mutant), counts for the pull requests of the batch when all of them were merged. A failure of the tools themselves (no slot, a push or a dispatch refused, no runner
for the regressions after the retries of watch-regressions.py) stops `run` with the reason, and the batch stays
queued. A pull request is never merged when a check of its batch did not pass, and `run` never uses `--admin`.

`run` runs the code of the pull requests on this Mac: it refuses pull requests from forks, as scripts/verify-pr.py
--run does. Run it from a clone of `main`: its scripts decide what each pull request needs, when it is ready, and the
merges. The batch checkout is a worktree of that clone that `run` makes (default <dir>/checkout); it refuses a
--checkout that exists and that it did not make, because it resets and cleans the checkout before each batch.

`rate` counts the pull requests merged into `main` in a window (default the last 24 hours) and prints them per hour,
and, from batches.jsonl, the batches and the pull requests merged through them in the same window: run it for a window
before and one after the queue is used.

Exit status: 0 done (run --once: a batch was settled or the queue is empty), 1 stopped (the message says why), 2
usage, 3 run --once: nothing was checked (no pull request is ready, or the ready ones conflict with `main`).
"""

import argparse
import datetime
import fcntl
import importlib.util
import json
import os
import re
import shlex
import subprocess
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))
REPO_DIR = os.path.dirname(HERE)
STATE_DIR = os.environ.get("XCMUTATE_MERGE_BATCH_DIR", "/tmp/xcmutate-merge-batch")
# The scripts it runs: those next to this one, or, for the tests, those of MERGE_BATCH_SCRIPTS
SCRIPTS = os.environ.get("MERGE_BATCH_SCRIPTS", HERE)
SHA = re.compile(r"[0-9a-f]{40}")
# A change to these makes a run of regressions.yml on GitHub prove nothing (CONTRIBUTING.md)
REGRESSION_WORKFLOW = [".github/workflows/regressions.yml", "scripts/regression-batches.py"]
GATE_KINDS = ("expectations", "checks", "workflows")
QUEUED, MERGED, FAILED, DROPPED, CHECKED = "queued", "merged", "failed", "dropped", "checked"

_spec = importlib.util.spec_from_file_location("changed_gates", os.path.join(HERE, "changed-gates.py"))
changed_gates = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(changed_gates)


class Stop(Exception):
    """A failure of the tools, not of a pull request: the batch stays queued."""


def now():
    return datetime.datetime.now(datetime.timezone.utc)


def stamp():
    return now().strftime("%Y-%m-%dT%H:%M:%SZ")


def say(message):
    print(f"[{time.strftime('%H:%M:%S')}] merge-batch: {message}", flush=True)


def run(command, cwd=None, check=False, quiet=False):
    result = subprocess.run(command, cwd=cwd, capture_output=True, text=True, errors="replace")
    if check and result.returncode != 0:
        raise Stop(f"{' '.join(shlex.quote(c) for c in command)} failed ({result.returncode}): "
                   f"{(result.stderr or result.stdout).strip()[-500:]}")
    if not quiet and result.returncode != 0:
        say(f"{command[0]} {' '.join(command[1:3])}: exit {result.returncode}: {result.stderr.strip()[-300:]}")
    return result


def script(name):
    return os.path.join(SCRIPTS, name)


# The queue

class Queue:
    def __init__(self, directory):
        self.directory = directory
        os.makedirs(directory, exist_ok=True)
        self.path = os.path.join(directory, "queue.json")
        self.lock_path = os.path.join(directory, "queue.lock")

    def edit(self, change):
        """Reads the queue, applies `change` to its entries under the lock and writes it back; returns its result."""
        with open(self.lock_path, "a") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            entries = self.read()
            result = change(entries)
            temporary = self.path + ".new"
            with open(temporary, "w") as f:
                json.dump({"entries": entries}, f, indent=1)
            os.replace(temporary, self.path)
            return result

    def read(self):
        try:
            with open(self.path) as f:
                return json.load(f)["entries"]
        except FileNotFoundError:
            return []

    def queued(self):
        return [e for e in self.read() if e["status"] == QUEUED]

    def set(self, pr, head, status, note, **extra):
        def change(entries):
            for entry in entries:
                if entry["pr"] == pr and entry["head"] == head and entry["status"] == QUEUED:
                    entry.update(status=status, note=note, ended=stamp(), **extra)
        self.edit(change)

    def note(self, pr, head, note, **extra):
        def change(entries):
            for entry in entries:
                if entry["pr"] == pr and entry["head"] == head and entry["status"] == QUEUED:
                    entry.update(note=note, **extra)
        self.edit(change)

    def is_queued(self, pr, head):
        return any(e["pr"] == pr and e["head"] == head for e in self.queued())


# GitHub

class GitHub:
    def __init__(self, gh):
        self.gh = gh
        self._repo = None

    def call(self, *args, check=True):
        result = run([self.gh, *args], quiet=not check)
        if check and result.returncode != 0:
            raise Stop(f"gh {' '.join(args[:3])} failed: {result.stderr.strip()[-300:]}")
        return result

    def json(self, *args):
        return json.loads(self.call(*args).stdout or "null")

    @property
    def repo(self):
        if self._repo is None:
            self._repo = self.call("repo", "view", "--json", "nameWithOwner", "-q", ".nameWithOwner").stdout.strip()
        return self._repo

    def pull_request(self, pr):
        """The pull request, or None when GitHub cannot give it (no such number, an error)."""
        result = self.call("pr", "view", str(pr), "--repo", self.repo, "--json",
                           "state,isDraft,headRefOid,baseRefName,isCrossRepository,mergeable,title,url", check=False)
        return json.loads(result.stdout) if result.returncode == 0 else None

    def required(self):
        result = self.call("api", f"repos/{self.repo}/branches/main/protection/required_status_checks", check=False)
        if result.returncode != 0:
            raise Stop("the required checks of main cannot be read (branch protection): " + result.stderr.strip()[-200:])
        answer = json.loads(result.stdout)
        names = [c["context"] for c in answer.get("checks") or []] or answer.get("contexts") or []
        if not names:
            raise Stop("main has no required checks: nothing tells which pull requests are ready")
        return names

    def check_runs(self, sha):
        runs, page = [], 1
        while True:
            answer = self.json("api", f"repos/{self.repo}/commits/{sha}/check-runs?per_page=100&page={page}")
            runs += answer.get("check_runs", [])
            if not answer.get("check_runs") or len(runs) >= answer.get("total_count", 0):
                return runs
            page += 1

    def comment(self, pr, body):
        return self.call("pr", "comment", str(pr), "--repo", self.repo, "--body", body, check=False).returncode == 0


def required_state(runs, required):
    """passed, waiting or failed, with the names, for the newest run of each required check."""
    newest = {}
    for check in runs:
        name = check.get("name")
        if name in required and (name not in newest or check.get("id", 0) > newest[name].get("id", 0)):
            newest[name] = check
    # A cancelled job (no runner took it, or a newer push cancelled it) did not fail: it waits for a new run
    failed = [n for n, c in newest.items() if c.get("status") == "completed"
              and c.get("conclusion") not in ("success", "skipped", "neutral", "cancelled")]
    if failed:
        return "failed", failed
    waiting = [n for n in required if n not in newest or newest[n].get("status") != "completed"
               or newest[n].get("conclusion") == "cancelled"]
    return ("waiting", waiting) if waiting else ("passed", [])


# git

class Git:
    def __init__(self, repo, checkout):
        self.repo = repo
        self.checkout = checkout

    def __call__(self, *args, cwd=None, check=True):
        return run(["git", "-C", cwd or self.repo, *args], check=check, quiet=not check)

    def fetch(self, prs):
        refspecs = ["+refs/heads/main:refs/remotes/origin/main"]
        refspecs += [f"+refs/pull/{pr}/head:refs/merge-batch/pr-{pr}" for pr in prs]
        self("fetch", "-q", "origin", *refspecs)
        return self("rev-parse", "refs/remotes/origin/main").stdout.strip()

    def files(self, base, head):
        merge_base = self("merge-base", base, head).stdout.strip()
        return [f for f in self("diff", "--name-only", "--no-renames", merge_base, head).stdout.splitlines() if f]

    def prepare(self, base, record):
        """Makes the checkout `base`; it must be the worktree that this script made (`record` names it)."""
        made = None
        try:
            with open(record) as f:
                made = f.read().strip()
        except FileNotFoundError:
            pass
        here = os.path.realpath(self.checkout)
        if os.path.exists(self.checkout):
            if made != here:
                raise Stop(f"{self.checkout} exists and is not the checkout that merge-batch.py made: it would be reset"
                           " and cleaned; give another --checkout")
        else:
            self("worktree", "add", "-q", "--detach", self.checkout, base)
            with open(record, "w") as f:
                f.write(os.path.realpath(self.checkout) + "\n")
        self("checkout", "-q", "--force", "--detach", base, cwd=self.checkout)
        self("reset", "-q", "--hard", base, cwd=self.checkout)
        # Untracked files go; ignored ones (.build: the tool's build, results.json) stay
        self("clean", "-q", "-ffd", cwd=self.checkout)

    def squash(self, head, message):
        """Squashes `head` onto the checkout's HEAD; False (and the checkout as it was) on a conflict."""
        merged = self("merge", "--squash", head, cwd=self.checkout, check=False)
        if merged.returncode != 0:
            self("reset", "-q", "--hard", "HEAD", cwd=self.checkout)
            self("clean", "-q", "-ffd", cwd=self.checkout)
            return False
        self("commit", "-q", "--allow-empty", "-m", message, cwd=self.checkout)
        return True


# What a pull request needs

def selection(base, head):
    """The groups of scripts/checks-for-change.py for the change of `head` since it left `base`."""
    result = run([script("checks-for-change.py"), "--json", "--base", base, "--head", head], cwd=REPO_DIR)
    if result.returncode != 0:
        raise Stop(f"checks-for-change.py failed for {head[:12]}: {result.stderr.strip()[-300:]}")
    groups = json.loads(result.stdout)["groups"]
    return ([c["name"] for c in groups["run"]], any(c["name"] == "regressions" for c in groups["merge"]))


def is_gate(path):
    """A file that decides how every pull request of a batch is judged: anything under scripts/ (the checks and what
    they run), and the expected results, check scripts and workflows of scripts/changed-gates.py."""
    return path.startswith("scripts/") or any(
        kind in GATE_KINDS and any(changed_gates.fnmatch.fnmatch(path, p) for p in patterns)
        for kind, _, patterns in changed_gates.KINDS)


def weakens_tests(git, base, head, path):
    """A test file that the change deletes, or whose assertions it removes or changes, or that it makes skip tests (the
    kind `assertions` of scripts/changed-gates.py)."""
    if not (path.startswith("Tests/") and path.endswith(".swift")):
        return False
    merge_base = git("merge-base", base, head).stdout.strip()
    if git("cat-file", "-e", f"{head}:{path}", check=False).returncode != 0:
        return True
    diff = git("diff", "--unified=0", "--no-color", "--no-ext-diff", merge_base, head, "--", path).stdout.splitlines()
    return any(line.startswith("-") and not line.startswith("---") and changed_gates.ASSERTION.search(line)
               or line.startswith("+") and not line.startswith("+++") and changed_gates.SKIPPING.search(line)
               for line in diff)


# One run

class Runner:
    def __init__(self, args, queue, github, git):
        self.args, self.queue, self.github, self.git = args, queue, github, git
        self.batches_path = os.path.join(queue.directory, "batches.jsonl")
        self._required = None

    def log_batch(self, record):
        with open(self.batches_path, "a") as f:
            f.write(json.dumps(record) + "\n")

    def ready(self):
        """The queued pull requests whose required checks passed, in order; drops those that cannot be merged."""
        self._required = self.github.required()
        ready = []
        for entry in self.queue.queued():
            pr, head = entry["pr"], entry["head"]
            info = self.github.pull_request(pr)
            if info is None:
                self.queue.note(pr, head, "waits: GitHub did not give the pull request")
                say(f"#{pr}: GitHub did not give the pull request; it waits")
                continue
            reason = None
            if info["state"] == "MERGED":
                self.queue.set(pr, head, MERGED, "merged outside the batches")
                continue
            if info["state"] != "OPEN":
                reason = "closed"
            elif info.get("isCrossRepository"):
                reason = "from a fork: its code is not run here (CONTRIBUTING.md)"
            elif info["baseRefName"] != "main":
                reason = f"targets {info['baseRefName']}, not main"
            elif info["headRefOid"] != head:
                reason = f"its head is {info['headRefOid'][:12]}, not {head[:12]}: add it again with the new head"
            if reason:
                self.queue.set(pr, head, DROPPED, reason)
                say(f"#{pr} leaves the queue: {reason}")
                continue
            if info.get("isDraft"):
                self.queue.note(pr, head, "waits: a draft")
                continue
            state, names = required_state(self.github.check_runs(head), self._required)
            if state == "failed":
                self.queue.set(pr, head, FAILED, "required checks failed: " + ", ".join(names))
                say(f"#{pr} leaves the queue: required checks failed: {', '.join(names)}")
                continue
            if state == "waiting":
                self.queue.note(pr, head, "waits for required checks: " + ", ".join(names))
                continue
            ready.append(dict(entry, title=info.get("title", ""), url=info.get("url", "")))
        return ready

    def still_open(self, entries):
        """Those of `entries` that are still queued with the same head on GitHub."""
        queued = {(e["pr"], e["head"]) for e in self.queue.queued()}
        kept = []
        for entry in entries:
            if (entry["pr"], entry["head"]) not in queued:
                continue
            info = self.github.pull_request(entry["pr"])
            if info is None:
                say(f"#{entry['pr']}: GitHub did not give the pull request; it waits for a later batch")
                continue
            if info["state"] == "OPEN" and info["headRefOid"] == entry["head"]:
                kept.append(entry)
            else:
                reason = "merged or closed" if info["state"] != "OPEN" else (
                    f"its head is {info['headRefOid'][:12]}, not {entry['head'][:12]}: add it again with the new head")
                self.queue.set(entry["pr"], entry["head"], MERGED if info["state"] == "MERGED" else DROPPED, reason)
                say(f"#{entry['pr']} leaves the queue: {reason}")
        return kept

    def first_batch(self, ready, base):
        """Up to --max ready pull requests in order; one that changes a gate goes alone."""
        batch = []
        for entry in ready:
            if entry.get("conflictBase") == base:
                continue
            try:
                files = self.git.files(base, entry["head"])
            except Stop as error:
                self.queue.note(entry["pr"], entry["head"], "waits: its head cannot be read here")
                say(f"#{entry['pr']}: {error}; it waits")
                continue
            entry["files"] = files
            entry["gate"] = any(is_gate(f) or weakens_tests(self.git, base, entry["head"], f) for f in files)
            if entry["gate"]:
                return batch or [entry]
            batch.append(entry)
            if len(batch) == self.args.max:
                break
        return batch

    def settle(self, entries):
        """Builds, checks and merges `entries`, splitting them on a failure; False when none of them was checked."""
        entries = self.still_open(entries)
        if not entries:
            return False
        base = self.git.fetch([e["pr"] for e in entries])
        self.git.prepare(base, os.path.join(self.queue.directory, "checkout-made-by-merge-batch"))
        applied = []
        for entry in entries:
            if not self.git.squash(entry["head"], f"{entry.get('title') or 'Pull request'} (#{entry['pr']})"):
                if not applied:
                    # It conflicts with main itself: it waits until main or its head moves, and the others go on
                    self.queue.note(entry["pr"], entry["head"], f"waits: conflicts with main at {base[:12]}",
                                    conflictBase=base)
                    say(f"#{entry['pr']} conflicts with main; it waits until main or its head moves")
                    continue
                self.queue.note(entry["pr"], entry["head"],
                                "waits: conflicts with the pull requests before it in a batch")
                say(f"#{entry['pr']} conflicts with the pull requests before it; it waits for a later batch")
                break
            applied.append(entry)
        if not applied:
            return False
        commit = self.git("rev-parse", "HEAD", cwd=self.git.checkout).stdout.strip()
        batch_id = f"{time.strftime('%Y%m%d-%H%M%S')}-{commit[:8]}"
        prs = [e["pr"] for e in applied]
        say(f"batch {batch_id}: {', '.join(f'#{p}' for p in prs)} on main {base[:12]} -> {commit[:12]}")
        record = {"id": batch_id, "base": base, "commit": commit, "prs": prs,
                  "heads": [e["head"] for e in applied], "started": stamp()}
        outcome = self.check(applied, base, commit, batch_id, record)
        if outcome.get("selfMutation"):
            record["selfMutation"] = outcome["selfMutation"]
        record.update(ended=stamp(), result=outcome["result"], checks=outcome["names"],
                      regressions=outcome["regressions"], failed=outcome["failed"])
        if outcome["result"] == "passed" and applied[0].get("gate"):
            # Its own copies of the checks judged it: a person reads the change and merges it
            entry = applied[0]
            body = "\n".join([
                f"Checked alone by `scripts/merge-batch.py`: commit `{commit}`, this pull request squashed onto `main` "
                f"at `{base[:12]}`.", "", *[f"- {line}" for line in outcome["lines"]],
                *([] if outcome["lines"] else ["- no check besides CI was needed"]), "",
                "It changes files that decide whether a change passes (scripts/changed-gates.py), and its own copies of "
                "them ran these checks, so it is not merged by the queue: a person reviews those changes and merges it "
                f"with `scripts/merge-when-ready.py {entry['pr']} --head {entry['head']}`."])
            self.github.comment(entry["pr"], body)
            self.queue.set(entry["pr"], entry["head"], CHECKED, "checked alone; changes a gate: merged by a person",
                           batch=batch_id)
            say(f"#{entry['pr']} passed alone; it changes a gate, so a person merges it")
            self.log_batch(record)
            return True
        if outcome["result"] == "passed":
            merged = []
            try:
                self.merge(applied, base, commit, outcome, merged)
                main = self.git.fetch([])
                same = (self.git("rev-parse", f"{main}^{{tree}}").stdout.strip()
                        == self.git("rev-parse", f"{commit}^{{tree}}").stdout.strip())
                record["mainTree"] = "same as the batch" if same else "differs from the batch"
            finally:
                # Also when `run` stops during the merges: what reached main is recorded
                record["merged"] = merged
                if merged and len(merged) < len(applied):
                    record["unchecked"] = ("main holds " + ", ".join(f"#{p}" for p in merged) + " without "
                                           + ", ".join(f"#{p}" for p in prs if p not in merged)
                                           + ": no check ran on that code")
                    say(f"warning: {record['unchecked']}")
                self.log_batch(record)
            return True
        self.log_batch(record)
        if len(applied) == 1:
            entry = applied[0]
            body = (f"The checks of this pull request failed in `scripts/merge-batch.py` (batch `{commit[:12]}`, this "
                    f"pull request squashed onto `main` at `{base[:12]}`): {', '.join(outcome['failed'])}. "
                    f"It has left the merge queue; fix it, push, and add it again.")
            self.github.comment(entry["pr"], body)
            self.queue.set(entry["pr"], entry["head"], FAILED, "checks failed alone: " + ", ".join(outcome["failed"]),
                           batch=batch_id)
            say(f"#{entry['pr']} failed alone: {', '.join(outcome['failed'])}")
            return True
        half = len(applied) // 2
        say(f"batch {batch_id} failed ({', '.join(outcome['failed'])}): checking "
            f"{', '.join(f'#{p}' for p in prs[:half])}, then {', '.join(f'#{p}' for p in prs[half:])}")
        self.settle(applied[:half])
        self.settle(applied[half:])
        return True

    def check(self, applied, base, commit, batch_id, record):
        # `swift test` with every unit test on macOS (the job unit-tests, not required) runs on the batch commit too
        names, regressions, local_regressions = ["swift-test"], False, self.args.regressions == "local"
        self_mutation = None
        for entry in applied:
            own, needs = selection(base, entry["head"])
            names += [n for n in own if n not in names]
            regressions = regressions or needs
            files = entry.get("files") or self.git.files(base, entry["head"])
            local_regressions = local_regressions or any(f in REGRESSION_WORKFLOW for f in files)
        failed, lines, regressions_run = [], [], None
        branch = f"merge-batch/{batch_id}"
        if regressions and not local_regressions:
            regressions_run = self.start_regressions(branch, commit)
            record["regressionsRun"] = regressions_run
        try:
            label = "merge-batch " + " ".join(f"#{e['pr']}" for e in applied)
            if run([script("heavy-slot.py"), "acquire", label]).returncode != 0:
                raise Stop("no slot of scripts/heavy-slot.py was taken")
            try:
                # The regressions on this Mac go through run-checks.py too, which records commit and clean tree
                names_here = names + (["regressions"] if regressions and local_regressions else [])
                status = self.stream([os.path.join(self.git.checkout, "scripts", "run-checks.py"),
                                      "--base", base, *names_here])
                results = self.results(commit)
                unobserved = []
                for name in names_here:
                    result = results.get(name)
                    if result is None:
                        unobserved.append(name)
                        continue
                    lines.append(f"`{name}`: {result.get('result')}"
                                 + (f" ({result['line']})" if result.get("line") else ""))
                    if result.get("result") == "failed":
                        failed.append(name)
                    elif result.get("result") != "passed":
                        unobserved.append(name)
                if unobserved:
                    # Not a verdict on the pull requests: the tool did not record one
                    raise Stop(f"run-checks.py (exit {status}) recorded no clean result that passed or failed for "
                               f"{', '.join(unobserved)} on {commit[:12]}")
                if status != 0 and not failed:
                    raise Stop(f"run-checks.py exited {status} although every check passed")
                if "self-mutation" in names_here:
                    self_mutation = self.release_record(commit, base)
            finally:
                run([script("heavy-slot.py"), "release"])
            if regressions_run and failed:
                # The batch failed already: no need to wait for the regressions
                self.github.call("run", "cancel", str(regressions_run), "--repo", self.github.repo, check=False)
                lines.append("regressions on GitHub: cancelled after the failure above")
            elif regressions_run:
                verdict = self.watch(regressions_run, commit)
                url = f"https://github.com/{self.github.repo}/actions/runs/{regressions_run}"
                lines.append(f"regressions on GitHub: {'passed' if verdict == 'passed' else 'FAILED'} ({url})")
                if verdict != "passed":
                    failed.append("regressions")
        except Stop:
            if regressions_run:
                self.github.call("run", "cancel", str(regressions_run), "--repo", self.github.repo, check=False)
            raise
        finally:
            if regressions_run:
                self.git("push", "-q", "origin", "--delete", branch, check=False)
        return {"result": "failed" if failed else "passed", "names": names, "failed": failed, "lines": lines,
                "selfMutation": self_mutation,
                "regressions": "local" if regressions and local_regressions else (
                    "github" if regressions else "not needed")}

    def watch(self, run_id, commit):
        """passed, or failed when a job of the run failed after it started; anything else stops `run`."""
        report = os.path.join(self.queue.directory, f"watch-{run_id}.json")
        status = subprocess.run([script("watch-regressions.py"), str(run_id), "--head", commit, "--retry-unassigned",
                                 "--json", report], cwd=REPO_DIR).returncode
        if status == 0:
            return "passed"
        try:
            with open(report) as f:
                decisions = json.load(f).get("decisions") or []
        except (OSError, ValueError):
            decisions = []
        last = decisions[-1] if decisions else {}
        # A fixture or the build failed on a runner: the code of the batch, not GitHub
        if status == 1 and last.get("state") == "stop" and "after it started" in last.get("reason", "") \
                and " ended failure " in last.get("reason", ""):
            return "failed"
        url = f"https://github.com/{self.github.repo}/actions/runs/{run_id}"
        raise Stop(f"the regressions on GitHub ({url}) were not decided (exit {status}): {last.get('reason', '?')}")

    def stream(self, command):
        print(f"$ {' '.join(command)}", flush=True)
        return subprocess.run(command, cwd=self.git.checkout).returncode

    def release_record(self, commit, base):
        """The line of .build/checks/results.jsonl that run-checks.py wrote for the self-mutation of the batch commit
        (its result, the commit it compared with, the tests that killed each mutant), for batches.jsonl:
        scripts/release-readiness.py counts it for the pull requests of the batch once all of them are merged (#436)."""
        try:
            with open(os.path.join(self.git.checkout, ".build", "checks", "results.jsonl")) as f:
                texts = f.readlines()
        except OSError:
            say("warning: no .build/checks/results.jsonl in the checkout: batches.jsonl keeps no self-mutation")
            return None
        lines = []
        for text in texts:
            try:   # a line cut short by an earlier run that was stopped is skipped, not the whole file
                lines.append(json.loads(text))
            except ValueError:
                continue
        mine = [l for l in lines if isinstance(l, dict) and l.get("check") == "self-mutation" and l.get("head") == commit]
        if not mine:
            say(f"warning: results.jsonl has no self-mutation of {commit[:12]}: batches.jsonl keeps none")
            return None
        keep = ("result", "line", "since", "baseCommit", "dirty", "builtFromHead", "fallback", "killed", "survived",
                "started", "ended", "toolchain")
        return {k: mine[-1][k] for k in keep if k in mine[-1]}

    def results(self, commit):
        try:
            with open(os.path.join(self.git.checkout, ".build", "checks", "results.json")) as f:
                entries = json.load(f).get("results", [])
        except (OSError, ValueError):
            return {}
        # A result made while the checkout changed (`clean` false) is no evidence for the commit (run-checks.py)
        return {e["check"]: e for e in entries if e.get("commit") == commit and e.get("clean") is True}

    def start_regressions(self, branch, commit):
        self.git("push", "-q", "origin", f"{commit}:refs/heads/{branch}")
        self.github.call("workflow", "run", "regressions.yml", "--repo", self.github.repo, "--ref", branch)
        for _ in range(20):
            time.sleep(self.args.poll)
            runs = self.github.json("run", "list", "--repo", self.github.repo, "--workflow", "regressions.yml",
                                    "--branch", branch, "--event", "workflow_dispatch", "--limit", "5",
                                    "--json", "databaseId,headSha")
            found = [r["databaseId"] for r in runs or [] if r.get("headSha") == commit]
            if found:
                say(f"regressions on GitHub: run {found[0]}")
                return found[0]
        self.git("push", "-q", "origin", "--delete", branch, check=False)
        raise Stop(f"the run of regressions.yml on {branch} was not found")

    def merge(self, applied, base, commit, outcome, merged):
        """Merges `applied` in order, appending each merged one to `merged`."""
        for index, entry in enumerate(applied):
            if not self.queue.is_queued(entry["pr"], entry["head"]):
                say(f"#{entry['pr']} left the queue while its batch ran (removed or added again): not merged; "
                    "the rest of the batch stays queued")
                for rest in applied[index + 1:]:
                    self.queue.note(rest["pr"], rest["head"], f"waits: #{entry['pr']} of its batch was not merged")
                break
            others = [f"#{e['pr']}" for e in applied if e is not entry]
            body = "\n".join([
                f"Checked in a batch by `scripts/merge-batch.py`: commit `{commit}`, which is `main` at `{base[:12]}` "
                f"with " + ", ".join(f"#{e['pr']}" for e in applied) + " squashed onto it in that order"
                + (f" (this one together with {', '.join(others)})." if others else "."),
                "",
                *[f"- {line}" for line in outcome["lines"]],
                *([] if outcome["lines"] else ["- no check besides CI was needed"]),
                "",
                f"Merging with `scripts/merge-when-ready.py {entry['pr']} --head {entry['head']}`.",
            ])
            if not self.github.comment(entry["pr"], body):
                raise Stop(f"the comment on #{entry['pr']} could not be posted; nothing more is merged")
            status = subprocess.run([script("merge-when-ready.py"), str(entry["pr"]), "--head", entry["head"]],
                                    cwd=REPO_DIR).returncode
            if status != 0:
                self.queue.set(entry["pr"], entry["head"], FAILED,
                               f"merge-when-ready.py stopped (exit {status}) after its batch passed")
                say(f"#{entry['pr']} was not merged; the rest of the batch stays queued")
                for rest in applied[index + 1:]:
                    self.queue.note(rest["pr"], rest["head"], f"waits: #{entry['pr']} of its batch was not merged")
                break
            self.queue.set(entry["pr"], entry["head"], MERGED, f"merged after batch {commit[:12]}")
            merged.append(entry["pr"])
            say(f"#{entry['pr']} merged")
        return merged

    def once(self):
        ready = self.ready()
        if not ready:
            return False
        base = self.git.fetch([e["pr"] for e in ready])
        batch = self.first_batch(ready, base)
        return bool(batch) and self.settle(batch)


# Commands

def command_add(args, queue):
    if not SHA.fullmatch(args.head):
        print("merge-batch: --head must be a full SHA (git rev-parse HEAD after the push)", file=sys.stderr)
        return 2

    github = GitHub(args.gh)
    try:
        info = github.pull_request(args.pr)
    except Stop as error:
        info, why = None, str(error)
    else:
        why = "GitHub does not know it"
    if info is None:
        print(f"merge-batch: #{args.pr} cannot be read: {why}", file=sys.stderr)
        return 1
    if info.get("headRefOid") != args.head:
        # GitHub can lag behind a push for a few seconds; `run` drops it if the head still differs then
        print(f"merge-batch: warning: GitHub gives {info.get('headRefOid')} as the head of #{args.pr}, not {args.head}",
              file=sys.stderr)

    def change(entries):
        for entry in entries:
            if entry["pr"] == args.pr and entry["status"] == QUEUED:
                entry.update(status=DROPPED, note=f"added again with {args.head[:12]}", ended=stamp())
        entries.append({"pr": args.pr, "head": args.head, "added": stamp(), "status": QUEUED, "note": ""})
        return sum(1 for e in entries if e["status"] == QUEUED)
    position = queue.edit(change)
    print(f"#{args.pr} at {args.head[:12]} queued, place {position}")
    return 0


def command_remove(args, queue):
    def change(entries):
        found = [e for e in entries if e["pr"] == args.pr and e["status"] == QUEUED]
        for entry in found:
            entry.update(status=DROPPED, note="removed", ended=stamp())
        return found
    if not queue.edit(change):
        print(f"#{args.pr} is not queued")
        return 1
    print(f"#{args.pr} removed")
    return 0


def command_status(args, queue):
    entries = queue.read()
    batches = []
    try:
        with open(os.path.join(queue.directory, "batches.jsonl")) as f:
            batches = [json.loads(line) for line in f if line.strip()]
    except FileNotFoundError:
        pass
    if args.json:
        print(json.dumps({"entries": entries, "batches": batches[-10:]}, indent=1))
        return 0
    queued = [e for e in entries if e["status"] == QUEUED]
    print(f"queued: {len(queued)}")
    for entry in queued:
        print(f"  #{entry['pr']} {entry['head'][:12]} since {entry['added']} {entry.get('note', '')}")
    print("recently ended:")
    for entry in [e for e in entries if e["status"] != QUEUED][-10:]:
        print(f"  #{entry['pr']} {entry['status']} {entry.get('ended', '')} {entry.get('note', '')}")
    print("batches:")
    for batch in batches[-10:]:
        print(f"  {batch['id']} {' '.join(f'#{p}' for p in batch['prs'])}: {batch.get('result')}"
              + (f", merged {' '.join(f'#{p}' for p in batch.get('merged', []))}" if batch.get("merged") else "")
              + (f", failed {', '.join(batch['failed'])}" if batch.get("failed") else "")
              + (f", main's tree {batch['mainTree']}" if batch.get("mainTree") else ""))
    return 0


def command_run(args, queue):
    lock = open(os.path.join(queue.directory, "run.lock"), "a")
    try:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        print("merge-batch: another `run` holds the queue", file=sys.stderr)
        return 1
    git = Git(args.repo, args.checkout or os.path.join(queue.directory, "checkout"))
    runner = Runner(args, queue, GitHub(args.gh), git)
    while True:
        try:
            settled = runner.once()
        except Stop as error:
            say(f"stopped: {error}")
            return 1
        if args.once:
            return 0 if settled or not queue.queued() else 3
        if not settled:
            time.sleep(args.interval)


def parse_time(text):
    return datetime.datetime.fromisoformat(text.replace("Z", "+00:00")).astimezone(datetime.timezone.utc)


def command_rate(args, queue):
    until = parse_time(args.until) if args.until else now()
    since = parse_time(args.since) if args.since else until - datetime.timedelta(hours=24)
    hours = (until - since).total_seconds() / 3600
    if hours <= 0:
        print("merge-batch: --since must be before --until", file=sys.stderr)
        return 2
    github = GitHub(args.gh)
    merged = github.json("pr", "list", "--repo", github.repo, "--state", "merged", "--base", "main", "--limit", "1000",
                         "--search", f"merged:{since.strftime('%Y-%m-%dT%H:%M:%SZ')}..{until.strftime('%Y-%m-%dT%H:%M:%SZ')}",
                         "--json", "number,mergedAt")
    merged = [m for m in merged or [] if since <= parse_time(m["mergedAt"]) < until]
    print(f"{since:%Y-%m-%d %H:%M}Z to {until:%Y-%m-%d %H:%M}Z ({hours:.1f} h): {len(merged)} pull requests merged, "
          f"{len(merged) / hours:.2f} per hour")
    try:
        with open(os.path.join(queue.directory, "batches.jsonl")) as f:
            batches = [json.loads(line) for line in f if line.strip()]
    except FileNotFoundError:
        batches = []
    batches = [b for b in batches if b.get("ended") and since <= parse_time(b["ended"]) < until]
    through = sum(len(b.get("merged", [])) for b in batches)
    print(f"through merge-batch: {len(batches)} batches, {through} pull requests merged"
          + (f", {sum(len(b['prs']) for b in batches) / len(batches):.1f} pull requests per batch" if batches else ""))
    return 0


def main():
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--gh", default=os.environ.get("MERGE_BATCH_GH", "gh"), help=argparse.SUPPRESS)
    parser.add_argument("--dir", default=STATE_DIR, help="the queue's directory (default XCMUTATE_MERGE_BATCH_DIR)")
    commands = parser.add_subparsers(dest="command", required=True)
    add = commands.add_parser("add", help="queue a pull request at a head")
    add.add_argument("pr", type=int)
    add.add_argument("--head", required=True, help="the full SHA to merge (git rev-parse HEAD after the push)")
    remove = commands.add_parser("remove", help="take a pull request out of the queue")
    remove.add_argument("pr", type=int)
    status = commands.add_parser("status", help="the queue and the last batches")
    status.add_argument("--json", action="store_true")
    runner = commands.add_parser("run", help="build, check and merge batches")
    runner.add_argument("--max", type=int, default=4, help="pull requests in a batch, at most (default 4)")
    runner.add_argument("--once", action="store_true", help="settle one batch, or none, and exit")
    runner.add_argument("--interval", type=float, default=300, help="seconds between looks at an idle queue")
    runner.add_argument("--regressions", choices=["github", "local"], default="github",
                        help="where the regressions run (default github; local: verify-regressions.sh in the slot)")
    runner.add_argument("--checkout", help="the worktree the batches are built in (default <dir>/checkout)")
    runner.add_argument("--repo", default=REPO_DIR, help=argparse.SUPPRESS)
    runner.add_argument("--poll", type=float, default=15, help=argparse.SUPPRESS)
    rate = commands.add_parser("rate", help="pull requests merged per hour in a window")
    rate.add_argument("--since", help="the start, ISO 8601 (default 24 hours before --until)")
    rate.add_argument("--until", help="the end, ISO 8601 (default now)")
    args = parser.parse_args()
    if args.command == "run" and args.max < 1:
        parser.error("--max must be at least 1")
    queue = Queue(args.dir)
    return {"add": command_add, "remove": command_remove, "status": command_status, "run": command_run,
            "rate": command_rate}[args.command](args, queue)


if __name__ == "__main__":
    sys.exit(main())
