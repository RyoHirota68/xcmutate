#!/usr/bin/python3
"""Plans the checks of a pull request: which ones its change needs, which evidence exists for its head, what is missing.

    scripts/verify-pr.py <PR> --head <SHA> --plan                       # Markdown, ready to paste
    scripts/verify-pr.py <PR> --head <SHA> --plan --json                # the same as JSON
    scripts/verify-pr.py <PR> --head <SHA> --plan --local results.json  # with results of checks run on a Mac
    scripts/verify-pr.py <PR> --head <SHA> --run --checkout <DIR>       # runs what is missing on this Mac (below)

--plan only reads. Through `gh api` it reads the pull request, the compare of its base with its head, the required checks
of the base branch, the check runs of the head commit (and the annotations of a cancelled or failed one), and the
runs of the workflows regressions.yml and checks.yml on its branch. It never posts a comment, starts a workflow, runs
the pull request's code, edits or merges anything: every call is a GET of one of the paths in READ_PATHS, and any
other is refused before it is made. Run it from a checkout of `main`, not of the pull request: the rules that select
the checks are those of scripts/checks-for-change.py next to this script, and when it, changed-gates.py or this
script is not that of the base branch's tip (a branch that changed them), or that cannot be told (the tip is not in this clone), the plan
has an item `manual` and is never complete. When the change is
read from GitHub's diff and that names renamed files, the same holds (fetch the head and plan again). A run of
checks.yml that a pull request changing checks.yml started ran its own version of the workflow and does not count.
A change to a file that decides whether a change passes (scripts/changed-gates.py: expected results, check scripts,
workflows, rules, and test files whose assertions were removed, changed or skipped) can make its own evidence pass: the plan then has an item `manual` too, as does a change read from
--diff-file, which nothing ties to the head.

--head is the full SHA of the commit the plan is for (`git rev-parse HEAD` after the push). When the pull request's
head is another commit, before or after the evidence is read, the plan stops with both SHAs and shows no status of the
checks: evidence read for one commit says nothing about another.

The checks are those of scripts/checks-for-change.py for the change of the head since it left the base branch: by git
when this clone has both commits (`git fetch` first for an exact reading of multi-line literals), otherwise from the
diff that GitHub gives for the pull request, or from --diff-file. Each needed item gets one status:

- passed: evidence for the head commit says it passed. CI's jobs (ci.yml, test-only.yml) on a pull request test
  GitHub's merge of the head into the base; they count for the head, as the branch protection and
  scripts/merge-when-ready.py count them, and the plan says so. A run of checks.yml must name the commit instead
  (below), as CONTRIBUTING.md asks.
- pending: queued or running on the head commit.
- missing: no evidence at all.
- stale: evidence only for another commit (an older push, or a commit before a rebase).
- not-run: the job exists on the head commit but never ran (no runner took it, or it was skipped).
- cancelled: cancelled after it started, or for a reason that does not say no runner took it.
- failed: failed, timed out or could not start.
- blocked: the pull request itself cannot be merged as it is (closed, a draft, a conflict with its base).
- manual: needs something outside this repository; the plan cannot see its result.

The items: each required check of the base branch (from its branch protection and its rulesets; when neither can be
read, the jobs that CONTRIBUTING.md names, with an item `manual`); `swift test` with every unit test on macOS, from the job `unit-tests` or a
local result of `swift-test`; the other checks of the group "CI runs these" that have a job of their own; each check
of the group "Run these" (from a local result or a run of checks.yml on the head whose title names it); the group
"must pass before the merge" (`regressions`, from a run of regressions.yml on the head or a local result); and the
group of checks that need a person. A check run of the head that failed or was cancelled is an item too, required or
not, as scripts/merge-when-ready.py stops on it; so is any check suite's run of a check whose name another suite's run
passed. Of several runs of a workflow on the head, the newest decides. A run of checks.yml counts for the head when its
title ("Checks of <ref>: <checks>") names the head commit (the plan gives `-f ref=<SHA>`) and it was started from the
base branch, whose workflow it ran. One titled with the branch is stale: a run that the pull request started checked
GitHub's merge commit, and a dispatch with the branch names no commit. A run of regressions.yml does not count when
the change modifies that workflow. For a pull request from a fork, the regressions are looked for on regressions/pr-<number>, the branch a maintainer pushes its head to (CONTRIBUTING.md).
The release's checks are listed and not needed.

The status of the plan: `head-changed`; `attention` when an item failed, was cancelled or is blocked; `incomplete`
when one is pending, missing, stale, not-run or manual; else `complete`. A plan is never a pass: `complete` says only
that no evidence is missing. scripts/merge-when-ready.py makes the merge, and checks the head and the required checks
again. When the base branch moved since the branch left it, the plan says so: rebase on it, run `swift test` again,
and run the regressions again only when the rebase needed a conflict in what decides a verdict resolved by hand
(CONTRIBUTING.md, "From a branch to `main`", step 5).

--local FILE (repeatable) gives results of checks run on a Mac, as JSON (scripts/run-checks.py writes them to
.build/checks/results.json):
    {"results": [{"check": "fixture", "commit": "<full SHA>", "result": "passed", "line": "<its result line>"}]}
`check` is a name of checks-for-change.py ("swift-test" for `swift build && swift test`, "regressions" for
scripts/verify-regressions.sh, "action-compare" for the job of test-only.yml when CI does not start it); `result` is passed or failed. A result for another commit is stale, and so is one
with `"clean": false` (made with uncommitted changes, or while HEAD moved). Later entries and
later files replace earlier ones for the same check and commit.

--run runs, on this Mac, what the plan of the head lists as missing, stale or not-run in the group `run`, and the
regressions when they are needed and missing or not-run (stale regressions stay: step 5 of "From a branch to `main`"
says when a rebase needs them again, a person decides). --checkout names a checkout of the head commit with no
uncommitted change and no untracked file; the checks run there, with its scripts/run-checks.py (which takes and
returns its simulator itself), one after another in one slot of scripts/heavy-slot.py (next to this script, of the
foreground class) that this process takes before them and releases after them. Their results go to the checkout's
.build/checks/results.json, which --run reads with the --local files before and after. It refuses a pull request
from a fork (its code would run with this Mac's permissions: a maintainer who has read it runs the commands of the
plan), a head other than --head, a pull request that is blocked, and a checkout that is not a clean one of the head.
A failed or cancelled item is left as it is: a later passed run on the same commit would hide it. An item `manual`
does not stop it, and stays: the plan after the run is still incomplete. It never dispatches a workflow, comments or
merges; it ends by printing the plan again with the new results. scripts/merge-when-ready.py makes the merge.

--replay FILE answers from a JSON file instead of GitHub (the tests use it): {"repo": "owner/name", "responses":
{"<path>": <answer>, "diff:<path>": "<diff text>", "<path>": {"error": 404, "message": "Branch not protected"}}}.

Exit status: 0 a plan (any status but head-changed), 1 the head changed or GitHub could not be read, 2 usage; with
--run also 1 when it refuses to run, and 3 when a check it ran did not pass.
"""

import argparse
import fnmatch
import importlib.util
import json
import os
import re
import subprocess
import sys
import urllib.parse

HERE = os.path.dirname(os.path.abspath(__file__))
REPO_DIR = os.path.dirname(HERE)

_spec = importlib.util.spec_from_file_location("checks_for_change", os.path.join(HERE, "checks-for-change.py"))
checks_for_change = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(checks_for_change)
_spec = importlib.util.spec_from_file_location("changed_gates", os.path.join(HERE, "changed-gates.py"))
changed_gates = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(changed_gates)

SHA = r"[0-9a-f]{40}"
OWNER_REPO = r"repos/[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+"
# The only paths it reads, all with GET: anything else is refused before gh runs
READ_PATHS = [re.compile(OWNER_REPO + p + "$") for p in [
    r"/pulls/\d+",
    rf"/compare/[A-Za-z0-9_.%-]+\.\.\.{SHA}\?per_page=1",
    r"/branches/[A-Za-z0-9_./%-]+/protection/required_status_checks",
    r"/rules/branches/[A-Za-z0-9_.%-]+\?per_page=100&page=\d+",
    rf"/commits/{SHA}/check-runs\?per_page=100&page=\d+",
    rf"/commits/{SHA}/status\?per_page=100",
    r"/check-runs/\d+/annotations",
    r"/actions/workflows/regressions\.yml/runs\?branch=[A-Za-z0-9_./%-]+&per_page=50",
    r"/actions/workflows/checks\.yml/runs\?per_page=100&page=\d+",
]]
JSON_ACCEPT = "application/vnd.github+json"
DIFF_ACCEPT = "application/vnd.github.diff"

# CONTRIBUTING.md, "From a branch to `main`", step 6: used when the branch protection cannot be read
REQUIRED_FALLBACK = ["linux (swift 6.3)", "linux (swift 6.4)"]
MACOS_JOB = "unit-tests"
# Checks of the group "CI runs these" that have a job of their own; swift-test and links are the unit tests
CI_JOBS = {"publish-release": "release-publish", "action-compare": "compare"}
# How many pages of 100 runs of checks.yml it reads at most: others dispatch it too
CHECKS_PAGES = 10
# The scripts that decide a plan: those of the base branch must, not those of a branch that changes them
PLANNER_FILES = ["checks-for-change.py", "changed-gates.py", "verify-pr.py"]
# Jobs that only sum up the others (regressions.yml's `regressions`): they fail whenever one of those did not pass
SUMMING_JOBS = {"regressions"}
NOT_ACQUIRED = "not acquired by Runner"
FAILED = {"failure", "timed_out", "action_required", "startup_failure", "stale"}
ATTENTION = {"failed", "cancelled", "blocked"}
INCOMPLETE = {"pending", "missing", "stale", "not-run", "manual"}


class Failure(Exception):
    """GitHub or a file could not be read."""


class NotFound(Failure):
    pass


class Source:
    """Answers GET paths of the GitHub API from `gh api`, or from a --replay file."""

    def __init__(self, repo=None, replay=None, gh=None):
        self.gh = gh or os.environ.get("VERIFY_PR_GH", "gh")
        self.answers = None
        self.repo = repo
        if replay:
            with open(replay) as f:
                data = json.load(f)
            self.answers = data["responses"]
            self.repo = repo or data.get("repo")
        if not self.repo:
            result = subprocess.run([self.gh, "repo", "view", "--json", "nameWithOwner", "-q", ".nameWithOwner"],
                                    capture_output=True, text=True, errors="replace", cwd=REPO_DIR)
            if result.returncode != 0 or not result.stdout.strip():
                raise Failure("cannot tell the repository: give --repo OWNER/NAME")
            self.repo = result.stdout.strip()

    def get(self, path, diff=False):
        if not any(p.match(path) for p in READ_PATHS) or not path.startswith(f"repos/{self.repo}/"):
            raise Failure(f"refused to read {path}: not a path this script reads")
        if self.answers is not None:
            key = ("diff:" if diff else "") + path
            if key not in self.answers:
                raise Failure(f"the replayed file has no answer for {key}")
            answer = self.answers[key]
            if isinstance(answer, dict) and "error" in answer and set(answer) <= {"error", "message"}:
                raise (NotFound if answer["error"] in (404, 422) else Failure)(
                    f"{path}: {answer.get('message', '')} (HTTP {answer['error']})")
            return answer
        # No -X, -f, -F or --input: gh api makes a GET
        result = subprocess.run([self.gh, "api", "-H", f"Accept: {DIFF_ACCEPT if diff else JSON_ACCEPT}", path],
                                capture_output=True, text=True, errors="replace", cwd="/")
        if result.returncode != 0:
            message = (result.stderr or result.stdout).strip()
            raise (NotFound if re.search(r"HTTP (404|422)", message) else Failure)(f"gh api {path}: {message}")
        return result.stdout if diff else json.loads(result.stdout or "null")


def item(key, label, group, status, evidence, next_step=""):
    return {"id": key, "label": label, "group": group, "status": status, "evidence": evidence, "next": next_step}


def combine(statuses):
    """One status from the statuses of several pieces of evidence for the same item."""
    # A run still going on the head may yet fail: it holds a passed result elsewhere
    for status in ("failed", "cancelled", "pending", "passed", "not-run", "stale"):
        if status in statuses:
            return status
    return "missing"


class Planner:
    def __init__(self, source, number, head, local=(), diff_file=None):
        self.source = source
        self.number = number
        self.head = head
        self.local = local
        self.diff_file = diff_file
        self.repo = source.repo
        self.warnings = []
        self.gaps = []   # items about the selection itself
        self.base_ref = "main"
        self.diff_text = ""   # the diff the selection was read from (with git, of Tests/ only)
        self.commit_runs = {}   # commit -> its check runs, for the jobs of workflow runs

    def path(self, rest):
        return f"repos/{self.repo}/{rest}"

    def pull(self):
        return self.source.get(self.path(f"pulls/{self.number}"))

    # --- the change

    def selection(self, base_sha):
        if self.diff_file:
            with open(self.diff_file, encoding="utf-8", errors="replace") as f:
                selection = self.from_diff(f.read(), f"--diff-file {self.diff_file}")
            # Nothing ties a file to the head: an older diff can lack the changes that need checks
            self.gaps.append(item("selection-diff-file", "The selection of checks", "selection", "manual",
                                  f"read from {self.diff_file}, which nothing ties to {self.head[:12]}",
                                  "plan without --diff-file (read by git or from GitHub's diff of the head)"))
            return selection, "--diff-file"
        if base_sha and all(local_commit(sha) for sha in (base_sha, self.head)):
            try:
                selection = checks_for_change.plan(*checks_for_change.inputs_from_git(base_sha, self.head))
                self.diff_text = checks_for_change.git("diff", "--unified=0", "--no-color", "--no-renames",
                                                       "--no-ext-diff", "--src-prefix=a/", "--dst-prefix=b/",
                                                       f"{base_sha}...{self.head}", "--", "Tests")
                return selection, "git"
            except subprocess.CalledProcessError:
                pass    # the history between them is not in this clone (a shallow fetch): GitHub's diff
        diff = self.source.get(self.path(f"pulls/{self.number}"), diff=True)
        return self.from_diff(diff, f"the diff of #{self.number}"), "GitHub's diff"

    def from_diff(self, diff, what):
        """The selection for a diff, with what reading a diff instead of git can miss."""
        self.diff_text = diff
        if not diff.strip():
            return checks_for_change.plan([], {})   # a pull request whose commits change nothing
        try:
            inputs = checks_for_change.inputs_from_diff(diff)
        except ValueError as error:
            raise Failure(f"{what} cannot be read: {error}")
        self.warnings.append(f"The change was read from {what}: lines inside multi-line literals were judged from "
                             "this checkout's files (fetch the head for an exact reading).")
        if re.search(r"^rename from ", diff, re.MULTILINE):
            # A renamed file shows only its changed lines there, not its whole code as removed and added
            self.gaps.append(item("selection-renames", "The selection of checks", "selection", "manual",
                                  f"{what} names renamed files, which checks-for-change.py reads best without "
                                  "renames: checks may be missing",
                                  f"`git fetch origin pull/{self.number}/head`, then plan again (read by git)"))
        return checks_for_change.plan(*inputs)

    def rules_differ(self, base_sha):
        """The scripts that decide the plan (PLANNER_FILES, next to this one) that are not those of the base branch's
        tip, as GitHub gives it; None when that commit is not in this clone."""
        reference = os.environ.get("VERIFY_PR_RULES_DIR")   # the tests: a folder with the files to compare with
        if not reference and (not base_sha or not local_commit(base_sha)):
            return None
        differ = []
        for name in PLANNER_FILES:
            with open(os.path.join(HERE, name), "rb") as f:
                mine = f.read()
            if reference:
                try:
                    with open(os.path.join(reference, name), "rb") as f:
                        theirs = f.read()
                except OSError:
                    theirs = None
            else:
                shown = subprocess.run(["git", "-C", REPO_DIR, "show", f"{base_sha}:scripts/{name}"], capture_output=True)
                theirs = shown.stdout if shown.returncode == 0 else None
            if mine != theirs:
                differ.append(f"scripts/{name}")
        return differ

    # --- evidence on GitHub

    def raw_check_runs(self, sha):
        """Every check run of the commit, as GitHub lists them (read once per commit)."""
        if sha not in self.commit_runs:
            runs, page = [], 1
            while True:
                data = self.source.get(self.path(f"commits/{sha}/check-runs?per_page=100&page={page}"))
                runs += data.get("check_runs") or []
                if len(runs) >= data.get("total_count", 0) or not data.get("check_runs"):
                    break
                page += 1
            self.commit_runs[sha] = runs
        return self.commit_runs[sha]

    def statuses(self):
        """The commit statuses of the head (a required context may be one), in the shape of check runs."""
        try:
            data = self.source.get(self.path(f"commits/{self.head}/status?per_page=100")) or {}
        except Failure:   # none read: a required context among them shows as missing, never as passed
            return []
        shaped = []
        for status in data.get("statuses") or []:
            state = status.get("state")
            shaped.append({"id": status.get("id", 0), "name": status.get("context") or "",
                           "check_suite": {"id": "status"}, "status": "in_progress" if state == "pending" else "completed",
                           "conclusion": {"success": "success", "failure": "failure", "error": "failure"}.get(state),
                           "html_url": status.get("target_url") or "", "output": {}})
        return shaped

    def check_runs(self):
        runs = self.raw_check_runs(self.head) + self.statuses()
        latest = {}
        for run in runs:
            key = ((run.get("check_suite") or {}).get("id"), run["name"])
            if key not in latest or run["id"] > latest[key]["id"]:
                latest[key] = run
        # As scripts/merge-when-ready.py: every check suite's newest run of each name counts, failed ones too; only a
        # cancelled run that a newer run of the same name replaced (a new event on the same commit) is passed over
        return [run for run in sorted(latest.values(), key=lambda run: run["id"])
                if not (run.get("conclusion") == "cancelled"
                        and any(o["name"] == run["name"] and o["id"] > run["id"] for o in latest.values()))]

    def check_status(self, runs, name, skipped_passes=False):
        """(status, words, the runs) of the check runs of one name on the head, over every check suite: one that
        failed or still runs decides, as it stops or holds scripts/merge-when-ready.py."""
        named = [run for run in runs if run["name"] == name]
        if not named:
            return "missing", f"no check run of {name} on the head", []
        found = [self.classify_run(run, skipped_passes) for run in named]
        for status in ("failed", "cancelled", "pending", "not-run", "passed"):
            if any(s == status for s, _ in found):
                return status, "; ".join(w for _, w in found), named
        return "missing", "; ".join(w for _, w in found), named

    def not_acquired(self, run):
        output = run.get("output") or {}
        if NOT_ACQUIRED in " ".join(str(output.get(key) or "") for key in ("title", "summary", "text")):
            return True
        if not output.get("annotations_count"):
            return False
        annotations = self.source.get(self.path(f"check-runs/{run['id']}/annotations")) or []
        return any(NOT_ACQUIRED in (a.get("message") or "") for a in annotations)

    def classify_run(self, run, skipped_passes=False):
        """(status, words) of a check run of the head."""
        link = run.get("html_url") or run.get("details_url") or ""
        if run.get("status") != "completed":
            return "pending", f"{run['name']} {str(run.get('status')).replace('_', ' ')} {link}".strip()
        conclusion = run.get("conclusion") or ""
        if conclusion in ("success", "neutral") or (conclusion == "skipped" and skipped_passes):
            return "passed", f"{run['name']} {conclusion} {link}".strip()
        if conclusion == "skipped":
            return "not-run", f"{run['name']} skipped {link}".strip()
        if conclusion in ("cancelled", "failure") and self.not_acquired(run):
            return "not-run", f"{run['name']}: no runner took the job {link}".strip()
        if conclusion == "cancelled":
            return "cancelled", f"{run['name']} cancelled {link}".strip()
        return "failed", f"{run['name']} {conclusion or 'ended without a conclusion'} {link}".strip()

    def workflow_runs(self, workflow, branch=None):
        if branch:
            data = self.source.get(self.path(
                f"actions/workflows/{workflow}/runs?branch={urllib.parse.quote(branch, safe='')}&per_page=50"))
            runs = data.get("workflow_runs") or []
        else:
            # Runs of every branch, newest first: page through them, as others dispatch the workflow too
            runs = []
            for page in range(1, CHECKS_PAGES + 1):
                data = self.source.get(self.path(f"actions/workflows/{workflow}/runs?per_page=100&page={page}"))
                runs += data.get("workflow_runs") or []
                if len(data.get("workflow_runs") or []) < 100 or len(runs) >= data.get("total_count", len(runs) + 1):
                    break
            else:
                self.warnings.append(f"Only the newest {len(runs)} runs of {workflow} were read: an older run for "
                                     "the head would not be seen.")
        return sorted(runs, key=lambda run: run.get("id", 0), reverse=True)

    def required(self, base_ref):
        """(the required checks of the base branch from its branch protection and its rulesets, whether the
        protection was read, whether the rulesets were read). GitHub's 404 "not protected" or "not enabled" reads as a
        protection without required checks; a bare 404 or a 403 may be a login without the rights to read it."""
        names, protection, rulesets = set(), False, False
        quoted = urllib.parse.quote(base_ref, safe="")
        try:
            data = self.source.get(self.path(f"branches/{quoted}/protection/required_status_checks")) or {}
            names |= {c["context"] for c in data.get("checks") or []} | set(data.get("contexts") or [])
            protection = True
        except NotFound as error:
            protection = bool(re.search(r"not protected|not enabled", str(error), re.IGNORECASE))
        except Failure:
            pass
        try:
            for page in range(1, 11):
                rules = self.source.get(self.path(f"rules/branches/{quoted}?per_page=100&page={page}")) or []
                for rule in rules:
                    if rule.get("type") == "required_status_checks":
                        names |= {c["context"]
                                  for c in (rule.get("parameters") or {}).get("required_status_checks") or []}
                if len(rules) < 100:
                    break
            rulesets = True
        except Failure:
            pass
        return sorted(names), protection, rulesets

    # --- local results

    def local_results(self, check):
        """[(commit, result, line, clean)] for the check, one per commit, later entries replacing earlier ones."""
        found = {}
        for entry in self.local:
            if entry.get("check") == check:
                found[str(entry.get("commit") or "").lower()] = (entry.get("result"), entry.get("line") or "",
                                                                 entry.get("clean") is not False)
        return [(commit, result, line, clean) for commit, (result, line, clean) in found.items()]

    def local_evidence(self, check):
        statuses, words = [], []
        for commit, result, line, clean in self.local_results(check):
            if commit != self.head:
                statuses.append("stale")
                words.append(f"a local result for {commit[:12] or 'no commit'}, not the head{': ' + line if line else ''}")
            elif not clean:
                # Made with uncommitted changes, or while HEAD moved: not a result of the head alone
                statuses.append("stale")
                words.append(f"a local result for {commit[:12]} from a checkout that was not clean, not evidence for "
                             f"the head{': ' + line if line else ''}")
            elif result == "passed":
                statuses.append("passed")
                words.append(f"passed on a Mac{': ' + line if line else ''}")
            elif result == "failed":
                statuses.append("failed")
                words.append(f"FAILED on a Mac{': ' + line if line else ''}")
            else:
                statuses.append("missing")
                words.append(f"a local result that is neither passed nor failed ({result!r})")
        return statuses, words

    # --- the plan

    def make(self):
        pr = self.pull()
        head_now = ((pr.get("head") or {}).get("sha") or "").lower()
        base_ref = (pr.get("base") or {}).get("ref") or "main"
        self.base_ref = base_ref
        base_sha = ((pr.get("base") or {}).get("sha") or "").lower()
        branch = (pr.get("head") or {}).get("ref") or ""
        # A head repository that GitHub does not name (a deleted fork) is taken for a fork
        head_repo = ((pr.get("head") or {}).get("repo") or {}).get("full_name") or ""
        fork = head_repo.lower() != self.repo.lower()
        # A fork's branch is not one of this repository: a maintainer runs its regressions on regressions/pr-<number>
        regressions_branch = f"regressions/pr-{self.number}" if fork else branch
        result = {"schema": 1, "repo": self.repo, "pr": self.number, "url": pr.get("html_url"), "head": self.head,
                  "branch": branch, "fork": fork, "base": {"ref": base_ref, "sha": base_sha}, "plan_is_a_pass": False}
        if head_now != self.head:
            return self.head_changed(result, head_now)

        items = []
        state = "merged" if pr.get("merged") else pr.get("state")
        if state != "open":
            items.append(item("pr-state", "The pull request", "pr", "blocked", f"it is {state}"))
        if pr.get("draft"):
            items.append(item("pr-draft", "The pull request", "pr", "blocked", "it is a draft",
                              "mark it ready for review"))
        if pr.get("mergeable_state") == "dirty" or pr.get("mergeable") is False:
            items.append(item("pr-conflict", "The pull request", "pr", "blocked", f"it conflicts with {base_ref}",
                              f"rebase on origin/{base_ref}, run its checks again and push"))

        # Against the base branch as it is now: the pull request's base.sha can lag behind it
        compare = self.source.get(self.path(f"compare/{urllib.parse.quote(base_ref, safe='')}...{self.head}?per_page=1"))
        base_sha = ((compare.get("base_commit") or {}).get("sha") or base_sha).lower()
        result["base"]["sha"] = base_sha
        merge_base = ((compare.get("merge_base_commit") or {}).get("sha") or "").lower()
        behind = compare.get("behind_by") or 0
        result["base"].update({"merge_base": merge_base, "behind_by": behind})
        if behind:
            self.warnings.append(
                f"{base_ref} moved: the branch left it at {merge_base[:12]}, {behind} commit(s) before its head "
                f"{base_sha[:12]}. Re-evaluate after a rebase on origin/{base_ref}: run swift test again; the "
                "regressions need a new run only when the rebase needed a conflict in what decides a verdict resolved "
                "by hand (CONTRIBUTING.md, \"From a branch to `main`\", step 5).")

        selection, diff_source = self.selection(merge_base or base_sha)
        # The rules of the base branch decide: a branch that narrows them must not plan its own checks with them
        differ = self.rules_differ(base_sha)
        if differ is None or differ:
            said = (f"{', '.join(differ)} of this checkout {'is' if len(differ) == 1 else 'are'} not that of "
                    f"{base_ref} at {base_sha[:12]}" if differ else
                    f"whether the scripts of this checkout are those of {base_ref} at {base_sha[:12]} cannot be told "
                    "(that commit is not in this clone)")
            self.gaps.append(item("selection-rules", "The rules of the plan", "selection", "manual", said,
                                  f"`git fetch`, then plan from a checkout of origin/{base_ref}"))
        # A change to what decides whether a change passes can make its own evidence pass (REVIEW.md)
        gates = [path for path in selection["files"]
                 if any(any(fnmatch.fnmatch(path, p) for p in patterns) for _, _, patterns in changed_gates.KINDS)]
        gates += [path for path in assertion_gates(self.diff_text, selection["files"]) if path not in gates]
        if gates:
            self.gaps.append(item("gates", "Files that decide whether a change passes", "selection", "manual",
                                  f"the change modifies {', '.join(gates)}: evidence that they produce can be made to "
                                  "pass by the change",
                                  "the pull request says why each changed, and the review reads them first "
                                  "(REVIEW.md, scripts/changed-gates.py, which also looks at assertions of tests)"))
        changes_checks = ".github/workflows/checks.yml" in selection["files"]
        changes_regressions = ".github/workflows/regressions.yml" in selection["files"]
        result["selection"] = selection
        result["diff_source"] = diff_source
        groups = selection["groups"]
        names = lambda kind: [c["name"] for c in groups[kind]]

        runs = self.check_runs()
        # checks.yml runs from main with the ref it checked out in its title ("Checks of <ref>: <checks>"), or for a
        # pull request that changes it on the pull request's head, titled with its branch
        checks_runs = [run for run in (self.workflow_runs("checks.yml") if names("run") else []) if checks_ref(run)]
        regression_runs = self.workflow_runs("regressions.yml", regressions_branch) if regressions_branch else []
        reported = set()   # workflow runs that an item of the plan reports for the head
        required, protection, rulesets = self.required(base_ref)
        if not (protection or rulesets):
            required = list(REQUIRED_FALLBACK)
            said = (f"neither the branch protection nor the rulesets of {base_ref} could be read; listed those that "
                    f"CONTRIBUTING.md names: {', '.join(REQUIRED_FALLBACK)}")
        elif not (protection and rulesets):
            # The source that could not be read may require more: only a person can tell
            said = (f"the {'branch protection' if not protection else 'rulesets'} of {base_ref} could not be read (a "
                    f"login without the rights, or an error); listed those of its "
                    f"{'rulesets' if not protection else 'branch protection'}")
        elif not required:
            said = (f"{base_ref} requires no check: scripts/merge-when-ready.py stops for want of a required check")
        else:
            said = None
        if said:
            self.gaps.append(item("required-checks", "The required checks", "selection", "manual", said,
                                  f"compare with `gh pr checks {self.number} --required`, which merge-when-ready.py "
                                  "waits for"))
        result["required"] = required
        self.warnings.append("CI's jobs ran for the pull request, which tests GitHub's merge of the head into the base: "
                             "as the branch protection and merge-when-ready.py do, the plan counts them for the head.")
        used = set()
        for name in required:
            used.add(name)
            status, words, named = self.check_status(runs, name, skipped_passes=True)
            items.append(item(f"required:{name}", name, "required", status, words,
                              self.next_for_ci(status, named[0] if named else None)))

        # swift test with every unit test on macOS: the job, or a run on a Mac at this commit
        used.add(MACOS_JOB)
        statuses, words = self.local_evidence("swift-test")
        status, said, named = self.check_status(runs, MACOS_JOB)
        if named:
            statuses.insert(0, status)
            words.insert(0, said)
        status = combine(statuses)
        if not named and not statuses:
            words = [f"no check run of {MACOS_JOB} on the head and no local result"]
        next_step = "" if status == "passed" else (
            f"read the failure (`gh run view --job <id> --log-failed`), fix it and push" if status == "failed" else
            f"wait for {MACOS_JOB}, which still runs on the head (a local result does not replace it)"
            if status == "pending" else
            f"wait for {MACOS_JOB}, or run `swift build && swift test` on a Mac at {self.head[:12]} and give the result "
            "with --local (a pull request merged before the job ran quotes it)")
        items.append(item("macos-unit-tests", "swift test on macOS (unit-tests, or swift-test on a Mac)", "ci",
                          status, "; ".join(words), next_step))

        for check in groups["ci"]:
            job = CI_JOBS.get(check["name"])
            if not job:
                continue
            used.add(job)
            status, said, named = self.check_status(runs, job)
            # The job runs only for some files of the rule (test-only.yml: those it checks), so a run on a Mac counts
            statuses, words = self.local_evidence(check["name"])
            if named:
                statuses.insert(0, status)
                words.insert(0, said)
            status = combine(statuses)
            next_step = self.next_for_ci(status, named[0] if named else None)
            if not named and status != "passed":
                next_step = (f"its job {job} runs only when CI starts it for the files it checks; if it does not for "
                             f"this change, run `{check['command']}` on a Mac at {self.head[:12]} and give the result "
                             "with --local")
            items.append(item(f"ci:{check['name']}", f"{check['name']} (job {job})", "ci", status,
                              "; ".join(words) or f"no check run of {job} on the head and no local result", next_step))

        for check in groups["run"]:
            statuses, words = self.local_evidence(check["name"])
            at_head, by_branch = [], []
            for run in checks_runs:
                listed = (run.get("display_title") or "").split(": ", 1)[-1].replace(",", " ").split()
                if check["name"] not in listed:
                    continue
                ref = checks_ref(run)
                if run.get("event") == "pull_request":
                    if (run.get("head_sha") or "").lower() == self.head and ref == branch.lower() and not fork:
                        if changes_checks:
                            # It ran the pull request's own checks.yml, which the change can make pass
                            words.append(f"checks.yml run {run.get('id')} ran the pull request's own version of "
                                         "the workflow: not counted")
                        else:
                            # It checked out GitHub's merge of the head into the base, not the head
                            by_branch.append(run)
                elif re.fullmatch(r"[0-9a-f]{7,40}", ref):
                    if self.head.startswith(ref) and run.get("head_branch") != base_ref:
                        # Started from another branch, it ran that branch's checks.yml
                        words.append(f"checks.yml run {run.get('id')} ran the workflow of {run.get('head_branch')}, "
                                     f"not of {base_ref}: not counted")
                    elif self.head.startswith(ref):
                        at_head.append((run, listed))
                    # a title that names another commit, which may be of any branch, says nothing about this one
                elif ref == branch.lower() and not fork:
                    by_branch.append(run)
            if at_head:
                run, listed = max(at_head, key=lambda entry: entry[0].get("id", 0))   # the newest run decides
                status, said = self.classify_workflow_run(run, "checks.yml")
                status, said = self.never_ran(run, status, said)
                if status == "failed" and len(listed) > 1:
                    said += " (its job summary says which of its checks failed)"
                statuses.append(status)
                words.append(said)
                reported.update(str(r.get("id")) for r, _ in at_head)
            elif by_branch:
                run = max(by_branch, key=lambda run: run.get("id", 0))
                statuses.append("stale")
                words.append(f"{self.classify_workflow_run(run, 'checks.yml')[1]}, "
                             + ("for the pull request: it checked GitHub's merge commit, not the head"
                                if run.get("event") == "pull_request" else
                                f"for the branch {branch}: which commit it checked is not known"))
            status = combine(statuses)
            items.append(item(f"run:{check['name']}", check["name"], "run", status,
                              "; ".join(words) or "no local result and no run of checks.yml that names the head",
                              "" if status == "passed" else
                              "wait for the run of checks.yml that still runs on the head" if status == "pending" else
                              self.next_for_run([check["name"]], fork)))

        for check in groups["merge"]:
            statuses, words = self.local_evidence(check["name"])
            at_head = [run for run in regression_runs if (run.get("head_sha") or "").lower() == self.head]
            if changes_regressions and regression_runs:
                # Started on the branch, a run uses the branch's regressions.yml, which this change modifies
                words.append(f"the runs of regressions.yml on {regressions_branch} ran the change's own version of the "
                             "workflow: not counted")
                at_head, regression_runs = [], []
            if at_head:
                run = max(at_head, key=lambda run: run.get("id", 0))   # the newest run on the head decides
                status, said = self.classify_workflow_run(run, "regressions.yml")
                status, said = self.never_ran(run, status, said)
                statuses.append(status)
                words.append(said)
                # Every run of it on the head is this item: an older one that the newest replaced is not a failure
                reported.update(str(r.get("id")) for r in at_head)
            elif regression_runs:
                run = regression_runs[0]
                statuses.append("stale")
                words.append(f"{self.classify_workflow_run(run, 'regressions.yml')[1]}, on "
                             f"{(run.get('head_sha') or '')[:12]}, not the head")
            status = combine(statuses)
            dispatch = f"`gh workflow run regressions.yml --ref {regressions_branch}`"
            if changes_regressions:
                # A run on the branch would use the changed workflow again: only a run on a Mac counts
                dispatch = "no run of the changed regressions.yml counts"
            elif fork:
                dispatch = (f"a maintainer pushes the head to regressions/pr-{self.number} and runs {dispatch}, as "
                            "CONTRIBUTING.md says for a fork (never when the change touches .github/)")
            local_regressions = (f"`scripts/run-checks.py regressions` (scripts/verify-regressions.sh) in a slot of "
                                 f"scripts/heavy-slot.py on a Mac at {self.head[:12]}, given with --local")
            next_step = ""
            if status == "stale":
                next_step = ("a run on an earlier commit: a later push that changed what decides a verdict needs a new "
                             f"run, a clean rebase does not (CONTRIBUTING.md, step 5); decide, then {dispatch} or "
                             "quote the earlier run")
            elif status == "pending":
                next_step = "wait for the run of regressions.yml that still runs on the head"
            elif status == "not-run":
                next_step = (f"`gh run rerun {run.get('id')} --failed`, or {local_regressions}")
            elif status != "passed" and changes_regressions:
                next_step = f"{dispatch}: {local_regressions}"
            elif status != "passed":
                next_step = f"{dispatch}, or {local_regressions}"
            items.append(item(f"merge:{check['name']}", check["name"], "merge", status,
                              "; ".join(words) or f"no run of regressions.yml on {regressions_branch} and no local "
                                                  "result", next_step))

        for check in groups["manual"]:
            items.append(item(f"manual:{check['name']}", check["name"], "manual", "manual",
                              "needs something outside this repository; its result cannot be read here",
                              f"a person runs {check['command']} and quotes the result in the pull request"))

        # A check run of the head that failed or was cancelled stops merge-when-ready.py, required or not
        # (the jobs of a workflow run that an item reports are that item)
        for run in sorted(runs, key=lambda run: (run["name"], run["id"])):
            name = run["name"]
            if name in used or run_id(run) in reported:
                continue
            status, words = self.classify_run(run, skipped_passes=True)
            if status in ("failed", "cancelled"):
                items.append(item(f"check-run:{name}:{run['id']}", name, "ci", status, words,
                                  self.next_for_ci(status, run)))

        # The head again, before any status: evidence read while a push came in may belong to another commit
        head_after = ((self.pull().get("head") or {}).get("sha") or "").lower()
        if head_after != self.head:
            return self.head_changed(result, head_after)

        result["items"] = self.gaps + items
        result["release"] = [c["name"] for c in groups["release"]]
        result["warnings"] = self.warnings + [w["message"] + " " + ", ".join(w["paths"])
                                              for w in selection["warnings"]]
        statuses = {i["status"] for i in result["items"]}
        result["status"] = ("attention" if statuses & ATTENTION else "incomplete" if statuses & INCOMPLETE
                            else "complete")
        result["next"] = self.next_commands(result["items"], fork)
        return result

    def head_changed(self, result, head_now):
        result.update(status="head-changed", items=[], warnings=[
            f"#{self.number}'s head is {head_now or 'unknown'}, not {self.head}, the commit given with --head: no "
            "status of its checks is shown. Look at what the new head changed, then plan again with --head "
            f"{head_now or '<SHA>'}."], next=[])
        return result

    def never_ran(self, run, status, said):
        """A failed or cancelled workflow run whose failing jobs no runner took observed nothing: not-run. Its jobs
        are check runs of the commit it ran on (for checks.yml, the base branch's)."""
        if status not in ("failed", "cancelled") or not re.fullmatch(SHA, (run.get("head_sha") or "").lower()):
            return status, said
        # The newest attempt of each job of this workflow run only: runs of other workflow runs do not replace them
        newest = {}
        for job in self.raw_check_runs(run["head_sha"].lower()):
            if run_id(job) == str(run.get("id")) and (job["name"] not in newest or job["id"] > newest[job["name"]]["id"]):
                newest[job["name"]] = job
        jobs = [(name, self.classify_run(job)[0]) for name, job in newest.items()]
        bad = [(name, s) for name, s in jobs if s != "passed"]
        not_run = [name for name, s in bad if s == "not-run"]
        if not_run and all(s == "not-run" or name in SUMMING_JOBS for name, s in bad):
            return "not-run", (f"{said}; its failing jobs got no runner ({', '.join(not_run)}): nothing was observed, "
                               f"`gh run rerun {run.get('id')} --failed`")
        return status, said

    def classify_workflow_run(self, run, workflow):
        link = run.get("html_url") or ""
        title = f"{workflow} run {run.get('id')}"
        if run.get("status") != "completed":
            return "pending", f"{title} {str(run.get('status')).replace('_', ' ')} {link}".strip()
        conclusion = run.get("conclusion") or ""
        if conclusion == "success":
            return "passed", f"{title} passed {link}".strip()
        if conclusion == "cancelled":
            return "cancelled", f"{title} cancelled (a job may have got no runner: `gh run view {run.get('id')}`) {link}".strip()
        return "failed", f"{title} {conclusion or 'ended without a conclusion'} {link}".strip()

    def next_for_ci(self, status, run):
        if status == "passed":
            return ""
        if status == "missing":
            return "CI starts it on the pull request; scripts/merge-when-ready.py waits for a required one"
        if status == "pending":
            return "wait; scripts/merge-when-ready.py waits for a required one"
        if status == "not-run":
            return ("no runner took it: scripts/merge-when-ready.py runs a required job again; for another, "
                    "`gh run rerun <run id> --failed` when its workflow run has ended")
        if run is None:
            return "" if status == "stale" else "look at the result, fix it and push"
        job = re.search(r"/job/(\d+)", run.get("details_url") or run.get("html_url") or "")
        return (f"read it with `gh run view --job {job.group(1) if job else '<id>'} --log-failed`, fix it and push"
                if status == "failed" else "look at why it was cancelled, then run it again")

    def next_for_run(self, checks, fork):
        names = " ".join(checks)
        # checks.yml is given the commit, so that its title names what it checked
        # The status of run-checks.py, not of the release, is the command's
        automatic = ("" if fork else f"`scripts/verify-pr.py {self.number} --head {self.head} --run --checkout <a clean "
                     f"checkout of {self.head[:12]}>`, which runs them in a slot and plans again; or ")
        return (automatic + f"on a checkout of {self.head[:12]}: `scripts/heavy-slot.py acquire "
                f"\"#{self.number} {names}\" && "
                f"{{ scripts/run-checks.py {names}; r=$?; scripts/heavy-slot.py release; (exit $r); }}`, its "
                f".build/checks/results.json given with --local; or `gh workflow run checks.yml --ref {self.base_ref} -f ref={self.head} -f "
                f"checks=\"{names}\"`"
                + (" once the head is on a branch of this repository" if fork else ""))

    def next_commands(self, items, fork):
        steps = []
        run_checks = [i["label"] for i in items if i["group"] == "run" and i["status"] not in ("passed", "pending")]
        if run_checks:
            steps.append(self.next_for_run(run_checks, fork))
        for i in items:
            if i["next"] and (i["group"] != "run" or i["status"] == "pending"):
                steps.append(f"{i['label']}: {i['next']}")
        return steps


def assertion_gates(diff, files):
    """Test files whose diff removes or changes an assertion or adds a skip, or that are deleted, as
    scripts/changed-gates.py counts them."""
    found = []
    try:
        changes = checks_for_change.changes_by_file(diff) if diff.strip() else {}
    except ValueError:
        changes = {}
    deleted = set(re.findall(r"^diff --git a/(\S+) b/\S+\ndeleted file mode", diff, re.MULTILINE))
    for path in files:
        if not (path.startswith("Tests/") and path.endswith(".swift")):
            continue
        blocks = changes.get(path) or []
        removed = [line for block in blocks for _, line in block[0] if changed_gates.ASSERTION.search(line)]
        skipping = [line for block in blocks for _, line in block[1] if changed_gates.SKIPPING.search(line)]
        if removed or skipping or path in deleted:
            found.append(path)
    return found


def checks_ref(run):
    """The ref of a run of checks.yml, from its title "Checks of <ref>: <checks>"; None for another title."""
    match = re.match(r"Checks of (\S+): ", run.get("display_title") or "")
    return match.group(1).lower() if match else None


def run_id(check_run):
    """The workflow run of a check run of GitHub Actions, from its link; None for other apps."""
    match = re.search(r"/actions/runs/(\d+)", check_run.get("details_url") or check_run.get("html_url") or "")
    return match.group(1) if match else None


def local_commit(sha):
    result = subprocess.run(["git", "-C", REPO_DIR, "cat-file", "-e", f"{sha}^{{commit}}"], capture_output=True)
    return result.returncode == 0


def read_local(paths):
    results = []
    for path in paths:
        try:
            with open(path) as f:
                data = json.load(f)
        except (OSError, json.JSONDecodeError) as error:
            raise Failure(f"--local {path}: {error}")
        entries = data.get("results") if isinstance(data, dict) else None
        if not isinstance(entries, list) or not all(isinstance(e, dict) for e in entries):
            raise Failure(f"--local {path}: no list \"results\" of objects")
        results += entries
    return results


def cell(text):
    return str(text).replace("|", "\\|").replace("\n", " ")


def markdown(plan):
    lines = [f"### Checks of #{plan['pr']} at `{plan['head'][:12]}`", ""]
    explanation = {
        "head-changed": "the pull request's head is another commit; nothing below is evidence for it",
        "attention": "a check failed or was cancelled, or the pull request cannot be merged as it is",
        "incomplete": "evidence is missing, stale or still running",
        "complete": "no evidence is missing",
    }[plan["status"]]
    lines.append(f"**Status: {plan['status']}** ({explanation}). This plan is not a pass: "
                 f"`scripts/merge-when-ready.py {plan['pr']} --head {plan['head']}` makes the merge and checks again.")
    if plan["status"] != "head-changed":
        base = plan["base"]
        lines += ["", f"Base: `{base['ref']}` at `{base['sha'][:12]}`; the branch left it at "
                      f"`{base.get('merge_base', '')[:12]}` ({base.get('behind_by', 0)} commit(s) behind). "
                      f"Change read from {plan.get('diff_source')}."]
        lines += ["", "| Item | Group | Status | Evidence | Next |", "|---|---|---|---|---|"]
        for i in plan["items"]:
            lines.append(f"| {cell(i['label'])} | {i['group']} | {'**' + i['status'] + '**' if i['status'] != 'passed' else 'passed'} | "
                         f"{cell(i['evidence'])} | {cell(i['next'])} |")
        if plan.get("release"):
            lines += ["", "Run by the release, not needed for this pull request: "
                          + ", ".join(f"`{n}`" for n in plan["release"]) + "."]
    if plan.get("warnings"):
        lines += ["", "Notes:"] + [f"- {w}" for w in plan["warnings"]]
    if plan.get("next"):
        lines += ["", "Next:"] + [f"- {n}" for n in plan["next"]]
    return "\n".join(lines)


# What --run runs: in the group `run`, the items without evidence for the head; the regressions likewise, except stale
# ones (a person decides whether a rebase needs them again). A failed or cancelled item is never run again here.
RUN_STATUSES = {"run": {"missing", "stale", "not-run"}, "merge": {"missing", "not-run"}}
RESULTS = os.path.join(".build", "checks", "results.json")


def git_in(directory, *arguments):
    done = subprocess.run(["git", "-C", directory, *arguments], capture_output=True, text=True, errors="replace")
    return done.stdout.strip() if done.returncode == 0 else None


def checkout_problem(directory, head):
    """Why `directory` is not a checkout of `head` without changes; None when it is one."""
    if not os.path.isdir(directory):
        return f"{directory} is not a directory"
    top = git_in(directory, "rev-parse", "--show-toplevel")
    if top is None:
        return f"{directory} is not a git checkout"
    if os.path.realpath(top) != os.path.realpath(directory):
        return f"{directory} is inside the checkout {top}: give its top directory"
    at = (git_in(directory, "rev-parse", "HEAD") or "").lower()
    if at != head:
        return f"{directory} is at {at[:12] or 'no commit'}, not at the head {head[:12]} (`git checkout --detach {head}`)"
    status = git_in(directory, "status", "--porcelain", "--untracked-files=normal")
    if status is None or status:
        return f"{directory} has uncommitted changes or untracked files: the results would not be those of the head"
    runner = os.path.join(directory, "scripts", "run-checks.py")
    try:
        with open(runner, encoding="utf-8", errors="replace") as f:
            writes_results = '"--results"' in f.read()
    except OSError:
        return f"{directory} has no scripts/run-checks.py"
    if not writes_results:
        return (f"the scripts/run-checks.py of {directory} writes no results file (--results): rebase the branch on "
                "origin/main")
    return None


def to_run(plan):
    """(the checks to run, the items left and why) from a plan."""
    names, left = [], []
    for i in plan.get("items") or []:
        group = i["group"]
        if group not in RUN_STATUSES:
            continue
        name = i["id"].split(":", 1)[1]
        if i["status"] in RUN_STATUSES[group]:
            if group == "merge" and sys.platform != "darwin":
                left.append(f"{name}: scripts/verify-regressions.sh needs a Mac")
            else:
                names.append(name)
        elif i["status"] != "passed":
            left.append(f"{name}: {i['status']}, not run again here" + (
                " (a person decides whether the rebase needs them again: CONTRIBUTING.md, step 5)"
                if group == "merge" and i["status"] == "stale" else
                " (wait for it)" if i["status"] == "pending" else
                " (read why first; a passed run on the same commit would hide it)"))
    return names, left


def run_missing(args, source, head):
    """--run: plans, runs what is missing in one heavy slot, plans again. The exit status of main."""
    say = lambda text: print(f"verify-pr: {text}", file=sys.stderr, flush=True)
    checkout = os.path.realpath(args.checkout)
    problem = checkout_problem(checkout, head)
    if problem:
        say(f"not run: {problem}")
        return 1
    results = os.path.join(checkout, RESULTS)
    files = args.local + ([results] if os.path.exists(results) else [])
    plan = Planner(source, args.pr, head, read_local(files), args.diff_file).make()
    if plan["status"] == "head-changed":
        print(json.dumps(plan, indent=1) if args.json else markdown(plan))
        return 1
    if plan.get("fork"):
        say(f"not run: #{args.pr} comes from a fork, whose code would run with this Mac's permissions; a maintainer who "
            "has read the change runs the commands of the plan by hand")
        return 1
    blocked = [i for i in plan["items"] if i["status"] == "blocked"]
    if blocked:
        say("not run: " + "; ".join(f"{i['label']}: {i['evidence']}" for i in blocked))
        return 1
    names, left = to_run(plan)
    for line in left:
        say(f"left: {line}")
    status = 0
    if not names:
        say("nothing to run: no check of the plan lacks evidence that this Mac can give")
    else:
        command = [os.path.join(checkout, "scripts", "run-checks.py"), "--results", results]
        if "self-mutation" in names and plan["base"].get("merge_base"):
            command += ["--base", plan["base"]["merge_base"]]   # what the branch changed since it left the base
        command += names
        slot = os.path.join(HERE, "heavy-slot.py")
        say(f"running in a slot of {slot}: {' '.join(names)}")
        # The slot belongs to this process (heavy-slot.py's parent): it is free again if this process ends
        # Their output goes to standard error, so that standard output has the plan alone (--json)
        if subprocess.run([slot, "acquire", f"#{args.pr} {' '.join(names)}"], stdout=sys.stderr).returncode != 0:
            say("not run: no slot of scripts/heavy-slot.py was taken")
            return 1
        try:
            status = subprocess.run(command, cwd=checkout, stdout=sys.stderr).returncode
        finally:
            subprocess.run([slot, "release"], stdout=sys.stderr)
        files = args.local + ([results] if os.path.exists(results) else [])
    plan = Planner(source, args.pr, head, read_local(files), args.diff_file).make()
    print(json.dumps(plan, indent=1) if args.json else markdown(plan))
    if plan["status"] == "head-changed":
        return 1
    return 3 if status != 0 else 0


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("pr", type=int, help="the pull request's number")
    parser.add_argument("--head", required=True, metavar="SHA", help="the full SHA of the commit to plan for")
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--plan", action="store_true", help="plan only: it reads and changes nothing")
    mode.add_argument("--run", action="store_true",
                      help="run the missing checks of the plan in --checkout, in one slot of heavy-slot.py, then plan "
                           "again")
    parser.add_argument("--checkout", metavar="DIR", help="for --run: a clean checkout of the head commit")
    parser.add_argument("--json", action="store_true", help="print JSON instead of Markdown")
    parser.add_argument("--local", action="append", default=[], metavar="FILE", help="results of checks run on a Mac")
    parser.add_argument("--diff-file", help="read the change from this diff instead of git or GitHub")
    parser.add_argument("--repo", help="owner/name (default: the repository of this checkout)")
    parser.add_argument("--replay", metavar="FILE", help="answer from this file instead of GitHub")
    args = parser.parse_args(argv)
    head = args.head.lower()
    if not re.fullmatch(SHA, head):
        parser.error(f"--head {args.head}: give the full SHA of the commit (`git rev-parse HEAD`)")
    if args.run != bool(args.checkout):
        parser.error("--checkout goes with --run, and --run needs it")
    try:
        local = read_local(args.local)
        source = Source(args.repo, args.replay)
        if args.run:
            return run_missing(args, source, head)
        plan = Planner(source, args.pr, head, local, args.diff_file).make()
    except (Failure, OSError, json.JSONDecodeError, KeyError, TypeError, AttributeError) as error:
        print(f"verify-pr: {error}", file=sys.stderr)
        return 1
    print(json.dumps(plan, indent=1) if args.json else markdown(plan))
    return 1 if plan["status"] == "head-changed" else 0


if __name__ == "__main__":
    sys.exit(main())
