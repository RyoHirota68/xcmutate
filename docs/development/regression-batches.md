# The minutes behind the regression batches

`.github/workflows/regressions.yml` runs the fixtures of `Fixtures/Regression` in batches, by default two, one macOS
runner each. `scripts/regression-batches.py plan` makes the batches: the longest fixture first, each to the batch with
the fewest minutes so far, by the minutes in its `MINUTES` (a fixture without them counts `FALLBACK_MINUTES`). The
longer batch decides when the run ends. This page describes how those minutes are measured again and when new ones are
adopted. Changing them never changes which fixtures run or what passes: every fixture still runs once, and the job
`regressions` checks that each passed exactly once.

## What the current minutes are

`MINUTES` holds the median minutes of each fixture's own job on `macos-latest` with Xcode 26.6, from the runs of
2026-12-21 and 2026-12-22, when every fixture had a job of its own. Those minutes include each job's checkout and setup.
In batches, a fixture's minutes are only those of its `scripts/verify-regressions.sh`: each batch writes them to
`results-<index>.json`, kept as the artifact `regression-results-<index>` for 14 days.

The first run in batches ([#275](https://github.com/RyoHirota68/xcmutate/pull/275), run 51667835469) planned 40.6 and
40.7 minutes. Its fixtures took 34.0 and 22.9 minutes, without the jobs' setup. Two fixtures without measured minutes,
`FlakyOutsideReach` and `InfectionWitness`, counted 8 minutes each and took 3.0 and 1.5. Planned with that run's own
minutes, the same algorithm gives 28.5 and 28.4 minutes. That figure is in-sample: it uses the minutes of the run it
plans, so it shows the best this algorithm can do for that run, not what new weights would do for the next one.

## The tool

`scripts/regression-minutes.py` has three commands. Only `fetch` uses the network (with `gh`); the others read the
records offline.

```bash
scripts/regression-minutes.py fetch                    # records new runs in .build/regression-minutes/run-<id>.json
scripts/regression-minutes.py weights --map minutes.json > weights.json   # the weight map and the plan before and after
scripts/regression-minutes.py replay                   # each run planned with only the runs before it
scripts/regression-batches.py plan --minutes minutes.json                  # the plan the workflow would make with it
```

- `fetch` records, for each completed run, the plan (from the job `plan`), each batch's results, its job's times,
  runner image and Xcode, and the git tree of each fixture's directory at the run's commit. The artifacts expire after
  14 days, so run it at least that often to keep the history; it keeps the records it has. When a call that a run
  needs fails (a log, an artifact, the trees), it writes nothing for that run, and the next `fetch` tries it again.
- A record counts only when the run was of `main`, succeeded, checked all fixtures, and its plan and results agree: each planned
  fixture once, one passing result with a finite number of minutes (0 or more), the toolchain of each batch known. Failed,
  cancelled and partial runs, runs of one fixture (`fixture` input) and runs whose artifacts expired are listed with
  the reason and left out. A run that was run again counts once. A run of another branch, such as a pull request's,
  may have run a changed tool, so it counts only with `--all-branches`.
- `weights` uses the samples measured on the runner image and Xcode of the newest counted run, and only those of a
  fixture whose directory is the same git tree as at `HEAD` (a fixture not committed there has none) and whose runs in
  `scripts/verify-regressions.sh` (the body of its `fixture_<name>()`) are the same: a fixture that gains or loses runs
  starts again with no samples. A fixture gets the median of its newest 5 such samples when
  there are at least 3; otherwise it keeps its current minutes, or the fallback. A fixture of the records that is no
  longer in the tree (removed or renamed) is left out; a renamed one starts again with no samples.
- `replay` plans each counted run, in its number of batches, with the current minutes and with the weights that the
  runs before it would have given (on the runner image and Xcode of the newest of them, as `weights` does), and measures both plans with that run's own minutes: the longest batch, the
  difference between the batches and the fixture-minutes in all. The run's elapsed time and its batches' queue delay
  are shown apart: they depend on the runners, not on the plan.

## When new minutes are adopted

`replay` ends with one line. It supports new minutes only when the new weights planned at least 3 runs of two or more
batches differently from the current minutes, the longest batch was never longer than with the current minutes in
those runs, and it was shorter in total. A run of one batch, or one that the new weights planned the same way, says
nothing about them and does not count. Otherwise the
current minutes stay.

When it supports them:

1. Run `fetch`, then `weights --map minutes.json` on an up-to-date `main`. Read the document: each fixture's source
   (`measured`, `current`, `fallback`), its samples and their runs.
2. Copy the measured minutes into `MINUTES` of `scripts/regression-batches.py`, and update the comment above it
   (dates, runner image, Xcode, the minutes without the jobs' setup). A map that mixes measured minutes with current
   ones mixes minutes without setup and with it; the measured fixtures then weigh slightly less than the others.
3. Open a pull request with the output of `replay` and the plan before and after. A run of `regressions.yml` on that
   branch uses the branch's copy of `regression-batches.py`, so `scripts/verify-pr.py` does not count it: run the
   regressions on a Mac (CONTRIBUTING.md, "From a branch to `main`", step 5), and compare a hosted run on `main` after
   the merge with the replay.

A run in progress is not affected: the job `plan` runs once per attempt, and "Re-run failed jobs" reuses its batches.
To return to the previous minutes, revert the commit that changed `MINUTES` in a pull request (`git revert <commit>`);
the next run plans with them.

## Results so far

On 2026-12-25 the records hold one run that passes these checks, the run of #275 above, which was of a pull request's
branch and counts only with `--all-branches`; the earlier runs had a job per fixture and no results artifacts, and the
later ones failed or were cancelled. No fixture has 3 samples, so `weights` keeps every current minute and `replay`
has no run that new weights planned differently: the current minutes stay. A hosted comparison of
new minutes waits until `replay` supports them.
