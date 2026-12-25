---
name: change-to-main
description: Take one change to xcmutate from a fresh worktree to a merged pull request - implement, run the unit tests, choose and run the checks that CONTRIBUTING.md asks for (locally in a heavy slot, or on a GitHub runner), review locally, push once, open the pull request, run the regressions when needed and merge with merge-when-ready.py. Use when working on an issue or a fix in this repository, for requests such as "fix issue #N", "implement this in xcmutate", "open a PR for this change".
---

# One change, from a worktree to main

For contributors and agents working on this repository. The rules are in
[CONTRIBUTING.md, "From a branch to `main`"](../../../CONTRIBUTING.md#from-a-branch-to-main), whose steps these
follow, and in [AGENTS.md](../../../AGENTS.md); this skill gives the commands. Steps marked **(maintainer)** need write
access to `RyoHirota68/xcmutate`; a contributor from a fork stops before them, and the maintainer does the rest.

## 1. A worktree of your own

```bash
git -C <clone> fetch -q
git -C <clone> worktree add -b <branch> <worktrees dir>/<branch> origin/main
cd <worktrees dir>/<branch>
```

Work only there. Do not switch branches in the clone that other work uses.

## 2. Implement, with the unit tests

- Read the code around the change and the documents it affects (`docs/`, both READMEs).
- For anything a user can notice, add `changelog.d/<issue number>.md` ([changelog.d/README.md](../../../changelog.d/README.md));
  `scripts/collect-changelog.py --check` checks it. Do not edit `CHANGELOG.md`.
- `swift build && swift test` (1 to 2 minutes, no simulator). Lines `xcmutate: state left behind: …` are expected;
  the last line says whether the tests passed.
- After changing `docs/agent-guide.md` or `.claude/skills/mutation-test-loop/SKILL.md`, run
  `scripts/generate-agent-guide.py`.
- Commit with your own name and address, in English, imperative mood. Do not push yet.
- On a Mac, once the commit is the one you will push (after the rebase of step 4), record the full unit tests for it
  in a heavy slot:
  `scripts/heavy-slot.py acquire "<branch> swift-test" && { scripts/run-checks.py swift-test; r=$?; scripts/heavy-slot.py release; (exit $r); }`.
  `scripts/verify-pr.py` counts the result for that head when the macOS job `unit-tests` gets no runner; another
  commit (a rebase, an amend) makes it stale.

## 3. Choose and run the checks

```bash
scripts/checks-for-change.py            # the checks for what the branch changed since origin/main, with the reasons
names="$(scripts/checks-for-change.py --names)"   # those under "Run these"; empty: nothing to run
```

The script also names `Sources/` files that only the general row of the table matched: read
[the table](../../../CONTRIBUTING.md#what-to-run-for-which-change) for those, and add the checks of a narrower row when
the change belongs to it. Never run fewer checks than it lists to save time; if one cannot be run, the pull request
says which and why.

When `--names` prints nothing, skip the rest of this step: never start `run-checks.py` or dispatch `checks.yml`
with an empty list. Each command below sets `names` again, since a shell does not keep it. Locally, inside a slot of
`scripts/heavy-slot.py`, in the background (the end keeps the checks' exit status):

```bash
names="$(scripts/checks-for-change.py --names)" && [ -n "$names" ] && scripts/heavy-slot.py acquire "<branch> checks" &&
  { scripts/run-checks.py $names; r=$?; scripts/heavy-slot.py release; (exit $r); }
scripts/heavy-slot.py status                      # who holds the slots
```

A change to code of a Swift file under `Sources/` lists `self-mutation`: the tool on the lines that the branch changed,
up to an hour. Each mutant that Survived gets a test that kills it, an `xcmutate accept` entry with the reason it is
equivalent, or its stable key and `Reason: <why>` on one line of the description of the pull request
([CONTRIBUTING.md](../../../CONTRIBUTING.md#the-tool-on-itself)).

For a single check by hand, inside a slot as well, borrow a simulator in the same command:

```bash
scripts/heavy-slot.py acquire "<branch> fixture" && udid="$(scripts/temp-simulator.sh get --pid $$)" && {
  scripts/verify-fixture.sh "$udid" --select-tests reach --shared-process; result=$?
  scripts/temp-simulator.sh put "$udid"                # back to the pool, or deleted
  scripts/heavy-slot.py release
  (exit $result)
}
```

**(maintainer, or anyone in a fork with Actions enabled)** On a GitHub runner instead, when the Mac is loaded. A
scratch branch starts no other workflow, so the checks can run while the review of step 4 goes on:

```bash
names="$(scripts/checks-for-change.py --names)"
if [ -z "$names" ]; then echo "nothing to run: skip this"; else
  sha="$(git rev-parse HEAD)"
  last="$(gh run list --workflow checks.yml --limit 1 --json databaseId -q '.[0].databaseId // 0')"
  # The workflow runs from main and checks out its input ref: name the commit, whose run is titled
  # "Checks of <sha>: …", and take the first such run with an id above the last one. The scratch branch only lets
  # the runner fetch the commit; it is replaced (+) when the review amended or rebased the branch
  id=""
  git push origin +HEAD:refs/heads/checks/<branch> && gh workflow run checks.yml -f ref="$sha" -f checks="$names" && for _ in $(seq 60); do
    id="$(gh run list --workflow checks.yml --event workflow_dispatch --json databaseId,displayTitle \
          -q "[.[] | select((.displayTitle | startswith(\"Checks of $sha:\")) and .databaseId > $last)][0].databaseId // empty")"
    [ -n "$id" ] && break; sleep 5
  done
  [ -n "$id" ] && gh run view "$id" --log | grep 'job [0-9]*:'   # the plan: the checks of each job and their minutes
  [ -n "$id" ] && gh run watch "$id" --exit-status               # in the background; it can take hours
fi
```

The job summary has a row per check; quote those lines in the pull request, with the run's link. Above 300 minutes
in the plan, cancel and dispatch again with `-f jobs=auto` ([CONTRIBUTING.md](../../../CONTRIBUTING.md#what-to-run-for-which-change)).
Run the checks again on the final commit if the review changed code that they exercise.

## 4. Review locally, then push once and open the pull request

Review the whole branch (in Claude Code: `/code-review high`, which follows [REVIEW.md](../../../REVIEW.md)), fix what
it finds, run the affected tests again, and review again until nothing is left. `scripts/changed-gates.py` lists the
changed files that decide whether a change passes; the pull request says why each changed. Then:

```bash
git fetch -q && git rebase origin/main          # and run the unit tests again if main moved
git push -u origin <branch>
gh pr create --base main --title "<what it does>" --body-file <file>
```

Follow `.github/pull_request_template.md`, with `Closes #<issue>`. Not a draft. The `pre-push` hook checks for
private names, local paths and credentials: never skip it with `--no-verify`.

Then watch CI (`gh pr checks <number> --watch --fail-fast`, in the background). If a check fails, read its log
(`gh run view <id> --log-failed`), fix the cause, review the fix and push once more. A job that failed with "The job
was not acquired by Runner" never ran (no runner was free): run a required one again with `gh run rerun --job <job id>`.
Leave one that is not required: a new attempt of a workflow run hides the run's jobs, required ones among them, from
the commit's checks until it ends, and GitHub refuses the merge meanwhile.

## 5. The regressions (maintainer, or anyone in a fork with Actions enabled)

When `scripts/checks-for-change.py` lists `regressions`, run them on the pushed commit:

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
[ -n "$id" ] && gh run watch "$id" --exit-status  # in the background; about 50 minutes with the default two batches when runners are free
```

Instead of `gh run watch`, `scripts/watch-regressions.py "$id" --head "$sha" --retry-unassigned` (from a clone of
`main`, in the background) waits for the run and, when its only problem is a macOS job that got no runner, runs the
failed jobs again (at most twice); it exits 0 when the run passed and 1, with the job's link, for anything else.

No id after five minutes: the dispatch failed or ran another commit (the branch was not pushed, or was pushed
again); look at `gh run list --workflow regressions.yml`. The job `regressions` must pass; link the run in the pull
request. When no macOS runner is free, run them on the Mac instead, on the same commit, and quote the last line:

```bash
scripts/heavy-slot.py acquire "<branch> regressions" && { scripts/verify-regressions.sh --first "$(scripts/checks-for-change.py --regression-first)"; r=$?; scripts/heavy-slot.py release; (exit $r); }
```

`--first` only puts the fixtures that the change most likely breaks first; every fixture still runs.

When they are run again is in [CONTRIBUTING.md](../../../CONTRIBUTING.md#from-a-branch-to-main) (step 5).

## 6. Merge (maintainer)

```bash
git fetch -q && git rebase origin/main          # if main moved since the push: run swift test again, then
git push --force-with-lease                     # (step 5 says when the regressions run again)
# read-only, what evidence is still missing and which rows of the description lack it; from a checkout of
# origin/main (its rules, not the branch's)
<checkout of origin/main>/scripts/verify-pr.py <number> --head "$(git rev-parse HEAD)" --plan --audit-body
# runs what the plan lists as missing on this Mac, in one heavy slot, in this clean worktree at the head (swift-test
# too, when unit-tests gave no evidence for the head); plans again and prints the verification line to paste
<checkout of origin/main>/scripts/verify-pr.py <number> --head "$(git rev-parse HEAD)" --run --checkout "$PWD"
scripts/merge-when-ready.py <number> --head "$(git rev-parse HEAD)"    # in the background, after step 5
```

`--head` names the pushed commit whose checks (and regressions, when step 5 applies) you judged enough; the script
merges only that commit. It waits for the required checks, runs again a required job that no runner took (and then
waits for its workflow run to end), and squash-merges. It stops with the reason when a check failed, the pull request
conflicts with `main` or the merge is refused: fix it as in step 4, rebase if needed, push once more and start it again
with the new head. It also stops, with both SHAs, when the head of the pull request is not the commit given with
`--head` (a push before or while it ran); while GitHub still reports the head from before the push (an ancestor of `--head`,
or any commit while the branch on GitHub already points at `--head`), it waits up to two minutes first. Before starting it again with the new head, look at what the push changed:
when it changes what decides a verdict, run step 5 again first; a clean rebase (no conflict in what decides a verdict
resolved by hand) or a change that does not affect verdicts does not need that
([CONTRIBUTING.md](../../../CONTRIBUTING.md#from-a-branch-to-main), step 5). Do not write a loop of your own. Then check
that the issue was closed (`gh issue view <issue>`).

## 7. Clean up

```bash
scripts/temp-simulator.sh delete-mine      # in the worktree, when none of its checks runs: simulators it left behind
cd <clone>
git -C <clone> worktree remove <worktrees dir>/<branch>
git -C <clone> branch -D <branch>
git -C <clone> fetch -q --prune && git -C <clone> pull --ff-only     # if the clone is on main
git push origin --delete checks/<branch>                            # a scratch branch, if you pushed one
```

Delete only simulators that you created (`scripts/temp-simulator.sh delete` refuses others).
