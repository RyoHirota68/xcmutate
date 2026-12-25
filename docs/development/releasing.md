# Releasing

How a version of xcmutate is published. The maintainer does this; contributors only add their entry as a file of
`changelog.d/` in their pull request ([changelog.d/README.md](../../changelog.d/README.md)).

A release is a version tag `v<x.y.z>` on `main`. The tag starts the `Release` workflow
(`.github/workflows/release.yml`), which checks that the tag is the version of the sources, runs the unit tests, builds
the universal archive with `scripts/make-release.sh`, and attaches nine files to a GitHub release:
`xcmutate-<version>-macos-universal.tar.gz`, `xcmutate-<version>-linux-x86_64-swift6.3.tar.gz`,
`xcmutate-<version>-linux-x86_64-swift6.4.tar.gz`, `xcmutate-<version>-linux-x86_64.tar.gz` (the same as the one for
6.3, under the name of 0.20.0), their `.sha256` files and the Homebrew formula `xcmutate.rb`. It takes about 15 to 20
minutes.

Before it creates the release, the job `attest` attests the build provenance of the four archives with
`actions/attest` (signed by the run, bound to each file's digest, naming the tag as the source ref) and checks each
with `gh attestation verify`, as a user would ([install.md](../install.md#where-an-archive-was-built)). It is the only
job that can sign; the jobs that run the unit tests and build the archives cannot. It also checks that a
changed archive is refused. A release must therefore run on its tag: a run started by hand is started on the tag
(`gh workflow run release.yml --ref v<version>`), and a run on another ref stops. Every job checks out the commit
that the provenance names, and a release is built on GitHub-hosted runners only: the input `runner` and `CI_RUNNER`
can name a self-hosted runner for a dry run. A dry run attests its own files too,
to check the job; they name a branch, and the job checks that they do not pass as the files of the release.

Before that, three build jobs start together on the commit of the run. The job `build`, on macOS, checks the tag and
the runner as above, runs the unit tests, and builds and checks the universal archive and the formula with
`scripts/make-release.sh`. The job `linux-archive` builds one Linux archive per toolchain with
`scripts/make-linux-release.sh`, in the `swift:6.3` and in the `swift:6.4` container. Each installs its archive with the action's install step (which
must choose the archive of its toolchain and key its cache by the toolchain) and runs the action's run step with it on the package Shop of
[example 8](../examples.md) (a checkout pinned by commit): Killed 1 and Survived 1, or the release is not published.
`ci.yml` runs the same Linux jobs on every pull request, without uploading anything. The script runs only on Linux
x86_64. A failed Linux job does not stop the macOS one, which then runs to its end for nothing.

When all three have passed, the job `assemble` (`scripts/assemble-release.py`, with permission only to read) gathers
their artifacts and checks them before anything is signed: each artifact must hold exactly its files (the macOS
archive, its `.sha256` file and the formula; the archives for 6.3 with and without the toolchain in their names; the
archive for 6.4; each with its `.sha256` file), with no file missing, none extra and none in two artifacts. Every
`.sha256` file must name its archive and match it, every archive must read to the end as a gzip tar and hold
`xcmutate`, `LICENSE` and `THIRD_PARTY_NOTICES.md` in its own directory, the archive without a toolchain must hold
the same executable as the one for 6.3, and `xcmutate.rb` must be what `scripts/make-formula.sh` writes for the
macOS archive. Anything else stops the run before `attest`. `scripts/verify-assemble-release.py` runs the script on
missing, extra, conflicting and damaged files (CI runs it on every pull request).

The job `publish` (`scripts/publish-release.py`) uploads the nine files to a draft release of the tag and publishes
the draft only when it holds exactly those files, each with the digest of the file that the run built, and when the
built files pass the checks below that need no published release (the `.sha256` files, the formula and `gh attestation
verify`): a release with immutable releases enabled cannot be changed once it is published, so it must not be
published without its files. It never creates the tag (the tag must be on GitHub, on the commit of the run) and never
changes a published release.
What a run finds decides what it does:

- no release of the tag: it creates the draft, uploads the files, checks them and publishes it;
- a draft (a run that stopped before publishing): it replaces the files that differ, removes those that are not the
  release's, checks them and publishes it;
- a published release with all nine files (a run that failed later, at the tap): it uploads nothing and goes on;
- a published release without all of them: it stops. Make the next patch version.

Then it downloads the files of the published release and checks them as a user would: the `.sha256` files, the SHA-256
of the macOS archive in the formula, `gh attestation verify` for the tag on each archive (and a changed copy must
fail), and, when the release is immutable, `gh release verify` and `gh release verify-asset` on each archive (and a
changed copy must fail; it waits up to a minute for GitHub's release attestation). When the release is not immutable,
it warns. The tap gets the formula of the published release. A dry run does not reach this job;
`scripts/verify-publish-release.py` runs the script against a fake `gh` (CI runs it on every pull request).

Immutable releases are a setting of the repository (Settings → General → Releases, "Enable release immutability"). It
applies to releases published after it is enabled; a release published before keeps what it was.

A dry run builds and checks every archive of a branch without a tag and without creating a release:
`gh workflow run release.yml --ref <branch> -f dry_run=true`. Run it after changing `release.yml` or the scripts it
calls.

## Steps

1. **A release pull request.** On a branch from `main`, with no uncommitted change in the files below:

   ```bash
   scripts/prepare-release.py --version <version> --date <date of the tag>           # preview: changes nothing
   scripts/prepare-release.py --version <version> --date <date of the tag> --write   # writes the files
   scripts/prepare-release.py --version <version> --date <date of the tag> --check   # checks the result
   ```

   The preview prints a unified diff of every file that `--write` would change, the files of `changelog.d/` that it
   would remove, the lines left for review and a draft title and body of the pull request (`--draft <file>` saves
   them); it writes nothing. It reads the current version from `ToolInfo.version` in
   `Sources/MutatorRunner/ToolInfo.swift` and changes only the places that name the version a user types or sees,
   each found by the text around it: `ToolInfo.version`, the note at the top of both READMEs, sample output in the
   READMEs and `docs/getting-started.md`, the pins of the action and the examples of the input `version` in
   `action.yml`, `docs/ci.md`, `docs/getting-started.md` and `examples/workflows/`, `VERSION=` in `docs/install.md`,
   and the release to install in `examples/ci.sh` and `examples/ci-services/`. The changelog goes through
   `scripts/collect-changelog.py` on a temporary copy: the entries of `changelog.d/`, after the items of a
   `## [Unreleased]` section if `CHANGELOG.md` still has one, go into `## [<version>] - <date>` under their headings,
   and `--write` removes the files (`scripts/collect-changelog.py` alone prints the section without changing
   anything).

   It refuses before writing anything when the version is below the current one (the same version prepares it again),
   when the tag `v<version>` exists (in the clone or on `origin`), when the date is not a date or is before that of
   the latest version in `CHANGELOG.md`, when an entry of `changelog.d/` is malformed, when a file it would change or
   remove has uncommitted changes, and when a field holds a version that is neither the current nor the new one (a
   pin that an earlier release missed: fix it by hand). A second run with the same arguments changes nothing. It
   never commits, pushes, tags, opens the pull request or publishes anything.

   What stays for a person, listed by the preview and in the draft:
   - **Historical text.** Every other line that names the current version (`CHANGELOG.md`, `changelog.d/`, `Tests/`,
     `Fixtures/` and `scripts/fixtures/` left out) is listed as `review: <path>:<line>` and not changed: a
     measurement made with an earlier version keeps its version, and so does a compatibility note ("a map of <version>
     or earlier"). Two statements of `docs/install.md` about the releases up to a version ("Releases since … also
     carry", "Releases up to … are not immutable") are listed as `kept`; when the release changes what they say,
     edit them by hand. A field that the script no longer finds in its file is listed as `missing`; a new kind of
     place that names the version is added to `FIELDS` in the script, and `scripts/verify-prepare-release.py` (below)
     then names each line that it changes and that an earlier release pull request left alone: list those lines in
     its `REPLAYS`.
   - **The changelog's wording.** Read the section and edit its wording, order and headings in `CHANGELOG.md` if
     needed: the draft shows it as collected.
   - **The pull request.** The draft follows the template, lists the files and fields changed, and leaves the checks
     of step 2 unticked until their results for the pull request's commit are there.

   `scripts/verify-prepare-release.py` replays two release pull requests that were made by hand,
   [#123](https://github.com/RyoHirota68/xcmutate/pull/123) and [#253](https://github.com/RyoHirota68/xcmutate/pull/253),
   from history (CI's job `changelog` runs it): the script changes the same lines of the same files, and what it
   leaves to a person is the two statements of `docs/install.md` in #253 and the wording and order of both changelog
   sections. A pull request merged after this one adds its file to `changelog.d/` too: step 4 collects it.
2. **Checks.** `scripts/prepare-release.py --version <version> --date <date of the tag> --check`,
   `swift build && swift test`, `scripts/verify-action.sh`,
   `scripts/verify-time-limit.sh`, `scripts/verify-fixture.sh <UDID> --select-tests reach --shared-process` on a
   simulator of your own (every expectation, N of N), and `scripts/make-release.sh`. Put the result lines in the pull
   request; merge it when CI has passed. The checks that take hours come in the next step, on the merged commit.
3. **The regressions and the checks that take hours.** On the merged `main`, before the tag:
   `gh workflow run regressions.yml --ref main`
   (`scripts/verify-regressions.sh` for each fixture on GitHub's runners, in batches; they are not part of CI). Its job
   `regressions` must pass. When a macOS job of the run got no runner, `scripts/watch-regressions.py <run id> --head <candidate SHA>
   --retry-unassigned`, from a clone of `main`, runs its failed jobs again, and stops at anything else or when `main`
   moved ([CONTRIBUTING.md](../../CONTRIBUTING.md#time-on-githubs-runners)). Note the commit it checked (`gh run view <id> --json headSha`): the tag goes on that
   commit. If it fails, stop the release and find the pull request that broke it: the run's log names the fixture,
   the runs linked from the pull requests merged since the last release say which passed alone, and a run on a
   branch at an older commit of `main` narrows it down. Merge the fix into `main` (its entry goes straight into the
   new version's section of `CHANGELOG.md`, not into `changelog.d/`) and run this step again.

   **The checks that take hours**, on the same commit, which pull requests do not run
   ([CONTRIBUTING.md](../../CONTRIBUTING.md#before-a-release)): self-mutation on what changed since the last release
   (each pull request that changed `Sources/` also ran it on its own lines; the release still runs it on the whole diff),
   the Muter fixtures both ways, the fixture with one process per mutant and with `--shared-process` with their
   reports compared, the generated programs and the public corpus:

   ```bash
   gh workflow run checks.yml -f ref=<the commit> -f base=v<previous version> -f jobs=auto \
     -f checks="$(scripts/checks-for-change.py --release-names)"
   ```

   (or `scripts/run-checks.py --base v<previous version> $(scripts/checks-for-change.py --release-names)` on a Mac
   with a simulator runtime). `jobs=auto` takes 1 to 3 jobs from the checks' estimated minutes
   ([CONTRIBUTING.md](../../CONTRIBUTING.md#what-to-run-for-which-change)), and the plan job's log gives the estimates
   and the reason; `scripts/run-checks.py --plan auto <names>` prints the same before the dispatch. Every check of the
   job summary must pass. Self-mutation runs in one job and has its 350
   minutes; `StableKey.swift` alone takes about two hours. When the release changed many lines of the files that decide
   verdicts, leave it out of the workflow's checks and run it on a Mac, which has no such limit:
   `scripts/run-checks.py --base v<previous version> self-mutation`. A run that was cut short (the Mac slept, the
   shell was closed, Ctrl-C) is continued in the same worktree with `scripts/run-checks.py --resume self-mutation`: it
   runs the same selection in the same work directory, builds and runs the baseline again, and runs only the mutants
   that have no result yet. It refuses when HEAD or the tag moved, and the tool refuses when its inputs changed
   ([usage.md](../usage.md#interrupting-and-resuming)); then run it again without `--resume`. A run cut short is never
   a passed check, whatever its exit code: the result line says `INCOMPLETE` and how many mutants have a result. To
   split the run by file, give each part its own directory, so that the parts do not overwrite each other's reports
   and journal: `SELF_MUTATION_OUT=.build/self-mutation-<part> scripts/self-mutation.sh --since v<previous version>
   <files>`, continued with `SELF_MUTATION_OUT=… scripts/self-mutation.sh --resume`. That script ends with 0 whatever
   survives; judge each part as the check does with `scripts/run-checks.py --judge-self-mutation
   .build/self-mutation-<part>`, which fails on a Survived, on an exit code other than 0, and on a part that is not
   complete; a part whose files changed no line with a mutant since the tag has nothing to judge and passes. On a Mac that others share, each part runs inside its own slot of
   `scripts/heavy-slot.py` taken with `--class background`, which leaves the last slot to pull requests
   ([CONTRIBUTING.md](../../CONTRIBUTING.md#what-to-run-for-which-change) has the command). Instead of a split by
   file, `scripts/self-mutation-queue.py run <dir> --parts <n> -- --since v<previous version>` splits the mutants
   into n shards that workers take as background slots become free, and `scripts/self-mutation-queue.py merge <dir>`
   judges the merged result; [#305](https://github.com/RyoHirota68/xcmutate/issues/305) has the measurements.
   `scripts/release-readiness.py --self-mutation-dir <dir>/merged` validates a merged result with the manifest that
   `merge` writes and fails one with a Survived, but does not count a passing one until a merged run of a release
   diff has agreed with a whole run (`scripts/self-mutation-evidence.py compare`,
   [#362](https://github.com/RyoHirota68/xcmutate/issues/362)): run the release's self-mutation as one run. If one fails, stop the release: the check's
   log and the reports in the run's artifact say what differed, and `git log --oneline v<previous version>..<the
   commit>` lists the pull requests to look among (those that changed the files the check is about first). Merge the
   fix and run this step again, with the regressions.

   **CI on the same commit.** Pull requests can be merged before `unit-tests` on macOS ran
   ([CONTRIBUTING.md](../../CONTRIBUTING.md#from-a-branch-to-main), step 6), so every job of `ci.yml`, `unit-tests`
   among them, must have passed on the commit of the tag: `gh run list --workflow ci.yml --commit <the commit>`, or `gh workflow run ci.yml --ref main`
   when the run of the push is missing or was cancelled. If it fails, stop the release as above.
   **What is still missing.** `scripts/release-readiness.py --base v<previous version> --candidate <the full SHA>`
   reads git and the Actions API, changes nothing, and prints for that one commit each item of steps 1 and 3 with its
   evidence and a status: passed, failed, running, incomplete, stale (only on another commit or another base) or
   missing. A run of `checks.yml` counts for the commit that its job checked out (the line `checking <sha>` of its
   log), not for its title or its conclusion: a job that ended without a check's line of result leaves that check
   incomplete, also when the job passed. A failure on the candidate is not hidden by a later pass: once its cause is
   known, the failed jobs of its own run are run again (`gh run rerun <id> --failed`), and their latest attempt
   decides. That works for a run of `checks.yml` given the candidate's full SHA. A run given a branch would check out
   the branch's head again, so a new run given the candidate's SHA takes the place of the rerun: a later pass there
   replaces the branch run's failure on the candidate; until then the failure stays in the report. A listing of runs or a
   log of a job that cannot be read whole keeps the report from being ready (its warning says which). The report ends with the time left (the estimated minutes of what has yet to
   start, as machine time and as the longest job; `--now <the planned tag time>` measures what is running from then)
   and the commands that would start what is missing; it never starts them. Results of `scripts/run-checks.py` on a
   Mac count with `--local .build/checks/results.jsonl` of a worktree at the candidate, and a directory of
   `scripts/self-mutation.sh` with `--self-mutation-dir <dir>`, judged as the check judges it; a part of a run split
   by file, a shard or a sample is reported as incomplete until merged parts can be validated
   ([#264](https://github.com/RyoHirota68/xcmutate/issues/264)). `scripts/verify-regressions.sh` on a Mac leaves no
   record that it can read: the regressions count only from `regressions.yml`. The tag waits until every line passed.
4. **The tag.** On the commit of step 3, the merged `main`. `changelog.d/` must hold only its README there: an entry
   of a pull request merged after the release pull request is collected into the same section with
   `scripts/prepare-release.py --version <version> --date <the same date> --write` in a small pull request (it adds
   the new items after those of the section, keeps the wording edited by hand and leaves out an item that the section
   holds already), and step 3 runs on its merge. `scripts/prepare-release.py --version <version> --check` on the
   commit of the tag fails while an entry is left, or while a field does not hold the version.


   ```bash
   git switch main && git pull --ff-only
   git tag v<version> <the commit the regressions checked> && git push origin v<version>
   ```

   A tag that exists is never moved: the action and Homebrew download the archive of a tag, and a moved tag breaks
   them. If something is wrong after the tag, make the next patch version.
5. **The workflow.** `gh run list --limit 3`, `gh run watch <id>`. Then `gh release view v<version>`: the nine files,
   and `gh release view v<version> --json isImmutable`. Download them and compare: `shasum -a 256 -c
   xcmutate-<version>-macos-universal.tar.gz.sha256` and the same for the `.sha256` files of the three Linux archives,
   `gh attestation verify <archive> --repo RyoHirota68/xcmutate --source-ref refs/tags/v<version>` for each of the four
   archives, and on an immutable release `gh release verify-asset v<version> <archive> --repo RyoHirota68/xcmutate`
   for each of them (a copy with one byte added must fail). If the workflow fails, stop and find out why; do not move
   the tag. A run that failed before publishing left a draft: run the failed jobs again (`gh run rerun <id> --failed`)
   or start the workflow on the tag again, and it resumes the draft. A run that failed after publishing (the tap) can be
   run again the same way: it checks the published files and changes nothing on the release.
6. **The tap** (`RyoHirota68/homebrew-tap`). With the repository variable `HOMEBREW_TAP` and the secret
   `HOMEBREW_TAP_TOKEN` set, the workflow commits the formula itself. Otherwise put the `xcmutate.rb` of the release
   into `Formula/xcmutate.rb` of a clone of the tap, check that it names the archive of the tag and its SHA-256, commit
   it as `xcmutate <version>` and push.
7. **Check with Homebrew.** If xcmutate from the tap is installed already, upgrade it and check:

   ```bash
   brew update && brew upgrade RyoHirota68/tap/xcmutate && brew test RyoHirota68/tap/xcmutate && xcmutate --version
   ```

   Otherwise install it for the check, and remove it afterwards only because it was installed for the check:

   ```bash
   export HOMEBREW_NO_AUTO_UPDATE=1 HOMEBREW_NO_INSTALL_CLEANUP=1
   brew tap RyoHirota68/tap
   brew install RyoHirota68/tap/xcmutate && brew test RyoHirota68/tap/xcmutate && xcmutate --version
   brew uninstall xcmutate && brew untap RyoHirota68/tap
   ```

8. **After the release.** The next changes are collected in `changelog.d/` until the next release; `CHANGELOG.md`
   gets no new `## [Unreleased]` section. The release notes come from `CHANGELOG.md`.

## Starting the long checks early (a manual pilot)

The checks of step 3 take hours, and a release waits for the last of them. To have them done when the release is
planned:

1. Merge the release pull request (step 1). Its merged commit on `main` is the candidate.
2. Run `scripts/release-readiness.py --base v<previous version> --candidate <the full SHA>` and start what it lists as
   missing, on that exact commit: `checks.yml` with `ref=<the full SHA>`, and `regressions.yml` and `ci.yml` on `main`
   while `main` is still at the candidate (they check out the ref they are started on; once `main` has moved, the
   report says how to start them on a branch at the candidate instead). A run on an earlier commit, such as a
   scheduled run of `main`, is early feedback only: the report lists it as stale.
3. Checks run on a Mac go in a worktree checked out at the candidate (`git worktree add --detach <dir> <the full
   SHA>`), each in a slot of `scripts/heavy-slot.py`, with `scripts/run-checks.py --base v<previous version> <names>`;
   their results are then read with `--local <dir>/.build/checks/results.jsonl`. A result counts only when the
   worktree had no uncommitted change and no untracked file that git does not ignore when `run-checks.py` started:
   when a check left such files behind, `git status` shows them; remove them before the next invocation, or its
   results are reported as stale.
4. Run the report again before the planned tag time, with `--now <that time>`, and put its Markdown in the release
   pull request or its issue. When another pull request reaches `main` before the tag (step 4), its merge is a new
   candidate, judged on its own evidence: nothing of the earlier candidate counts for it.

The tag, the workflow, the attestations and the tap (steps 4 to 7) do not change.
