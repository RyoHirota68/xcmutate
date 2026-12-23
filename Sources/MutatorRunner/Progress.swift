import Foundation
import MutatorCore

/// What a run is doing, for people and for programs.
///
/// - Phases. The run says which phase it is in (`begin`): the work copy, the build, the baseline, the mutants, the
///   final baseline. A phase ends when the next one begins, or with `end`.
/// - The heartbeat. When nothing has been printed for `interval` seconds, one line says which phase is still running,
///   for how long, and what can be seen of its progress (the files compiled, the tests that ended). A build of a
///   large app is about eight minutes without any other line.
/// - The progress file (`--progress-file`). One JSON object per line: the phases, every printed line, the heartbeats,
///   every mutant's result with the estimate of the time left, and the end of the run with its exit code.
public enum RunProgress {
    /// Version of the lines of the progress file. A field may be added within a version; a field is not removed or
    /// given another meaning without a new version.
    public static let formatVersion = 1

    /// Seconds without a printed line after which the heartbeat says that the phase is still running. A minute: often
    /// enough that a run does not look stopped, rarely enough that a run of an hour adds at most sixty lines.
    nonisolated(unsafe) public static var interval: TimeInterval = {
        if let text = ProcessInfo.processInfo.environment[ToolNaming.environmentPrefix + "HEARTBEAT_SECONDS"], let seconds = TimeInterval(text), seconds > 0 { return seconds }
        return 60
    }()

    private static let lock = NSLock()
    nonisolated(unsafe) private static var file: FileHandle?
    nonisolated(unsafe) private static var phase: (name: String, start: Date, hint: (() -> String?)?)?
    nonisolated(unsafe) private static var lastOutput = Date()
    nonisolated(unsafe) private static var timer: Thread?

    /// Starts writing the progress file at `url` (a new file; with `append`, after what is there).
    public static func open(_ url: URL, append: Bool) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !append || !fm.fileExists(atPath: url.path) { fm.createFile(atPath: url.path, contents: nil) }
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        lock.lock()
        file = handle
        lock.unlock()
    }

    /// Why the run ends with the exit code it is about to throw (a gate that failed, a report that is incomplete, a
    /// run that stopped), for `runEnd`'s `message`: set where the reason is printed.
    nonisolated(unsafe) public static var exitReason: String?

    /// The end of the run: its exit code, then the file is closed.
    public static func finish(exitCode: Int32, message: String? = nil) {
        end()
        var fields: [String: Any] = ["exitCode": Int(exitCode)]
        if let message = message ?? (exitCode == 0 ? nil : exitReason) { fields["message"] = message }
        write("runEnd", fields)
        lock.lock()
        try? file?.close()
        file = nil
        lock.unlock()
    }

    /// A phase begins (the one before ends). `hint` says, for the heartbeat, what can be seen of its progress.
    static func begin(_ name: String, hint: (() -> String?)? = nil) {
        end()
        lock.lock()
        phase = (name, Date(), hint)
        lock.unlock()
        write("phaseStart", ["phase": name])
        startTimer()
    }

    /// The current phase ends.
    static func end() {
        lock.lock()
        let ended = phase
        phase = nil
        lock.unlock()
        if let ended { write("phaseEnd", ["phase": ended.name, "seconds": round1(Date().timeIntervalSince(ended.start))]) }
    }

    /// A line was printed (`progress`).
    static func printed(_ message: String) {
        lock.lock()
        lastOutput = Date()
        lock.unlock()
        write("message", ["text": message])
    }

    /// The result of one mutant.
    static func mutant(index: Int, total: Int, mutant: Mutant, status: MutantStatus, seconds: Double, how: String, remaining: RemainingTime.Estimate) {
        write("mutant", ["index": index, "total": total, "id": mutant.id, "key": mutant.key, "file": mutant.file, "line": mutant.start.line,
                         "operator": mutant.operator.rawValue, "status": status.rawValue, "seconds": round1(seconds), "how": how,
                         "remainingSeconds": Int(remaining.seconds.rounded()), "remainingReliable": remaining.reliable])
    }

    static func write(_ event: String, _ fields: [String: Any]) {
        lock.lock()
        defer { lock.unlock() }
        guard let file else { return }
        var object = fields
        object["version"] = formatVersion
        object["event"] = event
        object["time"] = timestamp(Date())
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes]) else { return }
        file.write(data + Data("\n".utf8))
    }

    /// The heartbeat line for a phase that has run for `elapsed` seconds.
    static func heartbeatLine(phase: String, elapsed: TimeInterval, hint: String?) -> String {
        "\(phase): still running after \(formatElapsed(elapsed))" + (hint.map { " (\($0))" } ?? "")
    }

    static func formatElapsed(_ seconds: TimeInterval) -> String {
        let total = Int(seconds.rounded())
        return total >= 60 ? "\(total / 60)m\(String(format: "%02d", total % 60))s" : "\(total)s"
    }

    private static func startTimer() {
        lock.lock()
        defer { lock.unlock() }
        guard timer == nil else { return }
        let thread = Thread {
            while true {
                Thread.sleep(forTimeInterval: min(5, interval / 4))
                beatIfQuiet()
            }
        }
        thread.name = "xcmutate heartbeat"
        timer = thread
        thread.start()
    }

    private static func beatIfQuiet() {
        lock.lock()
        guard let current = phase, Date().timeIntervalSince(lastOutput) >= interval else {
            lock.unlock()
            return
        }
        lastOutput = Date()
        lock.unlock()
        let elapsed = Date().timeIntervalSince(current.start)
        let hint = current.hint?()
        let line = heartbeatLine(phase: current.name, elapsed: elapsed, hint: hint)
        if !ProgressOutput.silent { FileHandle.standardError.write(Data("\(ToolInfo.name): \(line)\n".utf8)) }
        var fields: [String: Any] = ["phase": current.name, "seconds": round1(elapsed)]
        if let hint { fields["hint"] = hint }
        write("heartbeat", fields)
    }

    /// Tenths of a second, written as such (a `Double` would be written by JSONSerialization as 0.20000000000000001).
    private static func round1(_ value: Double) -> NSDecimalNumber { NSDecimalNumber(string: String(format: "%.1f", value)) }

    private static func timestamp(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }

    // MARK: What a log shows of a phase

    /// What the log of a build shows of its progress, for the heartbeat: with xcodebuild the source files compiled so
    /// far, with `swift build` (`--runner swiftpm`) the build steps of its last `[n / m]` line; nil when the log shows
    /// none of these (SwiftPM writes no `[n / m]` line while it resolves and plans).
    static func buildHint(inLog path: String, swiftPM: Bool) -> String? {
        if swiftPM { return buildSteps(inLog: path).map { "\($0.done) of \($0.total) build steps done so far" } }
        return compiledFiles(inLog: path).map { "\($0) source files compiled so far" }
    }

    /// The last `[n / m]` (or `[n/m]`) line of a `swift build` log: the steps done and all steps known at that time.
    /// SwiftPM writes no `SwiftCompile` or `CompileC` lines, so `compiledFiles` counts nothing there.
    static func buildSteps(inLog path: String) -> (done: Int, total: Int)? {
        guard let text = tail(of: path, maxBytes: 64 << 20) else { return nil }
        for line in text.split(whereSeparator: \.isNewline).reversed() where line.hasPrefix("[") {
            guard let close = line.firstIndex(of: "]") else { continue }
            let numbers = line[line.index(after: line.startIndex)..<close].split(separator: "/")
            guard numbers.count == 2,
                  let done = Int(numbers[0].trimmingCharacters(in: .whitespaces)),
                  let total = Int(numbers[1].trimmingCharacters(in: .whitespaces)) else { continue }
            return (done, total)
        }
        return nil
    }

    /// Source files that a build log shows as compiled so far (`SwiftCompile normal arm64 <file>`, `CompileC <object> <file>`).
    static func compiledFiles(inLog path: String) -> Int? {
        guard let text = tail(of: path, maxBytes: 64 << 20) else { return nil }
        var files: Set<Substring> = []
        for line in text.split(whereSeparator: \.isNewline) {
            if line.hasPrefix("SwiftCompile ") || line.hasPrefix("CompileC ") {
                let words = line.split(separator: " ")
                // The absolute path of the source file (an escaped name such as `Compiling\ Cart.swift` is not counted)
                if let file = words.first(where: { $0.hasPrefix("/") && ($0.hasSuffix(".swift") || $0.hasSuffix(".m") || $0.hasSuffix(".mm") || $0.hasSuffix(".c") || $0.hasSuffix(".cpp")) }) {
                    files.insert(file)
                }
            }
        }
        return files.count
    }

    /// What the logs of one run of the tests show so far: the tests that ended (XCTest's `Test Case '…' passed (`,
    /// `failed (` and `skipped (`, Swift Testing's `✔ Test … passed after` and `✘ Test … failed after`, and for XCTest under
    /// `swift test --parallel` its lines `[n/m] Testing Module.Suite/test`, one when a test's process has ended), the
    /// number of XCTest tests that such a line gives, and whether any line named a test at all. nil when no log
    /// can be read. A log that names no test yet is not a measured zero: `--parallel` writes nothing until its first
    /// test ends, and a host can still be starting.
    struct TestProgress: Equatable {
        var ended: Int
        /// `[n/m]`: n and m, the XCTest tests that ended and all of them.
        var parallel: (ended: Int, total: Int)?
        var namedTests: Bool

        static func == (a: TestProgress, b: TestProgress) -> Bool {
            a.ended == b.ended && a.parallel?.ended == b.parallel?.ended && a.parallel?.total == b.parallel?.total && a.namedTests == b.namedTests
        }

        /// "1,234 of 8,321 tests ended so far", "12 tests ended so far", or "no test is named in the log yet"; `when`
        /// is "so far" or "when it was stopped".
        func text(_ when: String) -> String {
            guard namedTests else { return when == "so far" ? "no test is named in the log yet" : "no test was named in the log" }
            let verb = when == "so far" ? "ended" : "had ended"
            if let parallel {
                let others = ended - parallel.ended
                return others == 0
                    ? "\(parallel.ended) of \(parallel.total) tests \(verb) \(when)"
                    : "\(ended) tests \(verb) \(when), \(parallel.ended) of the \(parallel.total) XCTest tests among them"
            }
            return "\(ended) test\(ended == 1 ? "" : "s") \(verb) \(when)"
        }
    }

    static func testProgress(inLogs paths: [String]) -> TestProgress? {
        let texts = paths.compactMap { tail(of: $0, maxBytes: 64 << 20) }
        guard !texts.isEmpty else { return nil }
        var progress = TestProgress(ended: 0, parallel: nil, namedTests: false)
        // The same test's line can be in more than one of the logs: with --select-tests reach the test process
        // writes its lines into the trace too, and xcodebuild also writes them into its own log. Each kind of line
        // is counted in each log, and the largest count of each kind is taken (a log that started later has fewer).
        // SwiftPM's [n/m] lines number the XCTest tests themselves: when there are any, they count XCTest.
        var xctestEnded = 0
        var testingEnded = 0
        for text in texts {
            var xctestHere = 0
            var testingHere = 0
            for raw in text.split(whereSeparator: \.isNewline) {
                let line = raw.drop { $0 == "\u{200B}" }
                if line.hasPrefix("Test Case '") {
                    progress.namedTests = true
                    if line.contains("' passed (") || line.contains("' failed (") || line.contains("' skipped (") { xctestHere += 1 }
                } else if line.hasPrefix("\u{25C7} Test ") || line.hasPrefix("\u{2714} Test ") || line.hasPrefix("\u{2718} Test ") {
                    let rest = line.dropFirst(7)
                    if rest.hasPrefix("run ") || rest.hasPrefix("case ") { continue }
                    progress.namedTests = true
                    if !line.hasPrefix("\u{25C7}"), line.contains(" passed after ") || line.contains(" failed after ") { testingHere += 1 }
                } else if line.hasPrefix("["), line.contains("] Testing "), let close = line.firstIndex(of: "]") {
                    let numbers = line[line.index(after: line.startIndex)..<close].split(separator: "/")
                    if numbers.count == 2, let n = Int(numbers[0]), let m = Int(numbers[1]) {
                        progress.namedTests = true
                        if n > (progress.parallel?.ended ?? -1) { progress.parallel = (n, m) }
                    }
                }
            }
            xctestEnded = max(xctestEnded, xctestHere)
            testingEnded = max(testingEnded, testingHere)
        }
        progress.ended = testingEnded + (progress.parallel?.ended ?? xctestEnded)
        return progress
    }

    /// The logs of one run of the tests, as `log`: with `--runner swiftpm --select-tests reach` the XCTest and Swift
    /// Testing commands write `<name>.xctest.log` and `<name>.swift-testing.log`, and `<name>.log` only at the end.
    /// With `--select-tests reach` the test process writes the lines of its tests into the trace file from the
    /// first switch on: `trace` is read too. The parts are read instead of `<name>.log` when they exist (that file
    /// is the two of them joined, written when the run ends).
    static func testLogs(_ log: String, trace: String? = nil) -> [String] {
        let base = (log as NSString).deletingPathExtension
        let parts = [base + ".xctest.log", base + ".swift-testing.log"].filter { FileManager.default.fileExists(atPath: $0) }
        return (parts.isEmpty ? [log] : parts) + (trace.map { [$0] } ?? [])
    }

    private static func tail(of path: String, maxBytes: Int) -> String? {
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        let start = size > UInt64(maxBytes) ? size - UInt64(maxBytes) : 0
        try? handle.seek(toOffset: start)
        guard let data = try? handle.readToEnd() else { return nil }
        return String(decoding: data, as: UTF8.self)
    }
}

/// A value that the run changes while the heartbeat's hint reads it from its own thread.
final class ProgressValue<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value

    init(_ value: Value) { stored = value }

    var value: Value {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); defer { lock.unlock() }; stored = newValue }
    }
}
