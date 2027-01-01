#!/usr/bin/python3
"""Watches one run of regressions.yml (all fixtures, started by hand) and says whether it passed, failed, or failed only
because GitHub never gave a macOS job a runner; with --retry-unassigned it runs the failed jobs again in that last case.

    scripts/watch-regressions.py <run id> --head <full SHA>                      # waits for the attempt, shows the decision
    scripts/watch-regressions.py <run id> --head <full SHA> --retry-unassigned   # and runs the missing jobs again
    scripts/watch-regressions.py <run id> --head <full SHA> --attempt 1          # the decision on a past attempt

Run it from a trusted checkout (a clone of `main`), with the GitHub login you already use: it reads through `gh api`
(GET only) and its only write is `gh run rerun <run id> --failed`, with --retry-unassigned. It never checks out,
builds or runs anything of the branch that the run checks, and needs no new permission in CI. Without --repo, the
repository is that of the clone the script is in.

--head is the full SHA that the run must check: the pushed head of the pull request's branch, or the release candidate
on `main`. The script stops when the run, the job `plan` (its line "checking <sha>") or the branch or tag on GitHub
names another commit.

What it decides, for the latest attempt of the run once it has ended (or for --attempt N):

- **passed**: the run succeeded and its job `regressions`, which checks that every planned fixture passed exactly once,
  passed. Exit 0.
- **missing runner**: the run failed, and every job that did not pass is explained by a macOS job that never ran:
  - the job `build` or a batch job `regressions (<n>: ...)` completed (cancelled or failed) with neither a runner nor a
    step, and one of its annotations says "The job was not acquired by Runner" (as `scripts/ci-timing.py` and
    `scripts/verify-pr.py` count it: a job cancelled by hand before it started looks the same without that annotation);
  - a batch job skipped because the build did not run (the matrix of a skipped build is never expanded);
  - the job `regressions` failed, and its log says why: planning passed, and its only problems are "<fixture>: no
    result" for exactly the fixtures of the missing build (all of them) or of the missing batches (from the plan's lines
    "batch <n>: <fixtures>").
  Exit 3 without --retry-unassigned.
- **stop**: anything else, with the link of the job to look at: a build or test failure, a job that started and was
  cancelled or timed out, a job without a runner whose annotations do not say why or cannot be read, a log that does
  not show the reason, a failed `plan` (a refused input), a cancelled run, a run of one fixture (titled
  "(only <fixture>)", or a plan with a line "only <fixture>"), a --head that changes regressions.yml or
  scripts/regression-batches.py since the default branch (the run then used the branch's own job `regressions` and
  check, which `scripts/verify-pr.py` does not count either; also when the run passed), another workflow, repository or event than a
  `workflow_dispatch` of regressions.yml, another commit, an artifact that the jobs run again would need and that has
  expired or expires within an hour (`xcmutate` of a build that passed, `regression-results-<n>` of a batch that
  passed), or an unexpected job. Exit 1.

With --retry-unassigned, after the decision **missing runner** it waits a delay (--delays, default 1m,5m: the first
retry after one minute, the second after five; the last delay is used again for more), reads everything again,
checks that the run is still that attempt, completed and failed, and that the branch still points at --head, decides
again, and only then runs `gh run rerun <run id> --failed`: GitHub runs again the jobs that failed or were cancelled,
and the jobs that depend on them (the job `regressions`, and the batches after a missing build); the jobs that passed
keep their results. It then waits for the new attempt to appear (up to --start-timeout seconds) and to end, and
decides again. At most --retries (default 2) attempts follow the first: the limit counts every attempt after the first
(`run_attempt - 1`), also those of an earlier watcher or started by hand, so starting the script again does not reset
it. While it runs, a lock file (in the directory that WATCH_REGRESSIONS_LOCK_DIR names, default the temporary
directory) stops a second watcher of the same run on this Mac. When the run has a newer attempt at the recheck (a
retry started by hand), it runs nothing and follows that attempt instead.

A run that it retried and that then passed passed because the job `regressions` of the new attempt checked every
planned fixture again; the script never reports a failed run as passed.

At the end it prints, per attempt, the time from the end of the previous attempt to the start of the next one (the
gap that a retry shortens) apart from the queue time of each macOS job (from its creation to its start: the wait for a
runner). Jobs that a rerun copied from the previous attempt are left out of the queue times.

--json FILE (or -) writes the decisions, the retries and the times for programs. --record FILE keeps the answers it
read (only the lines of logs that it uses), and --replay FILE answers from such a file instead of GitHub; with
--replay nothing is run again. scripts/fixtures/watch-regressions has the recording of the run of the pull request
#275 whose build got no runner.

Polling: reading the run is one API call; a decision reads the attempt's jobs, the annotations of jobs without a
runner, the logs of `plan` and `regressions`, the artifacts and the branch, about seven calls. Keep --interval at
several minutes (default 300 s): GitHub allows 5,000 calls an hour for an account, shared by everything that uses it.

Exit status: 0 passed, 1 stopped (the message says why), 2 usage, 3 failed only for a missing runner and not retried
(without --retry-unassigned, or with --attempt), 4 still running (--no-wait).
"""

import argparse
import datetime
import errno
import fcntl
import json
import os
import re
import subprocess
import sys
import tempfile
import time
import urllib.parse

WORKFLOW_PATH = ".github/workflows/regressions.yml"
NOT_ACQUIRED = "not acquired by Runner"
SUMMING = "regressions"
BATCH = re.compile(r"^regressions \((\d+): .+\)$")
UNEXPANDED = "regressions (${{ matrix.batch.label }})"
ARTIFACT_MARGIN = 3600          # an artifact that expires within this many seconds counts as expired
PAGE = 100
REPO_DIR = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
# A branch that changes these runs its own job `regressions` and its check: its result is not evidence (as in
# scripts/verify-pr.py)
DECIDING = (WORKFLOW_PATH, "scripts/regression-batches.py")
COMPARE_FILES_MAX = 300         # GitHub's compare lists at most this many files
# The lines of the logs of `plan` and `regressions` that the decision uses; --record keeps only these
LOG_PREFIX = re.compile(r"^\ufeff?\d{4}-\d\d-\d\dT[0-9:.]+Z ")
CHECKING = re.compile(r"^checking ([0-9a-f]{40})\b")
PLAN_BATCH = re.compile(r"^batch (\d+): (.+?) \(about ")
ONLY = re.compile(r"^only (\S+): a run to look into one fixture")
PLANNING = re.compile(r"^planning: (\S+); build: (\S+); the batches: (\S+)$")
NOT_PASSED = "not passed: "
NO_RESULT = re.compile(r"^(\S+): no result$")
KEPT = [CHECKING, PLAN_BATCH, ONLY, PLANNING, re.compile(r"^not passed: "), re.compile(r"^all \d+ planned fixture")]
# gh 2.102 and later refuse to print a text answer that holds terminal escape sequences (a job's log holds the colors
# of the script of each step) and exit 1 unless given this flag; an older gh does not know it and answers "unknown
# flag" (#678). The text is then the same as an older gh printed: the patterns above read it as before.
ALLOW_ESCAPES = "--allow-escape-sequences"


class Stop(Exception):
    """Something that a person has to look at."""

    def __init__(self, message, link=None):
        super().__init__(message)
        self.link = link


class Usage(Exception):
    pass


# --- reading GitHub ------------------------------------------------------------------------------------------------

class Source:
    """Answers API paths from `gh api` (GET), or from a file that --record wrote; runs `gh run rerun`."""

    def __init__(self, repo, gh, replay=None):
        self.gh = gh
        self.escapes = True         # whether to give gh ALLOW_ESCAPES for a text answer
        self.unread_log = ""        # why the last log that could not be read was not
        self.answers = None
        self.recorded = {}
        if replay:
            with open(replay) as f:
                data = json.load(f)
            self.answers = data["responses"]
            repo = repo or data.get("repo")
        self.repo = repo or self._current_repo()

    def _call(self, *arguments, cwd="/"):
        # Outside any clone: nothing of a checkout is used (a log may hold bytes that are not UTF-8)
        return subprocess.run([self.gh, *arguments], capture_output=True, text=True, errors="replace", cwd=cwd)

    def _current_repo(self):
        # The repository of this script's clone (the trusted checkout it is run from)
        result = self._call("repo", "view", "--json", "nameWithOwner", "-q", ".nameWithOwner", cwd=REPO_DIR)
        if result.returncode != 0 or not result.stdout.strip():
            raise Usage("cannot tell the repository: give --repo OWNER/NAME")
        return result.stdout.strip()

    def get(self, path, text=False, keep=None):
        """The answer for path; raises Stop when it cannot be read. keep(answer) is what --record writes."""
        if self.answers is not None:
            if path not in self.answers:
                raise Stop(f"the replayed file has no answer for {path}")
            return self.answers[path]
        result = self._api(path, text)
        if result.returncode != 0:
            raise Stop(f"gh api {path}: {(result.stderr or result.stdout).strip()}")
        try:
            answer = result.stdout if text else json.loads(result.stdout or "null")
        except ValueError as e:
            raise Stop(f"gh api {path}: not JSON ({e})")
        self.recorded[path] = keep(answer) if keep else answer
        return answer

    def _api(self, path, text):
        if text and self.escapes:
            result = self._call("api", ALLOW_ESCAPES, "-H", "Accept: application/vnd.github+json", path)
            if not (result.returncode != 0 and f"unknown flag: {ALLOW_ESCAPES}" in (result.stderr or "")):
                return result
            self.escapes = False    # a gh older than 2.102: it prints such text without the flag
        return self._call("api", "-H", "Accept: application/vnd.github+json", path)

    def maybe(self, path, text=False, keep=None):
        """The answer, or None when it cannot be read."""
        try:
            return self.get(path, text=text, keep=keep)
        except Stop:
            return None

    def rerun_failed(self, run_id):
        if self.answers is not None:
            raise Stop("replayed: nothing is run again")
        result = self._call("run", "rerun", str(run_id), "--failed", "--repo", self.repo)
        if result.returncode != 0:
            raise Stop(f"gh run rerun {run_id} --failed: {(result.stderr or result.stdout).strip()}")

    def write(self, path):
        with open(path, "w") as f:
            json.dump({"repo": self.repo, "responses": self.recorded}, f, indent=1, sort_keys=True)
            f.write("\n")


RUN_FIELDS = ["id", "name", "path", "event", "display_title", "head_branch", "head_sha", "run_attempt", "status",
              "conclusion", "created_at", "run_started_at", "updated_at", "html_url"]
JOB_FIELDS = ["id", "name", "run_attempt", "status", "conclusion", "created_at", "started_at", "completed_at",
              "runner_name", "labels", "html_url"]


def trim_run(run):
    out = {k: (run or {}).get(k) for k in RUN_FIELDS}
    out["repository"] = {"full_name": ((run or {}).get("repository") or {}).get("full_name")}
    return out


def read_run(source, run_id, attempt=None):
    path = f"repos/{source.repo}/actions/runs/{run_id}" + (f"/attempts/{attempt}" if attempt else "")
    return trim_run(source.get(path, keep=trim_run))


def read_jobs(source, run_id, attempt):
    jobs, page = [], 1
    while True:
        path = f"repos/{source.repo}/actions/runs/{run_id}/attempts/{attempt}/jobs?per_page={PAGE}&page={page}"

        def keep(answer):
            return {"total_count": answer.get("total_count"),
                    "jobs": [dict({k: j.get(k) for k in JOB_FIELDS}, steps=[{"name": s.get("name")}
                             for s in j.get("steps") or []]) for j in answer.get("jobs") or []]}
        answer = source.get(path, keep=keep)
        batch = answer.get("jobs") or []
        jobs += batch
        if len(batch) < PAGE or len(jobs) >= (answer.get("total_count") or 0):
            return jobs
        page += 1


def annotations(source, job):
    """The messages of the job's annotations; None when they cannot be read."""
    answer = source.maybe(f"repos/{source.repo}/check-runs/{job['id']}/annotations",
                          keep=lambda a: [{"message": x.get("message") or ""} for x in a or []])
    return None if answer is None else [x.get("message") or "" for x in answer]


def log_lines(source, job):
    """The lines of the job's log that the decision uses, without their times; None when it cannot be read."""
    def useful(text):
        lines = [LOG_PREFIX.sub("", line) for line in (text or "").splitlines()]
        return [line for line in lines if any(p.match(line) for p in KEPT)]
    try:
        text = source.get(f"repos/{source.repo}/actions/jobs/{job['id']}/logs", text=True,
                          keep=lambda t: "\n".join(useful(t)) + "\n")
    except Stop as e:
        source.unread_log = str(e)      # what gh answered: the stop names it (an expired log, or a refusal of gh)
        return None
    return useful(text)


def read_artifacts(source, run_id):
    answer = source.get(f"repos/{source.repo}/actions/runs/{run_id}/artifacts?per_page={PAGE}",
                        keep=lambda a: {"artifacts": [{k: x.get(k) for k in ("name", "expired", "expires_at")}
                                                      for x in a.get("artifacts") or []]})
    return answer.get("artifacts") or []


def ref_head(source, ref):
    """The commit that the branch or tag points at; None when neither exists or it cannot be read."""
    quoted = urllib.parse.quote(ref, safe="/")
    for kind in ("heads", "tags"):
        answer = source.maybe(f"repos/{source.repo}/git/ref/{kind}/{quoted}",
                              keep=lambda a: {"object": (a or {}).get("object")})
        obj = (answer or {}).get("object") or {}
        if obj.get("type") == "tag":    # an annotated tag: the commit it names
            tag = source.maybe(f"repos/{source.repo}/git/tags/{obj.get('sha')}",
                               keep=lambda a: {"object": (a or {}).get("object")})
            obj = (tag or {}).get("object") or {}
        if obj.get("sha"):
            return obj["sha"]
    return None


# --- times ---------------------------------------------------------------------------------------------------------

def when(value):
    if not value:
        return None
    try:
        return datetime.datetime.fromisoformat(value.replace("Z", "+00:00"))
    except ValueError:
        return None


def seconds(start, end):
    return None if start is None or end is None else (end - start).total_seconds()


def duration(value):
    if value is None:
        return "unknown"
    value = int(round(value))
    hours, rest = divmod(value, 3600)
    minutes, secs = divmod(rest, 60)
    return (f"{hours} h " if hours else "") + (f"{minutes} min " if hours or minutes else "") + f"{secs} s"


def parse_delay(text):
    match = re.fullmatch(r"(\d+(?:\.\d+)?)([smh]?)", text.strip())
    if not match:
        raise Usage(f"--delays: {text!r} is not a number of seconds, or of minutes or hours with m or h")
    return float(match.group(1)) * {"": 1, "s": 1, "m": 60, "h": 3600}[match.group(2)]


# --- deciding ------------------------------------------------------------------------------------------------------

def without_runner(job):
    return job.get("status") == "completed" and not job.get("runner_name") and not job.get("steps")


class Watcher:
    def __init__(self, source, run_id, head, now=None):
        self.source = source
        self.run_id = run_id
        self.head = head
        self.now = now or (lambda: datetime.datetime.now(datetime.timezone.utc))

    def identity(self, run):
        """Stops unless the run is a full-suite dispatch of regressions.yml in this repository for --head."""
        link = run.get("html_url")
        if (run.get("repository") or {}).get("full_name") != self.source.repo:
            raise Stop(f"the run belongs to {(run.get('repository') or {}).get('full_name')}, not {self.source.repo}",
                       link)
        if (run.get("path") or "").split("@")[0] != WORKFLOW_PATH:
            raise Stop(f"the run is one of {run.get('path')}, not {WORKFLOW_PATH}", link)
        if run.get("event") != "workflow_dispatch":
            raise Stop(f"the run was started by {run.get('event')}, not by hand (workflow_dispatch)", link)
        if run.get("head_sha") != self.head:
            raise Stop(f"the run checks {run.get('head_sha')}, not --head {self.head}", link)
        title = run.get("display_title") or ""
        if "(only " in title:
            raise Stop(f"the run is titled {title!r}: a run of one fixture, to look into it, not the check of all of "
                       "them", link)
        if title != f"Regressions of {run.get('head_branch')}":
            raise Stop(f"the run is titled {title!r}, not \"Regressions of {run.get('head_branch')}\"", link)

    def decide(self, run, live=True):
        """The decision on one completed attempt: 'passed' or 'missing' with the reasons; raises Stop otherwise.
        live: the attempt is the latest one, which a retry would run again (its branch and artifacts are checked)."""
        self.identity(run)
        attempt = run.get("run_attempt")
        link = run.get("html_url")
        if run.get("status") != "completed":
            raise Stop(f"attempt {attempt} has not ended", link)
        jobs = read_jobs(self.source, self.run_id, attempt)
        by_name = {}
        for job in jobs:
            by_name.setdefault(job.get("name"), []).append(job)
        for name, same in by_name.items():
            if len(same) > 1:
                raise Stop(f"attempt {attempt} has {len(same)} jobs named {name!r}", same[0].get("html_url"))
        plan = (by_name.get("plan") or [None])[0]
        if plan is None:
            raise Stop(f"attempt {attempt} has no job plan", link)
        if plan.get("conclusion") != "success":
            raise Stop(f"the job plan ended {plan.get('conclusion')}: a refused input (\"refused input: ...\" in its "
                       "log) or a failure; a rerun fails the same way", plan.get("html_url"))
        plan_log = log_lines(self.source, plan)
        if plan_log is None:
            raise Stop(f"the log of the job plan cannot be read ({self.source.unread_log}): the fixtures of each batch "
                       "and the commit it checked are unknown", plan.get("html_url"))
        checked = [m.group(1) for m in map(CHECKING.match, plan_log) if m]
        if checked != [self.head]:
            raise Stop(f"the job plan checked {', '.join(checked) or 'no commit it names'}, not --head {self.head}",
                       plan.get("html_url"))
        only = [m.group(1) for m in map(ONLY.match, plan_log) if m]
        if only:
            raise Stop(f"the plan runs only {only[0]}: a run of one fixture, not the check of all of them",
                       plan.get("html_url"))
        planned = {}
        for m in filter(None, map(PLAN_BATCH.match, plan_log)):
            planned[int(m.group(1))] = m.group(2).split()
        if not planned:
            raise Stop("the log of the job plan names no batch", plan.get("html_url"))

        summing = (by_name.get(SUMMING) or [None])[0]
        if summing is None:
            raise Stop(f"attempt {attempt} has no job {SUMMING}", link)
        if run.get("conclusion") == "success":
            if summing.get("conclusion") != "success":
                raise Stop(f"the run succeeded but the job {SUMMING} ended {summing.get('conclusion')}",
                           summing.get("html_url"))
            return {"state": "passed", "reasons": [f"the job {SUMMING} passed: every planned fixture passed once"]}
        if run.get("conclusion") != "failure":
            raise Stop(f"the run ended {run.get('conclusion')}"
                       + (" (cancelled by hand, or by a newer run)" if run.get("conclusion") == "cancelled" else ""),
                       link)

        build = (by_name.get("build") or [None])[0]
        if build is None:
            raise Stop(f"attempt {attempt} has no job build", link)
        batches = {}
        for name, (job,) in by_name.items():
            match = BATCH.match(name or "")
            if match and name != UNEXPANDED:
                batches[int(match.group(1))] = job
        known = {"plan", "build", SUMMING, UNEXPANDED} | {j["name"] for j in batches.values()}
        for name, (job,) in by_name.items():
            if name not in known:
                raise Stop(f"an unexpected job {name!r} ({job.get('conclusion')})", job.get("html_url"))

        reasons, missing = [], []
        build_ran = self.missing_or_passed(build, reasons, missing)
        if not build_ran:
            for job in [batches[i] for i in sorted(batches)] + by_name.get(UNEXPANDED, []):
                if job.get("conclusion") != "skipped":
                    raise Stop(f"{job['name']} ended {job.get('conclusion')} although the build did not run",
                               job.get("html_url"))
            reasons.append("the batches were skipped because the build did not run")
            expected = sorted(n for names in planned.values() for n in names)
        else:
            if UNEXPANDED in by_name:
                raise Stop(f"a skipped job {UNEXPANDED!r} beside a build that ran", by_name[UNEXPANDED][0].get("html_url"))
            if sorted(batches) != sorted(planned):
                raise Stop(f"the batch jobs ({', '.join(map(str, sorted(batches))) or 'none'}) are not the planned "
                           f"batches ({', '.join(map(str, sorted(planned)))})", link)
            expected = []
            for index in sorted(batches):
                if not self.missing_or_passed(batches[index], reasons, missing):
                    expected += planned[index]
            expected.sort()
        if not missing:
            # Every macOS job passed: the failure is the job regressions' own
            raise Stop(f"every macOS job passed but the job {SUMMING} ended {summing.get('conclusion')}",
                       summing.get("html_url"))
        self.only_missing(summing, expected, reasons)
        if live:
            self.artifacts_still_there(build, batches, build_ran)
            self.branch_at_head(run)
        return {"state": "missing", "reasons": reasons, "missing": missing}

    def own_check_unchanged(self, run):
        """Stops when --head changes the workflow or the script that decide the job regressions: the run used the
        branch's own version of them, so neither its pass nor its log is evidence."""
        link = run.get("html_url")
        repo = self.source.get(f"repos/{self.source.repo}", keep=lambda a: {"default_branch": (a or {}).get("default_branch")})
        base = (repo or {}).get("default_branch")
        if not base:
            raise Stop("the default branch of the repository cannot be read", link)
        compare = self.source.get(f"repos/{self.source.repo}/compare/{urllib.parse.quote(base, safe='')}...{self.head}",
                                  keep=lambda a: {"status": (a or {}).get("status"),
                                                  "files": [{"filename": f.get("filename"),
                                                             "previous_filename": f.get("previous_filename")}
                                                            for f in (a or {}).get("files") or []]})
        files = (compare or {}).get("files") or []
        if len(files) >= COMPARE_FILES_MAX:
            raise Stop(f"--head changes {len(files)} files or more since {base}: whether it changes {', '.join(DECIDING)} "
                       "cannot be told", link)
        changed = sorted({n for f in files for n in (f.get("filename"), f.get("previous_filename")) if n in DECIDING})
        if changed:
            raise Stop(f"--head changes {', '.join(changed)} since {base}: the run used that version to decide its job "
                       f"{SUMMING}, so it is not evidence (scripts/verify-pr.py does not count it either); run the "
                       "regressions on a Mac", link)

    def missing_or_passed(self, job, reasons, missing):
        """True when the macOS job passed, False when GitHub says no runner acquired it; raises Stop otherwise."""
        name, conclusion = job["name"], job.get("conclusion")
        if job.get("status") == "completed" and conclusion == "success":
            return True
        if not without_runner(job):
            runner = job.get("runner_name") or "no runner"
            raise Stop(f"{name} ended {conclusion} after it started ({runner}, {len(job.get('steps') or [])} steps): "
                       "a build or test failure, a timeout or a cancellation", job.get("html_url"))
        if conclusion not in ("cancelled", "failure"):
            raise Stop(f"{name} has no runner and no step, but ended {conclusion}", job.get("html_url"))
        messages = annotations(self.source, job)
        if messages is None:
            raise Stop(f"{name} has no runner and no step, and its annotations cannot be read: why it did not run is "
                       "unknown", job.get("html_url"))
        said = next((m for m in messages if NOT_ACQUIRED in m), None)
        if said is None:
            raise Stop(f"{name} has no runner and no step, and no annotation says that no runner acquired it (a "
                       "cancellation by hand looks the same)", job.get("html_url"))
        reasons.append(f"{name}: no runner and no step; GitHub: \"{said}\" ({job.get('html_url')})")
        missing.append(name)
        return False

    def only_missing(self, summing, expected, reasons):
        """Stops unless the job regressions failed only for the fixtures of the jobs that got no runner."""
        url = summing.get("html_url")
        if summing.get("conclusion") != "failure":
            raise Stop(f"the job {SUMMING} ended {summing.get('conclusion')}, not failure", url)
        if without_runner(summing):
            raise Stop(f"the job {SUMMING} did not run either", url)
        lines = log_lines(self.source, summing)
        if lines is None:
            raise Stop(f"the log of the job {SUMMING} cannot be read ({self.source.unread_log}): whether it failed "
                       "only for the missing jobs is unknown", url)
        planning = [m for m in map(PLANNING.match, lines) if m]
        if len(planning) != 1 or planning[0].group(1) != "success":
            raise Stop(f"the log of the job {SUMMING} does not say that planning passed", url)
        problems = [line[len(NOT_PASSED):].split("; ") for line in lines if line.startswith(NOT_PASSED)]
        if len(problems) != 1:
            raise Stop(f"the log of the job {SUMMING} has no single line \"{NOT_PASSED}...\"", url)
        others = [p for p in problems[0] if not NO_RESULT.match(p)]
        if others:
            raise Stop(f"the job {SUMMING} also failed for: {'; '.join(others)}", url)
        without = sorted(NO_RESULT.match(p).group(1) for p in problems[0])
        if without != expected:
            raise Stop(f"the job {SUMMING} found no result for {', '.join(without) or 'no fixture'}, but the jobs "
                       f"without a runner had {', '.join(expected) or 'no fixture'}", url)
        reasons.append(f"the job {SUMMING} failed only for the {len(without)} fixture(s) of those jobs, which have no "
                       "result")

    def artifacts_still_there(self, build, batches, build_ran):
        """Stops when a job run again would need an artifact that has expired (or soon will)."""
        needed = ["xcmutate"] if build_ran else []
        needed += [f"regression-results-{i}" for i, job in sorted(batches.items()) if job.get("conclusion") == "success"]
        if not needed:
            return
        artifacts = {}
        for artifact in read_artifacts(self.source, self.run_id):
            artifacts.setdefault(artifact.get("name"), []).append(artifact)
        limit = self.now() + datetime.timedelta(seconds=ARTIFACT_MARGIN)
        for name in needed:
            usable = [a for a in artifacts.get(name, []) if not a.get("expired") and (when(a.get("expires_at")) or limit) > limit]
            if not usable:
                raise Stop(f"the artifact {name}, which the jobs run again would need, is missing, has expired or "
                           f"expires within {ARTIFACT_MARGIN // 60} minutes: start a new run", None)

    def branch_at_head(self, run):
        ref = run.get("head_branch")
        sha = ref_head(self.source, ref) if ref else None
        if sha != self.head:
            raise Stop(f"{ref} on GitHub points at {sha or 'nothing that can be read'}, not --head {self.head}: "
                       "the run no longer checks the head", run.get("html_url"))

    # --- times ---------------------------------------------------------------------------------------------------

    def timeline(self, latest):
        """Per attempt: its start and end, the gap since the previous attempt ended, and the macOS queue times."""
        out, previous_end = [], None
        for number in range(1, latest + 1):
            run = read_run(self.source, self.run_id, number)
            jobs = read_jobs(self.source, self.run_id, number)
            started = when(run.get("run_started_at"))
            ends = [when(j.get("completed_at")) for j in jobs if when(j.get("completed_at"))]
            end = max(ends) if ends else None
            queue = []
            for job in jobs:
                created, begun = when(job.get("created_at")), when(job.get("started_at"))
                macos = job.get("name") == "build" or (BATCH.match(job.get("name") or "") and job["name"] != UNEXPANDED)
                # A job copied from the previous attempt keeps its old start, before its creation in this one
                if not macos or not created or (started is not None and created < started):
                    continue
                if job.get("runner_name") and begun and begun >= created:
                    queue.append({"job": job["name"], "seconds": seconds(created, begun), "url": job.get("html_url")})
                elif without_runner(job) and job.get("conclusion") != "skipped":
                    # It waited from its creation until GitHub gave up on it: no start, no queue time of its own
                    queue.append({"job": job["name"], "seconds": seconds(created, when(job.get("completed_at"))),
                                  "no_runner": True, "url": job.get("html_url")})
            out.append({"attempt": number, "url": f"{run.get('html_url')}/attempts/{number}",
                        "started_at": run.get("run_started_at"), "ended_at": end.isoformat() if end else None,
                        "conclusion": run.get("conclusion"),
                        "gap_seconds": seconds(previous_end, started) if number > 1 else None, "queue": queue})
            previous_end = end
        return out


# --- the command ---------------------------------------------------------------------------------------------------

class Lock:
    """One watcher per run on this Mac."""

    def __init__(self, repo, run_id):
        directory = os.environ.get("WATCH_REGRESSIONS_LOCK_DIR") or tempfile.gettempdir()
        self.path = os.path.join(directory, f"xcmutate-watch-regressions-{repo.replace('/', '-')}-{run_id}.lock")
        self.file = None

    def __enter__(self):
        self.file = open(self.path, "a+")
        try:
            fcntl.flock(self.file, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError as e:
            if e.errno in (errno.EAGAIN, errno.EACCES):
                self.file.close()
                raise Stop(f"another watcher of this run holds {self.path}")
            raise
        self.file.seek(0)
        self.file.truncate()
        self.file.write(f"{os.getpid()}\n")
        self.file.flush()
        return self

    def __exit__(self, *_):
        fcntl.flock(self.file, fcntl.LOCK_UN)
        self.file.close()


class Command:
    def __init__(self, args, source):
        self.args = args
        self.source = source
        self.watcher = Watcher(source, args.run_id, args.head)
        self.report = {"run": args.run_id, "repo": source.repo, "head": args.head, "decisions": [], "retries": [],
                       "attempts": [], "outcome": None}
        self.deadline = time.monotonic() + args.max_hours * 3600

    def say(self, line):
        print(line, flush=True)

    def sleep(self, value):
        if time.monotonic() + value > self.deadline:
            raise Stop(f"still not decided after --max-hours {self.args.max_hours:g}")
        time.sleep(value)

    def finished_run(self, attempt=None):
        """The latest attempt (or the given one) once it has ended; None with --no-wait while it runs."""
        while True:
            run = read_run(self.source, self.args.run_id, attempt)
            if run.get("status") == "completed":
                return run
            if self.args.no_wait:
                return None
            self.watcher.identity(run)
            self.sleep(self.args.interval)

    def decision(self, run, live):
        attempt = run.get("run_attempt")
        try:
            result = self.watcher.decide(run, live=live)
        except Stop as stop:
            self.report["decisions"].append({"attempt": attempt, "state": "stop", "reason": str(stop), "url": stop.link})
            raise
        self.report["decisions"].append(dict(result, attempt=attempt, url=run.get("html_url")))
        self.say(f"attempt {attempt} of {run.get('html_url')}: "
                 + ("passed" if result["state"] == "passed" else "failed only because a macOS job got no runner"))
        for reason in result["reasons"]:
            self.say(f"  {reason}")
        # Last, so that what the jobs showed is said first: whether the run's own check may be believed at all
        try:
            self.watcher.own_check_unchanged(run)
        except Stop as stop:
            self.report["decisions"].append({"attempt": attempt, "state": "stop", "reason": str(stop), "url": stop.link})
            raise
        return result

    def run(self):
        args = self.args
        if args.attempt:
            run = self.finished_run(args.attempt)
            if run is None:
                self.say(f"attempt {args.attempt} is still running")
                self.report["outcome"] = "running"
                return 4
            result = self.decision(run, live=False)
            if result["state"] == "passed":
                return self.finish("passed", 0)
            self.say("  (a past attempt: whether the branch still points at --head and the artifacts are still there "
                     "was not checked)")
            return self.finish("missing runner", 3)
        run = self.finished_run()
        if run is None:
            self.say(f"attempt {read_run(self.source, args.run_id).get('run_attempt')} is still running")
            self.report["outcome"] = "running"
            return 4
        while True:
            result = self.decision(run, live=True)
            if result["state"] == "passed":
                return self.finish("passed", 0)
            used = run["run_attempt"] - 1
            if not args.retry_unassigned:
                self.say(f"decision: `gh run rerun {args.run_id} --failed` would run the missing jobs again "
                         f"({used} of {args.retries} retries used); --retry-unassigned does it")
                return self.finish("missing runner", 3)
            if used >= args.retries:
                raise Stop(f"the run has had {used} retries (attempt {run['run_attempt']}), the limit of --retries "
                           f"{args.retries}: start a new run when macOS runners are free", run.get("html_url"))
            delay = args.delays[min(used, len(args.delays) - 1)]
            self.say(f"decision: retry {used + 1} of {args.retries} after {duration(delay)}")
            self.sleep(delay)
            # Read and decide again right before the retry: the run, its jobs, the logs, the artifacts and the branch
            again = read_run(self.source, args.run_id)
            if again.get("run_attempt") != run["run_attempt"]:
                self.say(f"attempt {again.get('run_attempt')} started meanwhile (a retry by someone else): following it, "
                         "nothing run again")
                run = self.finished_run()
                continue
            if again.get("status") != "completed" or again.get("conclusion") != run.get("conclusion"):
                raise Stop(f"attempt {run['run_attempt']} changed to {again.get('status')}/{again.get('conclusion')} "
                           "while the script waited", again.get("html_url"))
            if self.decision(again, live=True)["state"] != "missing":
                raise Stop("the decision changed while the script waited", again.get("html_url"))
            self.source.rerun_failed(args.run_id)
            self.report["retries"].append({"after_attempt": run["run_attempt"], "delay_seconds": delay,
                                           "at": datetime.datetime.now(datetime.timezone.utc).isoformat()})
            self.say(f"ran `gh run rerun {args.run_id} --failed` after attempt {run['run_attempt']}")
            self.wait_for_attempt(run["run_attempt"] + 1)
            run = self.finished_run()

    def wait_for_attempt(self, number):
        until = time.monotonic() + self.args.start_timeout
        while True:
            run = read_run(self.source, self.args.run_id)
            if (run.get("run_attempt") or 0) >= number:
                self.say(f"attempt {run.get('run_attempt')} started: {run.get('html_url')}")
                return
            left = until - time.monotonic()
            if left <= 0:
                raise Stop(f"no attempt {number} after {duration(self.args.start_timeout)}: look at the run",
                           run.get("html_url"))
            self.sleep(min(self.args.interval, left))

    def finish(self, outcome, status):
        self.report["outcome"] = outcome
        try:
            self.times()
        except Stop as e:    # the decision stands: only the report of the times is missing
            self.say(f"(the times of the attempts cannot be read: {e})")
        self.say(f"outcome: {outcome}")
        return status

    def times(self):
        latest = read_run(self.source, self.args.run_id).get("run_attempt") or 1
        self.report["attempts"] = self.watcher.timeline(latest)
        for item in self.report["attempts"]:
            gap = "" if item["gap_seconds"] is None else \
                f"; {duration(item['gap_seconds'])} after attempt {item['attempt'] - 1} ended (the gap between attempts)"
            queue = ", ".join(f"{q['job']} " + (f"no runner, ended after {duration(q['seconds'])}" if q.get("no_runner")
                                                else duration(q["seconds"])) for q in item["queue"]) or "none"
            self.say(f"attempt {item['attempt']} ({item['conclusion']}): started {item['started_at']}{gap}; "
                     f"macOS queue: {queue}")


def full_sha(value):
    if not re.fullmatch(r"[0-9a-f]{40}", value or ""):
        raise argparse.ArgumentTypeError("--head must be a full 40-character SHA")
    return value


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("run_id", type=int, help="the id of the run of regressions.yml")
    parser.add_argument("--head", type=full_sha, required=True, help="the full SHA that the run must check")
    parser.add_argument("--repo", help="OWNER/NAME (default: the repository of the current directory)")
    parser.add_argument("--retry-unassigned", action="store_true",
                        help="run the failed jobs again when only a missing macOS runner explains the failure")
    parser.add_argument("--retries", type=int, default=2, help="attempts after the first, at most (default 2)")
    parser.add_argument("--delays", default="1m,5m", help="the wait before each retry (default 1m,5m)")
    parser.add_argument("--interval", type=float, default=300, help="seconds between reads of a running run")
    parser.add_argument("--start-timeout", type=float, default=600,
                        help="seconds to wait for the new attempt after a retry (default 600)")
    parser.add_argument("--max-hours", type=float, default=24)
    parser.add_argument("--attempt", type=int, help="decide on this past attempt; nothing is run again")
    parser.add_argument("--no-wait", action="store_true", help="exit 4 instead of waiting while the attempt runs")
    parser.add_argument("--json", metavar="FILE", help="also write the decisions and times as JSON (- for stdout)")
    parser.add_argument("--record", metavar="FILE", help="keep the answers read from GitHub in FILE")
    parser.add_argument("--replay", metavar="FILE", help="answer from FILE instead of GitHub; nothing is run again")
    args = parser.parse_args(argv)
    try:
        args.delays = [parse_delay(d) for d in args.delays.split(",")]
        if args.retries < 0:
            raise Usage("--retries must be 0 or more")
        if args.retry_unassigned and (args.replay or args.attempt or args.no_wait):
            raise Usage("--retry-unassigned waits for the attempts it starts: not with --replay, --attempt or --no-wait")
        if args.attempt is not None and args.attempt < 1:
            raise Usage("--attempt must be 1 or more")
        source = Source(args.repo, os.environ.get("WATCH_REGRESSIONS_GH", "gh"), args.replay)
    except Usage as e:
        print(f"watch-regressions: {e}", file=sys.stderr)
        return 2
    except (OSError, ValueError, KeyError) as e:
        print(f"watch-regressions: --replay {args.replay}: {e}", file=sys.stderr)
        return 2
    command = Command(args, source)
    try:
        if args.retry_unassigned:
            with Lock(source.repo, args.run_id):
                status = command.run()
        else:
            status = command.run()
    except Stop as stop:
        print(f"stopped: {stop}" + (f" ({stop.link})" if stop.link else ""), flush=True)
        command.report["outcome"] = "stopped"
        command.report["stopped"] = {"reason": str(stop), "url": stop.link}
        status = 1
        try:
            command.times()
        except Stop as e:
            print(f"(the times of the attempts cannot be read: {e})")
        print("outcome: stopped")
    finally:
        if args.record:
            source.write(args.record)
    if args.json:
        text = json.dumps(command.report, indent=1)
        if args.json == "-":
            print(text)
        else:
            with open(args.json, "w") as f:
                f.write(text + "\n")
    return status


if __name__ == "__main__":
    sys.exit(main())
