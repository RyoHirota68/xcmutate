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
"must pass before the merge" (`regressions`, from a run of regressions.yml on the head or a local result; a run of one
fixture, titled "(only <fixture>)", does not count); and the
group of checks that need a person. A check run of the head that failed or was cancelled is an item too, required or
not, as scripts/merge-when-ready.py stops on it; so is any check suite's run of a check whose name another suite's run
passed. Of several runs of a workflow on the head, the newest decides. A run of checks.yml counts for the head when its
title ("Checks of <ref>: <checks>") names the head commit (the plan gives `-f ref=<SHA>`) and it was started from the
base branch, whose workflow it ran. One titled with the branch is stale: a run that the pull request started checked
GitHub's merge commit, and a dispatch with the branch names no commit. A run of regressions.yml does not count when
the change modifies that workflow or scripts/regression-batches.py, which decides its job `regressions`. For a pull request from a fork, the regressions are looked for on regressions/pr-<number>, the branch a maintainer pushes its head to (CONTRIBUTING.md).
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
with `"clean": false` (made with uncommitted changes, or while HEAD moved). One with `"full": false` (part of the
tests), or a swift-test whose `platform` is not macOS, is no evidence. Later entries and later files replace earlier
ones for the same check and commit. `scripts/run-checks.py swift-test` writes such a result for `swift test` on macOS,
with the number of tests.

The plan also has `macosUnitTests` (JSON) or a "Verification line" (Markdown): the full SHA, the local result of
swift-test for the head (its outcome and number of tests) and the conclusion of the job unit-tests on GitHub, side by
side, to paste into the description. A local pass never changes GitHub's conclusion: a pending, failed or cancelled
unit-tests keeps the item pending, failed or cancelled.

A local self-mutation result counts only when its entry's "since" (the commit that run-checks.py gave --since) is the
commit where the branch left its base: otherwise it mutated other lines than the pull request's, and is stale. A failed
one whose entry lists "survived" (the stable keys of its Survived mutants: run-checks.py writes them when a whole run
failed on its survivors alone) counts as passed when the description of the pull request explains every one of those
keys: a line with the key in inline code of its own, then "Reason:" and three words or more outside inline code, as
CONTRIBUTING.md lets a pull request explain a survivor instead of testing or accepting it. A run of checks.yml counts
for self-mutation the same way: its title ends with " (since <base>)" when it was given a base, which must then be
that commit; without one it compared with origin/main, which counts for a pull request into main.

--run runs, on this Mac, what the plan of the head lists as missing, stale or not-run in the group `run`, and the
regressions when they are needed and missing or not-run (stale regressions stay: step 5 of "From a branch to `main`"
says when a rebase needs them again, a person decides). --checkout names a checkout of the head commit with no
uncommitted change and no untracked file; the checks run there, with its scripts/run-checks.py (which takes and
returns its simulator itself), one after another in one slot of scripts/heavy-slot.py (next to this script, of the
foreground class) that this process takes before them and releases after them. Their results go to the checkout's
.build/checks/results.json, which --run reads with the --local files before and after. It refuses a pull request
from a fork (its code would run with this Mac's permissions: a maintainer who has read it runs the commands of the
plan), a head other than --head, a pull request that is blocked, and a checkout that is not a clean one of the head.
Of the group "CI runs these" it runs only `swift-test`, for the item macos-unit-tests, and only on macOS when that item
is missing, stale or not-run (no runner took unit-tests); a valid local result of the head, made before the push,
counts and nothing runs. After the wait for the slot it reads the head of the pull request and the checkout again,
and runs nothing when either changed.
A failed or cancelled item is left as it is: a later passed run on the same commit would hide it. An item `manual`
does not stop it, and stays: the plan after the run is still incomplete. It never dispatches a workflow, comments or
merges; it ends by printing the plan again with the new results. scripts/merge-when-ready.py makes the merge.

--audit-body adds `bodyAudit` (JSON) or a section "Claims in the description" (Markdown): each ticked row of the
description's "How it was checked" that names a check, holds a placeholder or says that all checks passed, compared with
the evidence of the plan for the head (docs/development/pr-description-audit.md). It is advisory: the plan, its status
and the exit status stay as they are, a result pasted in the description is never evidence, and nothing of the
description is run, opened or evaluated. With --run it audits the plan printed after the run. It uses the description
of the pull request as already read; when the head changed the audit is discarded, and when the description or the
base changed during the read it asks for a new plan.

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
    r"/actions/runs/\d+",
    r"/actions/jobs/\d+",
    r"/actions/workflows/regressions\.yml/runs\?branch=[A-Za-z0-9_./%-]+&per_page=50",
    r"/actions/workflows/checks\.yml/runs\?per_page=100&page=\d+",
]]
JSON_ACCEPT = "application/vnd.github+json"
DIFF_ACCEPT = "application/vnd.github.diff"

# CONTRIBUTING.md, "From a branch to `main`", step 6: used when the branch protection cannot be read
REQUIRED_FALLBACK = ["linux (swift 6.3)", "linux (swift 6.4)"]
MACOS_JOB = "unit-tests"
# Checks of the group "CI runs these" that have a job of their own; swift-test and links are the unit tests
CI_JOBS = {"publish-release": "release-publish", "action-compare": "compare",
           "benchmark-report": "repository-checks"}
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

    def pull_head(self, number):
        """The SHA of the pull request's head as GitHub gives it now."""
        pr = self.get(f"repos/{self.repo}/pulls/{number}") or {}
        return (pr.get("head") or {}).get("sha") or ""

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
        self.first_pull = self.last_pull = None   # the pull request as read first and last (--audit-body)
        self.merge_base = ""   # where the branch left its base (self-mutation must have compared with it)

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
        # cancelled run that a newer run of the same name, not cancelled itself, replaced (a new event on the same
        # commit) is passed over
        return [run for run in sorted(latest.values(), key=lambda run: run["id"])
                if not (run.get("conclusion") == "cancelled"
                        and any(o["name"] == run["name"] and o["id"] > run["id"] and o.get("conclusion") != "cancelled"
                                for o in latest.values()))]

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

    def local_entries(self, check):
        """The local results of the check, one per commit (the last entry for it), in the order of their commits'
        first entries."""
        found = {}
        for entry in self.local:
            if entry.get("check") == check:
                found[str(entry.get("commit") or "").lower()] = entry
        return found

    def local_results(self, check):
        """[(commit, result, line, clean)] for the check, one per commit, later entries replacing earlier ones."""
        return [(commit, e.get("result"), e.get("line") or "", e.get("clean") is not False)
                for commit, e in self.local_entries(check).items()]

    @staticmethod
    def partial(check, entry):
        """Why a local result does not cover what the check stands for; None when nothing says so. A result that
        says it ran part of the tests (`"full": false`), or swift-test from another system than macOS, is never the
        whole of `swift test` on macOS."""
        if entry.get("full") is False:
            return "a run of part of the tests (`\"full\": false`, such as `swift test --filter`), not all of them"
        platform = entry.get("platform")
        if check == "swift-test" and platform is not None and str(platform).lower() not in ("macos", "darwin"):
            return f"a run on {platform}, not on macOS"
        return None

    def explained(self, check, commit):
        """Whether the last local result of self-mutation for `commit` failed only on Survived mutants (run-checks.py
        lists their stable keys as "survived") and the description of the pull request names every one of them."""
        if check != "self-mutation":
            return False
        entry = self.local_entry(check, commit)
        keys = entry.get("survived") if entry else None
        if not isinstance(keys, list) or not keys or not all(isinstance(k, str) and k for k in keys):
            return False
        lines = ((self.first_pull or {}).get("body") or "").replace("\r\n", "\n").split("\n")
        return all(any(explains(line, k) for line in lines) for k in keys)

    def local_entry(self, check, commit):
        """The last local entry of a check for a commit, or None."""
        entry = None
        for candidate in self.local:
            if candidate.get("check") == check and str(candidate.get("commit") or "").lower() == commit:
                entry = candidate
        return entry

    def other_base(self, check, commit):
        """For self-mutation: why its local result for `commit` did not compare with where the branch left its base
        (run-checks.py records the commit it gave --since as "since"), or None when it did."""
        if check != "self-mutation":
            return None
        if not self.merge_base:
            return "cannot be compared with where the branch left its base, which GitHub did not give"
        since = str((self.local_entry(check, commit) or {}).get("since") or "").lower()
        if since == self.merge_base:
            return None
        return (f"compared with {since[:12]}, not with {self.merge_base[:12]} where the branch left its base"
                if since else "the result does not record the commit it compared with")

    def local_evidence(self, check):
        statuses, words = [], []
        entries = self.local_entries(check)
        for commit, result, line, clean in self.local_results(check):
            partial = self.partial(check, entries[commit])
            if commit != self.head:
                statuses.append("stale")
                words.append(f"a local result for {commit[:12] or 'no commit'}, not the head{': ' + line if line else ''}")
            elif not clean:
                # Made with uncommitted changes, or while HEAD moved: not a result of the head alone
                statuses.append("stale")
                words.append(f"a local result for {commit[:12]} from a checkout that was not clean, not evidence for "
                             f"the head{': ' + line if line else ''}")
            elif partial:
                statuses.append("missing")
                words.append(f"a local result for the head from {partial}{': ' + line if line else ''}")
            elif self.other_base(check, commit):
                # Self-mutation of other lines than those of the pull request (another --base): not its evidence
                statuses.append("stale")
                words.append(f"a local result for {commit[:12]} that {self.other_base(check, commit)}"
                             f"{': ' + line if line else ''}")
            elif result == "passed":
                statuses.append("passed")
                words.append(f"passed on a Mac{': ' + line if line else ''}")
            elif result == "failed" and self.explained(check, commit):
                # Only mutants Survived, and the description explains each: its key, then "Reason:" (CONTRIBUTING.md)
                statuses.append("passed")
                words.append(f"passed on a Mac but for Survived mutants that the description of the pull request "
                             f"explains, each by its stable key and a reason{': ' + line if line else ''}")
            elif result == "failed":
                statuses.append("failed")
                words.append(f"FAILED on a Mac{': ' + line if line else ''}")
            else:
                statuses.append("missing")
                words.append(f"a local result that is neither passed nor failed ({result!r})")
        return statuses, words

    def unit_tests_line(self, status, hosted):
        """The evidence of `swift test` on macOS for the head, local and on GitHub apart, with a line to paste into
        the description. Only a result of the head counts as local; GitHub's conclusion is given as it is, never
        replaced by the local one."""
        entry = self.local_entries("swift-test").get(self.head)
        local = None
        if entry is not None:
            clean = entry.get("clean") is not False
            partial = self.partial("swift-test", entry)
            outcome = entry.get("result") if clean and not partial else "unusable"
            tests = entry.get("tests") if isinstance(entry.get("tests"), int) else None
            local = {"origin": "local macOS", "outcome": outcome, "tests": tests, "line": entry.get("line") or "",
                     "clean": clean, "full": not partial}
        hosted_status, hosted_words = hosted
        if local is None:
            said_local = "no local result for this commit"
        else:
            reason = ("" if local["outcome"] != "unusable" else
                      " (" + (self.partial("swift-test", entry) or "the checkout was not clean") + ")")
            count = f", {local['tests']} tests" if local["tests"] is not None else ", test count not recorded"
            said_local = f"{local['outcome']} on a local Mac{count}{reason}"
        line = (f"`swift test` on macOS at {self.head}: {said_local}; GitHub `{MACOS_JOB}`: {hosted_status} "
                f"({hosted_words}). Item status: {status}.")
        return {"sha": self.head, "status": status, "local": local,
                "github": {"job": MACOS_JOB, "status": hosted_status, "evidence": hosted_words}, "line": line}

    # --- the plan

    def make(self):
        pr = self.first_pull = self.pull()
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
        merge_base = self.merge_base = ((compare.get("merge_base_commit") or {}).get("sha") or "").lower()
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
        # The job regressions is decided by the branch's own regressions.yml and scripts/regression-batches.py
        changes_regressions = any(f in selection["files"] for f in (".github/workflows/regressions.yml",
                                                                    "scripts/regression-batches.py"))
        result["selection"] = selection
        result["diff_source"] = diff_source
        groups = selection["groups"]
        names = lambda kind: [c["name"] for c in groups[kind]]

        runs = self.check_runs()
        # checks.yml runs from main with the ref it checked out in its title ("Checks of <ref>: <checks>"), or for a
        # pull request that changes it on the pull request's head, titled with its branch
        checks_runs = [run for run in (self.workflow_runs("checks.yml") if names("run") else []) if checks_ref(run)]
        regression_runs = self.workflow_runs("regressions.yml", regressions_branch) if regressions_branch else []
        # A run of one fixture, to look into it ("Regressions of <branch> (only <fixture>)"), is not the check of all
        # of them: it neither passes nor fails the item
        diagnostic_runs = [run for run in regression_runs if "(only " in (run.get("display_title") or "")]
        regression_runs = [run for run in regression_runs if run not in diagnostic_runs]
        regression_ids = {str(run.get("id")) for run in regression_runs + diagnostic_runs}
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
        hosted = (status, said) if named else ("missing", f"no check run of {MACOS_JOB} on the head")
        status = combine(statuses)
        if not named and not statuses:
            words = [f"no check run of {MACOS_JOB} on the head and no local result"]
        next_step = "" if status == "passed" else (
            f"read the failure (`gh run view --job <id> --log-failed`), fix it and push" if status == "failed" else
            f"wait for {MACOS_JOB}, which still runs on the head (a local result does not replace it)"
            if status == "pending" else
            f"read why {MACOS_JOB} was cancelled; a local result does not replace a job that started"
            if status == "cancelled" else
            f"wait for {MACOS_JOB}, or run `scripts/run-checks.py swift-test` (`swift build && swift test`) on a Mac "
            f"at {self.head[:12]}, which writes the result to .build/checks/results.json for --local, or "
            "`--run --checkout <dir>` (a pull request merged before the job ran quotes it)")
        items.append(item("macos-unit-tests", "swift test on macOS (unit-tests, or swift-test on a Mac)", "ci",
                          status, "; ".join(words), next_step))
        result["macosUnitTests"] = self.unit_tests_line(status, hosted)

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
                listed = checks_listed(run)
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
                    elif self.head.startswith(ref) and self.other_run_base(check["name"], run):
                        # Self-mutation of other lines than those of the pull request
                        statuses.append("stale")
                        words.append(f"checks.yml run {run.get('id')} {self.other_run_base(check['name'], run)}")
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
            looked_into = [run for run in diagnostic_runs if (run.get("head_sha") or "").lower() == self.head]
            if looked_into:
                words.append(f"{len(looked_into)} run(s) of one fixture on the head (not counted): "
                             + ", ".join(str(run.get("id")) for run in looked_into))
            if changes_regressions and regression_runs:
                # Started on the branch, a run uses the branch's regressions.yml and regression-batches.py, which this
                # change modifies
                words.append(f"the runs of regressions.yml on {regressions_branch} ran the change's own version of the "
                             "workflow or of scripts/regression-batches.py: not counted")
                at_head, regression_runs = [], []
            if at_head:
                run = max(at_head, key=lambda run: run.get("id", 0))   # the newest run on the head decides
                status, said = self.classify_workflow_run(run, "regressions.yml")
                status, said = self.never_ran(run, status, said)
                statuses.append(status)
                words.append(said)
                # Every run of it on the head is this item: an older one that the newest replaced is not a failure.
                # Except one whose job plan failed (it may have refused an input): scripts/merge-when-ready.py stops
                # on its failed checks, which are items of their own with what to give it
                reported.update(str(r.get("id")) for r in at_head
                                if r is run or not self.plan_failed(r))
            elif regression_runs:
                run = regression_runs[0]
                statuses.append("stale")
                words.append(f"{self.classify_workflow_run(run, 'regressions.yml')[1]}, on "
                             f"{(run.get('head_sha') or '')[:12]}, not the head")
            status = combine(statuses)
            dispatch = f"`gh workflow run regressions.yml --ref {regressions_branch}`"
            if changes_regressions:
                # A run on the branch would use the changed workflow again: only a run on a Mac counts
                dispatch = "no run of the changed regressions.yml or regression-batches.py counts"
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

        # A check run of the head that failed or was cancelled stops merge-when-ready.py, required or not, but for a
        # job of a workflow run started by hand that was cancelled before it started (the jobs of a workflow run that
        # an item reports are that item; a required check is an item of its own)
        for run in sorted(runs, key=lambda run: (run["name"], run["id"])):
            name = run["name"]
            if name in used or run_id(run) in reported:
                continue
            status, words = self.classify_run(run, skipped_passes=True)
            if status == "cancelled" and self.cancelled_unstarted_by_hand(run):
                self.warnings.append(f"{name} was cancelled before it started in run {run_id(run)}, which was started "
                                     "by hand: it tested nothing, and scripts/merge-when-ready.py does not stop on it "
                                     f"(it lists it on the pull request just before the merge). {run.get('html_url') or ''}"
                                     .rstrip())
                continue
            if status in ("failed", "cancelled"):
                next_step = self.next_for_ci(status, run)
                workflow_run = {"id": run_id(run)}
                if name in ("plan", "regressions") and run_id(run) in regression_ids and self.plan_failed(workflow_run):
                    # regressions.yml's plan refuses a wrong fixture or batches of the dispatch, and a rerun fails the
                    # same way: nothing in the code is to fix then
                    jobs = self.newest_jobs(workflow_run)
                    ignore = " ".join(f"`--ignore-check {n}@{jobs[n]['id']}`" for n in ("plan", "regressions")
                                      if n in jobs and (jobs[n].get("conclusion") or "") not in ("success", "skipped"))
                    next_step = (f"read the log of the job plan of run {run_id(run)}: when it says \"refused input: "
                                 f"...\", nothing in the code is to fix, and scripts/merge-when-ready.py needs {ignore}; "
                                 f"otherwise {next_step}")
                items.append(item(f"check-run:{name}:{run['id']}", name, "ci", status, words, next_step))

        # The head again, before any status: evidence read while a push came in may belong to another commit
        self.last_pull = self.pull()
        head_after = ((self.last_pull.get("head") or {}).get("sha") or "").lower()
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

    def newest_jobs(self, run):
        """The newest check run of each job of a workflow run on the head, by name."""
        newest = {}
        for job in self.raw_check_runs(self.head):
            if run_id(job) == str(run.get("id")) and (job["name"] not in newest or job["id"] > newest[job["name"]]["id"]):
                newest[job["name"]] = job
        return newest

    def plan_failed(self, run):
        """Whether the job plan of a run of regressions.yml on the head ended in a way that stops
        scripts/merge-when-ready.py (in its newest attempt)."""
        plan = self.newest_jobs(run).get("plan")
        return plan is not None and plan.get("status") == "completed" and (plan.get("conclusion") or "") not in (
            "success", "neutral", "skipped")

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

    def cancelled_unstarted_by_hand(self, check_run):
        """As scripts/merge-when-ready.py: whether the check run is a job of a workflow run started by hand
        (workflow_dispatch) that no runner took and that ran no step."""
        job = re.search(r"/actions/runs/(\d+)/job/(\d+)", check_run.get("details_url") or check_run.get("html_url") or "")
        if not job:
            return False
        try:
            if (self.source.get(self.path(f"actions/runs/{job.group(1)}")) or {}).get("event") != "workflow_dispatch":
                return False
            data = self.source.get(self.path(f"actions/jobs/{job.group(2)}")) or {}
        except Failure:
            return False    # not known: the cancelled job stays an item that needs attention
        return not data.get("steps") and not data.get("runner_name")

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

    def other_run_base(self, check, run):
        """For self-mutation: why a run of checks.yml did not compare with where the branch left its base, or None.
        Its title ends with " (since <base>)" when it was given one; without, it compared with origin/main."""
        if check != "self-mutation":
            return None
        if not self.merge_base:
            return "cannot be compared with where the branch left its base, which GitHub did not give"
        since = checks_since(run)
        if since is None:
            return None if self.base_ref == "main" else (
                f"compared with origin/main, not with {self.merge_base[:12]} where the branch left {self.base_ref}")
        if re.fullmatch(r"[0-9a-f]{7,40}", since.lower()) and self.merge_base.startswith(since.lower()):
            return None
        return f"compared with {since}, not with {self.merge_base[:12]} where the branch left its base"

    def next_for_run(self, checks, fork):
        names = " ".join(checks)
        # Self-mutation since where the branch left its base, as other_base and other_run_base count it
        base = self.merge_base if "self-mutation" in checks and self.merge_base else ""
        # checks.yml is given the commit, so that its title names what it checked
        # The status of run-checks.py, not of the release, is the command's
        automatic = ("" if fork else f"`scripts/verify-pr.py {self.number} --head {self.head} --run --checkout <a clean "
                     f"checkout of {self.head[:12]}>`, which runs them in a slot and plans again; or ")
        return (automatic + f"on a checkout of {self.head[:12]}: `scripts/heavy-slot.py acquire "
                f"\"#{self.number} {names}\" && "
                f"{{ scripts/run-checks.py {'--base ' + base + ' ' if base else ''}{names}; r=$?; "
                f"scripts/heavy-slot.py release; (exit $r); }}`, its "
                f".build/checks/results.json given with --local; or `gh workflow run checks.yml --ref {self.base_ref} -f ref={self.head} -f "
                f"checks=\"{names}\"{' -f base=' + base if base else ''}`"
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


def checks_listed(run):
    """The checks that the title of a run of checks.yml lists, without its " (since <base>)"."""
    title = re.sub(r" \(since [^()]*\)$", "", run.get("display_title") or "")
    return title.split(": ", 1)[-1].replace(",", " ").split()


def checks_since(run):
    """The base of a run of checks.yml, from the end of its title " (since <base>)"; None without one."""
    match = re.search(r" \(since ([^()]*)\)$", run.get("display_title") or "")
    return match.group(1).strip() if match else None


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


# The mark of the reason given for a survivor: no report of the tool writes it, so a pasted line of a report is none
REASON = re.compile(r"(?<![A-Za-z\"'])Reason:\s*(.*)$")


def explains(line, key):
    """Whether a line of the description explains a survivor: its stable key in inline code of its own (`key`, not
    part of a longer key), then "Reason:" and at least three words outside inline code."""
    position = line.find(f"`{key}`")
    if position < 0:
        return False
    reason = REASON.search(line, position)
    return bool(reason) and len(re.findall(r"[A-Za-z]{2,}", re.sub(r"`[^`]*`", " ", reason.group(1)))) >= 3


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


# --- the audit of the description (--audit-body)

# The template's section, and what in it is read: rows of a task list, outside code fences, quotes and HTML comments
SECTION = re.compile(r"^#{1,6}\s+How it was checked\s*#*\s*$", re.IGNORECASE)
HEADING = re.compile(r"^\s{0,3}#{1,6}(\s|$)")
FENCE = re.compile(r"^\s*(`{3,}|~{3,})")
TASK = re.compile(r"^(\s*)(?:[-*+]|\d+[.)])\s+\[([ xX])\](?:\s+(.*))?$")
LIST_ITEM = re.compile(r"^\s*(?:[-*+]|\d+[.)])\s")
CODE = re.compile(r"`+([^`\n]+?)`+")
# Rows of the template: one that says what was not run claims nothing; the files row names files, not checks
NOT_RUN_ROW = re.compile(r"^\W*not run\b", re.IGNORECASE)
GATES_ROW = re.compile(r"^\W*files that decide whether a change passes\b", re.IGNORECASE)
EMPTY_LABEL = re.compile(r"^\W*(?:the checks for this kind of change|files that decide whether a change passes)\s*:\s*$",
                         re.IGNORECASE)
DOCS_ONLY = re.compile(r"^\W*docs[ -]only\b", re.IGNORECASE)
# Placeholders for a result to be pasted, outside inline code: in code, `${UDID}`, `${{ github.sha }}`, `<UDID>` and
# `GITHUB_OUTPUT` are a command's own syntax. A name such as SELF_MUTATION_RESULT counts in code too (not GITHUB_*).
NAMED_PLACEHOLDER = re.compile(r"(?<![${])\b(?!GITHUB_|RUNNER_)[A-Z][A-Z0-9]*(?:_[A-Z0-9]+)*_(?:RESULTS?|LINES?|OUTPUT|SHA|COMMIT|COUNT)\b(?!\s*=)")
PLACEHOLDERS = [re.compile(r"\b(?:TBD|TODO|FIXME|XXX)\b"),
                re.compile(r"(?<![$\w])\{\{[^{}\n]*\}\}"),
                # <result line>, not an autolink <https://...> nor an HTML tag
                re.compile(r"<(?![A-Za-z][A-Za-z0-9+.-]*:)(?!/?(?:a|b|i|em|strong|code|kbd|pre|br|p|div|span|details|"
                           r"summary|sub|sup|img|ul|ol|li|table|tr|td|th)[\s/>])[^<>\n]*\b(?:[Rr]esults?|[Oo]utput|[Ll]ine|"
                           r"SHA|sha|[Cc]ommit|[Cc]ount|[Nn]umber)\b[^<>\n]*>")]
# A clause that says a check did not pass, was not run or is still to come claims no pass
NEGATION = re.compile(r"\b(?:not|never|neither|nor|skip|skipped|deferred|pending|later|will|follows?|fail|fails|failed|"
                      r"failing|failures?|instead of|timed out|time ?out|crash|crashed|crashes|errored|unable|blocked|aborted|"
                      r"cancell?ed|interrupted)\b|n't\b|\bto be (?:run|done|added|filled)\b|"
                      r"\b(?:no|without)\s+(?:(?:a|an|the|any)\s+)?(?:runs?|results?|evidence|record|simulators?|"
                      r"Macs?|runners?|devices?|time|access)\b", re.IGNORECASE)
PASSED = re.compile(r"\b(?:pass|passes|passed|passing|succeeded|succeeds|green)\b", re.IGNORECASE)
# "no", "nothing", "without" right before a mention negate it ("no regressions"); elsewhere they describe a result
NEGATED_MENTION = re.compile(r"\b(?:no|nothing|none|without|nor|not)\s+(?:the\s+|any\s+)?[`\"']*$", re.IGNORECASE)
# A `.` ends a clause only before a space or the end (not in regressions.yml)
# A `,` before a count of failures does not end it either: "`swift test`: 906 tests, 3 failed"
CLAUSE = re.compile(r"\.(?=\s|$)|[;()\n]|,(?!\s*\d+\s+(?:[\w-]+\s+)?(?:failed|failures?|errors?)\b)|\b(?:but|while|whereas|although|though)\b", re.IGNORECASE)
# Counts that say nothing failed are no negation: "no failures", "0 failed", "without retries"
BENIGN = re.compile(r"\b(?:no|zero|0)\s+(?:failures?|failed|errors?|differences?|problems?|issues?|crash(?:es)?)\b|"
                    r"\bwithout\s+(?:retries|failures?|errors?|differences?|problems?)\b|"
                    r"\b(?:failures?|failed|errors?)\s*[:=]?\s*0\b|"
                    r"\bno\s+(?:[\w-]+\s+){0,3}(?:was|were|got|is|are)?\s*(?:skipped|failed|failing)\b|"
                    r"\bnone\s+(?:failed|skipped)\b|\b(?:did not|didn't|never)\s+fail(?:ed)?\b|"
                    # counts of a result that passed: "3 skipped", "3 not reached" ("2 failed" is a failure)
                    r"\b\d+\s+(?:[\w-]+\s+)?(?:skipped|not reached|survived)\b|\bnot reached\b",
                    re.IGNORECASE)
BROAD = [re.compile(r"\b(?:all|every)(?:\s+[\w-]+){0,2}?\s+(?:checks?|jobs?)\b[^.;\n]*?\b(?:pass\w*|green|succeed\w*)\b",
                    re.IGNORECASE),
         re.compile(r"\b(?:CI|everything)\s+(?:is\s+)?(?:green|pass(?:es|ed)?)\b|\ball\s+green\b", re.IGNORECASE)]
# Not the hash of a mutant's stable key (`path::declaration::operator::<16 hex>`) nor a part of a UUID
SHA_LIKE = re.compile(r"(?<![0-9A-Za-z:-])([0-9a-f]{7,40})(?![0-9A-Za-z-])")
# Words before a commit that make it a base of a comparison, not the commit that was tested
BASE_WORDS = re.compile(r"(?:--since|--base|\bsince|\bonto|\bon top of|\brebased? on(?:to)?|\bbased on|\bbase|"
                        r"\bmerge[- ]base|\b(?:diff|changes|compared?)\s+(?:from|with|to)|\bbranched off|\bleft \S+ at)"
                        r"(?:\s+(?:at|of|to|origin/\S+|main|\S+/\S+)){0,3}[\s=`:'\"(]*$", re.IGNORECASE)
# Other names of checks: the macOS job, the unit tests and the workflow of the regressions
ALIASES = {"unit-tests": "swift-test", "links": "swift-test", "swift build && swift test": "swift-test",
           "swift test": "swift-test", "regressions.yml": "regressions", "verify-regressions.sh": "regressions"}
DISPATCHERS = ("run-checks.py", "checks.yml")


def command_options(command):
    """(the scripts, the options) of a command line: options and the plain word after one (`--select-tests reach`),
    with `--x=y` read as `--x y`; placeholders (<UDID>, $UDID) and trailing punctuation left out."""
    command = re.sub(r"<[^<>]*>", " ", command).replace('"', "").replace("'", "")
    tokens = []
    for token in command.split():
        token = token.strip(",;:")
        if token.startswith("--") and "=" in token:
            tokens += token.split("=", 1)
        elif token:
            tokens.append(token)
    scripts = [os.path.basename(t) for t in tokens if re.search(r"\.(sh|py)$", t)]
    options, previous = set(), None
    for token in tokens:
        if token.startswith("-") or ("=" in token and not token.startswith("$")):
            options.add(token)
        elif previous and previous.startswith("--") and re.fullmatch(r"[a-z]+", token) and token not in ("for", "and"):
            options.add(token)
        previous = token
    return scripts, options


def check_commands():
    """{script name: [(check, its options)]} from the commands of checks-for-change.py."""
    scripts = {}
    for name, (command, kind) in checks_for_change.CHECKS.items():
        found, options = command_options(command)
        if found and name != "regressions":
            # The command of a check that needs a person is a sentence ("with and without --shared-process")
            scripts.setdefault(found[0], []).append((name, set() if kind == "manual" else options))
    return scripts


def mentioned_checks(text, names, required):
    """[(check, the start and the end of its mention, whether it is a bare name in code such as `init`)] that a text names: in inline code by its name or script (the most
    specific command wins), and in prose `swift test`, the regressions and the required jobs."""
    found, commands = [], check_commands()
    for match in CODE.finditer(text):
        code = match.group(1).strip()
        tokens = code.split()
        scripts = list(dict.fromkeys(os.path.basename(token) for token in tokens))
        hits, bare = [], False
        if code in ALIASES:
            # `links` and `unit-tests` are words too ("moved the `links` test"): checks only as checks
            hits, bare = [ALIASES[code]], " " not in code and "." not in code
        elif code in names or code in required:
            hits, bare = [code], code in names

        elif re.match(r"(?:swift build\s*&&\s*)?swift test\b", code) and "--filter" not in code:
            hits = ["swift-test"]   # `swift test --parallel`; with --filter it runs some suites only
        elif any(script in DISPATCHERS for script in scripts):
            if re.search(r"\s--(?:plan|list)\b", code):
                continue   # it only shows what would run
            # The names given to scripts/run-checks.py, or to checks.yml as -f checks="<names>": not every word of the
            # command (`scripts/heavy-slot.py release` around it names no check)
            given = re.findall(r"run-checks\.py([^;&|}]*)", code)
            given += re.findall(r"checks=[\"']?([A-Za-z0-9 ,-]+)", code)
            hits = [word for part in given for word in re.split(r"[\s,]+", part) if word in names]
        else:
            for script in scripts:
                if script in ALIASES and "." in script:   # verify-regressions.sh, regressions.yml; not docs/links
                    hits.append(ALIASES[script])
                elif script in commands:
                    # The variant whose options the command has, most first; none when the command has an option of
                    # another variant that this one lacks (`verify-fixture.sh --shared-process` is no known check)
                    _, given = command_options(code)
                    fitting = sorted(((len(options), name, options) for name, options in commands[script]
                                      if options <= given), reverse=True)
                    known = set().union(*(options for _, options in commands[script]))
                    if fitting and not (given & known) - fitting[0][2]:
                        hits.append(fitting[0][1])
        found += [(hit, match.start(), match.end(), bare) for hit in hits]
    prose = CODE.sub(lambda m: " " * len(m.group(0)), text)
    # The regressions as the check ("the regressions passed", "regressions.yml"), not the word ("fixes regressions in",
    # "covers the regressions reported in #300")
    for match in re.finditer(r"\bswift test\b(?!\s+--filter)|\blinux \(swift [0-9.]+\)|"
                             r"\bregressions(?=\.yml\b|\s*:|\s+(?:check|checks|workflow|run|runs|ran|pass|passes|passed)\b)",
                             prose, re.IGNORECASE):
        word = match.group(0).lower()
        found.append(("swift-test" if word == "swift test" else word if word.startswith("linux") else "regressions",
                      match.start(), match.end(), False))
    return found


def negated(text, position, after=None):
    """Whether the clause of a mention (from position to after) says the check did not pass, was not run or is still
    to come."""
    # Words of the prose only: a pasted result line in code ("3 tests skipped") is no negation
    plain = CODE.sub(lambda m: " " * len(m.group(0)), text)
    if after is None:
        after = position
    # A parenthesis right after the mention is about it: "`fixture` (not run, no simulator)"
    aside = re.match(r"\s*\(([^()]*)\)", plain[after:])
    start, end = clause_bounds(text, position)
    if aside:
        # The clause goes on after the parenthesis: "`fixture` (48 of 48 before the push) was not run at the head"
        end = clause_bounds(text, after + aside.end())[1]
    # A pass said right after the mention decides: later words describe something else ("passes with the new test that
    # fails without the fix"); a negation before that pass still counts ("did not pass")
    # (a pass inside the parenthesis is not one about the head: "`fixture` (passed before the rebase) was not run")
    said = PASSED.search(plain, after + aside.end() if aside else position, end)
    if aside and NEGATION.search(BENIGN.sub(" ", aside.group(1))):
        if not said:
            return True
        # A pass after it decides; the parenthesis describes something else ("`fixture` (the new test fails without
        # the fix) passed")
        return bool(NEGATION.search(BENIGN.sub(" ", plain[after + aside.end():said.start()])))
    if said and said.group(0).lower() == "pass" and NEGATION.search(BENIGN.sub(" ", plain[start:position])):
        return True   # "could not get `fixture` to pass", "unable to make `swift test` pass"
    if said:
        # ...and words before the mention describe what came before ("the previously failing `swift test` now passes")
        start, end = position, said.start()
    return bool(NEGATION.search(BENIGN.sub(" ", plain[start:end])) or NEGATED_MENTION.search(text[:position]))


def clause_bounds(text, position):
    """The start and end of the clause of a mention, between delimiters outside inline code (a script's `.sh` ends no clause) and outside
    the name of a required job such as "linux (swift 6.4)"."""
    plain = CODE.sub(lambda m: "`" * len(m.group(0)), text)
    plain = re.sub(r"\(swift [0-9.]+\)", lambda m: " " * len(m.group(0)), plain, flags=re.IGNORECASE)
    starts = [m.end() for m in CLAUSE.finditer(plain, 0, position)]
    end = CLAUSE.search(plain, position)
    return starts[-1] if starts else 0, end.start() if end else len(text)


def claimed_commits(text):
    """The commits a text names as tested, leaving out a base of a comparison (--since, onto, ...)."""
    tested = []
    for match in SHA_LIKE.finditer(text):
        sha = match.group(1)
        if len(sha) != 40 and not (re.search(r"[0-9]", sha) and re.search(r"[a-f]", sha)):
            continue    # a word or a number, not a commit
        if BASE_WORDS.search(text[max(0, match.start() - 48):match.start()]):
            continue
        if (re.search(r"\b[A-Za-z_][A-Za-z0-9_]*=['\"]?$", text[:match.start()])
                and not re.search(r"\bref=['\"]?$", text[:match.start()])):   # -f ref=<sha> names the commit tested
            continue   # the value of a variable (MUTER_COMMIT=<sha>), not the commit tested
        if sha not in tested:
            tested.append(sha)
    return tested


def without_comments(line, comment):
    """(the line without HTML comments outside inline code, whether a comment is still open at its end)."""
    out, i = [], 0
    while i < len(line):
        if comment:
            end = line.find("-->", i)
            if end < 0:
                return "".join(out), True
            i, comment = end + 3, False
            continue
        code = CODE.match(line, i)
        if code:
            out.append(code.group(0))
            i = code.end()
        elif line.startswith("<!--", i):
            comment, i = True, i + 4
        else:
            out.append(line[i])
            i += 1
    return "".join(out), comment


def section_rows(body):
    """(whether the section is there, whether it says docs only, its rows, its other lines). A row: {"row", "line",
    "checked", "text", "details"}, where text is the row's own line and details its nested lines."""
    # Typographic apostrophes as ASCII ones: "didn’t" is "didn't"
    lines = (body or "").replace("\r\n", "\n").replace("\u2019", "'").replace("\u2018", "'").split("\n")
    found, docs_only, rows, prose = False, False, [], []
    inside, fence, row, comment, level = False, None, None, False, 0
    for number, line in enumerate(lines, 1):
        if comment or not fence:
            # HTML comments outside fences and inline code (a `<!--` in code opens none)
            line, comment = without_comments(line, comment)
        opening = FENCE.match(line)
        if fence:
            if opening and opening.group(1)[0] == fence[0] and len(opening.group(1)) >= len(fence):
                fence = None
            continue
        if opening:
            fence = opening.group(1)
            continue
        heading = HEADING.match(line)
        if heading:
            depth = len(line.strip()) - len(line.strip().lstrip("#"))
            if SECTION.match(line.strip()):
                inside, found, level = True, True, depth
            elif inside and depth <= level:
                inside = False   # a subheading of the section stays in it
            row = None
            continue
        if not inside or re.match(r"^\s*>", line):
            continue
        task = TASK.match(line)
        if task:
            indent = len(task.group(1))
            # A task nested under another one belongs to it: an unticked or "Not run" parent covers its children
            parent = next((r for r in reversed(rows) if r["indent"] < indent), None) if row else None
            row = {"row": len(rows) + 1, "line": number, "indent": indent, "checked": task.group(2) != " ",
                   "text": task.group(3) or "", "details": [], "children": 0, "parent": parent, "last": number}
            if parent:
                parent["children"] += 1
            rows.append(row)
        elif row and line.strip() and (len(line) - len(line.lstrip()) > row["indent"]
                                       or (row["last"] == number - 1 and not LIST_ITEM.match(line)
                                           and not DOCS_ONLY.match(line))):
            # A nested list item is a detail; a wrapped line continues the row's own text, also without an indent right
            # after the row's last line (a lazy continuation; not after a fence or a quote, nor "docs only")
            row["last"] = number
            if LIST_ITEM.match(line):
                row["details"].append(line.strip())
            elif row["details"]:
                row["details"][-1] += " " + line.strip()
            else:
                row["text"] += " " + line.strip()
        elif line.strip():
            row = None
            if DOCS_ONLY.match(line):
                docs_only = True
            else:
                prose.append((number, line.strip()))
    return found, docs_only, rows, prose


def evidence_source(i):
    if i["status"] == "manual":
        return "person"
    if i["status"] in ("missing", "not-run"):
        return "none"   # the evidence says what was looked for, not what was observed
    local = bool(re.search(r"on a Mac|a local result for", i["evidence"]))
    github = bool(re.search(r"https://", i["evidence"]))
    return "local and GitHub" if local and github else "local" if local else "GitHub" if github else "none"


# The groups of items that are checks (not the selection, the pull request's state or a check of a person)
CHECK_GROUPS = ("required", "ci", "run", "merge")
VERDICTS = {"passed": "supported", "failed": "conflicting-result", "cancelled": "conflicting-result",
            "stale": "stale-evidence", "pending": "pending", "missing": "no-evidence", "not-run": "no-evidence",
            "manual": "needs-a-person", "blocked": "conflicting-result"}


def audit_body(plan, planner):
    """The claims of the section "How it was checked" of the description, each against the plan's evidence for the
    head. Advisory: it never changes the plan, and text of the description never counts as evidence."""
    first, last = planner.first_pull or {}, planner.last_pull or {}
    audit = {"schema": 1, "advisory": True, "status": "", "section": False, "docs_only": False, "rows": 0,
             "findings": []}
    if plan["status"] == "head-changed":
        return dict(audit, status="discarded",
                    note="the head changed: a description read for another commit is not audited")
    base_of = lambda pr: ((pr.get("base") or {}).get("ref"), (pr.get("base") or {}).get("sha"))
    if (first.get("body") or "") != (last.get("body") or "") or base_of(first) != base_of(last):
        return dict(audit, status="read-changed",
                    note="the description or the base changed while the plan was read: plan again")
    head, short = plan["head"], plan["head"][:12]
    found, docs_only, rows, prose = section_rows(first.get("body") or "")
    audit.update(section=found, docs_only=docs_only, rows=len(rows))
    if not found:
        return dict(audit, status="no-section", note="the description has no section \"How it was checked\"")
    items = {i["id"]: i for i in plan["items"]}
    names = set(checks_for_change.CHECKS)
    required = set(plan.get("required") or [])
    findings = audit["findings"]

    def finding(row, kind, check, item_id, claim, evidence, next_step, source=None):
        findings.append({"row": row["row"] if row else None, "line": row["line"] if row else None, "check": check,
                         "item": item_id, "finding": kind, "claim": claim[:200], "evidence": evidence,
                         "evidence_from": source or (evidence_source(items[item_id]) if item_id in items else "none"),
                         "next": next_step})

    def sources_of(compared):
        found = sorted({evidence_source(i) for i in compared} - {"none"})
        return " and ".join(found) or "none"

    def item_of(check):
        if check in ("swift-test", "links"):
            return "macos-unit-tests"
        for key in (f"required:{check}", f"run:{check}", f"ci:{check}", f"merge:{check}", f"manual:{check}"):
            if key in items:
                return key
        return None

    def claims_nothing(row):
        """An unchecked or deferred task, what was not run, or a task nested under "Not run" (a ticked task under an
        unticked label still claims)."""
        if not row["checked"]:
            return True
        while row:
            if NOT_RUN_ROW.match(row["text"]):
                return True
            row = row["parent"]
        return False

    for row in rows:
        if claims_nothing(row):
            continue
        text = row["text"]
        if DOCS_ONLY.match(text):
            docs_only = audit["docs_only"] = True   # "- [x] Docs only": the response, ticked
            continue
        whole = " ".join([text] + row["details"])
        holes = [m.group(0) for m in NAMED_PLACEHOLDER.finditer(whole)]
        holes += [m.group(0) for p in PLACEHOLDERS for m in p.finditer(CODE.sub(" ", whole))]
        if EMPTY_LABEL.match(text) and not row["details"] and not row["children"]:
            holes.append("nothing after the template's label")
        if holes:
            # Flagged, and the row's claims are still compared with the evidence below
            finding(row, "placeholder", None, None, text, f"unresolved: {', '.join(dict.fromkeys(holes))}",
                    f"replace it with the result line of a run at {short}, or uncheck the row")
        if GATES_ROW.match(text):
            continue
        # The row's own text and each of its nested items (a list of checks under the template's label) claim
        # One claim per item of the plan (swift-test and links are both the unit tests), with every commit that the
        # parts claiming it name
        claims = {}
        for part in [text] + row["details"]:
            # A nested item claims the check it starts with ("- `fixture`: 48 of 48"), not one its prose mentions
            lead = len(LIST_ITEM.match(part).group(0)) if part is not text and LIST_ITEM.match(part) else None
            mentions = sorted(mentioned_checks(part, names, required), key=lambda mention: mention[1])
            starts = sorted({position for _, position, _, _ in mentions})
            # In a list of checks, what is said after the last one is said of all ("`fixture`, `init`: not run")
            denied = {}
            for index in range(len(mentions) - 1, -1, -1):
                _, position, after, _ = mentions[index]
                following = mentions[index + 1] if index + 1 < len(mentions) else None
                listed = following and re.fullmatch(r"(?:\s*(?:,|/|&|\band\b|\bor\b))*\s*", part[after:following[1]],
                                                    re.IGNORECASE)
                denied[index] = negated(part, position, after) or bool(listed and denied[index + 1])
            # ...and what is said before the first is said of the rest ("Skipped `fixture`, `init` and `muter`")
            for index in range(len(mentions) - 1):
                after, following = mentions[index][2], mentions[index + 1][1]
                plain = CODE.sub(lambda m: " " * len(m.group(0)), part)
                own_pass = PASSED.search(plain, mentions[index + 1][2],
                                         clause_bounds(part, mentions[index + 1][1])[1])
                if denied[index] and not own_pass and re.fullmatch(r"(?:\s*(?:,|/|&|\band\b|\bor\b))*\s*",
                                                                   part[after:following], re.IGNORECASE):
                    denied[index + 1] = True
            for index, (check, position, after, bare) in enumerate(mentions):
                if lead is not None and position != lead:
                    continue
                # A bare name in code (`init`, `release`) is a check only as one: at the start of a nested item, in
                # the template's row of checks, before a colon or a parenthesis, or with a pass in its clause
                if bare and lead is None and not (
                        re.match(r"^\W*the checks for this kind of change\b", part, re.IGNORECASE)
                        or re.match(r"\s*[:(]", part[after:])
                        or PASSED.search(CODE.sub(lambda m: " " * len(m.group(0)), part), after,
                                         clause_bounds(part, position)[1])):
                    continue
                if not denied[index]:
                    claim = claims.setdefault(item_of(check) or check, [check, part, []])
                    # The commits said between this mention and the next one (the first mention also takes the text
                    # before it): two checks of one row may name two commits
                    later = [p for p in starts if p > position]
                    near = part[0 if position == starts[0] else position:later[0] if later else len(part)]
                    claim[2] += [sha for sha in claimed_commits(near) if sha not in claim[2]]
        for check, part, commits in claims.values():
            others = [sha for sha in commits if not head.startswith(sha)]
            revision = ("ambiguous" if len(commits) > 1 and others else
                        f"another commit ({others[0]})" if others else "")
            item_id, source = item_of(check), None
            if item_id:
                i = items[item_id]
                kind, evidence = VERDICTS.get(i["status"], "no-evidence"), f"{i['status']}: {i['evidence']}"
                next_step = i["next"]
            else:
                # A check the plan does not need: only a matching result for the head counts
                statuses, words = planner.local_evidence(check)
                status = combine(statuses)
                kind = "supported" if status == "passed" else "unverified" if status == "missing" else VERDICTS[status]
                source = "local" if statuses else "none"
                evidence = (f"not needed by the plan; {'; '.join(words) or 'no local result for it'}")
                next_step = "" if kind == "supported" else (
                    f"give its result at {short} with --local, or say in the row which commit it ran on")
            if kind == "no-evidence":
                evidence += " (no result was found for the head; that is not a failure)"
                next_step = next_step or f"run it at {short} and give the result, or uncheck the row"
            if revision and kind == "supported":
                kind = "ambiguous-commit" if revision == "ambiguous" else "other-commit"
                next_step = (f"the row names {revision}, not the head {short}: say which commit was tested, "
                             "or run it again at the head")
            elif revision:
                evidence += f"; the row names {revision}, not the head"
            finding(row, kind, check, item_id, part, evidence, next_step, source)

    # A claim that everything passed: every item of the plan that did not pass
    if docs_only:
        # "docs only" is no claim of a check, but it is one about the change: the plan says what the change needs
        groups = (plan.get("selection") or {}).get("groups") or {}
        needed = [c["name"] for kind in ("run", "merge", "manual") for c in groups.get(kind) or []]
        needed += ["swift-test"] if any(c["name"] == "swift-test" for c in groups.get("ci") or []) else []
        if needed:
            open_items = [i for i in plan["items"] if i["status"] != "passed" and i["group"] in CHECK_GROUPS]
            finding({"row": None, "line": None}, "docs-only-claim", None, None, "docs only",
                     f"the change needs {', '.join(needed)}"
                     + ("; not passed at the head: " + "; ".join(f"{i['id']} {i['status']}" for i in open_items)
                        if open_items else ""),
                     "replace \"docs only\" with the checks of the template and their results")

    claiming = [r for r in rows if not claims_nothing(r)]
    sentences = [(row, part) for row in claiming for part in [row["text"]] + row["details"]]
    sentences += [({"row": None, "line": number}, line) for number, line in prose]
    for row, text in sentences:
        # "All other checks passed", "except `fixture`, all checks passed": a claim about some checks, which ones the
        # sentence says in words the audit does not read
        if re.search(r"\b(?:other|others|remaining|rest|except|excepting|apart from|aside from|besides|but for)\b", text,
                     re.IGNORECASE):
            continue
        claimed = [m.group(0) for p in BROAD for m in p.finditer(text) if not negated(text, m.start())]
        # "All required checks" is about the required checks; "CI is green", "all CI jobs" or "all jobs" about the
        # required checks and CI's jobs; "all checks" about every check of the plan. Items that are no check (the
        # selection, the pull request's state, a check that needs a person) are not compared with a claim of passes.
        # Each claim of a sentence has its own scope; the widest decides.
        scopes = {"required" if re.search(r"\brequired\b", said, re.IGNORECASE) else
                  "ci" if re.search(r"\b(?:CI|GitHub|jobs?)\b", said, re.IGNORECASE) else "all" for said in claimed}
        if not scopes:
            continue
        scope = "all" if "all" in scopes else "ci" if "ci" in scopes else "required"
        open_items = [i for i in plan["items"] if i["status"] != "passed" and i["group"] in CHECK_GROUPS
                      and (scope == "all" or i["group"] == "required" or (scope == "ci" and i["group"] == "ci"))]
        compared = [i for i in plan["items"] if i["group"] in CHECK_GROUPS
                    and (scope == "all" or i["group"] == "required" or (scope == "ci" and i["group"] == "ci"))]
        what = {"required": "required check", "ci": "required check or CI job", "all": "check"}[scope]
        if open_items:
            finding(row, "broad-claim", None, None, text,
                    "not passed at the head: " + "; ".join(f"{i['id']} {i['status']}" for i in open_items),
                    "say which checks passed, or wait for the items above (see the plan's Next)", sources_of(open_items))
        elif not compared:
            finding(row, "unverified", None, None, text, f"the plan has no {what} to compare the claim with",
                    "name the checks that passed instead")
        elif scope == "all" and [i for i in plan["items"] if i["status"] != "passed" and i["group"] not in CHECK_GROUPS]:
            # Every check passed, but what needs a person (a check of a person, the selection itself) is not observed
            unseen = [i for i in plan["items"] if i["status"] != "passed" and i["group"] not in CHECK_GROUPS]
            finding(row, "unverified", None, None, text,
                    f"every check of the plan passed at {short}, but these are not observed: "
                    + "; ".join(f"{i['id']} {i['status']}" for i in unseen),
                    "say which checks passed, and how each of the items above was confirmed", sources_of(compared))
        else:
            # Only the items of the claim's scope: others of the plan may still be missing
            finding(row, "supported", None, None, text,
                    f"every {what} of the plan passed at {short}: " + ", ".join(i["id"] for i in compared), "",
                    sources_of(compared))
    if any(f["finding"] != "supported" for f in findings):
        audit["status"] = "findings"
    elif findings or docs_only:
        audit["status"] = "clean"
    else:
        # Nothing was read as a claim: that says nothing about the checks
        audit.update(status="no-claims", note="no ticked row named a check or said that all checks passed (a row "
                                              "claims only when ticked, and names a check as described in "
                                              "docs/development/pr-description-audit.md)")
    return audit


def audit_markdown(audit):
    lines = ["", "### Claims in the description (advisory)", ""]
    if audit["status"] in ("discarded", "read-changed", "no-section"):
        return lines + [f"Not audited: {audit['note']}."]
    if audit["status"] == "no-claims":
        return lines + [f"{audit['rows']} row(s) read in \"How it was checked\"; no claim to compare: {audit['note']}."]
    open_findings = [f for f in audit["findings"] if f["finding"] != "supported"]
    supported = len(audit["findings"]) - len(open_findings)
    lines.append(f"{audit['rows']} row(s) read in "
                 f"\"How it was checked\"; {supported} claim(s) match evidence for the head"
                 + (", the rest below." if open_findings else ", nothing to correct.")
                 + " A result pasted in the description is not evidence; a claim without evidence is not a failure.")
    if open_findings:
        lines += ["", "| Row | Check | Finding | Evidence | Next |", "|---|---|---|---|---|"]
        for f in open_findings:
            lines.append(f"| {f['row'] or 'line ' + str(f['line'])} | {cell(f['item'] or f['check'] or '')} | "
                         f"**{f['finding']}** | {cell(f['evidence'])} | {cell(f['next'])} |")
    return lines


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
        unit_tests = plan.get("macosUnitTests")
        if unit_tests:
            lines += ["", "Verification line for the description (local and GitHub apart; a local pass does not change "
                          "GitHub's conclusion):", "", f"- {unit_tests['line']}"]
        if plan.get("release"):
            lines += ["", "Run by the release, not needed for this pull request: "
                          + ", ".join(f"`{n}`" for n in plan["release"]) + "."]
    if plan.get("warnings"):
        lines += ["", "Notes:"] + [f"- {w}" for w in plan["warnings"]]
    if plan.get("next"):
        lines += ["", "Next:"] + [f"- {n}" for n in plan["next"]]
    if "bodyAudit" in plan:
        lines += audit_markdown(plan["bodyAudit"])
    return "\n".join(lines)


# What --run runs: in the group `run`, the items without evidence for the head; the regressions likewise, except stale
# ones (a person decides whether a rebase needs them again). A failed or cancelled item is never run again here.
RUN_STATUSES = {"run": {"missing", "stale", "not-run"}, "merge": {"missing", "not-run"}}
# The item macos-unit-tests: swift-test runs when unit-tests has no run on the head or none that a runner took, and no
# local result of the head; stale is a result of another commit (a rebase), which says nothing of the head
UNIT_TEST_STATUSES = {"missing", "stale", "not-run"}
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


def runner_knows(directory, check):
    """Whether the scripts/run-checks.py of a checkout names `check` (an older one has no swift-test, and records no
    "since" for self-mutation)."""
    try:
        with open(os.path.join(directory, "scripts", "run-checks.py"), encoding="utf-8", errors="replace") as f:
            return f'"{check}"' in f.read()
    except OSError:
        return False


def to_run(plan):
    """(the checks to run, the items left and why) from a plan."""
    names, left = [], []
    for i in plan.get("items") or []:
        group = i["group"]
        if i["id"] == "macos-unit-tests":
            # Of the group "CI runs these", only this item: `swift test` on a Mac when unit-tests gave no evidence for
            # the head (no run, no runner took it, or only a result of another commit). Pending, failed and
            # cancelled stay: a local pass must not hide them
            if i["status"] in UNIT_TEST_STATUSES:
                if sys.platform == "darwin":
                    names.append("swift-test")
                else:
                    left.append("swift-test: the evidence of the macOS job unit-tests needs a Mac")
            elif i["status"] != "passed":
                left.append(f"swift-test: unit-tests is {i['status']}, not run here" + (
                    " (wait for it)" if i["status"] == "pending" else
                    " (read why first; a local pass does not replace it)"))
            continue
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


def make_plan(args, source, head, local):
    """The plan of the head, with the audit of the description when --audit-body asks for it."""
    planner = Planner(source, args.pr, head, local, args.diff_file)
    plan = planner.make()
    if args.audit_body:
        plan["bodyAudit"] = audit_body(plan, planner)
    return plan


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
    plan = make_plan(args, source, head, read_local(files))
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
    if "swift-test" in names and not runner_knows(checkout, "swift-test"):
        names.remove("swift-test")
        left.append(f"swift-test: the scripts/run-checks.py of {checkout} cannot run it: rebase the branch on "
                    "origin/main")
    if "self-mutation" in names and not runner_knows(checkout, "since"):
        # An older run-checks.py records no "since", so its result could never count (other_base)
        names.remove("self-mutation")
        left.append(f"self-mutation: the scripts/run-checks.py of {checkout} does not record the commit it compared "
                    "with: rebase the branch on origin/main")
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
            # The wait for a slot can be long: the pull request may have moved on, or the checkout changed, meanwhile
            problem = checkout_problem(checkout, head)
            head_now = ((source.pull_head(args.pr) if problem is None else None) or "").lower()
            if problem is None and head_now != head:
                problem = f"the head of #{args.pr} is now {head_now[:12] or 'unknown'}, not {head[:12]}"
            if problem:
                say(f"not run: {problem} (read after the wait for a slot); plan the new head again")
                return 1
            status = subprocess.run(command, cwd=checkout, stdout=sys.stderr).returncode
        finally:
            subprocess.run([slot, "release"], stdout=sys.stderr)
        files = args.local + ([results] if os.path.exists(results) else [])
    plan = make_plan(args, source, head, read_local(files))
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
    parser.add_argument("--audit-body", action="store_true",
                        help="also compare the claims of the description's \"How it was checked\" with the evidence")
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
        plan = make_plan(args, source, head, local)
    except (Failure, OSError, json.JSONDecodeError, KeyError, TypeError, AttributeError) as error:
        print(f"verify-pr: {error}", file=sys.stderr)
        return 1
    print(json.dumps(plan, indent=1) if args.json else markdown(plan))
    return 1 if plan["status"] == "head-changed" else 0


if __name__ == "__main__":
    sys.exit(main())
