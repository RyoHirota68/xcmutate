import Foundation
import Testing
@testable import MutatorCore
@testable import MutatorRunner

/// The `comment` report: the text of the action's pull-request comment.
@Suite("comment report")
struct CommentReportTests {
    @Test func theCommentStartsWithItsMarkerAndSumsUp() {
        let report = LimitsAndReportingTests.report([(.killed, "App/A.swift", 1, .boundary), (.survived, "App/A.swift", 3, .boundary),
                                                     (.survived, "App/A.swift", 3, .equalityFlip), (.notReached, "App/B.swift", 2, .boundary)])
        let text = CommentReport.render(report)
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        #expect(lines[0] == CommentReport.marker)
        #expect(text.contains("**25.0%** of 4 mutants detected (scope: files): 1 detected, 2 survived, 1 not reached."))
        // One row per line, in the order of the annotations, with the count of the others on the line
        #expect(text.contains("| `App/A.swift:3` | Survived | equality-flip: `>` -> `>=` (+1 on this line) | Test equal and unequal values and check what depends on the comparison. |\n| `App/B.swift:2` | Not reached |"))
    }

    @Test func longListsAreCut() {
        let report = LimitsAndReportingTests.report((1...14).map { (.survived, "App/A.swift", $0, .boundary) })
        let text = CommentReport.render(report)
        #expect(text.components(separatedBy: "| Survived |").count - 1 == 10)
        #expect(text.contains("4 more undetected mutants on 4 other lines: see the job summary."))
    }

    @Test func nothingUndetectedAndNothingRun() {
        #expect(CommentReport.render(LimitsAndReportingTests.report([(.killed, "App/A.swift", 1, .boundary)])).contains("No undetected mutants."))
        #expect(CommentReport.render(ConfigJournalAndReportTests.report([])).contains("No mutation was evaluated: no Swift file was selected (scope: files)."))
    }

    /// A pipe in a change must not end a table cell.
    @Test func pipesAreEscaped() {
        var report = LimitsAndReportingTests.report([(.survived, "App/A.swift", 1, .boundary)])
        report.results[0].mutant.original = "a || b"
        #expect(CommentReport.render(report).contains("`a \\|\\| b`"))
    }

    // MARK: The first findings in detail

    static let shop = RunReport.Reproduction(mutantArguments: ["--disable-operator", "boundary"],
                                             projectArguments: ["--package", ".", "--scheme", "Shop", "--destination", "platform=macOS"],
                                             directory: "")

    /// The first rows again: the change, the evidence of reach, the key and a `show` for each, then one `run --only`.
    @Test func theFirstFindingsComeWithTheirEvidenceAndCommands() {
        var report = LimitsAndReportingTests.report([(.survived, "Sources/Shop/Cart.swift", 3, .boundary), (.notReached, "Sources/Shop/Cart.swift", 9, .boundary),
                                                     (.survived, "Sources/Shop/Tax.swift", 4, .boundary)])
        report.results[0].coveredBy = ["CartTests/testTotal()", "CartTests/testEmpty()", "CartTests/testOne()", "CartTests/testTwo()"]
        report.testSelection = RunReport.TestSelection(mode: "reach", fallback: false, onlyTesting: ["ShopTests"], matches: [])
        report.reproduction = Self.shop
        let text = CommentReport.render(report)
        #expect(text.contains("**The first 3 in detail.** From the top of a checkout of the tested commit `0123456789` (the run also had uncommitted changes)."))
        #expect(text.contains("`Sources/Shop/Cart.swift:3` survived, boundary: `>` -> `>=`. Reach (recorded in the run without mutants): 4 tests execute this code: `CartTests/testTotal()`, `CartTests/testEmpty()`, `CartTests/testOne()` and 1 more. Key: `Sources/Shop/Cart.swift::Cart.total()::boundary::0`"))
        #expect(text.contains("```sh\nxcmutate show --disable-operator boundary 'Sources/Shop/Cart.swift::Cart.total()::boundary::0'\n```"))
        // Reached by the selection, with no record of which tests: said so, and nothing is guessed
        #expect(text.contains("`Sources/Shop/Tax.swift:4` survived, boundary: `>` -> `>=`. Which tests execute this code was not recorded in this run. Key:"))
        #expect(text.contains("Not reached: the run without mutants ran the tests of --only-testing (ShopTests), and none of them executed this code."))
        // In the order of the table: Survived first
        #expect(text.contains("""
            ```sh
            xcmutate run --package . --scheme Shop --destination platform=macOS --disable-operator boundary \\
              --only 'Sources/Shop/Cart.swift::Cart.total()::boundary::0' \\
              --only 'Sources/Shop/Tax.swift::Cart.total()::boundary::2' \\
              --only 'Sources/Shop/Cart.swift::Cart.total()::boundary::1'
            ```
            """))
    }

    /// Keys with spaces, quotes, `<top>` and backticks: the commands are quoted for the shell and the fences are
    /// longer than any run of backticks.
    @Test func oddKeysAreQuotedAndFenced() {
        var report = LimitsAndReportingTests.report([(.survived, "My App/A.swift", 1, .boundary)])
        report.results[0].mutant.key = "My App/A.swift::<top>.`default`::boundary::it's"
        report.reproduction = RunReport.Reproduction(mutantArguments: [], projectArguments: ["--project", "My App.xcodeproj", "--scheme", "My App",
                                                                                             "--destination", RunReport.Reproduction.destinationPlaceholder],
                                                     directory: "ios", replaced: ["--destination: give one of yours."])
        let text = CommentReport.render(report)
        #expect(text.contains("From the directory `ios` of a checkout"))
        #expect(text.contains("Key: ``My App/A.swift::<top>.`default`::boundary::it's``"))
        #expect(text.contains("```sh\nxcmutate show 'My App/A.swift::<top>.`default`::boundary::it'\\''s'\n```"))
        #expect(text.contains("xcmutate run --project 'My App.xcodeproj' --scheme 'My App' --destination 'id=<UDID of your simulator>' \\\n  --only 'My App/A.swift::<top>.`default`::boundary::it'\\''s'"))
        #expect(text.contains("\n- --destination: give one of yours."))
        // Three backticks in the key: the fence has four
        report.results[0].mutant.key = "A.swift::```::boundary::1"
        #expect(CommentReport.render(report).contains("````sh\nxcmutate show 'A.swift::```::boundary::1'\n````"))
    }

    /// A report without the run's arguments (an earlier version): the `show` still works, and the comment says what
    /// `run` needs instead of making it up.
    @Test func withoutTheRunsArgumentsTheCommentSaysWhatIsMissing() {
        let report = LimitsAndReportingTests.report([(.survived, "App/A.swift", 1, .boundary)])
        let text = CommentReport.render(report)
        #expect(text.contains("**The first one in detail.** From the directory the run was started in, in a checkout of the tested commit"))
        #expect(text.contains("xcmutate show 'App/A.swift::Cart.total()::boundary::0'"))
        #expect(text.contains("To run it again, give `xcmutate run` an `--only` for each key and the arguments that say what to build and test (`--project`, `--workspace` or `--package`, `--scheme`, `--destination`): this report does not hold those of the run."))
        #expect(!text.contains("xcmutate run "))
    }

    /// The comment stays bounded: ten rows and three in detail, whatever the number of findings.
    @Test func theDetailsAreBounded() {
        var report = LimitsAndReportingTests.report((1...40).map { (.survived, "App/A.swift", $0, .boundary) })
        report.reproduction = Self.shop
        let text = CommentReport.render(report)
        #expect(text.components(separatedBy: "xcmutate show ").count - 1 == CommentReport.maxDetailed)
        #expect(text.components(separatedBy: "  --only ").count - 1 == CommentReport.maxDetailed)
    }
}

/// The arguments that a report keeps to find its mutants again, and the quoting of the commands made from them.
@Suite("reproduction commands")
struct ReproductionTests {
    typealias Option = RunReport.Reproduction.Option

    @Test func valuesFromTheRunObjectAreLeftToTheFileAndOthersAreWrittenOut() {
        let made = RunReport.Reproduction.make(
            project: [Option(key: "workspace", option: "--workspace", values: ["App.xcworkspace"]),
                      Option(key: "scheme", option: "--scheme", values: ["App"]),
                      Option(key: "destination", option: "--destination", values: ["id=0000-1111", "platform=macOS"]),
                      Option(key: "buildArg", option: "--build-arg", values: ["-quiet"]),
                      Option(key: "onlyTesting", option: "--only-testing", values: ["AppTests"]),
                      .flag("--keep-warnings-as-errors")],
            mutant: [Option(option: "--enable-operator", values: ["switch-case-removal"])],
            sources: ["workspace": "config", "scheme": "profile pr", "onlyTesting": "config"], directory: "")
        // workspace and onlyTesting come back from the file; the profile's scheme is written out (without the profile's gates)
        #expect(made.projectArguments == ["--scheme", "App", "--destination", RunReport.Reproduction.destinationPlaceholder, "--destination", "platform=macOS",
                                          "--build-arg=-quiet", "--keep-warnings-as-errors"])
        #expect(made.mutantArguments == ["--enable-operator", "switch-case-removal"])
        #expect(made.replaced?.count == 1)
        #expect(made.directory == "")
    }

    /// What the shell makes of a quoted word is the word: checked with /bin/sh.
    @Test func quotedWordsSurviveTheShell() throws {
        let words = ["App/A.swift::<top>::boundary::1a2b", "My App/A.swift::Cart.total(of:)::boundary::9#2", "it's", "$HOME", "a\\b", "`x`", "*", "plain-word_1.0", ""]
        let script = "printf '%s\\n' " + words.map(ShellWord.quoted).joined(separator: " ")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", script]
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()
        let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        #expect(output == words.map { $0 + "\n" }.joined())
        #expect(ShellWord.quoted("plain-word_1.0") == "plain-word_1.0")
        #expect(ReproductionText.show("-odd.swift::x::boundary::1", nil) == "xcmutate show -- -odd.swift::x::boundary::1")
    }

    /// The JSON report carries the arguments, and a merged report keeps them when every shard had the same.
    @Test func theJSONReportAndMergeKeepTheArguments() throws {
        var report = ConfigJournalAndReportTests.report([(.survived, "A.swift")])
        report.reproduction = CommentReportTests.shop
        let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(JSONReport(report: report))) as? [String: Any]
        let reproduction = json?["reproduction"] as? [String: Any]
        #expect(reproduction?["projectArguments"] as? [String] == CommentReportTests.shop.projectArguments)
        let decoded = try JSONDecoder().decode(RunReport.self, from: JSONEncoder().encode(JSONReport(report: report)))
        #expect(decoded.reproduction == CommentReportTests.shop)
    }
}
