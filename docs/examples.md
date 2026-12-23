# Examples on GitHub

Nine pull requests in the public repository [xcmutate-action-test](https://github.com/RyoHirota68/xcmutate-action-test) show what a mutation run gives on a pull request: the warnings on the changed lines, the pull-request comment, the job summary and whether the job passes. Each adds a few lines to a small Swift package (`Shop/`) or iOS app (`App/`) and has a workflow of its own (`.github/workflows/sample<N>.yml`). They are not merged; open them and look at "Files changed", "Checks" and the job summary. Samples 1 to 7 use `uses: RyoHirota68/xcmutate@v0.18.0` on GitHub-hosted runners; 8 and 9 run the tool of 0.18.0 without the action.

| # | Pull request | What it shows | Result |
|---|---|---|---|
| 1 | [Boundary gap](https://github.com/RyoHirota68/xcmutate-action-test/pull/3) | A test that passes with `>` changed to `>=`: one warning on the line, and the pull-request comment (`pull-request-comment: true`) | Survived 1; passes (no gate) |
| 2 | [Untested function](https://github.com/RyoHirota68/xcmutate-action-test/pull/4) | A function that no test runs: *not reached*, with "1 more undetected mutant on this line" in the warning | NotReached 2; passes |
| 3 | [Pseudo-tested function](https://github.com/RyoHirota68/xcmutate-action-test/pull/5) | A test that calls a function and checks nothing: "Reached, none detected (pseudo-tested)" in the comment and the summary | Survived 4; passes |
| 4 | [All detected](https://github.com/RyoHirota68/xcmutate-action-test/pull/6) | Tests that detect every mutant, with `fail-on-survived: true` | Killed 4; passes |
| 5 | [Gate fails](https://github.com/RyoHirota68/xcmutate-action-test/pull/7) | One undetected mutant with `fail-on-survived: true` | Survived 1; fails with exit code 3 |
| 6 | [Accepted equivalent mutant](https://github.com/RyoHirota68/xcmutate-action-test/pull/8) | An equivalent mutant recorded in `xcmutate.accepted.json` with its reason | Killed 1, Accepted 1; passes |
| 7 | [iOS app on a simulator](https://github.com/RyoHirota68/xcmutate-action-test/pull/9) | The app's unit tests on a simulator that the action boots | Killed 1, Survived 1; about 10 minutes |
| 8 | [Linux, swift test](https://github.com/RyoHirota68/xcmutate-action-test/pull/10) | The tool built from the tag in the `swift:6.3` container and run with `--runner swiftpm` (without the action; [ci.md](ci.md#on-linux) shows the action on a Linux runner) | Killed 1, Survived 1 |
| 9 | [Shards and merge](https://github.com/RyoHirota68/xcmutate-action-test/pull/11) | `run --shard 1/2` and `2/2` in a matrix, then `xcmutate merge` of their JSON reports with `--fail-under 80` | Killed 6 (3 per shard); passes |

Every macOS job on GitHub-hosted runners also shows a notice from GitHub about waiting times for macOS arm64 runners; it is not from the tool.

[ci.md](ci.md) describes the action's inputs and the workflows in detail.

### A pull request that changes only tests

[Sample 11](https://github.com/RyoHirota68/xcmutate-action-test/pull/18) adds one test, `#expect(!isExpensive(100))`, and changes no production code. With [`test-only-pull-requests: compare`](ci.md#pull-requests-that-change-only-tests) the action runs `Shop/Sources/Shop/Price.swift` with the tests before and after the pull request: the boundary mutant of `isExpensive(_:)` (`>` → `>=`) is Survived before and Killed after, and the comment says "Detected now, not before: 1". The pull request targets the branch `sample11-base`, which adds only its workflow, so that the pull request changes nothing but the test. Its workflow uses the action from a commit of `main` made before the input was released in 0.20.0.
