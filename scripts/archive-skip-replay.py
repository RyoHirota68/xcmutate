#!/usr/bin/python3
"""Replays a proposed rule for leaving out the two Linux release archive jobs of ci.yml, without changing any job.

    scripts/archive-skip-replay.py --merged 20                       # the 20 pull requests merged last
    scripts/archive-skip-replay.py --pr 294 --pr 291 --json out.json
    scripts/archive-skip-replay.py --base origin/main --head HEAD     # one diff of a clone, no GitHub

The jobs `linux-archive (swift 6.3)` and `linux-archive (swift 6.4)` build the release archive with
scripts/make-linux-release.sh and install and run it with the action's steps, on every pull request. This script
only measures which pull requests would not have needed them; it decides nothing for CI, and the jobs keep running.

The diff that a rule looks at is the one a check in the pull request would see: from the merge base of the base
branch and the commit that CI ran on, to that commit (`git diff --no-renames --name-status`). A rename counts as the
deletion of the old path and the addition of the new one, so moving a file from Sources/ to Tests/ touches Sources/.
The base is the base commit that GitHub gives for the pull request (the tip of its base branch when the pull request
was last updated), whatever way it was merged. A commit that is not in the clone is fetched from the remote by its id.

A pull request may leave out the archives under a rule only when every changed path is covered by the rule. These
always need both archives, with the path and the reason in the output:

- the diff cannot be read (a commit that cannot be fetched, no merge base, git failing) or is empty;
- the policy itself: this script, its fixtures and its tests;
- packaging inputs: what scripts/make-linux-release.sh builds, copies or runs (Package.swift, Package.resolved,
  Sources/, action/, action.yml, the script itself, LICENSE, THIRD_PARTY_NOTICES.md) and the workflows that run it;
- any other path that the rule does not name.

The rules (a path that ends in / covers everything under it):

- narrow: Tests/, docs/, changelog.d/, AGENTS.md, CONTRIBUTING.md, .claude/skills/change-to-main/SKILL.md;
- wide: the narrow rule and the maintenance scripts listed in WIDE_SCRIPTS below.

Why these do not reach the archive: the archive job runs `swift build -c release --product xcmutate`, which compiles
only the targets of Sources/; the test target is part of the package graph, but a change under Tests/ that breaks the
graph or the build breaks `swift build` in the required `linux` jobs as well. The archive holds the executable,
LICENSE and THIRD_PARTY_NOTICES.md, and the install and run steps read action/ and the pinned checkout of example 8,
not docs/ or the scripts above. docs/agent-guide.md is the source of a generated file of Sources/: a change to it
alone fails the comparison in repository-checks, and with the generated file it changes Sources/.

For each pull request it reads the ci.yml runs of the pull_request event of its branch whose commit belongs to the
pull request, or that ran from its repository while it was open and that GitHub lists for no other pull request (a
commit that a rebase or a force push replaced is no longer among its commits; the report counts these runs, the runs
of the branch name that it left out, and those it could not tell from another pull request's from the same branch),
and their jobs of every attempt (through scripts/ci-timing.py, which
classifies each job). A run is decided by the diff of its own commit. It reports, per rule:

- the pull requests whose last commit could leave out the archives, with the paths that decided each one;
- the runs that could have left them out, and the archive jobs of those runs that failed or hit their time limit (a
  failure that the rule would have hidden; a job stopped at its time limit can end as cancelled, and is told apart by
  its annotation), apart from those cancelled after their start for another reason (the annotation of a newer push's
  cancellation, or a run that ended well before the limit), and from those that cannot be told apart (a
  cancellation with neither, a job unfinished when read or whose times do not fit);
- the runner time of those archive jobs: execution only, from the start of a job to its end; queue time is not
  counted;
- per run, the time from its creation to the end of the last required job (time until required CI completed) and to
  the end of the last archive job, over all attempts. Merging waits only for the required jobs, so leaving out the
  archives shortens it only when they hold runners that the required jobs wait for, which this does not measure.

The required jobs are read from the branch protection of main, or given with --required.

API calls: one for the pull request, its commits (pages of 100), the ci.yml runs of its branch (pages of 100), the
jobs of each run (pages of 100), the pull requests from the same branch when a run lists none, and the annotations of each archive job cancelled after its start or failed without
a runner; --merged lists closed pull requests in pages of 100 (CI_TIMING_PAGE_SIZE makes the
pages smaller, as for scripts/ci-timing.py). --record FILE keeps the answers and the git results, and --replay FILE
answers from such a file (the tests use this); a git result that the file lacks counts as a diff that cannot be read.

Exit status: 0 report written, 1 a call to GitHub failed or a replayed answer for it is missing (except annotations:
without them the cause of a cancellation is not told apart, and the report says so), 2 usage.
"""

import argparse
import importlib.util
import json
import os
import statistics
import subprocess
import sys
import urllib.parse

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)


def _load_ci_timing():
    spec = importlib.util.spec_from_file_location("ci_timing", os.path.join(HERE, "ci-timing.py"))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


ct = _load_ci_timing()

ARCHIVE_JOB = "linux-archive"
NARROW = ["Tests/", "docs/", "changelog.d/", "AGENTS.md", "CONTRIBUTING.md", ".claude/skills/change-to-main/SKILL.md"]
WIDE_SCRIPTS = ["scripts/ci-timing.py", "scripts/fixtures/ci-timing/", "scripts/merge-when-ready.py",
                "scripts/checks-for-change.py", "scripts/compare-reports.py", "scripts/run-checks.py",
                "scripts/self-mutation-record.py", "scripts/self-mutation.sh", "scripts/check-agent-report.py",
                "scripts/verify-agent-report.sh"]
RULES = {"narrow": NARROW, "wide": NARROW + WIDE_SCRIPTS}
POLICY = ["scripts/archive-skip-replay.py", "scripts/fixtures/archive-skip/",
          "Tests/MutatorCoreTests/ArchiveSkipReplayTests.swift"]
PACKAGING = ["Package.swift", "Package.resolved", "Sources/", "action/", "action.yml", "scripts/make-linux-release.sh",
             "LICENSE", "THIRD_PARTY_NOTICES.md", ".github/workflows/ci.yml", ".github/workflows/release.yml"]
PR_FIELDS = ["number", "title", "html_url", "created_at", "closed_at", "merged_at", "merge_commit_sha"]
# Conclusions of an archive job that ran and did not pass: what a rule that leaves the job out would have hidden. A job
# that exceeds its timeout-minutes can also end as cancelled: then the annotation of the job says so
FAILED = {"failure", "timed_out"}
TIME_LIMIT = "exceeded the maximum execution time"
# The cause that concurrency gives a run that a newer push replaced ("The operation was canceled." alone names none:
# GitHub writes it for a stop at the time limit too)
CANCELLED_BY_NEWER = "higher priority waiting request"
# timeout-minutes of the job linux-archive in .github/workflows/ci.yml (ArchiveSkipReplayTests compares them): a job that
# ran a minute or more less than this did not stop at the limit
ARCHIVE_TIME_LIMIT = 45 * 60


def covered(path, patterns):
    return any(path.startswith(p) if p.endswith("/") else path == p for p in patterns)


def parse_name_status(text):
    """The paths of `git diff --name-status -z`: every path of every entry, both of a rename or a copy."""
    fields = text.split("\0")
    paths, i = [], 0
    while i < len(fields):
        status = fields[i]
        if not status:
            i += 1
            continue
        count = 2 if status[0] in "RC" else 1
        paths += fields[i + 1:i + 1 + count]
        i += 1 + count
    return list(dict.fromkeys(p for p in paths if p))


def decide(paths, rule, unavailable=None):
    """{"decision": "omit" or "build", "reasons": [{"path", "why"}]}. paths is None when the diff cannot be read."""
    if paths is None:
        return {"decision": "build", "reasons": [{"path": None, "why": f"diff unavailable: {unavailable}"}]}
    if not paths:
        return {"decision": "build", "reasons": [{"path": None, "why": "no changed path"}]}
    reasons = []
    for path in paths:
        if covered(path, POLICY):
            reasons.append({"path": path, "why": "the policy itself"})
        elif covered(path, PACKAGING):
            reasons.append({"path": path, "why": "packaging input"})
        elif not covered(path, RULES[rule]):
            reasons.append({"path": path, "why": "not covered by the rule"})
    if reasons:
        return {"decision": "build", "reasons": reasons}
    return {"decision": "omit", "reasons": [{"path": p, "why": "covered"} for p in paths]}


# --- git -------------------------------------------------------------------------------------------------------------

class Git:
    """git in this clone; its results are kept with the API answers by --record and read back by --replay."""

    def __init__(self, source, remote, clone=ROOT):
        self.source, self.remote, self.clone = source, remote, clone

    def _git(self, *args):
        result = subprocess.run(["git", "-C", self.clone, *args], capture_output=True, text=True)
        return result.returncode, result.stdout, (result.stderr or "").strip()

    def _answer(self, key, compute):
        if self.source.answers is not None:
            value = self.source.answers.get(key)
            if value is None:
                return {"error": "the replayed file has no git result for this"}
        else:
            value = compute()
        self.source.keep(key, value)
        return value

    def _have(self, sha):
        if self._git("cat-file", "-e", f"{sha}^{{commit}}")[0] == 0:
            return None
        code, _, err = self._git("fetch", "-q", "--no-tags", self.remote, sha)
        if code != 0 or self._git("cat-file", "-e", f"{sha}^{{commit}}")[0] != 0:
            return f"commit {sha[:12]} is not in the clone and cannot be fetched ({err or 'no such commit'})"
        return None

    def diff(self, base, head):
        """{"paths": [...]} or {"error": why}: the paths changed from the merge base of base and head to head."""
        def compute():
            for sha in (base, head):
                error = self._have(sha)
                if error:
                    return {"error": error}
            code, out, err = self._git("merge-base", base, head)
            if code != 0 or not out.strip():
                return {"error": f"no merge base of {base[:12]} and {head[:12]}"}
            merge_base = out.strip()
            code, out, err = self._git("diff", "--no-renames", "--name-status", "-z", merge_base, head)
            if code != 0:
                return {"error": f"git diff failed: {err}"}
            return {"merge_base": merge_base, "paths": parse_name_status(out)}
        return self._answer(f"git diff {base}...{head}", compute)


def local_diff(base, head, clone):
    """The diff of one pair of revisions of a clone, for --base/--head."""
    def rev(name):
        code = subprocess.run(["git", "-C", clone, "rev-parse", "--verify", f"{name}^{{commit}}"],
                              capture_output=True, text=True)
        return code.stdout.strip() if code.returncode == 0 else None
    b, h = rev(base), rev(head)
    if not b or not h:
        return {"error": f"cannot resolve {base if not b else head}"}
    return Git(_NoSource(), "origin", clone).diff(b, h)


class _NoSource:
    answers = None

    def keep(self, key, value):
        pass


# --- GitHub ----------------------------------------------------------------------------------------------------------

def required_jobs(source, given):
    if given:
        return given
    path = f"repos/{source.repo}/branches/main/protection/required_status_checks"
    try:
        answer = source.get(path)
    except ct.Failure as e:
        raise ct.Failure(f"{e}; give the required jobs with --required")
    names = sorted({c.get("context") for c in answer.get("checks") or [] if c.get("context")}
                   | set(answer.get("contexts") or []))
    source.keep(path, {"contexts": names})
    if not names:
        raise ct.Failure("the branch protection names no required checks; give them with --required")
    return names


def merged_pulls(source, count):
    """The count pull requests merged into main last. GitHub sorts closed pull requests by their last update, not by
    their merge, so pages are read until the last update on the page is older than the count-th newest merge (a pull
    request is updated when it is merged, so none further down was merged later)."""
    seen, merged, page = {}, [], 1
    while True:
        path = f"repos/{source.repo}/pulls?state=closed&base=main&sort=updated&direction=desc&per_page={ct.PAGE}&page={page}"
        answer = source.get(path) or []
        source.keep(path, [{"number": p["number"], "merged_at": p.get("merged_at"), "updated_at": p.get("updated_at")}
                           for p in answer])
        for p in answer:    # a listing that changes while it is read can show a pull request on two pages
            if p.get("merged_at"):
                seen[p["number"]] = p["merged_at"]
        merged = sorted(((m, n) for n, m in seen.items()), reverse=True)
        oldest_update = min((p.get("updated_at") or "" for p in answer), default="")
        if len(answer) < ct.PAGE or (len(merged) >= count and oldest_update < merged[count - 1][0]):
            break
        page += 1
    return [n for _, n in merged[:count]]


def pull(source, number):
    path = f"repos/{source.repo}/pulls/{number}"
    answer = source.get(path)
    kept = ct.pick(answer, PR_FIELDS)
    kept["head"] = {"sha": answer["head"]["sha"], "ref": answer["head"]["ref"],
                    "repo": {"full_name": (answer["head"].get("repo") or {}).get("full_name")}}
    kept["base"] = {"sha": answer["base"]["sha"], "ref": answer["base"]["ref"]}
    source.keep(path, kept)
    commits, page = [], 1
    while True:
        path = f"repos/{source.repo}/pulls/{number}/commits?per_page={ct.PAGE}&page={page}"
        batch = source.get(path) or []
        source.keep(path, [{"sha": c["sha"]} for c in batch])
        commits += [c["sha"] for c in batch]
        if len(batch) < ct.PAGE:
            break
        page += 1
    return kept, commits


def branch_runs(source, pr):
    """The ci.yml runs of the pull_request event of the pull request's branch name, with the repository each ran from
    and the pull requests GitHub lists for it (the list is empty for a run of a fork and once a pull request closed)."""
    query = urllib.parse.urlencode({"event": "pull_request", "branch": pr["head"]["ref"]})
    runs, page = {}, 1
    while True:
        path = f"repos/{source.repo}/actions/workflows/ci.yml/runs?{query}&per_page={ct.PAGE}&page={page}"
        answer = source.get(path) or {}
        # Kept in the shape of the API, so that a replayed answer reads the same
        batch = [dict(ct.pick(r, ct.RUN_FIELDS),
                      head_repository={"full_name": (r.get("head_repository") or {}).get("full_name")},
                      pull_requests=[{"number": p.get("number")} for p in r.get("pull_requests") or []])
                 for r in answer.get("workflow_runs") or []]
        source.keep(path, {"total_count": answer.get("total_count"), "workflow_runs": batch})
        for run in batch:
            runs.setdefault(run["id"], dict(run, head_repository=run["head_repository"]["full_name"],
                                            pull_requests=[p["number"] for p in run["pull_requests"]]))
        if len(batch) < ct.PAGE or len(runs) >= (answer.get("total_count") or 0):
            return list(runs.values())
        page += 1


def same_head_pulls(source, pr):
    """The other pull requests from the same branch of the same repository (for example one to another base branch),
    each with the time it was open."""
    owner = pr["head"]["repo"]["full_name"].split("/")[0]
    query = urllib.parse.urlencode({"state": "all", "head": f"{owner}:{pr['head']['ref']}"})
    others, page = [], 1
    while True:
        path = f"repos/{source.repo}/pulls?{query}&per_page={ct.PAGE}&page={page}"
        batch = [{"number": p["number"], "created_at": p.get("created_at"), "closed_at": p.get("closed_at")}
                 for p in source.get(path) or []]
        source.keep(path, batch)
        others += [p for p in batch if p["number"] != pr["number"]]
        if len(batch) < ct.PAGE:
            return others
        page += 1


def runs_of(source, pr, commits):
    """The ci.yml runs of the pull request, how many runs of its branch name were left out as another pull request's,
    and how many could be this one's or another's. A run is this pull request's when it was created while the pull
    request was open, from its repository; its commit may be one that a rebase or a force push replaced, which is no
    longer among the pull request's commits (such runs are marked). When the repository is gone (a deleted fork), no
    run can be told apart. GitHub lists the pull requests of a run only while they are open: when it lists another
    one, or when another pull request from the same branch was open when it was created, the run is counted as not
    told apart instead."""
    shas = set(commits) | {pr["head"]["sha"]}
    opened, closed = ct.when(pr.get("created_at")), ct.when(pr.get("closed_at"))
    repo = pr["head"]["repo"]["full_name"]    # None when the fork is gone
    others = None
    chosen, left_out, not_told_apart = [], 0, 0
    for run in branch_runs(source, pr):
        created = ct.when(run.get("created_at"))
        listed = run.get("pull_requests") or []
        same_repo = run.get("head_repository") == repo
        in_time = created and opened and opened <= created and (closed is None or created <= closed)
        if repo is None:
            # The fork is gone: neither its runs nor the other pull requests from its branch can be told
            not_told_apart += 1 if in_time else 0
            left_out += 0 if in_time else 1
            continue
        if not in_time or not same_repo:
            left_out += 1
            continue
        if set(listed) - {pr["number"]}:
            # Listed for another pull request (with this one or not: a pull request is no longer listed once closed),
            # while this one was open
            not_told_apart += 1
            continue
        # Even when it lists only this one: a pull request closed since is no longer listed
        if others is None:
            others = same_head_pulls(source, pr)
        if any(ct.when(o["created_at"]) and ct.when(o["created_at"]) <= created
               and (not o["closed_at"] or created <= ct.when(o["closed_at"])) for o in others):
            not_told_apart += 1
            continue
        chosen.append(dict(run, replaced_commit=run.get("head_sha") not in shas))
    return sorted(chosen, key=lambda r: (r.get("created_at") or "", r["id"])), left_out, not_told_apart


# --- measuring -------------------------------------------------------------------------------------------------------

def last_attempts(jobs):
    """Each job name's jobs of its last attempt."""
    latest = {}
    for job in jobs:
        latest[job["name"]] = max(latest.get(job["name"], 0), job.get("attempt") or 1)
    return [j for j in jobs if (j.get("attempt") or 1) == latest[j["name"]]]


def time_to(created, jobs, names):
    """Seconds from the run's creation to the end of the last of these jobs' last attempts; None unless each ended."""
    chosen = [j for j in last_attempts(jobs) if j["name"] in names]
    if not chosen or {j["name"] for j in chosen} != set(names) or any(not j.get("completed_at") for j in chosen):
        return None
    return ct.seconds(ct.when(created), max(ct.when(j["completed_at"]) for j in chosen))


def archive_outcome(source, job):
    """failed (a failure, or stopped at its time limit), cancelled (after its start, for another reason), unknown (a
    cancellation whose cause cannot be read, a job not finished when read, times that do not fit, another conclusion,
    a failure without a runner whose annotation does not say that no runner acquired it), or None (passed, skipped,
    or never started)."""
    if job["class"] == "skipped" or (job["class"] == "no-runner" and job["conclusion"] == "cancelled"):
        return None         # never started
    if job["class"] == "no-runner":
        # Ended without a runner: it never ran only when its annotation says that no runner acquired it
        messages = ct.annotations_of(source, {"id": job["id"]})
        return None if messages is not None and any(ct.NOT_ACQUIRED in m for m in messages) else "unknown"
    if job["conclusion"] in FAILED:
        return "failed"
    if job["conclusion"] == "success":
        return None
    if job["class"] != "assigned" or job["conclusion"] != "cancelled":
        return "unknown"    # unfinished, times that do not fit, or another conclusion (neutral, stale, ...)
    messages = ct.annotations_of(source, {"id": job["id"]}) or []
    if any(TIME_LIMIT in m for m in messages):
        job["conclusion"] = "cancelled at its time limit"
        return "failed"
    # Another cause only when it is seen: an annotation of a cancellation, or a run too short to reach the limit
    short = job["execution"] is not None and job["execution"] < ARCHIVE_TIME_LIMIT - 60
    return "cancelled" if short or any(CANCELLED_BY_NEWER in m for m in messages) else "unknown"


def measure_run(source, run, jobs, required):
    archives = [j for j in jobs if j["name"].startswith(ARCHIVE_JOB)]
    outcomes = {j["id"]: archive_outcome(source, j) for j in archives}
    archive_names = sorted({j["name"] for j in archives})
    return {
        "id": run["id"], "url": run.get("html_url"), "head_sha": run.get("head_sha"),
        "replaced_commit": run.get("replaced_commit", False),
        "created_at": run.get("created_at"), "attempts": run.get("run_attempt"), "conclusion": run.get("conclusion"),
        "archive_jobs": [{"id": j["id"], "name": j["name"], "attempt": j["attempt"], "class": j["class"],
                          "conclusion": j["conclusion"], "execution": j["execution"], "queue": j["queue"],
                          "url": j["url"]} for j in archives],
        "archive_execution": sum(j["execution"] or 0 for j in archives),
        "archive_failed": [j["id"] for j in archives if outcomes[j["id"]] == "failed"],
        "archive_cancelled": [j["id"] for j in archives if outcomes[j["id"]] == "cancelled"],
        "archive_unknown": [j["id"] for j in archives if outcomes[j["id"]] == "unknown"],
        "to_required": time_to(run.get("created_at"), jobs, required),
        "to_archives": time_to(run.get("created_at"), jobs, archive_names) if archive_names else None,
    }


def analyse(source, git, numbers, required):
    pulls = []
    for number in numbers:
        pr, commits = pull(source, number)
        base = pr["base"]["sha"]
        diffs = {}

        def decisions(head):
            if head not in diffs:
                d = git.diff(base, head)
                diffs[head] = {"merge_base": d.get("merge_base"), "paths": d.get("paths"), "error": d.get("error"),
                               "rules": {rule: decide(d.get("paths"), rule, d.get("error")) for rule in RULES}}
            return diffs[head]

        runs = []
        chosen, left_out, not_told_apart = runs_of(source, pr, commits)
        for run in chosen:
            jobs = [ct.classify(j, []) for j in ct.jobs_of(source, run)]
            measured = measure_run(source, run, jobs, required)
            decided = decisions(run["head_sha"])
            measured["rules"] = {rule: d["decision"] for rule, d in decided["rules"].items()}
            measured["diff_error"] = decided["error"]
            runs.append(measured)
        last = decisions(pr["head"]["sha"])
        pulls.append({"number": number, "title": pr.get("title"), "url": pr.get("html_url"),
                      "merged_at": pr.get("merged_at"), "base": base, "head_sha": pr["head"]["sha"],
                      "runs_left_out": left_out, "runs_not_told_apart": not_told_apart, "merge_base": last["merge_base"], "paths": last["paths"], "diff_error": last["error"],
                      "rules": last["rules"], "runs": runs})
    return pulls


def median(values):
    values = [v for v in values if v is not None]
    return statistics.median(values) if values else None


def totals(pulls):
    runs = [r for p in pulls for r in p["runs"]]
    out = {"pulls": len(pulls), "runs": len(runs), "runs_on_replaced_commits": sum(r["replaced_commit"] for r in runs),
           "runs_left_out": sum(p["runs_left_out"] for p in pulls),
           "runs_not_told_apart": sum(p["runs_not_told_apart"] for p in pulls),
           # Decided as needing the archives only because their diff could not be read: what they would hide is unknown
           "runs_without_diff": [{"run": r["id"], "error": r["diff_error"],
                                  "failed": r["archive_failed"], "not_told_apart": r["archive_unknown"]}
                                 for r in runs if r["diff_error"]],
           "archive_jobs": sum(len(r["archive_jobs"]) for r in runs),
           "archive_execution": sum(r["archive_execution"] for r in runs),
           "median_to_required": median(r["to_required"] for r in runs),
           "median_to_archives": median(r["to_archives"] for r in runs), "rules": {}}
    for rule in RULES:
        eligible = [p for p in pulls if p["rules"][rule]["decision"] == "omit"]
        omitted = [r for r in runs if r["rules"][rule] == "omit"]
        out["rules"][rule] = {
            "eligible_pulls": [p["number"] for p in eligible],
            "omitted_runs": len(omitted),
            "omitted_archive_jobs": sum(len(r["archive_jobs"]) for r in omitted),
            "omitted_archive_execution": sum(r["archive_execution"] for r in omitted),
            "hidden_failures": [{"run": r["id"], "job": j["id"], "name": j["name"], "conclusion": j["conclusion"],
                                 "url": j["url"]}
                                for r in omitted for j in r["archive_jobs"] if j["id"] in r["archive_failed"]],
            # Cancelled after their start for another reason (a newer push), or one that could not be read
            "cancelled_archive_jobs": sum(len(r["archive_cancelled"]) for r in omitted),
            # Neither passed nor told apart: a cancellation whose annotations could not be read, or inconsistent times
            "unknown_archive_jobs": [{"run": r["id"], "job": j["id"], "name": j["name"], "conclusion": j["conclusion"],
                                      "url": j["url"]}
                                     for r in omitted for j in r["archive_jobs"] if j["id"] in r["archive_unknown"]],
            "median_to_required": median(r["to_required"] for r in omitted),
            "median_to_archives": median(r["to_archives"] for r in omitted),
            "archives_ended_after_required": sum(1 for r in omitted if r["to_required"] is not None
                                                 and r["to_archives"] is not None
                                                 and r["to_archives"] > r["to_required"]),
        }
    return out


# --- output ----------------------------------------------------------------------------------------------------------

def why(decision):
    if decision["decision"] == "omit":
        return f"omit ({len(decision['reasons'])} covered paths)"
    shown = [f"{r['why']}: `{r['path']}`" if r["path"] else r["why"] for r in decision["reasons"][:3]]
    more = len(decision["reasons"]) - 3
    return "build: " + "; ".join(shown) + (f"; {more} more" if more > 0 else "")


def markdown(scope, required, pulls, total):
    d = ct.duration
    out = [f"# Linux archive jobs that a rule could leave out: {scope}", "",
           f"{total['pulls']} pull requests, {total['runs']} ci.yml runs of the pull_request event "
           f"({total['runs_on_replaced_commits']} of them on a commit that a rebase or force push replaced; "
           f"{total['runs_left_out']} runs of the same branch names left out as another pull request's, and "
           f"{total['runs_not_told_apart']} left out because they could be this one's or another's), "
           f"{total['archive_jobs']} archive jobs with {d(total['archive_execution'])} of execution "
           f"(queue time not counted). Required jobs: {', '.join(required)}. "
           f"{len(total['runs_without_diff'])} runs had a diff that could not be read: no rule decides them.", "",
           "## Rules", "",
           "Times: median over the runs, from the run's creation to the end of the last required job and of the last "
           "archive job (all attempts).", "",
           "| Rule | Eligible pull requests | Runs | Archive jobs left out | Their execution | Failed archive jobs "
           "left out | Cancelled ones left out | Ones not told apart | To required | To archives | "
           "Archives ended after required |",
           "| --- | --- | ---: | ---: | --- | ---: | ---: | ---: | --- | --- | ---: |"]
    for rule, t in total["rules"].items():
        eligible = ", ".join(f"#{n}" for n in t["eligible_pulls"]) or "none"
        out.append(f"| {rule} | {len(t['eligible_pulls'])} of {total['pulls']}: {eligible} | {t['omitted_runs']} | "
                   f"{t['omitted_archive_jobs']} | {d(t['omitted_archive_execution'])} | {len(t['hidden_failures'])} | "
                   f"{t['cancelled_archive_jobs']} | {len(t['unknown_archive_jobs'])} | "
                   f"{d(t['median_to_required'])} | {d(t['median_to_archives'])} | "
                   f"{t['archives_ended_after_required']} |")
    out.append(f"| all runs | | {total['runs']} | {total['archive_jobs']} | {d(total['archive_execution'])} | | | | "
               f"{d(total['median_to_required'])} | {d(total['median_to_archives'])} | |")
    hidden = [(rule, h) for rule, t in total["rules"].items() for h in t["hidden_failures"]]
    if hidden:
        out += ["", "## Failed archive jobs that a rule would have left out", "", "| Rule | Run | Job | Conclusion |",
                "| --- | --- | --- | --- |"]
        out += [f"| {rule} | {h['run']} | [{h['name']}]({h['url']}) | {h['conclusion']} |" for rule, h in hidden]
    unknown = [(rule, h) for rule, t in total["rules"].items() for h in t["unknown_archive_jobs"]]
    if unknown:
        out += ["", "## Archive jobs left out whose result is not told apart", "",
                "Cancelled jobs whose annotations could not be read (a time limit or another cause), and jobs whose "
                "times do not fit: each may be a failure that the rule would have hidden.", "",
                "| Rule | Run | Job | Conclusion |", "| --- | --- | --- | --- |"]
        out += [f"| {rule} | {h['run']} | [{h['name']}]({h['url']}) | {h['conclusion']} |" for rule, h in unknown]
    if total["runs_without_diff"]:
        out += ["", "## Runs whose diff could not be read", "",
                "Counted as needing the archives, so their archive jobs are in no rule's figures; a rule might have "
                "left them out.", "", "| Run | Why | Failed archive jobs | Not told apart |", "| --- | --- | --- | --- |"]
        out += [f"| {r['run']} | {r['error']} | {', '.join(map(str, r['failed'])) or 'none'} | "
                f"{', '.join(map(str, r['not_told_apart'])) or 'none'} |" for r in total["runs_without_diff"]]
    out += ["", "## Pull requests", "",
            "The decision for the last commit; the paths shown are those that decided it (at most three).", "",
            "| Pull request | Changed paths | narrow | wide | Runs | Archive execution | To required | To archives |",
            "| --- | ---: | --- | --- | ---: | --- | --- | --- |"]
    for p in pulls:
        runs = p["runs"]
        changed = len(p["paths"]) if p["paths"] is not None else "—"
        out.append(f"| [#{p['number']}]({p['url']}) | {changed} | {why(p['rules']['narrow'])} | "
                   f"{why(p['rules']['wide'])} | {len(runs)} | {d(sum(r['archive_execution'] for r in runs))} | "
                   f"{d(median(r['to_required'] for r in runs))} | {d(median(r['to_archives'] for r in runs))} |")
    return "\n".join(out) + "\n"


def local_report(base, head, clone):
    diff = local_diff(base, head, clone)
    result = {"base": base, "head": head, "merge_base": diff.get("merge_base"), "paths": diff.get("paths"),
              "error": diff.get("error"),
              "rules": {rule: decide(diff.get("paths"), rule, diff.get("error")) for rule in RULES}}
    return result


def main(argv=None):
    parser = argparse.ArgumentParser(description="Which pull requests a rule could exempt from the Linux archive "
                                                 "jobs, and what that would save (read-only).")
    parser.add_argument("--repo", help="OWNER/NAME (default: the repository of the current directory)")
    parser.add_argument("--pr", action="append", type=int, help="a pull request number (repeatable)")
    parser.add_argument("--merged", type=int, metavar="N", help="the N pull requests merged into main last")
    parser.add_argument("--required", action="append", metavar="JOB",
                        help="a required job name (repeatable; default: the branch protection of main)")
    parser.add_argument("--base", help="with --head: classify the diff of two revisions of this clone, no GitHub")
    parser.add_argument("--head", help="see --base")
    parser.add_argument("--clone", default=ROOT, help="the git clone to read diffs in (default: this repository)")
    parser.add_argument("--remote", default="origin", help="the remote to fetch missing commits from (default origin)")
    parser.add_argument("--json", metavar="FILE", help="also write the figures as JSON ('-': to standard output, no Markdown)")
    parser.add_argument("--record", metavar="FILE", help="keep the answers and git results in FILE")
    parser.add_argument("--replay", metavar="FILE", help="answer from FILE (written by --record) instead of GitHub and git")
    args = parser.parse_args(argv)
    if bool(args.base) != bool(args.head):
        parser.error("--base and --head go together")
    if args.base:
        if args.pr or args.merged or args.replay or args.record:
            parser.error("--base/--head classify one local diff: no --pr, --merged, --record or --replay")
        result = local_report(args.base, args.head, args.clone)
        if args.json:
            data = json.dumps(result, indent=1)
            if args.json == "-":
                print(data)
                return 0
            with open(args.json, "w") as f:
                f.write(data + "\n")
        for rule, decision in result["rules"].items():
            print(f"{rule}: {decision['decision']}")
            for r in decision["reasons"]:
                print(f"  {r['why']}: {r['path']}" if r["path"] else f"  {r['why']}")
        return 0
    if not args.pr and not args.merged:
        parser.error("give --pr, --merged, or --base and --head")
    try:
        source = ct.Source(args.repo, replay=args.replay)
        git = Git(source, args.remote, args.clone)
        required = required_jobs(source, args.required)
        numbers = list(dict.fromkeys((merged_pulls(source, args.merged) if args.merged else []) + (args.pr or [])))
        pulls = analyse(source, git, numbers, required)
    except ct.Failure as e:
        print(f"archive-skip-replay: {e}", file=sys.stderr)
        return 1
    if args.record:
        source.write(args.record)
    scope = f"{source.repo}, " + (f"the {args.merged} pull requests merged last" if args.merged else "")
    scope += (" and " if args.merged and args.pr else "") + (", ".join(f"#{n}" for n in args.pr) if args.pr else "")
    total = totals(pulls)
    if args.json:
        data = json.dumps({"scope": scope, "required": required, "totals": total, "pulls": pulls}, indent=1)
        if args.json == "-":
            print(data)
            return 0
        with open(args.json, "w") as f:
            f.write(data + "\n")
    sys.stdout.write(markdown(scope, required, pulls, total))
    return 0


if __name__ == "__main__":
    sys.exit(main())
