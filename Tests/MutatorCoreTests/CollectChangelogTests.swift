import Foundation
import Testing

/// scripts/collect-changelog.py: a pull request adds its changelog entry as a file of changelog.d/, and the release
/// collects the files into CHANGELOG.md. The entries of the repository must be of the shape that it reads, and a new
/// line in the Unreleased section is refused.
@Suite struct CollectChangelogTests {
    static let script = repositoryRoot.appendingPathComponent("scripts/collect-changelog.py").path

    static func run(_ arguments: [String]) throws -> (status: Int32, output: String) {
        try #require(runProcess("/usr/bin/python3", [script] + arguments))
    }

    /// A changelog and a changelog.d/ of their own in a temporary directory.
    struct Copy {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("collect-changelog-\(UUID().uuidString)")
        var changelog: URL { root.appendingPathComponent("CHANGELOG.md") }
        var fragments: URL { root.appendingPathComponent("changelog.d") }

        init(changelog text: String, files: [String: String]) throws {
            try FileManager.default.createDirectory(at: fragments, withIntermediateDirectories: true)
            try text.write(to: changelog, atomically: true, encoding: .utf8)
            for (name, content) in files {
                try content.write(to: fragments.appendingPathComponent(name), atomically: true, encoding: .utf8)
            }
        }

        func run(_ arguments: [String]) throws -> (status: Int32, output: String) {
            try CollectChangelogTests.run(arguments + ["--changelog", changelog.path, "--fragments", fragments.path])
        }

        func remove() { try? FileManager.default.removeItem(at: root) }
    }

    static let changelog = """
        # Changelog

        ## [Unreleased]

        ### Fixed

        - An old fix.

        ## [0.1.0] - 2026-01-01

        ### Added

        - The first version.

        """

    @Test func theEntriesOfTheRepositoryAreReadable() throws {
        let result = try Self.run(["--check"])
        #expect(result.status == 0, "\(result.output)")
        #expect(result.output.contains("file(s) in changelog.d, each an entry"), "\(result.output)")
    }

    /// The release puts the items of Unreleased and then those of the files, by heading and by issue number, into the
    /// version's section, and removes the files but not the README.
    @Test func theReleaseCollectsTheFiles() throws {
        let copy = try Copy(changelog: Self.changelog, files: [
            "README.md": "# Not an entry\n",
            ".DS_Store": "\0\0",
            "12.md": "### Fixed\n\n- Fix of 12.\n",
            "9.md": "### Added\n\n- Added by 9.\n\n### Fixed\n\n- Fix of 9.\n",
            "a-name.md": "### Changed\n\n- Changed without an issue.\n",
        ])
        defer { copy.remove() }
        let result = try copy.run(["--version", "0.2.0", "--date", "2026-02-02"])
        #expect(result.status == 0, "\(result.output)")
        let text = try String(contentsOf: copy.changelog, encoding: .utf8)
        #expect(text == """
            # Changelog

            ## [0.2.0] - 2026-02-02

            ### Added

            - Added by 9.

            ### Changed

            - Changed without an issue.

            ### Fixed

            - An old fix.
            - Fix of 9.
            - Fix of 12.

            ## [0.1.0] - 2026-01-01

            ### Added

            - The first version.

            """, "\(text)")
        let left = try FileManager.default.contentsOfDirectory(atPath: copy.fragments.path)
        #expect(left.sorted() == [".DS_Store", "README.md"])
        // The same version again without a new file: refused
        #expect(try copy.run(["--version", "0.2.0", "--date", "2026-02-02"]).status != 0)
        // A pull request merged after the release pull request: its file goes into the same section
        try "### Fixed\n\n- Fix of 20.\n".write(to: copy.fragments.appendingPathComponent("20.md"), atomically: true, encoding: .utf8)
        #expect(try copy.run(["--version", "0.2.0", "--date", "2026-02-03"]).status == 1)
        let again = try copy.run(["--version", "0.2.0", "--date", "2026-02-02"])
        #expect(again.status == 0, "\(again.output)")
        let collected = try String(contentsOf: copy.changelog, encoding: .utf8)
        #expect(collected == text.replacingOccurrences(of: "- Fix of 12.\n", with: "- Fix of 12.\n- Fix of 20.\n"), "\(collected)")
        #expect(try FileManager.default.contentsOfDirectory(atPath: copy.fragments.path).sorted() == [".DS_Store", "README.md"])
    }

    /// Collected again, a version's section keeps what is not an item under a heading of Keep a Changelog (a line of
    /// prose, another heading); a heading it lacks goes before the next one in the order of the headings.
    @Test func collectingAgainKeepsProseAndOtherHeadings() throws {
        let section = """
            ## [0.1.0] - 2026-01-01

            The first public version.

            ### What it does

            - Something.

            ### Fixed

            - An old fix.

            ### Known limits

            A paragraph.

            ## [0.0.1] - 2025-12-01

            ### Added

            - Before.

            """
        let copy = try Copy(changelog: "# Changelog\n\n" + section, files: [
            "5.md": "### Added\n\n- Added by 5.\n\n### Fixed\n\n- Fix of 5.\n  On two lines.\n",
            "6.md": "### Security\n\n- Security fix of 6.\n",
        ])
        defer { copy.remove() }
        let result = try copy.run(["--version", "0.1.0", "--date", "2026-01-01"])
        #expect(result.status == 0, "\(result.output)")
        #expect(!result.output.contains("Unreleased"), "\(result.output)")
        let text = try String(contentsOf: copy.changelog, encoding: .utf8)
        #expect(text == """
            # Changelog

            ## [0.1.0] - 2026-01-01

            The first public version.

            ### What it does

            - Something.

            ### Added

            - Added by 5.

            ### Fixed

            - An old fix.
            - Fix of 5.
              On two lines.

            ### Known limits

            A paragraph.

            ### Security

            - Security fix of 6.

            ## [0.0.1] - 2025-12-01

            ### Added

            - Before.

            """, "\(text)")
    }

    /// Without an Unreleased section, the version's section goes above the latest version.
    @Test func withoutUnreleasedTheSectionGoesAboveTheLatestVersion() throws {
        let copy = try Copy(changelog: "# Changelog\n\n## [0.1.0] - 2026-01-01\n\n### Added\n\n- The first version.\n",
                            files: ["3.md": "### Security\n\n- A fix of 3.\n"])
        defer { copy.remove() }
        #expect(try copy.run(["--version", "0.1.1", "--date", "2026-01-02"]).status == 0)
        let text = try String(contentsOf: copy.changelog, encoding: .utf8)
        #expect(text == "# Changelog\n\n## [0.1.1] - 2026-01-02\n\n### Security\n\n- A fix of 3.\n\n## [0.1.0] - 2026-01-01\n\n### Added\n\n- The first version.\n",
                "\(text)")
    }

    @Test(arguments: [
        ("1.md", "- An item without a heading.\n"),
        ("2.md", "### Improved\n\n- Not a heading of Keep a Changelog.\n"),
        ("3.md", "### Fixed\n"),
        ("4.md", "### Fixed\n\nA line that is not an item.\n"),
        ("Five.md", "### Fixed\n\n- A name with upper case.\n"),
        ("6.txt", "### Fixed\n\n- Not Markdown.\n"),
        ("7.md", ""),
    ])
    func aFileThatIsNotAnEntryIsRefused(name: String, content: String) throws {
        let copy = try Copy(changelog: Self.changelog, files: [name: content])
        defer { copy.remove() }
        let result = try copy.run(["--check"])
        #expect(result.status == 1, "\(name): \(result.output)")
        #expect(result.output.contains(name), "\(result.output)")
        // And the release does not take it
        #expect(try copy.run(["--version", "0.2.0", "--date", "2026-02-02"]).status == 1)
        #expect(try String(contentsOf: copy.changelog, encoding: .utf8) == Self.changelog)
    }

    /// A line added to the Unreleased section is refused; the same section, or one removed by a release, is not.
    @Test func aNewLineInUnreleasedIsRefused() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("collect-changelog-base-\(UUID().uuidString).md")
        try Self.changelog.write(to: base, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: base) }
        func check(_ text: String) throws -> (status: Int32, output: String) {
            let copy = try Copy(changelog: text, files: [:])
            defer { copy.remove() }
            return try copy.run(["--check", "--base-file", base.path])
        }
        #expect(try check(Self.changelog).status == 0)
        let added = try check(Self.changelog.replacingOccurrences(of: "- An old fix.", with: "- A new feature.\n- An old fix."))
        #expect(added.status == 1, "\(added.output)")
        #expect(added.output.contains("A new feature") && added.output.contains("changelog.d"), "\(added.output)")
        let released = Self.changelog.replacingOccurrences(of: "## [Unreleased]", with: "## [0.2.0] - 2026-02-02")
        #expect(try check(released).status == 0)
        let changed = try check(Self.changelog.replacingOccurrences(of: "- An old fix.", with: "- An old fix, reworded."))
        #expect(changed.status == 1, "\(changed.output)")
    }
}
