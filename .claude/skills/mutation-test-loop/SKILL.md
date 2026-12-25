---
name: mutation-test-loop
description: Mutation testing with xcmutate for Swift / Xcode projects (iOS apps, packages). Use to judge whether the tests of a branch or pull request are sufficient ("are this PR's tests sufficient?", "このPRのテスト十分？"), to close the gaps it finds by writing tests ("kill the surviving mutants", "テストの抜けを直して"), to explain or continue an xcmutate result ("この結果どういう意味？"), and to set up its runs or its CI.
---

# Mutation testing (xcmutate)

The procedures are kept in the tool, so that they always match the installed version. Choose the task from the request, then run `xcmutate agent-guide --task <task>`, read all of its output and follow it.

| The request | Task |
|---|---|
| Whether the tests of a change are sufficient, a review of a pull request's tests ("are this PR's tests sufficient?", "このPRのテスト十分？") | `review` |
| Add tests for the gaps, kill surviving mutants, strengthen the tests of a branch ("テストの抜けを直して") | `repair` |
| What a report, a gap, a warning or a score means ("この結果どういう意味？") | `explain` |
| Continue a run that a time limit or an interruption cut short | `resume` |
| Set up xcmutate for the project, or make its runs faster | `setup` |
| Run xcmutate in CI, or change how CI runs it | `ci` |

When a request could be `review` or `repair`, take `review`: it ends with a report and edits no file. Start `repair` only when the user asks for tests to be written.

- If `xcmutate` is not found, tell the user how to install it (`brew install RyoHirota68/tap/xcmutate`, or `docs/install.md` of its repository) and stop.
- If the tool does not know `--task`, it is older than this skill: run `xcmutate agent-guide` and follow it. For a `review` or `explain` request, follow only its steps 1 to 4 and then report; do not edit a file. Ask the user to update the tool.
- If the tool does not know `agent-guide`, ask the user to update it.
- If the project has notes on how to run xcmutate (in `CLAUDE.md` or similar: the scheme, the simulator, `--prepare`), use them in step 1 of the procedure.

Three rules hold even before you have read the procedure: do not change production code, do not run `xcmutate accept` without asking, and do not start a run that you expect to take more than 15 minutes without asking.
