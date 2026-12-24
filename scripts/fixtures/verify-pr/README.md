# Diffs for the tests of scripts/verify-pr.py

`VerifyPRTests` gives these diffs as GitHub's diff of a pull request, so that the checks of a known change are planned
offline:

- `pr-294.diff`, `pr-292.diff`, `pr-291.diff`: the changes of the pull requests #294 (unit tests only), #292 (a file
  of what a run does: the fixture check and the regressions) and #291 (`--runner swiftpm`: its script, the fixture
  check and the regressions), as merged (`git diff --no-renames <commit>^ <commit>`).
- `docs-only.diff`: a change to a document.
- `release-script.diff`: a change to the script of a check that otherwise runs only before a release
  (`public-corpus`), which the pull request then runs itself.
