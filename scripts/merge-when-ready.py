#!/usr/bin/python3
"""Waits until a pull request's required checks have passed, then squash-merges it and deletes its branch.

    scripts/merge-when-ready.py <PR> --head <SHA>        # polls every five minutes; run it in the background
    scripts/merge-when-ready.py <PR> --head <SHA> --once # looks once: exit 0 merged, 1 stopped, 3 still waiting

--head is the full SHA of the commit that the decision to merge was made for: the pushed head of the pull request
after its checks and, when they were needed, its regressions passed (`git rev-parse HEAD` after the push). Only that
commit is merged. The script compares it with the head of the pull request when it starts, at every poll and after a
refused merge, and the merge names it (`--match-head-commit`), so a commit pushed in between is never merged: when the
head is another commit, the script stops with both SHAs. Whoever started it then looks at what the push changed (a
change to what decides a verdict needs the regressions again, CONTRIBUTING.md, "From a branch to `main`", step 5) and
starts it again with the new head. A commit merged into the base branch meanwhile does not change the head and does
not stop it.

Started right after `git push`, GitHub can still report the previous head of the pull request for a few seconds. When
the head it reports is an ancestor of the --head commit (GitHub's compare of the two says --head is ahead), or when the
pull request's branch on GitHub already points at --head (a force-push after a rebase, which the pull request has not
caught up with yet), the script reads the pull request again every 10 seconds for up to --head-wait seconds (default
120) before it stops; it merges only once the head is the --head commit. Any other head (a push that --head does not
contain, or --head not pushed yet) still stops it at once.

The required checks are those of the branch protection of the pull request's base branch (when they cannot be read,
the checks that `gh pr checks --required` reports), on that commit.

- A required job that was cancelled because no runner took it ("The job was not acquired by Runner") never ran: it is
  run again (`gh run rerun --job`), once per job, as soon as its workflow run has ended. Such a job that is not
  required is left as it is: running it again starts a new attempt of its workflow run, and while that attempt waits,
  the commit's check runs can leave out jobs of the run, required ones among them, so GitHub refuses the merge.
- After it ran a job again, the script does not merge until that workflow run has ended.
- A job that is not required and was cancelled before it started (no runner and no step) in a workflow run started
  by hand (`workflow_dispatch`, such as a run of the regressions on GitHub that waited for a macOS runner and was
  cancelled) does not stop the script: it tested nothing, such a run is not one of the pull request's checks, and
  whatever the merge needs from it has to have passed before the script is started (see below). The script says so
  once in its log and, just before the merge, in a comment on the pull request; when that comment cannot be posted,
  nothing is merged. A job cancelled after it started (by hand, or at its `timeout-minutes`, which GitHub reports as a
  cancellation) still stops it, and so does a cancelled required job.
- --ignore-check NAME@JOB (it can be given more than once) names a check that is not required and the id of one job
  of it, in a workflow run started by hand, that the person who starts the script has decided not to look at because
  the same check passed in another way on the --head commit (such as all the regressions run locally while the GitHub
  run of the regressions failed for want of a runner; the job id is the one that the script's stop message gives). A
  failure or cancellation of that job does not stop the script: it is said in the log and in a comment on the pull
  request just before the merge. Any other job of the check (another dispatch on the same commit, or a new attempt of the
  same run, whose jobs may really have run) still stops it. It never covers a check of a run that a
  push or the pull request started (the CI of the pull request, macOS `unit-tests` among them), and a required check
  cannot be named: naming one stops the script.
- When what started a workflow run, or a job, cannot be read for a GitHub error, the check waits for the next poll, at
  most 3 times in a row; then, or at once when GitHub does not know the run or the job (HTTP 404 or 422), the check
  counts as one that cannot be passed over. Only a cancelled check, or one named with --ignore-check, is read so.
- A cancelled check run is passed over when a newer run of the same name that was not cancelled replaced it (a new
  event on the same commit); a newer cancelled one does not hide it.
- A check that failed, timed out or was cancelled for another reason stops the script with the check's name and link,
  whether it is required or not (a failing macOS `unit-tests` stops it too). So do a conflict with the base branch,
  a draft, a closed pull request, and a refused merge. A merge refused with "the base branch policy prohibits the
  merge" while the required checks look passed is looked at again at the next poll, at most 3 times in a row (the
  check runs can lag behind what the policy sees); a refusal for another unmet rule, such as a missing review, does
  not clear, so the script then stops. With --once such a refusal stops it at once.
- A merge refused with "Base branch was modified" (another pull request was merged a moment before, and GitHub has
  not yet worked out the mergeability and the checks against the new base) is looked at again at the next poll, at
  most 3 times in a row, before the script stops. With --once such a refusal stops it at once (a caller that loops on
  --once would otherwise never stop); the message says to run it again in a minute.
- Checks that are not required are not waited for: once the required ones have passed, the merge does not wait for one
  that is still queued or running (such as a macOS job waiting for a runner). Anything else the merge needs, such as a
  run of the regressions, has to have passed before the script is started.
- It never uses `--admin`, never edits the pull request (its only write besides the merge is the comment that lists
  the checks that did not pass and did not stop it), and stops after --max-hours (default 24).

Polling: one poll makes three or four API calls. A failed or cancelled check that is not required adds, once per
workflow run, a read of what started the run, and for a cancelled job of a run started by hand, once per job, a read
of the job. Keep the interval at five minutes (GitHub allows 5,000 calls an hour
for an account, shared by everything that uses it).

Exit status: 0 merged (or merged already at the --head commit), 1 stopped (the message says why), 2 usage, 3 still waiting (--once only).
"""

import argparse
import json
import os
import re
import subprocess
import sys
import time
import urllib.parse

NOT_ACQUIRED = "not acquired by Runner"
POLICY_REFUSAL = "base branch policy prohibits the merge"
POLICY_RETRIES = 3
BASE_MODIFIED = "Base branch was modified"
BASE_MODIFIED_RETRIES = 3
FAILED = {"failure", "timed_out", "cancelled", "action_required", "startup_failure", "stale"}
PASSED = {"success", "neutral", "skipped"}


READ_RETRIES = 3


class Unknown(Exception):
    """What started a workflow run, or a job, could not be read: looked at again at the next poll."""


class Stop(Exception):
    """Something that a person has to look at: the script stops with this message."""


class GitHub:
    def __init__(self, gh, repo):
        self.gh = gh
        self.repo = repo

    def run(self, *arguments, check=True):
        # Run outside any clone: `gh pr merge --delete-branch` in a worktree would try to switch the local branch
        result = subprocess.run([self.gh, *arguments], capture_output=True, text=True, cwd="/")
        if check and result.returncode != 0:
            raise RuntimeError(f"gh {' '.join(arguments)}: {(result.stderr or result.stdout).strip()}")
        return result

    def json(self, *arguments):
        return json.loads(self.run(*arguments).stdout or "null")

    def api(self, path):
        return self.json("api", "-H", "Accept: application/vnd.github+json", path)


def required_checks(github, number, base):
    """The names of the required checks, from the branch protection; None when it cannot be read."""
    result = github.run("api", f"repos/{github.repo}/branches/{base}/protection/required_status_checks", check=False)
    if result.returncode != 0:
        return None
    data = json.loads(result.stdout)
    names = {check["context"] for check in data.get("checks") or []} | set(data.get("contexts") or [])
    return sorted(names) or None


def check_runs(github, sha):
    """The latest check run of each check of the commit."""
    runs = []
    page = 1
    while True:
        data = github.api(f"repos/{github.repo}/commits/{sha}/check-runs?per_page=100&page={page}")
        runs += data.get("check_runs") or []
        if len(runs) >= data.get("total_count", 0) or not data.get("check_runs"):
            return runs
        page += 1


def not_acquired(github, run):
    """Whether the check run was cancelled because no runner took its job."""
    text = " ".join(str((run.get("output") or {}).get(key) or "") for key in ("title", "summary", "text"))
    if NOT_ACQUIRED in text:
        return True
    if not (run.get("output") or {}).get("annotations_count"):
        return False
    annotations = github.api(f"repos/{github.repo}/check-runs/{run['id']}/annotations") or []
    return any(NOT_ACQUIRED in (annotation.get("message") or "") for annotation in annotations)


def job_ids(run):
    """The workflow run and job of a check run of GitHub Actions, from its link; None for other apps."""
    match = re.search(r"/actions/runs/(\d+)/job/(\d+)", run.get("details_url") or "")
    return (match.group(1), match.group(2)) if match else None


HEAD_SHA = re.compile(r"[0-9a-f]{40}([0-9a-f]{24})?")


class Watcher:
    def __init__(self, github, number, head, once=False, head_wait=120, head_poll=10, ignore=()):
        self.github = github
        self.number = number
        self.head = head        # the commit that the decision to merge was made for: no other is merged
        self.once = once
        self.head_wait = head_wait  # seconds to wait for a push of --head to reach the pull request
        self.head_poll = head_poll  # seconds between two looks while waiting for it
        self.ancestors = {}     # head of the pull request -> whether it is an ancestor of --head
        self.waited = set()     # heads of the pull request that a push of --head was waited for
        self.rerun = set()      # job ids already run again
        self.rerun_runs = set() # workflow runs in which a job was run again: no merge until they have ended
        self.skipped = set()    # job ids not run again because they are not required
        self.refusals = 0       # merges refused by the branch policy in a row
        self.base_moves = 0     # merges refused because the base branch had just moved, in a row
        self.last_line = None
        self.ignore = set(ignore)   # (check, job id) that the person chose not to look at: not required ones
        self.ignored = {}       # job or check run id -> (name, a line about a check that did not stop the merge)
        self.events = {}        # workflow run -> the event that started it
        self.unstarted = {}     # job id -> whether it was cancelled before a runner took it
        self.read_errors = {}   # API path -> polls in a row in which reading it failed for a GitHub error
        self.failed_now = {}    # API path -> the error of reading it in this poll: not read again in the same poll
        self.posted = set()     # keys of self.ignored already said in a comment on the pull request

    def say(self, line):
        if line != self.last_line:
            print(f"{time.strftime('%H:%M')} {line}", flush=True)
            self.last_line = line

    def check_head(self, head):
        """Stops when the pull request's head is not the commit that the decision to merge was made for."""
        if head != self.head and head in self.waited:
            raise Stop(f"#{self.number}: its head is still {head}, not {self.head}, the commit given with --head, "
                       f"after waiting {self.head_wait:g} seconds for the push; nothing is merged.\n  Look whether the "
                       f"push of {self.head[:12]} went through (`git ls-remote origin`), then start the script again.")
        if head != self.head:
            raise Stop(f"#{self.number}: its head is {head}, not {self.head}, the commit given with --head; nothing "
                       f"is merged.\n  If {self.head[:12]} is not pushed yet, push it and start the script again. If "
                       f"{head[:12]} was pushed after the decision to merge, look at what it changed (`git diff "
                       f"{self.head[:12]} {head[:12]}`; a change to what decides a verdict needs the regressions again), "
                       f"then start the script again with --head {head}.")

    def view(self):
        return self.github.json("pr", "view", str(self.number), "--repo", self.github.repo, "--json",
                                "state,isDraft,mergeable,headRefOid,baseRefName,url,headRefName,headRepository,"
                                "headRepositoryOwner")

    def api_or_none(self, path):
        """The answer of the API, or None when GitHub says it does not know the thing (HTTP 404 or 422); any other
        failure, such as a 5xx or the rate limit, raises RuntimeError so that the poll is tried again."""
        result = self.github.run("api", "-H", "Accept: application/vnd.github+json", path, check=False)
        if result.returncode == 0:
            return json.loads(result.stdout or "null")
        message = (result.stderr or result.stdout).strip()
        if re.search(r"HTTP (404|422)", message):
            return None
        raise RuntimeError(f"gh api {path}: {message}")

    def is_ancestor(self, head):
        """Whether `head` is an ancestor of the --head commit, by GitHub's compare (unknown commits are not)."""
        if head not in self.ancestors:
            data = self.api_or_none(f"repos/{self.github.repo}/compare/{head}...{self.head}?per_page=1")
            self.ancestors[head] = (data or {}).get("status") == "ahead"
        return self.ancestors[head]

    def branch_head(self, pr):
        """The commit that the pull request's branch points at on GitHub; None when it cannot be found."""
        owner = (pr.get("headRepositoryOwner") or {}).get("login")
        name = (pr.get("headRepository") or {}).get("name")
        repo = f"{owner}/{name}" if owner and name else self.github.repo
        if not pr.get("headRefName"):
            return None
        data = self.api_or_none(f"repos/{repo}/git/ref/heads/{urllib.parse.quote(pr['headRefName'], safe='/')}")
        return ((data or {}).get("object") or {}).get("sha") if isinstance(data, dict) else None

    def push_pending(self, pr):
        """Whether the pull request's head is an older commit that a push of --head is replacing: an ancestor of
        --head, or any commit while the branch on GitHub already points at --head (a force-push after a rebase)."""
        return self.is_ancestor(pr["headRefOid"]) or self.branch_head(pr) == self.head

    def wait_for_push(self, pr):
        """Right after a push GitHub can still report the previous head: while a push of --head is on its way to
        the pull request, reads it again for up to --head-wait seconds. Returns the last view of it."""
        deadline = time.monotonic() + self.head_wait
        while (pr["state"] == "OPEN" and pr["headRefOid"] != self.head and time.monotonic() < deadline
               and self.push_pending(pr)):
            self.waited.add(pr["headRefOid"])
            self.say(f"#{self.number}: its head is still {pr['headRefOid'][:12]}, not {self.head[:12]}; waiting for "
                     "the push to reach the pull request")
            time.sleep(self.head_poll)
            pr = self.view()
        return pr

    def poll(self):
        """One look. Returns True when merged; raises Stop; returns False to wait."""
        self.failed_now = {}
        pr = self.wait_for_push(self.view())
        if pr["state"] == "MERGED":
            if pr["headRefOid"] != self.head:
                raise Stop(f"#{self.number} was merged by someone else at {pr['headRefOid']}, not at {self.head}, the "
                           "commit given with --head: look at what the merged commit changed.")
            self.say(f"#{self.number} is merged.")
            return True
        if pr["state"] != "OPEN":
            raise Stop(f"#{self.number} is {pr['state'].lower()}.")
        if pr["isDraft"]:
            raise Stop(f"#{self.number} is a draft: mark it ready for review first.")
        self.check_head(pr["headRefOid"])
        if pr["mergeable"] == "CONFLICTING":
            raise Stop(f"#{self.number} conflicts with {pr['baseRefName']}: rebase it on origin/{pr['baseRefName']}, "
                       "run its checks again and push.")
        sha = pr["headRefOid"]
        required = required_checks(self.github, self.number, pr["baseRefName"])
        if required is None:
            listed = self.github.run("pr", "checks", str(self.number), "--repo", self.github.repo, "--required",
                                     "--json", "name", check=False)
            try:
                required = sorted({check["name"] for check in json.loads(listed.stdout or "[]")})
            except json.JSONDecodeError:
                required = []
            if not required:
                raise Stop(f"#{self.number}: no required checks found (neither in the branch protection of "
                           f"{pr['baseRefName']} nor in `gh pr checks --required`).")

        # The newest attempt of each check of each check suite: jobs of two workflows may have the same name
        latest = {}
        for run in check_runs(self.github, sha):
            key = ((run.get("check_suite") or {}).get("id"), run["name"])
            if key not in latest or run["id"] > latest[key]["id"]:
                latest[key] = run
        names = {name for _, name in latest}
        named_required = sorted({name for name, _ in self.ignore} & set(required))
        if named_required:
            raise Stop(f"#{self.number}: --ignore-check names a required check ({', '.join(named_required)}); a "
                       "required check is never ignored.")
        waiting = []
        for (_, name), run in sorted(latest.items(), key=lambda item: (item[0][1], item[1]["id"])):
            if run["status"] != "completed":
                if name in required:
                    waiting.append(f"{name} {run['status'].replace('_', ' ')}")
                continue
            conclusion = run["conclusion"] or ""
            if conclusion in PASSED:
                continue
            if conclusion in ("cancelled", "failure") and not_acquired(self.github, run):
                if name in required:
                    self.rerun_job(name, run)
                    waiting.append(f"{name} waiting for a runner")
                else:
                    self.skip_job(name, run)
                continue
            if conclusion == "cancelled" and any(other["name"] == name and other["id"] > run["id"]
                                                 and other.get("conclusion") != "cancelled"
                                                 for other in latest.values()):
                continue    # a newer run of the same check (a new event on the same commit) replaced it
            try:
                # The cheap tests first: only a cancelled job or a named one is read from GitHub
                if conclusion in FAILED and name not in required and (
                        self.named(name, run) or conclusion == "cancelled") and self.started_by_hand(run) and (
                        self.named(name, run) or self.never_started(run)):
                    self.ignore_run(name, conclusion, run)
                    continue
            except Unknown as error:
                waiting.append(f"{name} ({error}; read again at the next poll)")
                continue
            if conclusion in FAILED:
                given = (" (named with --ignore-check, but not in a run that is known to be started by hand)"
                         if self.named(name, run) else
                         " (--ignore-check covers only the job it names, and only in a run started by hand)"
                         if any(name == ignored for ignored, _ in self.ignore) else "")
                raise Stop(f"#{self.number}: {name} ended with {conclusion} on {sha[:8]}{given}: {run.get('html_url') or ''}"
                           f"\n  read it with `gh run view --job {(job_ids(run) or ('', run['id']))[1]} --log-failed`, "
                           "fix it, review and push.")
        waiting += [f"{name} not started" for name in required if name not in names]
        if not waiting:
            waiting += self.unfinished_reruns()
        if waiting:
            self.refusals = 0
            self.base_moves = 0
            self.say(f"#{self.number} {sha[:8]}: waiting for " + ", ".join(waiting))
            return False

        self.say(f"#{self.number} {sha[:8]}: {', '.join(required)} passed; merging")
        self.comment_ignored(sha)
        merged = self.github.run("pr", "merge", str(self.number), "--repo", self.github.repo, "--squash",
                                 "--delete-branch", "--match-head-commit", sha, check=False)
        if merged.returncode != 0:
            now = self.github.json("pr", "view", str(self.number), "--repo", self.github.repo, "--json", "headRefOid")
            self.check_head(now["headRefOid"])
            message = (merged.stderr or merged.stdout).strip()
            if POLICY_REFUSAL in message:
                # The check runs that GitHub reported can lag behind the ones its branch policy sees (a new attempt
                # of a workflow run hides jobs of the run while it waits): look again at the next poll
                self.refusals += 1
                if not self.once and self.refusals <= POLICY_RETRIES:
                    print(f"{time.strftime('%H:%M')} #{self.number}: the merge was refused by the base branch policy "
                          f"({self.refusals} of {POLICY_RETRIES}); looking at the checks again", flush=True)
                    self.last_line = None
                    return False
            if BASE_MODIFIED in message:
                # Another pull request was merged into the base branch a moment before: GitHub needs a little time
                # to work out the mergeability against the new base, so the next poll looks at everything again
                self.base_moves += 1
                if self.once:
                    raise Stop(f"#{self.number}: gh pr merge refused: {message}\n  {pr['baseRefName']} was modified "
                               "while merging; run the script again in a minute.")
                if self.base_moves <= BASE_MODIFIED_RETRIES:
                    print(f"{time.strftime('%H:%M')} #{self.number}: {pr['baseRefName']} was modified while merging "
                          f"({self.base_moves} of {BASE_MODIFIED_RETRIES}); looking again", flush=True)
                    self.last_line = None
                    return False
            raise Stop(f"#{self.number}: gh pr merge refused: {message}")
        print(f"{time.strftime('%H:%M')} #{self.number} merged ({pr['url']}).", flush=True)
        return True

    def read_once(self, cache, key, path, what):
        """The answer of the API for `path`, read once into `cache`; None when GitHub does not know it. A GitHub error
        raises Unknown, so that the check waits for the next poll; after READ_RETRIES of them in a row it is None."""
        if key not in cache:
            if path in self.failed_now:     # failed already in this poll: one failure per poll counts
                raise Unknown(f"could not read {what}: {self.failed_now[path]}")
            try:
                cache[key] = self.api_or_none(path)
            except (RuntimeError, json.JSONDecodeError) as error:
                self.failed_now[path] = error
                self.read_errors[path] = self.read_errors.get(path, 0) + 1
                if self.read_errors[path] <= READ_RETRIES:
                    raise Unknown(f"could not read {what}: {error}")
                self.say(f"#{self.number}: could not read {what} in {self.read_errors[path]} polls in a row ({error})")
                cache[key] = None
        return cache[key]

    def started_by_hand(self, run):
        """Whether the check run is a job of a workflow run started by hand (workflow_dispatch)."""
        ids = job_ids(run)
        if ids is None:
            return False
        data = self.read_once(self.events, ids[0], f"repos/{self.github.repo}/actions/runs/{ids[0]}",
                              f"what started run {ids[0]}")
        return isinstance(data, dict) and data.get("event") == "workflow_dispatch"

    def never_started(self, run):
        """Whether the job of the check run was cancelled before a runner took it: it has no runner and no step (a job
        that ran until its timeout-minutes is reported as cancelled too, but it ran on a runner)."""
        ids = job_ids(run)
        if ids is None:
            return False
        # A job that has ended does not change: read once
        job = self.read_once(self.unstarted, ids[1], f"repos/{self.github.repo}/actions/jobs/{ids[1]}", f"job {ids[1]}")
        return isinstance(job, dict) and not job.get("steps") and not job.get("runner_name")

    def named(self, name, run):
        """Whether --ignore-check names this job of the check."""
        return (name, str((job_ids(run) or (None, run["id"]))[1])) in self.ignore

    def ignore_run(self, name, conclusion, run):
        key = (job_ids(run) or (None, run["id"]))[1]
        if key in self.ignored:
            return
        why = ("given with --ignore-check" if self.named(name, run)
               else "not required, cancelled before it started, in a workflow run started by hand")
        line = f"{name} ended with {conclusion} ({why})" + (f": {run['html_url']}" if run.get("html_url") else "")
        self.ignored[key] = (name, line)
        print(f"{time.strftime('%H:%M')} #{self.number}: {line}; it does not stop the merge", flush=True)

    def comment_ignored(self, sha):
        """Just before the merge, says on the pull request which checks that are not required had not passed and did not
        stop it: those given with --ignore-check and the jobs of runs started by hand that were cancelled before they
        started. The comment is their record: when it cannot be posted, nothing is merged."""
        new = [key for key in self.ignored if key not in self.posted]   # a later poll can pass over more jobs
        lines = [self.ignored[key][1] for key in new]
        if not lines:
            return
        body = (f"merge-when-ready.py is merging this pull request at {sha}. It did not stop on these checks, which are "
                "not required (each says why):\n\n" + "\n".join(f"- {line}" for line in lines))
        result = self.github.run("pr", "comment", str(self.number), "--repo", self.github.repo, "--body", body,
                                 check=False)
        if result.returncode != 0:
            raise Stop(f"#{self.number}: could not comment on the checks that did not stop the merge "
                       f"({(result.stderr or result.stdout).strip()}); nothing is merged, since the comment is their "
                       "record. Run the script again.")
        self.posted.update(new)

    def rerun_job(self, name, run):
        ids = job_ids(run)
        if ids is None or ids[1] in self.rerun:
            return
        workflow_run, job = ids
        status = self.github.json("run", "view", workflow_run, "--repo", self.github.repo, "--json", "status")
        if status.get("status") != "completed":
            self.say(f"#{self.number}: {name} got no runner; it is run again when run {workflow_run} has ended")
            return
        result = self.github.run("run", "rerun", "--job", job, "--repo", self.github.repo, check=False)
        if result.returncode == 0:
            self.rerun.add(job)
            self.rerun_runs.add(workflow_run)
            print(f"{time.strftime('%H:%M')} #{self.number}: {name} got no runner (job {job}); running it again",
                  flush=True)
        else:
            self.say(f"#{self.number}: gh run rerun --job {job} failed: {(result.stderr or result.stdout).strip()}")

    def skip_job(self, name, run):
        ids = job_ids(run)
        key = ids[1] if ids else run["id"]
        if key in self.skipped:
            return
        self.skipped.add(key)
        print(f"{time.strftime('%H:%M')} #{self.number}: {name} got no runner; it is not required, so it is not run "
              "again (a new attempt of its workflow run would hide required checks until it ends)", flush=True)

    def unfinished_reruns(self):
        """The workflow runs in which a job was run again and that have not ended yet."""
        waiting = []
        for workflow_run in sorted(self.rerun_runs):
            status = self.github.json("run", "view", workflow_run, "--repo", self.github.repo, "--json", "status")
            if status.get("status") == "completed":
                self.rerun_runs.discard(workflow_run)
            else:
                waiting.append(f"run {workflow_run}, in which a job was run again")
        return waiting


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("pr", type=int, help="the pull request's number")
    parser.add_argument("--head", required=True, metavar="SHA",
                        help="the full SHA of the commit to merge: the head that the checks and the decision were for")
    parser.add_argument("--repo", help="owner/name (default: the repository of the current directory)")
    parser.add_argument("--interval", type=float, default=300, help="seconds between polls (default 300)")
    parser.add_argument("--max-hours", type=float, default=24, help="stop after this many hours (default 24)")
    parser.add_argument("--once", action="store_true", help="look once; exit 3 when it has to wait")
    parser.add_argument("--head-wait", type=float, default=120, metavar="SECONDS",
                        help="how long to wait for a push of --head to reach the pull request while its head is an "
                             "ancestor of --head (default 120)")
    parser.add_argument("--ignore-check", action="append", default=[], metavar="NAME@JOB",
                        help="a check that is not required and the id of its job, in a run started by hand, that "
                             "failed while the check passed in another way on --head (such as the regressions run "
                             "locally): that job does not stop the merge; said in the log and in a comment on the pull "
                             "request; may be given more than once")
    parser.add_argument("--head-poll", type=float, default=10, help=argparse.SUPPRESS)
    parser.add_argument("--gh", default=os.environ.get("MERGE_WHEN_READY_GH", "gh"), help=argparse.SUPPRESS)
    options = parser.parse_args()
    options.head = options.head.lower()
    if not HEAD_SHA.fullmatch(options.head):
        parser.error(f"--head {options.head}: give the full SHA of the commit (`git rev-parse HEAD`)")
    if options.interval < 60 and options.gh == "gh":
        parser.error("--interval below 60 seconds spends GitHub's API limit; keep it at 300")
    if options.head_poll < 5 and options.gh == "gh":
        parser.error("--head-poll below 5 seconds spends GitHub's API limit")
    ignore = set()
    for given in options.ignore_check:
        name, _, job = given.rpartition("@")
        if not name or not job.isdigit():
            parser.error(f"--ignore-check {given}: give NAME@JOB, the check's name and the id of its job that is not "
                         "looked at (the number after /job/ in its link, which the stop message gives)")
        ignore.add((name, job))
    if options.head_wait < 0:
        parser.error("--head-wait must not be negative")

    try:
        repo = options.repo or subprocess.run(
            [options.gh, "repo", "view", "--json", "nameWithOwner", "-q", ".nameWithOwner"],
            capture_output=True, text=True, check=True).stdout.strip()
    except (subprocess.CalledProcessError, OSError) as error:
        print(f"merge-when-ready: cannot tell the repository ({error}); give --repo owner/name", file=sys.stderr)
        return 2
    watcher = Watcher(GitHub(options.gh, repo), options.pr, options.head, once=options.once,
                      head_wait=options.head_wait, head_poll=options.head_poll, ignore=ignore)
    deadline = time.time() + options.max_hours * 3600
    errors = 0
    while True:
        try:
            if watcher.poll():
                return 0
            errors = 0
        except Stop as stop:
            print(f"{time.strftime('%H:%M')} stopped: {stop}", file=sys.stderr, flush=True)
            return 1
        except (RuntimeError, json.JSONDecodeError, KeyError, TypeError, OSError) as error:
            # A network error or an API hiccup: try again at the next poll, but not forever
            errors += 1
            print(f"{time.strftime('%H:%M')} could not read #{options.pr}: {error}", file=sys.stderr, flush=True)
            if options.once:
                return 1
            if errors >= 5:
                print(f"{time.strftime('%H:%M')} stopped: five polls in a row failed.", file=sys.stderr, flush=True)
                return 1
        if options.once:
            return 3
        if time.time() + options.interval > deadline:
            print(f"{time.strftime('%H:%M')} stopped: still waiting after {options.max_hours:g} hours.",
                  file=sys.stderr, flush=True)
            return 1
        time.sleep(options.interval)


if __name__ == "__main__":
    sys.exit(main())
