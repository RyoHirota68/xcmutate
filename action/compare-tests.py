"""Opt-in wrapper for run.sh. Keep the checkout and the normal after-run gates intact."""
import html
import json
import os
from pathlib import Path
import subprocess
import tempfile

RUN = Path(__file__).resolve().with_name("run.sh")


def output(*args):
    return subprocess.check_output(args, text=True)


def summary(result):
    counts = result["counts"]
    lines = ["", "### Detection with the changed tests", ""]
    for key, label in (("added", "Newly detected"), ("lost", "No longer detected"),
                       ("undetected", "Still undetected")):
        rows = [e for e in result["entries"] if e["outcome"] == key]
        lines.append(f"**{label} ({len(rows)})**")
        lines.append("")
        for entry in rows[:10]:
            name = " ".join(entry["key"].split())[:240].replace(chr(96), "'")
            lines.append("- " + chr(96) + html.escape(name) + chr(96))
        if len(rows) > 10:
            lines.append(f"- {len(rows)-10} more in comparison.json")
        lines.append("")
    unknown = sum(counts.get(key, 0) for key in ("skipped", "unmatched", "unavailable"))
    if unknown:
        lines.append(f"No conclusion for {unknown} mutants. See comparison.json for reasons.")
    return "\n".join(lines) + "\n"


def main():
    env = dict(os.environ)
    env.pop("INPUT_TEST_ONLY_PULL_REQUESTS", None)
    ref = env.get("INPUT_SINCE") or "origin/" + env["GITHUB_BASE_REF"]
    if ref == "none":
        os.execve(RUN, [str(RUN)], env)
    base = output("git", "merge-base", ref, "HEAD").strip()
    changed = set(output("git", "diff", "--name-only", "-z", "--no-renames", base, "HEAD").split("\0")) - {""}
    if not changed or any(not f.endswith(".swift") for f in changed):
        os.execve(RUN, [str(RUN)], env)
    cmd = ["xcmutate", "test-scope", "--since", base, "--format", "json"]
    if env.get("INPUT_PACKAGE"):
        cmd.extend(["--package", env["INPUT_PACKAGE"]])
    plan = json.loads(output(*cmd))["plan"]
    if changed != {t["path"] for t in plan["testFiles"]} or not plan["files"]:
        os.execve(RUN, [str(RUN)], env)

    reports = Path(env.get("INPUT_REPORT_DIRECTORY") or "mutation-report").resolve()
    for name in ("comparison.json", "before.json", "comment.md"):
        (reports / name).unlink(missing_ok=True)
    env["INPUT_SINCE"] = "none"
    # One path per line also handles a single file containing spaces.
    if not env.get("INPUT_FILES"):
        files = plan["files"]
        if any(f.startswith("-") or "\n" in f or f.strip() != f for f in files):
            raise SystemExit("Unsupported path in test-scope selection")
        env["INPUT_FILES"] = "\n".join(files) + "\n"
    with tempfile.TemporaryDirectory() as temp:
        tmp = Path(temp)
        before = tmp / "base"
        subprocess.run(["git", "worktree", "add", "--detach", str(before), base], check=True)
        try:
            previous = dict(env, INPUT_REPORT_DIRECTORY=str(tmp / "reports"),
                            INPUT_WORK_DIR=str(tmp / "work"), GITHUB_OUTPUT=str(tmp / "outputs"),
                            GITHUB_STEP_SUMMARY="", INPUT_ANNOTATIONS="false",
                            INPUT_PULL_REQUEST_COMMENT="false", INPUT_FAIL_UNDER="",
                            INPUT_FAIL_ON_SURVIVED="false", INPUT_BASELINE_REPORT="",
                            INPUT_STOP_WHEN_GATE_DECIDED="false", INPUT_PACKAGE_CACHE="")
            subprocess.run([RUN], cwd=before, env=previous, check=True)
        finally:
            subprocess.run(["git", "worktree", "remove", "--force", str(before)], check=True)
        # The CLI opens its progress stream before recording git status. An untracked
        # stream inside the checkout makes compare correctly refuse the dirty report.
        progress = tmp / "progress.jsonl"
        env["XCMUTATE_COMPARISON_PROGRESS"] = str(progress)
        try:
            subprocess.run([RUN], env=env, check=True)
        finally:
            if progress.is_file():
                (reports / "progress.jsonl").write_bytes(progress.read_bytes())
        old, new = tmp / "reports/mutation.json", reports / "mutation.json"
        if not new.is_file():
            return  # run.sh recorded the failure for result.sh
        if not old.is_file():
            raise SystemExit("No report for the base tests. Cannot compare.")
        (reports / "before.json").write_bytes(old.read_bytes())
        data = output("xcmutate", "compare", str(old), str(new), "--root", os.getcwd(), "--format", "json")
        (reports / "comparison.json").write_text(data)
        result = json.loads(data)
        text = summary(result)
        print("Comparison counts:", result["counts"])
        for reason in sorted({e.get("reason") for e in result["entries"] if e.get("reason")}):
            print("Comparison note:", " ".join(reason.split())[:300])
        for file in (reports / "comment.md", reports / "mutation.md", env.get("GITHUB_STEP_SUMMARY")):
            if file and Path(file).is_file():
                with open(file, "a") as stream:
                    stream.write(text)


if __name__ == "__main__":
    main()
