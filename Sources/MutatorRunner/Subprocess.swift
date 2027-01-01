#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
import Foundation

/// How a child process ended.
public struct ProcessOutcome: Sendable {
    /// Exit code. 128 + the signal number if it was stopped by a signal.
    public var status: Int32
    public var timedOut: Bool
    public var duration: TimeInterval
    /// With a `LogWatch`: seconds from the start of the process until one of the markers was in its log; nil if none was.
    public var firstMarkerAfter: TimeInterval?
    /// With a `LogWatch`: what stopped the process, if the watch did: `startup` (no test had started in time),
    /// `afterStart` (the time allowed after the first test), `stall` (one test did not end in time), `crash`
    /// (`xcodebuild` said that it restarts the host after an unexpected exit), or `allowance` (it said so after a test
    /// had gone past the execution time allowance of a test plan, `LogWatch.allowanceExceeded`).
    public var watchLimit: String?
    /// With `watchLimit == "crash"`: the test that had started last, as the log names it.
    public var crashedIn: String?
    /// With `watchLimit == "crash"` or `"stall"`: the tests that had started and not ended when the run was stopped.
    /// With `"allowance"`: the test that went past the allowance.
    public var runningAtStop: [String] = []
    /// With `watchLimit == "crash"`: true if the log shows a failure of a test (an assertion that failed) between the
    /// start of that test and the unexpected exit.
    public var failedBeforeCrash: Bool?
    /// With a `LogWatch` that has a `stallLimit`: the longest time, once the first test had started, in which the log
    /// got no line of a test or suite starting or ending.
    public var longestQuiet: TimeInterval?
    /// A limit of the run had been reached when the log showed the host going down (`LogWatch.hostEndingLine`), and
    /// the run was given as long again as that limit for xcodebuild to write that it restarts the host. nil: no
    /// limit was extended.
    public var hostEnding: HostEnding?
    /// When a run that was extended for a host going down was stopped at a limit: seconds from the start until that
    /// limit had been reached (the time it was given after that is not part of the limit it exceeded).
    public var limitReachedAt: TimeInterval?

    public struct HostEnding: Sendable, Equatable {
        /// The line in the log that said that a process ends at a trap or an uncaught exception.
        public var line: String
        /// The limit that was reached, as `watchLimit` names it; nil: the limit of the whole run.
        public var limit: String?
        /// Seconds from the moment the limit was reached until the run ended (at the restart line, when the time
        /// given once more ran out, or when it was withdrawn).
        public var afterLimit: TimeInterval
        /// A test started after the line, so it was not the host's end: the run was stopped then.
        public var withdrawn = false
        /// The process ended on its own in the time given once more, without xcodebuild's restart line: it counts as
        /// stopped where the limit was reached.
        public var endedOnItsOwn = false
    }
    /// With `watchLimit == "allowance"`: the line in which the test went past the allowance.
    public var allowanceLine: String?
}

/// Watches the log of a child process for the first sign that the tests have started (a line that XCTest or Swift
/// Testing writes when a suite or a test starts), and applies two limits that the one limit of a whole run is too
/// coarse for: how long the process may take until then, and how long it may go on from then.
struct LogWatch: Sendable, Equatable {
    static let testStartMarkers = ["Test Suite '", "Test Case '", "\u{25C7} Test "]
    var markers = LogWatch.testStartMarkers
    /// Seconds allowed until a marker is seen; nil: only the limit of the whole run applies.
    var startupLimit: TimeInterval?
    /// Seconds allowed after a marker was seen; nil: only the limit of the whole run applies.
    var afterStart: TimeInterval?
    /// Seconds allowed without a new line of a test or suite that starts or ends, once the first was seen: the time
    /// one test may take. nil: no such limit.
    var stallLimit: TimeInterval?
    /// Further files in which the lines of tests can appear, besides the log of the process. With `--select-tests
    /// reach` the test process of the baseline writes its standard error, and with it every line that XCTest and
    /// Swift Testing print, into the trace file (so that the tests can be told from the switches they reach); the
    /// log of `xcodebuild` then has no line of a test from the first switch on.
    var alsoWatch: [String] = []
    /// Stop as soon as `xcodebuild` says that it restarts the host after an unexpected exit. Under `xcodebuild` a
    /// host that crashes is started again for the remaining tests, as often as it crashes; the first crash is
    /// what there is to learn.
    var stopAtCrash = false

    static let progressMarkers = testStartMarkers + ["\u{2714} Test ", "\u{2718} Test "]
    /// Lines that say that the tests of a run have ended (XCTest's outermost suite, Swift Testing's run). What comes
    /// after them is not a test: xcodebuild collecting results, the host going down. The limit for one test does
    /// not apply from there on; the limit of the run still does.
    static let endMarkers = ["Test Suite 'All tests' passed", "Test Suite 'All tests' failed", "Test Suite 'Selected tests' passed",
                             "Test Suite 'Selected tests' failed", "\u{2714} Test run with ", "\u{2718} Test run with "]
    static let crashMarker = "Restarting after unexpected exit, crash, or test timeout"
    /// Parts of the lines that a process writes when it ends at a Swift trap or an uncaught exception.
    static let hostEndingMarkers = ["Fatal error:", "Precondition failed:", "Assertion failed:",
                                    "*** Terminating app due to uncaught exception", "libc++abi: terminating"]

    /// The first line that says that a process ends at a trap or an uncaught exception (`hostEndingMarkers`), when no
    /// test or suite started after it; nil otherwise. The line does not say which process wrote it (the host,
    /// or a process that a test started), so it is not evidence of a crash: it only says that xcodebuild may be about
    /// to write that it restarts the host, which is.
    static func hostEndingLine(in log: String) -> String? { hostEnding(in: log)?.line }

    /// As `hostEndingLine`, with the number of the line in the log (counted from 0), which tells it from a later
    /// line with the same text.
    static func hostEnding(in log: String) -> (line: String, number: Int)? {
        var found: (line: String, number: Int)?
        for (number, line) in log.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).enumerated() {
            // Swift Testing puts a zero-width space before some of its lines
            let raw = line.drop { $0 == "\u{200B}" }
            // Only a test or suite that starts shows that the host went on: Swift Testing runs tests side by side, and
            // other tests of a host that has trapped can still end while it goes down
            let started = (raw.hasPrefix("Test Case '") || raw.hasPrefix("Test Suite '")) && raw.contains("' started")
                || (raw.hasPrefix("\u{25C7} Test ") && raw.hasSuffix(" started."))
            if started {
                found = nil
            } else if found == nil, hostEndingMarkers.contains(where: { raw.contains($0) }) {
                found = (String(raw.prefix(300)), number)
            }
        }
        return found
    }

    /// Whether a line of the log says that a test went past the execution time allowance of a test plan, after which
    /// `xcodebuild` ends the host and writes `crashMarker` as it does after a crash. XCTest writes `Test Case '-[Class
    /// method]' exceeded execution time allowance of 1 minute. The test may have hung; …` (the duration in the language
    /// of the user's locale), Swift Testing `✘ Test name() recorded an issue at File.swift:12:6: Time limit was
    /// exceeded: 60.000 seconds` (the same in Xcode 26.6 and 27.2). XCTest's form for a process paused in the
    /// debugger (`…, however enforcement is disabled …`) does not stop the test and is not taken.
    static func isAllowanceLine<S: StringProtocol>(_ line: S) -> Bool {
        let raw = line.drop { $0 == "\u{200B}" }
        if raw.hasPrefix("Test Case '") { return raw.contains("' exceeded execution time allowance of ") && !raw.contains(", however enforcement is disabled") }
        return raw.hasPrefix("\u{2718} Test ") && raw.contains(" recorded an issue") && raw.contains(": Time limit was exceeded: ")
    }

    /// Whether a line says that a test went past the execution time allowance of a test plan in any form that ends the
    /// test: those of `isAllowanceLine`, and the issue that Xcode's test harness records for it, `… error: -[Class
    /// method] : Test exceeded execution time allowance of 1 minute`. Used where such a line only shows that the run
    /// went on; a restart is told from a crash only with `isAllowanceLine`, whose forms name a test that was running.
    static func mentionsAllowanceExceeded<S: StringProtocol>(_ line: S) -> Bool {
        isAllowanceLine(line) || line.contains("Test exceeded execution time allowance of ")
    }

    /// In a log of `xcodebuild` cut off where it says that it restarts the host: the test that went past the execution
    /// time allowance of a test plan just before (as `runningTests` names it), the line that says so (at most 300
    /// characters) and the log before that line, when that test had started, that test did not end and no test or
    /// suite started after the line, and the log has no line of a process going down (`hostEndingMarkers`). The
    /// restart is then `xcodebuild` ending that test, not a crash of the host. nil otherwise: then the log does not
    /// show that the allowance was what ended the host. (Other tests that Swift Testing runs side by side can end
    /// while xcodebuild ends the host.)
    static func allowanceExceeded(in log: String) -> (test: String, line: String, before: String)? {
        let lines = log.split(whereSeparator: \.isNewline)
        // A process went down: the log does not say which, nor whether it was before the test started
        guard !lines.contains(where: { line in hostEndingMarkers.contains { line.contains($0) } }) else { return nil }
        var found: (test: String, line: String, before: String)?
        for (index, line) in lines.enumerated() {
            let raw = line.drop { $0 == "\u{200B}" }
            if !isAllowanceLine(raw) {
                guard let current = found else { continue }
                // A test or suite that starts after the line, or a line of the test that went past the allowance that
                // ends it: not taken. (The cases of a parameterized test and the test run are not tests that start.)
                let started = (raw.hasPrefix("Test Case '") || raw.hasPrefix("Test Suite '")) && raw.contains("' started")
                    || ((raw.hasPrefix("\u{25C7} Test ") || raw.hasPrefix("\u{25C7} Suite "))
                        && !raw.hasPrefix("\u{25C7} Test case passing ") && raw != "\u{25C7} Test run started.")
                let ended = xctestName(raw) == current.test
                    || (raw.hasPrefix("\u{2714} Test \(current.test) ") || raw.hasPrefix("\u{2718} Test \(current.test) "))
                        && [" passed after ", " failed after ", " skipped"].contains { raw.contains($0) }
                if started || ended { found = nil }
                continue
            }
            found = nil
            let test: String
            if raw.hasPrefix("Test Case '-[") {
                guard let name = xctestName(raw) else { continue }
                test = name
            } else if let issue = raw.range(of: " recorded an issue") {
                test = String(raw[raw.index(raw.startIndex, offsetBy: "\u{2718} Test ".count)..<issue.lowerBound])
            } else {
                continue
            }
            // The test had started, and had not ended, before this line
            let before = lines[..<index].joined(separator: "\n")
            guard runningTests(in: before).contains(test) else { continue }
            found = (test, String(raw.prefix(300)), before)
        }
        return found
    }

    /// The test that a line of XCTest names, `Test Case '-[Module.Class method]' …`, as `runningTests` names it
    /// (`Class/method()`); nil when the line does not name one.
    static func xctestName<S: StringProtocol>(_ text: S) -> String? {
        let line = String(text)
        guard line.hasPrefix("Test Case '-["), let close = line.range(of: "]' ") else { return nil }
        let parts = line[line.index(line.startIndex, offsetBy: "Test Case '-[".count)..<close.lowerBound].split(separator: " ", maxSplits: 1)
        guard parts.count == 2 else { return nil }
        return (parts[0].split(separator: ".").last.map(String.init) ?? String(parts[0])) + "/" + parts[1] + "()"
    }

    /// The tests that had started and not ended in a log of `xcodebuild` (cut off where the host ended): `Class/method()`
    /// for XCTest, the name for Swift Testing. Swift Testing starts tests side by side, so there can be several; the
    /// one whose code ended the host is among them and the log does not say which.
    static func runningTests(in log: String) -> [String] {
        var running: [String] = []
        func name(xctest inner: Substring) -> String {
            let parts = inner.split(separator: " ", maxSplits: 1)
            guard parts.count == 2 else { return String(inner) }
            let type = parts[0].split(separator: ".").last.map(String.init) ?? String(parts[0])
            return type + "/" + parts[1] + "()"
        }
        for line in log.split(whereSeparator: \.isNewline) {
            if line.hasPrefix("Test Case '-[") {
                guard let close = line.range(of: "]' ") else { continue }
                let test = name(xctest: line[line.index(line.startIndex, offsetBy: "Test Case '-[".count)..<close.lowerBound])
                if line[close.upperBound...].hasPrefix("started") { running.append(test) } else { running.removeAll { $0 == test } }
            } else if line.hasPrefix("\u{25C7} Test "), line.hasSuffix(" started."), !line.hasPrefix("\u{25C7} Test run"), !line.hasPrefix("\u{25C7} Test case") {
                running.append(String(line.dropFirst("\u{25C7} Test ".count).dropLast(" started.".count)))
            } else if line.hasPrefix("\u{2714} Test ") || line.hasPrefix("\u{2718} Test ") {
                // "✔ Test name() passed after …", "✘ Test name() failed after …" (an issue that is recorded is not an end)
                let rest = line.dropFirst(7)
                for ending in [" passed after ", " failed after ", " skipped"] {
                    if let range = rest.range(of: ending) { running.removeAll { $0 == String(rest[..<range.lowerBound]) } }
                }
            }
        }
        return running
    }

    /// The line in which the test host said that it terminates because of an uncaught exception, if the host itself
    /// wrote it and no test started or ended after it; nil otherwise.
    ///
    /// Only a line with the prefix of NSLog / os_log is taken (`2026-11-26 13:46:19.126 App[50059:234069962] *** Terminating
    /// app due to uncaught exception …`), and only when the name is one of `hosts` and the process ID is that of the
    /// first such line of the log: the host starts first. A process that the tests start (a Swift Testing exit test,
    /// a `Process`) can write to the same log, with another process ID; lines without the prefix (`libc++abi:
    /// terminating`, Swift's `Fatal error:`) do not say which process wrote them, and are not taken. A test that
    /// started or ended after the line shows that the host went on.
    static func terminationLine(in log: String, hosts: Set<String>) -> String? {
        var hostID: [String: Substring] = [:]
        var found: String?
        for line in log.split(whereSeparator: \.isNewline) {
            // Swift Testing puts a zero-width space before some of its lines
            let raw = line.drop { $0 == "\u{200B}" }
            if let match = raw.firstMatch(of: /^\d{4}-\d{2}-\d{2} [0-9:.]+(?:[+-]\d{4})? ([^\[\] ]+)\[(\d+):[0-9a-fx]+\] (.*)$/) {
                let name = String(match.1)
                guard hosts.contains(name) else { continue }
                let pid = hostID[name] ?? match.2
                hostID[name] = pid
                if match.2 == pid, match.3.hasPrefix("*** Terminating app due to uncaught exception") {
                    if found == nil { found = String(raw.prefix(300)) }
                }
                continue
            }
            let event = raw.hasPrefix("Test Case '") || raw.hasPrefix("Test Suite '") || raw.hasPrefix("\u{2714} Test ") || raw.hasPrefix("\u{2718} Test ")
                || (raw.hasPrefix("\u{25C7} Test ") && raw.hasSuffix(" started."))
            if event { found = nil }
        }
        return found
    }

    /// Whether the log shows a failed assertion of `test` (a name as `runningTests` gives it): XCTest writes
    /// `<file>:<line>: error: -[Module.Class method] : …`, Swift Testing `✘ Test name() recorded an issue …`.
    static func failed(_ test: String, in log: String) -> Bool {
        let parts = test.dropLast(test.hasSuffix("()") ? 2 : 0).split(separator: "/", maxSplits: 1)
        return log.split(whereSeparator: \.isNewline).contains { line in
            // A test that went past its execution time allowance or time limit did not fail an assertion
            if mentionsAllowanceExceeded(line) { return false }
            if line.hasPrefix("\u{2718} Test \(test) recorded an issue") { return true }
            guard parts.count == 2, let range = line.range(of: ": error: -[") else { return false }
            let rest = line[range.upperBound...]
            return rest.contains(".\(parts[0]) \(parts[1])]") || rest.hasPrefix("\(parts[0]) \(parts[1])]")
        }
    }

    /// Reads what was appended to a file since the last call and says whether a marker is in it.
    final class Reader {
        private let path: String
        private let markers: [Data]
        private var offset: UInt64 = 0
        private var carry = Data()
        /// Readers of the further files (`LogWatch.alsoWatch`): a marker in any of the files counts.
        private var others: [Reader] = []

        init(path: String, markers: [String], also: [String] = []) {
            self.path = path
            self.markers = markers.map { Data($0.utf8) }
            others = also.map { Reader(path: $0, markers: markers) }
        }

        func sawMarker() -> Bool {
            // Every file is read (no short circuit: each reader has to keep up with its file)
            let elsewhere = others.map { $0.sawMarker() }.contains(true)
            return sawMarkerHere() || elsewhere
        }

        /// As `lastMarkerIsEnding`, over all the files: the answer of the file that had something new last.
        func lastMarkerIsEndingAnywhere(_ endings: [String]) -> Bool? {
            var answer = lastMarkerIsEnding(endings)
            for other in others { if let theirs = other.lastMarkerIsEnding(endings) { answer = theirs } }
            return answer
        }

        private func sawMarkerHere() -> Bool {
            guard let handle = FileHandle(forReadingAtPath: path) else { return false }
            defer { try? handle.close() }
            guard (try? handle.seek(toOffset: offset)) != nil, let new = try? handle.readToEnd(), !new.isEmpty else { return false }
            offset += UInt64(new.count)
            // A marker can lie across two reads: the end of the read before is looked at again, but only as much of
            // it as a marker that ends in the new bytes needs (a marker that was seen is not seen twice)
            let longest = markers.map(\.count).max() ?? 1
            let text = carry.suffix(max(longest - 1, 0)) + new
            carry = Data(text.suffix(max(longest - 1, 0)))
            return markers.contains { text.range(of: $0) != nil }
        }

        /// Reads what was appended since the last call. nil: none of the markers is in it. Otherwise whether the
        /// marker that comes last in it is one of `endings` (the others are lines of tests that start or end).
        func lastMarkerIsEnding(_ endings: [String]) -> Bool? {
            guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
            defer { try? handle.close() }
            guard (try? handle.seek(toOffset: offset)) != nil, let new = try? handle.readToEnd(), !new.isEmpty else { return nil }
            offset += UInt64(new.count)
            let longest = max(markers.map(\.count).max() ?? 1, endings.map(\.utf8.count).max() ?? 1)
            let text = carry.suffix(max(longest - 1, 0)) + new
            carry = Data(text.suffix(max(longest - 1, 0)))
            func last(_ candidates: [Data]) -> Int? {
                candidates.compactMap { text.range(of: $0, options: .backwards)?.lowerBound }.max()
            }
            let ending = last(endings.map { Data($0.utf8) })
            let other = last(markers)
            if ending == nil, other == nil { return nil }
            // An ending line of Swift Testing begins like a line of a test: at the same place the ending wins
            return (ending ?? -1) >= (other ?? -1)
        }
    }
}

/// Process groups of the running child processes. Stopped together on an interrupt (Ctrl-C).
final class ChildRegistry: @unchecked Sendable {
    static let shared = ChildRegistry()
    private let lock = NSLock()
    private var groups: Set<pid_t> = []

    func add(_ pgid: pid_t) { lock.lock(); groups.insert(pgid); lock.unlock() }
    func remove(_ pgid: pid_t) { lock.lock(); groups.remove(pgid); lock.unlock() }

    /// Sends SIGTERM to all groups, waits a little, then sends SIGKILL.
    func terminateAll() {
        lock.lock()
        let current = groups
        lock.unlock()
        for pgid in current { kill(-pgid, SIGTERM) }
        if current.isEmpty { return }
        usleep(2_000_000)
        for pgid in current { kill(-pgid, SIGKILL) }
    }
}

public enum SubprocessError: Error, CustomStringConvertible {
    case spawnFailed(String, Int32)

    public var description: String {
        switch self {
        case let .spawnFailed(command, code): "failed to start \(command): \(String(cString: strerror(code)))"
        }
    }
}

/// Launches a child process in its own process group (so that the whole group can be stopped on a timeout or an interrupt).
enum Subprocess {
    /// What happens to a child that ran out of time or that an interrupt stops.
    enum Stop: Sendable, Equatable {
        /// SIGTERM, then SIGKILL after this many seconds (a child that writes something on its way out).
        case graceful(seconds: Double)
        /// SIGKILL at once (nothing the child would still write is needed).
        case immediate
    }

    /// The attributes every child is started with: a process group of its own, no blocked signals, and the default
    /// action for the signals that this tool ignores or handles itself. Without the second, a child inherits "ignore SIGTERM"
    /// from the tool (`InterruptHandler`) and can only be stopped with SIGKILL, ten seconds later.
    private static func withSpawnAttributes<T>(_ body: (inout SpawnAttributes) throws -> T) rethrows -> T {
        var attributes = newSpawnAttributes()
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK))
        posix_spawnattr_setpgroup(&attributes, 0)
        var defaults = sigset_t()
        sigemptyset(&defaults)
        for signal in [SIGINT, SIGTERM, SIGHUP] { sigaddset(&defaults, signal) }
        posix_spawnattr_setsigdefault(&attributes, &defaults)
        // And no signal blocked: a child also inherits the signal mask of the thread that starts it, and a thread of
        // a concurrency pool may have signals blocked (then SIGTERM would stay pending in the child for ever)
        var mask = sigset_t()
        sigemptyset(&mask)
        posix_spawnattr_setsigmask(&attributes, &mask)
        return try body(&attributes)
    }

    /// - Parameter inheritsEnvironment: false: the process gets `environment` alone, not this process's environment as well.
    /// - Parameter errorPath: where standard error goes; nil: into `logPath` with standard output.
    private static func start(_ arguments: [String], cwd: String?, environment: [String: String], logPath: String,
                              errorPath: String? = nil, inheritsEnvironment: Bool = true) throws -> pid_t {
        var fileActions = newSpawnFileActions()
        posix_spawn_file_actions_init(&fileActions)
        defer { posix_spawn_file_actions_destroy(&fileActions) }
        posix_spawn_file_actions_addopen(&fileActions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_addopen(&fileActions, 1, logPath, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
        if let errorPath {
            posix_spawn_file_actions_addopen(&fileActions, 2, errorPath, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
        } else {
            posix_spawn_file_actions_adddup2(&fileActions, 1, 2)
        }
        if let cwd { posix_spawn_file_actions_addchdir_np(&fileActions, cwd) }

        var env = inheritsEnvironment ? ProcessInfo.processInfo.environment : [:]
        for (key, value) in environment { env[key] = value }
        let argv = arguments.map { strdup($0) } + [nil]
        let envp = env.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer {
            argv.forEach { free($0) }
            envp.forEach { free($0) }
        }
        var pid: pid_t = 0
        let spawnStatus = withSpawnAttributes { attributes in
            posix_spawnp(&pid, arguments[0], &fileActions, &attributes, argv, envp)
        }
        guard spawnStatus == 0 else { throw SubprocessError.spawnFailed(arguments[0], spawnStatus) }
        ChildRegistry.shared.add(pid)
        return pid
    }

    /// - Parameters:
    ///   - logPath: File to which standard output and standard error are written.
    ///   - errorPath: File to which standard error is written instead (nil: `logPath`). The log watch reads `logPath` only.
    ///   - timeout: When exceeded, the process group is stopped as `stop` says.
    ///   - stop: How a child that timed out, or that an interrupt (Ctrl-C) reaches, is stopped.
    ///   - interruptedBy: The stop of the run that the command belongs to: when that run is cut short, the child is
    ///     stopped. nil for a command outside a run, and for one that is part of the clean-up after an interrupt
    ///     (deleting a worker simulator, stopping a test host): it runs although its run was cut short.
    static func run(
        _ arguments: [String], cwd: String? = nil, environment: [String: String] = [:],
        logPath: String, errorPath: String? = nil, timeout: TimeInterval? = nil, stop: Stop = .graceful(seconds: 5), interruptedBy runStop: RunStop?,
        watch: LogWatch? = nil
    ) throws -> ProcessOutcome {
        let pid = try start(arguments, cwd: cwd, environment: environment, logPath: logPath, errorPath: errorPath)
        defer { ChildRegistry.shared.remove(pid) }

        let start = Date()
        var timedOut = false
        var termSentAt: Date?
        var interruptSent = false
        var status: Int32 = 0
        let reader = watch.map { LogWatch.Reader(path: logPath, markers: $0.markers, also: $0.alsoWatch) }
        let progress = watch.flatMap { $0.stallLimit == nil ? nil : LogWatch.Reader(path: logPath, markers: LogWatch.progressMarkers, also: $0.alsoWatch) }
        let crashes = watch.flatMap { $0.stopAtCrash ? LogWatch.Reader(path: logPath, markers: [LogWatch.crashMarker]) : nil }

        /// The tests of the run have ended (as far as the log says): no test can be stuck any more.
        var testsEnded = false
        var firstMarker: TimeInterval?
        var watchLimit: String?
        var lastLook = 0.0
        var lastProgress = 0.0
        var lastProgressLook = 0.0
        var longestQuiet = 0.0
        /// A limit that was reached while the host was going down (`LogWatch.hostEnding`): which one (as
        /// `watchLimit`), the time it allowed once more, when it was reached, the line and its number in the log, and
        /// whether it was withdrawn because a test started after that line. A run is extended once at most.
        var extended: (limit: String?, seconds: TimeInterval, at: TimeInterval, line: String, number: Int, withdrawn: Bool)?
        var lastEndingLook = 0.0
        /// The restart line was seen by `limitStops`: the run stops as a crash at the next look.
        var crashSeen = false
        /// When the run was extended: the limit that stopped it and when that limit had been reached.
        var stopLimit: String?
        var limitReachedAt: TimeInterval?
        /// Whether the line that the run was extended for is still the last host-ending line, with no test line after it.
        func stillEnding() -> Bool {
            guard let extended else { return false }
            // Read leniently: the log is being written, and a character cut in two at its end is not UTF-8
            let data = FileManager.default.contents(atPath: logPath) ?? Data()
            // Only up to xcodebuild's restart line: what follows is the host that it started again
            var text = String(decoding: data, as: UTF8.self)
            if let marker = text.range(of: LogWatch.crashMarker) { text = String(text[..<marker.lowerBound]) }
            guard let ending = LogWatch.hostEnding(in: text), ending.number == extended.number else { return false }
            // xcodebuild writes the same restart line when a test exceeds the execution time allowance of a test plan:
            // then the run was going on, not going down
            return !text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).dropFirst(ending.number)
                .contains { LogWatch.mentionsAllowanceExceeded($0) }
        }
        /// A test or suite started or ended. During the time given once more: if that came after the line, the line
        /// was not the host's end, and the extension is withdrawn (a limit that is still exceeded stops the run at its
        /// next look)
        func testsWentOn() {
            if extended?.withdrawn == false, !stillEnding() { extended?.withdrawn = true }
        }
        /// During an extension that is not withdrawn: whether a test started after the line, which withdraws it.
        func wentOnSinceLine() -> Bool {
            guard extended?.withdrawn == false, !stillEnding() else { return false }
            extended?.withdrawn = true
            return true
        }
        /// The extension was withdrawn: the limit had been exceeded with nothing that excuses it, and the run stops
        /// where that limit was reached, also when xcodebuild writes the restart line or the process ends before the
        /// next look. (A test that starts or ends after the limit for one test was reached does not undo it.)
        var stillExceeded: Bool { extended?.withdrawn ?? false }
        func stopping(_ limit: String?, reached: TimeInterval) -> Bool {
            stopLimit = limit
            limitReachedAt = extended == nil ? nil : reached
            return true
        }
        /// Whether a limit `name` (nil: that of the whole run) that is exceeded at `elapsed` stops the run now. Not when
        /// xcodebuild already wrote that it restarts the host (the look for it below stops the run as a crash), nor
        /// when the log shows the host going down: then the time it takes to go down is not taken out of the limit,
        /// and the run gets as long again as the limit that was reached, once. A limit exceeded during that time
        /// stops the run when it runs out, or as soon as a test starts or ends after the line.
        func limitStops(_ name: String?, seconds: TimeInterval, elapsed: TimeInterval) -> Bool {
            guard let crashes else { return stopping(name, reached: elapsed) }
            if crashSeen { return false }
            if crashes.sawMarker() {
                crashSeen = true
                return false
            }
            if let current = extended {
                // The limit that was extended was reached when the extension began; the limit for one test can be
                // reached again later, after tests went on
                if current.withdrawn { return stopping(current.limit, reached: current.at) }
                if elapsed > current.at + current.seconds { return stopping(current.limit, reached: current.at) }
                guard elapsed - lastEndingLook >= 1 else { return false }
                lastEndingLook = elapsed
                if stillEnding() { return false }
                extended?.withdrawn = true
                return stopping(current.limit, reached: current.at)
            }
            let data = FileManager.default.contents(atPath: logPath) ?? Data()
            guard let ending = LogWatch.hostEnding(in: String(decoding: data, as: UTF8.self)) else { return stopping(name, reached: elapsed) }
            extended = (name, seconds, elapsed, ending.line, ending.number, false)
            lastEndingLook = elapsed
            return false
        }
        func stopGroup() {
            switch stop {
            case .immediate:
                kill(-pid, SIGKILL)
            case .graceful:
                termSentAt = Date()
                kill(-pid, SIGTERM)
            }
        }
        while true {
            let result = waitpid(pid, &status, WNOHANG)
            if result == pid { break }
            if result == -1, errno != EINTR { break }
            let elapsed = Date().timeIntervalSince(start)
            if let timeout, !timedOut, elapsed > timeout, limitStops(nil, seconds: timeout, elapsed: elapsed) {
                timedOut = true
                watchLimit = stopLimit
                stopGroup()
            }
            if let watch, let reader, !timedOut {
                if firstMarker == nil, elapsed - lastLook >= 0.25 {
                    lastLook = elapsed
                    if reader.sawMarker() { firstMarker = elapsed }
                }
                if firstMarker == nil, let limit = watch.startupLimit, elapsed > limit {
                    // One more look: the marker may have been written since the last one
                    if reader.sawMarker() {
                        firstMarker = elapsed
                    } else {
                        timedOut = true
                        watchLimit = "startup"
                        stopGroup()
                    }
                }
                if let seen = firstMarker, let limit = watch.afterStart, elapsed > seen + limit, !timedOut,
                   limitStops("afterStart", seconds: limit, elapsed: elapsed) {
                    timedOut = true
                    watchLimit = stopLimit
                    stopGroup()
                }
                if crashSeen || elapsed - lastProgressLook >= 0.25, !timedOut {
                    lastProgressLook = elapsed
                    if let crashes, crashSeen || crashes.sawMarker() {
                        crashSeen = true
                        // A crash during an extension counts only for the line it was given for: tests that went on
                        // after the line mean that the limit stopped the run before this crash
                        _ = wentOnSinceLine()
                        timedOut = true
                        if stillExceeded, let current = extended {
                            watchLimit = current.limit
                            limitReachedAt = current.at
                        } else {
                            watchLimit = "crash"
                        }
                        stopGroup()
                    } else if let progress, let ended = progress.lastMarkerIsEndingAnywhere(LogWatch.endMarkers) {
                        testsWentOn()
                        if let seen = firstMarker, !testsEnded { longestQuiet = max(longestQuiet, elapsed - max(seen, lastProgress)) }
                        lastProgress = elapsed
                        // The last line of what is new decides: the end of the tests, or a test (also one that starts
                        // after an end: Swift Testing's run comes after XCTest's suites)
                        testsEnded = ended
                    }
                }
                if let seen = firstMarker, let limit = watch.stallLimit, let progress, !testsEnded, elapsed > max(seen, lastProgress) + limit, !timedOut {
                    // One more look before a test is taken to be stuck
                    if let ended = progress.lastMarkerIsEndingAnywhere(LogWatch.endMarkers) {
                        testsWentOn()
                        lastProgress = elapsed
                        testsEnded = ended
                    } else if limitStops("stall", seconds: limit, elapsed: elapsed) {
                        timedOut = true
                        watchLimit = stopLimit
                        stopGroup()
                    }
                }
            }
            // An extension withdrawn by a test that started after the line, or one whose time ran out (also when no
            // limit is exceeded any more: a test that ended set the limit for one test back): stopped where its limit
            // was reached
            if !timedOut, !crashSeen, let current = extended, current.withdrawn || Date().timeIntervalSince(start) > current.at + current.seconds {
                timedOut = true
                watchLimit = current.limit
                limitReachedAt = current.at
                stopGroup()
            }
            // Interrupt (Ctrl-C): stop the child process group (counted separately from a timeout)
            if runStop?.isStopped == true, !interruptSent {
                interruptSent = true
                stopGroup()
            }
            if let sent = termSentAt, case let .graceful(seconds) = stop, Date().timeIntervalSince(sent) > seconds {
                kill(-pid, SIGKILL)
                termSentAt = nil
            }
            usleep(20_000)
        }
        let endedAt = Date().timeIntervalSince(start)
        // The process ended on its own in the time given once more. Its limit had been reached: with xcodebuild's
        // restart line it is a crash, as in that time; otherwise it counts as stopped where the limit was reached,
        // as it would have been without the extension
        var endedOnItsOwn = false
        // The restart line was read as a limit was reached, and the process ended before the next look: a crash
        if extended == nil, crashSeen, !timedOut, !interruptSent {
            timedOut = true
            watchLimit = "crash"
        }
        if extended != nil, !timedOut, !interruptSent {
            _ = wentOnSinceLine()
            if let current = extended, stillExceeded {
                timedOut = true
                watchLimit = current.limit
                limitReachedAt = current.at
            } else if let current = extended, !current.withdrawn {
                timedOut = true
                if crashSeen || crashes?.sawMarker() == true {
                    watchLimit = "crash"
                } else {
                    endedOnItsOwn = true
                    watchLimit = current.limit
                    limitReachedAt = current.at
                }
            }
        }
        // Also stop the descendants remaining in the group
        if timedOut || interruptSent { kill(-pid, SIGKILL) }
        let exitCode: Int32 = (status & 0x7f) == 0 ? (status >> 8) & 0xff : 128 + (status & 0x7f)
        if let reader, firstMarker == nil, !timedOut, reader.sawMarker() { firstMarker = Date().timeIntervalSince(start) }
        var crashedIn: String?
        var failedBeforeCrash: Bool?
        var allowanceLine: String?
        var running: [String] = []
        if watchLimit == "crash" || watchLimit == "stall" {
            // The tests that were running where the log stops. For a crash the log is cut where xcodebuild says that
            // it restarts the host (by the time the log is read, tests of the restarted host may have started). Only
            // a single test is named: a wrong name is worse than none
            // Read leniently: a byte that is not UTF-8 anywhere in the log would leave nothing to read
            var text = String(decoding: FileManager.default.contents(atPath: logPath) ?? Data(), as: UTF8.self)
            if watchLimit == "crash", let marker = text.range(of: LogWatch.crashMarker) { text = String(text[..<marker.lowerBound]) }
            running = LogWatch.runningTests(in: text)
            // xcodebuild writes the same restart line after a test went past the execution time allowance of a test
            // plan: it ended that test, the host did not crash. The run stops in that test, as at the limit for one
            // test. Not after the run was given more time for a host going down: then a process went down, a crash.
            // Nor when that test had failed an assertion: it is a crash after a failure, Killed by that test
            if watchLimit == "crash", extended == nil, let exceeded = LogWatch.allowanceExceeded(in: text) {
                // Only an assertion that failed before the line (Swift Testing's zero-width space taken off)
                if LogWatch.failed(exceeded.test, in: exceeded.before.replacingOccurrences(of: "\u{200B}", with: "")) {
                    // (XCTest's line of the allowance takes the test off the running ones: it is named from that line)
                    crashedIn = exceeded.test
                    failedBeforeCrash = true
                    running = [exceeded.test]
                } else {
                    watchLimit = "allowance"
                    allowanceLine = exceeded.line
                    running = [exceeded.test]
                }
            } else if running.count == 1 {
                crashedIn = running[0]
                if watchLimit == "crash" { failedBeforeCrash = LogWatch.failed(running[0], in: text) }
            }
        }
        return ProcessOutcome(status: exitCode, timedOut: timedOut, duration: Date().timeIntervalSince(start), firstMarkerAfter: firstMarker, watchLimit: watchLimit,
                              crashedIn: crashedIn, runningAtStop: running, failedBeforeCrash: failedBeforeCrash, longestQuiet: progress != nil && firstMarker != nil ? longestQuiet : nil,
                              hostEnding: extended.map { ProcessOutcome.HostEnding(line: $0.line, limit: $0.limit, afterLimit: max(0, endedAt - $0.at), withdrawn: $0.withdrawn,
                                                              endedOnItsOwn: endedOnItsOwn) },
                              limitReachedAt: limitReachedAt,
                              allowanceLine: allowanceLine)
    }

    /// Starts a child process in its own process group and returns without waiting. The caller polls `RunningProcess`.
    static func spawn(_ arguments: [String], cwd: String? = nil, environment: [String: String] = [:], logPath: String,
                      inheritsEnvironment: Bool = true) throws -> RunningProcess {
        RunningProcess(pid: try start(arguments, cwd: cwd, environment: environment, logPath: logPath, inheritsEnvironment: inheritsEnvironment))
    }

    /// Returns the output as a string (for short commands).
    static func capture(_ arguments: [String], cwd: String? = nil, environment: [String: String] = [:], timeout: TimeInterval? = 120,
                        interruptedBy runStop: RunStop?) throws -> (status: Int32, output: String) {
        let captured = try captureOutcome(arguments, cwd: cwd, environment: environment, timeout: timeout, interruptedBy: runStop)
        return (captured.outcome.status, captured.output)
    }

    /// `capture` with standard output as bytes and standard error apart, for output that must not have git's warnings
    /// mixed into it (NUL-separated paths).
    /// `directory`: where the two files are kept while the command runs (removed after).
    static func captureSeparately(_ arguments: [String], cwd: String? = nil, environment: [String: String] = [:], timeout: TimeInterval? = 120,
                                  directory: URL = FileManager.default.temporaryDirectory,
                                  interruptedBy runStop: RunStop?) throws -> (status: Int32, output: Data, errors: String) {
        let captured = try captureSeparatelyOutcome(arguments, cwd: cwd, environment: environment, timeout: timeout, directory: directory, interruptedBy: runStop)
        return (captured.status, captured.output, captured.errors)
    }

    /// `captureSeparately`, which also tells whether the command was stopped at its time limit.
    static func captureSeparatelyOutcome(_ arguments: [String], cwd: String? = nil, environment: [String: String] = [:], timeout: TimeInterval? = 120,
                                         directory: URL = FileManager.default.temporaryDirectory,
                                         interruptedBy runStop: RunStop?) throws -> (status: Int32, timedOut: Bool, output: Data, errors: String) {
        let base = directory.appendingPathComponent("\(ToolInfo.name)-\(UUID().uuidString)").path
        let log = base + ".out", errors = base + ".err"
        defer {
            try? FileManager.default.removeItem(atPath: log)
            try? FileManager.default.removeItem(atPath: errors)
        }
        let outcome = try run(arguments, cwd: cwd, environment: environment, logPath: log, errorPath: errors, timeout: timeout, interruptedBy: runStop)
        let said = FileManager.default.contents(atPath: errors).map { String(decoding: $0, as: UTF8.self) } ?? ""
        return (outcome.status, outcome.timedOut, FileManager.default.contents(atPath: log) ?? Data(), said)
    }

    /// `capture` with the whole outcome, which also tells whether the command was stopped at its time limit.
    static func captureOutcome(_ arguments: [String], cwd: String? = nil, environment: [String: String] = [:], timeout: TimeInterval? = 120,
                               interruptedBy runStop: RunStop?) throws -> (outcome: ProcessOutcome, output: String) {
        let log = FileManager.default.temporaryDirectory.appendingPathComponent("\(ToolInfo.name)-\(UUID().uuidString).log").path
        defer { try? FileManager.default.removeItem(atPath: log) }
        let outcome = try run(arguments, cwd: cwd, environment: environment, logPath: log, timeout: timeout, interruptedBy: runStop)
        let output = (try? String(contentsOfFile: log, encoding: .utf8)) ?? ""
        return (outcome, output)
    }
}

/// A child process started with `Subprocess.spawn`.
final class RunningProcess {
    let pid: pid_t
    let start = Date()
    private var exitStatus: Int32?

    init(pid: pid_t) { self.pid = pid }

    /// The exit code if the process has ended (128 + the signal number if it was stopped by a signal), else nil.
    func poll() -> Int32? {
        if let exitStatus { return exitStatus }
        var status: Int32 = 0
        let result = waitpid(pid, &status, WNOHANG)
        guard result == pid || (result == -1 && errno != EINTR) else { return nil }
        let code: Int32 = result == pid ? ((status & 0x7f) == 0 ? (status >> 8) & 0xff : 128 + (status & 0x7f)) : -1
        exitStatus = code
        ChildRegistry.shared.remove(pid)
        return code
    }

    /// Stops the whole process group at once (SIGKILL) and reaps the process. Used when nothing the process would still
    /// write is needed.
    func kill() {
        guard poll() == nil else { return }
        Platform.signal(-pid, SIGKILL)
        for _ in 0..<200 {
            if poll() != nil { return }
            usleep(10_000)
        }
    }
}

/// Why a run was cut short.
public enum StopReason: Sendable, Equatable {
    /// An interrupt (Ctrl-C, SIGTERM, SIGHUP) that the command line routed to the run.
    case interrupted
    /// `--time-limit`: the time is up.
    case timeLimit
    /// `--stop-when-gate-decided`: the gate's result can no longer change ("passes: …", "fails: …").
    case gateDecided(String)
}

/// Whether one run has been cut short, and why.
///
/// Every `RunSession` has one of its own (#383): a time limit or a decided gate of one run does not reach another run
/// in the same process. The run hands it to what it starts: the executor, the waits for child processes, the decisions
/// to run something again and the shared test processes. The first reason wins; a later one leaves it as it is. A
/// signal reaches a run only through `InterruptHandler`, which the command line installs for the run it starts.
public final class RunStop: @unchecked Sendable {
    private let lock = NSLock()
    private var stopReason: StopReason?

    public init() {}

    /// Why the run was cut short; nil while it has not been.
    public var reason: StopReason? {
        lock.lock()
        defer { lock.unlock() }
        return stopReason
    }

    /// The run has been cut short, for whatever reason: the child processes are stopped, nothing new is started, the
    /// report of the results so far is written.
    public var isStopped: Bool { reason != nil }

    /// The run was cut short by `--time-limit`, not by a signal.
    public var timeLimitReached: Bool { reason == .timeLimit }

    /// `--stop-when-gate-decided`: why the gate's result is decided ("passes: …", "fails: …"); nil if it was not.
    public var gateDecision: String? {
        if case let .gateDecided(text) = reason { return text }
        return nil
    }

    /// Cuts the run short for `reason` unless it was cut short before. True if this call did it.
    @discardableResult
    func stop(_ reason: StopReason) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard stopReason == nil else { return false }
        stopReason = reason
        return true
    }

    /// An interrupt reached the run. True if the run had been cut short before (by an earlier signal, the time limit or
    /// a decided gate): the reason stays what it was, and the command line exits at once.
    func interrupt() -> Bool { !stop(.interrupted) }

    /// The gate's result can no longer change: the run is cut short as by the time limit. False if the run was being
    /// cut short already.
    func decideGate(_ reason: String) -> Bool { stop(.gateDecided(reason)) }

    /// `--time-limit`: the time is up. The run is cut short as by an interrupt (the child processes are stopped, the
    /// report of the results so far is written). False if the run was being cut short already.
    func reachTimeLimit() -> Bool { stop(.timeLimit) }
}

/// `--time-limit`: cuts the run short when the time is up, unless it has ended before (`cancel`).
public final class TimeLimit: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    /// - Parameters:
    ///   - deadline: Schedules `fire` at the deadline; the tool's tests fire it when they want to.
    ///   - stop: The run that the limit belongs to. A deadline that comes after `cancel` (the run has ended, and another
    ///     run may have started) changes nothing: the limit holds only the stop of its own run.
    ///   - announce: Says that the limit stopped the run (standard error); not called when the run had already
    ///     stopped for another reason.
    init(seconds: Double, describedAs text: String, stopping stop: RunStop,
         announce: @escaping @Sendable (String) -> Void = { FileHandle.standardError.write(Data($0.utf8)) },
         deadline: (_ seconds: Double, _ fire: @escaping @Sendable () -> Void) -> Void = { seconds, fire in
             DispatchQueue.global().asyncAfter(deadline: .now() + seconds, execute: fire)
         }) {
        deadline(seconds) { [self] in
            // The lock is held until the stop is set, so a `cancel` that returned has seen the deadline either not at
            // all or done: a run that ended cannot be cut short afterwards
            lock.lock()
            defer { lock.unlock() }
            guard !cancelled, stop.reachTimeLimit() else { return }
            announce("\n\(ToolInfo.name): the time limit (--time-limit \(text)) is reached; stopping child processes and writing the results so far...\n")
        }
    }

    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }

    /// `90`, `90s`, `45m`, `2h`, `1h30m`: seconds. nil if the text is not a duration or is not positive.
    public static func parse(_ text: String) -> Double? {
        var total = 0.0
        var number = ""
        var units = 0
        for character in text {
            if character.isNumber || character == "." {
                number.append(character)
                continue
            }
            guard let value = Double(number), let factor = ["s": 1.0, "m": 60.0, "h": 3600.0][String(character)] else { return nil }
            total += value * factor
            number = ""
            units += 1
        }
        if !number.isEmpty {
            // A bare number is seconds; after a unit it would be ambiguous (`1h30`)
            guard units == 0, let value = Double(number) else { return nil }
            total += value
        }
        return total > 0 ? total : nil
    }
}

/// On Ctrl-C (SIGINT), SIGTERM or SIGHUP (the terminal was closed), stops the running child processes, writes the report with the results so far and exits
/// (the run that the signal is routed to is cut short: `RunStop`). On a second signal, exits immediately.
/// Since this approach never rewrites the user's working tree, there is nothing to restore.
public enum InterruptHandler {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var sources: [DispatchSourceSignal] = []
    /// The stop that a signal reaches: that of the run that was installed last.
    nonisolated(unsafe) private static var target: RunStop?

    /// - Parameter stop: The stop of the run that the command starts: the first signal cuts that run short. A signal
    ///   after the run was cut short (by a signal, the time limit or a decided gate) exits at once. The handlers are
    ///   installed once per process; a later call only routes the signals to its stop, so the stop of an earlier run
    ///   is not reached any more.
    public static func install(routingTo stop: RunStop) {
        lock.lock()
        defer { lock.unlock() }
        target = stop
        guard sources.isEmpty else { return }
        // SIGHUP too: without it the tool ends when its terminal closes, while xcodebuild and the test host, which are
        // in process groups of their own, run on (a mutant that loops forever, with nobody left to time it out) and
        // the worker simulators stay booted
        for sig in [SIGINT, SIGTERM, SIGHUP] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .global())
            source.setEventHandler {
                guard let stop = lock.withLock({ target }) else { return }
                if stop.interrupt() {
                    FileHandle.standardError.write(Data("\n\(ToolInfo.name): interrupted again; exiting now\n".utf8))
                    ChildRegistry.shared.terminateAll()
                    exit(130)
                }
                FileHandle.standardError.write(Data("\n\(ToolInfo.name): interrupted; stopping child processes and writing the results so far (interrupt again to exit immediately)...\n".utf8))
            }
            source.resume()
            sources.append(source)
        }
    }
}

/// Keeps the Mac from sleeping during a long run (sleeping can cause a false Timeout through the wall-clock timeout).
/// Launches `caffeinate -i -w <own PID>` as a child process. caffeinate ends when this process ends, so no cleanup is needed.
public enum SleepPrevention {
    public static func start() {
        var pid: pid_t = 0
        let arguments = ["/usr/bin/caffeinate", "-i", "-w", String(getpid())]
        let argv = arguments.map { strdup($0) } + [nil]
        defer { argv.forEach { free($0) } }
        var fileActions = newSpawnFileActions()
        posix_spawn_file_actions_init(&fileActions)
        defer { posix_spawn_file_actions_destroy(&fileActions) }
        for fd in [Int32(0), 1, 2] { posix_spawn_file_actions_addopen(&fileActions, fd, "/dev/null", O_RDWR, 0) }
        _ = posix_spawn(&pid, arguments[0], &fileActions, nil, argv, environ)
    }
}
