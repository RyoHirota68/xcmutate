import Foundation
import Testing

/// The tests write the programs they run (fake scripts and tools) with `writeExecutable` or `copyExecutable`, through a
/// descriptor that a process started by another test does not inherit. A file written by Foundation and then made
/// executable may still be open for writing in such a process, and running it fails on Linux with ETXTBSY ("Text file
/// busy"): it made `RegressionBatchesTests` fail once in CI.
@Suite struct ExecutableTestFilesTests {
    /// What makes a file executable for everyone after the fact; the helpers in the `TestSupport` files are the
    /// exception, since they set the mode on their own descriptor.
    static let madeExecutable = try! NSRegularExpression(pattern: #"posixPermissions:\s*0o7[0-7][15]"#)

    static func offenders(in text: String) -> Int {
        madeExecutable.numberOfMatches(in: text, range: NSRange(text.startIndex..., in: text))
    }

    @Test func thePatternFindsAFileMadeExecutableAfterItWasWritten() {
        #expect(Self.offenders(in: "try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fake.path)") == 1)
        #expect(Self.offenders(in: "attributes: [.posixPermissions: 0o775]") == 1)
        // A directory made writable again, and a file that is not executable
        #expect(Self.offenders(in: "setAttributes([.posixPermissions: 0o700], ofItemAtPath: copy.path)") == 0)
        #expect(Self.offenders(in: "setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)") == 0)
    }

    @Test func noTestMakesAWrittenFileExecutableItself() throws {
        let tests = repositoryRoot.appendingPathComponent("Tests")
        let files = try #require(FileManager.default.enumerator(atPath: tests.path)).compactMap { $0 as? String }
            .filter { $0.hasSuffix(".swift") && !$0.hasSuffix("TestSupport.swift") && !$0.hasSuffix("ExecutableTestFilesTests.swift") }
        #expect(!files.isEmpty)
        let found = try files.filter { Self.offenders(in: try String(contentsOf: tests.appendingPathComponent($0), encoding: .utf8)) > 0 }
        #expect(found.isEmpty, "use writeExecutable or copyExecutable in \(found)")
    }
}
