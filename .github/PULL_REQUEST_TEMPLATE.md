<!-- A new option, operator or report format, or support for something other than xcodebuild: please open an issue first (CONTRIBUTING.md, "What to contribute, and how"). -->

Closes #

## What this changes

<!-- What a user or a contributor will notice. -->

## Why

## How it was checked

<!-- A typo or a documentation-only change: write "docs only" and skip the list. Otherwise name the checks that CONTRIBUTING.md lists for this kind of change ("What to run for which change") and paste their result lines. The long checks do not run in CI, so this is the only record. -->

- [ ] `swift build` and `swift test` pass
- [ ] The checks for this kind of change: <!-- which, and the result line of each -->
- [ ] Not run, and why: <!-- for example: no simulator available -->
- [ ] Files that decide whether a change passes: <!-- "none", or why each changed: expected results of fixtures, check scripts, workflows, rules, removed or changed assertions. scripts/changed-gates.py lists them, and CI's job repository-checks warns about them -->

## Does it change anything for existing users?

<!-- Options, config keys, output, exit codes, report formats, stable keys of mutants. "No", or what changes. -->

## Checklist

- [ ] I can explain what this change does and why, whatever tools helped to write it
- [ ] Documentation is updated where behavior, options or output changed (`README.md`, `docs/`). `README.ja.md` too, or a note here that it still needs the same change
- [ ] A file was added to `changelog.d/` for anything a user can notice (`CHANGELOG.md` itself is not edited; see `changelog.d/README.md`)
- [ ] No names, paths or identifiers from private projects in code, tests, fixtures, documentation or commit messages
