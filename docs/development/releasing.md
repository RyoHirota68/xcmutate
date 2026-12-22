# Releasing

How a version of xcmutate is published. The maintainer does this; contributors only add their line to the
`## [Unreleased]` section of `CHANGELOG.md` in their pull request.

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
job that can sign; the job `build` that runs the unit tests and builds the archives cannot. It also checks that a
changed archive is refused. A release must therefore run on its tag: a run started by hand is started on the tag
(`gh workflow run release.yml --ref v<version>`), and a run on another ref stops. Every job checks out the commit
that the provenance names, and a release is built on GitHub-hosted runners only: the input `runner` and `CI_RUNNER`
can name a self-hosted runner for a dry run. A dry run attests its own files too,
to check the job; they name a branch, and the job checks that they do not pass as the files of the release.

Before that, the job `linux-archive` builds one Linux archive per toolchain with `scripts/make-linux-release.sh`, in
the `swift:6.3` and in the `swift:6.4` container. Each installs its archive with the action's install step (which
must choose the archive of its toolchain and key its cache by the toolchain) and runs the action's run step with it on the package Shop of
[example 8](../examples.md) (a checkout pinned by commit): Killed 1 and Survived 1, or the release is not published.
`ci.yml` runs the same jobs on every pull request, without uploading anything. The script runs only on Linux x86_64.

A dry run builds and checks every archive of a branch without a tag and without creating a release:
`gh workflow run release.yml --ref <branch> -f dry_run=true`. Run it after changing `release.yml` or the scripts it
calls.

## Steps

1. **A release pull request.** On a branch from `main`:
   - `ToolInfo.version` in `Sources/MutatorRunner/ToolInfo.swift`;
   - the heading `## [Unreleased]` of `CHANGELOG.md` becomes `## [<version>] - <date of the tag>`;
   - the places that name the version a user types or sees: `git grep -n '<previous version>' -- . ':!CHANGELOG.md'`
     (the examples that pin the action in `action.yml`, `docs/ci.md` and `examples/workflows/`, `docs/install.md`, the
     note at the top of both READMEs, sample output in the READMEs and `docs/getting-started.md`). Measurements made
     with an earlier version keep their version.
2. **Checks.** `swift build && swift test`, `scripts/verify-action.sh`,
   `scripts/verify-time-limit.sh`, `scripts/verify-fixture.sh <UDID> --select-tests reach --shared-process` on a
   simulator of your own (every expectation, N of N), and `scripts/make-release.sh`. Put the result lines in the pull
   request; merge it when CI has passed.
3. **The regressions.** On the merged `main`, before the tag: `gh workflow run regressions.yml --ref main`
   (`scripts/verify-regressions.sh` for each fixture on GitHub's runners; they do not run for pull requests). Its job
   `regressions` must pass. Note the commit it checked (`gh run view <id> --json headSha`): the tag goes on that
   commit. If it fails, stop the release and find the pull request that broke it: the run's log names the fixture,
   the runs linked from the pull requests merged since the last release say which passed alone, and a run on a
   branch at an older commit of `main` narrows it down. Merge the fix into `main` (its line in the CHANGELOG goes
   under the new version) and run this step again.
4. **The tag.** On the commit of step 3, the merged `main`:

   ```bash
   git switch main && git pull --ff-only
   git tag v<version> <the commit the regressions checked> && git push origin v<version>
   ```

   A tag that exists is never moved: the action and Homebrew download the archive of a tag, and a moved tag breaks
   them. If something is wrong after the tag, make the next patch version.
5. **The workflow.** `gh run list --limit 3`, `gh run watch <id>`. Then `gh release view v<version>`: the nine files.
   Download them and compare: `shasum -a 256 -c xcmutate-<version>-macos-universal.tar.gz.sha256` and the same for
   the `.sha256` files of the three Linux archives, and `gh attestation verify <archive> --repo RyoHirota68/xcmutate
   --source-ref refs/tags/v<version>` for each of the four archives. If the workflow
   fails, stop and find out why; do not move the tag.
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

8. **After the release.** A new `## [Unreleased]` section at the top of `CHANGELOG.md` collects the next changes.
   The release notes come from `CHANGELOG.md`.
