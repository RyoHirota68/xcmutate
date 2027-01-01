import Foundation
@testable import MutatorRunner
@testable import xcmutate
import Testing

/// The files of a run without file arguments (`WorkCopyFiles`, `RunSelection.defaultFiles`), from the listing of git.
@Suite struct WorkCopyFilesTests {
    /// In a merge with a conflict, git lists the conflicted path once per stage; the run takes it once, both among the
    /// files it mutates and among those it leaves out (#511).
    /// A repository in a merge that stopped on conflicts in `Sources/A.swift`, `Tests/ATests/ATests.swift` and
    /// `Resources/data.txt` (not a file that is mutated), with a tracked file deleted from the working tree and a
    /// submodule entry.
    static func withConflictedMerge(_ body: (URL) throws -> Void) throws {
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
        try write("one\n", "Resources/data.txt")
        try write("gone\n", "Resources/deleted.txt")
        try git("add", ".")
        // A submodule entry: git lists its path, which is a directory in the working tree
        try git("update-index", "--add", "--cacheinfo", "160000,1111111111111111111111111111111111111111,Vendor/Lib")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Vendor/Lib"), withIntermediateDirectories: true)
        try git("commit", "-qm", "first")
        try git("checkout", "-qb", "other")
        try write("let a = 2\n", "Sources/A.swift")
        try write("import XCTest\nfinal class ATests: XCTestCase { func t() {} }\n", "Tests/ATests/ATests.swift")
        try write("two\n", "Resources/data.txt")
        try git("commit", "-qam", "other")
        try git("checkout", "-q", "main")
        try write("let a = 3\n", "Sources/A.swift")
        try write("import XCTest\nfinal class ATests: XCTestCase { func u() {} }\n", "Tests/ATests/ATests.swift")
        try write("three\n", "Resources/data.txt")
        try git("commit", "-qam", "main")
        // The merge stops on the conflicts (git exits 1), which leaves the paths unmerged
        #expect(throws: (any Error).self) { try git("merge", "-q", "other") }
        try FileManager.default.removeItem(at: root.appendingPathComponent("Resources/deleted.txt"))
        let listing = try GitDiff.git(["-C", root.path, "ls-files", "-co"])
        for path in ["Sources/A.swift", "Tests/ATests/ATests.swift", "Resources/data.txt"] {
            #expect(listing.split(separator: "\n").filter { $0 == path }.count == 3, "\(listing)")
        }
        try body(root)
    }

    /// In a merge with a conflict, git lists the conflicted path once per stage; the run takes it once, both among the
    /// files it mutates and among those it leaves out (#511).
    @Test func aFileInAConflictedMergeIsTakenOnce() throws {
        try Self.withConflictedMerge { root in
            let selection = try WorkCopyFiles.select(root: root, patterns: [])
            #expect(selection.included == ["Sources/A.swift"])
            #expect(selection.excluded.map(\.file) == ["Tests/ATests/ATests.swift"])
            let files = try RunSelection.defaultFiles(root: root, patterns: [], packageDirectory: nil, changed: nil)
            #expect(files.files == ["Sources/A.swift"])
            #expect(files.excluded.counts == ["test-code": 1])
        }
    }

    /// The default selection takes no file inside a work directory of the tool (its copy of the sources), also where
    /// git does not ignore it; a file in a directory with the same name start stays (#651).
    @Test func theDefaultSelectionLeavesOutWorkDirectories() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("xcmutate-tests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        for (path, text) in [("Sources/A.swift", "let a = 1\n"), ("build/xcmutate/src/Sources/A.swift", "let a = 1\n"), ("build/xcmutate2/B.swift", "let b = 1\n")] {
            let url = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try text.write(to: url, atomically: true, encoding: .utf8)
        }
        _ = try GitDiff.git(["-C", root.path, "init", "-q"])
        WorkDirectoryInfo.write(to: root.appendingPathComponent("build/xcmutate"), root: root, interruptedBy: nil)
        let selection = try WorkCopyFiles.select(root: root, patterns: [])
        #expect(selection.included.sorted() == ["Sources/A.swift", "build/xcmutate2/B.swift"])
        #expect(GitPathList.outsideWorkDirectories(["build/xcmutate/x", "build/xcmutate", "a/b"], root: root) == ["build/xcmutate", "a/b"])
    }

    /// The work copy takes each conflicted path once, with the bytes of the working tree (the conflict markers
    /// included), and still leaves out a deleted file and a submodule's directory (#651).
    @Test func theWorkCopyTakesAConflictedFileOnceAsItIsInTheWorkingTree() throws {
        try Self.withConflictedMerge { root in
            let listed = try WorkCopy.listFiles(root: root, interruptedBy: nil)
            #expect(listed.count == Set(listed).count, "\(listed)")
            #expect(listed.filter { $0 == "Resources/data.txt" }.count == 1)
            let copy = root.deletingLastPathComponent().appendingPathComponent("copy-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: copy) }
            let copied = try WorkCopy.create(from: root, to: copy, interruptedBy: nil)
            let data = try Data(contentsOf: copy.appendingPathComponent("Resources/data.txt"))
            #expect(data == (try Data(contentsOf: root.appendingPathComponent("Resources/data.txt"))))
            #expect(String(decoding: data, as: UTF8.self).contains("<<<<<<<"))
            #expect(!FileManager.default.fileExists(atPath: copy.appendingPathComponent("Resources/deleted.txt").path))
            #expect(!FileManager.default.fileExists(atPath: copy.appendingPathComponent("Vendor/Lib").path))
            // Sources/A.swift, Tests/ATests/ATests.swift and Resources/data.txt, once each
            #expect(copied == 3)
        }
    }
}
