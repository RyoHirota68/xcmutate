---
name: change-to-main
description: Take one change to xcmutate from a fresh worktree to a merged pull request - implement, run the unit tests, choose and run the checks that CONTRIBUTING.md asks for (on a GitHub runner), review locally, push once, open the pull request and watch CI. Use when working on an issue or a fix in this repository, for requests such as "fix issue #N", "implement this in xcmutate", "open a PR for this change".
---

# One change, from a worktree to main

For contributors and agents working on this repository. [AGENTS.md](../../../AGENTS.md) and
[CONTRIBUTING.md](../../../CONTRIBUTING.md) are the rules; this is the order in which to apply them. Steps marked
**(maintainer)** need write access to `RyoHirota68/xcmutate`; a contributor from a fork stops before them, and the
maintainer does the rest.

## 1. A worktree of your own

Several changes are often made at the same time on one Mac. Each gets its own worktree and branch, from the newest
`main`:

```bash
git -C <clone> fetch -q
git -C <clone> worktree add -b <branch> <worktrees dir>/<branch> origin/main
cd <worktrees dir>/<branch>
```

Work only there. Do not switch branches in the clone that other work uses.

## 2. Implement, with the unit tests

- Read the code around the change and the documents it affects (`docs/`, both READMEs).
- For anything a user can notice, add `changelog.d/<issue number>.md` with the entry under its heading (`### Added`,
  `### Changed`, `### Fixed` …; `changelog.d/README.md` shows the shape, links from the top of the repository). Do not
  edit `CHANGELOG.md`: CI fails when its `## [Unreleased]` section gets a new line, and two pull requests that edit it
  conflict. `scripts/collect-changelog.py --check` checks the file.
- `swift build && swift test` (1 to 2 minutes, no simulator). Lines `xcmutate: state left behind: …` are expected;
  the last line says whether the tests passed.
- After changing `docs/agent-guide.md` or `.claude/skills/mutation-test-loop/SKILL.md`, run
  `scripts/generate-agent-guide.py`.
- Commit with your own name and address, in English, imperative mood. Do not push yet.

## 3. Choose the checks

```bash
scripts/checks-for-change.py            # what the branch changed since origin/main, and the checks for it
```

It prints these groups: what CI runs anyway, what to run, what must pass on GitHub before the merge (the
regressions), what the release runs, and what needs something outside this repository. The checks under "The release
runs these" (self-mutation, Muter, the fixture with one process per mutant, the generated programs, the public corpus)
are not run for the pull request, and `--names` leaves them out; a change to one of their scripts or fixtures gets
that check under "Run these". It also
names `Sources/` files that only the general row of the table matched: read the table in CONTRIBUTING.md for those,
and add the checks of a narrower row when the change belongs to it. The long checks (fixture, Muter, self-mutation and
the like) are listed only for files that can change a verdict or what a run does; a file whose diff changes only `//`
comments and help or progress text gets none, and the script names it. Never run fewer checks than it lists to save
time; if one cannot be run, the pull request says which and why.

## 4. Run the long checks on a GitHub runner

**(maintainer, or anyone in a fork with Actions enabled)** The workflow `checks.yml` runs the checks by name on a
macOS runner, with a simulator of its own, and writes a line of result for each to the job summary:

```bash
names="$(scripts/checks-for-change.py --names)"
[ -n "$names" ] || echo "nothing to run here: skip this step"
git push origin HEAD:refs/heads/checks/<branch>   # a scratch branch: the pull request's branch is pushed in step 6
gh workflow run checks.yml -f ref=checks/<branch> -f checks="$names"
sleep 10
# Find the run by its title, not as the newest run: other work dispatches checks.yml too
id="$(gh run list --workflow checks.yml --event workflow_dispatch --json databaseId,displayTitle \
      -q '[.[] | select(.displayTitle | startswith("Checks of checks/<branch>:"))][0].databaseId')"
gh run view "$id" --log | grep 'job [0-9]*:'     # the plan: the checks of each job and their minutes
gh run watch "$id" --exit-status                 # in the background; it can take hours
```

- The job summary has a table: each check, passed or FAILED, its minutes and its last line of result, a row as soon as
  its check ends. Quote those lines in the pull request, with the run's link. Logs and reports are in the run's
  artifact.
- When `--names` prints nothing, the change needs no check outside CI: skip this step. Never dispatch with an empty
  list.
- All checks run in one job by default, and a job stops after 350 minutes. The plan job prints the minutes of each job
  and warns above 300: then cancel (`gh run cancel "$id"`) and dispatch again with `-f jobs=2` or `3`. macOS jobs of
  the account run at most five at a time, shared with every other pull request, so do not ask for more jobs than that
  needs.
- The ref must contain `scripts/run-checks.py`: rebase a branch from before it on `main`.
- A scratch branch starts no other workflow, so the checks can run while the review of step 5 goes on. Run them again
  on the final commit if the review changed code that they exercise.

Locally, `scripts/run-checks.py <names>` runs the same, one after another, on a simulator that it creates and deletes,
and prints the same table. On a Mac that other work shares, hold a slot of `scripts/heavy-slot.py` while a long check
runs, taken and released in the shell that runs it (in the background; `acquire` waits for a free slot and a load
average of at most 60, and a slot whose shell ended is free again):

```bash
scripts/heavy-slot.py acquire "<branch> checks" && { scripts/run-checks.py $names; scripts/heavy-slot.py release; }
scripts/heavy-slot.py status                      # who holds the slots
```

For a single check by hand, make a simulator of your own, inside a slot as well:

```bash
# In one command: the simulator is lent only while this shell runs
udid="$(scripts/temp-simulator.sh get --pid $$)" && {   # from the pool of booted simulators when it is on, else a new one
  scripts/verify-fixture.sh "$udid" --select-tests reach --shared-process; result=$?
  scripts/temp-simulator.sh put "$udid"                # back to the pool, or deleted
  (exit $result)                                       # the check's status
}
```

The regressions (`scripts/verify-regressions.sh`) run on GitHub before the merge, in step 7, when the change needs
them. Do not run all of them locally or in another workflow. While working on one fixture,
`scripts/verify-regressions.sh <fixture>` locally.

## 5. Review locally, and fix everything before pushing

Review the whole branch (in Claude Code: `/code-review high`), fix what it finds, run the affected tests again, and
review again until nothing is left. Then amend or add commits.

Each push to a pull request cancels its running CI and starts it again. Push once, when the review is done, not after
each fix.

## 6. Push once and open the pull request

```bash
git fetch -q && git rebase origin/main          # and run the unit tests again if main moved
git push -u origin <branch>
gh pr create --base main --title "<what it does>" --body-file <file>
```

- Follow `.github/pull_request_template.md`: what changes, why, the checks with their result lines (from the job
  summary of `checks.yml` or from your runs), what was not run and why, and whether existing users notice anything.
- `Closes #<issue>` when it closes one. Not a draft.
- The `pre-push` hook checks for private names, local paths and credentials: never skip it with `--no-verify`. Fix what it finds.

## 7. Watch CI

```bash
gh pr checks <number> --watch --fail-fast       # in the background
```

If a check fails, read its log (`gh run view <id> --log-failed`), fix the cause, review the fix, and push once more.
A job that failed with "The job was not acquired by Runner" never ran: there was no runner. Run it again
(`gh run rerun --job <job id>`); it says nothing about the change. `scripts/merge-when-ready.py` (step 8) does this by
itself.

**Regressions (maintainer, or anyone in a fork with Actions enabled).** When `scripts/checks-for-change.py` lists
`regressions` under "must pass before the merge" (a change to what decides a verdict: `Sources/MutatorCore/`,
`Sources/MutatorRunner/`, `Sources/xcmutate/`, `Fixtures/Regression/`), run them on the pushed branch. They are not
part of CI, which does not run them for pull requests:

```bash
sha="$(git rev-parse origin/<branch>)"            # the commit as pushed
last="$(gh run list --workflow regressions.yml --limit 1 --json databaseId -q '.[0].databaseId // 0')"
# Find the new run by its commit and an id above the last one: an earlier run of the branch may be listed first
id=""
gh workflow run regressions.yml --ref <branch> && for _ in $(seq 60); do
  id="$(gh run list --workflow regressions.yml --event workflow_dispatch --json databaseId,headSha \
        -q "[.[] | select(.headSha == \"$sha\" and .databaseId > $last)][0].databaseId // empty")"
  [ -n "$id" ] && break; sleep 5
done
[ -n "$id" ] && gh run watch "$id" --exit-status  # in the background; about 15 minutes when runners are free

No id after five minutes: the dispatch failed or ran another commit (the branch was not pushed, or was pushed
again); look at `gh run list --workflow regressions.yml`.
```

The job `regressions` of that run must pass. Link the run in the pull request. After a later push that changes
what decides a verdict, run them again. A pull request from a fork has no branch here: CONTRIBUTING.md
("Regressions found by reviews") says how a maintainer runs them for it.

## 8. Merge (maintainer)

When the required checks (those of the branch protection of `main`: `linux (swift 6.3)` and `linux (swift 6.4)`) have
passed and no other check of CI failed (`unit-tests` on macOS may still wait for a runner: the pull request quotes
`swift test` on a Mac instead, and the release runs it on its commit), the run of `regressions.yml` has passed if the
change needs it (step 7), and the pull request says what was checked. Nothing runs the regressions on `main` after a
merge, so check before it: if `main` took commits that change what decides a verdict after the commit the branch's
run started from (`scripts/checks-for-change.py --base <the branch's merge base> --head origin/main` lists
`regressions`), rebase and run the regressions again on the rebased branch. Two changes that each passed alone can
fail together.

```bash
git fetch -q && git rebase origin/main && git push --force-with-lease   # only if main moved since
scripts/merge-when-ready.py <number>            # in the background: waits for the checks, then merges
```

`merge-when-ready.py` polls every five minutes, runs again jobs that got no runner, and squash-merges the head commit
it checked, deleting the branch. It waits only for the required checks: start it after the run of `regressions.yml`
has passed, when the change needs one. It stops with the reason (and exit status 1) when a check failed, the pull request
conflicts with `main` or the merge is refused: fix that, push, and start it again. Do not write a loop of your own.

Then check that the issue was closed (`gh issue view <issue>`).

## 9. Clean up

```bash
scripts/temp-simulator.sh delete-mine      # in the worktree, when none of its checks runs: simulators it left behind
cd <clone>
git -C <clone> worktree remove <worktrees dir>/<branch>
git -C <clone> branch -D <branch>
git -C <clone> fetch -q --prune && git -C <clone> pull --ff-only     # if the clone is on main
git push origin --delete checks/<branch>                            # a scratch branch, if you pushed one
```

Delete only simulators that you created (`scripts/temp-simulator.sh delete` refuses others).
