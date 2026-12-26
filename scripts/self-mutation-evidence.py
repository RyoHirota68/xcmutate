#!/usr/bin/python3
"""Compares two self-mutation results and validates the merged result of scripts/self-mutation-queue.py.

    scripts/self-mutation-evidence.py compare <reference dir> <other dir> [--json FILE]
    scripts/self-mutation-evidence.py validate <queue>/merged [--candidate <sha>] [--base <ref or sha>] [--json FILE]

Each directory holds selection.json (scripts/self-mutation-record.py) and report.json (`xcmutate run` or `xcmutate
merge`): a directory of scripts/self-mutation.sh, or <queue>/merged.

`compare` checks that two results of the same selection agree: the stable keys (each once in each report) and the
verdict of each key, the keys not run (`pendingKeys`), the files not mutated (`skippedFiles`), how complete each run
is (cut short, a time limit, a sample, a shard) and the judgement of `scripts/run-checks.py --judge-self-mutation`.
It lists the keys missing from the other result, the extra ones, those given twice and those whose verdict changed.
Times and the order of the results do not count. It refuses (exit 2) two results made at different commits, compared
with different commits (--since), or of different selections (the arguments of self-mutation.sh without --shard, and
the number of mutants split when one is a shard). Exit 0: they agree, 1: they differ.

`validate` checks, reading only, that <queue>/merged is the merge of every part of the queue's plan: the manifest that
`merge` writes (manifest.json, below) is there and of this version, it names the plan whose plan.json is beside it,
each part 1 … n once, with the plan's arguments and --shard k/n, and the files of the parts and of the merged result
are those that were merged (their SHA-256). Every part is a whole run of its share at the plan's commit (exit 0, not
cut short, not a sample, no key left to run), the parts split the same mutants, and the union of their results is the
merged report's, key by key and verdict by verdict. With --candidate and --base it also checks what the release
takes: the plan made at the candidate on a clean checkout with the tool built from it, each part's record showing
that tool and its report no uncommitted change, and the plan given exactly `--since <base>` (no files, filters or
other options). It never runs a program that
the files name. Exit 0: valid, 1: the problems are listed.

manifest.json (version 1), written by `scripts/self-mutation-queue.py merge` after `xcmutate merge` succeeded:
`plan` (the SHA-256 of plan.json and its fields), `parts` (for each part: its index, its arguments, its exit status and
the SHA-256 of its selection.json and report.json), `merged` (the SHA-256 of merged/report.json and
merged/selection.json) and `createdAt`. Paths are relative to the queue's directory.
"""

import argparse
import hashlib
import importlib.machinery
import importlib.util
import json
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
MANIFEST = "manifest.json"
MANIFEST_VERSION = 1
# tree_digest of scripts/self-mutation-queue.py for a checkout without uncommitted changes: SHA-256 of nothing
CLEAN_TREE = hashlib.sha256(b"").hexdigest()


def load(name):
    path, module_name = os.path.join(HERE, name + ".py"), name.replace("-", "_")
    spec = importlib.util.spec_from_file_location(module_name, path,
                                                  loader=importlib.machinery.SourceFileLoader(module_name, path))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def read_json(path):
    try:
        with open(path) as file:
            return json.load(file)
    except (OSError, ValueError):
        return None


def file_digest(path):
    try:
        hasher = hashlib.sha256()
        with open(path, "rb") as file:
            for block in iter(lambda: file.read(1 << 20), b""):
                hasher.update(block)
        return hasher.hexdigest()
    except OSError:
        return None


def without_shard(arguments):
    """self-mutation.sh's arguments without --shard k/n: the selection that a shard is a part of."""
    out, skip = [], False
    for word in arguments or []:
        if skip:
            skip = False
        elif word == "--shard":
            skip = True
        elif not word.startswith("--shard="):
            out.append(word)
    return out


def verdicts(report):
    """({key: verdict}, [keys given more than once]) of a report's results."""
    found, repeated = {}, []
    for result in (report or {}).get("results") or []:
        key = ((result or {}).get("mutant") or {}).get("key") if isinstance(result, dict) else None
        if key in found:
            repeated.append(key)
        found[key] = result.get("status") if isinstance(result, dict) else None
    return found, sorted(set(map(str, repeated)))


def completeness(report):
    """What leaves a run short of its whole selection, as scripts/run-checks.py reads it."""
    report = report or {}
    return dict(interrupted=bool(report.get("interrupted")), timeLimitReached=bool(report.get("timeLimitReached")),
                gateDecidedEarly=bool(report.get("gateDecidedEarly")), sampled=bool(report.get("sampling")),
                shard=bool(report.get("shard")), pending=len(report.get("pendingKeys") or []),
                stoppedCheck=bool(report.get("stoppedCheck")), checksNotRepeated=bool(report.get("checksNotRepeated")))


# --- compare ---------------------------------------------------------------------------------------------------------

class Refused(Exception):
    pass


def side(directory):
    directory = os.path.abspath(directory)
    record = read_json(os.path.join(directory, "selection.json"))
    report = read_json(os.path.join(directory, "report.json"))
    if not isinstance(record, dict):
        raise Refused(f"no readable {directory}/selection.json")
    if not isinstance(report, dict) or not isinstance(report.get("results"), list):
        raise Refused(f"no readable report with results in {directory}/report.json")
    return directory, record, report


def compare(reference_dir, other_dir):
    """The comparison of two results of one selection (a dict; `equal` says whether they agree). Raises Refused when
    they are not results of one selection at one commit."""
    reference_dir, reference, reference_report = side(reference_dir)
    other_dir, other, other_report = side(other_dir)
    for field, what in (("head", "made at"), ("sinceCommit", "compared with (--since)")):
        if reference.get(field) != other.get(field):
            raise Refused(f"the results were {what} different commits: {reference.get(field)} and {other.get(field)}")
    for name, report in ((reference_dir, reference_report), (other_dir, other_report)):
        made_at = (report.get("commit") or {}).get("sha") if isinstance(report.get("commit"), dict) else None
        if made_at != reference.get("head"):
            raise Refused(f"{name}/report.json was made at {made_at}, not at {reference.get('head')}")
    selections = without_shard(reference.get("arguments")), without_shard(other.get("arguments"))
    if selections[0] != selections[1]:
        raise Refused(f"the results are of different selections: {' '.join(selections[0])!r} and"
                      f" {' '.join(selections[1])!r}")
    candidates = {(report.get("shard") or {}).get("candidates") for report in (reference_report, other_report)
                  if isinstance(report.get("shard"), dict)}
    if len(candidates) > 1:
        raise Refused(f"the shards split different numbers of mutants: {sorted(candidates)}")
    run_checks = load("run-checks")
    expected, repeated_expected = verdicts(reference_report)
    found, repeated_found = verdicts(other_report)
    missing = sorted(set(expected) - set(found), key=str)
    extra = sorted(set(found) - set(expected), key=str)
    changed = [dict(key=key, reference=expected[key], other=found[key])
               for key in sorted(set(expected) & set(found), key=str) if expected[key] != found[key]]
    pending = sorted(reference_report.get("pendingKeys") or []), sorted(other_report.get("pendingKeys") or [])
    skipped = sorted(reference_report.get("skippedFiles") or {}), sorted(other_report.get("skippedFiles") or {})
    complete = completeness(reference_report), completeness(other_report)
    judged = [run_checks.judge_self_mutation(directory, head=reference.get("head"))
              for directory in (reference_dir, other_dir)]
    counts = run_checks.result_counts(reference_report["results"]), run_checks.result_counts(other_report["results"])
    differences = []
    if missing:
        differences.append(f"{len(missing)} key(s) of the reference missing from the other result")
    if extra:
        differences.append(f"{len(extra)} key(s) only in the other result")
    if repeated_expected or repeated_found:
        differences.append("key(s) given more than once")
    if changed:
        differences.append(f"{len(changed)} verdict(s) changed")
    if pending[0] != pending[1]:
        differences.append("the keys not run differ")
    if skipped[0] != skipped[1]:
        differences.append("the files not mutated differ")
    if complete[0] != complete[1]:
        differences.append("the runs are not equally complete")
    if judged[0][0] != judged[1][0] or counts[0] != counts[1]:
        differences.append("the judgement differs")
    return dict(equal=not differences, differences=differences, reference=reference_dir, other=other_dir,
                head=reference.get("head"), sinceCommit=reference.get("sinceCommit"), selection=selections[0],
                keys=dict(reference=len(expected), other=len(found)), missing=missing, extra=extra,
                repeated=dict(reference=repeated_expected, other=repeated_found), changed=changed,
                pending=dict(reference=pending[0], other=pending[1]),
                skippedFiles=dict(reference=skipped[0], other=skipped[1]),
                completeness=dict(reference=complete[0], other=complete[1]),
                judgement=dict(reference=dict(status=judged[0][0], line=judged[0][1]),
                               other=dict(status=judged[1][0], line=judged[1][1])))


def print_comparison(result):
    print(f"reference {result['reference']}: {result['keys']['reference']} keys;"
          f" other {result['other']}: {result['keys']['other']} keys")
    print(f"  at {str(result['head'])[:12]}, since {str(result['sinceCommit'])[:12]},"
          f" selection {' '.join(result['selection'])}")
    for label, keys in (("missing", result["missing"]), ("extra", result["extra"]),
                        ("repeated in the reference", result["repeated"]["reference"]),
                        ("repeated in the other", result["repeated"]["other"])):
        for key in keys[:20]:
            print(f"  {label}: {key}")
        if len(keys) > 20:
            print(f"  {label}: … {len(keys) - 20} more")
    for change in result["changed"][:20]:
        print(f"  changed: {change['key']}: {change['reference']} -> {change['other']}")
    for name in ("reference", "other"):
        print(f"  judgement of the {name}: {result['judgement'][name]['line']}")
    if result["equal"]:
        print("self-mutation-evidence: the results agree")
    else:
        print("self-mutation-evidence: the results differ: " + "; ".join(result["differences"]))


# --- the manifest of a merge -----------------------------------------------------------------------------------------

def plan_fields(plan):
    return {key: plan.get(key) for key in ("parts", "arguments", "head", "since", "sinceCommit", "tool", "toolDigest",
                                            "builtFrom", "treeDigest", "createdAt")}


def shard_arguments(plan, index):
    return list(plan["arguments"]) + ["--shard", f"{index}/{plan['parts']}"]


def manifest_of(queue, created_at):
    """The manifest of <queue>/merged, from the files as they are now (scripts/self-mutation-queue.py merge writes it
    right after the merge)."""
    plan = read_json(os.path.join(queue, "plan.json"))
    parts = []
    for index in range(1, plan["parts"] + 1):
        selection = read_json(os.path.join(queue, f"part-{index}", "selection.json")) or {}
        parts.append(dict(index=index, arguments=selection.get("arguments"), exitStatus=selection.get("exitStatus"),
                          selection=dict(path=f"part-{index}/selection.json",
                                         sha256=file_digest(os.path.join(queue, f"part-{index}", "selection.json"))),
                          report=dict(path=f"part-{index}/report.json",
                                      sha256=file_digest(os.path.join(queue, f"part-{index}", "report.json")))))
    return dict(version=MANIFEST_VERSION,
                plan=dict(path="plan.json", sha256=file_digest(os.path.join(queue, "plan.json")), **plan_fields(plan)),
                parts=parts,
                merged=dict(report=dict(path="merged/report.json",
                                        sha256=file_digest(os.path.join(queue, "merged", "report.json"))),
                            selection=dict(path="merged/selection.json",
                                           sha256=file_digest(os.path.join(queue, "merged", "selection.json")))),
                createdAt=created_at)


# --- validate --------------------------------------------------------------------------------------------------------

def validate(merged_dir, candidate=None, base_commit=None):
    """The problems of <queue>/merged as the merge of every part of the queue's plan (an empty list: valid). With
    `candidate` and `base_commit`, also those that keep it from standing for the release's run."""
    merged_dir = os.path.abspath(merged_dir)
    queue = os.path.dirname(merged_dir)
    manifest = read_json(os.path.join(merged_dir, MANIFEST))
    if not isinstance(manifest, dict):
        return [f"no {MANIFEST} beside the merged report (merged before it was written, or not by"
                " scripts/self-mutation-queue.py merge): merge the parts again"]
    if manifest.get("version") != MANIFEST_VERSION:
        return [f"{MANIFEST} is of version {manifest.get('version')}, not {MANIFEST_VERSION}: merge the parts again"]
    problems = []
    plan = read_json(os.path.join(queue, "plan.json"))
    listed = manifest.get("plan") if isinstance(manifest.get("plan"), dict) else {}
    if not isinstance(plan, dict) or not isinstance(plan.get("parts"), int) or plan["parts"] < 1 \
            or not isinstance(plan.get("arguments"), list):
        return [f"no readable plan.json in {queue}"]
    if file_digest(os.path.join(queue, "plan.json")) != listed.get("sha256") or \
            {key: listed.get(key) for key in plan_fields(plan)} != plan_fields(plan):
        problems.append("plan.json is not the plan that was merged")
    count = plan["parts"]
    entries = manifest.get("parts") if isinstance(manifest.get("parts"), list) else []
    indices = [entry.get("index") for entry in entries if isinstance(entry, dict)]
    if sorted(map(str, indices)) != sorted(map(str, range(1, count + 1))) or len(indices) != len(entries):
        problems.append(f"the manifest names parts {indices}, not each of 1 … {count} once")
        return problems
    selection = read_json(os.path.join(merged_dir, "selection.json"))
    report = read_json(os.path.join(merged_dir, "report.json"))
    merged = manifest.get("merged") if isinstance(manifest.get("merged"), dict) else {}
    for name in ("report", "selection"):
        if file_digest(os.path.join(merged_dir, name + ".json")) != (merged.get(name) or {}).get("sha256"):
            problems.append(f"merged/{name}.json changed after the merge")
    if not isinstance(selection, dict) or not isinstance(report, dict) or not isinstance(report.get("results"), list):
        problems.append("no readable merged/selection.json and merged/report.json")
        return problems
    if selection.get("mergedParts") != count or report.get("mergedShards") != count:
        problems.append(f"the merged result names {selection.get('mergedParts')} parts and"
                        f" {report.get('mergedShards')} shards, not the plan's {count}")
    if selection.get("arguments") != plan["arguments"] or selection.get("head") != plan["head"] \
            or selection.get("sinceCommit") != plan.get("sinceCommit"):
        problems.append("merged/selection.json records other arguments, another commit or another --since than the plan")
    # What keeps a valid merge from standing for the release's run: checked with `candidate`
    release = []
    union, pending, skipped, split = {}, [], set(), set()
    for entry in sorted(entries, key=lambda entry: entry["index"]):
        index = entry["index"]
        where = f"part {index}"
        path = os.path.join(queue, f"part-{index}")
        for name in ("selection", "report"):
            if file_digest(os.path.join(path, name + ".json")) != (entry.get(name) or {}).get("sha256"):
                problems.append(f"{where}: {name}.json changed after the merge, or is missing")
        record = read_json(os.path.join(path, "selection.json")) or {}
        part = read_json(os.path.join(path, "report.json")) or {}
        if record.get("arguments") != shard_arguments(plan, index) or entry.get("arguments") != record.get("arguments"):
            problems.append(f"{where}: given {record.get('arguments')}, not the plan's arguments with --shard {index}/{count}")
        if record.get("head") != plan["head"] or (part.get("commit") or {}).get("sha") != plan["head"]:
            problems.append(f"{where}: made at another commit than the plan's")
        if (record.get("since"), record.get("sinceCommit")) != (plan.get("since"), plan.get("sinceCommit")):
            problems.append(f"{where}: compared with another commit (--since) than the plan")
        if record.get("exitStatus") != 0 or entry.get("exitStatus") != 0:
            problems.append(f"{where}: ended with exit {record.get('exitStatus')}")
        if record.get("builtFromHead") is not True:
            release.append(f"{where}: the record does not show the tool built from the plan's commit")
        commit = part.get("commit") if isinstance(part.get("commit"), dict) else {}
        if commit.get("dirty") or commit.get("configChanged"):
            release.append(f"{where}: run on a tree with uncommitted changes (sources or config)")
        shard = part.get("shard") if isinstance(part.get("shard"), dict) else {}
        if (shard.get("index"), shard.get("count")) != (index, count):
            problems.append(f"{where}: its report is shard {shard.get('index')} of {shard.get('count')}")
        split.add((shard.get("candidates"), shard.get("candidatesDigest")))
        short = [what for what, present in completeness(part).items() if present and what != "shard"]
        if short:
            problems.append(f"{where}: not a whole run of its share ({', '.join(short)})")
        found, repeated = verdicts(part)
        for key in repeated:
            problems.append(f"{where}: {key} is given more than once")
        for key, verdict in found.items():
            if key in union:
                problems.append(f"{where}: {key} is also in another part")
            union[key] = verdict
        pending += part.get("pendingKeys") or []
        skipped |= set(part.get("skippedFiles") or {})
    if len(split) != 1:
        problems.append("the parts split different mutants (the sources, the options or the selection differ)")
    else:
        (candidates, _), = split
        if candidates != len(union) + len(pending):
            problems.append(f"the parts hold {len(union) + len(pending)} mutants, and the split was of {candidates}")
    whole, repeated = verdicts(report)
    for key in repeated:
        problems.append(f"merged: {key} is given more than once")
    if whole != union:
        missing = sorted(set(union) - set(whole), key=str)
        extra = sorted(set(whole) - set(union), key=str)
        changed = sorted((key for key in set(union) & set(whole) if union[key] != whole[key]), key=str)
        problems.append(f"the merged report is not the union of the parts' results ({len(missing)} missing,"
                        f" {len(extra)} extra, {len(changed)} with another verdict"
                        f"{': ' + str((missing + extra + changed)[0]) if missing or extra or changed else ''})")
    if sorted(pending) != sorted(report.get("pendingKeys") or []):
        problems.append("the merged report's keys not run are not those of the parts")
    if skipped != set(report.get("skippedFiles") or {}):
        problems.append("the merged report's files not mutated are not those of the parts")
    if candidate is not None:
        problems += release
        if plan["head"] != candidate:
            problems.append(f"the plan was made at {str(plan['head'])[:12]}, not at the candidate")
        if plan.get("builtFrom") != candidate or plan.get("treeDigest") != CLEAN_TREE:
            problems.append("the plan's tool was not built from the candidate on a checkout without uncommitted"
                            " changes (XCMUTATE_BIN named another build, or the tree was not clean)")
        if len(plan["arguments"]) != 2 or plan["arguments"][0] != "--since":
            problems.append(f"the plan was given {' '.join(plan['arguments'])}, not only --since <base>")
    if base_commit is not None and plan.get("sinceCommit") != base_commit:
        problems.append(f"the plan compared with {plan.get('since')} ({str(plan.get('sinceCommit'))[:12]}),"
                        " not with the base")
    return problems


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    commands = parser.add_subparsers(dest="command", required=True)
    one = commands.add_parser("compare", help="compare two results of one selection")
    one.add_argument("reference")
    one.add_argument("other")
    one.add_argument("--json", metavar="FILE", help="also write the comparison as JSON")
    two = commands.add_parser("validate", help="validate <queue>/merged against its plan and parts")
    two.add_argument("merged")
    two.add_argument("--candidate", help="the full SHA the release takes it for")
    two.add_argument("--base", help="the commit (or a tag) of the previous release; with --candidate")
    two.add_argument("--json", metavar="FILE", help="also write the result as JSON")
    options = parser.parse_args()
    if options.command == "compare":
        try:
            result = compare(options.reference, options.other)
        except Refused as refused:
            print(f"self-mutation-evidence: refused: {refused}", file=sys.stderr)
            return 2
        print_comparison(result)
        if options.json:
            with open(options.json, "w") as file:
                json.dump(result, file, indent=2, sort_keys=True)
        return 0 if result["equal"] else 1
    base = options.base
    if base is not None and len(base) != 40:
        import subprocess
        done = subprocess.run(["git", "-C", os.path.dirname(HERE), "rev-parse", "--verify", "--quiet",
                               f"{base}^{{commit}}"], capture_output=True, text=True)
        base = done.stdout.strip() or base
    problems = validate(options.merged, options.candidate, base)
    for problem in problems:
        print(f"  {problem}")
    print("self-mutation-evidence: " + ("valid" if not problems else f"{len(problems)} problem(s)"))
    if options.json:
        with open(options.json, "w") as file:
            json.dump(dict(valid=not problems, problems=problems), file, indent=2)
    return 0 if not problems else 1


if __name__ == "__main__":
    sys.exit(main())
