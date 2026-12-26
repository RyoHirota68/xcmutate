import Foundation
import MutatorRunner
@testable import xcmutate
import Testing

/// The files of a run without file arguments (`WorkCopyFiles`, `RunSelection.defaultFiles`), from the listing of git.
@Suite struct WorkCopyFilesTests {
    /// In a merge with a conflict, git lists the conflicted path once per stage; the run takes it once, both among the
    /// files it mutates and among those it leaves out (#511).
    @Test func aFileInAConflictedMergeIsTakenOnce() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("xcmutate-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        func git(_ arguments: String...) throws {
            _ = try GitDiff.git(["-C", root.path, "-c", "user.name=t", "-c", "user.email=t@example.com",
                                 "-c", "init.defaultBranch=main", "-c", "commit.gpgsign=false"] + arguments)
        }
        func write(_ text: String, _ path: String) throws {
            let url = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try text.write(to: url, atomically: true, encoding: .utf8)
        }
        try git("init", "-q")
        try write("let a = 1\n", "Sources/A.swift")
        try write("import XCTest\nfinal class ATests: XCTestCase {}\n", "Tests/ATests/ATests.swift")
        try git("add", ".")
        try git("commit", "-qm", "first")
        try git("checkout", "-qb", "other")
        try write("let a = 2\n", "Sources/A.swift")
        try write("import XCTest\nfinal class ATests: XCTestCase { func t() {} }\n", "Tests/ATests/ATests.swift")
        try git("commit", "-qam", "other")
        try git("checkout", "-q", "main")
        try write("let a = 3\n", "Sources/A.swift")
        try write("import XCTest\nfinal class ATests: XCTestCase { func u() {} }\n", "Tests/ATests/ATests.swift")
        try git("commit", "-qam", "main")
        // The merge stops on the conflicts (git exits 1), which leaves both paths unmerged
        #expect(throws: (any Error).self) { try git("merge", "-q", "other") }
        let listing = try GitDiff.git(["-C", root.path, "ls-files", "-co", "--", "*.swift"])
        #expect(listing.split(separator: "\n").filter { $0 == "Sources/A.swift" }.count == 3, "\(listing)")

        let selection = try WorkCopyFiles.select(root: root, patterns: [])
        #expect(selection.included == ["Sources/A.swift"])
        #expect(selection.excluded.map(\.file) == ["Tests/ATests/ATests.swift"])
        let files = try RunSelection.defaultFiles(root: root, patterns: [], packageDirectory: nil, changed: nil)
        #expect(files.files == ["Sources/A.swift"])
        #expect(files.excluded.counts == ["test-code": 1])
    }
}
