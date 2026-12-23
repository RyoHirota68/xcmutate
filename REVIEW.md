# Reviewing a change to xcmutate

For reviews of a pull request or a branch, by a person or by an agent (`/code-review` in Claude Code reads this file
from the default branch). The rules themselves are in [AGENTS.md](AGENTS.md) and [CONTRIBUTING.md](CONTRIBUTING.md);
this file says what a review looks for first and how it reports.

## What a failure means here

Rank findings by what a user would get wrong:

1. **A verdict without its evidence.** A mutant reported as Killed or Survived without what
   [docs/verification.md](docs/verification.md#what-each-verdict-needs) requires, or a path where something that
   was not observed is assumed (a log line, timing, a default) instead of reported as not observed.
2. **A changed stable key** (`StableKey`: `path::declaration::operator::hash`). Accepted files, `--only` and
   `--baseline-report` rely on its shape; a change silently drops what users accepted.
3. **The user's tree or machine changed**: files outside the work copy, the default DerivedData, simulators that
   the run did not create.
4. **Private names, local paths or addresses** in code, tests, fixtures, documents or commit messages.
5. Everything else: crashes, wrong output, documents that no longer match the behavior.

## Read these first

`scripts/changed-gates.py` (and CI's job `repository-checks`, as a warning) lists the files of a change that decide
whether a change passes: expected results of fixtures, check scripts, workflows, the rules for contributors and
agents, and unit tests whose assertions were removed or changed. A change can make its own checks pass by changing
them. For each such file, the pull request must say why it changed; a review reads the diff of each and says whether
the reason holds (a verdict that was wrong before, a check that was too narrow) or whether the check got weaker.

## How to report

- Each finding names the file and line, and the input or state on which it goes wrong.
- Leave out what CI checks already: Markdown links, the shape of `changelog.d/` entries, the generated texts of
  `docs/agent-guide.md`, the table of checks, the pre-push searches, the Linux builds.
- At most five nits (style, wording) per review. More rounds of small fixes cost a CI run each.
