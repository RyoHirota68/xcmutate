import Foundation
@testable import MutatorRunner
@testable import xcmutate
import Testing

/// The changed files of `test-scope` and `--select-tests impact` when `--root` is a package below the top level of the
/// repository (#657): relative to the root, limited to it, and read from it at the merge base.
@Suite struct ChangedPathsTests {
    /// A repository with the package `Packages/Shop` and, at the top level, test files at the same paths as the
    /// package's, and the directory `Sibling`. After the base commit: a committed, a staged and an unstaged change of
    /// the package's sources (the unstaged one in a file whose name holds a tab), a new untracked source, a package
    /// test edited (it no longer declares one of its suites), one removed and one added; and changes of the top
    /// level's test at the same path as an unchanged package test, and of the sibling.
    final class Repository {
        let top: URL
        private(set) var base = ""
        var package: URL { top.appendingPathComponent("Packages/Shop") }
        static let tabbed = "Sources/Shop/Ta\tx.swift"

        init() throws {
            top = FileManager.default.temporaryDirectory.appendingPathComponent("xcmutate-tests-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: top, withIntermediateDirectories: true)
            try git("init", "-q")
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
            try write("import XCTest\nfinal class TopPriceTests: XCTestCase { func testA() {}; func testB() {} }\n", "Tests/ShopTests/PriceTests.swift")
            try write("let library = 2\n", "Sibling/Sources/Library.swift")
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
        let repository = try Repository()
        defer { repository.remove() }
        try repository.git("config", "diff.relative", relative)

        let listed = try ChangedPaths.list(since: repository.base, through: "HEAD", root: repository.package.path, interruptedBy: nil).get()
        #expect(listed == Self.packageChanges)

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
        let again = try ChangedPaths.list(since: repository.base, through: "HEAD", root: repository.package.path, interruptedBy: nil).get()
        #expect(again == Self.packageChanges.filter { $0 != "Sources/Shop/New.swift" })
        #expect(map.selection(changed: again, source: source, testTargets: ["ShopTests"])
                == .suites(["ShopTests/AddedTests", "ShopTests/CartTests", "ShopTests/PriceTests"], newSuites: []))
    }

    @Test func theRunnerListsEveryChangeAtTheTopLevel() throws {
        let repository = try Repository()
        defer { repository.remove() }
        let listed = try ChangedPaths.list(since: repository.base, through: "HEAD", root: repository.top.path, interruptedBy: nil).get()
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
        #expect(failure.said.contains("no-such-commit"), "\(failure.said)")
    }

    @Test(arguments: ["true", "false"])
    func testScopeTakesThePackagesTestsAndSourcesOnly(relative: String) throws {
        let repository = try Repository()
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

    @Test func testScopeAtTheTopLevelSeesEveryChange() throws {
        let repository = try Repository()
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
