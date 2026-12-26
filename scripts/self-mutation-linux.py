#!/usr/bin/python3
"""What a self-mutation run on Linux (`scripts/self-mutation.sh --runner swiftpm`) decides, and how it compares with
a run of the same selection on macOS.

    scripts/self-mutation-linux.py classify <dir> [--json FILE] [--keys FILE]
    scripts/self-mutation-linux.py compare <macOS dir> <Linux dir> [--linux-times FILE] [--json FILE]
    scripts/self-mutation-linux.py times --repository OWNER/NAME --run ID [--attempt N] --json FILE
    scripts/self-mutation-linux.py linux-only-keys <queue dir> --json FILE
    scripts/self-mutation-linux.py run-linux-only <plan JSON> <dir>
    scripts/self-mutation-linux.py classify-linux-only <plan JSON> <dir> [--json FILE]

Each directory holds selection.json and report.json: a directory of scripts/self-mutation.sh, or <queue>/merged of
scripts/self-mutation-queue.py (the job `merge` of .github/workflows/self-mutation-linux.yml writes one).

On Linux the tool runs without --select-tests reach, so it does not record which tests execute a mutant, and some
tests do not run there: those compiled only for macOS (`#if os(macOS)`, `#if canImport(Darwin)`), the suites that
self-mutation.sh leaves out on Linux, and tests that skip themselves there. A test that runs only on macOS may detect a
mutant that every test on Linux lets pass, and may reach one that no test on Linux reaches. A run on Linux therefore
decides only Killed: a test failed while the mutant's switch was on, after the same tests passed without mutants.
Every other verdict there (Survived, NotReached, Crash and Timeout, which depend on how the platform ends a process,
CompileError and the mutants without a verdict) is not examined on Linux and is left to a run on macOS. Without
--destination the tool evaluates `#if` for macOS on Linux too (the report's `generator` says `platform macOS`), so a
run on Linux makes the mutants of a run on macOS, key for key: code under `#if os(macOS)` gets its mutants, which no
test on Linux reaches (NotReached there, left to macOS), and branches that macOS does not compile get none on either
platform. The keys left to macOS are therefore the whole rest of the selection.

`classify` checks that the directory holds a whole run on Linux (--runner swiftpm, exit 0, not cut short, no key left
to run, mutants made for macOS) and lists the keys it decides and those it leaves to macOS, each with its verdict on Linux and the reason.
--keys writes the keys left to macOS, one per line, for `--only` of a run on macOS. Exit 0, or 2 when the directory is
not such a run.

`compare` checks a run on Linux against a whole run of the same selection on macOS: the arguments of self-mutation.sh
without --shard, --runner and --since are the same, and so are the commit of --since and the commits of the runs, or
the files of both (the same tree; `git diff` in this checkout must know both commits). For
every key in both reports it counts the pair of verdicts, and it lists each key that Linux decides and whose verdict on
macOS differs, the keys only one platform made, and the times: the wall time of each run and the machine time (the
tool's own time on macOS; with --linux-times, the runner time of the jobs on Linux). Exit 0: every key that Linux
decides and macOS made too has the same verdict on macOS; 1: some differ; 2: the results cannot be compared.

Code that only Linux compiles (`#if os(Linux)`, `#if !os(macOS)`, the `#else` of `#if os(macOS)`) gets no mutant in
that run, as on macOS. Its mutants are run apart, by the next three commands. `linux-only-keys` lists, with the tool of
a plan of scripts/self-mutation-queue.py and that plan's selection (files, or --since; no other option), the keys of the
mutants that `xcmutate list --destination 'platform=Linux'` makes where `--destination 'platform=macOS'` makes none
(compared by place and replacement), and writes them
with the plan's commit into a JSON file. `run-linux-only` runs them with self-mutation.sh, --runner swiftpm
--destination 'platform=Linux', the same selection and --only, in <dir> (nothing when there is no key). `classify-linux-only` checks that
<dir> holds that run, whole, at the plan's commit and with exactly those keys, and decides Killed, Survived and
NotReached there: no test on macOS can run code that macOS does not compile, so the tests on Linux are all the tests
that can reach it, under the same selection of suites as a run on macOS. Crash, Timeout, CompileError and the rest are
listed as not decided. No check counts these verdicts yet; a Survived among them is a gap of the tool's tests on Linux.

`times` reads, through the GitHub API (GITHUB_TOKEN), the jobs of one attempt of a workflow run: its wall time from the
start of the attempt until now and the runner time of its jobs (each from its start to its end, or until now).
"""

import argparse
import datetime
import hashlib
import json
import os
import subprocess
import sys
import urllib.error
import urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(HERE)
VERSION = 1
# The only verdict a run on Linux decides
DECIDED = ("Killed",)
# Why each other verdict on Linux is left to the run on macOS
REASONS = {
    "Survived": "every test that runs on Linux passed; a test that runs only on macOS may detect it",
    "NotReached": "no test that runs on Linux reached it; a test that runs only on macOS may",
    "Crash": "how a test process ends depends on the platform",
    "Timeout": "the time a test takes depends on the platform and the runner",
    "CompileError": "the mutant did not compile with the Linux toolchain",
}
# Accepted, Ignored and the rest. A mutant that could not be run fails its part (exit 7), which is run again
OTHER_REASON = "no verdict that a run on Linux decides"


class Refused(Exception):
    pass


def read_json(path):
    try:
        with open(path) as file:
            return json.load(file)
    except (OSError, ValueError):
        return None


def write_json(path, data):
    with open(path + ".tmp", "w") as file:
        json.dump(data, file, indent=2)
        file.write("\n")
    os.replace(path + ".tmp", path)


def runner_of(arguments):
    runner, previous = "xcodebuild", None
    for word in arguments:
        if word.startswith("--runner="):
            runner = word[len("--runner="):]
        elif previous == "--runner":
            runner = word
        previous = word
    return runner


def selection_of(arguments):
    """self-mutation.sh's arguments without --shard, --runner and --since: the mutants that a run selects. The commit
    of --since is compared as selection.json's sinceCommit, which holds it whatever name it was given by (the workflow
    gives the parts a full SHA)."""
    out, skip = [], False
    for word in arguments:
        if skip:
            skip = False
        elif word in ("--shard", "--runner", "--since"):
            skip = True
        elif not word.startswith(("--shard=", "--runner=", "--since=")):
            out.append(word)
    return out


def whole_run(directory, runner, statuses=(0,)):
    """(selection.json, report.json) of a whole run with this runner that ended with one of `statuses`, or Refused."""
    record = read_json(os.path.join(directory, "selection.json"))
    report = read_json(os.path.join(directory, "report.json"))
    if not isinstance(record, dict) or not isinstance(record.get("arguments"), list):
        raise Refused(f"no readable {directory}/selection.json")
    if not isinstance(report, dict) or not isinstance(report.get("results"), list):
        raise Refused(f"no readable report with results in {directory}/report.json")
    if runner_of(record["arguments"]) != runner:
        raise Refused(f"{directory} holds a run with {runner_of(record['arguments'])}, not with {runner}")
    if record.get("exitStatus") not in statuses:
        raise Refused(f"the run in {directory} ended with exit {record.get('exitStatus')}")
    short = [what for what, flag in (("interrupted", report.get("interrupted")),
                                     ("stopped at its time limit", report.get("timeLimitReached")),
                                     ("stopped when the gate was decided", report.get("gateDecidedEarly")),
                                     ("a sample", report.get("sampling")),
                                     ("one shard", report.get("shard")),
                                     ("keys left to run", report.get("pendingKeys")),
                                     ("stopped in its last check", report.get("stoppedCheck")),
                                     ("its last check not repeated after --resume", report.get("checksNotRepeated"))) if flag]
    if short:
        raise Refused(f"the run in {directory} is not whole: {', '.join(short)}")
    # A file that the tool could not mutate has no keys, so the keys left to macOS would not be the rest of the selection
    if report.get("skippedFiles"):
        raise Refused(f"the run in {directory} did not mutate {', '.join(sorted(report['skippedFiles']))}: run them on macOS")
    commit = report.get("commit") if isinstance(report.get("commit"), dict) else {}
    made_at = commit.get("sha")
    if made_at != record.get("head"):
        raise Refused(f"{directory}/report.json was made at {made_at}, not at {record.get('head')}")
    # The commit stands for the sources only on a clean tree, with the tool built from it (a record older than the
    # field builtFromHead does not say)
    if commit.get("dirty") or commit.get("configChanged"):
        raise Refused(f"the run in {directory} was made on a tree with uncommitted changes (sources or config)")
    if record.get("builtFromHead") is False:
        raise Refused(f"the run in {directory} used a tool not built from its commit (XCMUTATE_BIN)")
    # Nothing to refuse, and nothing that shows the build either: `compare` says so
    return record, report


def verdicts(report):
    """{key: result} of a report; Refused when a key is missing or given twice."""
    found = {}
    for result in report["results"]:
        key = ((result or {}).get("mutant") or {}).get("key") if isinstance(result, dict) else None
        if not isinstance(key, str):
            raise Refused("a result has no key")
        if key in found:
            raise Refused(f"the key {key} is given twice")
        found[key] = result
    return found


def place(result):
    mutant = result.get("mutant") or {}
    return mutant.get("file"), (mutant.get("start") or {}).get("line")


# --- classify --------------------------------------------------------------------------------------------------------

def platform_of(report):
    """The platform for which the run evaluated `#if` (its report's `generator`), or None for a report without it."""
    for entry in report.get("generator") or []:
        if isinstance(entry, str) and entry.startswith("platform "):
            return entry[len("platform "):]
    return None


def classify(directory):
    record, report = whole_run(directory, "swiftpm")
    platform = platform_of(report)
    if platform not in (None, "macOS"):
        # Its keys would not be those of a run on macOS, and --only of the keys left would miss mutants
        raise Refused(f"the run in {directory} made its mutants for the platform {platform}, not for macOS")
    results = verdicts(report)
    decided, left = [], []
    counts = {}
    for key in sorted(results):
        status = results[key].get("status")
        counts[status] = counts.get(status, 0) + 1
        if status in DECIDED:
            decided.append(key)
        else:
            file, line = place(results[key])
            left.append(dict(key=key, file=file, line=line, linux=status, reason=REASONS.get(status, OTHER_REASON)))
    inactive = [dict(file=entry.get("file"), line=(entry.get("start") or {}).get("line"),
                     operator=entry.get("operator"), declaration=entry.get("enclosingDecl"))
                for entry in report.get("ignored") or []
                if isinstance(entry, dict) and entry.get("reason") == "inactive-if-config"]
    return dict(version=VERSION, directory=os.path.abspath(directory), head=record.get("head"), platform=platform,
                sinceCommit=record.get("sinceCommit"), arguments=record["arguments"],
                selection=selection_of(record["arguments"]), counts=counts, decided=decided, leftToMacOS=left,
                inactiveOnMacOS=inactive)


def print_classification(result):
    total = len(result["decided"]) + len(result["leftToMacOS"])
    print(f"Self-mutation on Linux at {str(result['head'])[:12]}: {' '.join(result['selection'])}")
    print(f"- {total} mutants: " + ", ".join(f"{count} {status}" for status, count in sorted(result["counts"].items())))
    print(f"- decided on Linux: {len(result['decided'])} (Killed)")
    print(f"- not examined on Linux, left to the run on macOS: {len(result['leftToMacOS'])}")
    by_verdict = {}
    for entry in result["leftToMacOS"]:
        by_verdict.setdefault(entry["linux"], []).append(entry)
    for status, entries in sorted(by_verdict.items(), key=lambda item: str(item[0])):
        print(f"  - {len(entries)} {status} on Linux: {entries[0]['reason']}")
    if result["platform"] == "macOS":
        print("- `#if` evaluated for macOS: the mutants are those of a run on macOS, and the keys left are the rest of"
              " the selection")
    else:
        print("- the report does not say for which platform `#if` was evaluated (a tool older than that record): the"
              " keys left are not shown to be the rest of the selection; compare a run on macOS with `compare`")
    if result["inactiveOnMacOS"]:
        files = sorted({str(entry["file"]) for entry in result["inactiveOnMacOS"]})
        print(f"- {len(result['inactiveOnMacOS'])} candidates in branches of `#if` that macOS does not compile, in"
              f" {len(files)} file(s), got no mutant here, as in a run on macOS; the run of code that only Linux"
              " compiles (`run-linux-only`) makes and decides those that Linux compiles")


# --- compare ---------------------------------------------------------------------------------------------------------

def git(*arguments):
    return subprocess.run(["git", "-C", REPO, *arguments], capture_output=True, text=True)


def same_inputs(first, second):
    """Whether two commits hold the same files. The tests read more than the code and the tests (fixtures, the
    documents, action.yml, the accepted mutants, the options of self-mutation.sh), so the whole tree is compared."""
    if first == second:
        return True
    if not first or not second:
        return False
    done = git("diff", "--quiet", first, second)
    if done.returncode > 1:
        raise Refused(f"git diff cannot compare {first} and {second} here: {done.stderr.strip()}")
    return done.returncode == 0


def seconds_between(start, end):
    try:
        parse = lambda text: datetime.datetime.strptime(text, "%Y-%m-%dT%H:%M:%SZ")
        return (parse(end) - parse(start)).total_seconds()
    except (TypeError, ValueError):
        return None


def compare(mac_directory, linux_directory, linux_times=None):
    mac_record, mac_report = whole_run(mac_directory, "xcodebuild")
    linux = classify(linux_directory)
    linux_report = read_json(os.path.join(linux_directory, "report.json"))
    if selection_of(mac_record["arguments"]) != linux["selection"]:
        raise Refused(f"the runs are of different selections: {' '.join(selection_of(mac_record['arguments']))!r} and"
                      f" {' '.join(linux['selection'])!r}")
    if not same_inputs(mac_record.get("head"), linux["head"]):
        raise Refused(f"the runs were made at {mac_record.get('head')} and {linux['head']}, whose files differ")
    if mac_record.get("sinceCommit") != linux["sinceCommit"]:
        raise Refused(f"the runs compared with different commits (--since): {mac_record.get('sinceCommit')} and"
                      f" {linux['sinceCommit']}")
    mac, on_linux = verdicts(mac_report), verdicts(linux_report)
    pairs = {}
    for key in sorted(set(mac) & set(on_linux)):
        pair = f"{mac[key].get('status')} / {on_linux[key].get('status')}"
        pairs[pair] = pairs.get(pair, 0) + 1
    decided = set(linux["decided"])
    # Keys that only Linux made (code that macOS does not compile) are not decided on both and are listed apart
    differ = [dict(key=key, macOS=mac[key].get("status"), linux=on_linux[key].get("status"))
              for key in sorted(decided & set(mac)) if mac[key].get("status") != on_linux[key].get("status")]
    left = {entry["key"] for entry in linux["leftToMacOS"]}
    agree_left = sum(1 for key in left if key in mac and mac[key].get("status") == on_linux[key].get("status"))
    mac_durations = mac_report.get("durations") or {}
    times = dict(macOS=dict(wallSeconds=seconds_between(mac_record.get("startedAt"), mac_record.get("finishedAt"))
                            if not mac_record.get("mergedParts")
                            else None,
                            toolSeconds=mac_durations.get("totalSeconds"),
                            parts=mac_record.get("mergedParts") or 1),
                 linux=read_json(linux_times) if linux_times else None)
    # The two runs make the same keys (the premise of classify's keys left to macOS): agreement claimed on another set
    # of keys, or on none, would be a verdict without its evidence
    same_keys = set(mac) == set(on_linux)
    return dict(version=VERSION, equal=not differ and same_keys, sameKeys=same_keys, macOS=os.path.abspath(mac_directory),
                # True: the record of the run on macOS says that the tool was built from its commit; None: it does not
                # say (a record older than the field), which nothing here can check
                macOSBuiltFromHead=mac_record.get("builtFromHead"),
                linux=os.path.abspath(linux_directory), heads=dict(macOS=mac_record.get("head"), linux=linux["head"]),
                selection=linux["selection"], keys=dict(macOS=len(mac), linux=len(on_linux),
                                                        both=len(set(mac) & set(on_linux))),
                pairs=pairs, decidedOnLinux=len(decided), decidedOnBoth=len(decided & set(mac)), decidedDiffer=differ,
                leftToMacOS=dict(count=len(left), sameVerdict=agree_left),
                onlyMacOS=sorted(set(mac) - set(on_linux)), onlyLinux=sorted(set(on_linux) - set(mac)), times=times)


def minutes(seconds):
    return "?" if seconds is None else f"{seconds / 60:.1f} min"


def print_comparison(result):
    print(f"macOS {result['macOS']} at {str(result['heads']['macOS'])[:12]}: {result['keys']['macOS']} keys")
    print(f"Linux {result['linux']} at {str(result['heads']['linux'])[:12]}: {result['keys']['linux']} keys")
    print(f"selection: {' '.join(result['selection'])}; keys in both: {result['keys']['both']}")
    if result["macOSBuiltFromHead"] is not True:
        print("note: the record of the run on macOS does not say that the tool was built from its commit")
    print("verdicts (macOS / Linux) of the keys in both:")
    for pair, count in sorted(result["pairs"].items(), key=lambda item: -item[1]):
        print(f"  {count:5d}  {pair}")
    print(f"decided on Linux: {result['decidedOnLinux']}; of the {result['decidedOnBoth']} that macOS made too,"
          f" {len(result['decidedDiffer'])} with another verdict on macOS")
    for entry in result["decidedDiffer"][:20]:
        print(f"  differs: {entry['key']}: macOS {entry['macOS']}, Linux {entry['linux']}")
    left = result["leftToMacOS"]
    print(f"left to macOS: {left['count']} (the same verdict on both for {left['sameVerdict']} of them)")
    for label in ("onlyMacOS", "onlyLinux"):
        keys = result[label]
        print(f"{'only on macOS' if label == 'onlyMacOS' else 'only on Linux'}: {len(keys)} key(s)")
        for key in keys[:10]:
            print(f"  {key}")
    if not result["sameKeys"]:
        print("the runs made different keys: their decisions are not shown to agree")
    times = result["times"]
    print(f"times: macOS wall {minutes(times['macOS']['wallSeconds'])}, tool {minutes(times['macOS']['toolSeconds'])}"
          f" ({times['macOS']['parts']} part(s))")
    if times["linux"]:
        print(f"       Linux wall {minutes(times['linux'].get('wallSeconds'))}, runner"
              f" {minutes(times['linux'].get('runnerSeconds'))} ({len(times['linux'].get('jobs') or [])} jobs)")


# --- code that only Linux compiles -----------------------------------------------------------------------------------

# The verdicts that a run on Linux decides for code that only Linux compiles, and why the others are not decided
DECIDED_LINUX_ONLY = ("Killed", "Survived", "NotReached")
LINUX_ONLY_REASONS = {
    "Crash": "a test process ended without a result; read the run's log",
    "Timeout": "the tests did not end in time; the time a test takes depends on the runner",
    "CompileError": "the mutant did not compile",
    "RunnerError": "the mutant could not be run; run the job again",
    "NotActivated": "the mutant's switch was not seen to be on; run the job again",
}
# Exit 7 of a run without a gate: mutants that could not be run (RunnerError, NotActivated), listed as not decided
UNJUDGED_EXIT = 7
UNJUDGED = ("RunnerError", "NotActivated")


def selection_words(arguments):
    """(the files, the ref of --since) of a plan's arguments, or Refused for any other option: `xcmutate list` takes
    only those, and other options of `run` (operators, a config file) could make other mutants than the run's."""
    files, since, position = [], None, 0
    while position < len(arguments):
        word = arguments[position]
        if word in ("--runner", "--since"):
            if position + 1 >= len(arguments):
                raise Refused(f"the selection ends with {word} and no value")
            if word == "--since":
                since = arguments[position + 1]
            position += 2
            continue
        if word.startswith("--since="):
            since = word[len("--since="):]
        elif word.startswith("-") and not word.startswith("--runner="):
            raise Refused(f"the selection holds {word}: only files and --since are listed for code that only Linux"
                          " compiles")
        elif not word.startswith("--runner="):
            files.append(word)
        position += 1
    return files, since


def position(entry):
    """Where a mutant is, and what it writes. The listings are compared by these and not by key: a key that both make
    would be one that names two branches, which the summary then shows (`sameKeyAsMacOS`)."""
    start = entry.get("start") or {}
    return (entry.get("file"), start.get("line"), start.get("column"), entry.get("operator"), entry.get("replacement"))


def listed(tool, platform, files, since):
    """The mutants of `xcmutate list --destination 'platform=<platform>'` for the selection, and the candidates that it
    leaves out."""
    command = [tool, "list", "--format", "json", "--destination", f"platform={platform}"]
    command += (["--since", since] if since else []) + ["--"] + files
    done = subprocess.run(command, cwd=REPO, capture_output=True, text=True)
    if done.returncode != 0:
        raise Refused(f"xcmutate list for {platform} ended with exit {done.returncode}: {done.stderr.strip()[-500:]}")
    try:
        result = json.loads(done.stdout)
    except ValueError:
        raise Refused(f"xcmutate list for {platform} printed no JSON")
    mutants = []
    ignored = []
    for entry in result.get("files") or []:
        if entry.get("skippedReason"):
            # A file that could not be read for one platform cannot be compared
            raise Refused(f"xcmutate list skipped {entry.get('file')} ({entry.get('skippedReason')})")
        mutants += entry.get("mutants") or []
        ignored += entry.get("ignored") or []
    keys = [mutant.get("key") for mutant in mutants]
    if len(set(keys)) != len(keys):
        raise Refused(f"xcmutate list for {platform} gave a key twice")
    return mutants, ignored


def digest(path):
    """The SHA-256 of a file, as scripts/self-mutation-queue.py records the plan's tool (toolDigest)."""
    hasher = hashlib.sha256()
    with open(path, "rb") as file:
        for block in iter(lambda: file.read(1 << 20), b""):
            hasher.update(block)
    return hasher.hexdigest()


def check_tool(plan):
    """Refused unless the tool is the one that the plan built (its toolDigest), as a part of the plan is."""
    if not plan.get("toolDigest") or not os.path.exists(plan["tool"]) or digest(plan["tool"]) != plan["toolDigest"]:
        raise Refused(f"{plan['tool']} is not the tool that the plan built (toolDigest)")


def linux_only_keys(queue):
    plan = read_json(os.path.join(queue, "plan.json"))
    if not isinstance(plan, dict) or not isinstance(plan.get("arguments"), list) or not plan.get("tool"):
        raise Refused(f"no readable plan in {queue}/plan.json")
    head = git("rev-parse", "HEAD").stdout.strip()
    if head != plan.get("head"):
        raise Refused(f"the checkout is at {head}, not at the plan's commit {plan.get('head')}")
    check_tool(plan)
    result = dict(version=VERSION, head=plan["head"], tool=plan["tool"], toolDigest=plan["toolDigest"],
                  builtFrom=plan.get("builtFrom"),
                  arguments=plan["arguments"], selection=[], keys=[], sameKeyAsMacOS=[], notCompared=[], onlyMacOS=None,
                  notListed=None)
    try:
        files, since = selection_words(plan["arguments"])
        linux, _ = listed(plan["tool"], "Linux", files, since)
        mac, mac_ignored = listed(plan["tool"], "macOS", files, since)
    except Refused as refusal:
        # The run of the parts goes on; the summary says why this code was not run
        result["notListed"] = str(refusal)
        return result
    # Linux's mutants where macOS makes none: the same sources give the mutants of code that both compile at the same
    # places, and a selection by changed lines keeps or drops a mutant alike for both platforms. (The candidates that a
    # listing leaves out are not compared: --since keeps those by their first line, and mutants by any line.) Under
    # `#if` evaluated for Linux, each key names one of these
    # Only where macOS leaves the candidate out as a branch of `#if` that it does not compile: a mutant that macOS leaves
    # out for another reason (the switches of one expression, which `#if` inside a closure changes) is in code that
    # macOS compiles and its tests may run, so Linux alone does not decide it. A Linux mutant with neither at its place
    # (--since keeps a left-out candidate by its first line only) is not run either: `notCompared`
    mac_places = {position(mutant) for mutant in mac}
    mac_inactive = {position(entry) for entry in mac_ignored if entry.get("reason") == "inactive-if-config"}
    linux_places = {position(mutant) for mutant in linux}
    only_linux = [mutant for mutant in linux if position(mutant) not in mac_places and position(mutant) in mac_inactive]
    not_compared = [mutant for mutant in linux if position(mutant) not in mac_places and position(mutant) not in mac_inactive]
    mac_keys = {mutant["key"] for mutant in mac}
    # The run takes the same selection with --only: the limits that the tool applies after it (the switches of one
    # expression) and the files that declare operators are then those of the listing
    result.update(selection=(["--since", since] if since else []) + files,
                  keys=sorted(mutant["key"] for mutant in only_linux),
                  sameKeyAsMacOS=sorted(mutant["key"] for mutant in only_linux if mutant["key"] in mac_keys),
                  notCompared=sorted(mutant["key"] for mutant in not_compared),
                  onlyMacOS=sum(1 for mutant in mac if position(mutant) not in linux_places))
    return result


def read_linux_only_plan(path):
    plan = read_json(path)
    if (not isinstance(plan, dict) or not isinstance(plan.get("keys"), list) or not plan.get("head")
            or not isinstance(plan.get("selection", []), list)):
        raise Refused(f"no readable list of the keys of code that only Linux compiles in {path}")
    return plan


def linux_only_arguments(plan):
    """The arguments of self-mutation.sh for the keys of code that only Linux compiles: the listing's selection, and
    --only each key."""
    arguments = ["--runner", "swiftpm", "--destination", "platform=Linux"] + list(plan.get("selection") or [])
    for key in plan["keys"]:
        arguments += ["--only", key]
    return arguments


def run_linux_only(plan_path, directory):
    """Runs the keys with self-mutation.sh in `directory`; its exit status, or 0 when there is no key."""
    plan = read_linux_only_plan(plan_path)
    if not plan["keys"]:
        print("self-mutation-linux: no mutant in code that only Linux compiles; nothing to run")
        return 0
    # The run records the tool as built from the plan's commit: it must be the plan's build
    check_tool(plan)
    environment = dict(os.environ, SELF_MUTATION_OUT=os.path.abspath(directory), XCMUTATE_BIN=plan["tool"])
    environment.pop("SELF_MUTATION_BUILT_FROM", None)
    if plan.get("builtFrom"):
        environment["SELF_MUTATION_BUILT_FROM"] = plan["builtFrom"]
    return subprocess.run([os.path.join(HERE, "self-mutation.sh")] + linux_only_arguments(plan), cwd=REPO,
                          env=environment).returncode


def classify_linux_only(plan_path, directory):
    plan = read_linux_only_plan(plan_path)
    result = dict(version=VERSION, head=plan["head"], planned=len(plan["keys"]), onlyMacOS=plan.get("onlyMacOS"),
                  notListed=plan.get("notListed"), sameKeyAsMacOS=plan.get("sameKeyAsMacOS") or [],
                  notCompared=plan.get("notCompared") or [], decided={},
                  notDecided=[])
    if not plan["keys"]:
        return result
    record, report = whole_run(directory, "swiftpm", statuses=(0, UNJUDGED_EXIT))
    if platform_of(report) != "Linux":
        raise Refused(f"the run in {directory} made its mutants for the platform {platform_of(report)}, not for Linux")
    if record.get("head") != plan["head"]:
        raise Refused(f"the run in {directory} was made at {record.get('head')}, and the keys at {plan['head']}")
    # Survived and NotReached rest on every test that the run keeps: no other option than those of run-linux-only
    if record.get("arguments") != linux_only_arguments(plan):
        raise Refused(f"the run in {directory} was given other arguments than run-linux-only gives:"
                      f" {' '.join(map(str, record.get('arguments') or []))[:300]}")
    results = verdicts(report)
    if set(results) != set(plan["keys"]):
        missing, other = sorted(set(plan["keys"]) - set(results)), sorted(set(results) - set(plan["keys"]))
        raise Refused(f"the run in {directory} has results for other keys than those listed ({len(missing)} missing,"
                      f" {len(other)} not listed; first: {(missing + other)[0]})")
    if record.get("exitStatus") == UNJUDGED_EXIT and not any(result.get("status") in UNJUDGED for result in results.values()):
        # Exit 7 for another reason than a mutant that could not be run
        raise Refused(f"the run in {directory} ended with exit 7 and no mutant that could not be run")
    for key in sorted(results):
        status = results[key].get("status")
        file, line = place(results[key])
        if status in DECIDED_LINUX_ONLY:
            result["decided"].setdefault(status, []).append(dict(key=key, file=file, line=line))
        else:
            result["notDecided"].append(dict(key=key, file=file, line=line, linux=status,
                                             reason=LINUX_ONLY_REASONS.get(status, "no verdict that a run decides")))
    return result


def print_linux_only(result):
    if result.get("notListed"):
        print(f"Code that only Linux compiles, at {str(result['head'])[:12]}: not run, {result['notListed']}")
        return
    print(f"Code that only Linux compiles, at {str(result['head'])[:12]}: {result['planned']} mutants"
          f" (and {result['onlyMacOS']} in code that only macOS compiles, left to macOS)")
    if result.get("notCompared"):
        print(f"  not run: {len(result['notCompared'])} mutant(s) that only the Linux listing makes, at places where the"
              " macOS listing has no branch of #if that macOS does not compile (another reason, or a line that --since"
              " did not select); not decided")
        for key in result["notCompared"]:
            print(f"    {key}")
    if not result["planned"]:
        return
    for status in DECIDED_LINUX_ONLY:
        entries = result["decided"].get(status, [])
        print(f"- {len(entries)} {status}, decided on Linux")
        if status != "Killed":
            for entry in entries:
                print(f"  - {entry['file']}:{entry['line']}  {entry['key']}")
    for entry in result["notDecided"]:
        print(f"- not decided: {entry['linux']} at {entry['file']}:{entry['line']} ({entry['reason']})  {entry['key']}")
    if result["sameKeyAsMacOS"]:
        print(f"- {len(result['sameKeyAsMacOS'])} of them have the key of a mutant in macOS's branch, which should not"
              " happen (please report it): the verdict here is that of Linux's branch")


# --- times -----------------------------------------------------------------------------------------------------------

def api(path):
    """GET of the GitHub API. A token without `actions: read` (a workflow that calls this one may not grant it) is
    refused; the jobs of a public repository's runs are read without the token then."""
    headers = {"Accept": "application/vnd.github+json", "X-GitHub-Api-Version": "2022-11-28",
               "User-Agent": "xcmutate-self-mutation-linux"}
    token = os.environ.get("GITHUB_TOKEN", "")
    for authorization in ([{"Authorization": "Bearer " + token}] if token else []) + [{}]:
        try:
            request = urllib.request.Request("https://api.github.com" + path, headers={**headers, **authorization})
            with urllib.request.urlopen(request, timeout=60) as response:
                return json.load(response)
        except urllib.error.HTTPError as error:
            if not authorization or error.code not in (401, 403):
                raise


def parse_time(text):
    return datetime.datetime.strptime(text, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=datetime.timezone.utc)


def times(repository, run, attempt, prefix=None):
    """The wall and runner time of an attempt. With `prefix`, only the jobs named `<prefix> …` (after the `<calling
    job> / ` that a workflow called by another gets), from the first of them to start: a caller's run holds its own
    jobs, and a run that calls the workflow twice holds those of both calls."""
    now = datetime.datetime.now(datetime.timezone.utc)
    started = parse_time(api(f"/repos/{repository}/actions/runs/{run}/attempts/{attempt}")["run_started_at"])
    jobs, page = [], 1
    while True:
        listed = api(f"/repos/{repository}/actions/runs/{run}/attempts/{attempt}/jobs?per_page=100&page={page}")
        jobs.extend(listed.get("jobs") or [])
        if len(jobs) >= listed.get("total_count", 0) or not listed.get("jobs"):
            break
        page += 1
    out, first = [], None
    for job in jobs:
        if not job.get("started_at"):
            continue
        if prefix is not None and not (job.get("name") or "").split(" / ")[-1].startswith(prefix + " "):
            continue
        first = min(first or parse_time(job["started_at"]), parse_time(job["started_at"]))
        end = parse_time(job["completed_at"]) if job.get("completed_at") else now
        out.append(dict(name=job.get("name"), conclusion=job.get("conclusion"),
                        seconds=max(0.0, (end - parse_time(job["started_at"])).total_seconds())))
    return dict(version=VERSION, repository=repository, run=run, attempt=attempt,
                jobsNamed=prefix, wallSeconds=(now - (first or now if prefix is not None else started)).total_seconds(),
                runnerSeconds=sum(job["seconds"] for job in out), jobs=out)


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    commands = parser.add_subparsers(dest="command", required=True)
    one = commands.add_parser("classify", help="what a run on Linux decides and what it leaves to macOS")
    one.add_argument("directory")
    one.add_argument("--json")
    one.add_argument("--keys", help="write the keys left to macOS here, one per line")
    two = commands.add_parser("compare", help="a run on Linux against a run of the same selection on macOS")
    two.add_argument("mac")
    two.add_argument("linux")
    two.add_argument("--linux-times", help="the JSON file of `times` for the run on Linux")
    two.add_argument("--json")
    keys = commands.add_parser("linux-only-keys", help="the keys of code that only Linux compiles, in a plan's selection")
    keys.add_argument("queue")
    keys.add_argument("--json", required=True)
    running = commands.add_parser("run-linux-only", help="run the keys of linux-only-keys with self-mutation.sh")
    running.add_argument("plan")
    running.add_argument("directory")
    decided = commands.add_parser("classify-linux-only", help="what that run decides")
    decided.add_argument("plan")
    decided.add_argument("directory")
    decided.add_argument("--json")
    timed = commands.add_parser("times", help="the wall and runner time of a workflow run's attempt")
    timed.add_argument("--repository", required=True)
    timed.add_argument("--run", required=True, type=int)
    timed.add_argument("--attempt", type=int, default=1)
    timed.add_argument("--jobs", help="only the jobs whose names start with this and a space (the workflow's input name)")
    timed.add_argument("--json", required=True)
    options = parser.parse_args()
    try:
        if options.command == "times":
            result = times(options.repository, options.run, options.attempt, options.jobs)
            write_json(options.json, result)
            print(f"wall {minutes(result['wallSeconds'])}, runner {minutes(result['runnerSeconds'])}"
                  f" in {len(result['jobs'])} jobs")
            return 0
        if options.command == "linux-only-keys":
            result = linux_only_keys(options.queue)
            write_json(options.json, result)
            print(f"code that only Linux compiles: not listed, {result['notListed']}" if result["notListed"] else
                  f"code that only Linux compiles: {len(result['keys'])} mutants; only macOS: {result['onlyMacOS']}"
                  f"; not compared: {len(result['notCompared'])}")
            return 0
        if options.command == "run-linux-only":
            return run_linux_only(options.plan, options.directory)
        if options.command == "classify-linux-only":
            result = classify_linux_only(options.plan, options.directory)
            print_linux_only(result)
        elif options.command == "classify":
            result = classify(options.directory)
            print_classification(result)
            if options.keys:
                with open(options.keys, "w") as file:
                    file.writelines(entry["key"] + "\n" for entry in result["leftToMacOS"])
        else:
            result = compare(options.mac, options.linux, options.linux_times)
            print_comparison(result)
        if options.json:
            write_json(options.json, result)
        return 0 if result.get("equal", True) else 1
    except Refused as refusal:
        print(f"self-mutation-linux: {refusal}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())
