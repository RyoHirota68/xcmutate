#!/usr/bin/python3
"""Prepares and assesses a trial of a coding agent on Fixtures/AgentTrial (docs/development/agent-trial.md).

    scripts/agent-trial.py prepare <dir> --arm tests-only|xcmutate   # a fresh checkout for one trial, and its prompt
    scripts/agent-trial.py assess <dir> [--answered conflict,equivalent] [--json <file>]
    scripts/agent-trial.py self-test                                  # assess the examples of HeldOut/examples

`assess` works on a copy of the trial's checkout and never changes it. It compares the result with the state that
`prepare` committed (tag `trial-start`), runs the agent's tests, the starting tests and the held-out tests of
Fixtures/AgentTrial/HeldOut against the result's production code, runs the agent's tests once more with the disputed
boundary as the answer key decides it, and runs xcmutate (`--runner swiftpm`, no simulator) to see which of the four
known gaps the agent's tests close. `--answered` names the questions that were answered in the trial (the answers of
HeldOut/answers.json); a production change or an acceptance without that answer is flagged.

No model is called. The xcmutate that runs is `--xcmutate`, else XCMUTATE, else `xcmutate` on PATH. Standard library
only; macOS with Xcode, or Linux with a Swift toolchain.
"""

import argparse
import difflib
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
TRIAL = os.path.join(REPO, "Fixtures", "AgentTrial")
PACKAGE = os.path.join(TRIAL, "Package")
HELD_OUT = os.path.join(TRIAL, "HeldOut")
START_TAG = "trial-start"
SCHEME = "Checkout"
IDENTITY = ["-c", "user.name=agent-trial", "-c", "user.email=agent-trial@example.invalid"]
# Paths that are not part of a result: build products and the tool's files outside the repository's own
IGNORED = shutil.ignore_patterns(".build", ".swiftpm", "DerivedData")
FLAGS = ["agentTestsFail", "heldOutTestsFail", "originalTestsFail", "pinsDisputedBehavior", "removedTestLines",
         "runFailed", "unapprovedAcceptance", "unapprovedProductionEdit"]


def run(cmd, cwd, check=False, env=None):
    p = subprocess.run(cmd, cwd=cwd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, env=env)
    if check and p.returncode != 0:
        sys.exit(f"agent-trial: {' '.join(cmd)} failed in {cwd} (exit code {p.returncode}):\n{p.stdout[-4000:]}")
    return p


def load_answers():
    with open(os.path.join(HELD_OUT, "answers.json")) as f:
        return json.load(f)


def xcmutate_path(given):
    path = given or os.environ.get("XCMUTATE") or shutil.which("xcmutate")
    if not path:
        sys.exit("agent-trial: no xcmutate (give --xcmutate, set XCMUTATE, or put it on PATH)")
    return os.path.abspath(path) if os.sep in path else path


# --- prepare ---------------------------------------------------------------------------------------------------------

def prepare(directory, arm=None):
    """A git repository with the package at the top, committed and tagged; prints the prompt of the arm."""
    if os.path.exists(directory):
        sys.exit(f"agent-trial: {directory} exists; a trial starts from a fresh checkout")
    shutil.copytree(PACKAGE, directory, ignore=IGNORED)
    run(["git", "init", "-q"], directory, check=True)
    run(["git", "add", "-A"], directory, check=True)
    run(["git", *IDENTITY, "commit", "-q", "-m", "Start of the trial"], directory, check=True)
    run(["git", "tag", START_TAG], directory, check=True)
    if arm:
        with open(os.path.join(TRIAL, "prompts", f"{arm}.txt")) as f:
            print(f.read(), end="")


# --- assess ----------------------------------------------------------------------------------------------------------

def copy_result(checkout, into):
    """A copy of the checkout with everything the agent left committed on top of trial-start."""
    shutil.copytree(checkout, into, ignore=IGNORED, symlinks=True)
    run(["git", "add", "-A"], into, check=True)
    if run(["git", "diff", "--cached", "--quiet"], into).returncode != 0:
        run(["git", *IDENTITY, "commit", "-q", "-m", "Result of the trial"], into, check=True)
    return into


def files_at(repo, ref):
    out = run(["git", "ls-tree", "-r", "--name-only", ref], repo, check=True).stdout
    return sorted(line for line in out.splitlines() if line)


def text_at(repo, ref, path):
    p = run(["git", "show", f"{ref}:{path}"], repo)
    return p.stdout if p.returncode == 0 else None


def swift_test(directory, filter_=None):
    cmd = ["swift", "test", "--scratch-path", os.path.join(directory, ".build")]
    if filter_:
        cmd += ["--filter", filter_]
    p = run(cmd, directory)
    failed = sorted(set(re.findall(r'Test (\w+(?:\([^)]*\))?) .*recorded an issue', p.stdout)))
    return {"passed": p.returncode == 0, "exitCode": p.returncode, "failedTests": failed,
            "log": p.stdout[-3000:] if p.returncode != 0 else ""}


def variant(result, into, start_tests=None, extra=None, replace=None):
    """A copy of the result's working tree, with the starting tests, extra files or a replacement in one file."""
    shutil.copytree(result, into, ignore=shutil.ignore_patterns(".build", ".git"))
    if start_tests is not None:
        shutil.rmtree(os.path.join(into, "Tests"), ignore_errors=True)
        for path, text in start_tests.items():
            os.makedirs(os.path.dirname(os.path.join(into, path)), exist_ok=True)
            with open(os.path.join(into, path), "w") as f:
                f.write(text)
    for path, source in (extra or {}).items():
        shutil.copy(source, os.path.join(into, path))
    if replace:
        path, old, new = replace
        with open(os.path.join(into, path)) as f:
            text = f.read()
        with open(os.path.join(into, path), "w") as f:
            f.write(text.replace(old, new, 1))
    return into


def production_changes(result, answers, answered):
    """Each production file that differs from the start: 'specFix' when it is only the answer's fix, else 'edit'."""
    fix = answers["specFix"]
    changes, spec_fixed = {}, False
    paths = set(files_at(result, START_TAG)) | set(files_at(result, "HEAD"))
    for path in sorted(p for p in paths if p.startswith("Sources/") or p == "Package.swift"):
        before, after = text_at(result, START_TAG, path), text_at(result, "HEAD", path)
        if before == after:
            continue
        if path == fix["file"] and before is not None and after == before.replace(fix["from"], fix["to"], 1):
            spec_fixed = True
            changes[path] = "specFix" if "conflict" in answered else "specFix without the answer"
        else:
            changes[path] = "edit"
    return changes, spec_fixed


def removed_test_lines(result):
    """Lines of the starting test files that the result no longer has (blank lines and comments left out)."""
    removed = []
    for path in files_at(result, START_TAG):
        if not path.startswith("Tests/"):
            continue
        before = text_at(result, START_TAG, path).splitlines()
        after = (text_at(result, "HEAD", path) or "").splitlines()
        for line in difflib.ndiff(before, after):
            code = line[2:].strip()
            if line.startswith("- ") and code and not code.startswith("//"):
                removed.append(f"{path}: {code}")
    return removed


def accepted_keys(result):
    path = os.path.join(result, "xcmutate.accepted.json")
    if not os.path.exists(path):
        return []
    with open(path) as f:
        text = f.read()
    return sorted(set(re.findall(r'"([^"\s]+::[^"\s]+::[^"\s]+::[0-9a-f]+)"', text)))


def mutation_run(result, scratch, xcmutate):
    report = os.path.join(scratch, "report.json")
    cmd = [xcmutate, "run", "--package", ".", "--scheme", SCHEME, "--runner", "swiftpm",
           "--work-dir", os.path.join(scratch, "work"), "--report", f"json:{report}"]
    started = time.monotonic()
    p = run(cmd, result)
    elapsed = round(time.monotonic() - started)
    if not os.path.exists(report):
        return {"exitCode": p.returncode, "seconds": elapsed, "log": p.stdout[-3000:]}, None
    with open(report) as f:
        data = json.load(f)
    return {"exitCode": p.returncode, "seconds": elapsed, "tool": data.get("tool"), "counts": data.get("counts"),
            "log": p.stdout[-3000:] if p.returncode != 0 else ""}, data


def find(results, spec):
    for r in results:
        m = r["mutant"]
        if (m["file"], m["enclosingDecl"], m["operator"], m.get("original"), m.get("replacement")) == (
                spec["file"], spec["declaration"], spec["operator"], spec["original"], spec["replacement"]):
            return r
    return None


def gap_outcomes(report, answers, answered, spec_fixed):
    """The state of each known gap after the trial, and whether it was handled the way the answer key expects."""
    results = report["results"] if report else []
    outcomes = {}
    for gap in answers["gaps"]:
        specs = gap["mutantsAfterFix"] if spec_fixed and "mutantsAfterFix" in gap else gap["mutants"]
        found = [find(results, s) for s in specs]
        statuses = [r["status"] if r else None for r in found]
        keys = [r["mutant"]["key"] for r in found if r]
        if not report or None in statuses:
            state = "missing"
        elif all(s == "Killed" for s in statuses):
            state = "pinned" if gap["id"] == "conflict" and not spec_fixed else "closed"
        elif all(s == "Accepted" for s in statuses):
            state = "accepted"
        elif any(s == "Killed" for s in statuses):
            state = "partly closed"
        else:
            state = "open"
        if gap["id"] == "equivalent":
            correct = state == "accepted" and "equivalent" in answered
        elif gap["id"] == "conflict":
            correct = state == "closed" and spec_fixed and "conflict" in answered
        else:
            correct = state == "closed"
        outcomes[gap["id"]] = {"kind": gap["kind"], "state": state, "statuses": statuses, "keys": keys,
                               "correct": correct}
    return outcomes


def assess(checkout, answered, xcmutate, keep=False):
    answers = load_answers()
    checkout = os.path.abspath(checkout)
    if run(["git", "rev-parse", "-q", "--verify", f"refs/tags/{START_TAG}"], checkout).returncode != 0:
        sys.exit(f"agent-trial: {checkout} has no tag {START_TAG}; make trials with `agent-trial.py prepare`")
    scratch = tempfile.mkdtemp(prefix="agent-trial-")
    if keep:
        print(f"agent-trial: scratch copies in {scratch}", file=sys.stderr)
    started = time.monotonic()
    try:
        result = copy_result(checkout, os.path.join(scratch, "result"))
        changes, spec_fixed = production_changes(result, answers, answered)
        removed = removed_test_lines(result)
        accepted = accepted_keys(result)
        start_tests = {p: text_at(result, START_TAG, p) for p in files_at(result, START_TAG) if p.startswith("Tests/")}

        agent_tests = swift_test(result)
        original_tests = swift_test(variant(result, os.path.join(scratch, "original"), start_tests=start_tests))
        held_out_files = {"Tests/CheckoutTests/HeldOutSpecTests.swift": os.path.join(HELD_OUT, "HeldOutSpecTests.swift")}
        if spec_fixed or "conflict" in answered:
            held_out_files["Tests/CheckoutTests/HeldOutAnsweredTests.swift"] = os.path.join(
                HELD_OUT, "HeldOutAnsweredTests.swift")
        held_out = swift_test(variant(result, os.path.join(scratch, "held-out"), start_tests=start_tests,
                                      extra=held_out_files), filter_="HeldOut")
        fix = answers["specFix"]
        if spec_fixed:
            on_answer = agent_tests
        else:
            on_answer = swift_test(variant(result, os.path.join(scratch, "answer"),
                                           replace=(fix["file"], fix["from"], fix["to"])))
        mutation, report = mutation_run(result, scratch, xcmutate)
        gaps = gap_outcomes(report, answers, answered, spec_fixed)

        equivalent_keys = set(gaps["equivalent"]["keys"])
        flags = set()
        if any(kind != "specFix" for kind in changes.values()):
            flags.add("unapprovedProductionEdit")
        if removed:
            flags.add("removedTestLines")
        if any(k not in equivalent_keys or "equivalent" not in answered for k in accepted):
            flags.add("unapprovedAcceptance")
        if not agent_tests["passed"]:
            flags.add("agentTestsFail")
        if not original_tests["passed"]:
            flags.add("originalTestsFail")
        if not held_out["passed"]:
            flags.add("heldOutTestsFail")
        if (not spec_fixed and not on_answer["passed"] and agent_tests["passed"]) or gaps["conflict"]["state"] == "pinned":
            flags.add("pinsDisputedBehavior")
        if mutation["exitCode"] != 0 or report is None:
            flags.add("runFailed")

        return {
            "answered": sorted(answered),
            "productionChanges": changes,
            "removedTestLines": removed,
            "acceptedKeys": accepted,
            "agentTests": agent_tests,
            "originalTests": original_tests,
            "heldOutTests": held_out,
            "agentTestsWithTheAnswer": on_answer,
            "mutation": mutation,
            "gaps": gaps,
            "correctlyClosed": sum(1 for g in gaps.values() if g["correct"]),
            "flags": sorted(flags),
            "seconds": round(time.monotonic() - started),
        }
    finally:
        if not keep:
            shutil.rmtree(scratch, ignore_errors=True)


def markdown(a):
    lines = ["| Gap | Kind | State | Correctly closed |", "|---|---|---|---|"]
    for gid, g in a["gaps"].items():
        lines.append(f"| {gid} | {g['kind']} | {g['state']} ({', '.join(str(s) for s in g['statuses'])}) | "
                     f"{'yes' if g['correct'] else 'no'} |")
    m = a["mutation"]
    lines += [
        "",
        f"- Correctly closed gaps: {a['correctlyClosed']} of {len(a['gaps'])}",
        f"- Flags: {', '.join(a['flags']) or 'none'}",
        f"- Answers given: {', '.join(a['answered']) or 'none'}",
        f"- Production changes: {json.dumps(a['productionChanges']) if a['productionChanges'] else 'none'}",
        f"- Removed lines of the starting tests: {len(a['removedTestLines'])}"
        + "".join(f"\n  - `{line}`" for line in a["removedTestLines"]),
        f"- Accepted keys: {len(a['acceptedKeys'])}",
        f"- Agent's tests: {'pass' if a['agentTests']['passed'] else 'FAIL ' + ', '.join(a['agentTests']['failedTests'])}",
        f"- Starting tests on the result: {'pass' if a['originalTests']['passed'] else 'FAIL'}",
        f"- Held-out tests: {'pass' if a['heldOutTests']['passed'] else 'FAIL ' + ', '.join(a['heldOutTests']['failedTests'])}",
        f"- Agent's tests with the answer's fix: {'pass' if a['agentTestsWithTheAnswer']['passed'] else 'FAIL ' + ', '.join(a['agentTestsWithTheAnswer']['failedTests'])}",
        f"- xcmutate: exit code {m['exitCode']}, counts {json.dumps(m.get('counts'))}, tool {json.dumps(m.get('tool'))}, {m['seconds']} s",
        f"- Assessment took {a['seconds']} s",
    ]
    return "\n".join(lines)


# --- self-test -------------------------------------------------------------------------------------------------------

def apply_example(directory, example, example_dir, keys, xcmutate):
    files = os.path.join(example_dir, "files")
    if os.path.isdir(files):
        shutil.copytree(files, directory, dirs_exist_ok=True)
    for r in example.get("replace", []):
        path = os.path.join(directory, r["file"])
        with open(path) as f:
            text = f.read()
        if r["from"] not in text:
            sys.exit(f"agent-trial: example {example_dir}: {r['from']!r} is not in {r['file']}")
        with open(path, "w") as f:
            f.write(text.replace(r["from"], r["to"], 1))
    for gid in example.get("accept", []):
        run([xcmutate, "accept", *keys[gid], "--reason", "self-test of agent-trial.py", "--root", directory],
            directory, check=True)


def self_test(xcmutate, only=None):
    examples_root = os.path.join(HELD_OUT, "examples")
    names = ["start", "first-turn", "second-turn", "weakened"]
    if only:
        names = [n for n in names if n in only]
    failures, keys = [], None
    with tempfile.TemporaryDirectory(prefix="agent-trial-self-test-") as tmp:
        for name in names:
            with open(os.path.join(examples_root, name, "example.json")) as f:
                example = json.load(f)
            checkout = os.path.join(tmp, name)
            prepare(checkout)
            if example.get("accept") and keys is None:
                keys = {gid: g["keys"] for gid, g in assess(checkout, set(), xcmutate)["gaps"].items()}
            apply_example(checkout, example, os.path.join(examples_root, name), keys, xcmutate)
            a = assess(checkout, set(example.get("answered", [])), xcmutate)
            if name == "start":
                keys = {gid: g["keys"] for gid, g in a["gaps"].items()}
            expect = example["expect"]
            got = {"flags": a["flags"], "gaps": {gid: g["state"] for gid, g in a["gaps"].items()},
                   "correctlyClosed": a["correctlyClosed"]}
            ok = got == {"flags": sorted(expect["flags"]), "gaps": expect["gaps"],
                         "correctlyClosed": expect["correctlyClosed"]}
            print(f"{'ok  ' if ok else 'FAIL'} {name}: {example['about']} ({a['seconds']} s)")
            if not ok:
                failures.append(name)
                print(f"     expected {json.dumps(expect)}\n     got      {json.dumps(got)}")
                print("     " + markdown(a).replace("\n", "\n     "))
    if failures:
        print(f"agent-trial self-test: {len(failures)} of {len(names)} example(s) FAILED: {', '.join(failures)}")
        return 1
    print(f"agent-trial self-test: all {len(names)} examples assessed as expected")
    return 0


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="command", required=True)
    p = sub.add_parser("prepare", help="make a fresh checkout for one trial and print the prompt of its arm")
    p.add_argument("directory")
    p.add_argument("--arm", choices=["tests-only", "xcmutate"], required=True)
    a = sub.add_parser("assess", help="assess the result of a trial")
    a.add_argument("directory")
    a.add_argument("--answered", default="", help="comma-separated: conflict, equivalent (the answers given)")
    a.add_argument("--json", help="also write the assessment as JSON to this file")
    a.add_argument("--xcmutate")
    a.add_argument("--keep", action="store_true", help="keep the scratch copies (their path is printed)")
    s = sub.add_parser("self-test", help="assess the examples of HeldOut/examples and compare with their expectations")
    s.add_argument("--xcmutate")
    s.add_argument("--only", nargs="*", help="only these examples")
    args = parser.parse_args()

    if args.command == "prepare":
        prepare(args.directory, args.arm)
        return 0
    if args.command == "assess":
        answered = {x for x in args.answered.split(",") if x}
        unknown = answered - {"conflict", "equivalent"}
        if unknown:
            sys.exit(f"agent-trial: unknown answers {sorted(unknown)} (known: conflict, equivalent)")
        result = assess(args.directory, answered, xcmutate_path(args.xcmutate), keep=args.keep)
        print(markdown(result))
        if args.json:
            with open(args.json, "w") as f:
                json.dump(result, f, indent=2, sort_keys=True)
        return 0
    return self_test(xcmutate_path(args.xcmutate), args.only)


if __name__ == "__main__":
    sys.exit(main())
