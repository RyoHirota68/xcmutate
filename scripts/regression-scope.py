#!/usr/bin/env python3
"""Whether a pull request needs the regression fixtures (.github/workflows/regressions.yml).

usage: git diff --name-only --no-renames <base> <head> | scripts/regression-scope.py

(Without --no-renames, a file moved from Sources/ into docs/ would be listed under its new path only.)

Prints `run=true` or `run=false` (a line for $GITHUB_OUTPUT), and the reason on standard error.

The fixtures are skipped only when every changed file is one that cannot change a verdict: the list below. Anything
else runs them, a file that is new to the repository included, so that a file left out of the list runs the fixtures
rather than skips them. An empty list of files runs them too.
"""
import sys

# Directories whose files are not part of the tool's build nor of the fixtures
NO_VERDICT_DIRECTORIES = ("docs/", "examples/", "Tests/", "action/", "packaging/", ".github/")
# Files at the top of the repository
NO_VERDICT_FILES = {"action.yml", "LICENSE"}
# A change to this workflow changes how the fixtures are run
ALWAYS = {".github/workflows/regressions.yml"}


def cannot_change_a_verdict(path: str) -> bool:
    if path in ALWAYS:
        return False
    if path.startswith(NO_VERDICT_DIRECTORIES):
        return True
    # Markdown at the top (README, CHANGELOG, CONTRIBUTING, …) and the files named above
    return "/" not in path and (path.endswith(".md") or path in NO_VERDICT_FILES)


def main() -> int:
    paths = [line.strip() for line in sys.stdin if line.strip()]
    needed = [p for p in paths if not cannot_change_a_verdict(p)]
    if not paths:
        print("no changed file was listed: the fixtures run", file=sys.stderr)
        print("run=true")
    elif needed:
        shown = ", ".join(needed[:5]) + (f" and {len(needed) - 5} more" if len(needed) > 5 else "")
        print(f"the fixtures run: {shown}", file=sys.stderr)
        print("run=true")
    else:
        print(f"Not applicable: none of the {len(paths)} changed files can change a verdict; the fixtures are skipped", file=sys.stderr)
        print("run=false")
    return 0


if __name__ == "__main__":
    sys.exit(main())
