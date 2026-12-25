#!/usr/bin/python3
"""Replays the release pull requests of 0.21.0 (#123) and 0.22.0 (#253) with scripts/prepare-release.py.

    scripts/verify-prepare-release.py

For each, the files that the script reads are taken from the commit before the pull request (`git archive`) into a
temporary git checkout, and the script runs there: a preview, which must change nothing, then --write, then --write
again, which must change nothing more, then --check, which must pass (a field that the release's tree does not have yet,
added to FIELDS later, is not counted). Every file that the script or the pull request changed must then equal the file
of the pull request's merge commit, except the lines listed for that replay (the edits that the pull request made by
hand, which the script leaves to a person by design, and the places of a field added later that the pull request did not
change), and the files of changelog.d/ that it removed must be those that the pull request removed. CHANGELOG.md is
compared only by its heading: the wording and order of its section were edited by hand in both pull requests.

Needs the history of main (a clone with fetch-depth 0); the job `changelog` of .github/workflows/ci.yml runs it.
Exit code 0 when both replays agree, 1 otherwise.
"""

import os
import subprocess
import sys
import tempfile

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SCRIPT = os.path.join(REPO, "scripts", "prepare-release.py")
READ = ["Sources/MutatorRunner/ToolInfo.swift", "README.md", "README.ja.md", "action.yml", "docs", "examples",
        "CHANGELOG.md", "changelog.d"]

# (pull request, merge commit, version, date, {path: (lines only in the pull request, lines only in the script's
# result)}): the lines are matched by a part of their text. A field added to FIELDS that changes a line which the pull
# request left alone adds that line here on both sides: as the pull request has it, and as the script writes it.
REPLAYS = [
    ("#123", "46b207922f52d9e627b08946f54e7a59593e3f0e", "0.21.0", "2026-12-21", {}),
    ("#253", "3a1c4a0f86833d20742a3603d739833a83f5cc08", "0.22.0", "2026-12-24", {
        # Statements about the releases up to a version, rewritten by hand for the new one
        "docs/install.md": (["Releases since 0.22.0 also carry", "Releases up to 0.22.0 are not immutable",
                             "Whether a release is immutable: the release page"],
                            ["Releases after 0.21.0 also carry", "Releases up to 0.21.0 are not immutable"]),
    }),
]


def git(*args, cwd=REPO, check=True):
    result = subprocess.run(["git", "-C", cwd] + list(args), capture_output=True, text=True)
    if check and result.returncode != 0:
        raise SystemExit(f"verify-prepare-release: git {' '.join(args)}: {result.stderr.strip()}")
    return result.stdout


def run(root, *args):
    return subprocess.run(["/usr/bin/python3", SCRIPT, "--root", root] + list(args), capture_output=True, text=True)


def state(root):
    return git("status", "--porcelain", "--untracked-files=all", cwd=root) + git("diff", cwd=root)


def replay(name, merge, version, date, editorial):
    problems = []
    if subprocess.run(["git", "-C", REPO, "cat-file", "-e", f"{merge}^"], capture_output=True).returncode != 0:
        return [f"{name}: {merge[:12]} or its parent is not in this clone (fetch the history of main)"]
    with tempfile.TemporaryDirectory(prefix="verify-prepare-release-") as root:
        paths = [p for p in git("ls-tree", "-r", "--name-only", f"{merge}^", "--", *READ).splitlines() if p]
        archive = subprocess.run(["git", "-C", REPO, "archive", f"{merge}^", "--", *paths], capture_output=True)
        subprocess.run(["tar", "-x", "-C", root], input=archive.stdout, check=True)
        git("init", "-q", cwd=root)
        git("add", "-A", cwd=root)
        git("-c", "user.name=replay", "-c", "user.email=replay@example.invalid", "-c", "commit.gpgsign=false",
            "commit", "-qm", "before", cwd=root)

        preview = run(root, "--version", version, "--date", date)
        if preview.returncode != 0 or state(root):
            problems.append(f"{name}: the preview ended with {preview.returncode} or changed the checkout:"
                            f" {preview.stderr.strip()[:300]}")
        written = run(root, "--version", version, "--date", date, "--write")
        if written.returncode != 0:
            return problems + [f"{name}: --write ended with {written.returncode}: {written.stderr.strip()[:300]}"]
        after = state(root)
        again = run(root, "--version", version, "--date", date, "--write")
        if again.returncode != 0 or state(root) != after or "nothing to change" not in again.stdout:
            problems.append(f"{name}: a second --write changed something or failed ({again.returncode}):"
                            f" {(again.stdout + again.stderr).strip()[-300:]}")
        checked = run(root, "--version", version, "--date", date, "--check")
        # A field added to FIELDS after this release may not be in its tree: that is not a difference
        failed = [line for line in checked.stderr.splitlines()
                  if line.startswith("prepare-release: ") and " is not prepared " not in line]
        if checked.returncode != 0 and (not failed or any(not line.endswith(" found") for line in failed)):
            problems.append(f"{name}: --check ended with {checked.returncode}: {checked.stderr.strip()[:300]}")

        changed = {line[3:] for line in git("status", "--porcelain", "--untracked-files=all", cwd=root).splitlines()}
        expected_changed = set(git("diff", "--name-only", f"{merge}^", merge, "--", *READ).splitlines())
        fragments = {p for p in changed | expected_changed if p.startswith("changelog.d/")}
        if fragments & changed != fragments & expected_changed:
            problems.append(f"{name}: removed {sorted(fragments & changed)} of changelog.d, the pull request"
                            f" {sorted(fragments & expected_changed)}")
        # Every other file that either changed is compared line by line with the merge commit: a file that only one
        # of them changed shows its lines as a difference, unless EDITORIAL explains them
        for path in sorted((changed | expected_changed) - fragments):
            if path == "CHANGELOG.md":
                with open(os.path.join(root, path), encoding="utf-8") as f:
                    if f"## [{version}] - {date}" not in f.read():
                        problems.append(f"{name}: CHANGELOG.md has no ## [{version}] - {date}")
                continue
            theirs = git("show", f"{merge}:{path}").splitlines()
            with open(os.path.join(root, path), encoding="utf-8") as f:
                ours = f.read().splitlines()
            only_theirs = [line for line in theirs if line not in ours]
            only_ours = [line for line in ours if line not in theirs]
            want_theirs, want_ours = editorial.get(path, ([], []))
            for lines, wanted, side in ((only_theirs, want_theirs, "the pull request"),
                                        (only_ours, want_ours, "the script")):
                unexplained = [line for line in lines if not any(part in line for part in wanted)]
                missing = [part for part in wanted if not any(part in line for line in lines)]
                problems += [f"{name}: {path}: only in {side}: {line[:160]}" for line in unexplained]
                problems += [f"{name}: {path}: the edit by hand \"{part}\" is no longer a difference" for part in missing]
        print(f"verify-prepare-release: {name} ({version}): {len(changed)} file(s) changed, "
              + ("as the pull request did" if not problems else f"{len(problems)} problem(s)")
              + (f"; edits by hand left to a person in {', '.join(editorial)}" if editorial else ""))
    return problems


def main():
    problems = []
    for entry in REPLAYS:
        problems += replay(*entry)
    for problem in problems:
        print(f"verify-prepare-release: {problem}", file=sys.stderr)
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main())
