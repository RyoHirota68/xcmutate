#!/usr/bin/python3
"""selection.json of scripts/self-mutation.sh: what a run was given, and how it ended.

    self-mutation-record.py <selection.json> <report.json> start <argument>...   # a new run: its arguments, HEAD, --since
    self-mutation-record.py <selection.json> <report.json> resume                # checks the record; prints the arguments
    self-mutation-record.py <selection.json> <report.json> finish <status>       # the exit status of xcmutate run

`resume` refuses (exit 2) when there is no record, when the recorded run left no mutant to run, or when HEAD or the
commit that --since names moved since the run started. Otherwise it prints the recorded arguments, each followed by a
NUL. SELF_MUTATION_NOTE and SELF_MUTATION_CHECK_BASE, set by scripts/run-checks.py, are recorded with `start`.
"""
import datetime, json, os, subprocess, sys
path, report, action, args = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4:]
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
           "checkBase": os.environ.get("SELF_MUTATION_CHECK_BASE") or None, "startedAt": now(), "resumedAt": []})
elif action == "resume":
    try:
        with open(path) as f:
            data = json.load(f)
        arguments = data["arguments"]
    except (OSError, ValueError, KeyError, TypeError):
        refuse(f"nothing to resume: no readable {path}; start the run without --resume")
    try:
        with open(report) as f:
            done = json.load(f)
        # As scripts/run-checks.py judges it: a run with mutants not run can be continued
        finished = not done.get("interrupted") and not done.get("pendingKeys")
    except (OSError, ValueError, AttributeError):
        finished = False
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
