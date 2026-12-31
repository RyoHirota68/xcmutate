# xcmutate: guide for coding agents

You are asked to find and close the gaps in the tests of a Swift / Xcode project with xcmutate. This guide is the full procedure. `xcmutate agent-guide` prints it for the installed version of the tool.

xcmutate makes mutants: copies of the code with one small change each. It runs the tests against each mutant. A mutant that no test detects is a gap. Close gaps by writing tests, one function at a time, and report what is left.

This guide is for the request to add tests. For other requests, print the procedure of the task instead: `xcmutate agent-guide --task review` when you are asked whether a change's tests are sufficient (it ends with a report and edits no file), `--task explain` to explain an existing report without running tests, `--task resume` to continue an interrupted run, `--task setup` to set up or speed up the runs, and `--task ci` for a CI configuration. `xcmutate agent-guide --task repair` prints this procedure.

## Rules

Keep these throughout. When a rule and a step seem to conflict, the rule wins.

- Do not change production code. If you find a real bug, do not fix it: report it and ask.
- Do not write a test that pins behavior which may be wrong. If the code disagrees with its comment, its documentation or its callers, report that and ask (step 5).
- Do not delete, skip or weaken existing tests.
- Do not run `xcmutate accept` on your own. Show the user the candidate and your reason, and ask.
- Do not start a run that you expect to take more than 15 minutes without asking first.
- Do not create, erase or delete simulators. Use the one the user names. Do not add `--workers` unless the user agrees.
- Do not add `--no-recheck-survivors`, `--trust-shared-survivors` or `--confirm-kills none`. They trade correct results for speed.
- Do not commit, push or open a pull request unless the user asked for it.

## 1. Find out how to run the project

Look for instructions first (`CLAUDE.md`, `AGENTS.md`, the README, a CI workflow that calls `xcodebuild` or `xcmutate`) and use what they say. Otherwise find out:

1. What kind of project it is. A `Package.swift` at the root: `--package .`. An `.xcworkspace`: `--workspace <path>`. Only an `.xcodeproj`: `--project <path>`. Exactly one of the three is required.
2. The runner, before the scheme and the destination. A Swift package can also be built and tested with `swift test` instead of `xcodebuild`: `--package . --runner swiftpm`, with no `--scheme` and no `--destination` (the tests run on this machine). Start with it when the project's instructions say so, on Linux (there is no `xcodebuild`), or when you are told that `xcodebuild` cannot test this package here: by the user, by the instructions of your session, or by `xcodebuild` itself (the last bullet). Then leave out items 3 and 4, and do not run `xcodebuild -list`.
   - In every other case keep `xcodebuild`, the default, also when you do not know whether it works on this Mac. A workspace or a project always runs with `xcodebuild`, and so does a package whose tests need iOS (UIKit) or an app.
   - `xcodebuild` itself tells you so only with an error that keeps it from listing, building or starting the tests, from `xcodebuild -list` or from a run with no test named as failing: `Xcode was not found` or `requires Xcode`, or a refusal by a sandbox or a permission (`Operation not permitted`). The same text in the failure of a named test does not count: that test fails. Such an error decides, whatever the exit code: change a package whose tests do not need iOS or an app to `--runner swiftpm`; if the run with `swift test` then fails because of the environment as well, report it, and do not look for a way around it. For a workspace, a project or another package, report the error without changing the runner. Without such an error in the message or the log, every other stop keeps the runner, and you fix the command or report the problem as step 4 says: a compile error, a wrong option (`Check --scheme`), a package that cannot be fetched, `no tests ran`, a baseline that did not end in time, and a failing test. A failing test is never a reason to change the runner: the tests fail under both.
3. The scheme. Run `xcodebuild -list` (in the package directory, or with `-workspace` / `-project`). For a package it is usually the product's name when the package declares exactly one product, and `<package name>-Package` otherwise. A line `IDERunDestination: Supported platforms for the buildables in the current scheme is empty.` in its output is harmless.
4. The destination.
   - Code that does not need iOS (a package, a framework without UIKit): `--destination macOS`.
   - An app, or tests hosted by an app: an iOS simulator, as `--destination <UDID>` (`xcrun simctl list devices` shows the UDIDs). Ask the user which simulator to use. When it is shut down, `run` boots it for the run and shuts it down again at the end; a booted one is left running.
   - These two forms stand for `platform=macOS` and `id=<UDID>`, without the character `=`: some agents' permission checks hold a command for approval when one of its arguments contains `=`. A destination of the project's instructions or of `xcmutate.yml` in another form (`platform=iOS Simulator,name=…`) works as it is.
5. The unit-test target. UI tests are not supported. If the scheme has a UI test target, leave it out with `--only-testing <UnitTestTarget>`.
6. The base of the diff: the branch this work will be merged into, usually `origin/main` or `origin/develop`. If the repository has no remote, use the local branch (`main`).
7. Whether the project needs a step before it builds (for example `xcodegen generate`). If so, pass it as `--prepare '<command>'`. Files that git ignores are not in the tool's work copy; create them in `--prepare` too.

If you cannot decide one of these, ask the user. Do not guess a simulator or a scheme.

### A config file for the repository

If the repository has no config file (`xcmutate.yml`, or `xcmutate.config.json` of an earlier version) with a `run` object or `profiles` yet, and the user agrees to a few minutes of trial runs, run `xcmutate init --yes` once before the first run (with `--destination 'platform=iOS Simulator,name=<device name>'` for an app on a simulator: by its name without an OS version, so that the file works with another simulator runtime (given a UDID, `init` writes the name and the OS version); if your permissions hold that command for approval because of the `=`, ask the user to run it; `--scheme` if there are several, and `--runner swiftpm` for a package that you run with SwiftPM). `init` writes the runner and the faster modes it found into a file that the repository shares: when SwiftPM comes from anything other than the project's instructions (Linux, the user or your session saying that `xcodebuild` cannot test it, or an error of `xcodebuild` as in step 1, item 2), ask the user before you run `init`, or leave it out and pass `--runner swiftpm` in each command. `init` builds, tries a sample of mutants in the default and the faster modes, and writes the options it found to be safe and fastest, with the reasons as comments. Then use `--profile pr` in the commands below, and leave out the options that the profile holds. It never writes a gate or an option that makes verdicts weaker. If the file already has run options, or is `xcmutate.config.json` (which `--force` would replace with `xcmutate.yml`), `init` stops before it builds or tries anything and writes nothing: use the profile that is there, and do not pass `--force` without asking (a JSON file without `run` and `profiles` has no profile: ask the user about `init --force`, which moves its settings into `xcmutate.yml`). `init --dry-run` builds and runs the trials as well, so do not run it before `init` only to see the file. When `init` stops, its message starts with the phase (`[build]`, `[trial 1 (one process per mutant): baseline]`); read the log it names, and for a file missing in the copy run it again with the `--prepare` command that creates the file.

## 2. Estimate before you run

Count the mutants of the change:

```sh
xcmutate list --since <base>
```

Without file arguments, `list --since` looks at the files that `run --since` would mutate. Uncommitted changes count. Give `list` the same `--package` as the run: with a subdirectory (`--package Shop`), both look only at the files below it. The last line gives the totals (`16 mutants, 1 ignored, 3 files`). If it says 0 mutants, tell the user that the change has no code that the tool mutates, and stop.

`xcmutate plan --since <base> --format json` gives the same count before a build, with the files, the settings it found and where each comes from, and the questions that are still open (the scheme, the destination). When its `status` is `ready`, `run.arguments` is the command of the run, one argument per item; pass them without a shell. It never builds or runs anything. Its `estimate` gives the range of the run's time: with `--timing-report <file>`, from the JSON report of an earlier run of the same project with the same runner, destination and modes, else from the table below, or `unknown` with a way to measure. With `--time-limit`, `estimate.budget` says whether the run fits and, if not, offers a command with `--max-mutants` and what it leaves out.

"Ignored" candidates are places that the tool deliberately does not mutate (for example a call that is the return value of its function). They are not gaps. `xcmutate list --since <base> --show-ignored` shows them with the reason, and so does `ignored[]` in `agent.json`.

Estimate the time as mutants × time per mutant, plus the build and two runs of all tests:

| Tests | Time per mutant, one process per mutant |
|---|---|
| A package on macOS, tests under a second | about 2 to 4 s |
| Unit tests hosted by an app on a simulator, tests under a second | about 5 to 11 s |
| A test run that takes longer | at least the time of one run of the tests |

The times include the extra run that follows each detected mutant. By default (`--shared-process auto`) a run with more than a few mutants usually runs them in shared test processes, and then takes a fraction of these times; use the table as an upper bound.

If the estimate is 15 minutes or less, go on without asking, and put the count and the estimate in your final report. If it is more, tell the user the count and the estimate, offer the options of step 3, and wait for an answer.

## 3. The first run

```sh
OUT="$(mktemp -d -t xcmutate)"
xcmutate run --since <base> \
  <--package . | --workspace X.xcworkspace | --project X.xcodeproj> --scheme <scheme> \
  --destination '<destination>' \
  [--only-testing <UnitTestTarget>] \
  --max-mutants 50 --time-limit 20m \
  --reporter agent --json-output "$OUT/report.json" \
  --progress-file "$OUT/progress.jsonl" \
  > "$OUT/agent.json"
```

- `OUT` is a new folder for the reports of this task. `mktemp -d -t xcmutate` is the form of macOS; on Linux, `mktemp` needs a template: `mktemp -d -t xcmutate.XXXXXX`. If your shell does not run the first line, or does not keep `OUT` for the later commands (steps 6 and 7), see [Without a command substitution](#without-a-command-substitution) below.
- With `--runner swiftpm` (step 1), the line with `--scheme` and the `--destination` line become one line, `--package . --runner swiftpm \`: no `--scheme`, no `--destination`. The same holds for every later command of this guide (steps 6 and 7).
- `--since <base>` limits the run to the lines changed since the merge base with `<base>`. Uncommitted changes and untracked files count.
- `--max-mutants 50` and `--time-limit 20m` bound the first run. With more than 50 mutants the tool examines a sample; `sampling` in the report says how many were left out, and `sampling.scoreInterval` the range in which the score of all of them lies (95 %). When the time is up the tool stops and reports what it has; `pendingCount` says how many were not run.
- `agent.json` is the report you read: the gaps, and the result of every mutant by key (`results[]`). `report.json` is the full report; `accept` reads it in step 7. Progress goes to standard error.
- The tool works on a copy of the repository and does not modify the working tree.
- `progress.jsonl` says how far the run is, one JSON object per line. If you expect the run to take more than a few minutes and can run it in the background, do so, and read the last lines of the file every few minutes. Tell the user the phase (`phaseStart`: build, baseline, mutants, final baseline), how many mutants have a result (`index` and `total` of the last `mutant` line) and the time left (`remainingSeconds`). A `heartbeat` line comes when nothing else has happened for a minute; its `hint` says how far a long build or baseline is. The run is over when a `runEnd` line with `exitCode` is there; then read `agent.json`.

### Making a long run shorter

To make a long run shorter, in this order:

1. Name fewer tests: `--only-testing <Target>/<Class>`.
2. Add `--shared-process`: many mutants run in one test process, also where the default (`--shared-process auto`) would decide against it. If it cannot be used, a warning says why and the run goes on without it. When the reason is that the tests do not pass twice in one process, and they are one app-hosted test target on an iOS simulator, use `--launch-directly` instead (experimental): one process per mutant, started without `xcodebuild`. With one or two mutants it is not faster.
3. If one run of all tests takes more than a few seconds, add `--select-tests reach --shared-process`: each mutant runs only the suites that execute it.

When a run takes minutes, add `--reuse` to it and to the later runs: mutants that were already killed are not run again. Make the last run before your report without it.

### Without a command substitution

Some agents' shells refuse or deny a command substitution such as `"$(mktemp …)"`, or keep no variable from one command to the next. Then make the folder in a command of its own, read the path it prints, and write that path, in single quotes, into each later command in place of `$OUT`. The quotes matter: the path can contain spaces. Each block below is a separate call. The path is an example: use the one that `mktemp` printed. The runs are those of a package with `--runner swiftpm`; under `xcodebuild`, replace `--package . --runner swiftpm` with the options of the command above that name the project, the scheme, the destination and the tests (`--only-testing`), and any `--prepare` or `--profile` that you use.

```sh
mktemp -d -t xcmutate
```

(On Linux: `mktemp -d -t xcmutate.XXXXXX`.) It prints a new, empty folder, such as `/tmp/xcmutate.Q1w2E3`. Then:

```sh
xcmutate run --since <base> --package . --runner swiftpm \
  --max-mutants 50 --time-limit 20m \
  --reporter agent --json-output '/tmp/xcmutate.Q1w2E3/report.json' \
  --progress-file '/tmp/xcmutate.Q1w2E3/progress.jsonl' \
  > '/tmp/xcmutate.Q1w2E3/agent.json'
```

Read `/tmp/xcmutate.Q1w2E3/agent.json` (step 4). After you changed a test, check the gaps again (step 6) in the same folder:

```sh
xcmutate run --package . --runner swiftpm \
  --reporter agent --only '<key>' > '/tmp/xcmutate.Q1w2E3/recheck.json'
```

Use the same path wherever this guide writes `$OUT`, also for `accept --report` (step 7) and for later runs. Make a new folder for each task; do not write into a folder of another run. The path belongs to this machine: do not put it into code, commit messages or text for other people. If you delete something at the end, delete only this folder.

If a command is denied by your permissions, respect that. Do not change the permission settings, turn off a sandbox or look for another way around the denial. Only when the denial says that the command could not be checked (because of the substitution), the same command without it is fine; if that is denied too, or a rule or the user denied the command, ask the user.

## 4. Read the result

Check the exit code first.

| Exit code | Meaning | What to do |
|---|---|---|
| 0 | The run completed | Read the report |
| 2 | The tool or the build failed (`[build]`, `[work-dir]`, `[only]`, …) | Read the message and the log it names. Fix the command, or report the problem |
| 3, 4, 5 | A gate failed | These appear only if you passed a gate option (`--fail-on-survived`, `--fail-under`, `--baseline-report`) |
| 6 | The tests fail, or none ran, without any mutant | Stop. Report the failing tests. Do not go on until the tests pass. When no test is named and the log shows that a sandbox or a permission kept `xcodebuild` from starting the tests of a package, see step 1, item 2 |
| 7 | Some mutants could not be run, or, with a gate option, the check for state left by earlier runs was stopped or not repeated (without a gate these end with 0 and `complete: false`) | Read the `workerDropped`, `runnerError`, `timeLimit` and `checkNotRepeated` warnings. This says nothing about the tests. Usually the simulator is the cause; report it. A run stopped in that check (`stoppedCheck` in `mutation.json`) or resumed after it needs a run without `--resume` |
| 64 | The options are wrong | Read the message and fix the command |
| 130 | Interrupted | The report covers what finished. `--resume` with the same options continues |

Then read `complete`, `warnings`, `unevaluatedCount`, `interrupted` and `pendingCount` in `agent.json` before the gaps. When `complete` is false, the report covers only part of the selection, and `incompleteReasons` says why: `interrupted`, `timeLimit`, `gateDecided`, `sampled`, `shard`, `unevaluated`, `collateral`, `skippedFiles`, `unknownKeys` or `checkNotRepeated`; the `warnings` name the files and mutants. Then no gaps does not mean that the selection has none; say so in your report.

| Warning | What it means for you |
|---|---|
| `workerDropped`, `runnerError` | Mutants could not be run. Report what the message says (often a system dialog on the simulator) |
| `hostCrashHandler` | Linux: the host hands crashing processes to a crash handler, which can slow the run and can be why runs without mutants gave no result (the warning does not measure either). A Timeout of that run may come from the load, not the mutant: report it with the way to turn the handler off that the message gives, and run the Timeouts again with `--only` once it is off |
| `stateLeak`, `dependentTests` | A test leaves state behind or does not always pass (`stateLeak` cannot tell which; when the message says that the test process crashed, a test that crashes now and then is as likely as state left behind), or needs another suite to run first. The failure named in the warning is not counted; name the test in your report. A test that does not always pass can also fail by chance in a mutant's run: run again with `--only <key>` the mutants whose `killedBy` (in `results` of the JSON report) contains a test that failed in that run without mutants (the message names up to three; the log it names has all), and those with `killedByIncomplete: true`, whose `killedBy` does not name every failed test, and report a mutant that is not detected again as not confirmed |
| `testSelectionFallback`, `reachSelectionUnavailable`, `sharedProcessUnavailable`, `directLaunchUnavailable` | A faster mode was not used. The run was slower; the results are valid |
| `sampled`, `timeLimit` | The report covers part of the mutants. Say how many were left out. After `timeLimit`, `--resume` can run the rest ("Other situations" below), unless every mutant had a result and the limit stopped the last check: then run again without `--resume` |
| `checkNotRepeated` | The run continued one that was stopped in its check for state left by earlier runs, which `--resume` cannot repeat. The results stand without it and a gate is not confirmed. Run again without `--resume` |
| `unknownKey` | A key given to `--only` no longer exists, because the code it names changed (step 6) |
| `testFilterUnmatched` | An `--only-testing` or `--skip-testing` value matched no test, so the run used other tests than you meant. Fix the value (the first part is the test target) and run again |
| `noReach` | No test runs any of the changed code (or the test process could not write its record). Every gap is `notReached`. Check that the tests you selected are the ones for this code |
| `excludedChangedFile`, `skippedFile` | A changed product file was not mutated. Report it; do not treat the file as covered |

Test files and the package manifest are never mutated; that needs no report.

The gaps are in `scopes[]`, one entry per function:

| Field | Content |
|---|---|
| `file`, `startLine`, `endLine`, `source` | The function, with its source |
| `gaps[].key` | The stable key of the mutant. Use it with `--only` |
| `gaps[].gap` | `notReached`: no test runs this code. `notDetected`: tests run it and still pass |
| `gaps[].line`, `column`, `mutator`, `original`, `replacement` | The change |
| `gaps[].coveredBy` | With `--select-tests reach`: the tests that run this code |
| `gaps[].infection` | On a `notDetected` gap, when known: `notInfected` (no test input changed the value: an input is missing) or `infected` (a test changed the value and nothing failed: an assertion is missing) |
| `gaps[].infectedBy` | On an `infected` gap, when known: one test while which the value differed. Start there: it usually gives the input already; add the assertion on the result. Work that an earlier test left running (a timer, a queue) can make the next test named: check that the named test calls the code |
| `obligations[<mutator>]` | What a test must tell apart to detect this kind of change |
| `counts` | How many mutants had each result |
| `results[]` | `key` and `status` of every mutant of the run |
| `score`, `reachedScore` | Ratios between 0 and 1. Accepted mutants are not counted in them |

## 5. Close the gaps

Work function by function. Read the function, its comments and its existing tests. To see a mutant as code, run `xcmutate show '<key>'`: it prints the mutated line as a diff of the file and changes nothing. Do not run `xcmutate apply`, which writes the mutant into the user's file; step 6 checks your test against the mutant.

**Before you write a test, decide which is right: the code as it is, or the mutant.** A surviving mutant is sometimes the correct version. If a comment, the documentation, the name of the function or its callers say what the mutant does (the comment says "100 or more" and the code tests `> 100`), the code may have a bug. Do not write a test that fixes the current behavior in place. Report the disagreement and ask.

Otherwise:

- `notReached`: add a test that executes the code. Do this first; the other gaps of the function then become `notDetected` or disappear.
- `notDetected`: read `obligations[<mutator>]`. Add the input it describes, or make an existing assertion stricter. For `boundary`, use the boundary value itself as an input. When the gap has `infection`, it says which of the two: `notInfected` needs a new input (an assertion alone cannot help, the value never changed), `infected` needs an assertion on the result in a test that already runs the code (`infectedBy`, when present, names one in which the value differed). If the different value cannot change any result, the mutant is equivalent (step 7).

Write new tests in the same file and style as the existing ones. Tests you write must:

- assert behavior that a caller can observe (a return value, a thrown error, a change of state). Do not assert private state or the order of internal calls;
- fail on the mutated code and pass on the original;
- be named after the behavior, not after the mutant;
- clean up only what they created.

## 6. Check each gap again

```sh
xcmutate run <--package … | --workspace … | --project …> --scheme <scheme> --destination '<destination>' \
  --reporter agent --only '<key>' --only '<key>' > "$OUT/recheck.json"
```

`--since` is not needed here: the keys select the mutants. With `--runner swiftpm`, the first line is `xcmutate run --package . --runner swiftpm \`, as in step 3.

The result of each key is in `results[]` of `recheck.json` (`key`, `status`). A gap is closed when its status is `Killed`, `Crash` or `Timeout`; its key is then gone from `scopes[].gaps[]` as well. Do not match mutants by the `#<number>` of the progress lines: the numbers change from run to run.

After you changed tests for many gaps of one run, you can check all of them at once from its full report instead of naming the keys: add `--retry-unresolved "$OUT/report.json" --json-output "$OUT/recheck-report.json"` to the command above in place of the `--only` options. It runs the Survived and NotReached mutants of that report again, and `retry.entries[]` of `recheck-report.json` says what became of each (`detected`, `stillUndetected`, `noCurrentMatch`, `inconclusive`). It refuses file arguments, `--since`, `--only`, `--max-mutants` and `--shard`, also from a profile (exit code 64): leave out `--profile pr` when its profile holds one of them. A gap without a current match is not closed. When the earlier run did not examine all of its selection (a sample of `--max-mutants`, a time limit), the recheck ends with exit code 7 and `retryEarlierIncomplete` in `incompleteReasons`: the gaps it lists were rechecked, and the mutants that run never examined are still unknown.

If a gap is still there, the test does not tell the two versions apart. Change the input or the assertion instead of adding similar tests.

A key names the code as it was. After that product code has changed, the key no longer exists: the run warns `unknownKey`, and stops with exit code 2 when none of the keys exists. The gap is not closed by that. Run step 3 again to get the current gaps and keys.

## 7. Mutants that no test can detect

Some mutants are equivalent: no input tells them apart from the original. Example: `>` changed to `>=` where both branches return the same value when the sides are equal.

Do not write a test that pins an implementation detail to kill such a mutant. List it in your report with the key and the reason why no input can observe the change, and ask the user. If the user agrees:

```sh
xcmutate accept '<key>' --reason "<why no input can observe it>" --report "$OUT/report.json"
```

Write the reason in words, without the character `=`: "when percent is 100, both branches return 100", not "at percent == 100". Some agents' permission checks hold a command for approval when one of its arguments contains `=`; a reason without it keeps the reason from causing that. The key of a mutant inside an operator function (`static func ==`, `>=`, `+=`) contains `=` itself; if such an `accept` is held, ask the user to run it. The operators are not needed in the reason: with `--report`, the entry also records the location and the change (`>` to `>=`).

This writes `xcmutate.accepted.json` at the root of the repository, a file meant to be committed. To check that it took effect, run step 3 again: `counts` shows `Accepted`, and the key is gone from the gaps. The mutant is still run, and its progress line says `Survived (accepted)`. An accepted mutant is left out of the score, so say "N accepted" beside any score you report.

If you are not sure that a mutant is equivalent, report it as undecided.

## 8. Finish

Before you report, and also before you stop to ask a question, run step 3 once more without `--reuse`, so that the numbers you give are current. After the user has answered, run it again only if code or tests changed since.

Report, in this order:

1. The run: the command, how many mutants (and how many ignored), the estimate and how long it took, and whether the report was complete (sampled, cut short, mutants not run).
2. Gaps closed, with the tests you added or changed (file and test name).
3. Gaps left, each with its location and why it is left.
4. Places where the code and its comment or documentation disagree. You did not write tests for them and did not fix them.
5. Mutants you believe are equivalent, each with the key and the reason. Ask whether to accept them.
6. Warnings that the user should act on.
7. What the score covers. It counts only the mutants that the tool makes. Some kinds of change are off by default, among them arithmetic operators (`+`, `-`, `*`, `/`), so a changed line without a mutant has not been shown to be tested. Name such lines if the change has them.

Tell the user that `xcmutate clean` removes the tool's work directory. Do not run it yourself.

## Other situations

The steps above are the loop on a branch. For these, do as follows.

- The run stopped before every mutant had a result: `--time-limit` was reached (a `timeLimit` warning, `pendingCount` above 0) or the run was interrupted (exit code 130). Run the same command again with `--resume`: the mutants without a result run, and so do the detections of the first run (they are checked again for state left behind), and the report then covers all of them. A different `--time-limit`, or none, is allowed. The tool refuses to resume (exit code 2) when the sources or an option that decides results changed; then make a new run. Ask first if the rest will take more than 15 minutes.
- The user asks for the whole repository, or for some files instead of a diff. Count first with `xcmutate list <files>`, naming only product files: `list` also makes mutants in test files that it is given. A run without `--since` and without file arguments mutates every Swift file that git knows, minus the tests; a run with file arguments mutates those files. Estimate the time as in step 2, tell the user the count and the estimate, and propose a run bounded by `--max-mutants <n>` (a sample chosen by the stable keys, the same in every run) or by `--time-limit <duration>`. Do not start it before the user agrees.
- A Swift package on Linux, or one that `xcodebuild` cannot test: `--runner swiftpm`, as in step 1.
- The user wants to read the results in a browser: add `--report html:"$OUT/mutation.html"` and give the user the path. The page loads its viewer from a CDN, so opening it needs network access. Selecting a mutant there shows its stable key with a **Copy key** button.

For other tasks, such as gates in CI, a GitHub Action or a run split across machines, point the user to https://github.com/RyoHirota68/xcmutate/blob/main/docs/recipes.md, which lists the options for each task. The rules above still apply to any option you take from it.
