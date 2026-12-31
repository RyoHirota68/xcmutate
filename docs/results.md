# What the results mean and what to do

Every mutant of a run gets one result. This page says, for each result, whether you need to do anything and what. [reports.md](reports.md#result-kinds) has the exact definitions; this page is about the work that follows.

| Result | Is it a problem? | What to do |
|---|---|---|
| Killed, Crash, Timeout | No. A test noticed the change | Nothing |
| **Survived** | **Yes.** Tests ran the changed code and still passed | Add an input or an assertion that tells the change apart ([below](#survived)) |
| **NotReached** | **Yes.** No test runs this code at all | Write a test that calls it ([below](#notreached)) |
| Accepted | No. You recorded it as equivalent | Nothing, unless the tool warns about it ([below](#accepted)) |
| CompileError | No. The change did not compile and was left out | Nothing |
| NotActivated, RunnerError | The tool could not judge the mutant | Look at the run; for NotActivated, also at tests whose path can differ from the baseline's ([below](#notactivated-and-runnererror)) |

Survived and NotReached are the *gaps*. The rest of this page is mostly about them.

## Survived

The tests ran the changed line, and every test still passed. Either no test uses an input for which the change makes a difference, or a test uses one but does not check the result that changes.

For most comparisons and Boolean expressions the report says which of the two it is: the next step starts with "No test input changes this value" (add an input) or "A test input changes this value and no test fails" (add an assertion), and the JSON reports carry `infection` ([reports.md](reports.md#why-a-mutant-survived)).

Start from the line of the report:

```
Sources/Shop/Price.swift:2:11 [Survived] boundary `>` -> `>=`  (isExpensive(_:))
  No test input changes this value. Try price = 100, where `>` and `>=` differ, and assert on the result.
  key: Sources/Shop/Price.swift::isExpensive(_:)::boundary::3cdaf5b521d8a78f
```

1. Read the change: on line 2, `price > 100` became `price >= 100`.
2. Ask which input gives a different result with the change. Here only a price of exactly 100 does.
3. Write a test with that input and an assertion on the result: `#expect(isExpensive(100) == false)`.
4. Run that mutant again to see that the test detects it:

   ```bash
   xcmutate run --only 'Sources/Shop/Price.swift::isExpensive(_:)::boundary::3cdaf5b521d8a78f' <the options of the run>
   ```

   The pull-request comment gives this command with the options of the run filled in, and the JSON report records those options as `reproduction`. To try the test in Xcode first, `xcmutate apply <key>` writes the mutant into your file and `xcmutate show <key>` prints it as a diff ([usage.md](usage.md#show-and-apply)).

Write the test against what the code is supposed to do, not against the mutant. If the expected result is unclear, the gap may be a question about the specification rather than about the tests.

### By kind of change

The kind of change is the operator name in the report (`boundary` above). [operators.md](operators.md) describes all of them.

| Operator | What the change does | What usually catches it |
|---|---|---|
| `boundary` | `>` ↔ `>=`, `<` ↔ `<=` | A test with the value exactly at the boundary |
| `equality-flip` | `==` ↔ `!=` | A test where the two sides are equal, and one where they are not |
| `logical-connector`, `operand-removal` | `&&` ↔ `\|\|`, or one side of `&&` / `\|\|` dropped | A test where one condition is true and the other false, for each condition |
| `condition-negation`, `condition-constant`, `condition-removal`, `guard-removal` | A branch is taken when it should not be, or skipped | A test for each branch, including the early exit of a `guard` |
| `negation-removal`, `boolean-literal`, `return-negation` | A Boolean is flipped | An assertion on the Boolean, or on what depends on it |
| `arithmetic`, `compound-assignment` | `+` ↔ `-`, `*` ↔ `/` | An assertion on the computed value, with inputs for which the two operations differ (not 0 or 1) |
| `bitwise`, `bitwise-assignment` | `&` ↔ `\|`, `<<` ↔ `>>`, or a `~` dropped | An assertion on the computed value, with operands for which the two operations differ: a bit set in only one operand, a shift that is not 0 |
| `decode-if-present-nil`, `decode-wrong-key`, `decode-error-to-nil` | In a hand-written `init(from:)`, a field's value is lost, read from another key, or its decoding error becomes `nil` | An assertion on each decoded property with a payload whose fields have distinct values, and a test that expects an error for a payload with the field missing or of the wrong type |
| `argument-removal` | An argument is left out, so the parameter's default value is used | An assertion on what the setting changes, with a value other than the default |
| `min-max` | `min` ↔ `max` | Inputs whose minimum and maximum differ, and an assertion on the result |
| `return-value`, `implicit-return-value`, `return-case`, `nil-coalescing-default`, `try-optional-nil` | Another value is returned or used | An assertion on the returned value itself, not only that the call succeeds |
| `side-effect-removal`, `closure-statement-removal`, `empty-body` | A call, or the whole body, does nothing | An assertion on the effect of the call: the state it changes, the value it stores, the call on a test double |
| `ternary-swap`, `switch-case-removal` | The other branch, or `default`, is taken | A test for the case that now falls through |
| `loop-control`, `early-return` | A loop stops too early or too late | Input where the loop meets the element that matters, not as the first or last element |
| `normalization-removal` | `lowercased()`, `trimmingCharacters(in:)` and the like are removed | Input that the normalization changes: mixed case, surrounding spaces |
| `collection-method` | `first` ↔ `last`, `hasPrefix` ↔ `hasSuffix`, `min()` ↔ `max()` and the like, or a `filter`, `sorted` or `reversed()` removed | Input whose two ends differ, with an element that the filter drops, or in an order that the sort or the reversal changes |

### A function with several survivors

When the report lists a declaration as *pseudo-tested*, the tests reach it but none of its mutants were detected. That usually means a test calls the function and checks nothing about its result or its effect. One assertion on the result often closes several gaps at once ([reports.md](reports.md#declarations-with-survivors)).

### When no test can tell the change apart

Some mutants are *equivalent*: no input gives a different result. For example, `>` turned into `>=` where both branches return the same value when the two sides are equal. Do not write a test that pins an implementation detail to detect it. Record it with a reason:

```bash
xcmutate accept '<key>' --reason "equivalent: both branches return the same value when a and b are equal"
```

The key and the reason go into `xcmutate.accepted.json` at the root of the repository. Commit it and review it like code ([usage.md](usage.md#accept)). Before you accept a mutant, try once to find the input that tells it apart: a mutant that looks equivalent is often a missing test.

If the code should not be mutated at all, such as debug-only code, leave it out with a comment instead: `// xcmutate:disable-next-line boundary -- reason` ([configuration.md](configuration.md#disable-comments)).

## NotReached

No test executed this code while the tests ran without mutants, so no test could have failed. The mutant was not run.

- Write a test that calls the code. Then run again: the mutants of that code become Killed or Survived.
- If no test can call it (the code runs only in the app's user interface, or on another platform), test the logic in a function that a unit test can call, or leave the code out ([configuration.md](configuration.md#which-files-are-mutated)).
- If nothing calls it at all, it may be dead code.

Several NotReached mutants in one function usually mean one missing test, not several.

## Killed, Crash and Timeout

A test noticed the change: it failed (Killed), the test process crashed (Crash), or the tests did not finish within the limit (Timeout). All three count as detected. There is nothing to do.

Crash is kept apart from Killed because the test process stopped instead of reporting a failed assertion. A crash often comes from a trap in the changed code, such as a force unwrap or an index out of range.

## Accepted

You recorded the mutant as equivalent with `accept`. It counts neither in the score nor as a gap. The tool warns when an accepted mutant is detected now (`acceptedButKilled`) or no longer exists (`staleAccepted`): remove its key from `xcmutate.accepted.json` ([reports.md](reports.md#warnings)).

## CompileError

The change did not compile, so the mutant was removed and the project was built again without it. It is not counted. There is nothing to do.

## NotActivated and RunnerError

The tool could not judge these mutants, so they are not in the score, and the run ends with exit code 7:

- **NotActivated**: the tests passed, as many as in the baseline, but there is no record that the mutant was switched on. Only mutants whose code the baseline reached are run. Either the tests did not reach the code in this run, or the record was not written, a fault of the tool or of the test setup; the tool cannot tell which. A test does not reach the same code in every run when its path depends on something that differs from the baseline's run: random values or the time, or the tests that ran before it in the same process, which differ when the tests are narrowed (`--select-tests reach`) or the mutant runs in a shared process after other mutants (`--shared-process`).
- **RunnerError**: the run could not be judged, even after one retry. For example, the test process ended without a result, or a different number of tests ran than without mutants.

Run those mutants again (`--only <key>`). A NotActivated mutant may then get a verdict or be NotActivated again; neither shows which cause applied. If they keep failing, the warnings of the run and the logs it names say what happened ([reports.md](reports.md#warnings)). A tool fault is worth an [issue](https://github.com/RyoHirota68/xcmutate/issues).

## What score to aim for

The score is the share of mutants that were detected ([reports.md](reports.md#two-scores)). There is no number that a project should reach. Some mutants are equivalent, and some gaps are not worth a test.

A gate that works well in practice is "no new gaps": a pull request fails only when it adds code whose changes the tests miss (`--baseline-report`, [ci.md](ci.md)). Old gaps can then be closed one at a time, starting with the code where a wrong result would hurt most.

A coding agent can do this work too. `xcmutate agent-guide` prints the same procedure for an agent ([agent-integration.md](agent-integration.md)).
