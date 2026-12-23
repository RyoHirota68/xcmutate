#!/usr/bin/env python3
"""Checks of the agent report (`--reporter agent`) for scripts/verify-agent-report.sh.

    check-agent-report.py pair <agent report> <JSON report> --scope <scope> [--incomplete <reason>]... [--no-gaps]
    check-agent-report.py key <agent report> --gap <notDetected|notReached> --declaration <id> --mutator <operator>
    check-agent-report.py closed <first agent report> <agent report of --only> <next agent report> --key <key>
    check-agent-report.py self-test <agent report> <JSON report> <agent report of an incomplete run> <its JSON report>
        --incomplete <reason>

`pair` reads the agent report as a consumer does (one JSON document, the whole of stdout) and compares it with the
JSON report of the same run: the same keys and statuses in `results[]`, the same counts, one gap in `scopes[].gaps[]`
for each Survived (`notDetected`) and NotReached (`notReached`) mutant and for nothing else, the scope, and whether
the run is complete. Without --incomplete the report must be complete and have no `incompleteReasons`; with it,
`complete` must be false and `incompleteReasons` must hold each reason given.

`key` prints the stable key of the one gap of a declaration and operator, as an agent takes it from the report.

`closed` checks a targeted rerun: the report of `--only <key>` has scope `only`, that one mutant Killed and no gap,
and the next full run has the key Killed and still every other gap of the first run, of the same kind.

`self-test` gives `pair` reports that were changed the way a wrong report would be (a gap dropped, a status changed,
an incomplete run that says it is complete) and fails unless `pair` rejects each of them.

Standard library only. Exit code 0 when the check passed, 1 when it failed (the reasons are printed), 2 for wrong
arguments or files that cannot be read.
"""
import argparse
import copy
import json
import sys
from collections import Counter

GAP_OF_STATUS = {"Survived": "notDetected", "NotReached": "notReached"}


def load_agent(path):
    """The agent report as a consumer reads stdout: exactly one JSON object, on one line."""
    with open(path, encoding="utf-8") as f:
        text = f.read()
    lines = [line for line in text.split("\n") if line]
    if len(lines) != 1:
        raise ValueError(f"{path}: stdout has {len(lines)} non-empty lines, not one line of JSON")
    report = json.loads(lines[0])
    if not isinstance(report, dict):
        raise ValueError(f"{path}: not a JSON object")
    return report


def load_json(path):
    with open(path, encoding="utf-8") as f:
        return json.load(f)


def gaps(agent):
    """{key: gap kind} of scopes[].gaps[]; a key listed twice is a problem of its own."""
    found = {}
    duplicates = []
    for scope in agent.get("scopes") or []:
        for gap in scope.get("gaps") or []:
            if gap.get("key") in found:
                duplicates.append(gap.get("key"))
            found[gap.get("key")] = gap.get("gap")
    return found, duplicates


def pair_problems(agent, report, scope, incomplete, no_gaps):
    problems = []
    if agent.get("scope") != scope:
        problems.append(f"agent report: scope {agent.get('scope')!r}, expected {scope!r}")
    if report.get("scope") != scope:
        problems.append(f"JSON report: scope {report.get('scope')!r}, expected {scope!r}")

    agent_results = {}
    for r in agent.get("results") or []:
        if r.get("key") in agent_results:
            problems.append(f"agent report: {r.get('key')} twice in results")
        agent_results[r.get("key")] = r.get("status")
    json_results = {r["mutant"]["key"]: r["status"] for r in report.get("results") or []}
    if not agent_results:
        problems.append("agent report: no results")
    if agent_results != json_results:
        only_agent = sorted(set(agent_results) - set(json_results))
        only_json = sorted(set(json_results) - set(agent_results))
        differ = sorted(k for k in set(agent_results) & set(json_results) if agent_results[k] != json_results[k])
        problems.append(f"results differ: only in the agent report {only_agent}, only in the JSON report {only_json},"
                        f" other status {[(k, agent_results[k], json_results[k]) for k in differ]}")

    counts = agent.get("counts") or {}
    if counts != (report.get("counts") or {}):
        problems.append(f"counts differ: agent {counts}, JSON {report.get('counts')}")
    expected_counts = Counter(agent_results.values())
    if agent.get("ignoredCount"):
        expected_counts["Ignored"] = agent["ignoredCount"]
    if dict(expected_counts) != counts:
        problems.append(f"agent report: counts {counts} are not those of its results {dict(expected_counts)}")

    found, duplicates = gaps(agent)
    if duplicates:
        problems.append(f"agent report: gaps listed twice: {duplicates}")
    expected_gaps = {k: GAP_OF_STATUS[s] for k, s in agent_results.items() if s in GAP_OF_STATUS}
    if found != expected_gaps:
        problems.append(f"gaps are not the undetected results: missing {sorted(set(expected_gaps) - set(found))},"
                        f" extra {sorted(set(found) - set(expected_gaps))},"
                        f" other kind {sorted(k for k in set(found) & set(expected_gaps) if found[k] != expected_gaps[k])}")
    if no_gaps and found:
        problems.append(f"agent report: {len(found)} gap(s), expected none")

    reasons = agent.get("incompleteReasons") or []
    if incomplete:
        if agent.get("complete") is not False:
            problems.append(f"agent report: complete is {agent.get('complete')!r} for a run that is not complete")
        missing = sorted(set(incomplete) - set(reasons))
        if missing:
            problems.append(f"agent report: incompleteReasons {reasons} lack {missing}")
    else:
        if agent.get("complete") is not True:
            problems.append(f"agent report: complete is {agent.get('complete')!r}, expected true")
        if reasons:
            problems.append(f"agent report: incompleteReasons {reasons} in a complete run")
    return problems


def report_problems(problems, what):
    if problems:
        print(f"{what}: FAILED")
        for p in problems:
            print(f"  - {p}")
        return 1
    print(f"{what}: passed")
    return 0


def command_pair(args):
    agent, report = load_agent(args.agent), load_json(args.report)
    problems = pair_problems(agent, report, args.scope, args.incomplete, args.no_gaps)
    found, _ = gaps(agent)
    kinds = Counter(found.values())
    what = (f"{args.agent}: scope {agent.get('scope')}, complete {agent.get('complete')}, "
            f"incompleteReasons {agent.get('incompleteReasons') or []}, {len(agent.get('results') or [])} results, "
            f"gaps {dict(kinds) or 'none'}")
    return report_problems(problems, what)


def command_key(args):
    agent = load_agent(args.agent)
    keys = [g["key"] for s in agent.get("scopes") or [] if s.get("id") == args.declaration
            for g in s.get("gaps") or [] if g.get("gap") == args.gap and g.get("mutator") == args.mutator]
    if len(keys) != 1:
        print(f"{len(keys)} {args.gap} gap(s) of {args.mutator} in {args.declaration}, expected one: {keys}",
              file=sys.stderr)
        return 1
    print(keys[0])
    return 0


def command_closed(args):
    first, only, after = load_agent(args.first), load_agent(args.only), load_agent(args.after)
    problems = []
    before, _ = gaps(first)
    if args.key not in before:
        problems.append(f"{args.key} is not a gap of the first run")
    only_results = [(r.get("key"), r.get("status")) for r in only.get("results") or []]
    if only.get("scope") != "only":
        problems.append(f"--only run: scope {only.get('scope')!r}, expected 'only'")
    if only_results != [(args.key, "Killed")]:
        problems.append(f"--only run: results {only_results}, expected only {args.key} Killed")
    if gaps(only)[0]:
        problems.append(f"--only run: gaps {sorted(gaps(only)[0])}, expected none")
    if only.get("complete") is not True:
        problems.append(f"--only run: complete is {only.get('complete')!r}")
    after_results = {r.get("key"): r.get("status") for r in after.get("results") or []}
    if after_results.get(args.key) != "Killed":
        problems.append(f"next full run: {args.key} is {after_results.get(args.key)!r}, expected Killed")
    remaining, _ = gaps(after)
    others = {k: v for k, v in before.items() if k != args.key}
    if not others:
        problems.append("the first run has no other gap to keep")
    lost = sorted(k for k in others if remaining.get(k) != others[k])
    if lost:
        problems.append(f"next full run: gaps of the first run that are gone or of another kind: {lost}")
    if set(after_results) != {r.get("key") for r in first.get("results") or []}:
        problems.append("next full run: other mutants than the first run (the production code changed?)")
    what = (f"targeted rerun of {' '.join(args.key.split('::')[1:3])}: "
            f"{len(others)} other gap(s) of the first run ({dict(Counter(others.values()))})")
    return report_problems(problems, what)


def command_self_test(args):
    """pair must reject each of these changes of a report that passes it."""
    agent, report = load_agent(args.agent), load_json(args.report)
    incomplete_agent, incomplete_report = load_agent(args.incomplete_agent), load_json(args.incomplete_report)
    if pair_problems(agent, report, agent.get("scope"), [], False):
        print("self-test: the complete pair does not pass as it is")
        return 1
    if pair_problems(incomplete_agent, incomplete_report, incomplete_agent.get("scope"), args.incomplete, False):
        print("self-test: the incomplete pair does not pass as it is")
        return 1

    def without_first_gap(a):
        for scope in a["scopes"]:
            if scope.get("gaps"):
                scope["gaps"].pop(0)
                return
        raise ValueError("no gap to drop")

    def status_changed(a):
        result = next(r for r in a["results"] if r["status"] == "Killed")
        result["status"] = "Survived"

    def gap_kind_changed(a):
        for scope in a["scopes"]:
            for gap in scope.get("gaps") or []:
                if gap["gap"] == "notReached":
                    gap["gap"] = "notDetected"
                    return
        raise ValueError("no notReached gap")

    def says_complete(a):
        a["complete"] = True
        a.pop("incompleteReasons", None)

    cases = [
        ("a gap dropped from scopes[]", without_first_gap, agent, report, []),
        ("a Killed mutant reported as Survived in results[] only", status_changed, agent, report, []),
        ("a notReached gap reported as notDetected", gap_kind_changed, agent, report, []),
        ("an incomplete run that says it is complete", says_complete, incomplete_agent, incomplete_report,
         args.incomplete),
    ]
    failures = 0
    for name, change, a, r, reasons in cases:
        broken = copy.deepcopy(a)
        change(broken)
        problems = pair_problems(broken, r, a.get("scope"), reasons, False)
        if problems:
            print(f"  rejected as it must be: {name} ({problems[0][:120]})")
        else:
            print(f"  NOT rejected: {name}")
            failures += 1
    return report_problems([f"{failures} broken report(s) passed"] if failures else [],
                           f"self-test: {len(cases)} broken reports")


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="command", required=True)
    p = sub.add_parser("pair")
    p.add_argument("agent")
    p.add_argument("report")
    p.add_argument("--scope", required=True)
    p.add_argument("--incomplete", action="append", default=[])
    p.add_argument("--no-gaps", action="store_true")
    p = sub.add_parser("key")
    p.add_argument("agent")
    p.add_argument("--gap", required=True, choices=["notDetected", "notReached"])
    p.add_argument("--declaration", required=True)
    p.add_argument("--mutator", required=True)
    p = sub.add_parser("closed")
    p.add_argument("first")
    p.add_argument("only")
    p.add_argument("after")
    p.add_argument("--key", required=True)
    p = sub.add_parser("self-test")
    p.add_argument("agent")
    p.add_argument("report")
    p.add_argument("incomplete_agent")
    p.add_argument("incomplete_report")
    p.add_argument("--incomplete", action="append", required=True)
    args = parser.parse_args()
    try:
        return {"pair": command_pair, "key": command_key, "closed": command_closed,
                "self-test": command_self_test}[args.command](args)
    except (OSError, ValueError, KeyError, TypeError, StopIteration) as error:
        print(f"{args.command}: cannot read the reports: {error}")
        return 2


if __name__ == "__main__":
    sys.exit(main())
