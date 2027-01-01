#!/usr/bin/python3
"""Reports, for one candidate commit of a release, which checks of docs/development/releasing.md have evidence on it and
what is still missing, with the commands that would start what is missing.

    scripts/release-readiness.py --base v0.21.0 --candidate <full sha>
    scripts/release-readiness.py --base v0.21.0 --candidate <sha> --local .build/checks/results.jsonl
    scripts/release-readiness.py --base v0.21.0 --candidate <sha> --self-mutation-dir .build/self-mutation-a
    scripts/release-readiness.py --base v0.21.0 --candidate <sha> --json readiness.json > readiness.md

It only reads: git (the candidate, the base, the version and CHANGELOG.md of the candidate), the Actions API through
`gh api` (runs, jobs, and the logs of jobs of checks.yml), and the local records given. It never starts a workflow,
pushes, tags or publishes; the commands it prints are for a person to run. A report is never a pass by itself: a
check counts only with complete evidence on the candidate.

What it reports, each with its evidence (where it was run, the commit, the base, the toolchain, the outcome):

- **Version and changelog** of the candidate (releasing.md, step 1): `ToolInfo.version` newer than the base's, a
  section `## [<version>]` in CHANGELOG.md and no `## [Unreleased]`, `changelog.d/` with only its README, no tag
  `v<version>` on another commit, the base an ancestor of the candidate and the candidate on origin/main.
- **CI on the candidate** (step 3): the newest run of ci.yml for a push or by hand whose head is the candidate; every
  job must have passed or been skipped. `unit-tests` (macOS) is reported on its own line: a job that failed and a job
  that never got a runner are told apart.
- **The regressions** (step 3): the newest run of regressions.yml on the candidate. Its job `regressions` must have
  passed, and every directory of Fixtures/Regression at the candidate must have passed: its own job, or, since the
  fixtures run in batches, its line `<name>: passed` in the log of the job `regressions` (a run of one fixture, to
  look into it, does not count).
- **The checks that take hours** (step 3): the names of `scripts/checks-for-change.py --release-names` of the
  candidate. A run of checks.yml counts only for the commit that its job checked out (the line `checking <sha>` of the
  job's log), not for its title, branch or conclusion; a check passed only with its line `run-checks: <check>: passed`.
  self-mutation counts only with the base given here (`BASE` of the job), for a candidate whose release checks still
  list it (before #394). compare-reports passes only when each pair
  of the release (one process per mutant and --shared-process) was compared on the candidate. A job that ended
  without a check's line of result (cancelled, out of time, a runner lost; also when the job itself succeeded) leaves
  that check incomplete.
- **Self-mutation of each pull request** (#394): each commit of main from the base to the candidate (first parent)
  whose diff changed code of a Swift file of Sources/ (as scripts/run-checks.py reads it) needs a run of self-mutation
  on the head of the pull request merged as it, compared with the merge base of that head and the commit before the
  merge (GitHub's compare), the lines that the pull request changed; a commit pushed without a pull request, on that
  commit, compared with its parent. A job of checks.yml counts when its log says it checked out the head with that
  commit as BASE, or with the default (origin/main) before the merge or after a squash merge, which leaves the head
  out of main: its merge base with main; a line of results.jsonl (--local) when it is on the head, on a clean tree, with the tool built from
  it and `since` (or, in an older line, its base commit) that commit. A line that failed only on Survived mutants
  counts as passed when the description of the pull request explains each of them, as scripts/verify-pr.py reads it
  (a line of a run-checks.py before #403 records no keys: they come from the report that the same run kept next to
  results.jsonl, when it is provably that run's);
  of the local lines on the head, the newest decides, as in results.json. A local line on an earlier head counts as
  one on the head of a pull request when the two changed the same (#534): the same diff from each one's merge base to it apart from the
  line numbers of hunks and the blob ids (change_id), as after a rebase onto a later main that changed none of the pull
  request's lines (also a run of another head with the same diff); it decides only when it is newer than every other
  pass or failure of the row, and the commits of
  main after its merge base count as later for the tests changed later (below). A run of checks.yml counts only on the head itself. A whole run on an earlier head also counts with the
  runs of --only for its survivors after it, when nothing of CODE_PATHS (the code, the accepted mutants, the config,
  scripts/self-mutation.sh) changed from that head on and each
  survivor is detected by such a run at a head with the same code, or explained (#542, whole_then_only_items; the
  runs are read from only-runs.jsonl, given with --self-mutation-dir as that file or its folder). A run that goes on (given the head, or a
  branch now at it) is running. Each is decided as a check on the candidate is, and the commands start only those
  without a run. A head whose run-checks.py passed self-mutation whatever survived (before #226) counts only
  through the run at the candidate. A run at the candidate since that commit also stands for the pull request (it mutates those lines
  with the candidate's tests, and the lines changed after them) when the head has no passing run: it answers a failure
  once a later pull request added the tests. The description's explanations count only when its author can push to
  the repository (it can be edited after the merge). A run on the fallback file never counts. A pull request that changes only
  tests gets none. One merged by scripts/merge-batch.py counts with the self-mutation of its batch commit, from
  batches.jsonl (--batches), when every pull request of the batch was merged (#436).
- **Tests changed after a pull request (#435)**: for a pull request whose run on its head passed with a record of the
  tests that detected each mutant (in results.jsonl, or in the report of a run of checks.yml in its artifact), the
  mutants whose test may run what a commit of main after its merge base changed in a Swift file of Tests/ (declared
  there before or after the change, or naming what it declares, through other helpers too; all of them when another
  input of the tests changed) are
  run again at the candidate with one scripts/self-mutation.sh --only, read from --self-mutation-dir: a row each,
  passed when every one is detected there, failed on one that Survived or is NotReached, incomplete on a key that
  names no mutant there (a run at the candidate since its merge base answers that, and any of these rows; when its
  survivors are all on lines that other rows of the release changed last, it counts, and those rows fail on them
  unless their descriptions explain them). Such a key stands for one mutant of the candidate (#595) only when plans of
  whole files (scripts/self-mutation.sh --plan <files>, in plans.jsonl) at a head that made it and at the candidate
  each have exactly one mutant of the file (or of its rename by git) with its operator and hash, and the whole
  declaration moved with all its mutants (renamed or moved within the file, its old name gone and its new one not at
  the head); the run again then names that mutant instead. A pull request whose run records
  no killing tests is named as not checked, and does not stop the release.
- **Local records**: `--local` (a file, or a directory whose *.jsonl files are read: the results.jsonl of each
  worktree, kept under a name of its own before the worktree was removed) reads the lines that scripts/run-checks.py
  appends to .build/checks/results.jsonl
  (the commit, whether the tree had uncommitted changes, the base, the toolchain, the outcome). `--self-mutation-dir`
  judges a directory of scripts/self-mutation.sh with the check's own judgement (scripts/run-checks.py) against the
  candidate. A part of a run split by file, a shard or a sample is not the whole run: until merged results of parts
  can be validated (#264), such evidence is reported as incomplete. A merged result of scripts/self-mutation-queue.py
  (`mergedParts` in its selection.json, given as <queue>/merged) is validated read-only with its manifest.json
  (scripts/self-mutation-evidence.py validate: every part once, the plan made at the candidate with the tool built
  from it, exactly `--since <base>`, the files unchanged since the merge, the merged report the union of the parts'
  results). A Survived or another failure of its judgement fails as for a whole run; an invalid one, and a valid one
  that passes, are incomplete: the release does not count a merged result until a merged run of a release diff has
  agreed with a whole run (#362).

Each check is passed, failed, running, incomplete, stale (evidence only on another commit or another base) or missing.
A job of a run on a branch that left no log (no runner took it) names no commit: its evidence is unverified and does
not count.
On the candidate, a failure decides (a later pass does not hide it: run the failed jobs again with `gh run rerun
<id> --failed`, whose latest attempt replaces them; a failure in a run given a branch, which a rerun cannot check
again, is replaced by a later pass in a run given the candidate's SHA), else a pass, but not while a job on the
candidate that runs the check goes on (it is running then, as it is without either); incomplete evidence never
passes. An older run of ci.yml or regressions.yml on the candidate counts as well: a failed job in it decides, and
while it goes on, the newer run's pass does not. A listing of runs or a log of a job that could not be read whole keeps
the report from being ready, as a failure may be in it.
The time left: the estimated minutes of scripts/run-checks.py for what has yet to start, as the machine time and as
the longest job of `--plan auto`; with what is running, from its start to `--now` (the planned tag time, default
now).

--record FILE keeps the answers it read from git and GitHub (only the fields it uses and the matching lines of logs);
--replay FILE answers from such a file instead, so that the report can be made again offline (the tests use this).
The files of --local and --self-mutation-dir are read each time, not recorded.

Exit status: 0 every item passed, 1 something is not passed, 2 usage, 3 an answer could not be read.
"""

import argparse
import datetime
import hashlib
import importlib.util
import io
import json
import os
import re
import shlex
import subprocess
import sys
import tempfile
import zipfile

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
CI = ".github/workflows/ci.yml"
REGRESSIONS = ".github/workflows/regressions.yml"
# The job of regressions.yml that checks the inputs and plans the batches: when it failed (a fixture that does not
# exist, `batches` out of range), the run tested nothing, and a rerun with the same inputs fails again
REGRESSIONS_PLAN = "plan"
# The days that regressions.yml keeps the artifact of its build (retention-days of the job build)
REGRESSIONS_BUILD_DAYS = 7
# A job of regressions.yml that runs fixtures: `regressions (<n>: <label>)`, before the batches `regression (<name>)`
FIXTURE_JOB = re.compile(r"^regressions? \(.+\)$")
CHECKS = ".github/workflows/checks.yml"
STATUSES = ("passed", "failed", "running", "incomplete", "stale", "missing")
ALLOW_ESCAPES = "--allow-escape-sequences"
LOG_LINE = re.compile(r"^\S+Z (checking [0-9a-f]{40}\b.*|Xcode \d.*|Apple Swift version .*|Swift version .*"
                      r"|  (?:BASE|CHECKS): .*|run-checks: [A-Za-z0-9_-]+(?: \(log: .*\)|: .*)"
                      r"|[A-Za-z0-9][A-Za-z0-9._-]*: (?:passed|FAILED|MISSING|DUPLICATED|NOT IN THE PLAN).*"
                      r"|all \d+ planned fixture\(s\) passed .*|refused input: .*)$")
# The lines of `scripts/regression-batches.py check` in the log of the job `regressions`, one per planned fixture
# (a fixture's name as scripts/regression-batches.py allows it)
FIXTURE_LINE = re.compile(r"^\S+Z ([A-Za-z0-9][A-Za-z0-9._-]*): passed(?:, [\d.]+ min)?$")
CHECK_END = re.compile(r"run-checks: ([A-Za-z0-9_-]+): (passed|FAILED[^,]*), (\d+) min: ?(.*)$")
TITLE = re.compile(r"^Checks of (\S+): (.*)$")
SHA = re.compile(r"^[0-9a-f]{40}$")


class Failure(Exception):
    pass


def load(name):
    """A script of scripts/ as a module (its file name has dashes)."""
    spec = importlib.util.spec_from_file_location(name.replace("-", "_"), os.path.join(REPO, "scripts", f"{name}.py"))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


# --- answers: git, GitHub, or a replayed file -------------------------------------------------------------------

class Source:
    def __init__(self, repo, replay=None):
        self.repo = repo
        self.gh = os.environ.get("RELEASE_READINESS_GH", "gh")
        self.escapes = True         # whether to give gh ALLOW_ESCAPES for a text answer
        self.replayed = None
        self.responses, self.facts = {}, {}
        if replay:
            try:
                with open(replay) as f:
                    data = json.load(f)
            except (OSError, ValueError) as error:
                raise Failure(f"--replay {replay}: {error}")
            self.replayed = data
            self.repo = repo or data.get("repo")
        if not self.repo:
            try:
                result = subprocess.run([self.gh, "repo", "view", "--json", "nameWithOwner", "-q", ".nameWithOwner"],
                                        capture_output=True, text=True)
            except OSError as error:
                raise Failure(f"cannot run gh ({error.strerror}): install it, or give --replay")
            if result.returncode != 0 or not result.stdout.strip():
                raise Failure("cannot tell the repository: give --repo OWNER/NAME")
            self.repo = result.stdout.strip()

    def api(self, path, keep=None, text=False):
        """The answer of `gh api <path>`, reduced by `keep` before it is recorded."""
        if self.replayed is not None:
            answers = self.replayed.get("responses", {})
            if path not in answers:
                raise Failure(f"the replayed file has no answer for {path}")
            return answers[path]
        def call(*flags):
            try:
                return subprocess.run([self.gh, "api", *flags, "-H", "Accept: application/vnd.github+json", path],
                                      capture_output=True, text=True)
            except OSError as error:
                raise Failure(f"cannot run gh ({error.strerror})")
        # gh 2.102 and later refuse to print a text answer that holds terminal escape sequences (a job's log holds the
        # colors of the script of each step) unless given ALLOW_ESCAPES; an older gh answers "unknown flag" (#678).
        # The text is then the same as an older gh printed.
        result = None
        if text and self.escapes:
            result = call(ALLOW_ESCAPES)
            if result.returncode != 0 and f"unknown flag: {ALLOW_ESCAPES}" in (result.stderr or ""):
                self.escapes, result = False, None    # a gh older than 2.102: it prints such text without the flag
        if result is None:
            result = call()
        if result.returncode != 0:
            raise Failure(f"gh api {path}: {(result.stderr or result.stdout).strip()}")
        try:
            value = result.stdout if text else json.loads(result.stdout or "null")
        except ValueError:
            raise Failure(f"gh api {path}: the answer is not JSON")
        value = keep(value) if keep else value
        self.responses[path] = value
        return value

    def download(self, path):
        """The bytes that `gh api <path>` answers (an artifact's zip); never replayed, as only a fact keeps what is
        read from them."""
        try:
            result = subprocess.run([self.gh, "api", path], capture_output=True)
        except OSError as error:
            raise Failure(f"cannot run gh ({error.strerror})")
        if result.returncode != 0:
            raise Failure(f"gh api {path}: {result.stderr.decode(errors='replace').strip()}")
        return result.stdout

    def fact(self, key, compute):
        """A value read from git (or another local source), by key."""
        if self.replayed is not None:
            facts = self.replayed.get("facts", {})
            if key not in facts:
                raise Failure(f"the replayed file has no fact {key}")
            return facts[key]
        # One report reads one state of the clone: a fact asked for again has the same answer, as when replayed (#591)
        if key not in self.facts:
            self.facts[key] = compute()
        return self.facts[key]

    def write(self, path):
        with open(path, "w") as f:
            json.dump({"repo": self.repo, "facts": self.facts, "responses": self.responses}, f, indent=1,
                      sort_keys=True)
            f.write("\n")


def git(*args):
    result = subprocess.run(["git", "-C", REPO, *args], capture_output=True, text=True)
    return result.stdout if result.returncode == 0 else None


def commit_of(ref):
    out = git("rev-parse", "--verify", "--quiet", f"{ref}^{{commit}}")
    return out.strip() if out else None


def is_ancestor(a, b):
    # A commit that is not in the clone is no ancestor; the report says where it matters (#591)
    return subprocess.run(["git", "-C", REPO, "merge-base", "--is-ancestor", a, b],
                          stderr=subprocess.DEVNULL).returncode == 0


def release_names(candidate):
    """`scripts/checks-for-change.py --release-names` of the candidate (from a copy: the names need no checkout)."""
    text = git("show", f"{candidate}:scripts/checks-for-change.py")
    if text is None:
        return None
    with tempfile.TemporaryDirectory() as directory:
        path = os.path.join(directory, "checks-for-change.py")
        with open(path, "w") as f:
            f.write(text)
        result = subprocess.run([sys.executable, "-I", path, "--release-names"], capture_output=True, text=True,
                                cwd=directory)
    return result.stdout.split() if result.returncode == 0 else None


def version_in(text):
    match = re.search(r'static let version = "([^"]+)"', text or "")
    return match.group(1) if match else None


def version_key(version):
    try:
        return tuple(int(p) for p in version.split("."))
    except (AttributeError, ValueError):
        return None


def read_facts(source, base, candidate):
    """What the report needs from git, by key, so that a replay needs no clone."""
    def compute():
        base_commit = commit_of(base)
        found = commit_of(candidate)
        main = commit_of("origin/main")
        version = version_in(git("show", f"{candidate}:Sources/MutatorRunner/ToolInfo.swift"))
        headings = [l for l in (git("show", f"{candidate}:CHANGELOG.md") or "").splitlines() if l.startswith("## [")]
        entries = (git("ls-tree", "--name-only", f"{candidate}", "changelog.d/") or "").split()
        fixtures = (git("ls-tree", "-d", "--name-only", f"{candidate}", "Fixtures/Regression/") or "").split()
        date = (git("show", "-s", "--format=%cI", candidate) or "").strip() or None
        return {
            "baseCommit": base_commit,
            "baseVersion": version_in(git("show", f"{base}:Sources/MutatorRunner/ToolInfo.swift")),
            "candidateFound": found == candidate,
            "candidateDate": date,
            "baseIsAncestor": bool(base_commit and found and is_ancestor(base_commit, candidate)),
            "originMain": main,
            "onOriginMain": bool(main and found and is_ancestor(candidate, main)),
            "version": version,
            "tagCommit": commit_of(f"refs/tags/v{version}") if version else None,
            "changelogHeadings": headings,
            "changelogEntries": [os.path.basename(e) for e in entries],
            # As scripts/regression-batches.py plans them: a hidden directory is not a fixture
            "regressionFixtures": sorted(n for n in (os.path.basename(f) for f in fixtures) if not n.startswith(".")),
            # The candidate's own script runs only for a commit of origin/main (reviewed and merged), never for another
            "releaseNames": release_names(candidate) if main and found and is_ancestor(candidate, main) else None,
        }
    return source.fact(f"git {base} {candidate}", compute)


def sources_changed(source, base_commit, candidate):
    """Whether code of a Swift file of Sources/ changed between the base and the candidate, as run-checks.py reads it
    (not comments and shown text alone, nor the generated texts); True when git cannot tell."""
    def compute():
        names = git("diff", "--name-only", base_commit, candidate, "--", "Sources/*.swift") if base_commit else None
        if names is None:
            return True
        return bool(names.strip()) and load("run-checks").swift_sources_changed(base_commit, candidate)
    return source.fact(f"sources changed {base_commit} {candidate}", compute)


def resolve(source, ref):
    """The commit that a ref names (the BASE of a job: a tag or origin/main), or None."""
    return source.fact(f"rev-parse {ref}", lambda: commit_of(ref))


# --- evidence ----------------------------------------------------------------------------------------------------

def item(check, status, reason, **fields):
    return {"check": check, "status": status, "reason": reason, **fields}


def parse_time(value):
    """A time of ISO 8601 in UTC; one without an offset is taken as UTC."""
    if not value:
        return None
    # fromisoformat of Python 3.9 takes neither Z nor more than six digits of a second (the logs of Actions have seven)
    text = re.sub(r"(\.\d{6})\d+", r"\1", value.replace("Z", "+00:00"))
    parsed = datetime.datetime.fromisoformat(text)
    if parsed.tzinfo is None:
        parsed = parsed.replace(tzinfo=datetime.timezone.utc)
    return parsed.astimezone(datetime.timezone.utc)


def normal_time(value):
    """A time as ISO 8601 in UTC with seconds (`2026-12-30T11:00:00Z`), so that times compare as text; None when
    it cannot be read."""
    try:
        parsed = parse_time(value)
    except ValueError:
        return None
    return parsed.strftime("%Y-%m-%dT%H:%M:%SZ") if parsed else None


def minutes_between(start, end):
    a, b = parse_time(start), parse_time(end)
    return round((b - a).total_seconds() / 60) if a and b else None


def version_items(facts, base, candidate):
    items = []
    version, base_version = facts["version"], facts["baseVersion"]
    newer = version_key(version) and version_key(base_version) and version_key(version) > version_key(base_version)
    items.append(item("version", "passed" if newer else "failed",
                      f"ToolInfo.version is {version or 'unreadable'}; the base {base} has {base_version or 'none'}"))
    headings = facts["changelogHeadings"]
    section = next((h for h in headings if h.startswith(f"## [{version}]")), None)
    items.append(item("changelog", "passed" if section else "failed",
                      f"CHANGELOG.md has `{section}`" if section else f"CHANGELOG.md has no section ## [{version}]"))
    unreleased = any(h.startswith("## [Unreleased]") for h in headings)
    items.append(item("unreleased", "failed" if unreleased else "passed",
                      "CHANGELOG.md still has ## [Unreleased]" if unreleased else "no ## [Unreleased] section"))
    left = [e for e in facts["changelogEntries"] if e != "README.md"]
    items.append(item("changelog.d", "failed" if left else "passed",
                      f"changelog.d/ still has {', '.join(left)}: collect them (releasing.md, step 4)" if left
                      else "changelog.d/ holds only its README"))
    tag = facts["tagCommit"]
    if tag and tag != candidate:
        items.append(item("tag", "failed", f"v{version} exists already, on {tag[:12]}: make the next version"))
    else:
        items.append(item("tag", "passed", f"v{version} is on the candidate already" if tag
                          else f"no tag v{version} yet (the tag is put on after this report is complete)"))
    items.append(item("history", "passed" if facts["baseIsAncestor"] and facts["onOriginMain"] else "failed",
                      "; ".join([f"the base {base} is {'' if facts['baseIsAncestor'] else 'not '}an ancestor of the"
                                 " candidate",
                                 f"the candidate is {'' if facts['onOriginMain'] else 'not '}on origin/main"
                                 f" ({str(facts['originMain'])[:12]})"])))
    return items


# At most this many pages of 100 runs are read from one listing; past it the report is not ready (a warning says why)
MAX_PAGES = 20


def all_runs(source, path):
    """(every run that the listing at `path` gives, page after page; a warning when not all could be read)."""
    keep = lambda v: {"total_count": v.get("total_count"), "workflow_runs": [pick_run(r) for r in v.get("workflow_runs", [])]}
    runs, total = [], 0
    for page in range(1, MAX_PAGES + 1):
        data = source.api(path if page == 1 else f"{path}&page={page}", keep)
        total = data.get("total_count") or 0
        runs += data["workflow_runs"]
        if len(runs) >= total:
            return runs, None
        if not data["workflow_runs"]:
            # The API gives at most 1,000 runs of a filtered listing: an empty page before the total is not the end
            return runs, f"{path}: {total} runs, only {len(runs)} could be read"
    return runs, f"{path}: {total} runs, only the newest {len(runs)} were read"


def runs_on(source, candidate, unread):
    """The runs of every workflow whose head is the candidate; `unread` gets a line when not all could be read."""
    runs, warning = all_runs(source, f"repos/{source.repo}/actions/runs?head_sha={candidate}&per_page=100")
    unread += [warning] if warning else []
    return runs


RUN_FIELDS = ["id", "path", "event", "display_title", "head_branch", "head_sha", "run_attempt", "status", "conclusion",
              "created_at", "updated_at", "html_url"]
JOB_FIELDS = ["id", "name", "status", "conclusion", "started_at", "completed_at", "runner_name", "labels", "html_url"]


def pick_run(run):
    return {k: run.get(k) for k in RUN_FIELDS}


def jobs_of(source, run_id, every_attempt=False):
    """The jobs of a run: of its latest attempt, or with `every_attempt` of all its attempts."""
    keep = lambda v: {"jobs": [{k: j.get(k) for k in JOB_FIELDS} for j in v.get("jobs", [])]}
    which = "all" if every_attempt else "latest"
    return source.api(f"repos/{source.repo}/actions/runs/{run_id}/jobs?filter={which}&per_page=100", keep)["jobs"]


def listed_runs(source, workflow, since, unread):
    """Runs of a workflow that may have checked out a commit of the day `since` (UTC) or later: those created since
    then, and older ones updated since then (an attempt run again with gh run rerun checks out a branch's head anew).
    `unread` gets a line for a listing that could not be read whole."""
    path = f"repos/{source.repo}/actions/workflows/{os.path.basename(workflow)}/runs?per_page=100"
    newer, warning = all_runs(source, f"{path}&created=%3E%3D{since}")
    unread += [warning] if warning else []
    # GitHub runs an attempt again only within 30 days of the run's creation; both workflows start only by hand
    day = datetime.date.fromisoformat(since)
    first, last = day - datetime.timedelta(days=30), day - datetime.timedelta(days=1)
    older, warning = all_runs(source, f"{path}&event=workflow_dispatch&created={first}..{last}")
    unread += [warning] if warning else []
    return newer + [r for r in older if (r.get("updated_at") or "")[:10] >= since]


def log_of(source, job_id):
    keep = lambda text: "\n".join(l for l in text.splitlines() if LOG_LINE.match(l)) + "\n"
    return source.api(f"repos/{source.repo}/actions/jobs/{job_id}/logs", keep, text=True)


def job_state(job):
    """passed, skipped, running, failed or never-ran (no runner: cancelled or not acquired)."""
    if job.get("status") != "completed":
        return "running"
    if job.get("conclusion") in ("success",):
        return "passed"
    if job.get("conclusion") in ("skipped", "neutral"):
        return "skipped"
    if not job.get("runner_name"):
        return "never-ran"
    return "failed" if job.get("conclusion") in ("failure", "timed_out") else "cancelled"


def earlier_failures(source, older, final=None, counts=None, jobs_for=None):
    """The older runs on the candidate in which a job failed on a runner (the job `final`, which fails whenever a job
    before it did not pass, left out), as [(run, the names of the failed jobs)], and the first older run that has not
    ended without such a failure yet (or None). A run still going counts with the jobs that failed in it already. A
    newer run, for example on another Xcode (the input `xcode`), does not hide such a failure: running that run's
    failed jobs again (gh run rerun <id> --failed) makes its latest attempt decide. `counts(run, job name)`, when
    given, says which failed jobs of a run count; `jobs_for(run)` reads a run's jobs instead of its latest attempt."""
    failed, going = [], None
    for run in older:
        if run["status"] == "completed" and run.get("conclusion") == "success":
            continue
        jobs = jobs_for(run) if jobs_for else jobs_of(source, run["id"])
        bad = [j["name"] for j in jobs
               if j["name"] != final and job_state(j) == "failed" and (counts is None or counts(run, j["name"]))]
        if bad:
            failed.append((run, bad))
        # A job that runs again since the run was listed as ended goes on as well
        elif (run["status"] != "completed" or any(job_state(j) == "running" for j in jobs)) and going is None:
            going = run
    return failed, going


def without_earlier_failure(source, items, older, final=None, counts=None, jobs_for=None):
    """`items`, each turned into failed when an older run on the candidate failed: a new run would not replace that
    failure (its own run's latest attempt does), whatever the newest run says. Each item lists every such run in
    `earlier`, so that each gets its rerun. While an older run on the candidate has not ended, a passed item is
    running: a job of it may still fail."""
    failed, going = earlier_failures(source, older, final, counts, jobs_for)
    for i in items:
        if failed:
            i["earlier"] = [run["id"] for run, _ in failed]
            i["earlier_created"] = {str(run["id"]): run.get("created_at") for run, _ in failed}
            if i["status"] != "failed":
                run, bad = failed[0]
                i.update(status="failed", reason=f"another run on the candidate, {run['id']}, failed:"
                         f" {', '.join(bad)}; a later run does not hide it", url=run["html_url"],
                         source=f"{os.path.basename(run['path'])} run {run['id']}")
        elif going and i["status"] == "passed":
            i.update(status="running", reason=f"another run on the candidate, {going['id']}, has not ended; a job"
                     " of it may still fail", url=going["html_url"],
                     source=f"{os.path.basename(going['path'])} run {going['id']}")
    return items


def ci_items(source, runs):
    ci = sorted((r for r in runs if r["path"] == CI and r["event"] in ("push", "workflow_dispatch")),
                key=lambda r: r["created_at"], reverse=True)
    if not ci:
        return [item("ci", "missing", "no run of ci.yml for a push or by hand on the candidate"),
                item("unit-tests (macOS)", "missing", "no run of ci.yml on the candidate")]
    return without_earlier_failure(source, newest_ci_items(source, ci[0]), ci[1:])


def newest_ci_items(source, run):
    jobs = jobs_of(source, run["id"])
    source_text = f"ci.yml run {run['id']} (attempt {run['run_attempt']}, {run['event']})"
    states = {j["name"]: job_state(j) for j in jobs}
    failed = [n for n, s in states.items() if s == "failed"]
    running = [n for n, s in states.items() if s == "running"]
    unfinished = [n for n, s in states.items() if s in ("never-ran", "cancelled")]
    if failed:
        status, reason = "failed", f"failed: {', '.join(failed)}"
    elif run["status"] != "completed":
        status, reason = "running", "the run has not ended" + ("" if jobs else " (no job has started)")
    elif not jobs:
        status, reason = "incomplete", f"the run ended without a job ({run.get('conclusion')})"
    elif running:
        status, reason = "running", f"running: {', '.join(running)}"
    elif unfinished:
        status, reason = "incomplete", f"did not finish (cancelled, or no runner took them): {', '.join(unfinished)}"
    else:
        status, reason = "passed", f"{len(jobs)} jobs passed or were skipped"
    items = [item("ci", status, reason, source=source_text, url=run["html_url"], commit=run["head_sha"])]
    mac = [j for j in jobs if j["name"].startswith("unit-tests")]
    if not mac and status == "running":
        items.append(item("unit-tests (macOS)", "running", "the run has not started it yet", source=source_text,
                          url=run["html_url"], commit=run["head_sha"]))
    elif not mac:
        items.append(item("unit-tests (macOS)", "missing", "the run has no job unit-tests", source=source_text,
                          url=run["html_url"], commit=run["head_sha"]))
    else:
        job = mac[0]
        state = job_state(job)
        why = {"passed": "passed", "running": "running", "skipped": "skipped, so it did not test the candidate",
               "failed": f"failed on a runner ({job.get('conclusion')})",
               "cancelled": "cancelled after it started",
               "never-ran": f"never ran: no runner took it ({job.get('conclusion')})"}[state]
        status = {"passed": "passed", "running": "running", "failed": "failed"}.get(state, "incomplete")
        items.append(item("unit-tests (macOS)", status, why, source=f"{source_text}, job {job['id']}",
                          url=job.get("html_url"), commit=run["head_sha"], toolchain=", ".join(job.get("labels") or []),
                          minutes=minutes_between(job.get("started_at"), job.get("completed_at"))
                          if job.get("runner_name") else None))
    return items


def regression_item(source, runs, listed, facts, candidate):
    mine = sorted((r for r in runs if r["path"] == REGRESSIONS), key=lambda r: r["created_at"], reverse=True)
    # A run whose job plan refused its inputs tested nothing: it neither decides nor fails the item
    mine = [r for r in mine if not refused_regression_run(source, r)]
    diagnostic = [r for r in mine if "(only " in (r.get("display_title") or "")]
    whole = [r for r in mine if r not in diagnostic]
    # A run of one fixture does not pass the item, but a fixture that failed in it, before or after the newest run of
    # all of them, is a failure on the candidate as well; only its jobs of fixtures count (not, say, a build that
    # could not select the Xcode given to it)
    counts = lambda run, name: run not in diagnostic or bool(FIXTURE_JOB.match(name))
    # Of a run of one fixture every attempt is read, as a later attempt whose build failed runs no fixture and would
    # hide a fixture that failed before: each job counts by its newest attempt that ran on a runner
    jobs_for = lambda run: newest_ran(jobs_of(source, run["id"], every_attempt=True)) if run in diagnostic \
        else jobs_of(source, run["id"])
    if not whole:
        other = [r for r in listed if r["head_sha"] != candidate and "(only " not in (r.get("display_title") or "")]
        if diagnostic:
            return without_earlier_failure(source, [item(
                "regressions", "incomplete", f"only a run of one fixture ({diagnostic[0]['display_title']}), which does"
                " not stand for the regressions", source=f"regressions.yml run {diagnostic[0]['id']}",
                url=diagnostic[0]["html_url"], commit=candidate)], diagnostic, final="regressions", counts=counts,
                jobs_for=jobs_for)[0]
        if other:
            return item("regressions", "stale", f"the newest run checked {other[0]['head_sha'][:12]}, not the candidate",
                        source=f"regressions.yml run {other[0]['id']}", url=other[0]["html_url"],
                        commit=other[0]["head_sha"])
        return item("regressions", "missing", "no run of regressions.yml on the candidate")
    return without_earlier_failure(source, [newest_regression_item(source, whole[0], facts)],
                                   [r for r in mine if r is not whole[0]], final="regressions", counts=counts,
                                   jobs_for=jobs_for)[0]


def refused_regression_run(source, run):
    """Whether a run of regressions.yml ended with its job plan refusing an input of the dispatch (its line
    "refused input: ..."), and no other job of it (the summing job `regressions` aside) ran on a runner in any
    attempt: it tested nothing, and a rerun fails the same way. A plan that failed otherwise (out of time, a checkout,
    a fixture's name that the tree got wrong) counts as a failure, and so does a run whose earlier attempt ran
    fixtures."""
    if run["status"] != "completed" or run.get("conclusion") == "success":
        return False
    plans = [j for j in jobs_of(source, run["id"]) if j["name"] == REGRESSIONS_PLAN and job_state(j) == "failed"]
    if not plans:
        return False
    if any(j["name"] not in (REGRESSIONS_PLAN, "regressions") and j.get("runner_name")
           for j in jobs_of(source, run["id"], every_attempt=True)):
        return False
    try:
        log = log_of(source, plans[0]["id"])
    except Failure:
        return False
    return any(re.match(r"^\S+Z refused input: ", l) for l in log.splitlines())


def newest_ran(jobs):
    """Of the jobs of every attempt, for each name the newest that passed, failed or still runs (else the newest): an
    attempt cancelled, out of time or without a runner does not replace what an earlier one showed."""
    newest = {}
    ended = lambda job: job_state(job) in ("passed", "failed", "running")
    for j in sorted(jobs, key=lambda j: j["id"]):
        if ended(j) or j["name"] not in newest or not ended(newest[j["name"]]):
            newest[j["name"]] = j
    return list(newest.values())


def newest_regression_item(source, run, facts):
    jobs = jobs_of(source, run["id"])
    where = dict(source=f"regressions.yml run {run['id']} (attempt {run['run_attempt']})", url=run["html_url"],
                 commit=run["head_sha"], created={str(run["id"]): run.get("created_at")})
    final = next((j for j in jobs if j["name"] == "regressions"), None)
    # One job per fixture, `regression (<name>)`, before the fixtures ran in batches, `regressions (<n>: <label>)`
    per_fixture = {m.group(1): j for j in jobs if (m := re.match(r"^regression \((.+)\)$", j["name"]))}
    batched = any(re.match(r"^regressions \(\d+: .*\)$", j["name"]) for j in jobs)
    # The job regressions fails whenever a job before it did not pass, also when no runner took that job: a
    # failure counts only from a job that ran on a runner, before the final one
    before = [j for j in jobs if j is not final]
    bad = [j["name"] for j in before if job_state(j) == "failed"]
    if bad:
        return item("regressions", "failed", f"failed: {', '.join(bad)}", **where)
    if any(job_state(j) == "running" for j in jobs) or run["status"] != "completed":
        return item("regressions", "running", "the run has not ended", **where)
    unfinished = [j["name"] for j in before if job_state(j) in ("never-ran", "cancelled")]
    if unfinished:
        return item("regressions", "incomplete", f"did not finish (cancelled, or no runner took them):"
                    f" {', '.join(unfinished)}", **where)
    if final is not None and job_state(final) == "failed":
        return item("regressions", "failed", "the job regressions failed", **where)
    if final is None or job_state(final) != "passed":
        return item("regressions", "incomplete", "the job regressions did not pass (cancelled, or no runner)", **where)
    expected = facts["regressionFixtures"]
    if batched:
        # A batch's label names only its first fixture: the job `regressions` prints one line per planned fixture
        try:
            log = log_of(source, final["id"])
        except Failure as error:
            # An expired log: what the run covered can no longer be shown
            return item("regressions", "incomplete", f"the log of the job regressions cannot be read ({error})",
                        **where)
        passed = sorted({m.group(1) for l in log.splitlines() if (m := FIXTURE_LINE.match(l))})
        if passed != expected:
            missing = sorted(set(expected) - set(passed))
            return item("regressions", "incomplete", f"{len(set(passed) & set(expected))} of {len(expected)} fixtures"
                        f" passed in the log of the job regressions; missing: {', '.join(missing) or 'none'}", **where)
        return item("regressions", "passed", f"{len(passed)} fixtures passed", **where)
    # Each directory of Fixtures/Regression must have had its job `regression (<name>)`; a run whose jobs are named
    # otherwise does not show which fixtures it ran
    if sorted(per_fixture) != expected:
        missing = sorted(set(expected) - set(per_fixture))
        return item("regressions", "incomplete", f"{len(per_fixture)} of {len(expected)} fixtures had a job; missing:"
                    f" {', '.join(missing) or 'none'}", **where)
    return item("regressions", "passed", f"{len(per_fixture)} fixtures passed", **where)


def parse_log(text):
    """From a log of a job of checks.yml: the commit, the toolchain, BASE, CHECKS and each check's result."""
    info = {"commit": None, "xcode": None, "swift": None, "base": None, "checks": None, "started": set(), "results": {}}
    for line in text.splitlines():
        body = line.split(" ", 1)[1] if " " in line else line
        if m := re.match(r"checking ([0-9a-f]{40})\b", body):
            info["commit"] = m.group(1)
        elif body.startswith("Xcode "):
            info["xcode"] = body.strip()
        elif body.startswith(("Apple Swift version", "Swift version")):
            info["swift"] = body.strip()
        elif body.startswith("  BASE: "):
            info["base"] = body[len("  BASE: "):].strip()
        elif body.startswith("  CHECKS: "):
            info["checks"] = body[len("  CHECKS: "):].split()
        elif m := CHECK_END.match(body):
            stamp = line.split(" ", 1)[0] if " " in line else None
            info["results"][m.group(1)] = (m.group(2), int(m.group(3)), m.group(4).strip(), stamp)
        elif m := re.match(r"run-checks: ([A-Za-z0-9_-]+) \(log: ", body):
            info["started"].add(m.group(1))
    return info


def github_check_items(source, listed, names, facts, candidate, base, unread):
    """Evidence for the release checks from runs of checks.yml."""
    items = []
    for run in listed:
        if run["event"] != "workflow_dispatch":
            continue
        title = TITLE.match(run.get("display_title") or "")
        if not title:
            continue
        # run-checks.py takes names separated by spaces or commas
        ref, titled = title.group(1), re.split(r"[\s,]+", title.group(2).strip())
        if not set(titled) & set(names):
            continue
        run_where = f"checks.yml run {run['id']}"
        if SHA.match(ref) and ref != candidate:
            for name in set(titled) & set(names):
                items.append(item(name, "stale", f"run on {ref[:12]} (by its title), not the candidate", source=run_where,
                                  url=run["html_url"], commit=ref, at=run["created_at"]))
            continue
        # A run given a branch checks out the branch's head again when its jobs run again, so a later attempt can
        # test another commit: every attempt is read, and a failure on the candidate in any of them counts
        jobs = [j for j in jobs_of(source, run["id"], every_attempt=not SHA.match(ref)) if j["name"].startswith("checks")]
        # A run given a branch (ref=main) whose head was the candidate when it started has probably checked it out:
        # while it runs without a log it counts as running, never as passed; its log decides once it ends
        on_branch = ref == run.get("head_branch") and run.get("head_sha") == candidate
        if not jobs and run["status"] != "completed" and (ref == candidate or on_branch):
            # The jobs of the checks exist only once the job plan has ended
            for name in set(titled) & set(names):
                items.append(item(name, "running", "the run waits for its plan", source=run_where, url=run["html_url"],
                                  commit=candidate, job=f"run {run['id']}", started=None, at=run["created_at"]))
            continue
        seen = set()
        logs = {}
        for job in jobs:
            if job.get("runner_name") and job.get("status") == "completed":
                try:
                    logs[job["id"]] = parse_log(log_of(source, job["id"]))
                except Failure as error:
                    # An expired log, or one not uploaded yet: the job is then one without a log, and the report is
                    # not ready (a failure in it would be hidden by a later pass)
                    unread.append(f"checks.yml job {job['id']}: its log could not be read ({error})")
                    continue
                seen |= set(logs[job["id"]]["checks"] or [])
        for job in jobs:
            where = dict(source=f"{run_where}, job {job['id']}", url=job.get("html_url") or run["html_url"])
            label = re.match(r"^checks \((.*)\)$", job["name"])
            label = label.group(1) if label else ""
            info = logs.get(job["id"])
            if info is None:
                # A shortened label: the title's names that no other job's log named (compare-reports can be in
                # every job that holds a pair, so it is never taken away)
                listed_names = ([n.strip() for n in label.split(",")] if " more" not in label
                                else [n for n in titled if n not in seen or n == "compare-reports"])
                state = job_state(job)
                # Without a log the commit is known only from the title's full SHA (the head of a run started by
                # hand is the branch it was started from, not the ref it was given)
                on = ref == candidate or (state == "running" and on_branch)
                for name in set(listed_names) & set(names):
                    if state == "running" and on:
                        items.append(item(name, "running", "the job is " + (
                            "running" if job.get("started_at") else "waiting for a runner") + (
                            "" if ref == candidate else f" on {ref}, whose head was the candidate when the run started;"
                            " its log decides once it ends"), commit=candidate,
                            job=job["id"], started=job.get("started_at"),
                            at=job.get("started_at") or run["created_at"], **where))
                    elif on:
                        items.append(item(name, "incomplete", f"the job ended without a log to read ({state}):"
                                          " no result", commit=candidate, at=run["created_at"], **where))
                    else:
                        items.append(item(name, "unverified", f"run on {ref}, and the job has no log ({state}) that"
                                          " names its commit: not counted", at=run["created_at"], **where))
                continue
            checked = info["checks"] or [n.strip() for n in label.split(",")]
            toolchain = ", ".join(t for t in (info["xcode"], info["swift"]) if t) or None
            for name in set(checked) & set(names):
                common = dict(commit=info["commit"], toolchain=toolchain, inputs={"BASE": info["base"],
                              "CHECKS": " ".join(checked)}, at=job.get("completed_at"), bySha=ref == candidate,
                              **where)
                if info["commit"] != candidate:
                    items.append(item(name, "stale", f"the job checked out {str(info['commit'])[:12]}, not the"
                                      " candidate", **common))
                    continue
                if name == "self-mutation" and resolve(source, info["base"] or "") != facts["baseCommit"]:
                    items.append(item(name, "stale", f"compared with {info['base']}, not with {base}", **common))
                    continue
                if name not in info["results"]:
                    items.append(item(name, "incomplete", "the job ended without the check's line of result"
                                      f" (job {job.get('conclusion')}): not a finished check", **common))
                    continue
                outcome, minutes, line, stamp = info["results"][name]
                # A check cut short (Ctrl-C or the job's time limit: exit 130, or self-mutation's INCOMPLETE) has not
                # finished, whatever its exit code
                if "INCOMPLETE" in line or "exit 130" in outcome:
                    common["at"] = normal_time(stamp) or common["at"]
                    items.append(item(name, "incomplete", line or outcome, minutes=minutes, **common))
                    continue
                passed = outcome == "passed"
                # Each check is dated by its own line of result, not by the end of its job
                common["at"] = normal_time(stamp) or common["at"]
                items.append(item(name, "passed" if passed else "failed", line or outcome, minutes=minutes,
                                  pairs=compared_pairs(name, checked), **common))
    return items


# --- local records -----------------------------------------------------------------------------------------------

def local_items(paths, names, facts, candidate, base):
    items = []
    for path in paths:
        try:
            with open(path, encoding="utf-8") as f:
                lines = f.readlines()
        except OSError as error:
            raise Failure(f"--local {path}: {error.strerror}")
        for number, text in enumerate(lines, 1):
            try:
                record = json.loads(text)
            except ValueError:
                continue
            if not isinstance(record, dict):
                continue
            name = record.get("check")
            if name not in names:
                continue
            toolchain = ", ".join(t for t in (record.get("toolchain") or {}).values() if t) or None
            common = dict(source=f"local record {os.path.basename(path)}:{number}", commit=record.get("head"),
                          toolchain=toolchain, inputs={"base": record.get("base"), "checks": record.get("checks")},
                          at=record.get("ended"), minutes=record.get("minutes"))
            if record.get("head") != candidate:
                items.append(item(name, "stale", f"run at {str(record.get('head'))[:12]}, not the candidate", **common))
            elif record.get("dirty"):
                items.append(item(name, "stale", "run on a tree with uncommitted changes", **common))
            elif name == "self-mutation" and record.get("builtFromHead") is not True:
                items.append(item(name, "incomplete", "the record does not show that the tool of the whole run was"
                                  " built from the candidate (a run continued with --resume after it began on another"
                                  " tree, or a record older than this field)", **common))
            elif name == "self-mutation" and record.get("baseCommit") != facts["baseCommit"]:
                items.append(item(name, "stale", f"compared with {record.get('base')}, not with {base}", **common))
            elif record.get("result") == "passed":
                items.append(item(name, "passed", record.get("line") or "passed",
                                  pairs=compared_pairs(name, record.get("checks") or []), **common))
            elif record.get("result") == "interrupted" or "INCOMPLETE" in (record.get("line") or "") or record.get(
                    "exit") == 130:
                # Ctrl-C, or a run that the check's judgement found cut short (a time limit, a shard, a sample)
                items.append(item(name, "incomplete", f"not finished: {record.get('line') or ''}", **common))
            else:
                items.append(item(name, "failed", record.get("line") or "failed",
                                  pairs=compared_pairs(name, record.get("checks") or []), **common))
    return items


def run_checks_in_use(directory):
    """Whether a scripts/self-mutation.sh holds the lock of `directory` (its flock on .lock)."""
    import fcntl
    try:
        descriptor = os.open(os.path.join(directory, ".lock"), os.O_RDONLY)
    except OSError:
        return False
    try:
        fcntl.flock(descriptor, fcntl.LOCK_EX | fcntl.LOCK_NB)
        return False
    except OSError:
        return True
    finally:
        os.close(descriptor)


def self_mutation_dir_items(directories, facts, candidate, base, source):
    """Directories of scripts/self-mutation.sh, judged by run-checks.py's judgement against the candidate."""
    items = []
    run_checks = load("run-checks") if directories else None
    evidence = load("self-mutation-evidence") if directories else None
    for directory in directories:
        directory = os.path.abspath(directory)
        record = run_checks.read_json(os.path.join(directory, "selection.json")) or {}
        status, line = run_checks.judge_self_mutation(directory, head=candidate)
        report = run_checks.self_mutation_report(directory) or {}
        common = dict(source=f"self-mutation directory {os.path.basename(directory)}", commit=record.get("head"),
                      inputs={"since": record.get("since"), "checkBase": record.get("checkBase")},
                      at=record.get("finishedAt"))
        # The check's run on the fallback file, when nothing since its base had a mutant: the file alone as its
        # argument, and the note that run-checks.py gives it for that base
        check_base = record.get("checkBase")
        fallback = (bool(check_base) and record.get("arguments") == [run_checks.SELF_MUTATION_FALLBACK]
                    and record.get("note") == run_checks.fallback_note(check_base)
                    and resolve(source, check_base) == facts["baseCommit"])
        # The run on everything since the base is given `--since <base>` and nothing else (as run-checks.py gives it);
        # files, a directory, --only, --exclude or any other option make it a part of the run
        arguments = record.get("arguments") or []
        whole = len(arguments) == 2 and arguments[0] == "--since"
        # The tool reports changes of the config file apart from those of the sources (configChanged)
        dirty = isinstance(report.get("commit"), dict) and (report["commit"].get("dirty")
                                                            or report["commit"].get("configChanged"))
        unfinished = record and record.get("exitStatus") is None
        if not record:
            items.append(item("self-mutation", "incomplete", line, **common))
        elif run_checks.self_mutation_runner(record.get("arguments")) == "swiftpm":
            # A run on Linux decides only Killed; its Survived would be counted as a verdict it does not make
            items.append(item("self-mutation", "incomplete", f"{line}; the release counts runs of xcodebuild on macOS",
                              **common))
        elif record.get("head") != candidate:
            items.append(item("self-mutation", "stale", f"run at {str(record.get('head'))[:12]}, not the candidate",
                              **common))
        elif dirty:
            items.append(item("self-mutation", "stale", "run on a tree with uncommitted changes (sources or config)",
                              **common))
        elif not report and not unfinished:
            # A run that ended before its report (a failed build or baseline) leaves no record of the tree's state
            items.append(item("self-mutation", "incomplete", f"{line}; the run left no report.json, so whether the"
                              " tree had uncommitted changes cannot be read", **common))
        elif unfinished and run_checks_in_use(directory):
            began = (record.get("resumedAt") or [None])[-1] or record.get("startedAt")
            items.append(item("self-mutation", "running", "the run is going (it holds the lock of its directory)",
                              job=f"local {directory}", started=began, **common))
        elif unfinished or "INCOMPLETE" in line:
            items.append(item("self-mutation", "incomplete", line, **common))
        elif record.get("builtFromHead") is not True:
            items.append(item("self-mutation", "incomplete", f"{line}; the record does not show that the tool was built"
                              " from the candidate (XCMUTATE_BIN named another build, or the record is older than"
                              " this field)", **common))
        elif fallback and sources_changed(source, facts["baseCommit"], candidate):
            # The directory holds the run on the fallback file only: nothing in it shows that the run on the Swift
            # files changed since the base made no mutant
            items.append(item("self-mutation", "incomplete", f"{line}; Swift files of Sources/ changed since {base},"
                              " and the directory does not show that they had no mutant: give --local with the"
                              " results.jsonl of scripts/run-checks.py self-mutation, or run it on GitHub", **common))
        elif fallback:
            items.append(item("self-mutation", "passed" if status == 0 else "failed", line, **common))
        elif not record.get("since") or record.get("sinceCommit") != facts["baseCommit"]:
            items.append(item("self-mutation", "stale", f"compared with {record.get('since') or 'nothing (no --since)'},"
                              f" not with {base}", **common))
        elif (whole and check_base and not record.get("note") and not record.get("mergedParts")
              and isinstance(report.get("commit"), dict) and report["commit"].get("sha") == candidate
              and record.get("exitStatus") == 0 and not report.get("results") and not report.get("pendingKeys")
              and not report.get("skippedFiles") and sources_changed(source, facts["baseCommit"], candidate)):
            # The check's run: Swift code of Sources/ changed and none of its lines has a mutant, which
            # scripts/run-checks.py takes as the result (it goes on to the fallback file only when no Swift file of
            # Sources/ changed); the facts of the report say whether they changed, so a replay agrees
            items.append(item("self-mutation", "passed", f"self-mutation: no mutant in the lines of Sources/ that"
                              f" changed since {base}", **common))
        elif status != 0:
            items.append(item("self-mutation", "failed", line, **common))
        elif record.get("mergedParts"):
            # A merged result of scripts/self-mutation-queue.py, validated against its plan and parts without running
            # anything; the release does not count a valid one until a merged run of a release diff has been shown to
            # agree with a whole run (#362)
            problems = evidence.validate(directory, candidate, facts["baseCommit"])
            if problems:
                items.append(item("self-mutation", "incomplete", f"{line}; a merged result of"
                                  f" {record.get('mergedParts')} parts that does not stand for the whole run:"
                                  f" {problems[0]}" + (f" (and {len(problems) - 1} more problems: run"
                                                       " scripts/self-mutation-evidence.py validate)"
                                                       if len(problems) > 1 else ""), **common))
            elif not report.get("results"):
                # As for a whole run: the check goes on to its fallback file then
                items.append(item("self-mutation", "incomplete", f"{line}; the check would go on to its fallback"
                                  " file: run it with scripts/run-checks.py", **common))
            else:
                items.append(item("self-mutation", "incomplete", f"{line}; a valid merged result of"
                                  f" {record.get('mergedParts')} parts (scripts/self-mutation-queue.py), which the"
                                  " release does not count until a merged run of a release diff has agreed with a"
                                  " whole run (#362)", **common))
        elif not whole or record.get("note") or report.get("shard") or report.get("sampling"):
            # A part of a run split by file (or a shard or a sample): not the run on everything since the base
            items.append(item("self-mutation", "incomplete", f"{line}; a part of the run (given"
                              f" {' '.join(arguments)}, not only --since): parts count only once merged results can"
                              " be validated (#264)", **common))
        elif not report.get("results"):
            # The check goes on to the fallback file then; a run by hand without a mutant ran the tool on nothing
            items.append(item("self-mutation", "incomplete", f"{line}; the check would go on to its fallback file:"
                              " run it with scripts/run-checks.py", **common))
        else:
            items.append(item("self-mutation", "passed", line, **common))
    return items


# --- self-mutation of each merged pull request ----------------------------------------------------------------------

# The authors of a pull request whose description's explanations of survivors count at the release (GitHub's
# author_association of those who can push: not MEMBER, which an organization can give without write access)
TRUSTED_AUTHORS = ("OWNER", "COLLABORATOR")


def first_parents(source, base_commit, candidate):
    """The commits of main from the base to the candidate, oldest first, each with its first parent: a pull request is
    merged as one commit, and its first parent is main just before the merge."""
    def compute():
        out = git("log", "--reverse", "--first-parent", "--format=%H %P", f"{base_commit}..{candidate}")
        if out is None:
            return None
        return [{"commit": l.split()[0], "parent": (l.split()[1:] or [None])[0], "merge": len(l.split()) > 2}
                for l in out.splitlines() if l.strip()]
    return source.fact(f"first parents {base_commit} {candidate}", compute)


def commit_date(source, commit):
    """The committer date of a commit (ISO 8601), or None."""
    return source.fact(f"date {commit}", lambda: (git("show", "-s", "--format=%cI", commit) or "").strip() or None)


def merged_as(source, commit, merged_commits):
    """The pull request merged with `commit` on main: as its merge commit, or as an earlier commit of a rebase merge
    whose merge commit (its last) is one of `merged_commits`; None for a commit pushed without one."""
    keep = lambda v: [{"number": p.get("number"), "merge_commit_sha": p.get("merge_commit_sha"),
                       "merged_at": p.get("merged_at"), "created_at": p.get("created_at"),
                       "head": (p.get("head") or {}).get("sha"),
                       "body": p.get("body"), "html_url": p.get("html_url"),
                       "author_association": p.get("author_association")} for p in (v or [])]
    pulls = cached(("pulls", commit), lambda: source.api(f"repos/{source.repo}/commits/{commit}/pulls", keep))
    found = [p for p in pulls if p.get("merged_at") and p.get("merge_commit_sha") == commit]
    found += [p for p in pulls if p.get("merged_at") and p.get("merge_commit_sha") in merged_commits and p not in found]
    return found[0] if found else None


# The commit from which scripts/run-checks.py fails self-mutation on a Survived mutant (#226): before it, the check
# passed whatever survived, so a run with an older head's scripts is no evidence
FAILS_ON_SURVIVED = "4dffaf741c4934ddf5e05de591dc251b84b4bdc8"


def fails_on_survived(source, head):
    """Whether the head's scripts/run-checks.py fails self-mutation on a Survived mutant (the head contains
    FAILS_ON_SURVIVED, by GitHub's compare); None when GitHub does not tell."""
    keep = lambda v: {"status": (v or {}).get("status")}
    try:
        status = source.api(f"repos/{source.repo}/compare/{FAILS_ON_SURVIVED}...{head}", keep)["status"]
    except Failure:
        return None
    return status in ("ahead", "identical") if status else None


def merge_base_on_github(source, parent, head):
    """The merge base of main before the merge (`parent`) and the pull request's head, from GitHub (the head of a
    merged pull request need not be in this clone); None when GitHub does not give it."""
    keep = lambda v: {"merge_base_commit": {"sha": ((v or {}).get("merge_base_commit") or {}).get("sha")}}
    try:
        return source.api(f"repos/{source.repo}/compare/{parent}...{head}", keep)["merge_base_commit"]["sha"]
    except Failure:
        return None


def pull_targets(source, facts, candidate):
    """What has to have its own self-mutation: each pull request merged on main since the base with a commit that
    changed code of a Swift file of Sources/ (as run-checks.py reads it), and each such commit pushed without one, as
    {label, commit, head, since, body, url}. For a merged pull request, its head, compared with its merge base with main
    before the merge (the parent of its merge commit): the lines that the pull request changed, as scripts/run-checks.py
    self-mutation runs on them (--base origin/main, rebased on main). The commits of a rebase merge are one row. A
    commit pushed without a pull request is its own head, compared with its parent. `since` is None when GitHub does
    not give the merge base."""
    commits = first_parents(source, facts["baseCommit"], candidate)
    if commits is None:
        raise Failure(f"git log --first-parent {facts['baseCommit'][:12]}..{candidate[:12]} failed: the commits merged"
                      " since the base, whose self-mutation the release needs, could not be read (git fetch origin)")
    by_commit = {c["commit"]: c for c in commits}
    order = [c["commit"] for c in commits]
    targets, seen = [], set()
    for c in commits:
        if c.get("merge") and c["parent"] and sources_changed(source, c["parent"], c["commit"]):
            # A merge commit on main is read only as a pull request's merge commit (its head the other parent).
            # Another one (a branch with main merged in, then fast-forwarded; a merge pushed by hand) brings commits
            # that the first-parent line does not show: their pull requests cannot be told here. Its diff from its
            # first parent holds all it brings, so one that brought no code of Sources/ needs nothing
            try:
                pull = merged_as(source, c["commit"], by_commit)
            except Failure as error:
                targets.append({"runner": None, "label": c["commit"][:12], "commit": c["commit"], "head": c["commit"],
                                "since": None, "body": "", "url": None, "since_is": "its merge base", "created": None,
                                "merged": None, "head_in_main": True,
                                "why": f"GitHub did not tell which pull request merged {c['commit'][:12]} ({error})"})
                continue
            if not pull or not pull.get("head") or pull["head"] == c["commit"]:
                targets.append({"runner": None, "label": c["commit"][:12], "commit": c["commit"], "head": c["commit"],
                                "since": None, "body": "", "url": None, "since_is": "its merge base", "created": None,
                                "merged": None, "head_in_main": True,
                                "why": f"{c['commit'][:12]} is a merge commit on main that is no pull request's merge"
                                       " commit: the commits it brings, and their pull requests, are not read here"
                                       " (look at them by hand)"})
                continue
        if not c["parent"] or not sources_changed(source, c["parent"], c["commit"]):
            continue
        try:
            pull = merged_as(source, c["commit"], by_commit)
        except Failure as error:
            # Which pull request merged it is unknown: that row is incomplete, not the whole report
            targets.append({"runner": None, "label": c["commit"][:12], "commit": c["commit"], "head": c["commit"],
                            "since": None, "body": "", "url": None, "since_is": "its merge base", "created": None,
                            "merged": None, "head_in_main": True,
                            "why": f"GitHub did not tell which pull request merged {c['commit'][:12]} ({error})"})
            continue
        if pull and pull.get("head"):
            if pull["number"] in seen:
                continue
            seen.add(pull["number"])
            merge = by_commit.get(pull["merge_commit_sha"], c)
            if pull["head"] == merge["commit"]:
                # Merged as its own commits (a fast-forward): main before the merge is the parent of the earliest
                # commit of main that belongs to the pull request, not the parent of its head
                first = order.index(merge["commit"])
                try:
                    while first > 0 and (merged_as(source, order[first - 1], by_commit) or {}).get("number") == pull["number"]:
                        first -= 1
                    since = commits[first]["parent"]
                except Failure:
                    since = None
            else:
                since = merge_base_on_github(source, merge["parent"], pull["head"])
            # The description is read as it is now, and its author can edit it after the merge: its explanations count
            # only when that author can push to the repository anyway
            trusted = pull.get("author_association") in TRUSTED_AUTHORS
            targets.append({"runner": fails_on_survived(source, pull["head"]),
                            "label": f"#{pull['number']}", "commit": merge["commit"], "head": pull["head"],
                            "since": since, "body": (pull.get("body") or "") if trusted else "",
                            "url": pull.get("html_url"), "since_is": "its merge base",
                            "created": pull.get("created_at"), "merged": pull.get("merged_at"),
                            # Squash- or rebase-merged (one parent, another commit than the head): main never holds
                            # the head
                            "head_in_main": merge.get("merge") is not False or pull["head"] == merge["commit"]})
        else:
            targets.append({"runner": fails_on_survived(source, c["commit"]),
                            "label": c["commit"][:12], "commit": c["commit"], "head": c["commit"], "since": c["parent"],
                            "body": "", "url": None, "since_is": "its parent (pushed without a pull request)",
                            "created": None, "merged": None, "head_in_main": True})
    return targets


# What the line of a run on the fallback file says (scripts/run-checks.py fallback_note): it mutated none of the lines
# that changed, so it is never a pull request's self-mutation
FALLBACK_LINE = "only shows that the tool runs on its source"
FALLBACK_REASON = "it ran on the fallback file"


def rebased(same):
    """What a reason adds for a run on an earlier head of the same change."""
    return f" (on {same['head'][:12]}, which changed the same since its merge base)" if same else ""
OLD_RUNNER_REASON = "the head's scripts/run-checks.py passes self-mutation whatever survives (before #226)"


# The diff that change_id hashes: the same text whatever the user's git config says about diffs
CHANGE_DIFF = ["-c", "diff.noprefix=false", "-c", "diff.mnemonicPrefix=false", "-c", "diff.suppressBlankEmpty=false",
               "-c", "diff.relative=false", "-c", "core.quotePath=true", "diff", "--no-color", "--no-ext-diff",
               "--no-textconv", "--binary", "--full-index", "--no-renames", "-U3", "--diff-algorithm=myers",
               "--indent-heuristic", "--src-prefix=a/", "--dst-prefix=b/", "-O/dev/null"]
# The line numbers of a hunk's header, which a rebase moves. The text that git shows after them (the nearest line above
# that starts a declaration at the start of a line: in Swift, usually the type around the hunk) is kept, so that the
# same lines between the same context in another declaration are another change; a rebase that put a new such line
# above the hunk gives another id too, and the run is then not counted
HUNK_NUMBERS = re.compile(rb"^@@ -\d+(?:,\d+)? \+\d+(?:,\d+)? @@")


def change_id(source, since, head, paths=()):
    """What a head changed since a commit, as an id: the diff from the merge base of the two to the head, made with
    fixed options whatever the git config (three lines of context, no textconv or external diff, the contents of
    binary files, no renames), without what a rebase changes by itself (the blob ids of its `index` lines and the line
    numbers of its hunks), hashed whole. As with `git patch-id --verbatim`, a rebase that changed none of those lines
    gives the same id; unlike it, a binary file's contents and the declaration that git names in each hunk's header
    count too, so that the same lines in another declaration are not the same change. A resolved conflict, an added commit, a changed line
    or a changed line of context gives another. None when git cannot tell (a commit not in the clone) or the head
    changed nothing since it."""
    def compute():
        base = git("merge-base", since, head)
        if not base:
            return None
        diff = subprocess.run(["git", "-C", REPO, *CHANGE_DIFF, base.strip(), head, "--", *paths], capture_output=True)
        if diff.returncode != 0 or not diff.stdout:
            return None
        lines = [HUNK_NUMBERS.sub(b"@@ @@", line) for line in diff.stdout.split(b"\n")
                 if not line.startswith(b"index ")]
        return {"base": base.strip(), "id": hashlib.sha256(b"\n".join(lines)).hexdigest()}
    if not (since and head):
        return None

    def recorded():
        try:
            return source.fact(" ".join(["change", since, head, *paths]), compute)
        except Failure:
            # A replayed file without that fact: not known, so not the same change
            return None
    # Read once for every row and line of results.jsonl that asks (each takes two runs of git)
    return cached(("change", since, head, *paths), recorded)


def same_change(source, target, record, path=None, plans=None):
    """For a line of results.jsonl on another head than the target's: {head, since} of that run when it changed the
    same as the pull request (the same patch-id since each one's merge base: the head was rebased onto a later main
    without a change of its own lines), else None. `since` is the merge base that the run compared with."""
    theirs = change_id(source, record.get("since") or record.get("baseCommit"), record.get("head"))
    if not theirs:
        return None
    ours = change_id(source, target["since"], target["head"])
    if not ours or ours["id"] != theirs["id"]:
        return None
    same = {"head": record["head"], "since": theirs["base"]}
    if ours["base"] != theirs["base"]:
        # Main changed code between the merge bases: the run stands for no run of the merged head (#557)
        try:
            if main_changed_code(source, theirs["base"], ours["base"]):
                same["main"] = MAIN_CHANGED_CODE
        except Failure:
            same["main"] = "git could not tell what main changed between the merge bases"
        # ... unless a plan at the merged head makes every mutant that the run detected or that Survived (#558, #586):
        # then every mutant it detected, and every other one of the plan, runs again at the candidate
        if same.get("main") == MAIN_CHANGED_CODE and path is not None:
            agreed, why, others = plan_covers_run(plans, target, path, record)
            if agreed:
                same.pop("main")
                # Nothing to run again when neither made a mutant of the pull request's lines
                if others or named_keys_or_why(path, record)[0]:
                    same["rerunAll"] = agreed
                    same["planOthers"] = others
                else:
                    same["noMutants"] = agreed
            else:
                same["main"] = f"{MAIN_CHANGED_CODE}; {why}"
    return same


def local_pull_items(paths, target, explains, head=None, others=None, source=None, plans=None, carried=None):
    """Evidence for one target from results.jsonl: a whole run of self-mutation on its head (or `head`, the candidate),
    --since its merge base. At the candidate, `others` tells whether the survivors of a run are all on lines that
    later pull requests changed (later_survivors), and `carried` whether the description explains a survivor as it did
    on the head (carried_explanation, #601). With `source`, a run on an earlier head of the pull request counts
    as one on its head when it changed the same since its own merge base (same_change: the head was only rebased, as
    when the pull request was brought up to date with main before its merge). A pass on the head that the description
    explains records where each explained survivor was (`explained`)."""
    at_head = head is None
    head = head or target["head"]
    items = []
    for path in paths:
        try:
            with open(path, encoding="utf-8") as f:
                lines = f.readlines()
        except OSError as error:
            raise Failure(f"--local {path}: {error.strerror}")
        for number, text in enumerate(lines, 1):
            try:
                record = json.loads(text)
            except ValueError:
                continue
            if not isinstance(record, dict) or record.get("check") != "self-mutation":
                continue
            same = None
            if record.get("head") != head:
                if not (at_head and source is not None and isinstance(record.get("head"), str)
                        and target["label"].startswith("#")):
                    continue
                same = same_change(source, target, record, path, plans)
                if not same:
                    continue
                # The line was written by the earlier head's scripts: they must fail self-mutation on a Survived mutant
                # too (#226), whatever the merged head's do
                try:
                    current = contains(source, same["head"], FAILS_ON_SURVIVED)
                except Failure:
                    current = False
                if not current:
                    items.append(item("self-mutation", "incomplete", f"{OLD_RUNNER_REASON}{rebased(same)}",
                                      source=f"local record {os.path.basename(path)}:{number}", record=f"{os.path.abspath(path)}:{number}",
                                      commit=record.get("head"), at=record.get("ended"), sameChange=same))
                    continue
            # A run of the same change that cannot stand for the merged head (#557) still fails it when it failed: only
            # a pass of it is held back, after the newest run is chosen, so that it neither hides a newer failure nor
            # lets an older one decide
            held = same.get("main") if same else None
            toolchain = ", ".join(t for t in (record.get("toolchain") or {}).values() if t) or None
            # A line written before results.jsonl recorded --since: its base given as a commit (or a branch at it)
            since = record.get("since") or record.get("baseCommit")
            common = dict(source=f"local record {os.path.basename(path)}:{number}", record=f"{os.path.abspath(path)}:{number}", commit=record.get("head"),
                          toolchain=toolchain, inputs={"base": record.get("base"), "since": since},
                          at=record.get("ended"), minutes=record.get("minutes"))
            if same:
                common["sameChange"] = same
            line = record.get("line") or ""
            if same and same.get("rerunAll"):
                # The plan's mutants that the run did not name run again with those it detected (#586)
                common.update(rerunAll=same["rerunAll"], reach={"head": record["head"], "keys": same["planOthers"]})
            mark = len(items)
            # A run compared with another commit is another pull request's (at the candidate) or no one's: first, so
            # that it never hides this pull request's run as the newest
            if not same and since != target["since"]:
                items.append(item("self-mutation", "stale", f"compared with {str(since)[:12]}, not with"
                                  f" {target['since_is']} {str(target['since'])[:12]}", **common))
            elif record.get("dirty"):
                items.append(item("self-mutation", "stale", "run on a tree with uncommitted changes", **common))
            elif record.get("builtFromHead") is not True:
                items.append(item("self-mutation", "incomplete", "the record does not show that the tool was built from"
                                  " the head", **common))
            elif record.get("fallback") or FALLBACK_LINE in line:
                items.append(item("self-mutation", "incomplete", f"{FALLBACK_REASON}, not on the lines that changed"
                                  " (that run's scripts found no change of code)", **common))
            elif record.get("result") == "passed":
                killed = killed_by(path, record)
                # A run that mutated nothing detected nothing: the plan's mutants run again at the candidate (#586)
                if same and same.get("rerunAll") and not isinstance(killed, dict) and NO_MUTANT_LINE.match(line):
                    killed = {}
                items.append(item("self-mutation", "passed", (line or "passed") + rebased(same), killed=killed, **common))
            elif record.get("result") == "interrupted" or "INCOMPLETE" in line or record.get("exit") == 130:
                items.append(item("self-mutation", "incomplete", f"not finished: {line}", **common))
            elif survived_explained((survivors := record["survived"] if "survived" in record
                                     else legacy_survived(path, record)), target["body"], explains):
                # Where each explained survivor was, for a run at the candidate (#601)
                spans = {r["key"]: [r["file"], r["start"], r["end"]] for r in local_results(path, record) or []
                         if r["status"] == "Survived" and r["file"] and r["start"] and r["end"]}
                items.append(item("self-mutation", "passed", f"{line.split(' (Survived:')[0]}; the pull request explains"
                                  f" each survivor{rebased(same)}", killed=killed_by(path, record),
                                  explained={k: spans.get(k) for k in survivors}, **common))
            elif (others or carried) and (answered := answered_at_candidate(
                    survivor_spans(local_results(path, record), line), others, carried)):
                items.append(item("self-mutation", "passed", f"{line.split(' (Survived:')[0]}; {answered[0]}",
                                  **({"handed": answered[1]} if answered[1] is not None else {}),
                                  **({"carried": answered[2]} if answered[2] else {}),
                                  killed=killed_by(path, record), **common))
            else:
                items.append(item("self-mutation", "failed", (line or "failed") + rebased(same), **common))
            if held and len(items) > mark and items[-1]["status"] == "passed":
                items[-1]["held"] = item("self-mutation", "incomplete", f"{held}{rebased(same)}", **common)
    # As scripts/verify-pr.py reads results.json (the newest result of a check for a commit): of the runs on the head
    # with its merge base, the newest decides; an earlier failure that a later run at the same head replaced before the
    # merge does not stop the release
    # A later line that proves nothing (Ctrl-C, a fallback run, a tool not built from the head) replaces nothing
    # The runs on the head and those of the same change on other heads are chosen apart: one of the same change never
    # replaces a run on the head, and counts only when it is newer than each of them (pull_items also compares it with
    # the runs on GitHub and of a batch)
    counted = [i for i in items if i["status"] in ("passed", "failed")]
    kept = []
    for group in ([i for i in counted if not i.get("sameChange")], [i for i in counted if i.get("sameChange")]):
        newest = max(group, key=lambda i: normal_time(i.get("at")) or "", default=None)
        if not newest:
            continue
        if newest["status"] == "passed" and newest.get("killed") is None:
            # A pass that records no killing tests keeps those of an earlier pass of the same run's head and base (#435)
            earlier = [i for i in group if i["status"] == "passed" and isinstance(i.get("killed"), dict)
                       and i.get("commit") == newest.get("commit")]
            if earlier:
                newest["killed"] = max(earlier, key=lambda i: normal_time(i.get("at")) or "")["killed"]
        kept.append(newest)
    if len(kept) == 2 and (normal_time(kept[1].get("at")) or "") <= (normal_time(kept[0].get("at")) or ""):
        kept.pop()
    return [i.pop("held") if i.get("held") else i for i in items if i not in counted or any(i is k for k in kept)]


# What self-mutation builds and mutates, and what decides its run (the accepted mutants, the config, the tests it leaves
# out): a pull request may change none of it after its whole run for that run to stand,
# with runs of --only for its survivors (#542). Its other changes are tests and their inputs (Tests/, Fixtures/,
# scripts/fixtures/: read as changed tests, retest_items), or files that no test of self-mutation reads (documents, the
# other scripts, whose tests self-mutation leaves out)
CODE_PATHS = ("Sources/", "Package.swift", "Package.resolved", "xcmutate.accepted.json", "xcmutate.yml",
              "xcmutate.yaml", "xcmutate.config.json", "scripts/self-mutation.sh")



def code_relation(source, commit, head, before):
    """How an earlier head of a pull request relates to its merged head in the code (CODE_PATHS): None when they do
    not make the same change of it; "main" when they do, but main changed some of it between their merge bases; else
    []. The same change: what each one changed of it since its merge base with `before` (main before the merge) is the
    same diff (change_id of CODE_PATHS), or, with the same merge base, the diff between them touches none of it. The
    same files are not enough: a line that main changed and the rebase kept as it was is a change of the later head.
    Code that main changed between the merge bases may change which mutants the merged head makes of the pull
    request's lines and what its tests detect (the tool that self-mutation runs is the code itself): a run before such
    a rebase stands for no run of the merged head (#557)."""
    if commit == head:
        return []
    ours, theirs = change_id(source, before, head, CODE_PATHS), change_id(source, before, commit, CODE_PATHS)
    if not (ours and theirs):
        return None
    if ours["base"] != theirs["base"]:
        if ours["id"] != theirs["id"]:
            return None
        return "main" if main_changed_code(source, theirs["base"], ours["base"]) else []
    if ours["id"] == theirs["id"]:
        return []
    names = source.fact(f"code diff {commit} {head}",
                        lambda: git("diff", "--name-only", "--no-renames", commit, head, "--", *CODE_PATHS))
    return [] if names is not None and not names.strip() else None


def main_changed_code(source, earlier, later):
    """Whether main changed a file of CODE_PATHS from one merge base to a later one; Failure when git cannot tell."""
    names = source.fact(f"code diff {earlier} {later}",
                        lambda: git("diff", "--name-only", "--no-renames", earlier, later, "--", *CODE_PATHS))
    if names is None:
        raise Failure(f"git could not compare {earlier[:12]} with {later[:12]}")
    return bool(names.strip())


def same_code(source, commit, head, before):
    """Whether two heads of a pull request make the same change of the code (code_relation), whatever main changed
    between their merge bases."""
    return code_relation(source, commit, head, before) is not None


MAIN_CHANGED_CODE = ("main changed code (Sources/, the package files, the accepted mutants, the config or"
                     " scripts/self-mutation.sh) between its merge base and the merged head's, which may change the"
                     " mutants of its lines and what detects them: run self-mutation on the merged head, or"
                     " scripts/self-mutation.sh --plan there, which shows whether it makes the same mutants (#558;"
                     " for a head whose own script has no --plan, this checkout's script with"
                     " SELF_MUTATION_TREE=<a clean worktree at the merged head>)")


def plans_of(directories):
    """{(head, commit of --since): the keys} of the plans that scripts/self-mutation.sh --plan recorded in plans.jsonl
    (of a folder given with --self-mutation-dir, or the file itself): `xcmutate plan` with the options of a run given
    nothing but --since and the options of the head's own scripts/self-mutation.sh, ready, at a full SHA on a clean
    tree, with the tool built from it, its selection whole (no
    --max-mutants or --shard, no file it could not read). Two plans of one head and base that disagree give None."""
    found = {}
    given = []
    for directory in directories:
        log = directory if directory.endswith("plans.jsonl") else os.path.join(directory, "plans.jsonl")
        if os.path.isfile(log) and log not in given:
            given.append(log)
    for log in given:
        try:
            with open(log, encoding="utf-8") as f:
                lines = f.readlines()
        except OSError as error:
            raise Failure(f"--self-mutation-dir {log}: {error.strerror}")
        for text in lines:
            try:
                entry = json.loads(text)
            except ValueError:
                continue
            if not isinstance(entry, dict):
                continue
            head, base, keys, arguments = entry.get("head"), entry.get("sinceCommit"), entry.get("keys"), entry.get("arguments")
            if not (isinstance(head, str) and SHA.match(head) and isinstance(base, str) and SHA.match(base)
                    and isinstance(arguments, list) and len(arguments) == 2 and arguments[0] == "--since"
                    and entry.get("builtFromHead") is True and entry.get("dirty") is False
                    and entry.get("runOptionsOf") == "head"
                    and ((entry.get("exitStatus") == 0 and entry.get("status") == "ready")
                         # No mutant on the pull request's lines at the merged head: `xcmutate plan` exits with 4
                         or (entry.get("exitStatus") == 4 and entry.get("status") == "noCandidates" and keys == []))
                    and isinstance(keys, list) and all(isinstance(k, str) and k for k in keys)
                    and entry.get("selected") == len(keys) and entry.get("candidates") == len(keys)
                    and entry.get("maxMutants") is None and entry.get("shard") is None and not entry.get("skipped")):
                continue
            pair = (head, base)
            found[pair] = set(keys) if pair not in found else (found[pair] if found[pair] == set(keys) else None)
    return found


def run_keys(path, record):
    """The keys of every mutant of a whole run, from its line of results.jsonl (`run_keys_or_why`), or None."""
    return run_keys_or_why(path, record)[0]


# How scripts/run-checks.py ends a whole run since the merge base that mutated nothing: no line that the pull request
# changed in Sources/ has a mutant (its own check, not the run on a file instead)
NO_MUTANT_LINE = re.compile(r"^self-mutation: no mutant in the lines of Sources/ that changed since [0-9a-f]{7,40}$")


def run_keys_or_why(path, record):
    """(the keys of every mutant of a whole run, None) from its line of results.jsonl: those detected by tests
    (killed), the Survived and the NotReached ones, when they are as many as the mutants its line counts (no other
    result, such as a mutant that did not compile or an accepted one); none for a passed run with no mutant in the
    pull request's lines. Else (None, why its keys are not known)."""
    line = record.get("line") or ""
    if record.get("result") == "passed" and NO_MUTANT_LINE.match(line):
        return set(), None
    count = re.search(r"\bself-mutation: (\d+) mutants?:", line)
    if not count:
        return None, "its line counts no mutants of a whole run"
    killed = killed_by(path, record)
    if not isinstance(killed, dict):
        return None, "its record does not name the mutants that its tests detected"
    survived = [] if record.get("result") == "passed" else (
        record["survived"] if "survived" in record else legacy_survived(path, record))
    if not isinstance(survived, list):
        return None, "its record does not name its Survived mutants"
    reach = not_reached_of(path, record)
    if reach is None:
        return None, ("its record does not name its NotReached mutants (scripts/run-checks.py records them from #542"
                      " on), and no report of the run was kept next to it")
    keys = set(killed) | set(survived) | set(reach)
    if not len(keys) == len(killed) + len(survived) + len(reach) == int(count.group(1)):
        return None, (f"its line counts {count.group(1)} mutants, of which {len(keys)} were detected, Survived or"
                      " NotReached (others, such as one that did not compile, have no key in the record)")
    return keys, None


def named_keys_or_why(path, record):
    """(the keys that a whole run's line of results.jsonl names with a result that the plan's comparison needs: the
    mutants its tests detected and the Survived ones, None), or (None, why they are not known). None for a passed run
    with no mutant in the pull request's lines. The NotReached ones, and those with another result, are not needed:
    every key of the plan that is not named runs again at the candidate (#586)."""
    line = record.get("line") or ""
    if record.get("result") == "passed" and NO_MUTANT_LINE.match(line):
        return set(), None
    if not re.search(r"\bself-mutation: (\d+) mutants?:", line):
        return None, "its line counts no mutants of a whole run"
    killed = killed_by(path, record)
    if not isinstance(killed, dict):
        return None, "its record does not name the mutants that its tests detected"
    survived = [] if record.get("result") == "passed" else (
        record["survived"] if "survived" in record else legacy_survived(path, record))
    if not isinstance(survived, list):
        return None, "its record does not name its Survived mutants"
    if set(killed) & set(survived):
        return None, "its record names a mutant both as detected and as Survived"
    # As many keys as its line counts detected (Killed, Crash, Timeout) and Survived mutants
    counted = sum(int(n) for n, _ in re.findall(r"\b(\d+) (Killed|Crash|Timeout|Survived)\b", line.split(" (", 1)[0]))
    if counted != len(killed) + len(survived):
        return None, (f"its line counts {counted} mutants detected or Survived, its record names"
                      f" {len(killed) + len(survived)}")
    return set(killed) | set(survived), None


def same_mutants(plans, target, path, record):
    """The note of a run on an earlier head whose mutants a plan at the merged head, since its merge base, makes the
    same (#558), or None: the merged head's tool and code make those mutants of the pull request's lines and no other,
    so the run's results stand for them, with every mutant it detected and did not reach run again at the candidate."""
    return same_mutants_or_why(plans, target, path, record)[0]


def same_mutants_or_why(plans, target, path, record):
    """(`same_mutants`, None), or (None, why a plan at the merged head did not count the run), for the reason of the
    row: no plan, plans that disagree, a run whose keys are not known, or a key of the run that the plan does not make."""
    note, why, _ = plan_covers_run(plans, target, path, record)
    return note, why


def plan_covers_run(plans, target, path, record):
    """(the note, None, the keys of the plan that the run does not name) when a plan at the merged head, since its
    merge base, makes every mutant that the run detected or that Survived (#558, #586): the run's results stand for
    those, and each other mutant of the merged head runs again at the candidate (with every one the run detected).
    The run's NotReached mutants need no keys: those that the merged head still makes are among the plan's others.
    Else (None, why the plan did not count the run, None)."""
    pair = (target["head"], target["since"])
    if pair not in (plans or {}):
        return None, (f"no usable plan at the merged head {target['head'][:12]} since {target['since'][:12]} was given"
                      " (scripts/self-mutation.sh --plan, in a folder given with --self-mutation-dir)"), None
    planned = plans[pair]
    if planned is None:
        return None, f"two plans at the merged head {target['head'][:12]} make other mutants", None
    named, why = named_keys_or_why(path, record)
    if named is None:
        return None, f"the plan at the merged head cannot be compared with the run: {why}", None
    # Every key the run names is one of the plan's: as many as it names plus the plan's others are the plan's
    if not named <= planned:
        gone = len(named - planned)
        return None, (f"{gone} of the {len(named)} mutant{'s' if len(named) != 1 else ''} that the run detected or that"
                      f" Survived {'are' if gone != 1 else 'is'} not among the {len(planned)} of the plan at the merged"
                      " head"), None
    others = planned - named
    note = (f"main changed code after its merge base, and a plan at the merged head makes the {len(named)}"
            f" mutant{'s' if len(named) != 1 else ''} that the run detected or that Survived")
    if others:
        note += f" and {len(others)} other{'s' if len(others) != 1 else ''}, which run again at the candidate"
    return note, None, sorted(others)


def only_runs(directories):
    """[(report, selection, plain, whole, logged)] of the runs of scripts/self-mutation.sh given with
    --self-mutation-dir (a folder of its reports, or its only-runs.jsonl, which keeps every run of --only: logged) that
    ran chosen mutants (--only) at a commit (its full SHA), on a clean tree, with the tool built from it (not with
    --runner swiftpm, whose Survived is no result). plain: given nothing but --only; whole: it ran every chosen mutant
    and recorded its end. Only a detection of a plain, whole and logged run can count: the log also holds the runs
    whose reports a later run replaced, which may not have detected it. Any of them can show that a mutant was not
    detected (also one with another option, such as a timeout, or one cut short)."""
    found, kept_runs = [], []
    run_checks = load("run-checks") if directories else None
    # A folder of reports also holds the log of its runs of --only
    given = []
    for directory in directories:
        given.append(directory)
        log = os.path.join(directory, "only-runs.jsonl")
        if os.path.isdir(directory) and os.path.isfile(log):
            given.append(log)
    for directory in given:
        if os.path.isfile(directory) and directory.endswith(".jsonl"):
            try:
                with open(directory, encoding="utf-8") as f:
                    lines = f.readlines()
            except OSError as error:
                raise Failure(f"--self-mutation-dir {directory}: {error.strerror}")
            for text in lines:
                try:
                    entry = json.loads(text)
                except ValueError:
                    continue
                if (isinstance(entry, dict) and isinstance(entry.get("report"), dict)
                        and isinstance(entry.get("selection"), dict)
                        and isinstance(entry["report"].get("results"), list)):
                    kept_runs.append((entry["report"], entry["selection"], True))
            continue
        kept = read_report_folder(os.path.abspath(directory))
        if kept:
            kept_runs.append((*kept, False))
    for report, selection, logged in kept_runs:
        if run_checks.self_mutation_runner(selection.get("arguments")) == "swiftpm":
            continue
        head, arguments = selection.get("head"), selection.get("arguments")
        keys = only_keys(arguments)
        plain = only_and_nothing_else(arguments)
        commit = report.get("commit") if isinstance(report.get("commit"), dict) else {}
        if not (keys and isinstance(head, str) and SHA.match(head) and selection.get("builtFromHead") is True
                and commit.get("sha") == head and commit.get("dirty") is False and not commit.get("configChanged")):
            continue
        whole = whole_run_at(report, selection, head) and isinstance(selection.get("exitStatus"), int)
        found.append((report, selection, plain, whole, logged))
    return found


def whole_then_only_items(source, target, paths, runs, explains, candidate, plans=None):
    """Evidence for a pull request from a whole run of self-mutation on an earlier head A (a line of results.jsonl)
    and the runs of --only after it (#542), counted only when all of these hold:
    (1) the run on A mutated the whole diff of the pull request at A (compared with A's merge base with main), on a
        clean tree, with the tool built from A, whose scripts fail on a Survived mutant, and it passed or failed only
        on Survived mutants whose keys it recorded, with the tests that killed each mutant;
    (2) A and the merged head make the same change of the code (same_code: what each changed of CODE_PATHS since its
        merge base is the same diff, or, with the same merge base, nothing of it changed from A on);
    (3) each mutant that Survived on A is detected (Killed, Crash, Timeout or Accepted) by the newest run of --only
        that names it, made after the run on A at a head B with the same code as the merged head, or the description
        explains it as scripts/verify-pr.py reads it;
    (3) counts a detection only by a test added from A to B: with A's tests the mutant survived on A;
    (4) the mutants killed on A, and those detected on a head B, whose killing tests changed from A (or B) to the
        merged head or in a commit of main after A's merge base, and, when any test changed from A to the merged
        head, the mutants NotReached on A, are run again at the candidate: the item names the head of each key's
        killing tests (testsFrom), those tests (killed) and the NotReached keys (reach), which retest_items reads.
    Of the whole runs on earlier heads (not the merged head) with the same code, the newest decides whatever it says:
    when it does not count or does not meet (3), it gives an incomplete item, never a pass from an older one of them.
    The runs on the merged head and the other runs of the same change are read by local_pull_items as before.
    Anything else leaves no item: the row stays as it was."""
    if not target["label"].startswith("#") or source is None:
        return []
    head, found, unplaced = target["head"], [], []
    for path in paths:
        try:
            with open(path, encoding="utf-8") as f:
                lines = f.readlines()
        except OSError as error:
            raise Failure(f"--local {path}: {error.strerror}")
        for number, text in enumerate(lines, 1):
            try:
                record = json.loads(text)
            except ValueError:
                continue
            if not isinstance(record, dict) or record.get("check") != "self-mutation":
                continue
            earlier, line = record.get("head"), record.get("line") or ""
            since, ended = record.get("since") or record.get("baseCommit"), record.get("ended")
            ended = normal_time(ended) if isinstance(ended, str) else None
            if not isinstance(earlier, str) or earlier == head or not isinstance(since, str) or not since:
                continue
            if not ended:
                # Not placed in time: it may be newer than any other
                unplaced.append(("", earlier, since))
                continue
            # An earlier head of this pull request: a commit that its merged head has, or one that main does not have
            # (a head before a rebase); a commit of main that the merged head does not have, such as the candidate, is
            # no head of it
            try:
                if not contains(source, head, earlier) and contains(source, candidate, earlier):
                    continue
            except Failure:
                continue
            # (1) the whole diff of the pull request at A: compared with A's merge base with main before the merge
            try:
                base = source.fact(f"merge base {since} {earlier}", lambda: (git("merge-base", since, earlier) or "").strip() or None)
                fork = source.fact(f"merge base {target['since']} {earlier}",
                                   lambda: (git("merge-base", target["since"], earlier) or "").strip() or None)
            except Failure:
                continue
            if base is None or fork is None:
                # git cannot read its head: it may be a newer run of this pull request
                unplaced.append((ended, earlier, since))
                continue
            if base != fork:
                continue
            # (2) the same change of the code as the merged head
            try:
                relation = code_relation(source, earlier, head, target["since"])
            except Failure:
                unplaced.append((ended, earlier, since))
                continue
            if relation is None:
                continue
            found.append((ended, path, number, record, earlier, line, since, base, relation))
    if not found:
        return []
    # The newest whole run at that code decides, whatever it says: one that does not count leaves the row incomplete,
    # never an older pass
    ended, path, number, record, earlier, line, since, base, relation = max(found, key=lambda f: f[0])
    common = dict(source=f"local record {os.path.basename(path)}:{number}", record=f"{os.path.abspath(path)}:{number}", commit=earlier,
                  inputs={"base": record.get("base"), "since": since}, minutes=record.get("minutes"),
                  sameChange={"head": earlier, "since": base}, wholeThenOnly=True)

    def unusable(why):
        return [item("self-mutation", "incomplete", f"the newest whole run at the merged head's code, on"
                     f" {earlier[:12]}, {why}", at=ended, **common)]
    # A run since the same commit that git cannot place, which may be newer, keeps the older one from deciding
    # (any: after a rebase, a newer run of this pull request has a newer base)
    newer = [u for u in unplaced if not u[0] or u[0] > ended]
    if newer:
        return unusable(f"is not shown to be the newest: git cannot place the run on {newer[0][1][:12]}, which may be"
                        " a newer one of this pull request (fetch its head, or give its line a time)")
    # Main changed code between the merge bases: the run counts only when a plan at the merged head makes the same
    # mutants (#558), and then every mutant detected and not reached runs again at the candidate
    rerun, why, others = plan_covers_run(plans, target, path, record) if relation == "main" else (None, None, None)
    if relation == "main" and not rerun:
        return unusable(f"ran before {MAIN_CHANGED_CODE}; {why}")
    try:
        current = contains(source, earlier, FAILS_ON_SURVIVED)
    except Failure:
        current = False
    if not current:
        return unusable(OLD_RUNNER_REASON)
    if record.get("dirty") or record.get("builtFromHead") is not True:
        return unusable("ran on a tree with uncommitted changes or with a tool not shown to be built from it")
    if record.get("fallback") or FALLBACK_LINE in line or "INCOMPLETE" in line or record.get("exit") == 130:
        return unusable("did not mutate the whole diff to its end")
    if record.get("result") == "passed":
        survived = []
    elif record.get("result") == "failed" and failed_on_survivors(line):
        survived = record["survived"] if "survived" in record else legacy_survived(path, record)
        if not isinstance(survived, list) or not survived or not all(isinstance(k, str) and k for k in survived):
            return unusable("recorded no keys of its survivors")
    else:
        return unusable(f"failed for another reason than its survivors: {line}")
    killed = killed_by(path, record)
    if not isinstance(killed, dict):
        return unusable("recorded no tests that killed its mutants")
    # A test that the pull request changed after A may reach a mutant that no test reached on A: those are run again
    # at the candidate (4), so their keys are needed
    try:
        after = test_names_changed(source, earlier, head)
    except Failure:
        after = None
    if after is None:
        return unusable("git could not tell which tests changed after it")
    # With a plan at the merged head: its mutants that the run did not name run again in place of its NotReached ones
    reach = others if rerun else (not_reached_of(path, record) if after else [])
    if reach is None:
        return unusable("recorded no keys of its NotReached mutants, which the tests changed after it may reach")
    # (3) every survivor detected by a later run of --only at a head with the same code, or explained
    detected, explained, missing, at, killed = [], [], [], ended, dict(killed)
    # Which head each key's killing tests are from: the tests that changed from there on are run again (4)
    heads = {earlier: sorted(killed)}
    def new_killer(commit, result):
        """Whether a test that detected it at a head of a run of --only is new there: declared in Tests/ at that head
        and no function of its name at A. With A's tests, which let it survive on A, a detection says nothing new
        (a test that was changed, not added, is not told apart from one that only ran differently: such a survivor
        is explained instead)."""
        killers = [test_function(t) for t in result.get("killedBy") or [] if isinstance(t, str)]
        if commit == earlier or not killers or None in killers:
            return False
        try:
            before, after = test_functions(source, earlier), test_functions(source, commit)
        except Failure:
            return False
        if before is None or after is None:
            return False
        return any(k in after and k not in before for k in killers)
    for key in survived:
        results, weak = [], []
        for report, selection, plain, whole, logged in runs:
            if key not in only_keys(selection.get("arguments")):
                continue
            result = next((r for r in report.get("results") or [] if isinstance(r, dict)
                           and isinstance(r.get("mutant"), dict) and r["mutant"].get("key") == key), None)
            if result is None:
                continue
            if result.get("status") not in DETECTED:
                # Any clean run that did not detect it, whatever its options or time
                weak.append((selection["head"], result))
            try:
                if (not plain or not whole or not logged or (normal_time(report.get("startedAt")) or "") < ended
                        or (result.get("status") in DETECTED and not new_killer(selection["head"], result))):
                    continue
                # A head whose merge base main changed code after counts only when the plan made the run on A count
                # (#558): its detection, too, runs again at the candidate
                at_b = code_relation(source, selection["head"], head, target["since"])
                if not (at_b == [] or (at_b == "main" and rerun)):
                    continue
            except Failure:
                continue
            results.append((normal_time(report.get("finishedAt")) or "", result, selection["head"]))
        newest = max(results, key=lambda r: r[0], default=None)
        if newest and newest[1].get("status") in DETECTED:
            # A run that did not detect it decides over one that did (as at the candidate): at the same head, or at
            # any head with the same code that has a test that detected it
            killers = {test_function(t) for t in newest[1].get("killedBy") or [] if isinstance(t, str)}
            def vetoes(commit):
                """Whether a miss at a head decides: at the same head, at a head that git cannot read (whether it
                has the test and the code is not known), or at one with the same change of the code and a test that
                detected it, also when main changed code under it (#557: which the merged head gives is not known)."""
                if commit == newest[2]:
                    return True
                try:
                    declared = test_functions(source, commit)
                    if declared is None:
                        return True
                    if not killers & set(declared):
                        return False
                    return same_code(source, commit, head, target["since"])
                except Failure:
                    return True
            miss = next((r for h, r in weak if vetoes(h)), None)
            if miss is not None:
                newest = (newest[0], miss, newest[2])
        if newest and newest[1].get("status") in DETECTED:
            detected.append(newest[2][:12])
            at = max(at, newest[0])
            # Its killing tests, at that head: run again at the candidate when they changed from there on (4)
            killers = newest[1].get("killedBy")
            killed[key] = [t for t in killers if isinstance(t, str)] if isinstance(killers, list) else []
            heads.setdefault(newest[2], []).append(key)
        elif survived_explained([key], target["body"], explains):
            explained.append(key)
        else:
            missing.append(key)
    if missing:
        return [item("self-mutation", "incomplete", f"whole run on {earlier[:12]}: {len(missing)} of its survivors"
                     f" were neither detected by a later run of --only at a head with the same code nor explained"
                     f" ({', '.join(missing)})", at=ended, **common)]
    parts = [f"whole run on {earlier[:12]}: {line.split(' (Survived:')[0]}"]
    if detected:
        parts.append(f"{len(detected)} survivor{'s' if len(detected) != 1 else ''} detected by --only on"
                     f" {', '.join(sorted(set(detected)))}")
    if explained:
        parts.append(f"{len(explained)} explained by the pull request")
    parts.append("the same code since")
    if rerun:
        parts.append(f"{rerun}: every mutant detected or not reached runs again at the candidate")
    # Where each explained survivor was on the whole run's head, for a run at the candidate (#601)
    spans = {r["key"]: [r["file"], r["start"], r["end"]] for r in local_results(path, record) or []
             if r["status"] == "Survived" and r["file"] and r["start"] and r["end"]}
    return [item("self-mutation", "passed", "; ".join(parts), at=at, killed=killed, testsFrom=heads,
                 reach={"head": earlier, "keys": reach}, rerunAll=rerun,
                 **({"explained": {k: spans.get(k) for k in explained}} if explained else {}), **common)]


def branch_head(source, branch):
    """The commit that a branch of the repository points at now, from GitHub (None when it is gone)."""
    keep = lambda v: {"commit": {"sha": ((v or {}).get("commit") or {}).get("sha")}}
    try:
        return source.api(f"repos/{source.repo}/branches/{branch}", keep)["commit"]["sha"]
    except Failure:
        return None


# How a run-checks.py from #226 up to #403 ends the line of a run that failed only because mutants Survived (it
# recorded no survivor keys in results.jsonl)
LEGACY_SURVIVED_NOTE = ("(Survived: add a test, or accept an equivalent mutant; see"
                        " reports/self-mutation/report.md)")


def legacy_survived(path, record):
    """The survivor keys of a line of results.jsonl written before run-checks.py recorded them (#434), from the
    self-mutation report that the same run kept next to it (reports/self-mutation/report.json and selection.json),
    or None. They count only when that report is the one of this run: made at its head with its base, a whole run
    that ended between the line's start and end, with as many Survived mutants as the line counts. A later run in the
    same folder replaces the report, and then this line has no keys (it stays failed)."""
    line = record.get("line") or ""
    if record.get("result") != "failed" or not line.endswith(LEGACY_SURVIVED_NOTE):
        return None
    count = re.search(r"\b(\d+) Survived\b", line)
    results = kept_results(path, record)
    if results is None or not count:
        return None
    survived = [r for r in results if isinstance(r, dict) and r.get("status") == "Survived"]
    keys = [r["mutant"]["key"] for r in survived
            if isinstance(r.get("mutant"), dict) and isinstance(r["mutant"].get("key"), str) and r["mutant"]["key"]]
    return keys if len(keys) == len(survived) == int(count.group(1)) else None


def read_report_folder(folder):
    """(report.json, selection.json) of a folder of self-mutation's reports, or None."""
    try:
        with open(os.path.join(folder, "report.json"), encoding="utf-8") as f:
            report = json.load(f)
        with open(os.path.join(folder, "selection.json"), encoding="utf-8") as f:
            selection = json.load(f)
    except (OSError, ValueError):
        return None
    if not isinstance(report, dict) or not isinstance(selection, dict) or not isinstance(report.get("results"), list):
        return None
    return report, selection


def whole_run_at(report, selection, head):
    """Whether a report and its selection are of a whole run at `head`, on a clean tree, that recorded its end."""
    commit = report.get("commit") if isinstance(report.get("commit"), dict) else {}
    return (commit.get("sha") == head and commit.get("dirty") is False and not commit.get("configChanged")
            and selection.get("head") == head
            and report.get("interrupted") is False and report.get("unevaluatedCount") == 0
            and not report.get("pendingKeys") and not report.get("stoppedCheck") and not report.get("checksNotRepeated")
            and isinstance(report.get("startedAt"), str)
            and isinstance(report.get("finishedAt"), str))


def kept_results(path, record):
    """The results of the self-mutation report that the run of a line of results.jsonl kept next to it
    (reports/self-mutation), or None when that report is not provably this run's: made at its head with its base, a
    whole run that ended between the line's start and end."""
    kept = read_report_folder(os.path.join(os.path.dirname(os.path.abspath(path)), "reports", "self-mutation"))
    if not kept:
        return None
    report, selection = kept
    started, ended = record.get("started"), record.get("ended")
    if (not whole_run_at(report, selection, record.get("head"))
            or selection.get("sinceCommit") != (record.get("since") or record.get("baseCommit"))
            or not isinstance(started, str) or not isinstance(ended, str)
            or not started <= report["startedAt"] <= report["finishedAt"] <= ended):
        return None
    return report["results"]


def local_results(path, record):
    """The compact results of a line of results.jsonl: where its Survived mutants are, as the line records them
    (#435), else from the report its run kept; None when neither tells."""
    if isinstance(record.get("survivedLines"), dict) and isinstance(record.get("survived"), list):
        spans = record["survivedLines"]
        return [{"key": k, "status": "Survived", "killedBy": [], "file": (spans.get(k) or [None])[0],
                 "start": (spans.get(k) or [None, None])[1], "end": (spans.get(k) or [None, None, None])[2]}
                for k in record["survived"] if isinstance(spans.get(k), list) and len(spans[k]) == 3]
    results = kept_results(path, record)
    return compact_results(results) if results is not None else None


def killed_by(path, record):
    """{stable key: the tests that killed it} of a line of results.jsonl: its own record (#435), else the report its
    run kept; None when neither tells."""
    if isinstance(record.get("killed"), dict):
        return record["killed"]
    results = kept_results(path, record)
    if results is None:
        return None
    return {r["mutant"]["key"]: [t for t in r.get("killedBy") or [] if isinstance(t, str)] for r in results
            if isinstance(r, dict) and r.get("status") in ("Killed", "Crash", "Timeout") and isinstance(r.get("mutant"), dict)
            and isinstance(r["mutant"].get("key"), str)}


def not_reached_of(path, record):
    """The stable keys of the NotReached mutants of a line of results.jsonl: its own record (#542), else the report its
    run kept; none when its line counts none; None when nothing tells."""
    if isinstance(record.get("notReached"), list):
        return [k for k in record["notReached"] if isinstance(k, str)]
    if " NotReached" not in (record.get("line") or ""):
        return []
    results = kept_results(path, record)
    if results is None:
        return None
    return [r["mutant"]["key"] for r in results if isinstance(r, dict) and r.get("status") == "NotReached"
            and isinstance(r.get("mutant"), dict) and isinstance(r["mutant"].get("key"), str)]


# How scripts/run-checks.py ends the line of a run that failed only because mutants Survived (from #403)
SURVIVED_NOTE = ("(Survived: add a test, accept an equivalent mutant, or explain it in the pull request: its stable"
                 " key, then \"Reason:\" and why; see reports/self-mutation/report.md)")


def failed_on_survivors(line):
    """Whether the line of a self-mutation run says that it failed on its Survived mutants alone."""
    return (line or "").endswith(SURVIVED_NOTE) or (line or "").endswith(LEGACY_SURVIVED_NOTE)


def compact_results(results):
    """[{key, status, killedBy, file, start, end}] of a report's results (the lines that each mutant spans)."""
    out = []
    for r in results or []:
        mutant = r.get("mutant") if isinstance(r, dict) else None
        if not isinstance(mutant, dict) or not isinstance(mutant.get("key"), str):
            continue
        line = lambda point: point.get("line") if isinstance(point, dict) and isinstance(point.get("line"), int) else None
        out.append({"key": mutant["key"], "status": r.get("status"),
                    "killedBy": [t for t in r.get("killedBy") or [] if isinstance(t, str)],
                    "file": mutant.get("file") if isinstance(mutant.get("file"), str) else None,
                    "start": line(mutant.get("start")), "end": line(mutant.get("end"))})
    return out


def survivor_spans(results, line):
    """[(key, file, first line, last line)] of the Survived mutants of a run that failed on them alone, when the
    results are that run's (as many as its line counts) and say where each one is; else None."""
    count = re.search(r"\b(\d+) Survived\b", line or "")
    if results is None or not failed_on_survivors(line) or not count:
        return None
    survived = [r for r in results if r["status"] == "Survived"]
    if len(survived) != int(count.group(1)) or not survived or not all(
            r["file"] and r["start"] and r["end"] and r["start"] <= r["end"] for r in survived):
        return None
    return [(r["key"], r["file"], r["start"], r["end"]) for r in survived]


def killed_of(results):
    """{stable key: the tests that detected it} of compact results (None for none)."""
    if results is None:
        return None
    return {r["key"]: r["killedBy"] for r in results or [] if r["status"] in ("Killed", "Crash", "Timeout")}


def artifact_results(source, check):
    """The results (compact_results) of the self-mutation report that a job of checks.yml kept in its run's artifact
    (checks-<job>, `.build/checks/reports/`), or None: when it expired (14 days), or when none of its reports is a
    whole run at the commit since the same commit that ended while the job ran. `check`: {run, commit, since, started,
    ended}."""
    def compute():
        try:
            listing = source.api(f"repos/{source.repo}/actions/runs/{check['run']}/artifacts?per_page=100",
                                 lambda v: {"artifacts": [{k: a.get(k) for k in ("id", "name", "expired")}
                                                          for a in v.get("artifacts", [])]})
        except Failure:
            return None
        for artifact in listing["artifacts"]:
            if not str(artifact.get("name") or "").startswith("checks-") or artifact.get("expired"):
                continue
            try:
                archive = zipfile.ZipFile(io.BytesIO(source.download(f"repos/{source.repo}/actions/artifacts/{artifact['id']}/zip")))
            except (Failure, zipfile.BadZipFile):
                archive = None
            if archive is None:
                continue
            names = archive.namelist()
            def read(suffix):
                name = next((n for n in names if n == suffix or n.endswith("/" + suffix)), None)
                try:
                    return json.loads(archive.read(name)) if name else None
                except ValueError:
                    return None
            report, selection = read("reports/self-mutation/report.json"), read("reports/self-mutation/selection.json")
            if not isinstance(report, dict) or not isinstance(selection, dict) or not isinstance(report.get("results"), list):
                continue
            started, ended = normal_time(check.get("started")), normal_time(check.get("ended"))
            if (whole_run_at(report, selection, check["commit"]) and selection.get("sinceCommit") == check["since"]
                    and started and ended
                    and started <= (normal_time(report["startedAt"]) or "") <= (normal_time(report["finishedAt"]) or "~") <= ended):
                return compact_results(report["results"])
        return None
    return source.fact(f"artifact results {check['run']} {check['commit']} {check['since']} {check.get('started')}"
                       f" {check.get('ended')}", compute)


def blame(source, candidate, file, first, last):
    """The commits that last changed each line from `first` to `last` of `file` at the candidate, or None."""
    def compute():
        out = git("blame", "--porcelain", "-L", f"{first},{last}", candidate, "--", file)
        if out is None:
            return None
        return [l.split()[0] for l in out.splitlines() if re.match(r"^[0-9a-f]{40} \d+ \d+", l)]
    return source.fact(f"blame {candidate} {file} {first} {last}", compute)


def survived_explained(keys, body, explains):
    """Whether the description of the pull request explains every survivor (as scripts/verify-pr.py counts it)."""
    if not isinstance(keys, list) or not keys or not all(isinstance(k, str) and k for k in keys):
        return False
    lines = (body or "").replace("\r\n", "\n").split("\n")
    return all(any(explains(line, k) for line in lines) for k in keys)


CACHE = {}


def cached(key, compute):
    """An answer read once for every row of the report (the jobs of a run, the head of a branch)."""
    if key not in CACHE:
        CACHE[key] = compute()
    return CACHE[key]


def pull_log(source, job_id, logs={}):
    """The parsed log of a job of checks.yml, read once for every target (None when it cannot be read)."""
    if job_id not in logs:
        try:
            logs[job_id] = parse_log(log_of(source, job_id))
        except Failure as error:
            logs[job_id] = error
    return logs[job_id]


def github_pull_items(source, listed, target, unread, head=None, others=None, carried=None):
    """Evidence for one target from runs of checks.yml: a job that checked out its head (or `head`, the candidate) and
    ran self-mutation with its merge base as BASE. Survivors of a run on GitHub are not explained there (verify-pr.py
    counts local ones)."""
    head = head or target["head"]
    items = []
    for run in listed:
        title = TITLE.match(run.get("display_title") or "")
        if run["event"] != "workflow_dispatch" or not title:
            continue
        # Started from another branch than main, it ran that branch's checks.yml (scripts/verify-pr.py does not count
        # it either)
        if run.get("head_branch") != "main":
            continue
        ref = title.group(1)
        suffix = re.search(r"\s*\(since ([^)]*)\)\s*$", title.group(2))
        titled = re.split(r"[\s,]+", title.group(2)[:suffix.start()] if suffix else title.group(2).strip())
        titled = [n for n in titled if n]
        if "self-mutation" not in titled or (SHA.match(ref) and ref != head):
            continue
        run_where = f"checks.yml run {run['id']}"
        try:
            jobs = cached(("jobs", run["id"]), lambda: jobs_of(source, run["id"], every_attempt=not SHA.match(ref)))
        except Failure as error:
            # One run whose jobs GitHub does not give: incomplete evidence of this row when it may be its run, never
            # the end of the whole report
            if ref == head or not SHA.match(ref):
                items.append(item("self-mutation", "incomplete", f"the jobs of the run could not be read ({error})",
                                  at=run["created_at"], source=run_where, url=run["html_url"]))
            continue
        at_head = ref == head or (not SHA.match(ref) and cached(("branch", ref), lambda: branch_head(source, ref)) == head)
        # The base it compares with, by its title: given, that commit; without one, the head's merge base with main,
        # which is this pull request's only on its own head
        before_merge = bool(target["merged"] and normal_time(run.get("created_at"))
                            and normal_time(run["created_at"]) < (normal_time(target["merged"]) or ""))
        default = not suffix or suffix.group(1).strip() in ("origin/main", "main")
        compares = (head == target["head"] and target["since_is"] == "its merge base"
                    and (before_merge or not target["head_in_main"]) if default
                    else resolve(source, suffix.group(1)) == target["since"])
        if run["status"] != "completed" and at_head and compares:
            # A run that goes on, given the head or a branch at it, is running whatever its jobs show (its plan may
            # not have made them yet, and a new attempt has none of its own yet), so that a new run is not started
            # meanwhile; a pass of an earlier attempt does not decide while it goes on, a failure does
            items.append(item("self-mutation", "running", "the run goes on" + (
                "" if ref == head else f" on {ref}, now at {head[:12]}; its log decides once it ends"),
                commit=head, job=f"run {run['id']}", started=None, at=run["created_at"],
                source=run_where, url=run["html_url"]))
        for job in jobs:
            if not job["name"].startswith("checks"):
                continue
            where = dict(source=f"{run_where}, job {job['id']}", url=job.get("html_url") or run["html_url"])
            if not (job.get("runner_name") and job.get("status") == "completed"):
                if run["status"] != "completed" and at_head and compares and job_state(job) == "running":
                    items.append(item("self-mutation", "running", "the job is running", commit=head,
                                      job=job["id"], started=job.get("started_at"),
                                      at=job.get("started_at") or run["created_at"], **where))
                continue
            info = pull_log(source, job["id"])
            if isinstance(info, Failure):
                # Given the head's SHA, the job checked it out, and a failure may be in its log: it is incomplete
                # evidence (a pass elsewhere decides over it; without one the row is incomplete), not a listing that
                # keeps the whole report from being ready. Given a branch, it names no commit without its log, and is
                # not counted (as for the release checks)
                if ref == head:
                    items.append(item("self-mutation", "incomplete", f"the job's log could not be read ({info})",
                                      commit=head, at=job.get("completed_at") or run["created_at"], **where))
                continue
            if info["commit"] != head or "self-mutation" not in (info["checks"] or titled):
                continue
            toolchain = ", ".join(t for t in (info["xcode"], info["swift"]) if t) or None
            common = dict(commit=info["commit"], toolchain=toolchain, inputs={"BASE": info["base"]},
                          at=job.get("completed_at"), bySha=ref == head, **where)
            # Without a base (or with the default, origin/main) the job compared the head with its merge base with main
            # then: before the merge, that is the merge base with main just before it, as main only moves forward
            # (also after a squash merge, which leaves the head out of main; a merge that put the head into main makes
            # it its own merge base, so only a job that started before it counts)
            default = (info["base"] or "origin/main") in ("origin/main", "main")
            before_merge = bool(target["merged"] and job.get("started_at") and normal_time(job["started_at"])
                                and normal_time(job["started_at"]) < (normal_time(target["merged"]) or ""))
            if (default and head == target["head"] and target["since_is"] == "its merge base"
                    and (before_merge or not target["head_in_main"])):
                pass
            elif resolve(source, info["base"] or "") != target["since"]:
                items.append(item("self-mutation", "stale", f"compared with {info['base']}, not with"
                                  f" {target['since_is']} {target['since'][:12]}", **common))
                continue
            if "self-mutation" not in info["results"]:
                items.append(item("self-mutation", "incomplete", "the job ended without the check's line of result",
                                  **common))
                continue
            outcome, minutes, line, stamp = info["results"]["self-mutation"]
            common["at"] = normal_time(stamp) or common["at"]
            if FALLBACK_LINE in line:
                items.append(item("self-mutation", "incomplete", f"{FALLBACK_REASON}, not on the lines that changed"
                                  " (that run's scripts found no change of code)", minutes=minutes, **common))
                continue
            status = ("incomplete" if "INCOMPLETE" in line or "exit 130" in outcome
                      else "passed" if outcome == "passed" else "failed")
            # Its report, in the run's artifact while GitHub keeps it: the killing tests of a pass (#435), read when
            # a later commit changed tests, and where the survivors of a run at the candidate are
            kept = {"run": run["id"], "commit": info["commit"], "since": target["since"],
                    "started": job.get("started_at"), "ended": job.get("completed_at")}
            reason = line or outcome
            if status == "failed" and (others or carried) and failed_on_survivors(line):
                # At the candidate: each survivor on lines of a later pull request, or explained as on the head (#601)
                answered = answered_at_candidate(survivor_spans(artifact_results(source, kept), line), others, carried)
                if answered:
                    status, reason = "passed", f"{line.split(' (Survived:')[0]}; {answered[0]}"
                    kept = dict(kept, handed=answered[1], carried=answered[2])
            handed, carried_keys = kept.pop("handed", None), kept.pop("carried", None)
            items.append(item("self-mutation", status, reason, minutes=minutes, run=run["id"], artifact=kept,
                              **({"handed": handed} if handed else {}),
                              **({"carried": carried_keys} if carried_keys else {}), **common))
    # A run given a branch is read in every attempt: at the same head and base, its latest attempt replaces an earlier
    # one (gh run rerun --failed after a runner failed), as the latest attempt of a run given the SHA does
    # (only a pass or a failure replaces: an attempt cut short proves nothing)
    newest = {}
    for i in items:
        if i.get("run") and i["status"] in ("passed", "failed"):
            if i["run"] not in newest or (i.get("at") or "") > (newest[i["run"]].get("at") or ""):
                newest[i["run"]] = i
    return [i for i in items if not i.get("run") or i["status"] not in ("passed", "failed") or newest[i["run"]] is i]


def read_batches(paths):
    """The records of scripts/merge-batch.py's batches.jsonl files (a file, or its directory)."""
    records = []
    for path in paths:
        path = os.path.join(path, "batches.jsonl") if os.path.isdir(path) else path
        try:
            with open(path, encoding="utf-8") as f:
                lines = f.readlines()
        except OSError as error:
            raise Failure(f"--batches {path}: {error.strerror}")
        for text in lines:
            try:
                record = json.loads(text)
            except ValueError:
                continue
            if isinstance(record, dict):
                records.append(record)
    return records


def batch_pull_items(batches, target):
    """Evidence for one pull request from the batches of scripts/merge-batch.py that merged it (#436): the batch commit
    is `main` with the pull requests of the batch squashed onto it, and its self-mutation (since that `main`) mutated
    their lines with the tests of all of them. It counts once every pull request of the batch is merged: else tests
    of one that was not may have killed its mutants."""
    number = int(target["label"][1:]) if target["label"].startswith("#") else None
    items = []
    for record in batches:
        prs, heads = record.get("prs") or [], record.get("heads") or []
        if number not in prs or len(heads) != len(prs) or heads[prs.index(number)] != target["head"]:
            continue
        merged = record.get("merged") or []
        run = record.get("selfMutation")
        if record.get("result") != "passed" or number not in merged or not isinstance(run, dict):
            continue
        common = dict(source=f"merge batch {record.get('id')}", commit=record.get("commit"),
                      inputs={"base": record.get("base"), "since": run.get("since") or run.get("baseCommit")},
                      at=run.get("ended") or record.get("ended"), toolchain=None, minutes=None)
        others = [p for p in prs if p not in merged]
        if record.get("unchecked") or others:
            items.append(item("self-mutation", "incomplete", "only part of its batch was merged (not "
                              + ", ".join(f"#{p}" for p in others) + "): tests of those may have killed its mutants",
                              **common))
        elif (run.get("since") or run.get("baseCommit")) != record.get("base"):
            items.append(item("self-mutation", "stale", "the batch's self-mutation was not compared with its base",
                              **common))
        elif run.get("dirty") is not False:
            items.append(item("self-mutation", "stale", "run on a tree with uncommitted changes", **common))
        elif run.get("builtFromHead") is not True:
            items.append(item("self-mutation", "incomplete", "the record does not show that the tool was built from"
                              " the batch commit", **common))
        elif run.get("fallback"):
            items.append(item("self-mutation", "incomplete", f"{FALLBACK_REASON}, not on the lines that changed",
                              **common))
        elif run.get("result") == "passed":
            items.append(item("self-mutation", "passed", f"on the batch commit {str(record.get('commit'))[:12]}: "
                              f"{run.get('line') or 'passed'}", killed=run.get("killed"),
                              batch={"base": record.get("base"), "prs": merged}, **common))
        else:
            items.append(item("self-mutation", "incomplete", f"the batch's self-mutation: {run.get('line')}", **common))
    return items


def later_survivors(source, candidate, target, owners, spans):
    """For a run at the candidate since the target's merge base that failed on its survivors alone: (a note, {label of
    another row: its survivor keys}) when every survivor is on lines that other rows of the release changed last,
    else None. The survivors are then handed to those rows, which fail on them unless their descriptions explain them
    (hand_survivors): a row that passed on its own head never saw them, so they are not dropped. A survivor counts as the target's own when a line it spans was changed last by a commit that is not another
    row of the release and is not older than the merge base (the target's own commit, a commit of its head, or one
    that no row checks), or when git cannot tell."""
    if not spans:
        return None
    theirs, handed = set(), {}
    for key, file, first, last in spans:
        commits = blame(source, candidate, file, first, last)
        if not commits:
            return None
        mine, by = False, set()
        for commit in set(commits):
            if owners.get(commit) not in (None, target["label"]):
                by.add(owners[commit])
            elif owners.get(commit) is None and contains(source, target["since"], commit):
                continue   # not changed since the merge base
            else:
                mine = True
        if mine or not by:
            return None
        theirs |= by
        for label in by:
            handed.setdefault(label, []).append(key)
    return (f"each survivor is on lines that another pull request of the release changed last"
            f" ({', '.join(sorted(theirs))}): handed to its row", handed)


def answered_at_candidate(spans, others, carried):
    """For a run at the candidate since the target's merge base that failed on its survivors alone (`spans`, as
    survivor_spans gives them): (a note, {label of another row: its survivor keys} or None, the keys explained) when
    each survivor is explained by the target's description as on its head (`carried`, #601) or, all the others
    together, on lines that other rows changed last (`others`, later_survivors); else None."""
    if not spans:
        return None
    kept = sorted(key for key, file, first, last in spans if carried and carried(key, file, first, last))
    rest = [span for span in spans if span[0] not in kept]
    notes, handed = [], None
    if kept:
        notes.append(f"the pull request explains {', '.join(kept)} as on its head, where the enclosing declaration has"
                     " the same text")
    if rest:
        theirs = others(rest) if others else None
        if not theirs:
            return None
        notes.append(theirs[0])
        handed = theirs[1]
    return "; ".join(notes), handed, kept


def explained_on_head(decided):
    """{stable key: (commit, file, first line, last line)} of the survivors that the pass that decided the row on the
    head (`decided`: a local run on the head, of the same change on an earlier head, or a whole run with runs of --only
    after it) counted as explained by the description, where that run recorded them (#601); empty for anything else."""
    found = {}
    if not isinstance(decided, dict) or decided.get("status") != "passed" or decided.get("atCandidate"):
        return found
    for key, span in (decided.get("explained") or {}).items():
        if (isinstance(span, list) and len(span) == 3 and isinstance(span[0], str) and isinstance(span[1], int)
                and isinstance(span[2], int) and isinstance(decided.get("commit"), str)):
            found[key] = (decided["commit"], *span)
    return found


# The kinds of declaration that hold other declarations: a survivor's enclosing declaration is the outermost one of
# another kind (a function, an initializer, a subscript, a property), else the innermost of these
CONTAINERS = ("struct", "class", "enum", "actor", "protocol", "extension")


def declaration_text(source, commit, file, first, last, key):
    """The text of the declaration that encloses lines `first` to `last` of `file` at `commit`, from the end of the
    declaration before it (or the opening brace of the type around it), so with its comments, attributes and modifiers
    (#601): the outermost one that is not a type or an extension, else the innermost type or extension. None when git does not give the file, the file may hold a regex literal (which swift_declarations does
    not read), no declaration encloses the lines, or the declaration's name is not in the key's declaration path."""
    text = source.fact(f"show {commit} {file}", lambda: git("show", f"{commit}:{file}"))
    if not isinstance(text, str) or has_regex(text):
        return None
    if not 1 <= first <= last <= text.count("\n") + 1:
        return None
    line_of = lambda offset: text.count("\n", 0, offset) + 1
    found = swift_declarations(text)
    code = blank_swift(text)
    def bodiless(d):
        # A function, an initializer or a subscript without a body (a requirement of a protocol): swift_declarations
        # runs it to the end of the next brace block, past the declarations that start before that brace
        if d["kind"] not in ("func", "init", "subscript"):
            return False
        brace = code.find("{", d["start"])
        return brace < 0 or any(d["start"] < other["start"] < brace for other in found)
    around = [d for d in found if line_of(d["start"]) <= first and last <= line_of(d["end"]) and not bodiless(d)]
    members = [d for d in around if d["kind"] not in CONTAINERS]
    types = [d for d in around if d["kind"] in CONTAINERS]
    chosen = (min(members, key=lambda d: d["start"]) if members
              else max(types, key=lambda d: d["start"]) if types else None)
    if chosen is None:
        return None
    path, name = key_declaration(key), re.escape(chosen["name"])
    pattern = {"func": rf"{name}\(", "init": r"init[?!]?\(", "subscript": r"subscript\("}.get(
        chosen["kind"], rf"(?:extension )?{name}(?:\.|$)")
    if not re.search(r"(?:^|\.)" + pattern, path):
        return None
    # From the end of the declaration before it, or the opening brace of the type around it: its comments, attributes
    # (on lines of their own, over several lines) and modifiers are part of it
    before = [d["end"] + 1 for d in found if d["end"] < chosen["start"]]
    braces = [code.find("{", d["start"]) + 1 for d in found
              if d["kind"] in CONTAINERS and d["start"] < chosen["start"] <= d["end"]]
    start = max([0] + before + [b for b in braces if 0 < b <= chosen["start"]])
    # Without the blank lines in front (and the rest of the line where the one before ended), which mean nothing
    lines = text[start:chosen["end"] + 1].split("\n")
    while len(lines) > 1 and not lines[0].strip():
        lines.pop(0)
    return "\n".join(lines)


def carried_explanation(source, candidate, target, explained, explains, key, file, first, last):
    """Whether the target's description explains a survivor of its run at the candidate (`key`, on lines `first` to
    `last` of `file` there) as it did on its head (#601): the description explains exactly that key; a deciding pass
    on the head (or of the same change) counted it as explained, recording where it was (`explained`,
    explained_on_head); and the enclosing declaration has the same text in that run's commit and at the candidate
    (declaration_text), so that the code around the rewrite is the same and not only the signatures that the key's
    hash covers."""
    if key not in explained or not survived_explained([key], target.get("body"), explains):
        return False
    commit, at_file, at_first, at_last = explained[key]
    group = key_group(key)
    if not group or group[0] != file or at_file != file:
        return False
    try:
        before = declaration_text(source, commit, file, at_first, at_last, key)
        return before is not None and before == declaration_text(source, candidate, file, first, last, key)
    except Failure:
        # A replayed file without the text: not shown to be the same
        return False


def hand_survivors(rows, targets, explains):
    """Each survivor that a row's run at the candidate handed to another row (later_survivors) fails that row, unless
    its description explains it (as for a survivor of its own run): the run that decided the row, and the newest run
    at the candidate of a row that passed on its head, which answers the tests changed later (retest_items, #601)."""
    by_label = {t["label"]: t for t in targets}
    # Collected before any row changes, so that the order of the rows does not matter
    handing = []
    for row in rows:
        if row["status"] != "passed":
            continue
        decided = row.get("decided_by") or {}
        if decided.get("handed"):
            handing.append((row, decided))
        at_candidate = [e for e in row.get("evidence") or [] if e.get("atCandidate") and e["status"] in ("passed", "failed")]
        newest = max(at_candidate, key=lambda e: e.get("at") or "") if at_candidate else None
        if newest and newest["status"] == "passed" and newest.get("handed") and newest is not decided:
            handing.append((row, newest))
    for row, decided in handing:
        for label, keys in decided["handed"].items():
            other = next((r for r in rows if r["check"] == label), None)
            if other is None:
                continue
            target = by_label.get(label) or {}
            left = [k for k in keys if not survived_explained([k], target.get("body"), explains)]
            note = item("self-mutation", "failed" if left else "passed",
                        f"Survived at the candidate on its lines, in the run for {row['check']}: {', '.join(keys)}"
                        + (": add a test, accept them, or explain them in its description" if left
                           else "; its description explains each"),
                        source=decided.get("source"), commit=decided.get("commit"), at=decided.get("at"))
            other["evidence"] = other.get("evidence", []) + [note]
            if left:
                other.update(status="failed", reason=note["reason"], decided_by=note)


def pull_items(source, facts, candidate, local, unread, batches=(), directories=()):
    """One row per commit of main since the base that changed code of Sources/: its self-mutation, decided as a check
    on the candidate is (a failure decides, a pass does not while a job runs), with what decided it."""
    targets = pull_targets(source, facts, candidate)
    if not targets:
        return []
    explains = load("verify-pr").explains
    only = only_runs(directories)
    plans = plans_of(directories)
    date = commit_date(source, facts["baseCommit"])
    if not date:
        unread.append(f"the date of {facts['baseCommit'][:12]} could not be read: runs of checks.yml were not listed")
    day = lambda t: parse_time(t).astimezone(datetime.timezone.utc).date()

    def runs_for(target):
        """(the runs of checks.yml that may hold the target's run, a warning when not all could be listed): those
        created since 30 days before the older of the base's date and the pull request's creation (a pull request runs
        its self-mutation before its merge, possibly before the base was tagged, and a head is often checked before its
        pull request is opened; GitHub runs an attempt again within 30 days). Each window is listed once."""
        if not date:
            return [], None, None
        start = str(min([day(date)] + ([day(target["created"])] if target["created"] else []))
                    - datetime.timedelta(days=30))
        path = (f"repos/{source.repo}/actions/workflows/{os.path.basename(CHECKS)}/runs?per_page=100"
                f"&event=workflow_dispatch&created=%3E%3D{start}")
        listed, warning = cached(("runs", start), lambda: all_runs(source, path))
        return listed, warning, start

    # The pull request (or commit) of each commit of main since the base that changed code
    owners = {t["commit"]: t["label"] for t in targets}
    rows = []
    for target in targets:
        if not target["since"]:
            rows.append({"check": target["label"], "status": "incomplete", "decided_by": None, "evidence": [],
                         "reason": (target.get("why") or f"GitHub did not give the merge base of {target['head'][:12]}"
                                    " and main before the merge") + ": make the report again",
                         "head": target["head"], "since": None,
                         "commit": target["commit"], "url": target["url"]})
            continue
        listed, warning, start = runs_for(target)
        # The listing gives the newest runs: when it was cut short, older runs of this head may be missing. That is
        # incomplete evidence of this row (a pass decides over it), not of the whole report
        truncated = ([item("self-mutation", "incomplete", f"not every run of checks.yml since {start} could be"
                           f" listed ({warning})", source="checks.yml runs", at=None)] if warning else [])
        evidence = (local_pull_items(local, target, explains, source=source, plans=plans)
                    + github_pull_items(source, listed, target, unread)
                    + batch_pull_items(batches, target)
                    + whole_then_only_items(source, target, local, only, explains, candidate, plans)
                    + truncated)
        # A whole run that counts with the runs of --only after it stands for its own line read as a run of the same
        # change (a rebase after it): that line's survivors are answered there
        # (by the file's whole path and the line: every worktree's file is named results.jsonl)
        counted = {e["record"] for e in evidence if e.get("wholeThenOnly") and e["status"] == "passed"}
        evidence = [e for e in evidence if e.get("wholeThenOnly") or not e.get("sameChange") or e.get("record") not in counted]
        # A run of the same change on another head decides only when it is newer than every other pass or failure of
        # the row (on the head itself, local or on GitHub, or of its batch, which had the head's tests)
        on_head = [normal_time(e.get("at")) or "" for e in evidence
                   if e["status"] in ("passed", "failed") and not e.get("sameChange")]
        if on_head:
            evidence = [e for e in evidence if not (e.get("sameChange") and e["status"] in ("passed", "failed")
                                                    and (normal_time(e.get("at")) or "") <= max(on_head))]
        if target["runner"] is not True:
            # Its scripts passed self-mutation whatever survived (or GitHub did not tell whether they do): what they
            # said is not evidence, and only the run at the candidate (below) decides the row
            why = (OLD_RUNNER_REASON if target["runner"] is False else
                   f"GitHub's compare did not tell whether the head contains {FAILS_ON_SURVIVED[:12]} (#226), from"
                   " which its scripts/run-checks.py fails on a Survived mutant: make the report again")
            evidence = [dict(e, status="incomplete", reason=f"{why}: {e['reason']}")
                        if e["status"] in ("passed", "failed", "running") else e for e in evidence]
            evidence.append(item("self-mutation", "incomplete", why + (
                f": run it at the candidate since {target['since_is']}" if target["runner"] is False else ""),
                at=None, source=None))
        status, reason, decided = decide("self-mutation", evidence, [])
        if status == "missing":
            reason = f"no self-mutation of {target['head'][:12]} since {target['since_is']} {target['since'][:12]}"
            if target["label"].startswith("#") and not change_id(source, target["since"], target["head"]):
                # Runs on its earlier heads (before a rebase) are matched by what the head changed, which git
                # cannot tell without the head
                reason += (f"; {target['head'][:12]} is not in this clone, so runs on earlier heads of the same change"
                           f" were not looked for (git fetch origin pull/{target['label'][1:]}/head)")
        # A run at the candidate since the same commit mutates those lines with every test of the candidate (and the
        # lines changed after them): it answers a failure on the head once a later pull request added the tests or
        # accepted the equivalent mutants, and stands for a run on the head that is missing or did not finish; it never
        # overrides a head that passed, as it also fails on the survivors of later pull requests (when they are not all on
        # lines that other rows changed last: later_survivors). Its survivors may be in
        # lines of later pull requests, so this description explains one only as it did on the head: the key is one
        # that a deciding pass on the head counted as explained, in a declaration with the same text at the candidate
        # (carried_explanation, #601)
        # (also read over a head that passed: it then decides nothing here, and answers the tests changed later)
        others = lambda spans, target=target: later_survivors(source, candidate, target, owners, spans)
        explained = explained_on_head(decided if status == "passed" else None)
        carried = (lambda key, file, first, last, target=target, explained=explained: carried_explanation(
            source, candidate, target, explained, explains, key, file, first, last)) if explained else None
        later = [] if target["head"] == candidate else [
            dict(e, atCandidate=True) for e in local_pull_items(local, target, lambda line, key: False, candidate, others,
                                                                carried=carried)
            + github_pull_items(source, listed, target, unread, candidate, others, carried)]
        at_candidate = decide("self-mutation", later, []) if later else None
        # A failure there decides only over a head that failed too: it may be a later pull request's survivor, and a
        # head without a run still gets its own command
        if at_candidate and status != "passed" and (at_candidate[0] == "passed" or (at_candidate[0] == "failed" and status == "failed")
                             or (at_candidate[0] == "running" and status != "passed")):
            status, reason, decided = (at_candidate[0], f"at the candidate since {target['since_is']}"
                                       f" {target['since'][:12]}: {at_candidate[1]}", at_candidate[2])
        for e in evidence + later:
            # A local path stays out of the report
            e.pop("record", None)
        rows.append({"check": target["label"], "status": status, "reason": reason, "decided_by": decided,
                     "head": target["head"], "since": target["since"], "commit": target["commit"], "url": target["url"],
                     "evidence": sorted(evidence + later, key=lambda e: e.get("at") or "")})
    hand_survivors(rows, targets, explains)
    return rows


# --- tests changed after a pull request (#435) ---------------------------------------------------------------------

# What the unit tests are made of and read: a change of any but their Swift files may change what any test checks
TEST_INPUTS = ("Tests/", "Fixtures/", "scripts/fixtures/", "Package.swift", "Package.resolved")
# A function declared in a Swift file (a test, or a helper of tests)
TEST_FUNCTION = re.compile(r"\bfunc\s+(?:`([^`\n]+)`|(\w+))\s*[(<]")
# The results of a mutant that the tests still detect at the candidate (Accepted: recorded as equivalent)
DETECTED = ("Killed", "Crash", "Timeout", "Accepted")


# A declaration in a Swift file, with its name: of a type, an extension (the type it extends), a function, a property
# or a case. An initializer, a subscript or an operator is named by the type around it
# (not a member named after a keyword, `Foo.init(…)`; `init` and `subscript` only before their parameters; `class`
# not as a modifier of a member, `class func`)
MEMBER_WORDS = r"(?:func|var|let|subscript|init|static|final|override|private|fileprivate|public|internal|open)"
DECLARATION = re.compile(r"(?<![.\w])(?:(init|subscript)(?=\s*[?!]?\s*[(<])|(func|var|let|struct|enum|actor|protocol"
                         r"|extension|typealias|case|class(?!\s+" + MEMBER_WORDS + r"\b))\b)"
                         r"(?:\s+(`[^`\n]+`|[A-Za-z_]\w*))?")
TYPES = ("struct", "class", "enum", "actor", "protocol", "extension")
# What a declaration's body goes to: a brace block for these, the rest of its line (or a brace block opened there)
BLOCKS = ("func", "init", "subscript") + TYPES


def blank_swift(text):
    """`text` with the contents of its comments and string literals replaced by spaces (lines and offsets kept), so
    that braces and names are read from code only."""
    out, i, n = list(text), 0, len(text)
    def clear(a, b):
        for k in range(a, b):
            if out[k] != "\n":
                out[k] = " "
    while i < n:
        if text.startswith("//", i):
            j = text.find("\n", i)
            j = n if j < 0 else j
            clear(i, j)
            i = j
        elif text.startswith("/*", i):
            depth, j = 1, i + 2
            while j < n and depth:
                if text.startswith("/*", j):
                    depth, j = depth + 1, j + 2
                elif text.startswith("*/", j):
                    depth, j = depth - 1, j + 2
                else:
                    j += 1
            clear(i, j)
            i = j
        elif text[i] == '"' or (text[i] == "#" and re.match(r'#+"', text[i:])):
            hashes = len(re.match(r"#*", text[i:]).group(0))
            start = i + hashes
            quote = '"""' if text.startswith('"""', start) else '"'
            close = quote + "#" * hashes
            j = start + len(quote)
            escape = "\\" + "#" * hashes
            text_from = j
            while j < n and not text.startswith(close, j):
                if text.startswith(escape + "(", j):
                    # An interpolation is code: kept, up to its closing parenthesis (strings in it are blanked too)
                    clear(text_from, j)
                    depth, k = 1, j + len(escape) + 1
                    while k < n and depth:
                        depth += {"(": 1, ")": -1}.get(text[k], 0)
                        k += 1
                    inner = blank_swift(text[j + len(escape) + 1:k - 1])
                    out[j + len(escape) + 1:k - 1] = list(inner)
                    j = text_from = k
                elif text.startswith(escape, j):
                    j += len(escape) + 1
                else:
                    j += 1
            clear(text_from, min(j, n))
            i = min(j + len(close), n)
        else:
            i += 1
    return "".join(out)


def swift_declarations(text):
    """[{name, kind, start, end, private, outer}] of the declarations of a Swift file: where each one's body ends (the
    brace block it opens, else its line), whether it is private to the file, and the declaration of the type around
    it (an index of the list, or None at the top level and in an extension, whose members are used like those at the
    top level)."""
    code = blank_swift(text)
    found = []
    for match in DECLARATION.finditer(code):
        kind, name, at = match.group(1) or match.group(2), (match.group(3) or "").strip("`"), match.start()
        line_start = code.rfind("\n", 0, at) + 1
        line_end = code.find("\n", at)
        line_end = len(code) if line_end < 0 else line_end
        brace = code.find("{", match.end())
        end = line_end
        if kind not in BLOCKS:
            # A property, a constant or a case: to the end of the line where its brackets close (a literal over
            # several lines, a computed property's block)
            # Brackets that do not close as they opened, or never (a regex literal, which is not blanked; a file with
            # one is read as a whole in tests_reaching): its line only
            opened, j, mismatched = [], match.end(), False
            while j < len(code):
                if code[j] in "([{":
                    opened.append(code[j])
                elif code[j] in ")]}":
                    if not opened:
                        break
                    if opened.pop() != {")": "(", "]": "[", "}": "{"}[code[j]]:
                        mismatched = True
                        break
                elif code[j] == "\n" and not opened:
                    break
                j += 1
            end, brace = (line_end if mismatched or (opened and j >= len(code)) else j), -1
        if brace >= 0 and kind in BLOCKS:
            depth, j = 0, brace
            while j < len(code):
                if code[j] == "{":
                    depth += 1
                elif code[j] == "}":
                    depth -= 1
                    if depth == 0:
                        break
                j += 1
            end = j
        # (`private(set)` keeps only the setter to the file)
        private = bool(re.search(r"(?<![.\w])(private|fileprivate)\b(?!\s*\(\s*set\s*\))", code[line_start:at]))
        found.append({"name": name if kind not in ("init", "subscript") else "", "kind": kind, "start": at,
                      "end": end, "private": private, "name_at": match.start(3)})
    def inside(start, kinds=None):
        around = [d for d in found if d["start"] < start <= d["end"] and d["kind"] != "case"
                  and (kinds is None or d["kind"] in kinds)]
        return max(around, key=lambda d: d["start"]) if around else None
    kept = []
    for d in found:
        outer = inside(d["start"])
        # A property or a constant of a function's body is local, and so is anything a `case` of a `switch` binds:
        # a use there belongs to the function. A `case` declares only in an enum
        if d["kind"] in ("var", "let") and outer and outer["kind"] in ("func", "init", "subscript", "var", "let"):
            continue
        if d["kind"] == "case" and not (outer and outer["kind"] == "enum" and d["name"] and d["name"] not in ("let", "var")):
            continue
        if not d["name"]:
            # An initializer, a subscript or an operator (a function without a word for a name) is named by its type
            around = inside(d["start"], TYPES)
            d["name"] = around["name"] if around and around["name"] else "*"
        kept.append(d)
    for d in kept:
        around = inside(d["start"], TYPES)
        d["outer"] = (kept.index(around) if around in kept and around["kind"] != "extension" else None)
    return kept


# The attributes and modifiers written before a declaration
DECLARATION_PREFIX = re.compile(r"(?:^|(?<=[\n;{}]))[ \t]*(?:(?:@(?!_exported)\w+(?:\([^()\n]*\))?|(?<![.\w])(?:final|public|private|fileprivate|internal"
                                r"|open|static|override|nonisolated|indirect|package|required|convenience|dynamic|lazy"
                                r"|weak|unowned|mutating|nonmutating)\b(?:\s*\(\s*set\s*\))?)\s*)+$")


# The words after which a slash starts a regex literal, not a division
REGEX_AFTER = {"try", "await", "case", "in", "throw", "return", "else", "if", "guard", "while", "where", "repeat", "do",
               "defer", "some", "any"}


def has_regex(text):
    """Whether a Swift file may hold a regex literal (`/…/`, `#/…/#`), which blank_swift does not read: a slash where
    an operand starts (not after a name, a literal or a closing bracket, which a division follows), or `#/`. It may
    take a division for one, never the other way round."""
    code = blank_swift(text or "")
    for match in re.finditer(r"/", code):
        at = match.start()
        if at > 0 and code[at - 1] == "#":
            return True
        # A space before it and none after: not an infix operator, so a regex (a line that starts with one too)
        if at > 0 and code[at - 1].isspace() and at + 1 < len(code) and not code[at + 1].isspace():
            return True
        before = code[:at].rstrip()
        if not before or before[-1] in "=(,:[{;!&|?<>+-*%^~":
            return True
        word = re.search(r"(\w+)$", before)
        if word and word.group(1) in REGEX_AFTER:
            return True
    return False


def imported_modules(files):
    """{test target: the modules that its Swift files import} of `files` ({path: text}, paths under Tests/<target>/,
    each maybe after "<revision>:"). Without MemberImportVisibility, a module imported in one file of a target makes
    its extension members and operators visible in every file of it."""
    found = {}
    for path, text in files.items():
        parts = path.split(":", 1)[-1].split("/")
        target = parts[1] if len(parts) > 2 and parts[0] == "Tests" else ""
        for match in re.finditer(r"^\s*(?:@\w+\s+)*import\s+(?:(?:typealias|struct|class|enum|protocol|let|var|func)\s+)?"
                                 r"([\w.]+)", blank_swift(text or ""), flags=re.M):
            found.setdefault(target, set()).add(match.group(1).split(".")[0])
    return found


def tests_reaching(changed, files):
    """The names of the functions of the test files `files` ({path: text}) that may run what the changed files
    (`changed`, {path: [text before, text after]}) declare: every function declared in a changed file, and every
    function elsewhere that names what they declare at the top level (a type, a function, an extension's member),
    and so on (a helper of tests in another file than the test). A function that names it in a type marks the type
    too, and its other members in the same file that name the function. "*" when a name is used outside any
    declaration. Read by names, it finds more than the calls (a name used for something else), never fewer, but a
    call through a protocol or a closure held elsewhere."""
    found, wide = set(), set()
    def outside(text):
        # The code of a file outside its declarations (imports, top-level statements), without spaces
        code, top = blank_swift(text or ""), [d for d in swift_declarations(text or "") if d["outer"] is None]
        kept = list(code)
        for d in top:
            # With the attributes and modifiers written before it
            before = DECLARATION_PREFIX.search(code[:d["start"]])
            start = before.start() if before else d["start"]
            kept[start:d["end"] + 1] = [" "] * (d["end"] + 1 - start)
        # A plain import counts with the imports of the whole target (imported_modules); `@_exported` here
        rest = re.sub(r"^(?![^\n]*@_exported)\s*(?:@\w+\s+)*import\s+[^\n]*$", "", "".join(kept), flags=re.M)
        return re.sub(r"\s+", "", rest)
    for texts in changed.values():
        # A change outside any declaration may change what every test runs; in a file with a regex literal, whose
        # brackets are not read, where a declaration ends is not known
        if len({outside(t) for t in texts}) > 1 or any(has_regex(t) for t in texts):
            return {"*"}
        for text in texts:
            for d in swift_declarations(text or ""):
                if d["kind"] == "func":
                    found.add(d["name"])
                # What the file keeps to itself, or declares in a type (reached through the type's name), is used
                # there, where every function counts already
                if d["outer"] is None and not d["private"]:
                    wide.add(d["name"])
    if "*" in wide or "*" in found:
        return {"*"}
    parsed = {path: (blank_swift(text), swift_declarations(text)) for path, text in files.items()}
    regex = {path for path, text in files.items() if has_regex(text)}
    narrow = {path: set() for path in files}
    words = lambda names: re.compile(r"(?<![\w`])(?:" + "|".join(re.escape(n) for n in sorted(names)) + r")(?![\w`])")
    searched_wide, searched = set(), {path: set() for path in files}
    while True:
        todo_wide = wide - searched_wide
        todo = {path: narrow[path] - searched[path] for path in files}
        if not todo_wide and not any(todo.values()):
            return found
        searched_wide |= todo_wide
        for path, (code, declarations) in parsed.items():
            names = todo_wide | todo[path]
            searched[path] |= todo[path]
            if not names:
                continue
            if path in regex:
                # Where its declarations end is not known, nor where its strings and comments are: a name anywhere in
                # the file reaches all of them
                if words(names).search(files[path]):
                    # Its declarations read from the text as it is (what blank_swift made of it may hide some)
                    for match in DECLARATION.finditer(files[path]):
                        kind, name = match.group(1) or match.group(2), (match.group(3) or "").strip("`")
                        if kind == "func" and not name:
                            # An operator, used without its name; whether it is in a type is not known here
                            return {"*"}
                        if not name:
                            continue   # an initializer or a subscript: its type's name is among the declarations
                        if kind == "func":
                            found.add(name)
                        wide.add(name)
                continue
            own_names = {d["name_at"] for d in declarations}
            for use in words(names).finditer(code):
                # A declaration's own name is not a use of it
                if use.start() in own_names or use.start() - 1 in own_names:
                    continue
                around = [d for d in declarations if d["start"] <= use.start() <= d["end"]]
                if not around:
                    return {"*"}
                d = max(around, key=lambda d: d["start"])
                if d["name"] == "*":
                    return {"*"}
                if d["kind"] == "func":
                    found.add(d["name"])
                elif d["kind"] in TYPES:
                    # Named outside the type's members (what it inherits or conforms to, whose members its own call
                    # without a name): each of its members may use it
                    for member in declarations:
                        if member["outer"] is not None and declarations[member["outer"]] is d:
                            if member["kind"] == "func":
                                found.add(member["name"])
                            narrow[path].add(member["name"])
                # The declaration and the types around it: each name in its file, the outermost everywhere
                while True:
                    if d["outer"] is None:
                        (narrow[path] if d["private"] else wide).add(d["name"])
                        break
                    narrow[path].add(d["name"])
                    d = declarations[d["outer"]]


def test_names_changed(source, parent, commit):
    """The names of the test functions that a commit may have changed (#435): those declared in the Swift files of
    Tests/ that it changed, before or after it (a test removed counts; a renamed file is read at both paths), and the
    tests of other files that use what those files declare (a helper of tests changed in another file than the test:
    tests_reaching), with "*" when it changed another input of the tests (a file of Tests/ that is not Swift, the
    fixtures, Package.swift, Package.resolved); None when git cannot tell."""
    def compute():
        names = git("diff", "--name-only", "--no-renames", parent, commit, "--", *TEST_INPUTS)
        if names is None:
            return None
        changed, found = {}, set()
        for file in (n for n in names.splitlines() if n.strip()):
            if not (file.startswith("Tests/") and file.endswith(".swift")):
                found.add("*")
                continue
            # None where the file is not (added or removed)
            changed[file] = [git("show", f"{revision}:{file}") for revision in (parent, commit)]
        if changed and "*" not in found:
            files = {}
            for revision in (parent, commit):
                listing = git("ls-tree", "-r", "--name-only", revision, "--", "Tests/")
                if listing is None:
                    return None
                for file in (f for f in listing.splitlines() if f.endswith(".swift")):
                    text = git("show", f"{revision}:{file}")
                    if text is None:
                        return None
                    files[f"{revision}:{file}"] = text
            # A module that a target imports now, or no longer, in any of its files
            imports = {revision: imported_modules({k: v for k, v in files.items() if k.startswith(f"{revision}:")})
                       for revision in (parent, commit)}
            if imports[parent] != imports[commit]:
                return ["*"]
            reached = tests_reaching(changed, files)
            # A file whose functions cannot be read: any test may have changed
            found |= reached or {"*"}
        return sorted(found)
    return source.fact(f"test names changed {parent} {commit}", compute)


def test_functions(source, commit):
    """The names of the functions declared in the Swift files of Tests/ at a commit, or None when git cannot tell."""
    def compute():
        listing = git("ls-tree", "-r", "--name-only", commit, "--", "Tests/")
        if listing is None:
            return None
        found = set()
        for file in (f for f in listing.splitlines() if f.endswith(".swift")):
            text = git("show", f"{commit}:{file}")
            if text is None:
                return None
            found |= {raw or plain for raw, plain in TEST_FUNCTION.findall(text)}
        return sorted(found)
    return source.fact(f"test functions {commit}", compute)


def contains(source, head, commit):
    """Whether `commit` is in the history of `head` (the head had it)."""
    return source.fact(f"contains {head} {commit}", lambda: is_ancestor(commit, head))


def test_function(name):
    """The function of a test as killedBy names it (`Suite/test()` or `Suite/test(_:)`), or None when it shows none."""
    raw = re.findall(r"`([^`\n]+)`\s*\(", name)
    if raw:
        # A raw identifier, which may hold "/" and "(" itself
        return raw[-1]
    last = name.rsplit("/", 1)[-1]
    return last.split("(", 1)[0].strip() or None if "(" in last else None


def only_keys(arguments):
    """The stable keys given with --only in the arguments of a run of scripts/self-mutation.sh."""
    keys, arguments = [], [a for a in arguments or [] if isinstance(a, str)]
    for i, argument in enumerate(arguments):
        if argument == "--only" and i + 1 < len(arguments):
            keys.append(arguments[i + 1])
        elif argument.startswith("--only="):
            keys.append(argument[len("--only="):])
    return keys


def only_and_nothing_else(arguments):
    """Whether the arguments of a run of scripts/self-mutation.sh are keys given with --only (`--only <key>` or
    `--only=<key>`) and nothing else."""
    if not isinstance(arguments, list) or not arguments:
        return False
    i = 0
    while i < len(arguments):
        argument = arguments[i]
        if argument == "--only" and i + 1 < len(arguments) and isinstance(arguments[i + 1], str):
            i += 2
        elif isinstance(argument, str) and argument.startswith("--only=") and len(argument) > len("--only="):
            i += 1
        else:
            return False
    return True


def reruns_at(directories, candidate):
    """[(report, selection, label, whole, plain)] of the runs of scripts/self-mutation.sh at the candidate given with
    --self-mutation-dir that ran chosen mutants (--only) on a clean tree, with the tool built from it: the run whose
    reports a folder holds, and the earlier ones of its only-runs.jsonl, which keeps every run of --only (#617). A run
    that ended without a report has None. `label`: (the name of its folder, and for an earlier run the log and when it
    ended; the position of its --self-mutation-dir). whole: it ran every chosen mutant and recorded its end (or ended
    without a report); plain: given nothing but --only. retest_items counts only plain runs: a survivor of any of
    them, and a verdict of the newest whole one."""
    found, seen = [], set()
    run_checks = load("run-checks") if directories else None
    def counts(report, selection):
        # A run with --runner swiftpm (Linux) decides only Killed: its Survived is no result of a run again
        if not isinstance(selection, dict) or run_checks.self_mutation_runner(selection.get("arguments")) == "swiftpm":
            return False
        if report is None:
            # A run that ended without a report (the tool refuses --only when none of the keys names a mutant any more,
            # or the build or the baseline failed): its selection, with no results
            return (selection.get("head") == candidate and isinstance(selection.get("exitStatus"), int)
                    and selection["exitStatus"] != 0 and bool(only_keys(selection.get("arguments"))))
        commit = report.get("commit") if isinstance(report.get("commit"), dict) else {}
        return (commit.get("sha") == candidate and commit.get("dirty") is False and not commit.get("configChanged")
                and selection.get("head") == candidate and selection.get("builtFromHead") is True
                and bool(only_keys(selection.get("arguments"))))
    def add(report, selection, label):
        # The newest run of a folder is also the last line of its log: one run, counted once
        identity = json.dumps(selection, sort_keys=True)
        if identity not in seen and counts(report, selection):
            seen.add(identity)
            whole = report is None or (whole_run_at(report, selection, candidate)
                                       and isinstance(selection.get("exitStatus"), int))
            plain = only_and_nothing_else(selection.get("arguments"))
            found.append((report, selection, label, whole, plain))
    for position, directory in enumerate(directories, 1):
        folder = os.path.abspath(directory)
        # A folder of reports, or its only-runs.jsonl given by itself
        given_log = os.path.isfile(folder) and folder.endswith(".jsonl")
        kept = None if given_log else read_report_folder(folder)
        # A run by the name of its folder (no local path in the report), and which --self-mutation-dir it came from
        name = os.path.basename(os.path.normpath(directory))
        if kept:
            add(*kept, (name, position))
        elif not given_log and not os.path.exists(os.path.join(folder, "report.json")):
            try:
                with open(os.path.join(folder, "selection.json"), encoding="utf-8") as f:
                    add(None, json.load(f), (name, position))
            except (OSError, ValueError):
                pass
        log = folder if given_log else os.path.join(folder, "only-runs.jsonl")
        if not os.path.isfile(log):
            continue
        try:
            with open(log, encoding="utf-8") as f:
                lines = f.readlines()
        except OSError as error:
            raise Failure(f"--self-mutation-dir {log}: {error.strerror}")
        for text in lines:
            try:
                entry = json.loads(text)
            except ValueError:
                continue
            if not isinstance(entry, dict) or not isinstance(entry.get("selection"), dict):
                continue
            report = entry.get("report")
            if report is not None and not (isinstance(report, dict) and isinstance(report.get("results"), list)):
                continue
            ended = (report or {}).get("finishedAt") or entry["selection"].get("finishedAt") or "?"
            logged = name if given_log else os.path.join(name, "only-runs.jsonl")
            add(report, entry["selection"], (f"{logged}, the run that ended {ended}", position))
    return found



class Rerun:
    """A run again at the candidate (an entry of reruns_at), read once (#646): the keys it was given with --only, and
    for each of them the statuses of its results, none for a key it has no result for. A result of a key it was not
    given is no evidence and is not kept. The statuses are taken as they are: retest_decision reads them only for the
    keys of a row, so a malformed run that names no such key stops nothing."""
    __slots__ = ("order", "selection", "label", "whole", "plain", "has_report", "finished", "statuses")

    def __init__(self, order, report, selection, label, whole, plain):
        self.order, self.selection, self.label, self.whole, self.plain = order, selection, label, whole, plain
        self.has_report = report is not None
        self.finished = (report or {}).get("finishedAt") or selection.get("finishedAt") or ""
        self.statuses = {key: [] for key in only_keys(selection.get("arguments"))}
        for result in (report or {}).get("results") or []:
            if isinstance(result, dict) and isinstance(result.get("mutant"), dict):
                key = result["mutant"].get("key")
                if isinstance(key, str) and key in self.statuses:
                    self.statuses[key].append(result.get("status"))


def rerun_index(reruns):
    """{key: [Rerun]}: for each key given with --only to a run of reruns_at, the runs that name it, in the order
    reruns_at found them. Each run's arguments and results are read here once, for every row that needs one of its keys
    (#646)."""
    index = {}
    for run in (Rerun(i, *found) for i, found in enumerate(reruns)):
        for key in run.statuses:
            index.setdefault(key, []).append(run)
    return index


class RetestDecision:
    """What the runs again at the candidate say of one key of a row (retest_decision)."""
    __slots__ = ("survivor", "deciding", "status", "doubted", "weakness")

    def __init__(self, survivor, deciding, status, doubted, weakness):
        self.survivor, self.deciding, self.status, self.doubted, self.weakness = (survivor, deciding, status, doubted,
                                                                                 weakness)


def retest_decision(key, runs, unreached):
    """The decision for one key of a row of runs again (#617), from the runs that name it (rerun_index) and whether no test reached its mutant on the earlier head (a NotReached there is then no weakness,
    #586). The results of two runs are never merged for one key.

    - survivor: the newest run given nothing but --only that did not detect it (Survived, or NotReached of a key that
      was reached), also a run cut short: a later run at the same commit does not hide it;
    - deciding: that survivor, else the newest whole run given nothing but --only (another option may narrow the tests
      or the time a test has, and so make a verdict of no test); None when no such run names it;
    - status: the deciding run's one result for it, None when it has none, "conflicting results" when two differ;
    - doubted: a run given other options than --only did not detect it, which no later run hides;
    - weakness: what the survivor said of it (Survived, else NotReached)."""
    def weak(run):
        got = set(run.statuses[key])
        return "Survived" in got or ("NotReached" in got and not unreached)
    # The plain runs in the order they ended (runs that ended at the same time in the order reruns_at found them), each
    # looked at; of the others, those up to the first that did not detect it
    plain = sorted((run for run in runs if run.plain), key=lambda run: run.finished)
    survivors = [run for run in plain if weak(run)]
    survivor = survivors[-1] if survivors else None
    deciding = survivor or next((run for run in reversed(plain) if run.whole), None)
    got = set(deciding.statuses[key]) if deciding else set()
    status = None if not got else next(iter(got)) if len(got) == 1 else "conflicting results"
    doubted = any(not run.plain and weak(run) for run in runs)
    weakness = None if survivor is None else "Survived" if "Survived" in survivor.statuses[key] else "NotReached"
    return RetestDecision(survivor, deciding, status, doubted, weakness)


def file_plans(directories):
    """[{head, files, keys}] of the plans of whole files that scripts/self-mutation.sh --plan recorded in plans.jsonl
    (#595): given Swift files of Sources/ and nothing else, ready, at a full SHA on a clean tree, with the tool built
    from it and the options of that commit's own script, its selection whole (no --max-mutants or --shard, no file it
    could not read). Every mutant of those files is among its keys, also those on lines that no commit changed."""
    found, given = [], []
    for directory in directories or []:
        log = directory if directory.endswith("plans.jsonl") else os.path.join(directory, "plans.jsonl")
        if os.path.isfile(log) and log not in given:
            given.append(log)
    for log in given:
        try:
            with open(log, encoding="utf-8") as f:
                lines = f.readlines()
        except OSError as error:
            raise Failure(f"--self-mutation-dir {log}: {error.strerror}")
        for text in lines:
            try:
                entry = json.loads(text)
            except ValueError:
                continue
            if not isinstance(entry, dict):
                continue
            head, keys, arguments = entry.get("head"), entry.get("keys"), entry.get("arguments")
            if not (isinstance(head, str) and SHA.match(head) and isinstance(arguments, list) and arguments
                    and all(isinstance(a, str) and a.endswith(".swift") and not a.startswith("-")
                            and os.path.normpath(a) == a and a.startswith("Sources/") for a in arguments)
                    and entry.get("sinceCommit") is None and entry.get("since") is None
                    and entry.get("builtFromHead") is True and entry.get("dirty") is False
                    and entry.get("runOptionsOf") == "head"
                    and entry.get("exitStatus") == 0 and entry.get("status") == "ready"
                    and isinstance(keys, list) and all(isinstance(k, str) and k for k in keys)
                    and entry.get("selected") == len(keys) and entry.get("candidates") == len(keys)
                    and entry.get("maxMutants") is None and entry.get("shard") is None and not entry.get("skipped")):
                continue
            found.append({"head": head, "files": set(arguments), "keys": set(keys)})
    return found


def key_group(key):
    """(file, operator, hash without its #n) of a stable key (`file::declaration::operator::hash`), or None: what two
    keys of one mutant have in common when only the names of its enclosing declarations changed (#595)."""
    parts = key.split("::") if isinstance(key, str) else []
    if len(parts) < 4 or not re.match(r"^[0-9a-f]{16}(#\d+)?$", parts[-1]):
        return None
    return parts[0], parts[-2], parts[-1].split("#")[0]


def key_declaration(key):
    """The path of the declaration that encloses a stable key's mutant: what lies between its file and its operator."""
    return "::".join(key.split("::")[1:-2])


def declaration_groups(keys, file, declaration):
    """The operators and hashes (without #n) of the keys of a declaration of a file, as a sorted list (a multiset)."""
    return sorted(key_group(k)[1:] for k in keys if key_group(k) and key_group(k)[0] == file
                  and key_declaration(k) == declaration)


def path_at(source, commit, candidate, file):
    """The path of `file` of `commit` at the candidate: itself when the candidate has it, else the one file that git
    reports as its rename between them; None when there is none or more than one."""
    def compute():
        listed = git("ls-tree", "--name-only", candidate, "--", file)
        if listed is None:
            return None
        if listed.strip() == file:
            return file
        out = git("diff", "-M", "--name-status", "--diff-filter=R", commit, candidate)
        if out is None:
            return None
        renamed = [fields[2] for fields in (l.split("\t") for l in out.splitlines())
                   if len(fields) == 3 and fields[1] == file]
        return renamed[0] if len(renamed) == 1 else None
    return source.fact(f"path at {commit} {candidate} {file}", compute)


def moved_keys(source, keys, heads, candidate, plans):
    """{key: the key of the same mutant at the candidate} for the keys that name no mutant there (#595), when plans of
    whole files show the mutant one to one: at a commit of `heads`, a plan of the key's file has the key, and no other
    key of that file with its operator and hash; at the candidate, every plan of that file (or of its rename by git)
    lacks the key and has exactly one key of it with that operator and hash, the same in every such plan. The whole
    declaration moved: the operators and hashes of every key of the key's declaration at the head are those of every
    key of that one's declaration at the candidate; and, when the two declarations differ, the key's declaration has
    no key at the candidate and that one's declaration none at the head (a rename or a move, not two declarations
    whose code changed). No two keys get the same one, and none gets a key of `keys`. A key not shown so is left out: it stays a
    key that names no mutant."""
    at_candidate = [p for p in plans if p["head"] == candidate]
    found = {}
    for key in keys:
        group = key_group(key)
        if not group or not at_candidate:
            continue
        file = group[0]
        made = [p for p in plans if p["head"] in heads and p["head"] != candidate and file in p["files"]
                and key in p["keys"]]
        if not made:
            continue
        chosen, doubt = set(), False
        for plan in made:
            if [k for k in plan["keys"] if key_group(k) == group] != [key]:
                doubt = True
                break
            target = path_at(source, plan["head"], candidate, file)
            there = [p for p in at_candidate if target and target in p["files"]]
            if not there:
                doubt = True
                break
            declaration = key_declaration(key)
            moved = declaration_groups(plan["keys"], file, declaration)
            for p in there:
                same = [k for k in p["keys"] if key_group(k) == (target,) + group[1:]]
                if key in p["keys"] or len(same) != 1:
                    doubt = True
                    break
                other = key_declaration(same[0])
                if declaration_groups(p["keys"], target, other) != moved or (other != declaration and (
                        declaration_groups(p["keys"], target, declaration)
                        or declaration_groups(plan["keys"], file, other))):
                    doubt = True
                    break
                chosen.add(same[0])
            if doubt:
                break
        if not doubt and len(chosen) == 1:
            found[key] = chosen.pop()
    taken = [v for v in found.values()]
    return {k: v for k, v in found.items() if taken.count(v) == 1 and v not in keys}


def retest_items(source, facts, candidate, pulls, directories, unread):
    """(rows, unchecked): for each pull request whose self-mutation passed on its head, the mutants that its tests
    killed there and whose killing tests a later commit of main changed (the file of the test, before or after it):
    they need a run again at the candidate (--only), which shows whether the tests of the candidate still detect
    them. A row decided at the candidate already ran with its tests. `unchecked`: the pull requests whose run records
    no killing tests (a run of checks.yml, or a record older than #435), which this cannot check."""
    rows, unchecked = [], []
    if not any(p["status"] == "passed" for p in pulls):
        return rows, unchecked
    commits = first_parents(source, facts["baseCommit"], candidate) or []
    order = {c["commit"]: i for i, c in enumerate(commits)}
    index = rerun_index(reruns_at(directories, candidate))
    plans = file_plans(directories)
    for pull in pulls:
        decided = pull.get("decided_by") or {}
        # A run at the candidate since its merge base mutated its lines with the candidate's tests: nothing to run again
        at_candidate = [e for e in pull.get("evidence") or [] if e.get("atCandidate") and e["status"] in ("passed", "failed")]
        if pull["status"] != "passed" or decided.get("atCandidate") or (
                at_candidate and max(at_candidate, key=lambda e: e.get("at") or "")["status"] == "passed"):
            continue
        # The killing tests of the newest pass at the head that records them (a newer pass of checks.yml records none)
        # (a pass of checks.yml records them in its artifact, kept 14 days)
        passes = sorted((e for e in pull.get("evidence") or [] if e["status"] == "passed" and not e.get("atCandidate")
                         and (isinstance(e.get("killed"), dict) or e.get("artifact"))),
                        key=lambda e: e.get("at") or "", reverse=True)
        newest = passes[0] if passes else {}
        killed = newest.get("killed")
        # A run on a batch commit had main at the batch's base and the tests of every pull request of the batch
        batch = newest.get("batch") or {}
        if not newest or not pull.get("since"):
            unchecked.append(pull["check"])
            continue
        row = {"check": pull["check"], "url": pull.get("url"), "head": pull["head"], "keys": [], "evidence": [],
               "decided_by": None}
        # Every commit of main that the head did not have: after its merge base (also before the base of the release,
        # and before the merge), but none of the pull request's own (its merge commit, the commits of a rebase merge,
        # those of the head itself)
        number = int(pull["check"][1:]) if pull["check"].startswith("#") else None
        own = set(batch.get("prs") or []) | ({number} if number is not None else set())
        # A run on an earlier head of the same change (before a rebase) had the tests of main at its own merge base:
        # the commits of main after that one, which its head did not have, count as later too
        same = newest.get("sameChange") or {}
        since_then = first_parents(source, batch.get("base") or same.get("since") or pull["since"], candidate)
        later = [c for c in since_then or [] if c["commit"] != pull["commit"]
                 and not contains(source, same.get("head") or pull["head"], c["commit"])]
        changed = [(c, test_names_changed(source, c["parent"], c["commit"]) if c["parent"] else None) for c in later]
        try:
            changed = [(c, got) for c, got in changed if not got or not own
                       or (merged_as(source, c["commit"], order) or {}).get("number") not in own]
        except Failure as error:
            rows.append(dict(row, status="incomplete", reason=f"GitHub did not tell which pull request merged a"
                             f" commit after it ({error}): make the report again"))
            continue
        # A whole run on an earlier head with runs of --only after it (#542): for the keys whose killing tests are from
        # a head, the tests that changed from that head to the merged head count as changed later too; for the
        # mutants that no test reached on it, any test that changed from it on
        groups = newest.get("testsFrom") if isinstance(newest.get("testsFrom"), dict) else {}
        def names_since(commit):
            try:
                return test_names_changed(source, commit, pull["head"])
            except Failure:
                return None
        own = {h: names_since(h) for h in groups}
        reach = newest.get("reach") if isinstance(newest.get("reach"), dict) else {}
        if reach.get("keys") and reach.get("head") not in own:
            own[reach["head"]] = names_since(reach["head"])
        # A run before a rebase onto a main that changed code, whose mutants a plan at the merged head makes the same
        # (#558): every mutant it detected, and every one it did not reach, runs again at the candidate
        everything = newest.get("rerunAll")
        if since_then is None or any(names is None for _, names in changed) or any(n is None for n in own.values()):
            rows.append(dict(row, status="incomplete", reason="git could not tell which tests the commits after it"
                             " changed: make the report again"))
            continue
        names = {n for _, got in changed for n in got}
        if not names and not any(own.values()) and not everything:
            continue
        if not isinstance(killed, dict):
            # Read only now that a test changed: the artifact of the run, else an earlier pass at the same head and
            # base that recorded them (not one of a batch, whose commits after it are others)
            killed = killed_of(artifact_results(source, newest["artifact"]))
            if killed is None:
                killed = next((e["killed"] for e in passes[1:] if isinstance(e.get("killed"), dict)
                               and not e.get("batch") and e.get("commit") == newest.get("commit")), None)
        if killed is None and everything:
            rows.append(dict(row, status="incomplete", reason=f"{everything}, but no record names the mutants that its"
                             " tests detected, which run again at the candidate"))
            continue
        if killed is None:
            unchecked.append(pull["check"])
            continue
        # A mutant whose killing tests are not named (or not as a function) is run again whenever a test changed
        def hit(tests, got):
            return bool(got) and ("*" in got or not tests
                                  or any(test_function(t) is None or test_function(t) in got for t in tests))
        keys = sorted(k for k, tests in killed.items() if everything or hit(tests, names)
                      or any(k in ks and hit(tests, own[h]) for h, ks in groups.items()))
        reached = (sorted(set(reach.get("keys") or []) - set(keys)) if everything or own.get(reach.get("head"))
                   else [])
        keys = sorted(keys + reached)
        if not keys:
            continue
        by = sorted(c["commit"][:12] for c, got in changed if got and ("*" in got or any(
            test_function(t) in got for k in keys for t in killed.get(k) or [])))
        by += [f"{h[:12]}..{pull['head'][:12]}" for h, got in own.items() if got and (
            (h == reach.get("head") and reached) or any(k in keys and hit(killed.get(k) or [], got) for k in groups.get(h, [])))]
        if everything:
            by.append("main changed code after the run's merge base")
        # A key whose declaration was renamed or moved within its file names the same mutant at the candidate under
        # another key, when plans of the whole file show it one to one (#595): the run again names that one
        heads = {pull["head"], newest.get("commit"), same.get("head"), reach.get("head"), *groups} - {None}
        moved = moved_keys(source, keys, heads, candidate, plans)
        if moved:
            row["moved"] = moved
            keys = sorted(moved.get(k, k) for k in keys)
            reached = sorted(moved.get(k, k) for k in reached)
        row["keys"] = keys
        # Each key is decided by the runs again that name it (#617), which may be several (retest_decision)
        unreached = set(reached)
        decisions = {k: retest_decision(k, index.get(k, ()), k in unreached) for k in keys}
        rows.append(retest_row(row, pull, candidate, keys, decisions, unreached, moved, by, everything))
    return rows, unchecked


def retest_row(row, pull, candidate, keys, decisions, reached, moved, by, everything):
    """The row of runs again of a pull request, with its status and reason, from the decision of each of its keys
    (retest_decision). `reached`: the keys that no test reached on the earlier head; `moved`: the keys mapped to
    another key of the same mutant at the candidate (#595); `by`: what changed after the run."""
    survivors = {k: d.survivor for k, d in decisions.items() if d.survivor}
    deciding = {k: d.deciding for k, d in decisions.items() if d.deciding}
    doubted = sorted(k for k in keys if decisions[k].doubted)
    uncovered = [k for k in keys if k not in deciding]
    if uncovered and not survivors:
        return dict(row, status="missing", reason=f"{len(keys)} mutant{'s' if len(keys) != 1 else ''} that"
                         f" its tests killed{' or did not reach' if reached else ''},"
                         f" {'after code or tests changed' if everything else 'whose tests changed later'}"
                         f" ({', '.join(by) or 'a fixture of Tests/'}): run them again at the candidate"
                         + (f" ({len(uncovered)} of them named by no run again there)" if deciding else "")
                         + (f" ({len(moved)} under the key of the same mutant there, its declaration renamed or"
                            f" moved)" if moved else ""))
    # The runs that decided the row's keys, in the order they ended, with the keys each decided
    by_run = {}
    for k in keys:
        if k in deciding:
            by_run.setdefault(deciding[k].order, (deciding[k], []))[1].append(k)
    used = sorted(by_run.values(), key=lambda u: u[0].finished)
    # Each run by the name of its folder, and by which --self-mutation-dir it came from when two have the same
    # name (the .build/self-mutation of two worktrees)
    folders = [u[0].label[0] for u in used]
    if len(set(folders)) < len(folders):
        folders = [f"{u[0].label[0]} (--self-mutation-dir number {u[0].label[1]})" for u in used]
    ran_by = (f"self-mutation directory {folders[0]}" if len(used) == 1 else "self-mutation directories "
              + ", ".join(f"{n} ({len(u[1])} of its keys)" for n, u in zip(folders, used)))
    row["runs"] = [{"directory": n, "keys": u[1]} for n, u in zip(folders, used)]
    row["source"] = ran_by
    results = {k: decisions[k].status for k in deciding}
    stopped = next((u[0] for u in used if not u[0].has_report), None)
    def caveat(run):
        # A survivor of a run cut short counts too: say so
        return "" if run.whole else " in a run cut short"
    if survivors:
        status, reason = "failed", (f"{len(survivors)} of its mutants are no longer detected at the candidate"
                                    f" ({', '.join(f'{k}: {decisions[k].weakness}' + caveat(survivors[k]) for k in sorted(survivors))})"
                                    ": add a test or accept them")
        if uncovered:
            reason += f"; {len(uncovered)} of its keys are named by no run again there"
    elif stopped:
        reason = (f"the run again at the candidate ended without a report (exit {stopped.selection['exitStatus']}; its"
                  " log says why). When none of its keys names a mutant any more: run self-mutation at the"
                  f" candidate since its merge base {str(pull.get('since'))[:12]}, which answers it when it"
                  " passes (its survivors on lines that other pull requests changed last go to their rows)")
        return dict(row, status="incomplete", reason=reason)
    else:
        gone = [k for k in keys if results[k] is None]
        # A mutant that no test reached on the earlier head may stay so at the candidate, and one that did not
        # compile there, as at the head itself, where self-mutation passes with it (#586): a mutant detected on the
        # earlier head is answered only by a verdict
        odd = [k for k in keys if results[k] is not None and results[k] not in DETECTED + ("Survived", "NotReached")
               and not (results[k] == "CompileError" and k in reached)]
        # A key also changes when its file moves or its declaration is renamed, which no later row mutates; a
        # mutant that no longer compiles there, or was not judged, is no answer either
        status, reason = ("incomplete", "; ".join(
            ([f"{len(gone)} of its keys name no mutant at the candidate (their code, file or declaration"
              " changed; plans of their whole files at the head and at the candidate, scripts/self-mutation.sh"
              " --plan <files>, map a renamed or moved declaration one to one)"] if gone else [])
            + ([f"not judged at the candidate: {', '.join(f'{k}: {results[k]}' for k in odd)}"] if odd else [])
            + ([f"not detected by a run there given other options than --only, which a later run does not hide:"
                f" {', '.join(doubted)}"] if doubted else []))
            + f": run self-mutation at the candidate since its merge base {str(pull.get('since'))[:12]},"
              " which answers it when it passes (its survivors on lines that other pull requests changed last go"
              " to their rows)") if odd or gone or doubted else ("passed", f"{len(keys)} detected again at the candidate")
    if moved:
        reason += (f" ({len(moved)} under the key of the same mutant there, its declaration renamed or moved:"
                   f" {', '.join(f'{k} -> {v}' for k, v in sorted(moved.items()))})")
    evidence = item("retest", status, reason, source=ran_by, commit=candidate, at=max(u[0].finished for u in used))
    return dict(row, status=status, reason=reason, decided_by=evidence, evidence=[evidence])


# --- the decision ------------------------------------------------------------------------------------------------

# The pairs that compare-reports compares (scripts/run-checks.py): one process per mutant, and --shared-process
PAIRS = [("fixture-one-process", "fixture"), ("fixture-units", "fixture-units-shared"), ("muter", "muter-shared")]


def newest_per_pair(decisive, names):
    """{pair: the compare-reports that decides it, or None} for the pairs of the release: the newest that failed, else
    the newest that passed. A failed comparison of a pair is not hidden by a later one that passed."""
    newest = {}
    for a, b in PAIRS:
        if a in names and b in names:
            pair = f"{a}+{b}"
            found = [e for e in decisive if pair in (e.get("pairs") or [])]
            failed = [e for e in found if e["status"] == "failed"]
            newest[pair] = (failed or found or [None])[-1]
    return newest


def compared_pairs(name, checks):
    """The pairs that compare-reports compared (or failed to) in an invocation with `checks`."""
    if name != "compare-reports":
        return None
    return [f"{a}+{b}" for a, b in PAIRS if a in checks and b in checks]


def from_branch_run(e):
    """Whether evidence is a failure in a run of checks.yml given a branch, which gh run rerun cannot check again."""
    return e["status"] == "failed" and (e.get("source") or "").startswith("checks.yml run") and not e.get("bySha")


def decisive_of(evidence):
    """The passes and failures that decide a check, oldest first. A failure in a run given a branch is checked again
    by a new run given the candidate's SHA: a later pass there replaces it (for compare-reports, a pass that compared
    the same pairs)."""
    decisive = sorted((e for e in evidence if e["status"] in ("passed", "failed")), key=lambda e: e.get("at") or "")
    return [e for e in decisive if not (from_branch_run(e) and any(
        p["status"] == "passed" and p.get("bySha") and (p.get("at") or "") > (e.get("at") or "")
        and set(e.get("pairs") or []) <= set(p.get("pairs") or []) for p in decisive))]


def failures_of(check):
    """The failures on the candidate that a later pass has not replaced, of a check of the report."""
    return [e for e in decisive_of(check["evidence"]) if e["status"] == "failed"]


def decide(name, evidence, names):
    """(status, reason, the evidence that decided) for one check. A pass does not decide while a job on the candidate
    that runs the check is still going: it may fail."""
    decisive = decisive_of(evidence)
    going = sorted((e for e in evidence if e["status"] == "running"), key=lambda e: e.get("at") or "")
    if name == "compare-reports":
        newest = newest_per_pair(decisive, names)
        failed = sorted((e for e in newest.values() if e and e["status"] == "failed"), key=lambda e: e.get("at") or "")
        if failed:
            return "failed", failed[-1]["reason"], failed[-1]
        compared = sorted(p for p, e in newest.items() if e)
        if decisive and len(compared) == len(newest) and going:
            return "running", f"{going[-1]['reason']} (compared before: a failure of this run would decide)", going[-1]
        if decisive and len(compared) == len(newest):
            return "passed", f"compared on the candidate: {', '.join(compared)}", decisive[-1]
        if decisive:
            return "incomplete", (f"compared only {', '.join(compared) or 'nothing'}; not yet"
                                  f" {', '.join(sorted(p for p, e in newest.items() if not e))}"), decisive[-1]
    elif decisive:
        # A failure on the candidate is kept: a later pass does not hide it (a job run again with gh run rerun
        # replaces its own attempt; a local line that was a mistake is taken out of the file given to --local)
        failed = [e for e in decisive if e["status"] == "failed"]
        last = failed[-1] if failed else decisive[-1]
        if not failed and going:
            return "running", f"{going[-1]['reason']} (it passed before: a failure of this run would decide)", going[-1]
        return last["status"], last["reason"], last
    for status in ("running", "incomplete", "stale"):
        found = sorted((e for e in evidence if e["status"] == status), key=lambda e: e.get("at") or "")
        if found:
            return status, found[-1]["reason"], found[-1]
    return "missing", "no evidence on the candidate", None


def estimate_minutes(names):
    """{check: minutes} from scripts/run-checks.py, and the plan of jobs=auto for those names."""
    run_checks = load("run-checks")
    known = [n for n in names if n in run_checks.CHECKS]
    if not known:
        return {}, None, None
    jobs, candidates, reason = run_checks.choose_jobs(known)
    groups = candidates[jobs]
    return {n: run_checks.CHECKS[n][1] for n in known}, groups, reason


def to_start(names, statuses, covered):
    """The checks to start: those not passed and not running, with the other half of a pair and compare-reports
    when a pair must be compared again (`covered`: the pairs whose newest comparison on the candidate passed)."""
    # A failed check is not started anew: a new run would not replace the failure (next_commands says what does)
    chosen = [n for n in names if statuses[n] not in ("passed", "running", "failed")]
    if "compare-reports" in chosen:
        for a, b in PAIRS:
            if a in names and b in names and f"{a}+{b}" not in covered and "failed" not in (statuses[a], statuses[b]):
                # compare-reports compares the reports of one invocation: both halves run again with it
                chosen += [a, b]
    for a, b in PAIRS:
        if statuses.get(a) == "failed" or statuses.get(b) == "failed":
            # A new run does not replace that failure: the pair is not run again for compare-reports either
            continue
        if (a in chosen) != (b in chosen) and a in names and b in names:
            chosen += [a, b]
        if a in chosen and b in chosen and "compare-reports" in names:
            chosen.append("compare-reports")
    chosen = [n for n in names if n in set(chosen) and statuses[n] != "failed"]
    if "compare-reports" in chosen and not any(a in chosen and b in chosen for a, b in PAIRS):
        chosen.remove("compare-reports")   # it compares nothing without both halves of a pair
    return chosen


def report(args, source):
    facts = read_facts(source, args.base, args.candidate)
    warnings = []
    if not facts["candidateFound"]:
        raise Failure(f"no commit {args.candidate} in this clone: git fetch origin, and give the full SHA")
    if not facts["baseCommit"]:
        raise Failure(f"no commit {args.base} to compare with (--base): git fetch --tags")
    names = facts["releaseNames"]
    if not facts["onOriginMain"]:
        raise Failure(f"{args.candidate} is not on origin/main: a release is made from main (git fetch origin, or"
                      " give a commit of main)")
    if not names:
        raise Failure("could not read the release checks of the candidate (scripts/checks-for-change.py"
                      " --release-names)")
    candidate, base = args.candidate, args.base
    main = source.api(f"repos/{source.repo}/branches/main", lambda v: {"commit": {"sha": (v.get("commit") or {}).get("sha")}})
    remote_main = (main.get("commit") or {}).get("sha")
    if remote_main != facts["originMain"]:
        warnings.append(f"main on GitHub is at {str(remote_main)[:12]}, origin/main of this clone at"
                        f" {str(facts['originMain'])[:12]}: git fetch origin, and make the report again")
    unread = []   # listings of runs and logs of jobs that could not be read whole: the report is not ready
    runs = runs_on(source, candidate, unread)
    # A run last updated before the candidate's commit cannot have checked it out (committer date, by day in UTC)
    since = parse_time(facts["candidateDate"]).astimezone(datetime.timezone.utc).strftime("%Y-%m-%d")
    listed_checks = listed_runs(source, CHECKS, since, unread)
    listed_regressions = listed_runs(source, REGRESSIONS, since, unread)

    sections = {"version": version_items(facts, base, candidate)}
    sections["ci"] = ci_items(source, runs)
    sections["regressions"] = [regression_item(source, runs, listed_regressions, facts, candidate)]
    evidence = (github_check_items(source, listed_checks, names, facts, candidate, base, unread)
                + local_items(args.local, names, facts, candidate, base)
                + self_mutation_dir_items(args.self_mutation_dir, facts, candidate, base, source))
    checks = []
    for name in names:
        mine = [e for e in evidence if e["check"] == name]
        status, reason, decided = decide(name, mine, names)
        checks.append({"check": name, "status": status, "reason": reason, "decided_by": decided,
                       "evidence": sorted(mine, key=lambda e: e.get("at") or "")})
    sections["checks"] = checks
    # Self-mutation runs on each pull request (#394): before a release, each merged one that changed code of Sources/
    # needs its own run on its head; a candidate whose release checks still list self-mutation runs it on the whole
    # diff instead
    sections["pulls"] = ([] if "self-mutation" in names
                         else pull_items(source, facts, candidate, args.local, unread, read_batches(args.batches),
                                   args.self_mutation_dir or ()))
    # The mutants of those pull requests whose killing tests a later commit changed: run again at the candidate
    sections["retests"], unchecked = retest_items(source, facts, candidate, sections["pulls"], args.self_mutation_dir,
                                                  unread)
    warnings += unread

    statuses = {c["check"]: c["status"] for c in checks}
    # A failure in a run given a branch is checked again by a new run given the candidate's SHA (decide), but only
    # when every failure of the check is one: a new run cannot replace a failure of a run given the SHA or of a Mac
    for c in checks:
        failures = failures_of(c)
        if c["status"] == "failed" and failures and all(from_branch_run(e) for e in failures):
            statuses[c["check"]] = "stale"
    # A check that failed and runs again on the candidate is not started a second time
    running = [e for c in checks for e in c["evidence"] if e["status"] == "running"]
    for e in running:
        statuses[e["check"]] = "running" if statuses[e["check"]] != "passed" else "passed"
    estimates, _, _ = estimate_minutes(names)
    # The pairs compared on the candidate, from the same evidence that decide() weighs
    compare = [decisive_of(c["evidence"]) for c in checks if c["check"] == "compare-reports"]
    covered = {p for p, e in newest_per_pair(compare[0] if compare else [], names).items()
               if e and e["status"] == "passed"}
    start = to_start(names, statuses, covered)
    # self-mutation is started in a run of its own (next_commands), the others with jobs=auto
    _, groups, plan_reason = estimate_minutes([n for n in start if n != "self-mutation"])
    groups = (groups or []) + ([{"checks": "self-mutation", "minutes": estimates.get("self-mutation", 0)}]
                               if "self-mutation" in start else [])
    now = parse_time(args.now) if args.now else datetime.datetime.now(datetime.timezone.utc)
    # A running job runs its checks one after another: what is left of it is the sum of their estimates less the time
    # since it started (none while it waits for a runner)
    running_jobs = {}
    for e in running:
        if e.get("job"):   # every check of a running job, also one that passed before
            job = running_jobs.setdefault(e["job"], {"started": e.get("started"), "minutes": 0})
            job["minutes"] += estimates.get(e["check"], 0)
    running_left = []
    for job in running_jobs.values():
        began = parse_time(job["started"])
        spent = (now - began).total_seconds() / 60 if began else 0
        running_left.append(max(0, round(job["minutes"] - spent)))
    longest = max((g["minutes"] for g in groups), default=0)
    pulls_to_run = [r for r in sections["pulls"] if r["status"] not in ("passed", "running", "failed")]
    used = sum(e.get("minutes") or 0 for c in checks for e in c["evidence"] if e["status"] in ("passed", "failed"))
    timing = {
        "now": now.strftime("%Y-%m-%dT%H:%M:%SZ"),
        "to_start": start,
        "machine_minutes_to_start": sum(estimates.get(n, 0) for n in start),
        "elapsed_minutes_left": max([longest] + running_left),
        "jobs": [g["checks"] for g in groups] if groups else [],
        "plan_reason": plan_reason,
        "machine_minutes_of_evidence": used,
        "not_estimated": [n for n in ("ci", "regressions") if any(i["status"] != "passed" for i in sections[
            "ci" if n == "ci" else "regressions"])] + (
            [f"self-mutation of {len(pulls_to_run)} merged commit{'s' if len(pulls_to_run) != 1 else ''} (a run each,"
             " on the lines that it changed)"]
            if pulls_to_run else []),
        "pulls_to_run": [r["check"] for r in pulls_to_run],
    }
    commands = next_commands(remote_main, sections, start, base, candidate, checks, now)
    every = [i for k in ("version", "ci", "regressions", "pulls", "retests") for i in sections[k]] + checks
    # A listing of runs that could not be read whole may hide a failure on the candidate
    ready = all(i["status"] == "passed" for i in every) and not unread
    return {
        "candidate": candidate, "base": base, "base_commit": facts["baseCommit"], "version": facts["version"],
        "repository": source.repo, "release_names": names, "ready": ready, "sections": sections, "timing": timing,
        "commands": commands, "warnings": warnings, "retests_unchecked": unchecked,
        "counts": {s: sum(1 for i in every if i["status"] == s) for s in STATUSES},
    }


def next_commands(remote_main, sections, start, base, candidate, checks, now=None):
    """The commands that would start what is missing. ci.yml and regressions.yml check out the ref they are started
    on: `main` only while main on GitHub (`remote_main`, read just now) is the candidate. A failure on the candidate is
    replaced only by the latest attempt of its own run (gh run rerun <id> --failed), after its cause is known; a local
    one only by a person who explains it."""
    commands = []
    failed = [i for k in ("ci", "regressions") for i in sections[k] if i["status"] == "failed"]
    # Every failure of a check, not only the newest: each needs its own rerun or explanation
    failed += [e for c in checks if c["status"] == "failed" for e in failures_of(c)]
    reruns, local, branch, whole_reruns = [], [], [], set()
    for i in failed:
        # The older runs of ci.yml or regressions.yml on the candidate that failed too (without_earlier_failure)
        reruns += [str(r) for r in i.get("earlier") or [] if str(r) not in reruns]
        if i["check"] == "regressions" and now:
            # The build's artifact of regressions.yml is kept 7 days: a rerun of only the failed batches of an older run
            # could not download it
            created = dict(i.get("earlier_created") or {}, **i.get("created") or {})
            whole_reruns |= {str(r) for r, at in created.items()
                             if parse_time(at) and (now - parse_time(at)).days >= REGRESSIONS_BUILD_DAYS}
        found = re.match(r"^([\w.-]+\.yml) run (\d+)", i.get("source") or "")
        if found and found.group(1) == "checks.yml" and not i.get("bySha"):
            # Given a branch, a run again would check out its head now, not the candidate
            if i["check"] not in branch:
                branch.append(i["check"])
        elif found and found.group(2) not in reruns:
            reruns.append(found.group(2))
        elif not found and i["check"] not in local:
            local.append(i["check"])
    if reruns:
        commands.append("# failed on the candidate: find out why first; when the cause is not in the code (a runner,"
                        " a flaky machine), run the failed jobs again, and their latest attempt decides:")
        commands += [f"gh run rerun {r}" if r in whole_reruns else f"gh run rerun {r} --failed" for r in reruns]
    if branch:
        commands.append(f"# failed in a run of checks.yml given a branch: {', '.join(branch)}; running its jobs again"
                        " would check out the branch's head now: find out why, and check again in a new run with"
                        f" ref={candidate}, whose pass replaces the failure")
    if local:
        commands.append(f"# failed on a Mac: {', '.join(local)}; find out why; a line of results.jsonl counts until it"
                        " is taken out of the file given to --local")
    at_main = remote_main == candidate
    ref = "main" if at_main else f"release-candidate-{candidate[:12]}"
    branch_note = ([] if at_main else [
        f"# main on GitHub has moved past the candidate: ci.yml and regressions.yml check out the ref they are started"
        f" on, so give them a branch at the candidate first:",
        f"git push origin {candidate}:refs/heads/{ref}"])
    workflows = []
    if any(i["status"] not in ("passed", "running", "failed") for i in sections["ci"]) and not any(
            i["status"] == "failed" for i in sections["ci"]):
        workflows.append(f"gh workflow run ci.yml --ref {ref}")
    if sections["regressions"][0]["status"] not in ("passed", "running", "failed"):
        workflows.append(f"gh workflow run regressions.yml --ref {ref}")
    if workflows:
        commands += branch_note + workflows
    if start:
        hours = [n for n in start if n != "self-mutation"]
        if hours:
            commands.append(f'gh workflow run checks.yml -f ref={candidate} -f base={base} -f jobs=auto'
                            f' -f checks="{" ".join(hours)}"')
        if "self-mutation" in start:
            commands.append(f'gh workflow run checks.yml -f ref={candidate} -f base={base} -f checks="self-mutation"'
                            f"   # or on a Mac, in a worktree at the candidate: scripts/run-checks.py --base {base}"
                            " self-mutation")
    pulls = sections.get("pulls") or []
    failed_pulls = [r["check"] for r in pulls if r["status"] == "failed"]
    if failed_pulls:
        commands.append(f"# self-mutation failed for {', '.join(failed_pulls)}: once a new pull request has added the tests"
                        " or accepted the equivalent mutants, a pass at the candidate since the same merge base replaces"
                        " the failure (it mutates those lines with the candidate's tests, and the lines changed after them):")
        commands += [f'gh workflow run checks.yml -f ref={candidate} -f base={r["since"]} -f checks="self-mutation"'
                     f'   # {r["check"]}; or on a Mac, in a worktree at the candidate: scripts/run-checks.py'
                     f' --base {r["since"]} self-mutation' for r in pulls if r["status"] == "failed"]
    retests = [r for r in sections.get("retests") or [] if r["status"] in ("missing", "failed") and r["keys"]]
    if retests:
        commands.append(f"# the mutants whose killing tests changed after their pull request, again at the candidate:"
                        f" in a worktree at {candidate[:12]}, on a Mac (a slot of scripts/heavy-slot.py), then give"
                        " that worktree's .build/self-mutation with --self-mutation-dir:")
        # One run for all of them: each run of the script replaces the reports of the one before in .build/self-mutation
        keys = sorted({k for r in retests for k in r["keys"]})
        commands.append(f"scripts/self-mutation.sh {' '.join(f'--only {shlex.quote(k)}' for k in keys)}"
                        f"   # {', '.join(r['check'] for r in retests)}")
    gone = [r for r in sections.get("retests") or [] if r["status"] == "incomplete" and "since its merge base" in r["reason"]]
    for r in gone:
        pull = next((p for p in pulls if p["check"] == r["check"]), None)
        if pull and pull.get("since"):
            commands.append(f'gh workflow run checks.yml -f ref={candidate} -f base={pull["since"]} -f checks="self-mutation"'
                            f'   # {r["check"]}: its mutants whose keys changed; or on a Mac, in a worktree at the'
                            f' candidate: scripts/run-checks.py --base {pull["since"]} self-mutation')
    to_run = [r for r in pulls if r["status"] not in ("passed", "running", "failed") and r["since"]]
    if to_run:
        commands.append("# self-mutation of each merged pull request without evidence, on its head since its merge base"
                        " with main before the merge (a commit pushed without one: since its parent):")
        for r in to_run:
            # A head whose own scripts found no change of code ran on the fallback file, and would again: the run at
            # the candidate reads its lines with the candidate's scripts
            # (and a head whose scripts pass whatever survives)
            where = candidate if any(FALLBACK_REASON in (e.get("reason") or "") or OLD_RUNNER_REASON in (
                e.get("reason") or "") for e in r["evidence"]) else r["head"]
            commands.append(f'gh workflow run checks.yml -f ref={where} -f base={r["since"]} -f checks="self-mutation"'
                            f'   # {r["check"]}; or on a Mac, in a worktree at {where[:12]}: scripts/run-checks.py'
                            f' --base {r["since"]} self-mutation (it counts only when that commit\'s run-checks.py'
                            " records builtFromHead in .build/checks/results.jsonl; otherwise use checks.yml)")
    return commands


# --- output ------------------------------------------------------------------------------------------------------

def markdown(result):
    lines = [f"# Release readiness of {result['candidate'][:12]} (v{result['version']}, base {result['base']})", "",
             f"Candidate `{result['candidate']}`, base `{result['base']}` = `{result['base_commit']}`, as of"
             f" {result['timing']['now']}. Read only: nothing was started, tagged or published.", ""]
    counts = ", ".join(f"{n} {s}" for s, n in result["counts"].items() if n)
    lines += [f"**{'Ready: every item passed.' if result['ready'] else 'Not ready.'}** {counts}.", ""]

    def table(title, rows):
        lines.extend([f"## {title}", "", "| Item | Status | Evidence |", "|---|---|---|"])
        for r in rows:
            source = r.get("source")
            link = f" ([{source}]({r['url']}))" if source and r.get("url") else (f" ({source})" if source else "")
            lines.append(f"| `{r['check']}` | {r['status']} | {r['reason'].replace('|', '/')}{link} |")
        lines.append("")

    table("Version and changelog", result["sections"]["version"])
    table("CI and the regressions on the candidate", result["sections"]["ci"] + result["sections"]["regressions"])
    lines.extend(["## The checks that take hours", "", "| Check | Status | Decided by | Commit | Base | Toolchain |",
                  "|---|---|---|---|---|---|"])
    for c in result["sections"]["checks"]:
        d = c["decided_by"] or {}
        source = d.get("source")
        link = f"[{source}]({d['url']})" if source and d.get("url") else (source or "-")
        base = (d.get("inputs") or {}).get("BASE") or (d.get("inputs") or {}).get("base") or (
            d.get("inputs") or {}).get("since") or "-"
        lines.append(f"| `{c['check']}` | {c['status']}: {c['reason'].replace('|', '/')} | {link} |"
                     f" {str(d.get('commit') or '-')[:12]} | {base} | {d.get('toolchain') or '-'} |")
    lines.append("")
    other = [(c["check"], e) for c in result["sections"]["checks"] for e in c["evidence"] if e is not c["decided_by"]]
    shown = [(n, e) for n, e in other if e["status"] not in ("stale", "unverified")]
    if shown:
        lines += ["Other evidence on the candidate:", ""]
        lines += [f"- `{name}`: {e['status']}, {e['reason']} ({e.get('source')})" for name, e in shown]
        lines.append("")
    if len(other) > len(shown):
        lines += [f"{len(other) - len(shown)} results of other commits, other bases or commits that could not be read"
                  " were not counted (all of them are in --json).", ""]
    if result["sections"].get("pulls"):
        lines.extend(["## Self-mutation of each pull request since the base", "",
                      "Each run mutated the lines of its own pull request with the tests of its head. A mutant whose"
                      " killing test is in a file of Tests/ that a later commit changed is run again at the candidate"
                      " (below); a change of a helper in another file is not seen (#435).", "",
                      "| Pull request | Status | Decided by | Head | Since |", "|---|---|---|---|---|"])
        for r in result["sections"]["pulls"]:
            d = r["decided_by"] or {}
            source = d.get("source")
            link = f"[{source}]({d['url']})" if source and d.get("url") else (source or "-")
            label = f"[{r['check']}]({r['url']})" if r.get("url") else f"`{r['check']}`"
            lines.append(f"| {label} | {r['status']}: {r['reason'].replace('|', '/')} | {link} | {r['head'][:12]} |"
                         f" {str(r['since'] or '-')[:12]} |")
        lines.append("")
    if result["sections"].get("retests"):
        table("Mutants whose killing tests changed later, again at the candidate", result["sections"]["retests"])
    if result.get("retests_unchecked"):
        lines += [f"Not checked for later changes of their tests (their run records no killing tests: a run of"
                  f" checks.yml, or a record older than #435): {', '.join(result['retests_unchecked'])}.", ""]
    t = result["timing"]
    lines += ["## Time", ""]
    if t["to_start"]:
        plan = f"; jobs=auto: {t['plan_reason']}" if t["plan_reason"] else ""
        lines += [f"- To start: {' '.join(t['to_start'])}: about {t['machine_minutes_to_start']} machine minutes;"
                  f" about {t['elapsed_minutes_left']} minutes until the last ends, with what is running"
                  f" ({len(t['jobs'])} job{'s' if len(t['jobs']) != 1 else ''}, self-mutation in a run of its own{plan})."
                  " Estimates of scripts/run-checks.py; the wait for a runner comes on top."]
    else:
        lines += [f"- Nothing left to start among the checks that take hours; what is running needs about"
                  f" {t['elapsed_minutes_left']} more minutes by its estimate."]
    if t["not_estimated"]:
        jobs = (" (one macOS job per batch of fixtures, or per platform)"
                if set(t["not_estimated"]) & {"ci", "regressions"} else "")
        lines += [f"- Not estimated here: {', '.join(t['not_estimated'])}{jobs}."]
    lines += [f"- Machine minutes of the results read: {t['machine_minutes_of_evidence']}.", ""]
    if result["commands"]:
        lines += ["## Commands to start what is missing (not run by this script)", "", "```bash", *result["commands"],
                  "```", ""]
    if result["warnings"]:
        lines += ["## Warnings", "", *[f"- {w}" for w in result["warnings"]], ""]
    return "\n".join(lines)


def main():
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--base", required=True, help="the previous release's tag")
    parser.add_argument("--candidate", required=True, help="the full SHA of the commit to release")
    parser.add_argument("--local", action="append", default=[], metavar="FILE",
                        help="a results.jsonl of scripts/run-checks.py, or a directory whose *.jsonl files are read"
                             " (repeatable)")
    parser.add_argument("--batches", action="append", default=[], metavar="FILE",
                        help="a batches.jsonl of scripts/merge-batch.py, or its directory (repeatable)")
    parser.add_argument("--self-mutation-dir", action="append", default=[], metavar="DIR",
                        help="a directory of scripts/self-mutation.sh to judge against the candidate (repeatable)")
    parser.add_argument("--now", help="the time to measure what is left from (ISO 8601, UTC), e.g. the planned tag")
    parser.add_argument("--repo", help="OWNER/NAME (default: from gh)")
    parser.add_argument("--json", metavar="FILE", help="write the report as JSON too (- for standard output only)")
    parser.add_argument("--record", metavar="FILE", help="keep the answers read in FILE")
    parser.add_argument("--replay", metavar="FILE", help="answer from FILE (written by --record)")
    args = parser.parse_args()
    if args.now:
        try:
            parse_time(args.now)
        except ValueError:
            print(f"release-readiness: --now takes a time of ISO 8601 (2026-12-24T15:00:00Z), not {args.now}",
                  file=sys.stderr)
            return 2
    # A directory of kept records (the results.jsonl of each worktree, copied before it was removed): every *.jsonl in it
    args.local = [f for path in args.local
                  for f in (sorted(os.path.join(path, n) for n in os.listdir(path) if n.endswith(".jsonl")
                                   and os.path.isfile(os.path.join(path, n)))
                            if os.path.isdir(path) else [path])]
    if not SHA.match(args.candidate):
        print("release-readiness: --candidate takes a full commit SHA (40 hexadecimal digits), not a branch or a"
              " short SHA", file=sys.stderr)
        return 2
    try:
        source = Source(args.repo, replay=args.replay)
        result = report(args, source)
    except Failure as error:
        print(f"release-readiness: {error}", file=sys.stderr)
        return 3
    if args.record:
        source.write(args.record)
    if args.json == "-":
        print(json.dumps(result, indent=1, sort_keys=True))
    else:
        if args.json:
            with open(args.json, "w") as f:
                json.dump(result, f, indent=1, sort_keys=True)
                f.write("\n")
        print(markdown(result))
    return 0 if result["ready"] else 1


if __name__ == "__main__":
    sys.exit(main())
