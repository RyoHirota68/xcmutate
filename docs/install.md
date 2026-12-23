# Installing xcmutate

There are four ways to get the tool: Homebrew, a build from source, the archive of a release, or Mint. Homebrew and the archive install the prebuilt binary of the latest release ([releases page](https://github.com/RyoHirota68/xcmutate/releases)).

## Homebrew

```bash
brew install RyoHirota68/tap/xcmutate
```

This installs the prebuilt executable of the latest release. Nothing is compiled. The executable is universal (arm64 and x86_64 in one file).

`brew install --HEAD RyoHirota68/tap/xcmutate` builds the main branch from source instead. That takes several minutes and needs Xcode 26.6 or newer.

`brew install`, `brew test`, `brew audit --strict --online` and `brew install --HEAD` were run on the published formula on 2026-11-24 (macOS 27, Xcode 27.2).

## What you need

To use the tool (any way of installing):

- macOS with Xcode: the full application, selected with `xcode-select`. The Command Line Tools alone are not enough, because the tool calls `xcodebuild`, `xcrun simctl` and `swiftc`.
- Runs were verified with Xcode 27.2 (macOS and an iOS simulator) and with Xcode 26.6 (a Swift package on macOS, and a small iOS app on a simulator, on GitHub-hosted runners). The prebuilt binary is built with Xcode 26.6; it was checked under Xcode 27.2 (the regression checks on macOS) and under Xcode 26.6 (on GitHub).
- `Package.swift` declares macOS 14 as the minimum platform. Only macOS 26 and 27 were tried.
- The project under test in a git repository. Outside one, `run` needs the Swift files named as arguments, and `--since` cannot be used.

To build it from source, in addition:

- Swift 6.3 or newer. The build was checked with Xcode 26.6 (Swift 6.3.3), on a Mac and on GitHub-hosted macOS runners, and with Xcode 27.2. An older Swift cannot build the package.

## From source

```bash
git clone https://github.com/RyoHirota68/xcmutate.git
cd xcmutate
swift build -c release            # several minutes the first time: swift-syntax is compiled
.build/release/xcmutate --version
```

The executable is one file and needs nothing beside it. Copy it to a directory on your `PATH`:

```bash
mkdir -p ~/.local/bin && cp .build/release/xcmutate ~/.local/bin/
```

`~/.local/bin` must be on your `PATH` (`export PATH="$HOME/.local/bin:$PATH"`). Any directory on the `PATH` that you can write to will do. `/usr/local/bin` belongs to root on Apple silicon Macs and needs `sudo`.

To update, `git pull`, build again and copy the file again.

### On Linux

The commands of [From source](#from-source) build the tool with a Swift toolchain of 6.3 or later (checked with the `swift:6.3` and `swift:6.4` Docker images, Ubuntu 24.04). There it runs a Swift package's tests with `swift test`: `xcmutate run --package . --runner swiftpm` ([usage.md](usage.md#running-the-tests-with-swift-test)). `--shared-process` and `--select-tests reach` are macOS only.

Releases carry a Linux x86_64 archive for each supported Swift toolchain, with a `.sha256` file each. The executable loads the Swift runtime of the toolchain it was built with from `/usr/lib/swift/linux`, and does not start with another one: a build for 6.3 stops with Swift 6.4 (`symbol lookup error: … undefined symbol: …FoundationEssentials…`). Take the archive of the toolchain that `swift --version` prints, the one your package builds with:

| `swift --version` | Archive | Checked in |
|---|---|---|
| 6.3.x | `xcmutate-<version>-linux-x86_64-swift6.3.tar.gz` | the `swift:6.3` Docker image |
| 6.4.x | `xcmutate-<version>-linux-x86_64-swift6.4.tar.gz` | the `swift:6.4` Docker image |
| another version, or aarch64 | none: build from source | |

Before each release, CI installs every archive in its image and runs a mutation run with `--runner swiftpm` on a package (Killed 1, Survived 1). Each release since 0.20.0 also carries `xcmutate-<version>-linux-x86_64.tar.gz`, the same file as the one for Swift 6.3 (0.20.0 carries only that one; earlier releases have no Linux archive). The Swift of a GitHub-hosted Ubuntu runner is installed in another directory, so no archive starts there; build from source. (`--static-swift-stdlib` would remove the dependency, but with it `--runner swiftpm` stops after the build: the statically linked Foundation does not write the property list that the tool writes for the test bundles.) With `VERSION` set to the release, without the leading v:

```bash
toolchain="$(swift --version 2>/dev/null | sed -n 's/.*Swift version \([0-9]*\.[0-9]*\).*/\1/p' | head -1)"
name="xcmutate-${VERSION:?}-linux-x86_64-swift$toolchain"
base="https://github.com/RyoHirota68/xcmutate/releases/download/v$VERSION"
curl -fsSLO "$base/$name.tar.gz"
curl -fsSLO "$base/$name.tar.gz.sha256"
sha256sum -c "$name.tar.gz.sha256" && tar -xzf "$name.tar.gz" && "$name/xcmutate" --version
```

On a Linux runner the GitHub Action downloads the archive of the runner's toolchain, and builds the tool from source when there is none or it does not start; with the input `version` set, the step fails instead ([ci.md](ci.md#on-linux)).

## The release archive

This too needs a tagged release. Each release carries `xcmutate-<version>-macos-universal.tar.gz` and a `.sha256` file:

```bash
VERSION=0.22.0
curl -fsSLO "https://github.com/RyoHirota68/xcmutate/releases/download/v$VERSION/xcmutate-$VERSION-macos-universal.tar.gz"
curl -fsSLO "https://github.com/RyoHirota68/xcmutate/releases/download/v$VERSION/xcmutate-$VERSION-macos-universal.tar.gz.sha256"
shasum -a 256 -c "xcmutate-$VERSION-macos-universal.tar.gz.sha256"
tar -xzf "xcmutate-$VERSION-macos-universal.tar.gz"
mkdir -p ~/.local/bin && cp "xcmutate-$VERSION-macos-universal/xcmutate" ~/.local/bin/
```

The archive holds the executable, `LICENSE` and `THIRD_PARTY_NOTICES.md` (the licenses of swift-syntax and swift-argument-parser, which are linked into the executable).

The executable is signed ad hoc. It is not signed with a Developer ID and is not notarized.

- A file downloaded with `curl` runs as it is.
- A file downloaded with a browser gets the quarantine attribute, and macOS refuses to run it. Remove the attribute (`xattr -d com.apple.quarantine xcmutate`) or allow the file in System Settings.
- Homebrew does not set the attribute.

You can make the same archive yourself from a clone: `scripts/make-release.sh` builds it, checks it and prints its SHA-256.

### Where an archive was built

A `.sha256` file shows that a download is complete, not where it came from: it is published beside the archive, by the same hands. Releases since 0.22.0 also carry a build provenance attestation for each archive (the macOS archive and every Linux archive), signed by the run of the `Release` workflow that built it. With the [GitHub CLI](https://cli.github.com):

```bash
gh attestation verify "xcmutate-$VERSION-macos-universal.tar.gz" --repo RyoHirota68/xcmutate \
  --signer-workflow RyoHirota68/xcmutate/.github/workflows/release.yml --source-ref "refs/tags/v$VERSION"
```

It passes only for the exact bytes that the workflow built in its run on the tag `v$VERSION`, and fails for an archive that differs by one byte. Keep `--source-ref`: without it, the command also accepts an archive of a trial run of the workflow on a branch. The same command checks a Linux archive. Releases up to 0.21.0 have no attestation, and the command finds none for them.

### Whether a file is one that a release published

Releases up to 0.22.0 are not immutable, and `gh release verify-asset` fails for them. The commands of this section are for a later release: set `VERSION` to it.

An immutable release cannot be changed after it is published: its tag cannot be moved or deleted, and its files cannot be replaced, added or removed. When it is published, GitHub signs a release attestation that names the tag and the digest of each of its files. With a version of the GitHub CLI that has `gh release verify-asset`:

```bash
gh release verify-asset "v$VERSION" "xcmutate-$VERSION-macos-universal.tar.gz" --repo RyoHirota68/xcmutate
```

It passes only for a file with the digest of one of the files of release `v$VERSION`, and fails for a file that differs by one byte. `gh release verify "v$VERSION" --repo RyoHirota68/xcmutate` prints the files and digests that the attestation names.

The two commands answer different questions. `gh attestation verify` (above) says which run of the `Release` workflow built an archive, and from which tag. `gh release verify-asset` says that a file is one that the release published, and says nothing about how it was built. You need no list of SHA-256 values for either: each checks one version, named on the command line.

Whether a release is immutable: the release page shows the label "Immutable", and `gh release view "v$VERSION" --repo RyoHirota68/xcmutate --json isImmutable` prints `{"isImmutable":true}`.

## Mint

[Mint](https://github.com/yonaskolb/Mint) builds a Swift package's executable from a git reference, so it needs no release archive:

```bash
mint install RyoHirota68/xcmutate@<tag or commit>
mint run RyoHirota68/xcmutate xcmutate --version
```

This has not been tried. It builds from source, so it needs Swift 6.3 or newer.

## In CI

The GitHub Action installs the tool by itself: the release binary, or a build from source that is cached. See [ci.md](ci.md). On another CI system, use one of the ways above in a step of the job and cache the executable.

## Uninstalling

Delete the executable, or run `brew uninstall xcmutate`.

The tool keeps work directories under `~/Library/Caches/xcmutate/`, one per repository, and removes those that no run has used for 14 days. `xcmutate clean --all` removes them all; run it before you delete the executable, or delete that directory by hand.

Besides that directory, the tool writes the files that a command is for (`xcmutate.yml` of `init`, `xcmutate.accepted.json` of `accept`, the files of `agent-guide --install`, the source files that `apply` and `instrument --in-place` change) and the reports and other files you give paths for. It also keeps a small record of the runs that use a simulator in `~/Library/Caches/xcmutate-simulator-users`, and writes some logs and the trials of `init` into the temporary directory. On your simulators, the app under test is installed on the simulator you name, and `run --workers` and `init` create simulators of their own, which they delete again.
