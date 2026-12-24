import Foundation
@testable import MutatorCore
import SwiftParser
import SwiftSyntax
import Testing

/// The basic operators (the tests of the other operators name theirs, so that the counts here do not change).
let basicOperatorOptions = GeneratorOptions(operators: Set(MutationOperator.allCases).subtracting(
    [.conditionNegation, .returnNegation, .operandRemoval, .arithmetic, .nilCoalescingDefault, .minMax,
     .emptyBody, .compoundAssignment, .switchCaseRemoval, .tryOptionalNil, .conditionConstant, .guardRemoval,
     .returnCase, .implicitReturnValue, .closureStatementRemoval, .collectionMethod, .bitwise, .bitwiseAssignment, .argumentRemoval]))

/// The operators for conditions and operands as well (without those that are off by default); the others are named by each test.
let defaultOperatorOptions = GeneratorOptions(operators: Set(MutationOperator.allCases).subtracting([.nilCoalescingDefault, .arithmetic]).subtracting(
    [.emptyBody, .compoundAssignment, .switchCaseRemoval, .tryOptionalNil, .conditionConstant, .guardRemoval,
     .returnCase, .implicitReturnValue, .closureStatementRemoval, .collectionMethod, .bitwise, .bitwiseAssignment, .argumentRemoval]))

/// Only return-case, implicit-return-value and closure-statement-removal.
let returnAndClosureOptions = GeneratorOptions(operators: [.returnCase, .implicitReturnValue, .closureStatementRemoval])

func generate(_ source: String, options: GeneratorOptions = basicOperatorOptions) -> GenerationResult {
    MutantGenerator(options: options).generate(source: source, filePath: "Test.swift")
}

func process(_ source: String, firstID: Int = 0, changedLines: [ClosedRange<Int>]? = nil,
             options: GeneratorOptions = basicOperatorOptions) -> FileResult {
    processWith(source, firstID: firstID, changedLines: changedLines, options: options)
}

func process(options: GeneratorOptions, _ source: String) -> FileResult {
    processWith(source, firstID: 0, changedLines: nil, options: options)
}

private func processWith(_ source: String, firstID: Int, changedLines: [ClosedRange<Int>]?, options: GeneratorOptions) -> FileResult {
    FileProcessor(options: options).process(source: source, file: "Test.swift", firstID: firstID, changedLines: changedLines)
}

/// ミュータントの書き換わる部分のテキストを、元のソースのバイト範囲から取り出す。
func pointText(_ source: String, _ range: ByteRange) -> String {
    let bytes = Array(source.utf8)
    return String(decoding: bytes[range.start..<range.end], as: UTF8.self)
}

/// 1件のミュータントだけを適用したソース（スイッチを使わない、素朴な書き換え）。
/// The rewrite of `xcmutate show` and `apply`; the oracle tests compare it with the embedded switch.
func applySingle(_ source: String, _ mutant: Mutant) -> String {
    guard let applied = SingleMutation.apply(mutant, to: source) else {
        Issue.record("the region of mutant \(mutant.id) (\(mutant.operator.rawValue)) does not hold its original expression")
        return source
    }
    return applied
}

func ignoredReasons(_ result: GenerationResult) -> [IgnoreReason] {
    result.ignored.map(\.reason)
}

/// 埋め込み後のテキストが構文エラーなくパースでき、静的検査が通ることを確かめる。
func expectValidInstrumentation(_ result: FileResult, sourceLocation: Testing.SourceLocation = #_sourceLocation) {
    #expect(result.verification.isValid, "\(result.verification.problems)", sourceLocation: sourceLocation)
    #expect(!Parser.parse(source: result.instrumented).hasError, "instrumented source has syntax errors:\n\(result.instrumented)", sourceLocation: sourceLocation)
}

/// リポジトリのルート（このファイルから2つ上）。
let repositoryRoot: URL = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

/// `swiftc` を実行する。使えない環境では `nil`。
func runProcess(_ executable: String, _ arguments: [String], environment: [String: String]? = nil) -> (status: Int32, output: String)? {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments
    if let environment {
        process.environment = ProcessInfo.processInfo.environment.merging(environment) { $1 }
    }
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = pipe
    do { try process.run() } catch { return nil }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return (process.terminationStatus, String(decoding: data, as: UTF8.self))
}

extension Array {
    /// 要素がちょうど1つならそれを返す。
    var only: Element? { count == 1 ? first : nil }
}

/// How the tests that compile programs run `swiftc`: on macOS through `xcrun`, elsewhere the `swiftc` found on `PATH`
/// (the toolchain that builds and runs the tests, as in the Linux jobs of CI). `nil` when there is none.
let swiftcCommand: [String]? = {
    #if canImport(Darwin)
    return FileManager.default.isExecutableFile(atPath: "/usr/bin/xcrun") ? ["/usr/bin/xcrun", "swiftc"] : nil
    #else
    let directories = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":")
    return directories.map { "\($0)/swiftc" }.first { FileManager.default.isExecutableFile(atPath: $0) }.map { [$0] }
    #endif
}()

/// Whether the tests that compile programs with `swiftc` can run.
let swiftcAvailable = swiftcCommand != nil

/// Whether `xcrun` is there: the tests that compile for Apple's SDKs need it.
let xcrunAvailable = FileManager.default.isExecutableFile(atPath: "/usr/bin/xcrun")

/// Runs `swiftc` with `arguments` (`swiftcCommand`); `nil` when it cannot be started.
func runSwiftc(_ arguments: [String], environment: [String: String]? = nil) -> (status: Int32, output: String)? {
    guard let command = swiftcCommand else { return nil }
    return runProcess(command[0], Array(command.dropFirst()) + arguments, environment: environment)
}

/// The file name of a shared library named `name`, as the platform's linker looks for it with `-l<name>`.
func sharedLibraryFileName(_ name: String) -> String {
    #if canImport(Darwin)
    return "lib\(name).dylib"
    #else
    return "lib\(name).so"
    #endif
}

/// The files that the tests write, in one directory of the test process below the temporary directory
/// (`xcmutate-tests/<pid>`). It is removed when the process exits, and by the next test process when this one did not
/// exit (it was killed, or a test crashed), so that files a test does not remove itself do not pile up in the user's
/// temporary directory: thousands of them made listing that directory take many seconds.
enum Scratch {
    static let parent = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("xcmutate-tests")

    static let root: URL = {
        let fm = FileManager.default
        // Those of test processes that no longer exist
        for name in (try? fm.contentsOfDirectory(atPath: parent.path)) ?? [] {
            guard let pid = Int32(name), pid != getpid(), !(kill(pid, 0) == 0 || errno == EPERM) else { continue }
            try? fm.removeItem(at: parent.appendingPathComponent(name))
        }
        let root = parent.appendingPathComponent(String(getpid()))
        try? fm.createDirectory(at: root, withIntermediateDirectories: true)
        atexit { try? FileManager.default.removeItem(at: Scratch.root) }
        return root
    }()

    /// A new path below `root`, `<name>-<UUID><suffix>`; nothing is created there.
    static func unique(_ name: String, suffix: String = "") -> URL {
        root.appendingPathComponent("\(name)-\(UUID().uuidString)\(suffix)")
    }
}

/// Runs `body` with a new temporary directory and removes it afterwards.
func withTemporaryDirectory<T>(_ prefix: String = "xcmutate-tests", _ body: (URL) throws -> T) throws -> T {
    let directory = Scratch.unique(prefix)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    return try body(directory)
}

/// Writes a script that a test runs as a program (a fake `gh`, `xcrun` or tool), executable, through a descriptor with
/// `O_CLOEXEC`. Foundation's writes leave the descriptor inheritable: on Linux, a process that another test starts
/// while the file is open keeps it open for writing for as long as it runs, and running the script then fails with
/// ETXTBSY ("Text file busy").
func writeExecutable(_ text: String, to url: URL) throws {
    let descriptor = open(url.path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0o755)
    guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    defer { close(descriptor) }
    var rest = Array(text.utf8)[...]
    while !rest.isEmpty {
        let written = rest.withUnsafeBytes { write(descriptor, $0.baseAddress, $0.count) }
        if written < 0 {
            if errno == EINTR { continue }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        rest = rest.dropFirst(written)
    }
    guard fchmod(descriptor, 0o755) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
}

/// Compiles `source` with `swiftc` (really compiles: errors that only appear after type checking, such as a
/// missing return, are found). Returns the compiler's exit status and output, and the path of the executable.
func compileSwift(_ source: String, in directory: URL, name: String, arguments: [String] = ["-swift-version", "6"]) throws -> (status: Int32, output: String, executable: String) {
    let file = directory.appendingPathComponent("\(name).swift")
    let executable = directory.appendingPathComponent(name).path
    try source.write(to: file, atomically: true, encoding: .utf8)
    let result = try #require(runSwiftc(arguments + ["-o", executable, file.path]))
    return (result.status, result.output, executable)
}
