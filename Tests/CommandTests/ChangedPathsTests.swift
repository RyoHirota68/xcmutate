import Foundation
@testable import MutatorRunner
@testable import xcmutate
import Testing

/// The changed files of `test-scope` and `--select-tests impact` when `--root` is a package below the top level of the
/// repository (#657): relative to the root, limited to it, and read from it at the merge base.
@Suite struct ChangedPathsTests {
    /// What changed outside the package.
    enum Outside {
        case nothing
        /// The top level's test at the same path as an unchanged package test, and a source of the sibling.
        case code
        /// The sibling's README, which no test sees.
        case readme
    }

    /// A repository with the package `Packages/Shop` and, at the top level, test files at the same paths as the
    /// package's, and the directory `Sibling`. After the base commit: a committed, a staged and an unstaged change of
    /// the package's sources (the unstaged one in a file whose name holds a tab), a new untracked source, a package
    /// test edited (it no longer declares one of its suites), one removed and one added; and outside the package, what
    /// `outside` says.
    final class Repository {
        let top: URL
        private(set) var base = ""
        var package: URL { top.appendingPathComponent("Packages/Shop") }
        static let tabbed = "Sources/Shop/Ta\tx.swift"

        init(outside: Outside = .nothing) throws {
            top = FileManager.default.temporaryDirectory.appendingPathComponent("xcmutate-tests-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: top, withIntermediateDirectories: true)
            try git("init", "-q")
            // Untracked files as this repository alone decides: a global ignore file of the machine does not apply
            try git("config", "core.excludesFile", "/dev/null")
            try write("let cart = 1\n", "Packages/Shop/Sources/Shop/Cart.swift")
            try write("let price = 1\n", "Packages/Shop/Sources/Shop/Price.swift")
            try write("let tab = 1\n", "Packages/Shop/" + Self.tabbed)
            try write("let other = 1\n", "Packages/Shop/Sources/Shop/Other.swift")
            try write("import XCTest\nfinal class CartTests: XCTestCase { func testA() {} }\nfinal class OldCartTests: XCTestCase { func testB() {} }\n",
                      "Packages/Shop/Tests/ShopTests/CartTests.swift")
            try write("import XCTest\nfinal class PriceTests: XCTestCase { func testA() {} }\n", "Packages/Shop/Tests/ShopTests/PriceTests.swift")
            try write("import XCTest\nfinal class GoneTests: XCTestCase { func testA() {} }\n", "Packages/Shop/Tests/ShopTests/GoneTests.swift")
            try write("import XCTest\nfinal class TopCartTests: XCTestCase { func testA() {} }\n", "Tests/ShopTests/CartTests.swift")
            try write("import XCTest\nfinal class TopPriceTests: XCTestCase { func testA() {} }\n", "Tests/ShopTests/PriceTests.swift")
            try write("import XCTest\nfinal class TopAddedTests: XCTestCase { func testA() {} }\n", "Tests/ShopTests/AddedTests.swift")
            try write("let library = 1\n", "Sibling/Sources/Library.swift")
            try write("# Sibling\n", "Sibling/README.md")
            try git("add", ".")
            try git("commit", "-qm", "base")
            base = try GitDiff.git(["-C", top.path, "rev-parse", "HEAD"]).trimmingCharacters(in: .whitespacesAndNewlines)

            try write("let cart = 2\n", "Packages/Shop/Sources/Shop/Cart.swift")
            try git("commit", "-qam", "committed")
            try write("let price = 2\n", "Packages/Shop/Sources/Shop/Price.swift")
            try git("add", "Packages/Shop/Sources/Shop/Price.swift")
            try write("let tab = 2\n", "Packages/Shop/" + Self.tabbed)
            try write("let new = 1\n", "Packages/Shop/Sources/Shop/New.swift")
            try write("import XCTest\nfinal class CartTests: XCTestCase { func testA() {}; func testC() {} }\n", "Packages/Shop/Tests/ShopTests/CartTests.swift")
            try git("rm", "-q", "Packages/Shop/Tests/ShopTests/GoneTests.swift")
            try write("import XCTest\nfinal class AddedTests: XCTestCase { func testA() {} }\n", "Packages/Shop/Tests/ShopTests/AddedTests.swift")
            switch outside {
            case .nothing: break
            case .code:
                try write("import XCTest\nfinal class TopPriceTests: XCTestCase { func testA() {}; func testB() {} }\n", "Tests/ShopTests/PriceTests.swift")
                try write("let library = 2\n", "Sibling/Sources/Library.swift")
            case .readme:
                try write("# Sibling, edited\n", "Sibling/README.md")
            }
        }

        func git(_ arguments: String...) throws {
            _ = try GitDiff.git(["-C", top.path, "-c", "user.name=t", "-c", "user.email=t@example.com",
                                 "-c", "init.defaultBranch=main", "-c", "commit.gpgsign=false"] + arguments)
        }

        func write(_ text: String, _ path: String) throws {
            let url = top.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try text.write(to: url, atomically: true, encoding: .utf8)
        }

        func remove() { try? FileManager.default.removeItem(at: top) }
    }

    static let packageChanges = [
        "Sources/Shop/Cart.swift", "Sources/Shop/New.swift", "Sources/Shop/Price.swift", Repository.tabbed,
        "Tests/ShopTests/AddedTests.swift", "Tests/ShopTests/CartTests.swift", "Tests/ShopTests/GoneTests.swift",
    ].sorted()

    @Test(arguments: ["true", "false"])
    func theRunnerListsThePackagesChangesRelativeToIt(relative: String) throws {
        let repository = try Repository(outside: .readme)
        defer { repository.remove() }
        try repository.git("config", "diff.relative", relative)

        // The sibling's README does not count
        let listed = try ChangedPaths.list(since: repository.base, through: "HEAD", root: repository.package.path, interruptedBy: nil).get().inside
        #expect(try ChangedPaths.list(since: repository.base, through: "HEAD", root: repository.package.path, interruptedBy: nil).get()
                == .init(inside: Self.packageChanges, outside: []))

        // The map of a run with --root at the package: its paths are relative to the package
        let map = ImpactMap(tool: "0", commit: repository.base, dirty: false,
                            suites: ["ShopTests/AddedTests", "ShopTests/CartTests", "ShopTests/PriceTests"],
                            files: ["Sources/Shop/Cart.swift": ["ShopTests/CartTests"], "Sources/Shop/Price.swift": ["ShopTests/PriceTests"],
                                    Repository.tabbed: ["ShopTests/PriceTests"], "Sources/Shop/Other.swift": ["ShopTests/PriceTests"]])
        let source: (String) -> String? = { try? String(contentsOf: repository.package.appendingPathComponent($0), encoding: .utf8) }
        // The new source is in no map: all tests, and for that reason alone
        guard case let .all(reasons) = map.selection(changed: listed, source: source, testTargets: ["ShopTests"]) else {
            Issue.record("expected the whole selection for the new file")
            return
        }
        #expect(reasons.count == 1 && reasons[0].hasPrefix("Sources/Shop/New.swift is not in the map"), "\(reasons)")
        // Without it, the suites that the map records for the changed sources and those of the changed tests
        try FileManager.default.removeItem(at: repository.package.appendingPathComponent("Sources/Shop/New.swift"))
        let again = try ChangedPaths.list(since: repository.base, through: "HEAD", root: repository.package.path, interruptedBy: nil).get().inside
        #expect(again == Self.packageChanges.filter { $0 != "Sources/Shop/New.swift" })
        #expect(map.selection(changed: again, source: source, testTargets: ["ShopTests"])
                == .suites(["ShopTests/AddedTests", "ShopTests/CartTests", "ShopTests/PriceTests"], newSuites: []))
    }

    /// A change outside the package is never read as one of the package, and is named apart, so that the selection
    /// falls back to all tests: the map knows nothing of it.
    @Test(arguments: ["true", "false"])
    func changesOutsideThePackageAreNamedApart(relative: String) throws {
        let repository = try Repository(outside: .code)
        defer { repository.remove() }
        try repository.git("config", "diff.relative", relative)
        try repository.write("let draft = 1\n", "Sibling/Sources/Draft.swift")   // untracked, outside
        let listed = try ChangedPaths.list(since: repository.base, through: "HEAD", root: repository.package.path, interruptedBy: nil).get()
        #expect(listed == .init(inside: Self.packageChanges,
                                outside: ["Sibling/Sources/Draft.swift", "Sibling/Sources/Library.swift", "Tests/ShopTests/PriceTests.swift"]))
        let reason = ChangedPaths.outsideReason(listed.outside, since: repository.base)
        #expect(reason.contains("Sibling/Sources/Library.swift") && reason.contains("Tests/ShopTests/PriceTests.swift"))
        let impact = ChangedPaths.forImpact(since: repository.base, root: repository.package.path, interruptedBy: nil)
        #expect(impact.files == Self.packageChanges && impact.problem == reason)
        #expect(ChangedPaths.forImpact(since: repository.base, root: repository.top.path, interruptedBy: nil).problem == nil)
        #expect(ChangedPaths.outsideReason((1...7).map { "f\($0)" }, since: "abc").contains("(f1, f2, f3, f4, f5 and 2 more)"))
        #expect(ChangedPaths.outsideReason((1...5).map { "f\($0)" }, since: "abc").contains("(f1, f2, f3, f4, f5)"))
    }

    /// The tool's own files at the top level (the map, the work directory), untracked and not ignored by git, are
    /// no change outside the root.
    @Test func theToolsOwnFilesOutsideThePackageDoNotCount() throws {
        let repository = try Repository(outside: .readme)
        defer { repository.remove() }
        try repository.write("{}\n", "impact.json")
        try repository.write("x\n", ".build/xcmutate/journal.json")
        let own = [repository.top.appendingPathComponent("impact.json").path, repository.top.appendingPathComponent(".build/xcmutate").path]
        let ignoring = ChangedPaths.forImpact(since: repository.base, root: repository.package.path, ignoring: own, interruptedBy: nil)
        #expect(ignoring.files == Self.packageChanges && ignoring.problem == nil, "\(ignoring)")
        let counting = ChangedPaths.forImpact(since: repository.base, root: repository.package.path, interruptedBy: nil)
        #expect(counting.problem?.contains(".build/xcmutate/journal.json, impact.json") == true, "\(counting)")

        // test-scope leaves out its --impact-map
        let map = ImpactMap(tool: "0", commit: repository.base, dirty: false, suites: ["ShopTests/AddedTests", "ShopTests/CartTests"],
                            files: ["Sources/Shop/Cart.swift": ["ShopTests/CartTests"]])
        try JSONEncoder().encode(map).write(to: repository.top.appendingPathComponent("impact.json"))
        try FileManager.default.removeItem(at: repository.top.appendingPathComponent(".build"))
        let command = try TestScopeCommand.parse(["--root", repository.package.path, "--since", repository.base, "--impact-map", "impact.json"])
        let plan = try command.scope(cwd: URL(fileURLWithPath: repository.top.path, isDirectory: true)).output.plan
        #expect(plan.basis == .map, "\(plan.fallbackReasons)")

        // A config file outside the root counts: it can change the build and the tests
        try repository.write("buildArg: []\n", "xcmutate.yml")
        let withConfig = ChangedPaths.forImpact(since: repository.base, root: repository.package.path, ignoring: own, interruptedBy: nil)
        #expect(withConfig.problem?.contains("(xcmutate.yml)") == true, "\(withConfig)")
        let configured = try TestScopeCommand.parse(["--root", repository.package.path, "--since", repository.base, "--impact-map", "impact.json",
                                                     "--config", repository.top.appendingPathComponent("xcmutate.yml").path])
        #expect(try configured.scope(cwd: URL(fileURLWithPath: repository.top.path, isDirectory: true)).output.plan.basis == .fallback)
    }

    /// The root's own `docs/` is part of the root (it may hold resources of the tests): told apart from the top
    /// level's documentation by the path from the top level.
    @Test func theRootsOwnDocumentationCounts() throws {
        let repository = try Repository(outside: .nothing)
        defer { repository.remove() }
        try repository.write("{}\n", "Packages/Shop/docs/fixture.json")
        let impact = ChangedPaths.forImpact(since: repository.base, root: repository.package.path, interruptedBy: nil)
        #expect(impact.rootPrefix == "Packages/Shop/" && impact.problem == nil && impact.files.contains("docs/fixture.json"))
        #expect(ChangedPaths.forImpact(since: repository.base, root: repository.top.path, interruptedBy: nil).rootPrefix == "")
        let map = ImpactMap(tool: "0", commit: repository.base, dirty: false, suites: ["ShopTests/CartTests"], files: [:])
        guard case let .all(reasons) = map.selection(changed: ["docs/fixture.json"], source: { _ in nil }, testTargets: ["ShopTests"], rootPrefix: impact.rootPrefix) else {
            Issue.record("expected the whole selection for a file of the root's docs/")
            return
        }
        #expect(reasons.first?.hasPrefix("docs/fixture.json is not a Swift file") == true, "\(reasons)")
        // At the top level, docs/ is documentation, as before
        #expect(map.selection(changed: ["docs/fixture.json"], source: { _ in nil }, testTargets: ["ShopTests"]) == .suites([], newSuites: []))
    }

    /// A file absent at the merge base below the root is absent, though the top level has one at that path; a
    /// version that cannot be read is unknown, not absent. (Not with GIT_LITERAL_PATHSPECS set here: the variable
    /// would reach the git commands of the tests that run at the same time.)
    @Test func aVersionAtTheMergeBaseIsReadBelowTheRoot() throws {
        let repository = try Repository()
        defer { repository.remove() }
        let added = TestScopeCommand.version(of: "Tests/ShopTests/AddedTests.swift", at: repository.base, in: repository.package.path)
        guard case .absent = added else { Issue.record("expected absent, got \(added)"); return }
        let unreadable = TestScopeCommand.version(of: "Tests/ShopTests/CartTests.swift", at: "0000000000000000000000000000000000000000", in: repository.package.path)
        guard case .unknown = unreadable else { Issue.record("expected unknown, got \(unreadable)"); return }
    }

    /// Outside a repository, every listing says what git said.
    @Test func outsideARepositoryTheListingFails() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("xcmutate-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let ignoring = ChangedPaths.list(since: "HEAD", root: directory.path, ignoring: [directory.appendingPathComponent("impact.json").path], interruptedBy: nil)
        guard case let .failure(failure) = ignoring else { Issue.record("expected a failure, got \(ignoring)"); return }
        #expect(failure.said.contains("not a git repository"), "\(failure.said)")
        let impact = ChangedPaths.forImpact(since: "HEAD", root: directory.path, interruptedBy: nil)
        #expect(impact.files.isEmpty && impact.rootPrefix.isEmpty && impact.problem?.contains("(git said: fatal: not a git repository") == true, "\(impact)")
    }

    /// Standard error apart from standard output, in files that are removed after; `capture` keeps both in one.
    @Test func standardErrorIsKeptApart() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("xcmutate-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let separate = try Subprocess.captureSeparately(["/bin/sh", "-c", "echo out; echo err >&2; exit 3"], directory: directory, interruptedBy: nil)
        #expect(separate.status == 3 && String(decoding: separate.output, as: UTF8.self) == "out\n" && separate.errors == "err\n")
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
        let merged = try Subprocess.capture(["/bin/sh", "-c", "echo out; echo err >&2"], interruptedBy: nil)
        #expect(merged.output.contains("out") && merged.output.contains("err"), "\(merged.output)")
    }

    /// test-scope with a map and without --since looks for changes outside the root since the map's commit; with
    /// both at the same commit, it names them once.
    @Test func testScopeLooksOutsideSinceTheMap() throws {
        let repository = try Repository(outside: .code)
        defer { repository.remove() }
        let map = ImpactMap(tool: "0", commit: repository.base, dirty: false, suites: ["ShopTests/CartTests"],
                            files: ["Sources/Shop/Cart.swift": ["ShopTests/CartTests"]])
        let outside = FileManager.default.temporaryDirectory.appendingPathComponent("xcmutate-map-\(UUID().uuidString).json")
        try JSONEncoder().encode(map).write(to: outside)
        defer { try? FileManager.default.removeItem(at: outside) }
        let cwd = URL(fileURLWithPath: repository.top.path, isDirectory: true)
        let mapOnly = try TestScopeCommand.parse(["--root", repository.package.path, "--test", "ShopTests/CartTests", "--impact-map", outside.path])
        let plan = try mapOnly.scope(cwd: cwd).output.plan
        #expect(plan.basis == .fallback && plan.fallbackReasons.filter { $0.hasPrefix("files outside the root changed") }.count == 1, "\(plan.fallbackReasons)")
        let both = try TestScopeCommand.parse(["--root", repository.package.path, "--since", repository.base, "--impact-map", outside.path])
        #expect(try both.scope(cwd: cwd).output.plan.fallbackReasons.filter { $0.hasPrefix("files outside the root changed") }.count == 1)
    }

    @Test func theRunnerListsEveryChangeAtTheTopLevel() throws {
        let repository = try Repository(outside: .code)
        defer { repository.remove() }
        let listing = try ChangedPaths.list(since: repository.base, through: "HEAD", root: repository.top.path, interruptedBy: nil).get()
        #expect(listing.outside == [])
        let listed = listing.inside
        #expect(listed == (Self.packageChanges.map { "Packages/Shop/" + $0 } + ["Sibling/Sources/Library.swift", "Tests/ShopTests/PriceTests.swift"]).sorted())
        let map = ImpactMap(tool: "0", commit: repository.base, dirty: false, suites: ["ShopTests/CartTests"],
                            files: ["Packages/Shop/Sources/Shop/Cart.swift": ["ShopTests/CartTests"]])
        let source: (String) -> String? = { try? String(contentsOf: repository.top.appendingPathComponent($0), encoding: .utf8) }
        #expect(map.selection(changed: ["Packages/Shop/Sources/Shop/Cart.swift"], source: source, testTargets: ["ShopTests"])
                == .suites(["ShopTests/CartTests"], newSuites: []))
    }

    @Test func aFailedListingSaysWhatGitSaid() throws {
        let repository = try Repository()
        defer { repository.remove() }
        guard case let .failure(failure) = ChangedPaths.list(since: "no-such-commit", root: repository.package.path, interruptedBy: nil) else {
            Issue.record("expected a failure")
            return
        }
        #expect(failure.said.contains("no-such-commit") && failure.said == failure.said.trimmingCharacters(in: .whitespacesAndNewlines), "\(failure.said)")
        let impact = ChangedPaths.forImpact(since: "no-such-commit", root: repository.package.path, interruptedBy: nil)
        #expect(impact.files.isEmpty && impact.problem?.hasPrefix("git could not list the files changed since no-such-co (git said: ") == true, "\(impact)")
    }

    @Test(arguments: ["true", "false"])
    func testScopeTakesThePackagesTestsAndSourcesOnly(relative: String) throws {
        let repository = try Repository(outside: .readme)
        defer { repository.remove() }
        try repository.git("config", "diff.relative", relative)
        let map = ImpactMap(tool: "0", commit: repository.base, dirty: false,
                            suites: ["ShopTests/AddedTests", "ShopTests/CartTests", "ShopTests/PriceTests"],
                            files: ["Sources/Shop/Cart.swift": ["ShopTests/CartTests"], "Sources/Shop/Price.swift": ["ShopTests/PriceTests"],
                                    Repository.tabbed: ["ShopTests/PriceTests"], "Sources/Shop/Other.swift": ["ShopTests/PriceTests"]])
        let outside = FileManager.default.temporaryDirectory.appendingPathComponent("xcmutate-map-\(UUID().uuidString).json")
        try JSONEncoder().encode(map).write(to: outside)
        defer { try? FileManager.default.removeItem(at: outside) }

        let command = try TestScopeCommand.parse(["--root", repository.package.path, "--since", repository.base, "--impact-map", outside.path, "--format", "json"])
        let (output, _) = try command.scope(cwd: repository.top)
        let json = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(output)) as? [String: Any])
        let plan = try #require(json["plan"] as? [String: Any])
        let testFiles = try #require(plan["testFiles"] as? [[String: Any]])
        #expect(testFiles.compactMap { $0["path"] as? String } == ["Tests/ShopTests/AddedTests.swift", "Tests/ShopTests/CartTests.swift", "Tests/ShopTests/GoneTests.swift"])
        func file(_ path: String) -> [String: Any] { testFiles.first { $0["path"] as? String == path } ?? [:] }
        // At the merge base, the package's own file, not the top level's at the same path
        #expect(file("Tests/ShopTests/CartTests.swift")["removedTests"] as? [String] == ["OldCartTests"])
        #expect(file("Tests/ShopTests/AddedTests.swift")["removedTests"] as? [String] == [])
        #expect(file("Tests/ShopTests/GoneTests.swift")["removed"] as? Bool == true)
        #expect(plan["tests"] as? [String] == ["ShopTests/AddedTests", "ShopTests/CartTests"])
        #expect(plan["basis"] as? String == "map")
        #expect(plan["files"] as? [String] == ["Sources/Shop/Cart.swift", "Sources/Shop/New.swift", "Sources/Shop/Price.swift", Repository.tabbed])
        let added = try #require(plan["addedFiles"] as? [String: String])
        #expect(added["Sources/Shop/Price.swift"]?.hasPrefix("changed in this range") == true)
        #expect(added[Repository.tabbed]?.hasPrefix("changed in this range") == true)
        #expect(added["Sources/Shop/Other.swift"] == nil)
        let text = String(decoding: try JSONEncoder().encode(output), as: UTF8.self)
        #expect(!text.contains("Sibling") && !text.contains("TopPriceTests") && !text.contains("TopCartTests"))
    }

    @Test func testScopeFallsBackForAChangeOutsideThePackage() throws {
        let repository = try Repository(outside: .code)
        defer { repository.remove() }
        let map = ImpactMap(tool: "0", commit: repository.base, dirty: false,
                            suites: ["ShopTests/AddedTests", "ShopTests/CartTests", "ShopTests/PriceTests"],
                            files: ["Sources/Shop/Cart.swift": ["ShopTests/CartTests"]])
        let outside = FileManager.default.temporaryDirectory.appendingPathComponent("xcmutate-map-\(UUID().uuidString).json")
        try JSONEncoder().encode(map).write(to: outside)
        defer { try? FileManager.default.removeItem(at: outside) }
        let command = try TestScopeCommand.parse(["--root", repository.package.path, "--since", repository.base, "--impact-map", outside.path, "--format", "json"])
        let plan = try command.scope(cwd: repository.top).output.plan
        // The top level's test at the same path is not a test of the package
        #expect(plan.testFiles.map(\.path) == ["Tests/ShopTests/AddedTests.swift", "Tests/ShopTests/CartTests.swift", "Tests/ShopTests/GoneTests.swift"])
        #expect(plan.tests == ["ShopTests/AddedTests", "ShopTests/CartTests"])
        #expect(plan.basis == .fallback)
        #expect(plan.fallbackReasons.contains { $0.hasPrefix("files outside the root changed") && $0.contains("Sibling/Sources/Library.swift") }, "\(plan.fallbackReasons)")
        #expect(plan.files == ["Sources/Shop/Cart.swift", "Sources/Shop/New.swift", "Sources/Shop/Other.swift", "Sources/Shop/Price.swift", Repository.tabbed])
    }

    @Test func testScopeAtTheTopLevelSeesEveryChange() throws {
        let repository = try Repository(outside: .code)
        defer { repository.remove() }
        let outside = FileManager.default.temporaryDirectory.appendingPathComponent("xcmutate-map-\(UUID().uuidString).json")
        let map = ImpactMap(tool: "0", commit: repository.base, dirty: false, suites: ["ShopTests/CartTests"],
                            files: ["Packages/Shop/Sources/Shop/Cart.swift": ["ShopTests/CartTests"]])
        try JSONEncoder().encode(map).write(to: outside)
        defer { try? FileManager.default.removeItem(at: outside) }
        let command = try TestScopeCommand.parse(["--root", repository.top.path, "--since", repository.base, "--impact-map", outside.path, "--format", "json"])
        let plan = try command.scope(cwd: repository.top).output.plan
        #expect(plan.testFiles.map(\.path) == ["Packages/Shop/Tests/ShopTests/AddedTests.swift", "Packages/Shop/Tests/ShopTests/CartTests.swift",
                                               "Packages/Shop/Tests/ShopTests/GoneTests.swift", "Tests/ShopTests/PriceTests.swift"])
        #expect(plan.testFiles.first { $0.path == "Packages/Shop/Tests/ShopTests/CartTests.swift" }?.removedTests == ["OldCartTests"])
        #expect(plan.testFiles.first { $0.path == "Tests/ShopTests/PriceTests.swift" }?.removedTests == [])
        #expect(plan.tests.contains("ShopTests/CartTests") && plan.tests.contains("ShopTests/TopPriceTests"))
        #expect(plan.files.contains("Packages/Shop/Sources/Shop/Cart.swift") && plan.files.contains("Sibling/Sources/Library.swift"))
    }
}
