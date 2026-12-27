import Foundation
import Testing

// The helpers of the tests of the repository's scripts: the ones of Tests/MutatorCoreTests/TestSupport.swift that use
// Foundation only. This target depends on none of the tool's modules (Package.swift), so nothing here or in its tests
// can run the tool's code; scripts/self-mutation.sh leaves the target out for that reason (#404).

/// The root of the repository (three levels above this file).
let repositoryRoot: URL = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

/// Runs `executable` with `arguments` and returns its exit status and its output (standard output and error); `nil` when it cannot be started.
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
    /// The element, when there is exactly one.
    var only: Element? { count == 1 ? first : nil }
}

/// How the tests that compile programs run `swiftc`: on macOS through `xcrun`, elsewhere the `swiftc` found on `PATH`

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

/// Runs `body` with a new temporary directory and removes it afterwards, for a test that awaits.
func withTemporaryDirectory<T>(_ prefix: String = "xcmutate-tests", _ body: (URL) async throws -> T) async throws -> T {
    let directory = Scratch.unique(prefix)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    return try await body(directory)
}

/// Runs `body` on every element of `items`, `width` at a time, each
/// on a thread of its own, and returns the results in the order of `items`, whatever order they finished in. For tests
/// that compile or run programs that do not depend on each other: `body` starts processes and waits for them, which
/// blocks its thread (on a thread of the cooperative pool, which the other suites run on, it would hold that thread
/// from them). `body` records no issue: it returns what it saw, and the test checks that afterwards, in its own task.
func concurrently<Item: Sendable, Result: Sendable>(_ items: [Item], width: Int,
                                                    _ body: @escaping @Sendable (Item) -> Result) async -> [Result] {
    await withTaskGroup(of: (Int, Result).self) { group in
        var results: [Int: Result] = [:]
        for (index, item) in items.enumerated() {
            if index >= max(1, width), let (done, result) = await group.next() { results[done] = result }
            group.addTask {
                await withCheckedContinuation { continuation in
                    Thread { continuation.resume(returning: (index, body(item))) }.start()
                }
            }
        }
        for await (done, result) in group { results[done] = result }
        return items.indices.map { results[$0]! }
    }
}

/// Writes a script that a test runs as a program (a fake `gh`, `xcrun` or tool), executable, through a descriptor with
/// `O_CLOEXEC`. Foundation's writes leave the descriptor inheritable: on Linux, a process that another test starts
/// while the file is open keeps it open for writing for as long as it runs, and running the script then fails with
/// ETXTBSY ("Text file busy").
func writeExecutable(_ text: String, to url: URL) throws {
    try writeClosedOnExec(Array(text.utf8), to: url, mode: 0o755)
}

/// Copies a file of the repository that a test may run as a program (a script of scripts/), with its permissions,
/// through a descriptor with `O_CLOEXEC`, for the reason of writeExecutable: `FileManager.copyItem` writes through
/// an inheritable descriptor too (#549).
func copyExecutable(from source: URL, to target: URL) throws {
    let mode = try FileManager.default.attributesOfItem(atPath: source.path)[.posixPermissions] as? Int ?? 0o644
    try writeClosedOnExec(Array(try Data(contentsOf: source)), to: target, mode: mode_t(mode & 0o7777))
}

private func writeClosedOnExec(_ bytes: [UInt8], to url: URL, mode: mode_t) throws {
    let descriptor = open(url.path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, mode)
    guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    defer { close(descriptor) }
    var rest = bytes[...]
    while !rest.isEmpty {
        let written = rest.withUnsafeBytes { write(descriptor, $0.baseAddress, $0.count) }
        if written < 0 {
            if errno == EINTR { continue }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        rest = rest.dropFirst(written)
    }
    guard fchmod(descriptor, mode) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
}
