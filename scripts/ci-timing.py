#!/usr/bin/python3
"""Reports, for GitHub Actions runs, how long jobs waited for a runner, how long they ran, and which never got one.

    scripts/ci-timing.py --workflow ci.yml --since 2026-12-23 --until 2026-12-24
    scripts/ci-timing.py --run 51348494181 --run 51357117193 --logs
    scripts/ci-timing.py --workflow checks.yml --since 2026-12-20 --json timing.json > timing.md

It only reads: the runs and jobs of the Actions API through `gh api`, the annotations of jobs that got no runner,
and with --logs the logs of the jobs of checks.yml. Any `gh` login that can read the repository is enough; it needs no
write permission and changes nothing. Markdown goes to standard output; --json writes the same figures for programs.

What it reads, and how a job is counted (every attempt of a run is included, each job once):

- **assigned**: the job has a runner name. Queue time is `started_at - created_at` (a job that waits for another
  job is created when that one ends, so this is the wait for a runner), execution time `completed_at - started_at`.
  A cancelled one is "cancelled after start".
- **no runner recorded**: completed with neither a runner nor steps. GitHub then sets `started_at` to `created_at`,
  so the job's times say nothing about a wait or a run; only the time from its creation to its end is reported, as
  time to cancellation. The cause is "not acquired" only when an annotation of the job says that no runner acquired
  it; otherwise it is left unknown (a cancellation by hand or by a newer run looks the same).
- **skipped**, **unfinished** (queued or running when read), and **unknown**: a job whose fields do not fit any of
  the above (a missing time, an end before the start, steps without a runner), with the reason.

Medians are given for any sample; the 90th percentile (nearest rank) only for 10 or more values. Per run, the elapsed
time (from the run's creation to the end of its last job, over all attempts) is shown apart from the summed runner
time (the execution times of its assigned jobs, by kind of runner), and the most jobs that held a runner at once.

For checks.yml, the ref that the workflow was given is read from the run's title ("Checks of <ref>: ..."; the branch
for a pull request), and with --logs the commit that a job checked out from its line "checking <sha>", and the
duration of each check from the lines of scripts/run-checks.py. Without --logs the commit is the ref when that is a
full commit id, and unknown otherwise. For other workflows the commit is the run's head commit, except for a pull
request, whose run checks out a merge commit that the run does not name: unknown. A log or annotations that cannot
be read (logs expire) leave that job's commit, checks or cause unknown, with a warning; the report goes on.

API calls: one page of 100 runs, one page of 100 jobs per run, one call per job without a runner, and with --logs
one per job of checks.yml. GitHub lists at most 1,000 runs for a filter by date: when it matched more than it listed,
the report says so and how many are missing; narrow the range.

--record FILE keeps the answers it read (only the fields it uses, and only the matching lines of logs), and
--replay FILE answers from such a file instead of GitHub: the tests use this, and a report can be made again later
(with both, the new file keeps only the answers of the new report).

Exit status: 0 report written, 1 a call for the runs or jobs failed or a replayed answer for them is missing, 2 usage.
"""

import argparse
import datetime
import json
import math
import os
import re
import statistics
import subprocess
import sys
import urllib.parse

PAGE = int(os.environ.get("CI_TIMING_PAGE_SIZE", "100"))    # smaller only in tests, to reach a second page
NOT_ACQUIRED = "not acquired by Runner"
CHECKS_WORKFLOW = ".github/workflows/checks.yml"
RUN_FIELDS = ["id", "name", "path", "display_title", "event", "head_branch", "head_sha", "run_attempt", "status",
              "conclusion", "created_at", "run_started_at", "updated_at", "html_url"]
JOB_FIELDS = ["id", "run_id", "name", "run_attempt", "status", "conclusion", "created_at", "started_at",
              "completed_at", "runner_name", "labels", "html_url"]
STEP_FIELDS = ["number", "name", "status", "conclusion", "started_at", "completed_at"]
ALLOW_ESCAPES = "--allow-escape-sequences"
LOG_LINE = re.compile(r"^(\S+Z) (checking [0-9a-f]{40}\b.*|run-checks: [A-Za-z0-9_-]+(?: \(log: .*\)|: .*))$")
CHECK_START = re.compile(r"run-checks: ([A-Za-z0-9_-]+) \(log: ")
CHECK_END = re.compile(r"run-checks: ([A-Za-z0-9_-]+): (passed|FAILED[^,]*), (\d+) min")
CHECKED = re.compile(r"checking ([0-9a-f]{40})\b")


class Failure(Exception):
    pass


# --- reading the API ---------------------------------------------------------------------------------------------

class Source:
    """Answers API paths from `gh api`, or from a file that --record wrote."""

    def __init__(self, repo, replay=None, gh=None):
        self.repo = repo
        self.gh = gh or os.environ.get("CI_TIMING_GH", "gh")
        self.escapes = True         # whether to give gh ALLOW_ESCAPES for a text answer
        self.answers = None
        self.recorded = {}
        if replay:
            with open(replay) as f:
                data = json.load(f)
            self.answers = data["responses"]
            self.repo = repo or data.get("repo")
        if not self.repo:
            self.repo = self._current_repo()

    def _current_repo(self):
        result = subprocess.run([self.gh, "repo", "view", "--json", "nameWithOwner", "-q", ".nameWithOwner"],
                                capture_output=True, text=True)
        if result.returncode != 0 or not result.stdout.strip():
            raise Failure("cannot tell the repository: give --repo OWNER/NAME")
        return result.stdout.strip()

    def get(self, path, text=False):
        if self.answers is not None:
            if path not in self.answers:
                raise Failure(f"the replayed file has no answer for {path}")
            return self.answers[path]
        result = self._api(path, text)
        if result.returncode != 0:
            raise Failure(f"gh api {path}: {(result.stderr or result.stdout).strip()}")
        return result.stdout if text else json.loads(result.stdout or "null")

    def _api(self, path, text):
        # gh 2.102 and later refuse to print a text answer that holds terminal escape sequences (a job's log holds the
        # colors of the script of each step) unless given ALLOW_ESCAPES; an older gh answers "unknown flag" (#678).
        # The text is then the same as an older gh printed.
        def call(*flags):
            return subprocess.run([self.gh, "api", *flags, "-H", "Accept: application/vnd.github+json", path],
                                  capture_output=True, text=True)
        if text and self.escapes:
            result = call(ALLOW_ESCAPES)
            if not (result.returncode != 0 and f"unknown flag: {ALLOW_ESCAPES}" in (result.stderr or "")):
                return result
            self.escapes = False    # a gh older than 2.102: it prints such text without the flag
        return call()

    def keep(self, path, value):
        self.recorded[path] = value

    def write(self, path):
        with open(path, "w") as f:
            json.dump({"repo": self.repo, "responses": self.recorded}, f, indent=1, sort_keys=True)
            f.write("\n")


def pick(obj, fields):
    return {k: obj.get(k) for k in fields}


def paged(source, base, key):
    """All items of a listing, page by page, until a short page or total_count, each id once (a listing that changes
    while it is read can show an item on two pages), and the total_count that GitHub gave."""
    items, page = [], 1
    while True:
        sep = "&" if "?" in base else "?"
        path = f"{base}{sep}per_page={PAGE}&page={page}"
        answer = source.get(path)
        batch = answer.get(key) or []
        trimmed = [pick(x, RUN_FIELDS) for x in batch] if key == "workflow_runs" else \
            [dict(pick(x, JOB_FIELDS), steps=[pick(s, STEP_FIELDS) for s in x.get("steps") or []]) for x in batch]
        source.keep(path, {"total_count": answer.get("total_count"), key: trimmed})
        items += trimmed
        total = answer.get("total_count")
        if len(batch) < PAGE or (total is not None and len(items) >= total):
            unique = {}
            for item in items:
                unique.setdefault(item["id"], item)
            return list(unique.values()), total
        page += 1


def list_runs(source, args):
    """The runs, each once, and how many that a listing by date matched but did not give (GitHub gives at most 1,000)."""
    repo = source.repo
    if args.run:
        runs = []
        for run_id in dict.fromkeys(args.run):
            path = f"repos/{repo}/actions/runs/{run_id}"
            run = pick(source.get(path), RUN_FIELDS)
            source.keep(path, run)
            runs.append(run)
        return runs, 0
    query = {"created": f"{args.since}..{args.until or '*'}"}
    if args.event:
        query["event"] = args.event
    base = f"repos/{repo}/actions/workflows/{args.workflow}/runs" if args.workflow else f"repos/{repo}/actions/runs"
    runs, total = paged(source, f"{base}?{urllib.parse.urlencode(query, safe='.*:')}", "workflow_runs")
    return runs, max(0, (total or 0) - len(runs))


def jobs_of(source, run):
    # filter=all: the jobs of every attempt, not only the latest
    return paged(source, f"repos/{source.repo}/actions/runs/{run['id']}/jobs?filter=all", "jobs")[0]


def annotations_of(source, job):
    """The messages of the job's annotations; None when they cannot be read."""
    path = f"repos/{source.repo}/check-runs/{job['id']}/annotations"
    try:
        answer = source.get(path)
    except Failure as e:
        print(f"ci-timing: {e}; the cause stays unknown", file=sys.stderr)
        return None
    messages = [a.get("message") or "" for a in answer or []]
    source.keep(path, [{"message": m} for m in messages])
    return messages


def log_of(source, job):
    """The lines of the job's log that matter here; None when it cannot be read (the warning says why)."""
    path = f"repos/{source.repo}/actions/jobs/{job['id']}/logs"
    try:
        text = source.get(path, text=True) or ""
    except Failure as e:
        print(f"ci-timing: {e}; its commit and checks stay unknown", file=sys.stderr)
        return None
    lines = [line for line in text.splitlines() if LOG_LINE.match(line.lstrip("\ufeff"))]
    source.keep(path, "\n".join(lines) + ("\n" if lines else ""))
    return lines


# --- times -------------------------------------------------------------------------------------------------------

def when(value):
    if not value:
        return None
    # Logs have seven digits of fractions, which fromisoformat of older Pythons refuses: keep six
    m = re.fullmatch(r"(\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d)(?:\.(\d+))?(Z|[+-]\d\d:\d\d)", value)
    if not m:
        return None
    fraction = f".{(m.group(2) + '000000')[:6]}" if m.group(2) else ""
    zone = "+00:00" if m.group(3) == "Z" else m.group(3)
    return datetime.datetime.fromisoformat(m.group(1) + fraction + zone)


def seconds(start, end):
    return None if start is None or end is None else (end - start).total_seconds()


def duration(value):
    if value is None:
        return "—"
    value = int(round(value))
    hours, rest = divmod(value, 3600)
    minutes, secs = divmod(rest, 60)
    if hours:
        return f"{hours}h {minutes:02d}m"
    if minutes:
        return f"{minutes}m {secs:02d}s"
    return f"{secs}s"


def summary(values):
    values = sorted(v for v in values if v is not None)
    result = {"n": len(values), "median": statistics.median(values) if values else None,
              "p90": None, "max": values[-1] if values else None}
    if len(values) >= 10:
        result["p90"] = values[math.ceil(0.9 * len(values)) - 1]
    return result


def runner_kind(job):
    labels = " ".join(job.get("labels") or []).lower()
    if "macos" in labels:
        return "macOS"
    if "ubuntu" in labels or "linux" in labels:
        return "Linux"
    if "windows" in labels:
        return "Windows"
    return "other"


def peak(intervals):
    """The most intervals that overlap at one moment (an end and a start at the same second do not overlap)."""
    events = sorted([(s, 1) for s, e in intervals] + [(e, -1) for s, e in intervals], key=lambda x: (x[0], x[1]))
    current = best = 0
    for _, step in events:
        current += step
        best = max(best, current)
    return best


# --- classifying -------------------------------------------------------------------------------------------------

def classify(job, annotations):
    """The job's class and its times. Classes: assigned, no-runner, skipped, unfinished, unknown."""
    created, started, completed = when(job.get("created_at")), when(job.get("started_at")), when(job.get("completed_at"))
    has_runner, has_steps = bool(job.get("runner_name")), bool(job.get("steps"))
    out = {"id": job["id"], "name": job["name"], "attempt": job.get("run_attempt"), "runner": runner_kind(job),
           "conclusion": job.get("conclusion"), "status": job.get("status"), "url": job.get("html_url"),
           "created_at": job.get("created_at"), "completed_at": job.get("completed_at"),
           "queue": None, "execution": None, "to_cancellation": None, "cause": None, "reason": None}
    if job.get("status") != "completed":
        out["class"] = "unfinished"
        out["reason"] = "running" if has_runner else "waiting"
        return out
    if job.get("conclusion") == "skipped":
        out["class"] = "skipped"
        return out
    if created is None or completed is None:
        out["class"], out["reason"] = "unknown", "a creation or end time is missing"
        return out
    if completed < created:
        out["class"], out["reason"] = "unknown", "it ends before it was created"
        return out
    if not has_runner and not has_steps:
        if job.get("conclusion") not in ("cancelled", "failure"):
            out["class"], out["reason"] = "unknown", f"no runner and no steps, but {job.get('conclusion')}"
            return out
        out["class"] = "no-runner"
        out["to_cancellation"] = seconds(created, completed)
        out["cause"] = "not acquired" if any(NOT_ACQUIRED in m for m in annotations) else "unknown"
        return out
    if not has_runner:
        out["class"], out["reason"] = "unknown", "steps without a runner"
        return out
    if started is None or started < created or completed < started:
        out["class"], out["reason"] = "unknown", "its start is missing or out of order"
        return out
    out["class"] = "assigned"
    out["queue"] = seconds(created, started)
    out["execution"] = seconds(started, completed)
    if job.get("conclusion") == "cancelled":
        out["to_cancellation"] = seconds(created, completed)
    out["steps"] = [{"name": s.get("name"), "conclusion": s.get("conclusion"),
                     "seconds": seconds(when(s.get("started_at")), when(s.get("completed_at")))}
                    for s in job.get("steps") or []]
    out["start"], out["end"] = job.get("started_at"), job.get("completed_at")
    return out


def checks_from_log(lines):
    """The commit checked out, and each check with its result and duration, from the lines of a checks.yml job."""
    commit, started, checks = None, {}, []
    for line in lines:
        line = line.lstrip("\ufeff")
        stamp, _, text = line.partition(" ")
        if (m := CHECKED.match(text)) and commit is None:
            commit = m.group(1)
        elif m := CHECK_START.match(text):
            started[m.group(1)] = when(stamp)
        elif m := CHECK_END.match(text):
            name = m.group(1)
            checks.append({"check": name, "result": "passed" if m.group(2) == "passed" else "failed",
                           "seconds": seconds(started.get(name), when(stamp)),
                           "minutes_printed": int(m.group(3))})
    return commit, checks


def workflow_ref(run):
    if run.get("path", "").split("@")[0] == CHECKS_WORKFLOW and run.get("event") == "workflow_dispatch":
        m = re.match(r"Checks of (\S+): ", run.get("display_title") or "")
        return m.group(1) if m else None
    return run.get("head_branch")


def event_kind(event):
    return {"pull_request": "pull request", "pull_request_target": "pull request", "push": "push",
            "workflow_dispatch": "manual", "schedule": "schedule"}.get(event, event or "unknown")


def analyse(source, runs, logs):
    report_runs = []
    for run in sorted(runs, key=lambda r: (r.get("created_at") or "", r["id"])):
        jobs = []
        for job in jobs_of(source, run):
            completed_without_runner = (job.get("status") == "completed" and job.get("conclusion") != "skipped"
                                        and not job.get("runner_name") and not job.get("steps"))
            annotations = annotations_of(source, job) if completed_without_runner else []
            annotations = annotations if annotations is not None else ["(annotations could not be read)"]
            jobs.append(classify(job, annotations))
        is_checks = (run.get("path") or "").split("@")[0] == CHECKS_WORKFLOW
        ref = workflow_ref(run)
        # A pull request's run checks out a merge commit that the run does not name: unknown, like a branch of checks.yml
        pull = (run.get("event") or "").startswith("pull_request")
        commit = ref if ref and re.fullmatch(r"[0-9a-f]{40}", ref) else \
            (None if is_checks or pull else run.get("head_sha"))
        commits = set()
        if is_checks and logs:
            for job in jobs:
                if job["class"] == "assigned" and job["name"] != "plan":
                    lines = log_of(source, {"id": job["id"]})
                    if lines is None:
                        job["log"] = "could not be read"
                        continue
                    checked, checks = checks_from_log(lines)
                    job["checks"] = checks
                    if checked:
                        job["commit"] = checked
                        commits.add(checked)
        if len(commits) == 1:
            commit = commits.pop()
        elif len(commits) > 1:
            commit = "several: " + ", ".join(sorted(commits))
        created = when(run.get("created_at"))
        # Every job that ended counts for the end of the run, a cancelled one without a runner too
        ends = [when(j["completed_at"]) for j in jobs if when(j.get("completed_at"))]
        ends += [when(run.get("updated_at"))] if not jobs and run.get("status") == "completed" else []
        finished = run.get("status") == "completed" and not any(j["class"] == "unfinished" for j in jobs)
        runner_time = {}
        for j in jobs:
            if j["execution"] is not None:
                runner_time[j["runner"]] = runner_time.get(j["runner"], 0) + j["execution"]
        report_runs.append({
            "id": run["id"], "workflow": os.path.basename((run.get("path") or "").split("@")[0]) or run.get("name"),
            "path": (run.get("path") or "").split("@")[0],
            "event": run.get("event"), "kind": event_kind(run.get("event")), "workflow_ref": ref,
            "checked_commit": commit, "head_sha": run.get("head_sha"), "attempts": run.get("run_attempt"),
            "status": run.get("status"), "conclusion": run.get("conclusion"), "url": run.get("html_url"),
            "created_at": run.get("created_at"), "finished": finished,
            "elapsed": seconds(created, max(ends)) if finished and ends and created else None,
            "runner_time": runner_time,
            "peak_parallel": peak([(when(j["start"]), when(j["end"])) for j in jobs if j["class"] == "assigned"]),
            "jobs": jobs,
        })
    return report_runs


def totals(runs, missing_runs=0):
    jobs = [j for r in runs for j in r["jobs"]]
    kinds = sorted({j["runner"] for j in jobs}, key=lambda k: ("macOS", "Linux", "Windows", "other").index(k)
                   if k in ("macOS", "Linux", "Windows", "other") else 9)
    by_kind = {}
    for kind in kinds:
        js = [j for j in jobs if j["runner"] == kind]
        assigned = [j for j in js if j["class"] == "assigned"]
        no_runner = [j for j in js if j["class"] == "no-runner"]
        by_kind[kind] = {
            "jobs": len(js),
            # The denominator for the shares: completed jobs that were neither skipped nor unknown
            "decided": len(assigned) + len(no_runner),
            "assigned": len(assigned),
            "assigned_success": sum(1 for j in assigned if j["conclusion"] == "success"),
            "assigned_failed": sum(1 for j in assigned if j["conclusion"] not in ("success", "cancelled")),
            "cancelled_after_start": sum(1 for j in assigned if j["conclusion"] == "cancelled"),
            "no_runner": len(no_runner),
            "no_runner_cancelled": sum(1 for j in no_runner if j["conclusion"] == "cancelled"),
            "no_runner_failed": sum(1 for j in no_runner if j["conclusion"] == "failure"),
            "not_acquired": sum(1 for j in no_runner if j["cause"] == "not acquired"),
            "skipped": sum(1 for j in js if j["class"] == "skipped"),
            "unfinished": sum(1 for j in js if j["class"] == "unfinished"),
            "unknown": sum(1 for j in js if j["class"] == "unknown"),
            "queue": summary(j["queue"] for j in assigned),
            "execution": summary(j["execution"] for j in assigned),
            "to_cancellation_no_runner": summary(j["to_cancellation"] for j in no_runner),
            "to_cancellation_after_start": summary(j["to_cancellation"] for j in assigned if j["conclusion"] == "cancelled"),
            "peak_parallel": peak([(when(j["start"]), when(j["end"])) for j in assigned]),
        }
    events = {}
    for r in runs:
        events[r["kind"]] = events.get(r["kind"], 0) + 1
    return {"runs": len(runs), "missing_runs": missing_runs, "events": events, "unfinished_runs": sum(1 for r in runs if not r["finished"]),
            "rerun_runs": sum(1 for r in runs if (r["attempts"] or 1) > 1), "by_runner": by_kind}


# --- output ------------------------------------------------------------------------------------------------------

def share(count, total):
    return f"{count} of {total} ({100 * count / total:.0f}%)" if total else f"{count}"


def stat(s):
    if not s["n"]:
        return "—"
    text = f"{duration(s['median'])}"
    text += f" / {duration(s['p90'])}" if s["p90"] is not None else " / n<10"
    return text + f" (n={s['n']})"


def markdown(scope, runs, total):
    out = [f"# CI timing: {scope}", ""]
    events = ", ".join(f"{k} {v}" for k, v in sorted(total["events"].items()))
    out.append(f"{total['runs']} runs ({events or 'none'}); {total['rerun_runs']} run again, "
               f"{total['unfinished_runs']} unfinished when read.")
    if total["missing_runs"]:
        out.append(f"**Incomplete:** GitHub matched {total['missing_runs']} more runs than it listed (at most 1,000 "
                   "for a filter by date); every figure here leaves them out. Narrow the range.")
    out.append("")
    if total["by_runner"]:
        out += ["## Jobs", "",
                "Shares are of the jobs that ended assigned or with no runner (skipped, unfinished and unknown jobs "
                "are left out of the denominator).", "",
                "| Runner | Jobs | Assigned | passed | failed | cancelled after start | No runner recorded | "
                "of these: not acquired | Skipped | Unfinished | Unknown | Most at once |",
                "| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |"]
        for kind, t in total["by_runner"].items():
            out.append(f"| {kind} | {t['jobs']} | {share(t['assigned'], t['decided'])} | {t['assigned_success']} | "
                       f"{t['assigned_failed']} | {t['cancelled_after_start']} | {share(t['no_runner'], t['decided'])} | "
                       f"{t['not_acquired']} | {t['skipped']} | {t['unfinished']} | {t['unknown']} | "
                       f"{t['peak_parallel']} |")
        out += ["", "## Times", "",
                "Median / 90th percentile (the percentile needs 10 or more values). Queue and execution are of "
                "assigned jobs; time to cancellation runs from the job's creation to its end.", "",
                "| Runner | Queue | Execution | To cancellation, no runner | To cancellation, after start |",
                "| --- | --- | --- | --- | --- |"]
        for kind, t in total["by_runner"].items():
            out.append(f"| {kind} | {stat(t['queue'])} | {stat(t['execution'])} | "
                       f"{stat(t['to_cancellation_no_runner'])} | {stat(t['to_cancellation_after_start'])} |")
        out.append("")
    out += ["## Runs", "",
            "Elapsed: from the run's creation to the end of its last job, over all attempts. Runner time: the sum "
            "of the execution times of its assigned jobs.", "",
            "| Run | Workflow | Event | Ref | Commit checked | Attempts | Result | Elapsed | Runner time | Most at once |",
            "| --- | --- | --- | --- | --- | ---: | --- | --- | --- | ---: |"]
    for r in runs:
        time = ", ".join(f"{k} {duration(v)}" for k, v in sorted(r["runner_time"].items())) or "—"
        commit = r["checked_commit"] or "unknown"
        commit = commit[:12] if re.fullmatch(r"[0-9a-f]{40}", commit) else commit
        result = r["conclusion"] or r["status"]
        elapsed = duration(r["elapsed"]) if r["finished"] else "unfinished"
        out.append(f"| [{r['id']}]({r['url']}) | {r['workflow']} | {r['kind']} | {r['workflow_ref'] or 'unknown'} | "
                   f"{commit} | {r['attempts']} | {result} | {elapsed} | {time} | {r['peak_parallel']} |")
    special = [(r, j) for r in runs for j in r["jobs"] if j["class"] in ("no-runner", "unknown", "unfinished")
               or (j["class"] == "assigned" and j["conclusion"] == "cancelled")]
    if special:
        out += ["", "## Jobs without a plain end", "",
                "| Run | Job | Attempt | Runner | What | Queue | Execution | To cancellation |",
                "| --- | --- | ---: | --- | --- | --- | --- | --- |"]
        for r, j in special:
            what = {"no-runner": f"no runner recorded, {j['conclusion']}; cause: {j['cause']}",
                    "unknown": f"unknown: {j['reason']}", "unfinished": f"unfinished ({j['reason']})",
                    "assigned": "cancelled after start"}[j["class"]]
            out.append(f"| {r['id']} | [{j['name']}]({j['url']}) | {j['attempt']} | {j['runner']} | {what} | "
                       f"{duration(j['queue'])} | {duration(j['execution'])} | {duration(j['to_cancellation'])} |")
    checks = [(r, j, c) for r in runs for j in r["jobs"] for c in j.get("checks") or []]
    if checks:
        out += ["", "## Checks", "", "From the lines of scripts/run-checks.py in the job logs.", "",
                "| Run | Job | Check | Result | Duration |", "| --- | --- | --- | --- | --- |"]
        for r, j, c in checks:
            out.append(f"| {r['id']} | {j['name']} | {c['check']} | {c['result']} | {duration(c['seconds'])} |")
    return "\n".join(out) + "\n"


def main(argv=None):
    parser = argparse.ArgumentParser(description="Runner assignment, queue and execution times of GitHub Actions runs (read-only).")
    parser.add_argument("--repo", help="OWNER/NAME (default: the repository of the current directory)")
    parser.add_argument("--workflow", help="workflow file name or id, e.g. ci.yml (default with --since: all)")
    parser.add_argument("--since", help="runs created on or after this date or time (UTC), e.g. 2026-12-23")
    parser.add_argument("--until", help="runs created on or before this date or time (UTC)")
    parser.add_argument("--event", help="only runs of this event: pull_request, push, workflow_dispatch, ...")
    parser.add_argument("--run", action="append", type=int, help="a run id (repeatable); instead of --since")
    parser.add_argument("--logs", action="store_true", help="read the logs of checks.yml jobs: commit and check durations")
    parser.add_argument("--json", metavar="FILE", help="also write the figures as JSON ('-': to standard output, no Markdown)")
    parser.add_argument("--record", metavar="FILE", help="keep the answers read from GitHub in FILE")
    parser.add_argument("--replay", metavar="FILE", help="answer from FILE (written by --record) instead of GitHub")
    args = parser.parse_args(argv)
    if bool(args.run) == bool(args.since):
        parser.error("give either --run or --since")
    if args.run and (args.workflow or args.until or args.event):
        parser.error("--workflow, --until and --event go with --since, not with --run")
    try:
        source = Source(args.repo, replay=args.replay)
        listed, missing = list_runs(source, args)
        runs = analyse(source, listed, args.logs)
    except Failure as e:
        print(f"ci-timing: {e}", file=sys.stderr)
        return 1
    if args.record:
        source.write(args.record)
    scope = (f"runs {', '.join(map(str, args.run))}" if args.run else
             f"{args.workflow or 'all workflows'}, created {args.since} to {args.until or 'now'}"
             + (f", event {args.event}" if args.event else ""))
    scope = f"{source.repo}, {scope}"
    total = totals(runs, missing)
    if missing:
        print(f"ci-timing: {missing} runs that the filter matched were not listed: narrow the range", file=sys.stderr)
    if args.json:
        data = json.dumps({"scope": scope, "totals": total, "runs": runs}, indent=1)
        if args.json == "-":
            print(data)
            return 0
        with open(args.json, "w") as f:
            f.write(data + "\n")
    sys.stdout.write(markdown(scope, runs, total))
    return 0


if __name__ == "__main__":
    sys.exit(main())
