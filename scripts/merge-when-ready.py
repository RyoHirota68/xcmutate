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

The required checks are those of the branch protection of the pull request's base branch (when they cannot be read,
the checks that `gh pr checks --required` reports), on that commit.

- A required job that was cancelled because no runner took it ("The job was not acquired by Runner") never ran: it is
  run again (`gh run rerun --job`), once per job, as soon as its workflow run has ended. Such a job that is not
  required is left as it is: running it again starts a new attempt of its workflow run, and while that attempt waits,
  the commit's check runs can leave out jobs of the run, required ones among them, so GitHub refuses the merge.
- After it ran a job again, the script does not merge until that workflow run has ended.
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
- It never uses `--admin`, never edits the pull request, and stops after --max-hours (default 24).

Polling: one poll makes three or four API calls. Keep the interval at five minutes (GitHub allows 5,000 calls an hour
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

NOT_ACQUIRED = "not acquired by Runner"
POLICY_REFUSAL = "base branch policy prohibits the merge"
POLICY_RETRIES = 3
BASE_MODIFIED = "Base branch was modified"
BASE_MODIFIED_RETRIES = 3
FAILED = {"failure", "timed_out", "cancelled", "action_required", "startup_failure", "stale"}
PASSED = {"success", "neutral", "skipped"}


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
    def __init__(self, github, number, head, once=False):
        self.github = github
        self.number = number
        self.head = head        # the commit that the decision to merge was made for: no other is merged
        self.once = once
        self.rerun = set()      # job ids already run again
        self.rerun_runs = set() # workflow runs in which a job was run again: no merge until they have ended
        self.skipped = set()    # job ids not run again because they are not required
        self.refusals = 0       # merges refused by the branch policy in a row
        self.base_moves = 0     # merges refused because the base branch had just moved, in a row
        self.last_line = None

    def say(self, line):
        if line != self.last_line:
            print(f"{time.strftime('%H:%M')} {line}", flush=True)
            self.last_line = line

    def check_head(self, head):
        """Stops when the pull request's head is not the commit that the decision to merge was made for."""
        if head != self.head:
            raise Stop(f"#{self.number}: its head is {head}, not {self.head}, the commit given with --head; nothing "
                       f"is merged.\n  If {self.head[:12]} is not pushed yet, push it and start the script again. If "
                       f"{head[:12]} was pushed after the decision to merge, look at what it changed (`git diff "
                       f"{self.head[:12]} {head[:12]}`; a change to what decides a verdict needs the regressions again), "
                       f"then start the script again with --head {head}.")

    def poll(self):
        """One look. Returns True when merged; raises Stop; returns False to wait."""
        pr = self.github.json("pr", "view", str(self.number), "--repo", self.github.repo, "--json",
                              "state,isDraft,mergeable,headRefOid,baseRefName,url")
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
                                                 for other in latest.values()):
                continue    # a newer run of the same check (a new event on the same commit) replaced it
            if conclusion in FAILED:
                raise Stop(f"#{self.number}: {name} ended with {conclusion} on {sha[:8]}: {run.get('html_url') or ''}"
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
    parser.add_argument("--gh", default=os.environ.get("MERGE_WHEN_READY_GH", "gh"), help=argparse.SUPPRESS)
    options = parser.parse_args()
    options.head = options.head.lower()
    if not HEAD_SHA.fullmatch(options.head):
        parser.error(f"--head {options.head}: give the full SHA of the commit (`git rev-parse HEAD`)")
    if options.interval < 60 and options.gh == "gh":
        parser.error("--interval below 60 seconds spends GitHub's API limit; keep it at 300")

    try:
        repo = options.repo or subprocess.run(
            [options.gh, "repo", "view", "--json", "nameWithOwner", "-q", ".nameWithOwner"],
            capture_output=True, text=True, check=True).stdout.strip()
    except (subprocess.CalledProcessError, OSError) as error:
        print(f"merge-when-ready: cannot tell the repository ({error}); give --repo owner/name", file=sys.stderr)
        return 2
    watcher = Watcher(GitHub(options.gh, repo), options.pr, options.head, once=options.once)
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
