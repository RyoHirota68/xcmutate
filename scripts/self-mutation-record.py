#!/usr/bin/python3
"""selection.json of scripts/self-mutation.sh: what a run was given, and how it ended.

    self-mutation-record.py <selection.json> <report.json> start <argument>...   # a new run: its arguments, HEAD, --since
    self-mutation-record.py <selection.json> <report.json> resume                # checks the record; prints the arguments
    self-mutation-record.py <selection.json> <report.json> finish <status>       # the exit status of xcmutate run

`resume` refuses (exit 2) when there is no record, when the recorded run left no mutant to run, or when HEAD or the
commit that --since names moved since the run started. Otherwise it prints the recorded arguments, each followed by a
NUL. SELF_MUTATION_NOTE and SELF_MUTATION_CHECK_BASE, set by scripts/run-checks.py, are recorded with `start`, and
whether the tool was built from HEAD (builtFromHead, see built_from_head; `resume` keeps it only when true again).

`finish` of a run of chosen mutants (--only) also appends the run, its selection and the result of each mutant, to
only-runs.jsonl next to selection.json, which the next run does not remove: scripts/release-readiness.py reads from it
every such run, also those whose reports a later run replaced (#542).
"""
import datetime, json, os, subprocess, sys
path, report, action, args = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4:]


def journal_reached_checks(journal):
    """Whether the tool's journal records that its run reached the checks after its last mutant (`checksStarted` or
    `stoppedCheck`, #474): a run killed there left no report, and --resume cannot complete those checks."""
    try:
        with open(journal) as f:
            lines = f.readlines()
    except OSError:
        return False
    for line in lines:
        try:
            record = json.loads(line)
        except ValueError:
            continue
        if isinstance(record, dict) and ("checksStarted" in record or "stoppedCheck" in record):
            return True
    return False
def commit(ref):
    r = subprocess.run(["git", "rev-parse", "--verify", "--quiet", ref + "^{commit}"], capture_output=True, text=True)
    return r.stdout.strip() or None
def since(arguments):
    for i, a in enumerate(arguments):
        if a == "--since" and i + 1 < len(arguments):
            return arguments[i + 1]
        if a.startswith("--since="):
            return a[len("--since="):]
    return None
def built_from_head():
    """Whether the tool of this run is built from HEAD: self-mutation.sh builds it when XCMUTATE_BIN is not set;
    scripts/run-checks.py gives its build as XCMUTATE_BIN with SELF_MUTATION_BUILT_FROM, the commit of a clean tree
    that it was built from. Any other XCMUTATE_BIN is a build of unknown source."""
    if not os.environ.get("XCMUTATE_BIN"):
        return True
    built = os.environ.get("SELF_MUTATION_BUILT_FROM")
    return bool(built) and built == commit("HEAD")
def now():
    return datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
def write(data):
    with open(path + ".tmp", "w") as f:
        json.dump(data, f, indent=2)
        f.write("\n")
    os.replace(path + ".tmp", path)
def refuse(message):
    print(f"self-mutation: {message}", file=sys.stderr)
    sys.exit(2)
if action == "start":
    ref = since(args)
    write({"arguments": args, "head": commit("HEAD"), "since": ref, "sinceCommit": commit(ref) if ref else None,
           "note": os.environ.get("SELF_MUTATION_NOTE") or None,
           "checkBase": os.environ.get("SELF_MUTATION_CHECK_BASE") or None,
           "builtFromHead": built_from_head(),
           "startedAt": now(), "resumedAt": []})
elif action == "resume":
    try:
        with open(path) as f:
            data = json.load(f)
        arguments = data["arguments"]
    except (OSError, ValueError, KeyError, TypeError):
        refuse(f"nothing to resume: no readable {path}; start the run without --resume")
    done = None
    try:
        with open(report) as f:
            done = json.load(f)
        # As scripts/run-checks.py judges it: a run with mutants not run can be continued
        finished = not done.get("interrupted") and not done.get("pendingKeys")
    except (OSError, ValueError, AttributeError):
        finished = False
    # A run stopped in its last check, or one that --resume already continued after such a stop: --resume cannot
    # complete that check (#474)
    if (isinstance(done, dict) and (done.get("stoppedCheck") or done.get("checksNotRepeated"))) \
            or (done is None and journal_reached_checks(os.path.join(os.path.dirname(report), "work", "journal", "observations.jsonl"))):
        refuse(f"the recorded run was stopped in its check for state left by earlier runs, which --resume cannot"
               f" complete ({report}); start the run without --resume")
    if finished:
        refuse(f"nothing to resume: the recorded run left no mutant to run ({report})")
    head = commit("HEAD")
    if head != data.get("head"):
        refuse(f"HEAD is {head}, but the recorded run was made at {data.get('head')}; start the run without --resume")
    ref = data.get("since")
    if ref and commit(ref) != data.get("sinceCommit"):
        refuse(f"--since {ref} names {commit(ref)} now, but {data.get('sinceCommit')} when the recorded run started;"
               " start the run without --resume")
    data.pop("exitStatus", None)
    # The tool of the continued run counts as well: a continued run counts only when both were built from HEAD
    data["builtFromHead"] = bool(data.get("builtFromHead")) and built_from_head()
    data["resumedAt"] = data.get("resumedAt", []) + [now()]
    write(data)
    for a in arguments:
        sys.stdout.write(a + "\0")
elif action == "finish":
    with open(path) as f:
        data = json.load(f)
    data["exitStatus"] = int(args[0])
    data["finishedAt"] = now()
    write(data)
    if any(a == "--only" or str(a).startswith("--only=") for a in data.get("arguments") or []):
        try:
            with open(report) as f:
                done = json.load(f)
        except (OSError, ValueError):
            done = None
        if isinstance(done, dict):
            kept = {k: done.get(k) for k in ("commit", "interrupted", "unevaluatedCount", "pendingKeys", "stoppedCheck",
                                             "checksNotRepeated", "startedAt", "finishedAt")}
            kept["results"] = [{"mutant": {"key": r["mutant"].get("key")}, "status": r.get("status"),
                                "killedBy": r.get("killedBy")} for r in done.get("results") or []
                               if isinstance(r, dict) and isinstance(r.get("mutant"), dict)]
            done = kept
        with open(os.path.join(os.path.dirname(os.path.abspath(path)), "only-runs.jsonl"), "a") as f:
            f.write(json.dumps({"selection": data, "report": done}, sort_keys=True) + "\n")
