# The tasks of `xcmutate agent-guide --task`

This file is the original of the procedures that `xcmutate agent-guide --task <task>` prints. `scripts/generate-agent-guide.py` composes each task from the parts below and from sections of [agent-guide.md](agent-guide.md), and compiles the result into the tool. Run it after every change of this file or of the guide. `xcmutate agent-guide` without `--task` prints the guide itself, unchanged.

The lines in HTML comments are the instructions for the script:

- `<!-- part: <name> -->` starts a part that tasks share; `<!-- task: <name> | <summary> -->` starts a task. Each runs to the next such line or to the end of the file.
- `<!-- use: <name> -->` puts a part in its place.
- `<!-- guide: <heading> -->` puts the section of the guide with that heading in its place, from the heading to the next heading of the same or a higher level. `<!-- guide: <heading> | without: <heading>; <heading> -->` leaves out those subsections.

The sections of the guide keep their numbers, so that their references to other steps stay true; the header of each task says so.

<!-- part: header -->
Sections with a number (`## 4. Read the result`) come from the full guide, which `xcmutate agent-guide` prints, and keep its numbers. A step that they name and that this text does not contain belongs to another task: this one does not need it.

<!-- part: common -->
## Rules for every task

Keep these throughout. When a rule and a step seem to conflict, the rule wins.

- Do not change production code. If you find a real bug, do not fix it: report it and ask.
- Do not run `xcmutate accept` on your own. Show the user the candidate and your reason, and ask.
- Do not run `xcmutate apply`: it writes a mutant into the user's file. `xcmutate show '<key>'` shows a mutant and changes nothing.
- Do not start a run that you expect to take more than 15 minutes without asking first.
- Do not create, erase or delete simulators. Use the one the user names. Do not add `--workers` unless the user agrees.
- Do not add `--no-recheck-survivors`, `--trust-shared-survivors` or `--confirm-kills none`. They trade correct results for speed.
- Do not commit, push or open a pull request unless the user asked for it.
- When the request changes on the way (the user now asks you to add the tests), print the procedure of the new task (`xcmutate agent-guide --task repair`) and follow it from its start.

<!-- part: read-only -->
This task changes no file of the repository: no production code, no test, no config file (`xcmutate init` writes one), no accepted file. Reports go to a new folder outside the repository. When the user asks for one of those changes, the task has changed: see the last rule above.

<!-- task: review | Say whether the tests of a change or a pull request are sufficient, without editing a file -->
# xcmutate: review the tests of a change

You are asked whether the tests of a change (a branch, a pull request) are sufficient. Answer with a report: which changed behavior the tests check, which they do not, and which tests would close the gaps. Do not write the tests: that is another task (`xcmutate agent-guide --task repair`), and only the user decides to start it.

<!-- use: header -->

<!-- use: common -->

<!-- use: read-only -->

## A. The change and its base

For a pull request, read its base branch and its head commit (`gh pr view <number> --json baseRefName,headRefOid`, or the page of the pull request). The base of the diff is `origin/<baseRefName>`; fetch it first (`git fetch origin <baseRefName>`). Check that the checkout is at the head commit (`git rev-parse HEAD`). If it is not, say which commit you review, or ask. For a branch without a pull request, the base is the branch it will be merged into (step 1, item 6 below).

## B. Evidence that CI already has

Look for a result of the xcmutate action for this pull request before you run anything: its comment on the pull request (the first line is the hidden `<!-- xcmutate: pull request comment -->`), the job summary, or the artifact of the run (by default `mutation-report`, with `agent.json` and `mutation.json`). `gh run download <run id> -n mutation-report -D <new folder>` downloads the artifact into a folder of its own, outside the repository.

A result is evidence for this review only when all of these hold:

- It is of the commit you review: `commit.sha` of `mutation.json` is the head commit, or, in a `pull_request` workflow, GitHub's merge commit of that head (its second parent, `git rev-parse <sha>^2` once fetched, is the head commit). A result of an older commit is stale: say so and do not give its gaps as the current ones.
- `commit.dirty` is false, and `scope` of `agent.json` is `diff`.
- It is of the diff against the pull request's base. The reports do not record the ref that `--since` was given: read it from the workflow (the action's input `since`, when empty, is the pull request's base branch; a `since`, an `args` or a profile that names another ref replaces it) or from the command in the job's log. If you cannot tell, the result is not evidence for the whole change.
- `complete` of `agent.json` is true. When it is false, the result covers part of the change (`incompleteReasons`): use it for what it covers, and say what it does not cover.

When the evidence holds, go to step 4 below with its `agent.json`, and do not run the mutants again. Otherwise go on with step C.

## C. Count before you run

Count the mutants of the change, as step 2 below says: `xcmutate list --since <base>`.

When it says 0 mutants, find out why before you report:

- The change has only tests (Swift test files, and maybe documents beside them). The tool mutates production code only, so the change has no mutant of its own; that does not mean its tests are sufficient or useless. Say so. Whether the new tests detect more of the production code can be measured by running the production files with the tests before and after the change: `test-only-pull-requests: compare` of the GitHub Action, or `xcmutate test-scope` and `xcmutate compare` (https://github.com/RyoHirota68/xcmutate/blob/main/docs/usage.md#pull-requests-that-change-only-tests-test-scope-and-compare-experimental). Offer it with an estimate, and do not start it before the user agrees.
- The change has production code, but nothing that the tool mutates (declarations only, or kinds of change that are off by default). Name the changed lines; they have not been shown to be tested.

Then run the change bounded, as steps 1 to 4 below say. Leave out the config file (`xcmutate init`): this task writes nothing.

<!-- guide: 1. Find out how to run the project | without: A config file for the repository -->

<!-- guide: 2. Estimate before you run -->

<!-- guide: 3. The first run -->

<!-- guide: 4. Read the result -->

## D. Report, then stop

Report, in this order:

1. The evidence: the CI result you used (its run and commit), or the command you ran; how many mutants (and how many ignored), how long it took, and whether the report was complete (sampled, cut short, mutants not run, stale).
2. What the change does that the tests check: the functions in which every mutant was detected.
3. What the tests do not check: each gap (`notDetected` or `notReached`) with its file, line, key and the behavior that a test would have to tell apart (`obligations[<mutator>]`).
4. The tests you propose, without writing them: for each gap the input and the assertion (`infection` says which of the two is missing: `notInfected` needs an input, `infected` an assertion; `infectedBy` names a test to start from).
5. What was not covered: the reasons of `incompleteReasons`, files not mutated (`excludedChangedFile`, `skippedFile`), and changed lines without a mutant (some kinds of change, among them arithmetic operators, are off by default).
6. Places where the code and its comment or documentation disagree, and mutants that you believe are equivalent, each with the key and the reason. Do not accept them.

Then stop. Do not edit a file, and do not start a longer run, before the user asks. If the user asks you to add the tests, follow `xcmutate agent-guide --task repair`.

<!-- task: repair | Close the gaps by writing tests, and check each gap again -->
# xcmutate: close the gaps in the tests

You are asked to add tests for the gaps that xcmutate finds (surviving mutants), and to check that they are closed. This is the procedure of the full guide (`xcmutate agent-guide`): steps 1 to 8 below, with its rules.

<!-- use: header -->

<!-- guide: Rules -->

- When the request changes on the way (the user asks only for a report, or to explain a result), print the procedure of that task (`xcmutate agent-guide --task review` or `--task explain`) and follow it.

<!-- guide: 1. Find out how to run the project -->

<!-- guide: 2. Estimate before you run -->

<!-- guide: 3. The first run -->

<!-- guide: 4. Read the result -->

<!-- guide: 5. Close the gaps -->

<!-- guide: 6. Check each gap again -->

<!-- guide: 7. Mutants that no test can detect -->

<!-- guide: 8. Finish -->

<!-- guide: Other situations -->

<!-- task: explain | Explain an existing report, without running tests or editing files -->
# xcmutate: explain a result

You are asked what a result of xcmutate means: a report, a gap, a warning, a score, a comment of CI. Answer from the reports that exist. Do not run the tests for it, and do not write tests.

<!-- use: header -->

<!-- use: common -->

<!-- use: read-only -->

## A. Find the reports

Use the report that the user names. Otherwise look in this order: the folder of the reports of the task before (`$OUT`), the artifact or the comment of a CI run (`gh run download <run id> -n mutation-report -D <new folder>`), the text the user pasted. `agent.json` is the report for agents; `report.json` or `mutation.json` is the full JSON report. If you find none, say so and ask; do not make a new run to have one unless the user asks for it.

## B. Is the report about the code in front of you?

- `commit.sha` and `commit.dirty` of the full report say which code it describes. Compare with `git rev-parse HEAD` and `git status --short`. If they differ, find out whether the files of the gaps changed since (`git diff --stat <sha> HEAD -- <files>`), and say that the results describe that commit. A key names the code of its declaration: `xcmutate show '<key>'` says whether it still names a mutant.
- `complete`, `incompleteReasons`, `interrupted` and `pendingCount` of `agent.json` say whether the run examined all of its selection. Explain what is missing. An unfinished run can be continued (`xcmutate agent-guide --task resume`); do not start it before the user asks.

<!-- guide: 4. Read the result -->

## C. Explain

- For a gap, run `xcmutate show '<key>'`: it prints the mutated line as a diff and changes nothing. Explain the change, why no test failed (`gap`, `infection`, `infectedBy`, `coveredBy`), and what a test would have to tell apart (`obligations[<mutator>]`).
- For a warning, use the table of step 4 above. For a score, say what it counts: the mutants that were judged, without the accepted ones ("N accepted" beside it), and only the kinds of change that are on.
- What each result kind means, at length: https://github.com/RyoHirota68/xcmutate/blob/main/docs/results.md.

Then stop. If the user asks for tests, follow `xcmutate agent-guide --task repair`; to continue a run, `--task resume`.

<!-- task: resume | Continue a run that a time limit or an interruption cut short -->
# xcmutate: continue an unfinished run

You are asked to continue a run that stopped before every mutant had a result: its time limit was reached, or it was interrupted.

<!-- use: header -->

<!-- use: common -->

## A. Is there a run to continue?

Read the report of the run (`agent.json`): `interrupted` is true, or `incompleteReasons` holds `timeLimit` or `interrupted`, and `pendingCount` says how many mutants have no result. A run that ended with exit code 130 was interrupted. A run that completed, or one that is only `sampled`, has nothing to continue: `--resume` does not add the mutants that a sample left out. Say so, and ask before you start a new run.

## B. Continue it

Run the same command again, in the same checkout, with `--resume` added, and with new names for its reports: `--json-output "$OUT/report-resumed.json"` and `> "$OUT/agent-resumed.json"`. The shell empties a file that `>` names before the tool starts, so a resume that the tool refuses would otherwise leave the first report empty; keep reading the first reports until the resumed run has ended. The mutants without a result run, and so do the first run's detections (Killed, Crash, Timeout), which are checked again for state left behind; the new report then covers all of them. A different `--time-limit`, or none, is allowed. Estimate the rest as (`pendingCount` + the detections of the first report) × the time per mutant of the first run, and ask first if it will take more than 15 minutes.

The tool refuses to resume (exit code 2) when the tool version, the sources (HEAD, uncommitted changes), the list of mutants, the baseline's test count or an option that decides results changed, and its message says what changed. It also refuses when no unfinished run of this `--root` is found, or when that run finished. Then explain the message to the user. Do not start a new full run in its place without asking: say what it would cover and how long it would take.

<!-- guide: 4. Read the result -->

## C. Report

Report the command, how many mutants ran now and in all, whether the report is complete, and the gaps as step 4 above lists them. Do not write tests for them unless the user asks (`xcmutate agent-guide --task repair`).

<!-- task: setup | Set up xcmutate for a project, or make its runs faster, with advice before changes -->
# xcmutate: set up the runs, or make them faster

You are asked to set up xcmutate for a project, or to make its runs shorter. Give advice first, with what you measured, and change files only when the user agrees: the config file (`xcmutate.yml`) is shared by everyone who works on the repository. The setup is done once; afterwards a pull request is checked with `xcmutate run --profile pr` (the `review` task).

This task is for a request to set up or speed up the runs. A request to review a change or to explain a report does not set up the project: it uses the options found in step 1, and does not run `xcmutate init`.

<!-- use: header -->

<!-- use: common -->

<!-- guide: 1. Find out how to run the project -->

## A. What is there already

Before you propose anything, find out:

- The config file at the root: `xcmutate.yml` (or `.yaml`), or `xcmutate.config.json` of a version up to 0.14. Note whether it has `run` or `profiles`, and which keys of the team it holds (`exclude`, gates, other profiles, comments).
- The base of the pull requests: `origin/` and the branch they are merged into (`origin/<baseRefName>` from `gh pr view --json baseRefName` for an open one, or the default branch, `git symbolic-ref --short refs/remotes/origin/HEAD`, which prints `origin/main`), as `init` writes `since`. It may be another branch than the default one (`develop`, a release branch).
- A preview that builds nothing: `xcmutate plan --since <base> --format json` (with `--profile pr` when the file has that profile). Its `questions` are what is still open, with the `choices` when they are known (several schemes, the destination); its `settings` say where each option comes from. Ask the user only the questions that change how the project runs, such as the scheme of the app or the simulator that may be used, and keep what the project's instructions and the file already settle.

## B. A project without run options: `init` once

- `xcmutate init` builds the project, runs trial mutants for a few minutes (on a large app, longer), and writes `xcmutate.yml` with a `run` object and the profiles `pr` and `nightly`. Tell the user that, and the time if you can estimate it. Run it only when the user agrees. It keeps the file's other keys and comments.
- Run `init` once. `init --dry-run` builds and runs the same trials and only prints the file, so it does not replace `init` as a preview: use `plan` for a preview. When the user wants to see the file before it is written, copy the config file aside first (when there is one, `xcmutate.yml` or `xcmutate.yaml`), run `init`, then show the file and its difference from the copy: nothing is committed, and putting the copy back (or removing a file that `init` created) undoes it. Do not undo it with `git checkout`, which also drops edits of the file that were not committed.
- Give `init` what step 1 found: `--scheme`, `--destination` for an app on a simulator, `--runner swiftpm` for a package that the project runs with SwiftPM, `--prepare '<command>'`, and `--skip-testing` only for tests that the user agrees to leave out. When SwiftPM comes from anything other than the project's instructions (Linux, your session, an error of `xcodebuild`), ask before `init` writes `runner: swiftpm` into the shared file, or leave `init` out and pass `--runner swiftpm` in each command.
- When `init` stops, its message starts with the phase. For `[trial 1 (one process per mutant): baseline]`, the tests fail without mutants: report the failing tests and the next step that the message gives. Do not leave tests out (`--skip-testing`) or change a test to make the baseline pass without the user's agreement.

## C. A project with run options, or with the JSON file of an earlier version

- `init` without `--force` stops before it builds or tries anything and writes nothing. Do not run it again, and do not pass `--force` or move `xcmutate.config.json` to `xcmutate.yml` without asking: the file is the team's. Check the profile that is there with step D instead. A JSON file of an earlier version without `run` and `profiles` has no profile to check: ask the user whether to run `init --force`, which runs the trials, moves its settings into `xcmutate.yml` and removes it.
- When the profile does not fit (another base, a missing option), propose the smallest change of `xcmutate.yml` as a diff, and leave the team's comments, `exclude`, gates and other profiles as they are. Write it only when the user agrees.
- When the user wants the options measured again, run the trials once, as in step B: copy every config file of the root aside (`xcmutate.yml`, `xcmutate.yaml`, `xcmutate.config.json`: those that are there), run `init --force`, and show the user the difference of `run` and `profiles` from the copy. Nothing is committed; when the user does not want it, put the copies back and remove a file that `init` created (with the JSON file of an earlier version, `init --force` writes `xcmutate.yml` and removes the JSON file: two config files at the root stop every run). Do not run `init --dry-run` first and then `init --force`: each runs the trials, which can choose other options the second time, and the minutes are spent twice.

## D. Check the profile against the pull request

After the setup, and for a profile that was there:

1. Run `xcmutate plan --profile pr --format json`.
2. Read `base`. When it is missing (a question of `kind` `base`: when git knows no default branch, `init` writes `since: null`, which asks for the base) or `base.ref` is not the base of the pull request, run `xcmutate plan --profile pr --since <base> --format json`: the command line wins over the profile. Propose that `--since <base>`, in the command, or in the profile when every pull request has that base.
3. Compare `files.mutated` with the Swift files that changed since the merge base, as `--since` counts them: `git -c core.quotePath=false diff --name-only --diff-filter=d $(git merge-base <base> HEAD) -- '*.swift'` (it includes the changes that are not committed) and the untracked ones, `git -c core.quotePath=false ls-files --others --exclude-standard -- '*.swift'`. Leave out the test files (`plan` only counts them, in `files.excludedCounts`) and the files that `files.excluded` names with a reason. The rest must be the same files, but for two kinds that git and `--since` count differently: git lists a file that was only renamed or whose mode alone changed, which has no changed line to mutate, and leaves out a file marked `assume-unchanged` or `skip-worktree`, which `--since` takes when it differs. When the lists differ otherwise, look at the base first; the warning `sinceNoMergeBase` says that the base and HEAD share no commit in the clone (a shallow clone), so the diff holds the base's own later changes too: fetch the history before comparing. A file of `files.skipped` is in both lists: it changed, but cannot be mutated (a syntax error), so tell the user that its lines are not tested by the run. A plan without a base is not a plan of the pull request: never describe a run without `--since` (or a profile's `since`) as one of its changes.
4. Keep everything that belongs to one machine out of the shared profile: a simulator's UDID, `--workers` for this Mac, a local path, a runner that only this environment needs. Give such an option on the command line.

<!-- guide: 2. Estimate before you run -->

<!-- guide: Making a long run shorter -->

## Advice and changes

- To tune a run, measure first: the full report of a run has `durations` (the build, the baselines, the mutants) and `testSelection`, and its warnings say which faster mode was not used and why. Base each proposal on those numbers, and say which ones you used.
- The options and keys are those of the installed version: `xcmutate run --help`, https://github.com/RyoHirota68/xcmutate/blob/main/docs/configuration.md and https://github.com/RyoHirota68/xcmutate/blob/main/docs/speed.md. Propose a change of `xcmutate.yml` as a diff, and write it only when the user agrees.

## Report

Report what you found (project, runner, scheme, destination, the step before the build, the base of the pull requests), what was written or proposed and why, and the result of step D: the command of the run (`run.commandLine` of the ready plan), where each option comes from (`settings`), the base and the files and mutants it selects, the time if `init` measured it (its estimate) and what is still to be decided. Then tell the user how to check a pull request from now on: ask "Are this PR's tests sufficient?" (the `review` task), which runs the profile `pr` with that pull request's base. Do not commit unless the user asked.

<!-- task: ci | Propose a CI configuration that runs xcmutate, or read what CI produced -->
# xcmutate: run it in CI

You are asked to run xcmutate in CI (a GitHub Action, a plain shell step, another CI service), or about a CI run that has it. Propose the configuration first, and write workflow files only when the user asks for them.

<!-- use: header -->

<!-- use: common -->

## A. What CI should run

Find out how the project runs (step 1 below), and what the team wants from the job: a report on every pull request, a gate that fails it (`--fail-on-survived`, `--fail-under`, `--baseline-report`), a comment, a time budget. Take the options from https://github.com/RyoHirota68/xcmutate/blob/main/docs/ci.md (the action's inputs, the shell form, the other services) and https://github.com/RyoHirota68/xcmutate/blob/main/docs/recipes.md. Keep the run options in `xcmutate.yml` (a profile such as `pr`) or in the workflow, not in a list of your own.

- A run on a hosted runner takes longer than on a developer's Mac. Propose a bound (`--max-mutants`, `--time-limit`) and say what a cut-short run reports (`complete: false`).
- A pull request that changes only tests has no mutant of its own; `test-only-pull-requests: compare` of the action compares the tests before and after it.
- Never propose `--no-recheck-survivors`, `--trust-shared-survivors` or `--confirm-kills none` to make the job faster.

<!-- guide: 1. Find out how to run the project | without: A config file for the repository -->

## B. Propose, then apply

Show the workflow (or the change of it) and the config file it uses, with the reason for each option, and what the job costs (the estimate of step 2 of the full guide, `xcmutate agent-guide`). Write the files only when the user agrees, and do not commit or push unless the user asked. To read the result of a CI run for a pull request, follow `xcmutate agent-guide --task review` (step B) or `--task explain`.
