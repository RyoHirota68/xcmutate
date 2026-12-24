# Auditing the claims of a pull request's description

`scripts/verify-pr.py <number> --head <SHA> --plan --audit-body` adds to the plan of a pull request (CONTRIBUTING.md,
["What to run for which change"](../../CONTRIBUTING.md#what-to-run-for-which-change)) a comparison of what its
description says was checked with the evidence that the plan found for the head. A box can be ticked while the row
still holds a placeholder such as `SELF_MUTATION_RESULT`, quotes a result of an earlier push, or claims that all checks
passed while one is still running. The audit points at those rows, so that the contributor corrects them before asking
for a review and the reviewer does not compare the description with CI by hand.

The audit is advisory. It never changes the plan: its items, its status, `plan_is_a_pass: false` and the exit status are
the same with and without `--audit-body`, and so is the output without it. It makes no request that the plan does not
make: the description comes from the same read of the pull request. It never runs a command of the description, opens
a link or evaluates anything in it, and a result line pasted there never counts as evidence.

## What it reads

Only the section "How it was checked" of [the template](../../.github/PULL_REQUEST_TEMPLATE.md), up to the next
heading of its level or above (its subheadings belong to it), and in it:

- each ticked row of the task list (`- [x]`, or `1. [x]`), with the items nested under it (a list of checks under the template's
  label), and a line that continues the row without an indent right after its last line. A nested item claims the check it starts with (`` - `fixture`: 48 of 48 ``), not a check its prose mentions. An unticked row is a task not done, which claims nothing. A row that
  starts with "Not run" says what was not run and claims nothing either, and neither do the rows nested under it. A
  ticked row nested under an unticked one (a label left unticked) still claims.
- a sentence of the section, in a row or not, that says all checks or jobs passed or are green.

Code fences, quoted lines (`>`) and HTML comments are left out. The response "docs only" (alone, with words after
it, or as a ticked row) claims no check; it is flagged only when the plan selects checks for the change. A ticked row names a check
when it has, in inline code, the check's name (`fixture`) used as a check (in the template's row of checks, at the
start of a nested item, before a colon or a parenthesis, or with a pass in its clause; "documented the new `init`
option" names no check), its script with the options of its command
(`scripts/verify-fixture.sh <UDID> --select-tests reach --shared-process` is `fixture`, the script alone is
`fixture-one-process`, and the script with options of no known variant, such as `--shared-process` alone, names no
check), the names given to `scripts/run-checks.py` (not with `--plan` or `--list`, which run nothing) or to `checks.yml` as
`-f checks="..."`, or `swift test` with any options but `--filter`. In prose it names `swift test`, a required job such
as "linux (swift 6.4)", and the regressions as the check ("regressions passed", "the regressions ran",
"regressions.yml"), not the word ("fixes regressions in the reporter", "covers the regressions reported in #300").

A mention claims no pass when its clause says the check did not pass, was not run or is still to come: "not",
"skipped", "failed", "timed out", "crashed", "no simulator", "will", "later" and similar words between the check and the first "passed" (or "passes",
"green") after it, or anywhere in the clause when no such word follows. "The previously failing `swift test` now
passes" is therefore a claim, and "`fixture` did not pass" is not. So does a parenthesis right after the check
("`fixture` (not run)"), unless a pass follows it ("`fixture` (the new test fails without the fix) passed"), and "no" or "without" right before it ("no regressions"). A clause ends at `.`, `,`, `;`, a
parenthesis and words such as "but". Words inside inline code, such as a pasted "3 tests skipped", are not read for
this, and a result described with "no" ("passed with no new survivors", "no test was skipped", "0 failed", "none failed", "did not fail") and counts of
verdicts ("3 skipped", "3 not reached") are still a pass claim. After a parenthesis right after the check, the clause
goes on ("`fixture` (48 of 48 before the push) was not run" claims nothing). What is said after a list of checks is
said of each of them, and so is what is said before the first: in "`fixture`, `init`: not run" and "Skipped
`fixture` and `init`" neither is claimed. A count of failures other than zero ("2 of 48 failed", "1 failure", also after a comma:
"906 tests, 3 failed") is a failure, and so is a pass that could not be made ("could not get `fixture` to pass"). A
check with a pass of its own after a negated one is still claimed ("did not run `fixture`, `init` passed" claims
`init`). Typographic apostrophes are read as ASCII ones ("didn’t"). Other prose is not read as a claim.

## Findings

Each finding has the row's number in the section (rows are counted from 1, ticked or not), the check and the item of
the plan when they are known, and the evidence and the next step from the plan. `evidence_from` says where the
evidence came from: `GitHub` (a job or workflow run), `local` (a result given with `--local`), both, `person` (a check
that needs one), or `none` when nothing was observed.

| Finding | Meaning |
|---|---|
| `placeholder` | The ticked row still holds a placeholder (`SELF_MUTATION_RESULT`, `<result line>`, `TODO`, `{{...}}`) or nothing after the template's label. Inside inline code only a name such as `SELF_MUTATION_RESULT` counts (`${UDID}`, `<UDID>`, `GITHUB_OUTPUT` and a variable that is given a value, `NAME=...`, belong to commands). The row's claims are still compared with the evidence. |
| `conflicting-result` | The row claims a check whose evidence for the head failed or was cancelled. |
| `stale-evidence` | The only evidence is for another commit, for example the head before a force push. |
| `pending` | The check still runs on the head. |
| `no-evidence` | No result for the head was found. This is not a failure: the check may have passed without a record that the plan can read. |
| `needs-a-person` | The check needs something outside this repository; only a person can confirm it. |
| `unverified` | A check the plan does not need, with no result for the head given with `--local`. |
| `other-commit`, `ambiguous-commit` | The evidence for the head passed, but the row names another commit, or several. A commit after `--since`, `--base`, "since", "onto", "rebased on" or "diff from", also a few words later ("rebased onto
origin/main at <sha>"), is a base of a comparison and is not read as the commit that was tested. |
| `docs-only-claim` | The section answers "docs only", but the plan selects checks for the change (`swift test`, checks to run, the regressions); the finding lists them and those not passed. |
| `broad-claim` | A sentence says all checks passed while items of the plan did not; the finding lists them. "All required checks" is compared with the required checks only; "CI is green", "all CI jobs" and "all jobs" with the required checks and CI's jobs. Items that are no check (the selection, the pull request's state, a check that needs a person) are not compared with such a claim. |
| `supported` | Evidence for the head matches the claim. Listed in the JSON only. |

A commit is a word of 7 to 40 hexadecimal characters with a digit and a letter (or all 40), not the hash at the end of a
mutant's stable key (after `::`), a part of a UUID, nor the value of a variable (`MUTER_COMMIT=<sha>`); `-f ref=<sha>` of `checks.yml` is the commit tested. It belongs to the check mentioned before it in the row (the first check also takes the text before it), so two
checks of one row can name two commits.

A broad claim whose scope has no item in the plan (a base branch that requires no check) is `unverified`; a
`supported` one lists the items it was compared with. When a sentence makes several broad claims, the widest scope
decides. A sentence that leaves checks out ("all other checks passed", "except `fixture`, all checks passed") is not
read as a broad claim. "All checks passed" when every check passed but an item that is no check is not (a check of a
person, the selection, a draft) is `unverified`, with those items. For a broad claim, `evidence_from` names the sources of the items it was compared with.

The audit's own status is `findings`, `clean`, `no-claims` (no ticked row named a check or said that all checks passed:
nothing was compared, which says nothing about the checks), `no-section`, `discarded` (the head changed: the plan has no status for
it, and the audit none either) or `read-changed` (the description or the base changed between the first and the last
read of the pull request: plan again). The base counts as changed when its branch or its commit did, not when other
counters of the repository moved.

## An example

A description whose `fixture` result is from the head before a force push, and whose regressions row was never filled
in. Its section "How it was checked":

````markdown
- [x] `swift build` and `swift test` pass: 906 tests in 89 suites
- [x] The checks for this kind of change: `fixture`, `Fixture check passed: 48 of 48`
- [x] `scripts/verify-regressions.sh`: REGRESSIONS_RESULT
- [ ] Not run, and why:
````

The `unit-tests` job passed on the head, and the fixture result given with `--local` is for the commit before the
push. The plan above the section is the usual one; the section appended to it reads:

```markdown
### Claims in the description (advisory)

4 row(s) read in "How it was checked"; 1 claim(s) match evidence for the head, the rest below. A result pasted in the description is not evidence; a claim without evidence is not a failure.

| Row | Check | Finding | Evidence | Next |
|---|---|---|---|---|
| 2 | run:fixture | **stale-evidence** | stale: a local result for 111111111111, not the head: 48 of 48 | `scripts/verify-pr.py 5 --head 0123456789abcdef0123456789abcdef01234567 --run --checkout <a clean checkout of 0123456789ab>`, which runs them in a slot and plans again; or on a checkout of 0123456789ab: `scripts/heavy-slot.py acquire "#5 fixture" && { scripts/run-checks.py fixture; r=$?; scripts/heavy-slot.py release; (exit $r); }`, its .build/checks/results.json given with --local; or `gh workflow run checks.yml --ref main -f ref=0123456789abcdef0123456789abcdef01234567 -f checks="fixture"` |
| 3 |  | **placeholder** | unresolved: REGRESSIONS_RESULT | replace it with the result line of a run at 0123456789ab, or uncheck the row |
| 3 | merge:regressions | **no-evidence** | missing: no run of regressions.yml on fix and no local result (no result was found for the head; that is not a failure) | `gh workflow run regressions.yml --ref fix`, or `scripts/run-checks.py regressions` (scripts/verify-regressions.sh) in a slot of scripts/heavy-slot.py on a Mac at 0123456789ab, given with --local |
```

The same in `--json`, under `bodyAudit` (one finding shown):

```json
{
 "schema": 1,
 "advisory": true,
 "status": "findings",
 "section": true,
 "docs_only": false,
 "rows": 4,
 "findings": [
  {
   "row": 2,
   "line": 4,
   "check": "fixture",
   "item": "run:fixture",
   "finding": "stale-evidence",
   "claim": "The checks for this kind of change: `fixture`, `Fixture check passed: 48 of 48`",
   "evidence": "stale: a local result for 111111111111, not the head: 48 of 48",
   "evidence_from": "local",
   "next": "`scripts/verify-pr.py 5 --head 0123456789abcdef0123456789abcdef01234567 --run --checkout <a clean checkout of 0123456789ab>`, which runs them in a slot and plans again; or on a checkout of 0123456789ab: `scripts/heavy-slot.py acquire \"#5 fixture\" && { scripts/run-checks.py fixture; r=$?; scripts/heavy-slot.py release; (exit $r); }`, its .build/checks/results.json given with --local; or `gh workflow run checks.yml --ref main -f ref=0123456789abcdef0123456789abcdef01234567 -f checks=\"fixture\"`"
  }
 ]
}
```

Before asking for a review, the contributor runs the fixture check again on the head (or dispatches `checks.yml` with
`-f ref=<SHA>` as the next step says), runs the regressions, and replaces `REGRESSIONS_RESULT` with the result
line of that run, or unticks the row and says under "Not run, and why" when it will run.
