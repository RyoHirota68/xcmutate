#!/usr/bin/python3
"""Lists what a branch changed in the files that decide whether a change passes, for its review.

    scripts/changed-gates.py                       # HEAD against where it left origin/main
    scripts/changed-gates.py --base <ref> --head <ref>
    scripts/changed-gates.py --github              # also: a warning annotation and the job summary (CI)

A change can pass its checks because it changed the checks: an expected verdict of a fixture, a check script, a
workflow, the rules that agents and reviews follow, or an assertion of a unit test. Such a change can be right (a
verdict that was wrong, a check that was too narrow), but the pull request has to say why, and the reviewer has to read
it. This script does not judge it; it names the files so that they are not missed among the others:

  - expectations: the expected results of the fixtures (expected*.json), accepted mutants (*.accepted.json), and the
    fixtures' configuration, test plans and project specifications (which mutants and tests a fixture check runs);
  - checks: the scripts that run or select the checks, the git hook, the merge helper, and Package.swift (its test
    target);
  - workflows: .github/workflows/;
  - rules: AGENTS.md, CLAUDE.md, REVIEW.md, CONTRIBUTING.md, docs/verification.md (what each verdict needs),
    .claude/settings.json, the change-to-main skill and the pull-request template;
  - assertions: files of Tests/ that remove or change a line with #expect, #require, XCTAssert, @Test or @Suite, that
    add .disabled(, .enabled(if:, XCTSkip, XCTExpectFailure or withKnownIssue, or that are deleted.

It always ends with status 0, unless git fails (2).
"""

import argparse
import fnmatch
import os
import re
import subprocess
import sys

KINDS = [
    ("expectations", "expected results of fixtures, accepted mutants, the fixtures' configuration and test plans",
     ["Fixtures/*expected*.json", "*.accepted.json", "Fixtures/*xcmutate.yml", "Fixtures/*.xctestplan",
      "Fixtures/*project.yml", "Fixtures/*Package.swift", "scripts/swiftpm-runner/expected/*", "Fixtures/*.patch"]),
    ("checks", "scripts that run or select the checks, the git hook, the merge helper",
     ["scripts/verify-*", "scripts/check-*", "scripts/compare-*", "scripts/muter/compare-*",
      "scripts/fuzz/*_check.py", "scripts/swiftpm-runner/*", "scripts/build-fixture.sh", "scripts/make-guard-fixture.sh", "scripts/run-checks.py", "scripts/checks-for-change.py",
      "scripts/regression-batches.py", "scripts/benchmark-xcmutate.sh", "scripts/benchmark/*",
      "scripts/self-mutation.sh", "scripts/agent-stop-check.sh", "scripts/changed-gates.py",
      "scripts/merge-when-ready.py", "scripts/merge-batch.py", "scripts/git-hooks/*", "scripts/collect-changelog.py",
      "scripts/generate-agent-guide.py", "Package.swift"]),
    ("workflows", "GitHub workflows", [".github/workflows/*"]),
    ("rules", "rules for contributors, agents and reviews",
     ["AGENTS.md", "CLAUDE.md", "REVIEW.md", "CONTRIBUTING.md", "docs/verification.md", ".claude/settings.json",
      ".github/PULL_REQUEST_TEMPLATE.md", ".claude/skills/change-to-main/*"]),
]
ASSERTION = re.compile(r"#expect\b|#require\b|\bXCTAssert|\bXCTFail|@Test\b|@Suite\b")
SKIPPING = re.compile(r"\.disabled\(|\.enabled\(if:|\bXCTSkip|\bXCTExpectFailure\b|\bwithKnownIssue\b")


def git(*args):
    result = subprocess.run(["git", *args], capture_output=True, text=True)
    if result.returncode != 0:
        print(f"changed-gates: git {' '.join(args)}: {result.stderr.strip()}", file=sys.stderr)
        sys.exit(2)
    return result.stdout


def gates(base, head):
    """[(kind, path, note)] for the changes of head since it left base."""
    found = []
    status = git("diff", "--name-status", "--no-renames", f"{base}...{head}")
    for line in status.splitlines():
        letter, _, path = line.partition("\t")
        for kind, _, patterns in KINDS:
            if any(fnmatch.fnmatch(path, p) for p in patterns):
                found.append((kind, path, "deleted" if letter == "D" else ""))
                break
        else:
            if path.startswith("Tests/") and path.endswith(".swift"):
                if letter == "D":
                    found.append(("assertions", path, "deleted"))
                    continue
                diff = git("diff", "--unified=0", "--no-color", "--no-ext-diff", f"{base}...{head}", "--", path)
                removed = [l for l in diff.splitlines()
                           if l.startswith("-") and not l.startswith("---") and ASSERTION.search(l)]
                skipping = [l for l in diff.splitlines()
                            if l.startswith("+") and not l.startswith("+++") and SKIPPING.search(l)]
                notes = ([f"{len(removed)} line(s) with an assertion removed or changed"] if removed else []) + (
                    [f"{len(skipping)} line(s) that disable or skip tests added"] if skipping else [])
                if notes:
                    found.append(("assertions", path, "; ".join(notes)))
    return found


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--base", default="origin/main")
    parser.add_argument("--head", default="HEAD")
    parser.add_argument("--github", action="store_true", help="also write an annotation and the job summary")
    args = parser.parse_args()
    found = gates(args.base, args.head)
    if not found:
        print("changed-gates: no file that decides whether a change passes was changed")
        return 0
    print(f"changed-gates: {len(found)} file(s) that decide whether a change passes were changed; the pull request"
          " says why, and the review reads them:")
    for kind, path, note in found:
        print(f"  {kind:13} {path}" + (f" ({note})" if note else ""))
    if args.github:
        names = ", ".join(path for _, path, _ in found)
        print(f"::warning title=Files that decide whether a change passes::{len(found)} changed: {names}."
              " The pull request should say why; reviewers read these first.")
        summary = os.environ.get("GITHUB_STEP_SUMMARY")
        if summary:
            with open(summary, "a", encoding="utf-8") as out:
                out.write("### Files that decide whether a change passes\n\n| Kind | File | Note |\n|---|---|---|\n")
                for kind, path, note in found:
                    out.write(f"| {kind} | `{path}` | {note} |\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
