import Foundation
import Testing

/// The tests write the programs they run (fake scripts and tools) with `writeExecutable` or `copyExecutable`, through a
/// descriptor that a process started by another test does not inherit. A file written by Foundation and then made
/// executable may still be open for writing in such a process, and running it fails on Linux with ETXTBSY ("Text file
/// busy"): it made `RegressionBatchesTests` fail once in CI (#606).
@Suite struct ExecutableTestFilesTests {
    /// A mode with an execute bit for anyone (the tests run as the owner, so 0o700 counts too); the helpers in the
    /// `TestSupport` files are left out, since they set the mode on their own descriptor.
    static let madeExecutable = try! NSRegularExpression(pattern: #"posixPermissions:\s*0o[0-7]*[1357][0-7]*\b"#)

    /// Lines (file, text) that set such a mode on a directory, which is not run: `ControlRunTests` makes a directory
    /// in the work copy unremovable, and removable again at the end.
    static let directories = [("MutatorCoreTests/ControlRunTests.swift", "[.posixPermissions: 0o500], ofItemAtPath: path.path)"),
                              ("MutatorCoreTests/ControlRunTests.swift", "[.posixPermissions: 0o700], ofItemAtPath: copy.appendingPathComponent(left.name).path)")]

    /// The lines of `text` (the file `file` under Tests/) that make a file executable after it was written.
    static func offenders(in text: String, file: String = "") -> [String] {
        text.split(separator: "\n").map(String.init).filter { line in
            madeExecutable.numberOfMatches(in: line, range: NSRange(line.startIndex..., in: line)) > 0
                && !directories.contains { file == $0.0 && line.contains($0.1) }
        }
    }

    @Test func thePatternFindsEveryModeThatMakesAFileExecutable() {
        for mode in ["0o755", "0o775", "0o777", "0o713", "0o700", "0o744", "0o750", "0o100"] {
            #expect(Self.offenders(in: "try FileManager.default.setAttributes([.posixPermissions: \(mode)], ofItemAtPath: fake.path)").count == 1, "\(mode)")
        }
        #expect(Self.offenders(in: "setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)").isEmpty)
        #expect(Self.offenders(in: "setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)").isEmpty)
        // The directory that ControlRunTests makes unremovable and removable again, there only
        let restore = "try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: copy.appendingPathComponent(left.name).path)"
        #expect(Self.offenders(in: restore, file: "MutatorCoreTests/ControlRunTests.swift").isEmpty)
        #expect(Self.offenders(in: "try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: path.path)",
                               file: "MutatorCoreTests/ControlRunTests.swift").isEmpty)
        #expect(Self.offenders(in: restore, file: "ScriptTests/OtherTests.swift").count == 1)
    }

    @Test func noTestMakesAWrittenFileExecutableItself() throws {
        let tests = repositoryRoot.appendingPathComponent("Tests")
        let files = try #require(FileManager.default.enumerator(atPath: tests.path)).compactMap { $0 as? String }
            .filter { $0.hasSuffix(".swift") && !$0.hasSuffix("TestSupport.swift") && !$0.hasSuffix("ExecutableTestFilesTests.swift") }
        #expect(!files.isEmpty)
        let found = try files.flatMap { file in
            Self.offenders(in: try String(contentsOf: tests.appendingPathComponent(file), encoding: .utf8), file: file).map { "\(file): \($0)" }
        }
        #expect(found.isEmpty, "use writeExecutable or copyExecutable: \(found)")
    }
}
