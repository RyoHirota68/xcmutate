"""Step of the GitHub Action (action.yml) with the input test-only-pull-requests: compare. run.sh starts it in a
pull_request event.

When every file that the pull request changes is a Swift test file that `xcmutate test-scope` recognizes, the
production files that test-scope chooses (or the input files) are run twice with run.sh: with the tests of the
merge base, in a detached worktree, and with the tests of the checkout. Both runs mutate every line of those files
(--since none), because the pull request changes no production line. `xcmutate compare` then says which mutants
the changed tests detect that the tests before did not, and the reverse. The run of the checkout is the run of the
action: its reports and outputs are the usual ones, and the comparison is added to its Markdown report, the job
summary and the pull-request comment. Neither run applies the gates of the inputs: the pull request has no mutated
line of its own, and a gate on whole files would fail a pull request for gaps that it did not touch.

In any other case, or when the comparison cannot be prepared, run.sh runs once as usual. A comparison that fails
gives a warning and leaves the result of the run alone: it informs, it does not judge.
"""
import json
import os
from pathlib import Path
import subprocess
import tempfile

RUN = Path(__file__).resolve().with_name("run.sh")
PREFIX = "xcmutate: test-only-pull-requests:"


def output(*args):
    return subprocess.check_output(args, text=True)


def plain_run(env, why):
    """The usual single run of run.sh, in place of this process."""
    print(f"{PREFIX} {why}; one run as usual.", flush=True)
    os.execve(RUN, [str(RUN)], env)


def code(text):
    return "`" + " ".join(text.split()).replace("`", "'") + "`"


def summary(result):
    counts = result["counts"]
    lines = ["", "### Tests before and after this pull request", "",
             "The same production files, run with the tests of the base branch and with the tests of this pull "
             "request (`xcmutate compare`).", ""]
    for key, label in (("added", "Detected now, not before"), ("lost", "Detected before, not now"),
                       ("undetected", "Undetected before and now")):
        rows = [entry for entry in result["entries"] if entry["outcome"] == key]
        lines += [f"**{label}: {len(rows)}**", ""]
        lines += ["- " + code(entry["key"]) for entry in rows[:10]]
        if len(rows) > 10:
            lines.append(f"- {len(rows) - 10} more in comparison.json of the artifact")
        if rows:
            lines.append("")
    unknown = sum(counts.get(key, 0) for key in ("skipped", "unmatched", "unavailable"))
    if unknown:
        lines += [f"No conclusion for {unknown} mutants (skipped, unmatched or unavailable); comparison.json gives "
                  "the reason of each.", ""]
    return "\n".join(lines) + "\n"


def plan_comparison(env):
    """The merge base and the plan of test-scope, or the reason why there is no comparison."""
    ref = env.get("INPUT_SINCE") or ("origin/" + env["GITHUB_BASE_REF"] if env.get("GITHUB_BASE_REF") else "")
    if not ref or ref == "none":
        return None, None, "no base to compare with (since: none, or no base branch)"
    if subprocess.run(["git", "rev-parse", "--verify", "--quiet", ref + "^{commit}"],
                      stdout=subprocess.DEVNULL).returncode != 0:
        # A checkout with the default depth has only the merge commit of the pull request (as in run.sh)
        branch = ref.removeprefix("origin/")
        subprocess.run(["git", "fetch", "--no-tags", "--quiet", "origin",
                        f"+refs/heads/{branch}:refs/remotes/origin/{branch}"])
    try:
        base = output("git", "merge-base", ref, "HEAD").strip()
        changed = set(output("git", "diff", "--name-only", "-z", "--no-renames", base, "HEAD").split("\0")) - {""}
    except subprocess.CalledProcessError:
        return None, None, f"no merge base of {ref} and HEAD (actions/checkout needs fetch-depth: 0)"
    if not changed:
        return None, None, "the pull request changes no file"
    if any(not path.endswith(".swift") for path in changed):
        return None, None, "the pull request changes files that are not Swift tests"
    command = ["xcmutate", "test-scope", "--since", base, "--format", "json"]
    if env.get("INPUT_PACKAGE"):
        command += ["--package", env["INPUT_PACKAGE"]]
    try:
        plan = json.loads(output(*command))["plan"]
    except (subprocess.CalledProcessError, ValueError, KeyError) as error:
        return None, None, f"xcmutate test-scope failed ({error})"
    if changed != {test["path"] for test in plan["testFiles"]}:
        return None, None, "the pull request changes Swift files that are not tests"
    if not plan["files"] and not env.get("INPUT_FILES"):
        return None, None, "test-scope chose no production file"
    for path in plan["files"]:
        if path.startswith("-") or "\n" in path or path.strip() != path:
            return None, None, f"a production file whose path the input files cannot hold: {path!r}"
    return base, plan, None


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
    """compare of the two reports, added to the Markdown report, the comment and the job summary."""
    (reports / "before.json").write_bytes(old.read_bytes())
    data = output("xcmutate", "compare", str(old), str(new), "--root", os.getcwd(), "--format", "json")
    result = json.loads(data)
    (reports / "comparison.json").write_text(data)
    print(f"{PREFIX} compare: {result['counts']}")
    for reason in sorted({entry.get("reason") for entry in result["entries"] if entry.get("reason")}):
        print(f"{PREFIX} no conclusion: {' '.join(reason.split())[:300]}")
    text = summary(result)
    for file in (reports / "comment.md", reports / "mutation.md", env.get("GITHUB_STEP_SUMMARY")):
        if file and Path(file).is_file():
            with open(file, "a") as stream:
                stream.write(text)


def main():
    env = dict(os.environ)
    env.pop("INPUT_TEST_ONLY_PULL_REQUESTS", None)
    reports = Path(env.get("INPUT_REPORT_DIRECTORY") or "mutation-report").resolve()
    # The progress of a run before from an earlier comparison (run.sh removes the other reports of earlier runs)
    (reports / "progress-before.jsonl").unlink(missing_ok=True)
    try:
        base, plan, why = plan_comparison(env)
    except Exception as error:   # anything unexpected: the usual run, which records its exit code
        base, plan, why = None, None, f"the comparison could not be prepared ({error!r})"
    if why:
        plain_run(env, why)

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

    with tempfile.TemporaryDirectory() as temp:
        tmp = Path(temp)
        # The tests before the change: the merge base in a worktree of its own, without annotations, comment or
        # summary. Its report goes to tmp, outside both checkouts; its progress file to the report directory.
        before = tmp / "base"
        previous = dict(env, INPUT_REPORT_DIRECTORY=str(tmp / "reports"), INPUT_WORK_DIR=str(tmp / "work"),
                        GITHUB_OUTPUT=str(tmp / "outputs"), GITHUB_STEP_SUMMARY="", INPUT_ANNOTATIONS="false",
                        INPUT_PULL_REQUEST_COMMENT="false", INPUT_PACKAGE_CACHE="",
                        XCMUTATE_COMPARISON_PROGRESS=str(reports / "progress-before.jsonl"))
        try:
            subprocess.run(["git", "worktree", "add", "--quiet", "--detach", str(before), base], check=True)
            try:
                print(f"{PREFIX} the run with the tests before the change ({base[:12]})", flush=True)
                subprocess.run([str(RUN)], cwd=before, env=previous)
            finally:
                subprocess.run(["git", "worktree", "remove", "--force", str(before)])
        except (subprocess.CalledProcessError, OSError) as error:
            print(f"::warning::{PREFIX} the run with the tests before the change failed ({error}); no comparison.")

        # The tests of the checkout: the run of the action, whose outputs and reports are the step's
        print(f"{PREFIX} the run with the tests of the pull request", flush=True)
        status = subprocess.run([str(RUN)], env=env).returncode

        old, new = tmp / "reports" / "mutation.json", reports / "mutation.json"
        if not new.is_file():
            return status   # run.sh recorded the failure for the last step
        if not old.is_file():
            print(f"::warning::{PREFIX} the run with the tests before the change wrote no report; no comparison.")
            return status
        try:
            compare_and_report(old, new, reports, env)
        except Exception as error:   # the comparison informs; it never changes the result of the run
            print(f"::warning::{PREFIX} the comparison failed ({error!r}); the result of the run stands.")
    return status


if __name__ == "__main__":
    raise SystemExit(main())
