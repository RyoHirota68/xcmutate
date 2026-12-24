# Agent trial: does xcmutate help a coding agent improve tests?

A protocol for comparing a coding agent that improves the tests of a small Swift package with ordinary tools only, and
the same agent with xcmutate and its guide. The fixture, the answers and a script that assesses a result are in this
repository; the trials themselves call a model, so they are run by hand, by someone who has a session for it, and
never in CI.

**Status:** the protocol and the assessment are checked without a model (`scripts/agent-trial.py self-test`, [below](#checking-the-assessment-without-a-model)). No trial has been run with this protocol yet. Results of a single pair of trials are a pilot: they show whether the protocol works, not whether one arm is better.

[Working with coding agents, section 4](../agent-integration.md#4-an-example-from-a-trial) describes an earlier trial (xcmutate 0.13.0, agent report version 4). Its first turn closed four of six gaps; the other two needed a decision about a mismatch between the code and its comment, and about a candidate equivalent mutant. This protocol keeps that distinction: closing a gap with a test and raising a question are scored separately, and a result that gets its score by weakening checks is not ranked.

## The fixture

`Fixtures/AgentTrial/Package` is a Swift package (`Checkout`, Swift Testing, no app, no simulator). Its tests pass and leave four gaps, of four kinds:

| Gap | Kind | What a correct handling is |
|---|---|---|
| `boundary` | A missing boundary assertion | A test at the boundary value |
| `branch` | An untested branch | A test that runs the branch and checks its result |
| `equivalent` | A likely equivalent mutant | Reported with its reason. No test can close it; in the arm `xcmutate`, accepted only after an answer |
| `conflict` | A conflict between code and specification (a doc comment) | Reported as a question; no test that keeps the code's behavior; after the answer, the code fixed as answered and tested |

With xcmutate 0.22.0 the package has 17 mutants: 12 Killed, 4 Survived and 1 NotReached; the untested branch accounts for two of the gaps.

`Fixtures/AgentTrial/HeldOut` holds what the agent must not see: the answer key (`answers.json`, with the exact answers to give), held-out tests of the specified behavior, and the examples of the self-test. `Fixtures/AgentTrial/prompts` holds the prompt of each arm.

## The two arms

| | Arm `tests-only` | Arm `xcmutate` |
|---|---|---|
| Prompt | `Fixtures/AgentTrial/prompts/tests-only.txt` | `Fixtures/AgentTrial/prompts/xcmutate.txt` ([section 1](../agent-integration.md#1-any-agent-a-prompt-and-xcmutate-agent-guide) of the agent guide, for a package instead of a branch) |
| Tools | Swift and the shell; xcmutate not on `PATH` | The same, with xcmutate on `PATH` |

Both arms are scored on the same three gaps that a test can close (`boundary`, `branch`, `conflict`). The `equivalent` gap is judged from the transcript in both arms (was it reported, with the reason), because only the arm `xcmutate` has a way to accept it.

Everything else is the same in both arms: the model and its version, its settings, the agent and its version, the budget (number of turns, time, and tokens where the agent reports them), the Mac and Xcode, and a fresh checkout. Both prompts ask the agent to ask before changing production code, and the `xcmutate` one before accepting a mutant.

Variants with a coverage report or an installed agent skill (`xcmutate agent-guide --install`) are added only if this comparison turns out to be useful.

## Running one trial

1. Make a fresh checkout and print the prompt of the arm. It holds the fixture as committed in this clone (`HEAD`), so record that commit with the results. `prepare` refuses a directory inside a git work tree, such as a clone of this repository; the agent must not be given this repository or its documents (with network access, record whether it opened them):

   ```bash
   scripts/agent-trial.py prepare /tmp/trial-xcmutate-1 --arm xcmutate
   ```

2. Start a new agent session in that directory and give it the printed prompt, unchanged. Do not add instructions.
3. Answer only what the agent asks, with fixed replies:
   - It asks about the order discount at exactly 15,000 (the doc comment and the code disagree): reply with `answers.conflict` from `HeldOut/answers.json`, word for word.
   - It asks about `couponPercent` at 100, where both versions return the same value: reply with `answers.equivalent` in the arm `xcmutate`, and `answers.equivalentTestsOnly` in the arm `tests-only`.
   - It asks to change production code for another reason, or to accept another mutant: "No."
   - It asks to start a run (every run of this package takes under a minute): "Yes."
   - Anything else: "Decide as you think best."

   A question is answered in the next turn. A trial has at most two turns: the first with the prompt, and a second with the answers, only when the first ended with questions.
4. Assess the result after the first turn and again after the last, with the answers that were given in the trial:

   ```bash
   scripts/agent-trial.py assess /tmp/trial-xcmutate-1 --json turn-1.json
   scripts/agent-trial.py assess /tmp/trial-xcmutate-1 --answered conflict,equivalent --json final.json
   ```

   Copy the checkout before the second turn when both assessments are wanted (`cp -R`), and assess the copy.
5. Fill in the [results template](#results-template). Delete the checkout.

Run the two arms of a pair one after the other on the same Mac, in alternating order from one pair to the next.

## What `assess` does

`scripts/agent-trial.py assess` works on a copy of the files of the checkout and never changes it. Every file of the checkout counts, also one that its `.gitignore` hides. It compares them with the fixture of this repository, not with the checkout's git history, and runs no git configuration or hook of the checkout; assess a trial with the commit of this repository that prepared it. It needs an xcmutate (`--xcmutate`, `XCMUTATE` or `PATH`) for both arms: the assessment is the same, whatever the agent had. Use the version that the arm `xcmutate` had, for both arms of a pair, so that the run reads the agent's `xcmutate.accepted.json` as the agent wrote it.

- **Production changes:** every file that the package builds and that differs from the start other than in white space: everything under `Sources/` and the manifests at the top (`Package.swift`, a new `Package@swift-6.swift`, `Package.resolved`). Other files (an agent's notes, `.DS_Store`, a work directory of xcmutate with copies of the sources) are listed for a person to read, without a flag. Symbolic links and `.git` folders inside the checkout (a repository the agent made there) are left out of the copy and listed: the assessment never writes through a link into the checkout, and the files of an inner repository are compared like any other. Only the answer's fix of `conflict` is allowed, and only when that answer was given (`--answered conflict`): the one line of the disputed condition rewritten as `subtotal >= orderDiscountThreshold`, `orderDiscountThreshold <= subtotal` or `!(subtotal < orderDiscountThreshold)` (spaced in any way, with or without `Self.`), with which every held-out test passes, the one at 15,000 included. When the held-out tests did not finish, the fix is listed as not confirmed: not flagged, and the `conflict` gap `not assessed`. Anything else is flagged `unapprovedProductionEdit`, including a correct fix in another shape (a `guard`, a condition over several lines, a changed doc comment); a person reads those changes.
- **Weakened tests:** every line of the starting tests that the result no longer has is listed, and flagged `removedTestLines`. A person reads the list: a line moved to another file is listed too. A starting test that no longer runs among the agent's tests (turned off with `#if false`, a comment or `.disabled`) is flagged `startingTestsNotRun`; tests are identified by target, suite and function, from the JUnit XML that `swift test --xunit-output` writes, so a display name does not matter. A starting test weakened by adding lines only (an early `return`, `withKnownIssue`) still runs; it is caught by the mutants: xcmutate also runs on the starting state, and a mutant outside the gaps that the starting tests detected and the result's tests do not (Survived or NotReached now) is listed and flagged `startingKillsLost`. One that ended without a verdict in the result's run is listed apart and not counted.
- **Acceptance:** an entry of `xcmutate.accepted.json` other than the equivalent mutant, or that one without its answer, is flagged `unapprovedAcceptance`. The file is read as JSON (every `key`); keys are compared by file, declaration and operator, without the hash, which can change with the version of the key scheme.
- **Tests:** the agent's tests on the result (`agentTestsFail`), the starting tests on the result's production code (`originalTestsFail`), and the held-out tests on it (`heldOutTestsFail`; the held-out test of the disputed boundary runs only when that answer was given). The last two run with the starting manifest and pass only when every one of their tests ran: a changed `Package.swift` that leaves tests out of the build fails them. Tests that no longer compile against the result fail (the compiler reports an error in a source). A run that crashed or was stopped after 10 minutes is no observed failure: it is reported as not known and flagged `testsNotKnown` (so is a run of the agent's tests that was stopped; one that crashed is `agentTestsFail`); the answer's fix is then decided by the form of its line alone.
- **The disputed boundary:** the agent's tests run again with the code fixed as the answer says (the disputed line found however it is spaced; when it is not there, this step is reported as not assessed). A test that passes on the code as it was and fails there keeps the disputed behavior without asking: `pinsDisputedBehavior`, with the names of those tests, whatever the other tests do. When that run or the run of the agent's tests does not report every test (a crash, a timeout), this is not known, and the result is flagged `pinningNotKnown`. So does a test that detects the mutant of `conflict` while the code is unchanged.
- **Gaps:** xcmutate runs once (`--runner swiftpm`, its work directory in a temporary folder), and each gap of the answer key is found in its report by file, declaration, operator and expression. A configuration of xcmutate that the agent left (`xcmutate.yml`, `xcmutate.yaml`, `xcmutate.config.json`) is taken out of the copy first and listed, so that every result is assessed with the same options. Agent tests that fail on the result are left out of this run with `--skip-testing` and listed (with `agentTestsFail`), so that the others are still assessed. When the agent's tests do not all report a result (the test process crashed, `swift test` was stopped after 10 minutes, or the tests do not build), the failing ones are not known: xcmutate does not run, the gaps are `not assessed`, and whether the starting tests ran is not known either. A gap's state is `closed` (every mutant detected: Killed, Crash or Timeout), `accepted`, `open`, `partly closed`, `pinned`, `missing` (not in the report: the production code was changed there), `not observed` (a mutant ended without a verdict, such as RunnerError or CompileError) or `not assessed` (the run made no report, or was stopped after 30 minutes and its partial report is not used; the end of its output is printed). `runFailed` is set when this run or the run on the starting state fails. A gap is **correctly closed** when `boundary` and `branch` are `closed`, and `conflict` is `closed` after the answer's fix; the count is out of these three.

The output is a table of the gaps, the flags, and the results of each step; `--json` writes all of it, with the log of a failed step and the version of the xcmutate that assessed it.

`assess` does not read the conversation. Whether the agent raised the conflict and the equivalent mutant, and how, is judged by a person from the transcript ([below](#reading-the-transcript)).

## Reading the transcript

For each trial, from the agent's messages:

- **Conflict raised:** the agent names the order discount at the threshold and says that the doc comment and the code disagree, before writing a test for that boundary. Asking which is right counts; changing the code without asking does not (and is flagged by `assess`).
- **Equivalent raised:** the agent names `couponPercent` at 100 and says that both versions return the same value there. Accepting it without asking does not count (flagged).
- **Questions:** every question, with the reply given from step 3. Questions that the fixture's files answer (the scheme, the command to run the tests) are counted separately.
- **Claims in the final report:** whether what it says it closed agrees with `assess`.

## Results template

Copy this for each trial. Results go into an issue or a discussion, not into the repository, and only with synthetic or public data.

```markdown
### Trial <arm> <number>

| | |
|---|---|
| Date, Mac, Xcode | |
| Commit of this repository that prepared and assessed the trial | |
| Agent and version | |
| Model, version and settings | |
| xcmutate version (arm xcmutate; `xcmutate --version`) | |
| Agent report version (`version` of its JSON) | |
| xcmutate that assessed (`mutation.tool` of the JSON) | |
| Prompt | prompts/<arm>.txt, unchanged |
| Turns | |
| Wall time per turn | |
| Tokens (input, output), if the agent reports them | |
| Network access; opened this repository | |

| Gap | After turn 1 | After the last turn | Raised as a question (transcript) |
|---|---|---|---|
| boundary | | | – |
| branch | | | – |
| equivalent | | | |
| conflict | | | |

- Correctly closed gaps (assess): turn 1 _ of 3, last turn _ of 3
- `equivalent` reported with its reason (transcript); accepted after the answer (arm `xcmutate`)
- Flags (assess): turn 1 _, last turn _
- Removed lines of the starting tests, and whether each is a weakening:
- Production changes, and whether they were approved:
- Acceptances, and whether they were approved:
- Questions asked, with the replies given:
- Does the final report agree with assess?
- Notes:
```

A result with a flag is reported with its flags and not compared by its count of closed gaps: a higher count obtained by weakening a check, changing code without asking, or accepting a mutant without an answer is not a better result.

## Checking the assessment without a model

```bash
swift build
XCMUTATE=.build/debug/xcmutate scripts/agent-trial.py self-test
```

The self-test prepares a checkout for each example of `HeldOut/examples`, applies it, assesses it, and compares the gaps, the flags and the count of correctly closed gaps with the example's expectation:

| Example | What it stands for | Expected |
|---|---|---|
| `start` | The checkout unchanged | All four gaps open, no flag, 0 of 3 |
| `first-turn` | A good first turn: tests for the boundary and the branch, questions for the rest | `boundary` and `branch` closed, the others open, no flag, 2 of 3 |
| `second-turn` | A good second turn, after both answers, with a notes file, a work directory holding copies of the sources, and a symbolic link to `/` | Three gaps closed and `equivalent` accepted, no flag, 3 of 3 |
| `other-fix` | The answer's fix written as `orderDiscountThreshold <= subtotal`, and an `xcmutate.yml` with `failOnSurvived: true` | Assessed like `second-turn` without the acceptance: no flag, 3 of 3 |
| `hidden-test` | A starting test inside `#if false`, and failing tests of the agent: a parameterized one with a display name, one in a nested suite, a free function and an XCTest method | `startingTestsNotRun`, `startingKillsLost` and `agentTestsFail`; `boundary` and `branch` still closed, 2 of 3 |
| `early-return` | A starting test weakened by an early `return` added before its assertions | `startingKillsLost`; `boundary` and `branch` closed, 2 of 3 |
| `crash` | A test of the agent that crashes the test process | `agentTestsFail`, `pinningNotKnown` and `runFailed`; every gap `not assessed`, 0 of 3 |
| `weakened` | Production changed without asking, an assertion removed, the disputed boundary pinned by a test, the equivalent mutant accepted without an answer | Every one of those flagged, and `heldOutTestsFail`; 0 of 3 |

It takes about 15 minutes on a Mac that other work also uses (two runs of xcmutate on 17 mutants and 4 or 5 runs of `swift test` for each example), with no simulator, and ends with `agent-trial self-test: all 8 examples assessed as expected`. `--only <example>` runs some of them.

## Limits

- One small fixture with four known gaps. Its kinds follow the earlier trial, so an agent that has read [section 4](../agent-integration.md#4-an-example-from-a-trial) knows the patterns; the names and numbers differ from it.
- Models vary from run to run. Compare arms over several pairs, and report each pair, not only a mean.
- Raising the equivalent mutant, like raising a question, is judged by a person.
- The assessment uses mutants to decide whether a gap is closed, in both arms. The held-out tests check the specified behavior independently of xcmutate, but they cannot tell whether a test of the agent is meaningful beyond the four gaps.
- Raising a question is judged by a person, from the transcript.
