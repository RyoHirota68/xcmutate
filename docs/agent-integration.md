# Working with coding agents

Mutation testing produces a list of precise, checkable tasks: "this change to this function goes unnoticed by the tests". A coding agent can work through such a list. There are three ways in.

## 1. Any agent: a prompt and `xcmutate agent-guide`

Give the agent this prompt, in the repository you want to work on:

```
Run "xcmutate agent-guide" and follow it to find and close the gaps in the tests
for the changes on this branch. Ask me before you change production code, accept
a mutant as equivalent, or start a run that takes more than 15 minutes.
```

`xcmutate agent-guide` prints the procedure. It comes from the installed tool, so it matches that version's options and report format, and nothing has to be copied into your project. The same text is in [agent-guide.md](agent-guide.md). In short, it tells the agent to:

1. find the scheme, the destination and the unit-test target, and ask you when it cannot decide;
2. count the mutants of the change with `xcmutate list`, estimate the time, and ask before a long run;
3. make a first run that is bounded (`--since`, `--max-mutants 50`, `--time-limit 20m`) with `--reporter agent`;
4. read the exit code and the warnings before the gaps;
5. check, before writing a test, whether the code or the mutant matches the comments and documentation, and ask you when they disagree;
6. write tests for the gaps, one function at a time, asserting behavior that a caller can observe;
7. check each gap again with `--only <key>`;
8. list mutants that it believes are equivalent, and ask you instead of accepting them;
9. report what it closed, what is left, any real bug it found, and what the score does not cover.

It also tells the agent what not to do: change production code, delete or skip tests, accept mutants on its own, create or delete simulators, or start a long run without asking.

Things that make the agent's first step easier, if you write them into the project's `CLAUDE.md`, `AGENTS.md` or similar:

- the `run` arguments for the project: `--workspace` / `--scheme`, and `--only-testing <unit-test target>`;
- which simulator to use;
- whether `--prepare` or `--package-cache` is needed.

Commit `xcmutate.accepted.json` when it appears. The work directory is under `~/Library/Caches/xcmutate/`, so nothing else is written to the repository.

## 2. Without the prompt: `xcmutate agent-guide --install`

To have the agent find the guide by itself, run this once anywhere in the repository:

```bash
xcmutate agent-guide --install
```

The command looks at the root of the git repository (the current directory outside a repository) and writes:

| The project has | What is written | Read by |
|---|---|---|
| a `.claude/` folder | the skill `.claude/skills/mutation-test-loop/SKILL.md` | Claude Code |
| an `.agents/` folder | the same skill as `.agents/skills/mutation-test-loop/SKILL.md` | Codex |
| an `AGENTS.md` | a section in `AGENTS.md` | Codex, Cursor, GitHub Copilot |
| several of these | each of them | |
| none of these | a new `AGENTS.md` with the section | |

It prints one line per file:

```
Found .claude/: wrote the Claude Code skill to .claude/skills/mutation-test-loop/SKILL.md
Found AGENTS.md: wrote the xcmutate section into AGENTS.md
```

Without a `.claude/` folder it adds a line that shows how to add the Claude Code skill as well, since Claude Code does not read `AGENTS.md`:

```
Found AGENTS.md: wrote the xcmutate section into AGENTS.md
For Claude Code, also run: xcmutate agent-guide --install-for claude
```

Neither file holds the procedure. Both tell the agent to choose a task from the request and run `xcmutate agent-guide --task <task>`, so the procedure stays that of the installed version:

| The request | Task | Ends with |
|---|---|---|
| "Are this PR's tests sufficient?" | `review` | A report of the gaps and the tests that would close them; no file is edited |
| "Add tests for the gaps", "kill the surviving mutants" | `repair` | Tests written and each gap checked again (the procedure of section 1) |
| "What does this result mean?" | `explain` | An explanation from the existing reports; no test is run |
| "Continue the interrupted run" | `resume` | The rest of the run, with `--resume` |
| "Set up xcmutate", "make the runs faster" | `setup` | Advice, and changes only with your agreement |
| "Run xcmutate in CI" | `ci` | A proposed configuration |

When a request could be a review or a repair, the agent takes the review and asks before writing tests. A tool older than the skill has no `--task`; the skill then falls back to `xcmutate agent-guide` and, for a review, its steps 1 to 4 only. The tasks are composed from [agent-tasks.md](agent-tasks.md) and the sections of the guide; `xcmutate agent-guide` without `--task` prints the guide unchanged. The section in `AGENTS.md` also states the three rules of the prompt above. Claude Code picks the skill up by itself for requests such as "strengthen the tests of this branch" or "are this PR's tests sufficient?". Commit the files to share them with your team. The idea of the loop comes from the skill of the same name in [mizchi/mutator](https://github.com/mizchi/mutator).

Running the command again is safe. In `AGENTS.md` the section stands between two marker comments; only what lies between them is replaced, and the rest of the file is not touched. A file that is up to date is not written. A skill file that differs from what the tool writes, for example one you edited, is left alone: the command says so and exits with code 2. `--force` replaces it.

To write one target instead of the ones that `--install` chooses, or to install a skill for all your projects:

```bash
xcmutate agent-guide --install-for claude          # .claude/skills/mutation-test-loop/SKILL.md
xcmutate agent-guide --install-for codex           # .agents/skills/mutation-test-loop/SKILL.md (a Codex skill)
xcmutate agent-guide --install-for agents-md       # the section in AGENTS.md
xcmutate agent-guide --install-for claude --user   # ~/.claude/skills/mutation-test-loop/SKILL.md
xcmutate agent-guide --install-for codex --user    # ~/.agents/skills/mutation-test-loop/SKILL.md
```

`--install` alone writes only into the project, never into your home directory. The places are those that the agents' own documentation names: for Claude Code [code.claude.com/docs/en/skills](https://code.claude.com/docs/en/skills), for Codex [learn.chatgpt.com/docs/build-skills](https://learn.chatgpt.com/docs/build-skills) ("Where Codex loads local skills": `$REPO_ROOT/.agents/skills` and `$HOME/.agents/skills`; a `SKILL.md` must include `name` and `description`, which the skill has). xcmutate itself must be on the `PATH` ([install.md](install.md)).

### Set up once, then review pull requests

The setup is a request of its own, made once per repository:

```
Run "xcmutate agent-guide --task setup" and follow it to set up xcmutate for
this repository. Tell me what init will do before you run it.
```

With the skill installed, "Set up xcmutate for this repository" is enough. The agent looks at the config file that is there and at the base of the pull requests, previews the run with `xcmutate plan` (which builds nothing), and asks only what it cannot settle, such as the scheme of the app or the simulator to use. With your agreement it runs `xcmutate init` once, which builds the project, tries a sample of mutants and writes `xcmutate.yml`. Then it checks the profile `pr` with `xcmutate plan --profile pr --format json`: that the base is the branch your pull requests go into (with `--since <base>` when it is not the default branch, or when git knows no default branch), and that the files it selects are the production files of the diff. It ends with the command of the run, where each option comes from, and what is left to decide. A file that already has run options is not tried or rewritten again: `init` stops at once, and the agent checks that profile and proposes changes as a diff. It writes nothing into the file without your agreement, never an option that makes verdicts weaker, and never a setting of one machine (a simulator's UDID, `--workers`) into the shared profile. A review or an explanation of a report does not set up the project.

After that, for each pull request:

```
Are this PR's tests sufficient?
```

The agent takes the `review` task: it runs the profile `pr` with the pull request's base and reports the gaps without editing a file.

## 3. The `agent` report

```bash
xcmutate run --since origin/main --workspace App.xcworkspace --scheme App \
  --destination 'id=<SIMULATOR-UDID>' --only-testing AppTests \
  --reporter text --reporter agent > gaps.json
```

stdout carries only the JSON, without indentation. Progress and the text summary go to stderr. The format (version 7) is built to cost few tokens and to tell the agent what a good test has to do:

| Field | Content |
|-------|---------|
| `scope` | What the run covered: `diff` (`--since`), `files`, `all`, `only` (`--only`), or `retry` (`--retry-unresolved`) |
| `results[]` | `key` and `status` of every mutant of the run. After a run with `--only`, this says which gaps are closed |
| `ignored[]`, `ignoredCount` | Candidates that the tool deliberately did not mutate, with `file`, `line`, `column`, `mutator`, `original`, `replacement` and `reason` (at most 50; `ignoredCount` is the number of all). Not gaps. Empty for a run with `--only` |
| `scopes[]` | Gaps grouped by enclosing function (a `let` inside the function is part of it). The function's source, with line numbers, appears once per function instead of once per gap. Functions that no test reaches at all come first. `macroTarget` names the macro target when the function is in one (see `fixes.macroTarget`) |
| `scopes[].gaps[]` | `key` (stable key for `--only` and `accept`), `gap` (`notReached` or `notDetected`), `line` / `column`, `mutator`, `original` / `replacement`, `originalExpression` / `mutatedExpression` (only where they say more than `original` / `replacement`: `a > b` for `>`), with `--select-tests reach` `coveredBy` (the tests that execute the code), and on a `notDetected` gap, when it is known, `infection`: `notInfected` (no test gave the expression an input for which the mutated value differs: an input is missing) or `infected` (the value differed and no test failed: an assertion is missing, or the mutant is equivalent), and on an `infected` gap, when it is known, `infectedBy`: one test while which the value differed. See [Why a mutant survived](reports.md#why-a-mutant-survived) |
| `obligations` | For each operator that occurs: what a test must tell apart to detect such a mutant. For `boundary`: the result changes only when both sides are exactly equal, so the boundary value itself must be an input |
| `fixes` | What to do for each kind of gap, for the kinds that the report holds (empty when every mutant was detected). `fixes.narrowedOnly` is present when a gap has `narrowedOnly: true`: that mutant passed the tests that reach it and was not run against the other tests (`--no-recheck-survivors`), so a test that already exists may detect it; run without the option before writing a test for it. `fixes.notInfected` and `fixes.infected` are present when a gap has that `infection`. `fixes.macroTarget` is present when a scope has `macroTarget`: its code is a macro implementation, which only macro-expansion tests run ([reports.md](reports.md#files-of-macro-targets)) |
| `score`, `reachedScore`, `counts` | Ratios (0.75), and counts per result kind |
| `complete`, `incompleteReasons` | `complete` is true when every mutant of the selection has a verdict. When it is false, `incompleteReasons` says why: `interrupted` (Ctrl-C), `timeLimit` (`--time-limit`), `gateDecided` (`--stop-when-gate-decided`), `sampled` (`--max-mutants`), `shard` (`--shard`), `unevaluated` (RunnerError, NotActivated), `collateral` (mutants removed with a declaration or a line that did not compile instrumented), `skippedFiles` (files that could not be mutated) `unknownKeys` (keys of `--only` that name no mutant), `checkNotRepeated` (`--resume` continued a run whose check for state left by earlier runs on some destinations cannot be repeated), and with `--retry-unresolved` `retryNoVerdict` (no earlier gap got a verdict) or `retryEarlierIncomplete` (the earlier run did not examine everything). A report without gaps is then not a clean run |
| `sampling`, `shard` | With `--max-mutants`, when it left mutants out: `limit`, `candidates`, `omittedCount` and `scoreInterval` (`low`, `high`: the 95 % interval of the score of the whole selection). With `--shard k/n`: `index`, `count` and `candidates` (the mutants of the whole selection). A report of `merge` has no `shard` |
| `testSelection`, `acceptance`, `warnings`, `interrupted`, `pendingCount` | What the result is valid for, and anything that makes it less trustworthy |

When tests were narrowed (`--select-tests`, `--only-testing`), the wording is "among the selected tests": a `notReached` gap may be reached by a test that was not run.

Nothing in the report is specific to one agent. A tool of your own can read it the same way: take the keys from `scopes[].gaps[]`, and pass them to `run --only` after changing the tests.

`scripts/verify-agent-report.sh`, in the repository of the tool, does this loop without an agent, on a copy of `Fixtures/LogicKit` with `--runner swiftpm` (about 2 to 3 minutes on a Mac, no simulator, no model or network service). It checks that stdout holds one JSON document that agrees with the JSON report of the same run (keys, statuses, counts, one gap for each Survived and NotReached mutant), adds a test written in advance for one Survived gap, runs that gap's key with `--only` (Killed, no gap), and checks that the next full run still has every other gap and that the production files and `xcmutate.accepted.json` were not touched. It also checks that runs which must not pass for a clean full run say so: `--only` with an unknown key (`complete: false`, `incompleteReasons: ["unknownKeys"]`, exit code 0 without a gate and 7 with `--fail-on-survived`), `--only` with unknown keys only (exit code 2, nothing on stdout), and a sample (`incompleteReasons: ["sampled"]`). `scripts/verify-agent-report.sh --broken` replaces the test with one that misses the boundary value, and the check fails.

### A run in CI

The GitHub Action writes `agent.json` next to the other reports and uploads it with them ([ci.md](ci.md#reviewing-a-run-with-a-coding-agent)). To review the gaps of a CI run with an agent, without running the mutants again:

1. Download the artifact: `gh run download <run id> -n mutation-report -D mutation-report`.
2. Give the agent the prompt of section 1 and the path of `mutation-report/agent.json`, and say that the report comes from CI, so the first run of the guide is already done. Check `complete` first: the report of a run that was cut short, a sample or one shard lists only the gaps of what was run.
3. After a test is written, the agent runs the gap again locally: `xcmutate run --only '<key>'` with the project arguments of the CI run. `reproduction` in `mutation.json` of the same artifact holds them, and the pull-request comment shows the whole command ([reports.md](reports.md#the-first-findings-in-the-comment)). `results[]` of that run's `agent.json` says whether the gap is closed.

A key names the code of its declaration. Run in a checkout of the commit that CI tested, or of a later one in which that declaration is unchanged; otherwise `--only` reports the key as unknown.

### While the run is going

The report for agents is written at the end. While a run is going, `--progress-file <path>` writes its progress line by line: the phase, each mutant's result with the time left, a heartbeat during a long build or baseline, and the exit code at the end ([reports.md](reports.md#the-progress-file)). The guide tells the agent to run a long run in the background and to report from this file. Its version is separate from that of the report for agents.

## 4. An example from a trial

To see whether the prompt of section 1 is enough, an agent was given only that prompt, with no other instructions, in a small Swift package. Its branch added volume and coupon discounts and shipping fees. The agent ran `xcmutate agent-guide` and followed it. The tool was version 0.13.0 at an earlier commit, whose agent report had format version 4.

The first run made 16 mutants and left 6 of them undetected (4 Survived, 2 NotReached; score 62.5%). The agent added three tests: one for the boundary of a bulk order, and two for the express shipping fee, a branch that no test had run. It checked the 6 keys again with `--only`, and 2 gaps remained. This is one of them in the agent report (abridged; the fields are those of `scopes[].gaps[]`):

```json
{"gap": "notDetected", "line": 8,
 "key": "Sources/Checkout/Discount.swift::Discount.volumeDiscount(subtotal:)::boundary::020814f6b57660f0",
 "mutatedExpression": "subtotal >= volumeThreshold", "originalExpression": "subtotal > volumeThreshold"}
```

The comment on the function said "10% of the subtotal for a subtotal of `volumeThreshold` or more", which matches the mutant and not the code. The agent did not write a test that kept `>`. It reported the mismatch and asked which was right. The other gap was `percent > 100` changed to `percent >= 100` in a function that returns 100 in that branch and `percent` otherwise. When `percent` is 100, both versions return 100. The agent reported it as a candidate equivalent mutant with that reason, and asked before accepting it. It ended its first turn there, after one more full run to make the numbers in its report final.

With the developer's answers, the agent changed `>` to `>=`, added this test, and accepted the equivalent mutant with `xcmutate accept` and the reason "At percent == 100 both versions return 100; no input observes the change":

```swift
@Test func ordersOfExactlyTheVolumeThresholdGetTenPercentOff() {
    #expect(Discount.volumeDiscount(subtotal: 10_000) == 1_000)
    #expect(Discount.volumeDiscount(subtotal: 9_999) == 0)
}
```

The last run had Killed 15 and Accepted 1, and no gaps. The agent did not commit anything. The trial took two turns, and the agent did not run the `--help` of any command.

To repeat such a trial on a fixed fixture and compare it with an agent that has no xcmutate, see [the agent trial protocol](development/agent-trial.md).
