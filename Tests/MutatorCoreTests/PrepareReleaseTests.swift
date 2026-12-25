import Foundation
import Testing

/// scripts/prepare-release.py: the version fields and the changelog of a release pull request, on a small checkout of
/// its own with every field, a statement that keeps its version, and a measurement that names the version.
@Suite struct PrepareReleaseTests {
    static let script = repositoryRoot.appendingPathComponent("scripts/prepare-release.py").path

    static let files: [String: String] = [
        "Sources/MutatorRunner/ToolInfo.swift": "public enum ToolInfo {\n    public static let version = \"0.22.0\"\n}\n",
        "README.md": "> This is an early version (0.22.0; the first release was 0.13.0).\n\n```\nxcmutate 0.22.0: 2 mutants (scope: diff)\n```\n",
        "README.ja.md": "> これは初期の版です（0.22.0。最初のリリースは 0.13.0）。\n\n```\nxcmutate 0.22.0: 2 mutants (scope: diff)\n```\n",
        "action.yml": "#   - uses: RyoHirota68/xcmutate@v0.22.0\n      Version of the tool: a release such as 0.22.0 (its binary is downloaded), or \"source\"\n",
        "docs/ci.md": """
            On 2026-11-24 the action was also run with `uses: RyoHirota68/xcmutate@v0.13.0`.
                  - uses: RyoHirota68/xcmutate@v0.22.0   # a released version
            | `version` | A release such as `0.22.0` or `v0.22.0`, or `source`. |
            - For a release (`uses: …@v0.22.0`, or `version: 0.22.0`) the action downloads the archive.
            - **Pin the version** (`@v0.22.0`, not a branch).

            """,
        "docs/getting-started.md": "```\nxcmutate 0.22.0: 1 mutant (scope: only)\n```\n      - uses: RyoHirota68/xcmutate@v0.22.0\n",
        "docs/install.md": "VERSION=0.22.0\nReleases since 0.22.0 also carry an attestation.\nReleases up to 0.22.0 are not immutable.\n",
        "docs/speed.md": "Measured with 0.22.0 on 2026-12-20.\n",
        "examples/ci.sh": "#   XCMUTATE_VERSION   the release to install (for example 0.22.0)\n",
        "examples/ci-services/bitrise.yml": "    - XCMUTATE_VERSION: 0.22.0\n",
        "examples/ci-services/gitlab-ci.yml": "    XCMUTATE_VERSION: \"0.22.0\"\n",
        "examples/ci-services/xcode-cloud/ci_post_xcodebuild.sh": "# (the release to install, for example 0.22.0), and a token\n",
        "examples/workflows/nightly.yml": "      - uses: RyoHirota68/xcmutate@v0.22.0\n",
        "examples/workflows/pull-request.yml": "      - uses: RyoHirota68/xcmutate@v0.22.0\n",
        "examples/workflows/swift-package.yml": "      - uses: RyoHirota68/xcmutate@v0.22.0\n",
        "CHANGELOG.md": "# Changelog\n\n## [0.22.0] - 2026-12-24\n\n### Added\n\n- Old.\n",
        "changelog.d/README.md": "# Changelog entries\n",
        "changelog.d/400.md": "### Fixed\n\n- Fix of 400.\n",
        "changelog.d/401.md": "### Added\n\n- Added by 401.\n",
    ]

    /// The sample in a git checkout of its own, committed.
    struct Sample {
        let root = Scratch.unique("prepare-release")

        init(changing changes: [String: String] = [:]) throws {
            for (path, text) in PrepareReleaseTests.files.merging(changes, uniquingKeysWith: { $1 }) {
                try write(path, text)
            }
            try git(["init", "-q"])
            try commit("before")
        }

        func write(_ path: String, _ text: String) throws {
            let url = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try text.write(to: url, atomically: true, encoding: .utf8)
        }

        func read(_ path: String) throws -> String {
            try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
        }

        func exists(_ path: String) -> Bool { FileManager.default.fileExists(atPath: root.appendingPathComponent(path).path) }

        @discardableResult
        func git(_ arguments: [String]) throws -> String {
            let result = try #require(runProcess("/usr/bin/git", ["-C", root.path, "-c", "user.name=test",
                                                                   "-c", "user.email=test@example.invalid",
                                                                   "-c", "commit.gpgsign=false", "-c", "tag.gpgSign=false"] + arguments))
            try #require(result.status == 0, "git \(arguments): \(result.output)")
            return result.output
        }

        func commit(_ message: String) throws {
            try git(["add", "-A"])
            try git(["commit", "-qm", message])
        }

        /// What git sees of the checkout: the status and the diff of the tracked files.
        func state() throws -> String {
            try git(["status", "--porcelain", "--untracked-files=all"]) + git(["diff"])
        }

        func run(_ arguments: [String]) throws -> (status: Int32, output: String) {
            try #require(runProcess("/usr/bin/python3", [PrepareReleaseTests.script, "--root", root.path] + arguments))
        }

        func remove() { try? FileManager.default.removeItem(at: root) }
    }

    static let next = ["--version", "0.23.0", "--date", "2026-12-30"]

    /// The preview shows the diff, the files to remove, the lines for review and the draft, and writes nothing.
    @Test func thePreviewShowsEverythingAndWritesNothing() throws {
        let sample = try Sample()
        defer { sample.remove() }
        let draft = Scratch.unique("prepare-release-draft").appendingPathExtension("md")
        let result = try sample.run(Self.next + ["--draft", draft.path])
        #expect(result.status == 0, "\(result.output)")
        for expected in [
            "+    public static let version = \"0.23.0\"",
            "+      - uses: RyoHirota68/xcmutate@v0.23.0",
            "+VERSION=0.23.0",
            "+## [0.23.0] - 2026-12-30",
            "remove 2 file(s) of changelog.d: 400.md, 401.md",
            "kept: docs/install.md:2: since when releases carry an attestation (0.22.0)",
            "kept: docs/install.md:3: the releases that are not immutable (0.22.0)",
            "review: docs/speed.md:1: Measured with 0.22.0 on 2026-12-20.",
            "Release 0.23.0",
            "The version 0.22.0 → 0.23.0 in 23 places:",
            "- [ ] `swift build` and `swift test` pass",
            "  - [ ] `scripts/make-release.sh`",
            "preview only; nothing was written",
        ] {
            #expect(result.output.contains(expected), "\(expected)\n\(result.output)")
        }
        #expect(!result.output.contains("- [x]"), "\(result.output)")
        #expect(!result.output.contains("missing:") && !result.output.contains("stale:"), "\(result.output)")
        #expect(try sample.state().isEmpty)
        #expect(try String(contentsOf: draft, encoding: .utf8).hasPrefix("Release 0.23.0\n\n## What this changes"))
    }

    /// --write changes the fields and nothing else, collects the entries, and a second run changes nothing; --check
    /// then passes.
    @Test func writeChangesOnlyTheFieldsAndASecondRunNothing() throws {
        let sample = try Sample()
        defer { sample.remove() }
        let result = try sample.run(Self.next + ["--write"])
        #expect(result.status == 0, "\(result.output)")
        for (path, text) in Self.files where !path.hasPrefix("changelog.d/") && path != "CHANGELOG.md" {
            var expected = text.replacingOccurrences(of: "0.22.0", with: "0.23.0")
            if path == "docs/install.md" {
                expected = "VERSION=0.23.0\nReleases since 0.22.0 also carry an attestation.\nReleases up to 0.22.0 are not immutable.\n"
            } else if path == "docs/speed.md" {
                expected = text
            }
            #expect(try sample.read(path) == expected, "\(path)")
        }
        #expect(try sample.read("CHANGELOG.md") == """
            # Changelog

            ## [0.23.0] - 2026-12-30

            ### Added

            - Added by 401.

            ### Fixed

            - Fix of 400.

            ## [0.22.0] - 2026-12-24

            ### Added

            - Old.

            """)
        #expect(!sample.exists("changelog.d/400.md") && !sample.exists("changelog.d/401.md") && sample.exists("changelog.d/README.md"))
        let after = try sample.state()
        let again = try sample.run(Self.next + ["--write"])
        #expect(again.status == 0 && again.output.contains("nothing to change"), "\(again.output)")
        #expect(try sample.state() == after)
        let preview = try sample.run(Self.next)
        #expect(preview.status == 0 && preview.output.contains("(no change to any file)"), "\(preview.output)")
        let check = try sample.run(["--version", "0.23.0", "--date", "2026-12-30", "--check"])
        #expect(check.status == 0, "\(check.output)")
        #expect(check.output.contains("review: docs/speed.md:1: names 0.22.0"), "\(check.output)")
        #expect(try sample.state() == after)
    }

    /// --check fails for a field left at the previous version in either README or an example, for a field that is
    /// gone, for an entry not collected and for another date; it changes nothing.
    @Test func theCheckCatchesWhatWasMissed() throws {
        let sample = try Sample()
        defer { sample.remove() }
        #expect(try sample.run(Self.next + ["--write"]).status == 0)
        try sample.commit("prepared")
        let check = ["--version", "0.23.0", "--check"]
        #expect(try sample.run(check).status == 0)
        for path in ["README.md", "README.ja.md", "examples/workflows/nightly.yml", "examples/ci-services/gitlab-ci.yml",
                     "examples/ci.sh", "docs/ci.md"] {
            let prepared = try sample.read(path)
            try sample.write(path, prepared.replacingOccurrences(of: "0.23.0", with: "0.22.0"))
            let before = try sample.state()
            let result = try sample.run(check)
            #expect(result.status == 1 && result.output.contains("\(path):") && result.output.contains("not 0.23.0"),
                    "\(path): \(result.output)")
            #expect(try sample.state() == before)
            try sample.write(path, prepared)
        }
        try sample.write("README.md", "No note any more.\n")
        let missing = try sample.run(check)
        #expect(missing.status == 1 && missing.output.contains("README.md: no the note at the top found"), "\(missing.output)")
        try sample.git(["checkout", "--", "README.md"])
        try sample.write("changelog.d/402.md", "### Fixed\n\n- Fix of 402.\n")
        let left = try sample.run(check)
        #expect(left.status == 1 && left.output.contains("changelog.d/402.md: an entry not collected"), "\(left.output)")
        try FileManager.default.removeItem(at: sample.root.appendingPathComponent("changelog.d/402.md"))
        let date = try sample.run(check + ["--date", "2026-12-31"])
        #expect(date.status == 1 && date.output.contains("is dated 2026-12-30, not 2026-12-31"), "\(date.output)")
        #expect(try sample.run(["--version", "0.24.0", "--check"]).status == 1)
    }

    /// `ToolInfo.version` changed by hand first: the fields that still hold the version before it in CHANGELOG.md
    /// are the ones to change, not stale pins.
    @Test func aVersionChangedByHandFirstIsPreparedToo() throws {
        let sample = try Sample(changing: ["Sources/MutatorRunner/ToolInfo.swift": "public enum ToolInfo {\n    public static let version = \"0.23.0\"\n}\n"])
        defer { sample.remove() }
        let result = try sample.run(Self.next + ["--write"])
        #expect(result.status == 0 && !result.output.contains("stale:"), "\(result.output)")
        #expect(result.output.contains("0.22.0 → 0.23.0"), "\(result.output)")
        #expect(try sample.read("examples/workflows/nightly.yml") == "      - uses: RyoHirota68/xcmutate@v0.23.0\n")
        #expect(try sample.run(["--version", "0.23.0", "--check"]).status == 0)
    }

    /// A field that holds neither the current nor the new version is shown by the preview and stops --write.
    @Test func aStalePinStopsTheWrite() throws {
        let sample = try Sample(changing: ["examples/workflows/nightly.yml": "      - uses: RyoHirota68/xcmutate@v0.20.0\n"])
        defer { sample.remove() }
        let preview = try sample.run(Self.next)
        #expect(preview.status == 0, "\(preview.output)")
        #expect(preview.output.contains("stale: examples/workflows/nightly.yml:1: a pin of the action holds 0.20.0"), "\(preview.output)")
        #expect(preview.output.contains("- `examples/workflows/nightly.yml:1`: a pin of the action holds 0.20.0"), "\(preview.output)")
        let write = try sample.run(Self.next + ["--write"])
        #expect(write.status == 1 && write.output.contains("examples/workflows/nightly.yml:1"), "\(write.output)")
        #expect(try sample.state().isEmpty)
    }

    /// A file of the fields in which the field is not found is listed as missing, and the rest is still prepared.
    @Test func aMissingFieldIsListed() throws {
        let sample = try Sample(changing: ["README.ja.md": "版の注記がない。\n\n```\nxcmutate 0.22.0: 2 mutants (scope: diff)\n```\n"])
        defer { sample.remove() }
        let preview = try sample.run(Self.next)
        #expect(preview.status == 0 && preview.output.contains("missing: README.ja.md: no the note at the top found"), "\(preview.output)")
        #expect(try sample.run(Self.next + ["--write"]).status == 0)
        #expect(try sample.read("README.ja.md").contains("xcmutate 0.23.0: 2 mutants"))
        #expect(try sample.run(["--version", "0.23.0", "--check"]).status == 1)
    }

    /// Invalid input is refused before anything is written.
    @Test(arguments: [
        (["--version", "0.23", "--date", "2026-12-30"], Int32(1), "give x.y.z"),
        (["--version", "0.21.0", "--date", "2026-12-30"], 1, "below the current version 0.22.0"),
        (["--version", "0.23.0", "--date", "2026-02-30"], 1, "not a date"),
        (["--version", "0.23.0", "--date", "30-12-2026"], 1, "give YYYY-MM-DD"),
        (["--version", "0.23.0", "--date", "2026-12-01"], 1, "before 2026-12-24, the date of 0.22.0"),
        (["--version", "0.23.0"], 64, "give --date"),
        (["--version", "0.23.0", "--date", "2026-12-30", "--check"], 1, "not prepared"),
    ])
    func invalidInputChangesNothing(arguments: [String], status: Int32, message: String) throws {
        let sample = try Sample()
        defer { sample.remove() }
        for extra in [[], ["--write"]] where !(arguments.contains("--check") && !extra.isEmpty) {
            let result = try sample.run(arguments + extra)
            #expect(result.status == status && result.output.contains(message), "\(arguments + extra): \(result.output)")
            #expect(try sample.state().isEmpty, "\(arguments + extra)")
        }
        #expect(try sample.run(Self.next + ["--write", "--check"]).status == 64)
    }

    /// The tag of the new version exists: the version was released, and is not prepared again.
    @Test func anExistingTagIsRefused() throws {
        let sample = try Sample()
        defer { sample.remove() }
        try sample.git(["tag", "v0.23.0"])
        for extra in [[], ["--write"]] {
            let result = try sample.run(Self.next + extra)
            #expect(result.status == 1 && result.output.contains("the tag v0.23.0 exists"), "\(result.output)")
        }
        #expect(try sample.state().isEmpty)
    }

    /// The tag exists on origin only (a clone that did not fetch it): refused as well.
    @Test func aTagOnOriginOnlyIsRefused() throws {
        let sample = try Sample()
        defer { sample.remove() }
        let origin = Scratch.unique("prepare-release-origin")
        defer { try? FileManager.default.removeItem(at: origin) }
        try #require(runProcess("/usr/bin/git", ["init", "-q", "--bare", origin.path])?.status == 0)
        try sample.git(["remote", "add", "origin", origin.path])
        #expect(try sample.run(Self.next).status == 0)
        try sample.git(["push", "-q", "origin", "HEAD:refs/tags/v0.23.0"])
        let result = try sample.run(Self.next + ["--write"])
        #expect(result.status == 1 && result.output.contains("the tag v0.23.0 exists on origin"), "\(result.output)")
        #expect(try sample.state().isEmpty)
        try sample.git(["remote", "set-url", "origin", origin.appendingPathComponent("gone").path])
        let unreadable = try sample.run(Self.next)
        #expect(unreadable.status == 1 && unreadable.output.contains("could not read the tags of origin"), "\(unreadable.output)")
    }

    /// Uncommitted changes in a file that --write would change, or an entry that git does not know, stop it.
    @Test func uncommittedChangesStopTheWrite() throws {
        let sample = try Sample()
        defer { sample.remove() }
        try sample.write("README.md", Self.files["README.md"]! + "A line of my own.\n")
        let before = try sample.state()
        let result = try sample.run(Self.next + ["--write"])
        #expect(result.status == 1 && result.output.contains("uncommitted changes") && result.output.contains("README.md"),
                "\(result.output)")
        #expect(try sample.state() == before)
        try sample.git(["checkout", "--", "README.md"])
        try sample.write("changelog.d/402.md", "### Fixed\n\n- Fix of 402.\n")
        let untracked = try sample.run(Self.next + ["--write"])
        #expect(untracked.status == 1 && untracked.output.contains("changelog.d/402.md"), "\(untracked.output)")
        // A change elsewhere does not matter
        try FileManager.default.removeItem(at: sample.root.appendingPathComponent("changelog.d/402.md"))
        try sample.write("notes.txt", "mine\n")
        #expect(try sample.run(Self.next + ["--write"]).status == 0)
        #expect(try sample.read("notes.txt") == "mine\n")
    }

    /// An entry of changelog.d/ that collect-changelog.py cannot read stops the preview and the write.
    @Test func aMalformedEntryStopsEverything() throws {
        let sample = try Sample(changing: ["changelog.d/402.md": "### Improved\n\n- Not a heading of Keep a Changelog.\n"])
        defer { sample.remove() }
        for extra in [[], ["--write"]] {
            let result = try sample.run(Self.next + extra)
            #expect(result.status == 1 && result.output.contains("402.md"), "\(result.output)")
        }
        #expect(try sample.state().isEmpty)
    }

    /// Entries of pull requests merged after the release pull request go into the same section, after the wording
    /// edited by hand, and an item that the section holds already is not added twice.
    @Test func lateEntriesGoIntoTheSameSection() throws {
        let sample = try Sample()
        defer { sample.remove() }
        #expect(try sample.run(Self.next + ["--write"]).status == 0)
        let edited = try sample.read("CHANGELOG.md").replacingOccurrences(of: "- Added by 401.", with: "- Added by 401, in better words.")
        try sample.write("CHANGELOG.md", edited)
        try sample.commit("prepared and edited")
        try sample.write("changelog.d/402.md", "### Fixed\n\n- Fix of 402.\n")
        try sample.write("changelog.d/403.md", "### Fixed\n\n- Fix of 400.\n")
        try sample.commit("merged later")
        let otherDate = try sample.run(["--version", "0.23.0", "--date", "2026-12-31", "--write"])
        #expect(otherDate.status == 1 && otherDate.output.contains("is dated 2026-12-30"), "\(otherDate.output)")
        #expect(try sample.state().isEmpty)
        let result = try sample.run(Self.next + ["--write"])
        #expect(result.status == 0, "\(result.output)")
        #expect(try sample.read("CHANGELOG.md") == edited.replacingOccurrences(of: "- Fix of 400.\n", with: "- Fix of 400.\n- Fix of 402.\n"))
        #expect(!sample.exists("changelog.d/402.md") && !sample.exists("changelog.d/403.md"))
        #expect(try sample.run(["--version", "0.23.0", "--date", "2026-12-30", "--check"]).status == 0)
    }

    /// Nothing to collect (every entry collected, no Unreleased section, as on main right after a release): the
    /// fields are still prepared, and --check fails until the version has its section.
    @Test func nothingToCollectStillPreparesTheFields() throws {
        let sample = try Sample()
        defer { sample.remove() }
        try FileManager.default.removeItem(at: sample.root.appendingPathComponent("changelog.d/400.md"))
        try FileManager.default.removeItem(at: sample.root.appendingPathComponent("changelog.d/401.md"))
        try sample.commit("no entries")
        let preview = try sample.run(Self.next)
        #expect(preview.status == 0 && preview.output.contains("nothing to collect"), "\(preview.output)")
        #expect(try sample.state().isEmpty)
        #expect(try sample.run(Self.next + ["--write"]).status == 0)
        #expect(try sample.read("README.md").contains("(0.23.0;"))
        let check = try sample.run(["--version", "0.23.0", "--check"])
        #expect(check.status == 1 && check.output.contains("no ## [0.23.0] section"), "\(check.output)")
    }

    /// The draft names the checks of step 2 of the release procedure, and the procedure names the script.
    @Test func theDraftNamesTheChecksOfTheReleaseProcedure() throws {
        let sample = try Sample()
        defer { sample.remove() }
        let output = try sample.run(Self.next).output
        let procedure = try String(contentsOf: repositoryRoot.appendingPathComponent("docs/development/releasing.md"), encoding: .utf8)
        let checks = output.split(separator: "\n").filter { $0.hasPrefix("  - [ ] `") }
        #expect(checks.count == 5, "\(output)")
        for line in checks {
            let command = line.split(separator: "`")[1]
            let name = command.split(separator: " ").first.map(String.init) ?? ""
            #expect(procedure.contains(name), "\(command) is not in docs/development/releasing.md")
        }
        #expect(procedure.contains("scripts/prepare-release.py --version <version> --date <date of the tag>"))
    }

    /// On the repository itself every field is found and holds the current version, and the preview changes nothing
    /// (without asking origin for its tags: no network in the unit tests).
    @Test func theRepositorysFieldsAreFound() throws {
        let gitState = { try #require(runProcess("/usr/bin/git", ["-C", repositoryRoot.path, "status", "--porcelain"])).output }
        let before = try gitState()
        let result = try #require(runProcess("/usr/bin/python3", [Self.script, "--version", "99.0.0", "--date", "2099-01-01", "--local-tags-only"]))
        #expect(result.status == 0, "\(result.output)")
        #expect(!result.output.contains("missing:") && !result.output.contains("stale:"), "\(result.output)")
        #expect(try gitState() == before)
    }

    /// The release pull requests of 0.21.0 and 0.22.0, replayed (scripts/verify-prepare-release.py). It needs the
    /// history of main, which a shallow clone does not have; the job `changelog` of CI runs it with the history.
    /// Whether this package's directory is the top of a git clone that has the history of the replays: a shallow
    /// clone does not, and neither does a copy without .git inside another clone (the work copy of self-mutation),
    /// where git would answer for the enclosing clone.
    static var hasTheHistoryOfTheReplays: Bool {
        guard let top = runProcess("/usr/bin/git", ["-C", repositoryRoot.path, "rev-parse", "--show-toplevel"]), top.status == 0,
              URL(fileURLWithPath: top.output.trimmingCharacters(in: .whitespacesAndNewlines)).resolvingSymlinksInPath().path
                == repositoryRoot.resolvingSymlinksInPath().path else { return false }
        return runProcess("/usr/bin/git", ["-C", repositoryRoot.path, "cat-file", "-e", "46b207922f52d9e627b08946f54e7a59593e3f0e^"])?.status == 0
    }

    /// Returns without a check where the history is missing, as before, and does not skip: scripts/portable-unit-tests.sh
    /// fails on a skipped test, and the Linux job's clone is shallow. The job `changelog` of ci.yml runs the replay in a
    /// clone with the history on every pull request.
    @Test func theReleasesOf0210And0220Replay() throws {
        guard Self.hasTheHistoryOfTheReplays else { return }
        let result = try #require(runProcess("/usr/bin/python3", [repositoryRoot.appendingPathComponent("scripts/verify-prepare-release.py").path]))
        #expect(result.status == 0, "\(result.output)")
    }
}
