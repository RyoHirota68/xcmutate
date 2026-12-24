"""Step of the GitHub Action (action.yml) with the input test-only-pull-requests: compare. run.sh starts it in a
pull_request event.

When the files that the pull request changes are Swift test files that `xcmutate test-scope` recognizes, with at most
a few companions beside them (COMPANIONS: the root README.md and CHANGELOG.md, Markdown under docs/, changelog.d/*.md
and the root xcmutate.accepted.json), the production files that test-scope chooses (or the input files) are run twice
with run.sh: with the tests of the merge base, in a detached worktree, and with the tests of the checkout. Both runs
mutate every line of those files (--since none), because the pull request changes no production line. `xcmutate
compare` then says which mutants the changed tests detect that the tests before did not, and the reverse. The run of
the checkout is the run of the action: its reports and outputs are the usual ones, and the comparison is added to its
Markdown report, the job summary and the pull-request comment.

When the pull request changes xcmutate.accepted.json, both runs read the entries that both ends accept (one file
outside both checkouts, --accepted), so that a mutant that the pull request accepts or stops accepting is judged in
both runs and its loss is shown. The accepted mutants that the pull request adds, removes or explains anew are listed apart from the comparison
(acceptance-changes.json). Neither run applies the gates of the inputs: the pull request has no mutated line of its
own, and a gate on whole files would fail a pull request for gaps that it did not touch.


In any other case, or when the comparison cannot be prepared, run.sh runs once as usual. A comparison that fails
gives a warning and leaves the result of the run alone.

The step records the state of the comparison in the outputs, once: comparison-status is not-applicable (the pull
request is not one of tests only: the usual run), passed (the comparison is complete and the tests detect every mutant
that the tests before detected), lost (they no longer detect some: comparison-lost says how many) or incomplete (the
comparison was asked for and could not establish a result; comparison-reason says why). The exit code of the run of
the checkout is left as it is: with the input fail-on-lost, the last step of the action (result.sh, through
comparison-gate.sh) fails the job for lost and incomplete.
"""
import itertools
import json
import os
import re
from pathlib import Path
import subprocess
import tempfile

RUN = Path(__file__).resolve().with_name("run.sh")
PREFIX = "xcmutate: test-only-pull-requests:"
# The inputs of the comparison itself, which the runs of run.sh must not see (run.sh refuses fail-on-lost without
# test-only-pull-requests)
COMPARISON_INPUTS = ("INPUT_TEST_ONLY_PULL_REQUESTS", "INPUT_FAIL_ON_LOST")
# The verdicts that count as detected (MutantStatus.isDetected)
DETECTED = {"Killed", "Crash", "Timeout"}
# The verdicts of a mutant that was observed not to be detected, or that is never run (accepted, does not compile):
# such a mutant cannot be a lost detection. RunnerError and NotActivated say nothing about the tests
NOT_DETECTED = {"Survived", "NotReached", "Accepted", "CompileError"}
# The exit codes of a run whose report is complete: 0, or a gate of a profile (3, 4, 5), which the comparison does not
# turn off. Any other code (6: the tests fail without mutants, 7: not everything examined, a failure of the run) leaves
# the comparison without the evidence it needs
COMPLETE_RUN = {"0", "3", "4", "5"}
ACCEPTED = "xcmutate.accepted.json"
CONFIGS = ("xcmutate.yml", "xcmutate.yaml", "xcmutate.config.json")   # the names that the tool looks for
GATE_KEYS = ("failUnder", "failOnSurvived", "baselineReport", "stopWhenGateDecided")
GATE_OPTIONS = ("--fail-under", "--fail-on-survived", "--baseline-report", "--baseline", "--stop-when-gate-decided")
# The files besides tests that a pull request may change and still be compared, by their paths from the top of the
# repository: they do not change what a run mutates or how its tests run. Anything else (source, manifests,
# workflows, configuration, resources, Markdown elsewhere, symbolic links) takes the usual single run
COMPANIONS = ("README.md", "CHANGELOG.md", "docs/**/*.md", "changelog.d/*.md", ACCEPTED)
REGULAR_MODES = {"100644", "100755"}


class Incomplete(Exception):
    """The pull request can be compared, but not under one acceptance policy for both runs."""


def is_companion(path):
    if any(ord(char) < 32 or ord(char) == 127 for char in path):
        return False
    if path in ("README.md", "CHANGELOG.md", ACCEPTED):
        return True
    parts = path.split("/")
    if not path.endswith(".md") or len(parts) < 2 or "" in parts:
        return False
    return parts[0] == "docs" or (parts[0] == "changelog.d" and len(parts) == 2)


def changed_files(base):
    """The paths that change from base to HEAD (both ends of a rename) and whether each is a regular file at both
    ends where it exists: {path: regular}."""
    fields = output("git", "diff", "--raw", "-z", "--no-renames", "--no-abbrev", base, "HEAD").split("\0")
    changed = {}
    for status, path in zip(fields[0::2], fields[1::2]):
        if not status.startswith(":"):
            raise ValueError(f"unexpected line of git diff --raw: {status!r}")
        old, new = status[1:].split()[:2]
        changed[path] = all(mode in REGULAR_MODES for mode in (old, new) if mode != "000000")
    return changed


def classify(changed):
    """(Swift paths, companions, other paths) of {path: regular}."""
    swift = {path for path in changed if path.endswith(".swift")}
    companions = {path for path, regular in changed.items() if regular and is_companion(path)}
    return swift, companions, set(changed) - swift - companions


def output(*args):
    return subprocess.check_output(args, text=True)


def one_line(text):
    return " ".join(str(text).split())


def record(path, status, reason="", lost=None):
    """The outputs of the comparison, for comment.sh and result.sh (action.yml)."""
    if not path:
        return
    with open(path, "a") as stream:
        stream.write(f"comparison-status={status}\n")
        stream.write(f"comparison-lost={'' if lost is None else lost}\n")
        stream.write(f"comparison-reason={one_line(reason)}\n")


def plain_run(env, why, status):
    """The usual single run of run.sh, in place of this process, after recording why there is no comparison."""
    print(f"{PREFIX} {why}; one run as usual.", flush=True)
    if status == "incomplete":
        print(f"::warning::{PREFIX} no comparison: {why}.")
    record(env.get("GITHUB_OUTPUT"), status, why)
    os.execve(RUN, [str(RUN)], env)


def code(text):
    return "`" + " ".join(text.split()).replace("`", "'") + "`"


def possibly_lost(result):
    """Entries without a conclusion that may be a lost detection: not detected after, and before detected, or without
    an observation (not run: left out by a sample or a time limit; missing from that run; RunnerError, NotActivated).
    A mutant that was undetected, accepted or did not compile before cannot be a lost one."""
    return [entry for entry in result["entries"]
            if entry["outcome"] in ("skipped", "unmatched", "unavailable")
            and entry.get("before") not in NOT_DETECTED
            and entry.get("after") not in DETECTED]


def keys(lines, rows):
    lines += ["- " + code(entry["key"]) for entry in rows[:10]]
    if len(rows) > 10:
        lines.append(f"- {len(rows) - 10} more in comparison.json of the artifact")
    if rows:
        lines.append("")


def summary(result):
    counts = result["counts"]
    lines = ["", "### Tests before and after this pull request", "",
             "The same production files, run with the tests of the base branch and with the tests of this pull "
             "request (`xcmutate compare`).", ""]
    for key, label in (("added", "Detected now, not before"), ("lost", "Detected before, not now"),
                       ("undetected", "Undetected before and now")):
        rows = [entry for entry in result["entries"] if entry["outcome"] == key]
        lines += [f"**{label}: {len(rows)}**", ""]
        keys(lines, rows)
    unknown = sum(counts.get(key, 0) for key in ("skipped", "unmatched", "unavailable"))
    if unknown:
        lines += [f"No conclusion for {unknown} mutants (skipped, unmatched or unavailable); comparison.json gives "
                  "the reason of each.", ""]
    rows = possibly_lost(result)
    if rows:
        lines += [f"**Detected or not examined before, no conclusion now: {len(rows)}** (each may be a lost detection)", ""]
        keys(lines, rows)
    for problem in result.get("problems", []):
        lines += [f"Not comparable: {one_line(problem)}", ""]
    return "\n".join(lines) + "\n"


def state(result):
    """The state of a comparison that ran, from its result (DetectionComparison.Result): lost when any entry is
    lost, whatever else it holds; incomplete when the runs cannot be compared or a mutant detected before has no
    conclusion now; else passed. Never from the score or the number of survivors."""
    lost = sum(1 for entry in result["entries"] if entry["outcome"] == "lost")
    if lost:
        return "lost", lost, ""
    if result.get("problems"):
        return INCOMPLETE, lost, "the runs cannot be compared: " + "; ".join(result["problems"])
    unknown = possibly_lost(result)
    if unknown:
        return INCOMPLETE, lost, (f"{len(unknown)} mutants that were detected or not examined before have "
                                  "no conclusion now (skipped, unmatched or unavailable; comparison.json gives the reason "
                                  "of each)")
    return "passed", lost, ""


NOT_APPLICABLE, INCOMPLETE = "not-applicable", "incomplete"


def plan_comparison(env):
    """The merge base and the plan of test-scope; or the state (not-applicable: the pull request is not one of tests
    only; incomplete: whether it is, or the comparison, could not be established) and why there is no comparison."""
    ref = env.get("INPUT_SINCE") or ("origin/" + env["GITHUB_BASE_REF"] if env.get("GITHUB_BASE_REF") else "")
    if not ref or ref == "none":
        return None, None, INCOMPLETE, "no base to compare with (since: none, or no base branch)"
    if subprocess.run(["git", "rev-parse", "--verify", "--quiet", ref + "^{commit}"],
                      stdout=subprocess.DEVNULL).returncode != 0:
        # A checkout with the default depth has only the merge commit of the pull request (as in run.sh)
        branch = ref.removeprefix("origin/")
        subprocess.run(["git", "fetch", "--no-tags", "--quiet", "origin",
                        f"+refs/heads/{branch}:refs/remotes/origin/{branch}"])
    try:
        base = output("git", "merge-base", ref, "HEAD").strip()
        changed = changed_files(base)
    except subprocess.CalledProcessError:
        return None, None, INCOMPLETE, (f"no merge base of {ref} and HEAD, so the files that the pull request "
                                         "changes are not known (actions/checkout needs fetch-depth: 0)")
    if not changed:
        return None, None, NOT_APPLICABLE, "the pull request changes no file"
    swift, companions, other = classify(changed)
    if other:
        shown = ", ".join(map(code, sorted(other)[:3])) + (f" and {len(other) - 3} more" if len(other) > 3 else "")
        return None, None, NOT_APPLICABLE, ("the pull request changes files that are neither Swift tests nor "
                                            f"companions ({shown})")
    if not swift:
        return None, None, NOT_APPLICABLE, ("the pull request changes no Swift file (documents or accepted mutants "
                                            "alone)")
    command = ["xcmutate", "test-scope", "--since", base, "--format", "json"]
    if env.get("INPUT_PACKAGE"):
        command += ["--package", env["INPUT_PACKAGE"]]
    try:
        plan = json.loads(output(*command))["plan"]
    except (subprocess.CalledProcessError, ValueError, KeyError) as error:
        return None, None, INCOMPLETE, f"xcmutate test-scope failed ({error})"
    if swift != {test["path"] for test in plan["testFiles"]}:
        return None, None, NOT_APPLICABLE, "the pull request changes Swift files that are not tests"
    if not plan["files"] and not env.get("INPUT_FILES"):
        return None, None, INCOMPLETE, "test-scope chose no production file"
    for path in plan["files"]:
        if path.startswith("-") or "\n" in path or path.strip() != path:
            return None, None, INCOMPLETE, f"a production file whose path the input files cannot hold: {path!r}"
    plan["companions"] = sorted(companions)
    return base, plan, None, None


def whole_number(value):
    """Whether JSONDecoder reads the value as an Int: an integer, or a number with no fraction (1.0)."""
    return not isinstance(value, bool) and (isinstance(value, int) or isinstance(value, float) and value.is_integer()) \
        and -2 ** 63 <= value < 2 ** 63


def parse_accepted(text, where):
    """{key: reason} of the text of an accepted file, checked as the tool reads it; Incomplete when it cannot be.
    Also its keyVersion. acceptedAt and location are left out: they do not change what is accepted."""
    try:
        data = json.loads(text.removeprefix("\ufeff"))
        if not isinstance(data, dict) or not whole_number(data.get("version")) \
                or not isinstance(data.get("accepted"), list):
            raise ValueError("no version or no list accepted")
        key_version = data.get("keyVersion")
        if key_version is not None and not whole_number(key_version):
            raise ValueError("keyVersion is not a number")
        key_version = None if key_version is None else int(key_version)
        reasons = {}
        for entry in data["accepted"]:
            if not isinstance(entry, dict) or not all(isinstance(entry.get(name), str)
                                                      for name in ("key", "reason", "acceptedAt")) \
                    or not isinstance(entry.get("location"), (str, type(None))):
                raise ValueError(f"an entry without the strings key, reason and acceptedAt: {code(repr(entry)[:200])}")
            if reasons.get(entry["key"], entry["reason"]) != entry["reason"]:
                raise ValueError(f"the key {code(repr(entry['key'])[:200])} twice, with different reasons")
            reasons[entry["key"]] = entry["reason"]
    except ValueError as error:
        raise Incomplete(f"{ACCEPTED} of {where} cannot be read ({error})") from None
    return reasons, key_version


def accepted_text(commit):
    """The text of the root accepted file at a commit, or None when the commit has none."""
    if subprocess.run(["git", "cat-file", "-e", f"{commit}:{ACCEPTED}"], stderr=subprocess.DEVNULL).returncode != 0:
        return None
    return output("git", "show", f"{commit}:{ACCEPTED}")


def accepted_changes(base_text, head_text):
    """The accepted mutants that the pull request adds, removes and gives another reason, by stable key."""
    (before, before_version), (after, after_version) = (
        parse_accepted(text, where) if text is not None else ({}, None)
        for text, where in ((base_text, "the merge base"), (head_text, "the pull request")))
    if before and after and None not in (before_version, after_version) and before_version != after_version:
        raise Incomplete(f"the keys of {ACCEPTED} have the scheme {before_version} at the merge base and "
                         f"{after_version} in the pull request; they cannot be matched")
    return {"added": [{"key": key, "reason": after[key]} for key in sorted(after.keys() - before.keys())],
            "removed": [{"key": key, "reason": before[key]} for key in sorted(before.keys() - after.keys())],
            "reasonChanged": [{"key": key, "before": before[key], "after": after[key]}
                              for key in sorted(before.keys() & after.keys()) if before[key] != after[key]]}


def names_gate(name, text):
    """Whether the text of a config file sets a gate in its run object, the only part that applies without a profile
    (a profile has already stopped the comparison). Keys that start with `_` in JSON (comments, such as the
    _gateExamples of `xcmutate init`) and YAML comments do not count; a file that cannot be read counts, so that the
    comparison is not made on a guess."""
    if name.endswith(".json"):
        try:
            data = json.loads(text.removeprefix("\ufeff"))
        except ValueError:
            return True
        def walk(value):
            if isinstance(value, dict):
                return any(key in GATE_KEYS or walk(item) for key, item in value.items()
                           if not str(key).startswith("_"))
            return isinstance(value, list) and any(map(walk, value))
        return walk(data.get("run")) if isinstance(data, dict) else True
    # YAML is not parsed. The lines of the top-level key run (to the next top-level key): a gate's name followed by
    # a colon anywhere outside a whole-line comment counts, also in a string or a trailing comment
    lines, block = text.removeprefix("\ufeff").splitlines(), []
    content = [line for line in lines if not line.lstrip().startswith("#")]
    # Explicit keys and escapes can spell a key that a search of names does not see: no comparison on a guess
    if any(re.match(r"\s*\?(\s|$)", line) or "\\" in line for line in content):
        return True
    for index, line in enumerate(lines):
        if re.match(r"[\"']?run[\"']?\s*:", line):
            block = [line] + [following for following in itertools.takewhile(
                lambda following: not following or following[0] in " \t#", lines[index + 1:])]
            break
    # No top-level run line (a flow mapping, an indented document) or an alias or merge key in it: the whole file
    joined = "\n".join(line for line in block if not line.lstrip().startswith("#"))
    if joined.count("{") + joined.count("[") != joined.count("}") + joined.count("]"):
        block = []   # a flow mapping of run that goes on below its lines
    if not block or any(re.search(r"(^|[\s,{\[:])[*&]|<<\s*:", line) for line in block
                        if not line.lstrip().startswith("#")):
        block = lines
    keys = "|".join(GATE_KEYS)
    return any(re.search(rf"\b({keys})[\"']?\s*:", line) for line in block if not line.lstrip().startswith("#"))


def config_with_gates():
    """The config file of the checkout that sets a gate in run, if one does: the inputs of the
    gates are cleared for the comparison, the file's keys are not. Read from the working tree, as the tool reads it,
    also when git does not track it."""
    top = Path(output("git", "rev-parse", "--show-toplevel").strip())
    for name in CONFIGS:
        path = top / name
        if path.is_file() and names_gate(name, path.read_text(errors="replace")):
            return name
    return None


def argument(env, name):
    """The value of the option `name` (--accepted) in the input args, if the workflow gives it, as run.sh passes the
    args (one per line, trimmed, empty lines left out) and the tool reads them (the last one wins)."""
    lines = [line.strip() for line in env.get("INPUT_ARGS", "").splitlines() if line.strip()]
    value = None
    for index, line in enumerate(lines):
        if line == name:
            value = lines[index + 1] if index + 1 < len(lines) else ""
        elif line.startswith(name + "="):
            value = line.removeprefix(name + "=")
    return value


def without_argument(args, name):
    """The input args without the option `name` and its values, read as argument() reads them."""
    lines, kept = [line for line in args.splitlines() if line.strip()], []
    skip = False
    for line in lines:
        if skip:
            skip = False
        elif line.strip() == name:
            skip = True
        elif not line.strip().startswith(name + "="):
            kept.append(line)
    return "\n".join(kept) + ("\n" if kept else "")


def acceptance_policy(base, plan, env, directory):
    """The accepted file that both runs read (None: each its own, the same file), a description of it for the
    reports, and the changes of the root accepted file (None when the pull request does not change it)."""
    explicit = argument(env, "--accepted")
    if explicit == "":
        raise Incomplete("args give --accepted without a file")
    # A relative path would be read in each checkout: both runs get the one of the checkout, as an absolute path
    given = str(Path(os.getcwd(), explicit).resolve()) if explicit else None
    label = f"the file given with --accepted in args (`{explicit}`), the same for both runs"
    if ACCEPTED not in plan["companions"]:
        if explicit is not None:
            return given, label, None
        return None, f"`{ACCEPTED}` if there is one, which this pull request does not change", None
    base_text = accepted_text(base)
    # The file of args: both runs read it and not the root file, so the gates judge with what the pull request
    # asks for, and the changes of the root file are only listed
    if explicit is not None:
        try:
            changes = accepted_changes(base_text, accepted_text("HEAD"))
        except Incomplete:
            changes = None
        top = Path(output("git", "rev-parse", "--show-toplevel").strip()).resolve()
        root_file = top / ACCEPTED
        same = os.path.samefile(given, root_file) if os.path.exists(given) and root_file.exists() \
            else Path(given) == root_file
        if same:
            raise Incomplete(f"args give --accepted {code(explicit)}, the {ACCEPTED} that this pull request changes: "
                             "both runs would read the version of the pull request, not the keys that both ends accept")
        return given, label, changes
    changes = accepted_changes(base_text, accepted_text("HEAD"))
    if argument(env, "--root") is not None:
        raise Incomplete(f"args give --root, so the runs would not read the {ACCEPTED} at the top of the repository "
                         "that this pull request changes")
    if env.get("INPUT_PROFILE") or argument(env, "--profile") is not None or argument(env, "--config") is not None:
        raise Incomplete(f"a profile or a config file of args may hold gates, which the run of the pull request "
                         f"would apply with the accepted mutants of the comparison, not those of {ACCEPTED}")
    gates = [option for option in GATE_OPTIONS if argument(env, option) is not None]
    if gates:
        raise Incomplete(f"args give {', '.join(gates)}, which the run of the pull request would apply with the "
                         f"accepted mutants of the comparison, not those of {ACCEPTED}")
    config = config_with_gates()
    if config:
        raise Incomplete(f"{config} names a gate ({', '.join(GATE_KEYS)}), which the run of the pull request would "
                         f"apply with the accepted mutants of the comparison, not those of {ACCEPTED}")
    # The entries that both ends accept, from the file of the merge base: a key that the pull request adds or
    # removes is judged in both runs, so that neither can hide or blur a loss. Without a file at the merge base, the
    # tool's empty policy, written out so that both runs get the same path
    path = Path(directory) / ACCEPTED
    path.parent.mkdir(parents=True, exist_ok=True)
    policy = json.loads(base_text.removeprefix("\ufeff")) if base_text is not None else {"accepted": [], "version": 1}
    removed = {row["key"] for row in changes["removed"]}
    policy["accepted"] = [entry for entry in policy["accepted"] if entry["key"] not in removed]
    path.write_text(json.dumps(policy, indent=2, sort_keys=True) + "\n")
    return (str(path), f"{len(policy['accepted'])} that `{ACCEPTED}` accepts both at the merge base and in this pull "
            "request, which changes it", changes)


def acceptance_summary(policy, changes, companions, from_args=False):
    """The section on the acceptance policy and on what else the pull request changes, after the comparison."""
    lines = ["", f"Accepted mutants in both runs: {policy}.", ""]
    others = [path for path in companions if path != ACCEPTED]
    if others:
        lines += ["Also changed by this pull request, besides tests: " + ", ".join(map(code, others)) + ". Each run "
                  "has its own version of them: a test that reads one of them may detect differently because of it.",
                  ""]
    if changes is None:
        return "\n".join(lines) + "\n"
    lines += ["### Accepted mutants that this pull request changes", "",
              f"Not applied to the runs: both read the file given with --accepted in args, not `{ACCEPTED}`."
              if from_args else
              "Not applied to the runs: both read only the keys accepted both at the merge base and in this pull "
              "request. A mutant that this pull request accepts or stops accepting is judged in both runs, and when "
              "its tests no longer detect it, it is in the comparison as detected before and not now.",
              ""]
    for name, label in (("added", "Accepted now, not before"), ("removed", "Accepted before, not now"),
                        ("reasonChanged", "Another reason")):
        rows = changes[name]
        lines += [f"**{label}: {len(rows)}**", ""]
        for row in rows[:10]:
            reason = f"{row['before']} → {row['after']}" if "before" in row else row["reason"]
            lines.append(f"- {code(row['key'])}: {code(reason[:200])}")
        if len(rows) > 10:
            lines.append(f"- {len(rows) - 10} more in acceptance-changes.json of the artifact")
        if rows:
            lines.append("")
    return "\n".join(lines) + "\n"


def append_to_reports(text, reports, env):
    for file in (reports / "comment.md", reports / "mutation.md", env.get("GITHUB_STEP_SUMMARY")):
        if file and Path(file).is_file():
            with open(file, "a") as stream:
                stream.write(text)


def ignore_progress_files(reports):
    """Keeps the progress files of the report directory out of `git status`, through .git/info/exclude.

    The tool records whether the checkout has uncommitted changes after it opens its progress file, and compare
    refuses a report of a checkout with uncommitted changes. The progress files stay in the report directory, so
    that the artifact of a job that is cancelled or times out shows how far each run got.
    """
    try:
        top = Path(output("git", "rev-parse", "--show-toplevel").strip()).resolve()
        relative = reports.relative_to(top).as_posix()
    except (subprocess.CalledProcessError, OSError, ValueError):
        return   # the report directory is outside the checkout
    exclude = Path(output("git", "rev-parse", "--git-path", "info/exclude").strip())
    pattern = f"/{relative}/progress*.jsonl"
    if pattern not in (exclude.read_text().splitlines() if exclude.is_file() else []):
        exclude.parent.mkdir(parents=True, exist_ok=True)
        with open(exclude, "a") as stream:
            stream.write(f"\n# xcmutate action: the progress files of test-only-pull-requests\n{pattern}\n")


def compare_and_report(old, new, reports, env):
    """compare of the two reports, added to the Markdown report, the comment and the job summary; its result."""
    (reports / "before.json").write_bytes(old.read_bytes())
    data = output("xcmutate", "compare", str(old), str(new), "--root", os.getcwd(), "--format", "json")
    result = json.loads(data)
    if not isinstance(result.get("entries"), list) or not isinstance(result.get("counts"), dict):
        raise ValueError("compare wrote no entries")
    (reports / "comparison.json").write_text(data)
    print(f"{PREFIX} compare: {result['counts']}")
    for reason in sorted({entry.get("reason") for entry in result["entries"] if entry.get("reason")}):
        print(f"{PREFIX} no conclusion: {one_line(reason)[:300]}")
    text = summary(result)
    for file in (reports / "comment.md", reports / "mutation.md", env.get("GITHUB_STEP_SUMMARY")):
        if file and Path(file).is_file():
            with open(file, "a") as stream:
                stream.write(text)
    return result


def exit_code(outputs):
    """The exit code that run.sh recorded in a GITHUB_OUTPUT file (run.sh itself ends with 0), or None."""
    try:
        lines = Path(outputs).read_text().splitlines()
    except OSError:
        return None
    codes = [line.removeprefix("exit-code=") for line in lines if line.startswith("exit-code=")]
    return codes[-1] if codes else None


def main():
    env = dict(os.environ)
    for name in COMPARISON_INPUTS:
        env.pop(name, None)
    env.pop("XCMUTATE_COMPARISON_ACCEPTED", None)
    reports = Path(env.get("INPUT_REPORT_DIRECTORY") or "mutation-report").resolve()
    # The progress of a run before from an earlier comparison (run.sh removes the other reports of earlier runs)
    (reports / "progress-before.jsonl").unlink(missing_ok=True)
    try:
        base, plan, status, why = plan_comparison(env)
    except Exception as error:   # anything unexpected: the usual run, which records its exit code
        base, plan, status, why = None, None, INCOMPLETE, f"the comparison could not be prepared ({error!r})"
    if why:
        plain_run(env, why, status)
    if plan["companions"]:
        print(f"{PREFIX} companions of the tests, allowed: {', '.join(plan['companions'])}", flush=True)
    policies = tempfile.TemporaryDirectory()   # outside both checkouts, until the process ends
    try:
        accepted, policy, changes = acceptance_policy(base, plan, env, policies.name)
    except Exception as error:
        why = str(error) if isinstance(error, Incomplete) else f"the accepted mutants could not be read ({error!r})"
        policies.cleanup()
        plain_run(env, why, INCOMPLETE)
    from_args = argument(env, "--accepted") is not None
    if accepted:
        env["XCMUTATE_COMPARISON_ACCEPTED"] = accepted
        env["INPUT_ARGS"] = without_argument(env.get("INPUT_ARGS", ""), "--accepted")
    print(f"{PREFIX} accepted mutants in both runs: {policy.replace('`', '')}", flush=True)

    reports.mkdir(parents=True, exist_ok=True)
    try:
        ignore_progress_files(reports)
    except Exception as error:
        print(f"::warning::{PREFIX} the progress files could not be kept out of git status ({error!r}); compare "
              "may find the report of the pull request to be one of uncommitted changes.")
    # Both runs mutate every line of the files: the pull request changes none of them. The gates are not applied,
    # since the pull request has no mutated line of its own and the second run would judge the files as a whole
    env.update(INPUT_SINCE="none", INPUT_FAIL_UNDER="", INPUT_FAIL_ON_SURVIVED="false", INPUT_BASELINE_REPORT="",
               INPUT_STOP_WHEN_GATE_DECIDED="false")
    if not env.get("INPUT_FILES"):
        env["INPUT_FILES"] = "\n".join(plan["files"]) + "\n"   # one per line, so that a path may hold spaces
    print(f"{PREFIX} the pull request changes only tests; the production files are run twice, with the tests "
          "before and after it, without the gates.", flush=True)

    outputs = env.get("GITHUB_OUTPUT")
    with tempfile.TemporaryDirectory() as temp:
        tmp = Path(temp)
        # The tests before the change: the merge base in a worktree of its own, without annotations, comment or
        # summary. Its report goes to tmp, outside both checkouts; its progress file to the report directory.
        before = tmp / "base"
        previous = dict(env, INPUT_REPORT_DIRECTORY=str(tmp / "reports"), INPUT_WORK_DIR=str(tmp / "work"),
                        GITHUB_OUTPUT=str(tmp / "outputs"), GITHUB_STEP_SUMMARY="", INPUT_ANNOTATIONS="false",
                        INPUT_PULL_REQUEST_COMMENT="false", INPUT_PACKAGE_CACHE="",
                        XCMUTATE_COMPARISON_PROGRESS=str(reports / "progress-before.jsonl"))
        problem = None
        try:
            subprocess.run(["git", "worktree", "add", "--quiet", "--detach", str(before), base], check=True)
            try:
                print(f"{PREFIX} the run with the tests before the change ({base[:12]})", flush=True)
                subprocess.run([str(RUN)], cwd=before, env=previous)
            finally:
                subprocess.run(["git", "worktree", "remove", "--force", str(before)])
        except (subprocess.CalledProcessError, OSError) as error:
            problem = f"the run with the tests before the change failed ({error})"
        if not problem:
            code_before = exit_code(tmp / "outputs")
            if code_before not in COMPLETE_RUN:
                problem = (f"the run with the tests before the change ended with exit code {code_before or 'unknown'}"
                           " (see its lines in the log)")

        # The tests of the checkout: the run of the action, whose reports are the step's. Its outputs go to a file of
        # its own first, so that its exit code can be read, and then to the step's outputs together with those of
        # the comparison, each once
        print(f"{PREFIX} the run with the tests of the pull request", flush=True)
        env["GITHUB_OUTPUT"] = str(tmp / "outputs-after")
        status = subprocess.run([str(RUN)], env=env).returncode
        code_after = exit_code(tmp / "outputs-after")
        if outputs:
            with open(outputs, "a") as stream:
                if (tmp / "outputs-after").is_file():
                    stream.write((tmp / "outputs-after").read_text())
                if code_after is None:   # run.sh ended before it recorded one
                    stream.write(f"exit-code={status or 2}\n")

        old, new = tmp / "reports" / "mutation.json", reports / "mutation.json"
        result = None
        if code_after not in COMPLETE_RUN:
            problem = f"the run with the tests of the pull request ended with exit code {code_after or 'unknown'}"
        if not new.is_file():
            problem = problem or "the run with the tests of the pull request wrote no report"
        elif not old.is_file():
            problem = problem or "the run with the tests before the change wrote no report"
        else:
            try:
                result = compare_and_report(old, new, reports, env)
            except Exception as error:
                problem = problem or f"the comparison failed ({error!r})"
        # Which accepted mutants the run used, also without a comparison: the report of the pull request's run
        # judged with them
        if new.is_file():
            try:
                if changes is not None:
                    (reports / "acceptance-changes.json").write_text(
                        json.dumps(dict(changes, policy=policy), indent=2) + "\n")
                    print(f"{PREFIX} accepted mutants that the pull request changes: " + ", ".join(
                        f"{name} {len(rows)}" for name, rows in changes.items()))
                append_to_reports(acceptance_summary(policy, changes, plan["companions"], from_args), reports, env)
            except Exception as error:
                print(f"::warning::{PREFIX} the accepted mutants that the pull request changes could not be listed "
                      f"({error!r}); the result of the run stands.")
        if problem:
            print(f"::warning::{PREFIX} the comparison is incomplete: {problem}. The result of the run stands.")
            lost = state(result)[1] if result else None
            record(outputs, INCOMPLETE, problem, lost)
        else:
            verdict, lost, why = state(result)
            print(f"{PREFIX} comparison: {verdict}" + (f" ({why})" if why else "") + f"; lost: {lost}")
            record(outputs, verdict, why, lost)
    return status


if __name__ == "__main__":
    raise SystemExit(main())
