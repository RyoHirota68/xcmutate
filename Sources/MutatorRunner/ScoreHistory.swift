#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
import Foundation

/// `--history <file>`: one line per run (JSON Lines) in a file that CI keeps between runs, and the change of the score
/// since the last run that can be compared with this one. Nothing that decides a verdict or a gate reads it.
public enum ScoreHistory {
    /// One run, as one line of the file.
    public struct Entry: Codable, Sendable, Equatable {
        /// 1.
        public var version = 1
        public var finishedAt: String
        public var commit: String?
        public var dirty: Bool?
        public var tool: String
        /// `all`, `files`, `diff` or `only`: `diff` and `only` are not compared (their mutants change with every change).
        public var scope: String
        /// What decides which mutants exist and how they are chosen: the paths named on the command line, the operators
        /// and the other arguments that make mutants (`reproduction.mutantArguments`), and `--max-mutants`. Runs are
        /// compared only when it is equal. (Not the files themselves: a file added under a named directory is a change
        /// of the project that the score should show.)
        public var series: Series
        public var files: Int
        public var mutants: Int
        public var counts: [String: Int]
        public var score: Double?
        public var reachedScore: Double?
        public var scoreInterval: RunReport.ScoreInterval?
        /// Every mutant of the selection got a verdict: not interrupted or cut short by a time limit, no RunnerError
        /// or NotActivated, no declaration left out because it did not compile, no file that could not be mutated, no
        /// `--only` key that names nothing, no check for state left by earlier runs that a resumed run could not repeat
        /// (written as complete before #652), not one shard of several. Only a complete run is taken as the run to
        /// compare with.
        public var complete: Bool

        public struct Series: Codable, Sendable, Equatable {
            /// What selects the files and the sample: the paths named on the command line (relative to the root,
            /// sorted), `--package <dir>`, `--exclude <pattern>` (of the command line and the config file) and
            /// `--max-mutants <n>` as given, whether or not the selection was large enough to be sampled. Empty for
            /// the default selection.
            public var targets: [String]?
            public var mutantArguments: [String]?
            /// The sample's limit, for a merge (whose targets do not hold `--max-mutants`).
            public var maxMutants: Int?
        }
    }

    /// The change since the run that this one is compared with; written into the reports.
    public struct Change: Codable, Sendable, Equatable {
        public var previous: Previous
        /// This run's score minus the previous one, in percentage points.
        public var points: Double
        /// Mutants with a verdict now and then.
        public var mutants: Int
        /// Both runs were samples whose 95 % intervals overlap: the change may be the difference between the samples.
        public var withinSampleNoise: Bool?

        public struct Previous: Codable, Sendable, Equatable {
            public var finishedAt: String
            public var commit: String?
            /// The tool's version then, when it was another than now.
            public var otherTool: String?
            public var score: Double
            public var mutants: Int
        }
    }

    public static func entry(for report: RunReport, targets: [String]? = nil) -> Entry {
        Entry(finishedAt: report.finishedAt, commit: report.commit?.sha, dirty: report.commit?.dirty, tool: report.tool.version,
              scope: report.scope,
              series: .init(targets: targets, mutantArguments: report.reproduction.map { withoutPaths($0.mutantArguments) },
                            maxMutants: targets == nil ? report.sampling?.limit : nil),
              files: report.files.count, mutants: report.results.count, counts: report.counts,
              score: report.score, reachedScore: report.reachedScore, scoreInterval: report.scoreInterval,
              // A run in which mutants got no verdict (RunnerError, NotActivated) has the score of the rest only.
              // What the gate and `AgentReport.incompleteReasons` read (#652), but a sample, which is a series of its own
              complete: !report.interrupted && report.pendingKeys.isEmpty && report.shard == nil && report.unexaminedFacts.isEmpty)
    }

    /// The arguments that make mutants, without `--root` and `--config` and their values: those name places, which
    /// differ between checkouts of the same project, and the series must not depend on them. (Which project of a
    /// repository the root is goes into `targets`, relative to the repository's top level.)
    static func withoutPaths(_ arguments: [String]) -> [String] {
        var out: [String] = []
        var skip = false
        for argument in arguments {
            if skip { skip = false; continue }
            if argument == "--root" || argument == "--config" { skip = true; continue }
            if argument.hasPrefix("--root=") || argument.hasPrefix("--config=") { continue }
            out.append(argument)
        }
        return out
    }

    /// What the generator options that come from the command line and the config file together say about which
    /// mutants exist, as entries of `Series.targets`.
    public static func generatorDescription(operators: [String], aridCalls: [String], excludedDeclarations: [String], maxSwitches: Int) -> [String] {
        ["operators " + operators.sorted().joined(separator: ",")]
            + aridCalls.sorted().map { "arid " + $0 }
            + excludedDeclarations.sorted().map { "excludeDeclaration " + $0 }
            + ["maxSwitchesPerExpression \(maxSwitches)"]
    }

    /// The lines of the file that can be read, oldest first. A line that is not an entry (written by a later version,
    /// or damaged) is skipped and counted.
    public static func read(_ text: String) -> (entries: [Entry], unreadable: Int) {
        var entries: [Entry] = []
        var unreadable = 0
        for line in text.split(whereSeparator: \.isNewline) where !line.trimmingCharacters(in: .whitespaces).isEmpty {
            if let entry = try? JSONDecoder().decode(Entry.self, from: Data(line.utf8)), entry.version == 1 { entries.append(entry) } else { unreadable += 1 }
        }
        return (entries, unreadable)
    }

    /// The change since the last complete run of the same series and scope; nil when there is none, or when this run
    /// is not one to compare (a diff, `--only`, cut short, a shard, a merge of shards started with other arguments, or
    /// without a score).
    public static func change(of current: Entry, after entries: [Entry]) -> Change? {
        guard ["all", "files"].contains(current.scope), current.complete, current.series.targets != nil,
              current.series.mutantArguments != nil, let score = current.score else { return nil }
        guard let previous = entries.last(where: { $0.scope == current.scope && $0.complete && $0.series == current.series && $0.score != nil }),
              let before = previous.score else { return nil }
        var noise: Bool?
        // Only samples have an interval
        if let now = current.scoreInterval, let then = previous.scoreInterval {
            noise = now.low <= then.high && then.low <= now.high
        }
        return Change(previous: .init(finishedAt: previous.finishedAt, commit: previous.commit, otherTool: previous.tool == current.tool ? nil : previous.tool,
                                      score: before, mutants: previous.mutants),
                      points: (score - before) * 100, mutants: current.mutants, withinSampleNoise: noise)
    }

    /// Why the file could not be read or appended to.
    public struct FileError: Error, CustomStringConvertible, Equatable {
        public var description: String
    }

    /// How long a process waits for another one that holds the lock of the file. Each holds it only while it reads
    /// the file or appends one line, so a longer wait means that the holder is stuck (stopped, or on a file system
    /// that hangs).
    static let lockTimeout: TimeInterval = 30

    /// The bytes of the file as one appending process left them: read under a shared lock, so that a line that
    /// another process is appending is either all there or not at all. Nil when there is no file. A file that is not
    /// a regular file (`/dev/null`, a pipe) is not read: it holds no earlier runs.
    public static func snapshot(of file: URL) throws -> Data? {
        try snapshot(of: file.path, lockTimeout: lockTimeout)
    }

    static func snapshot(of path: String, lockTimeout: TimeInterval) throws -> Data? {
        // O_NONBLOCK: opening a pipe does not wait for the other end
        let descriptor = open(path, O_RDONLY | O_CLOEXEC | O_NONBLOCK)
        guard descriptor >= 0 else {
            if errno == ENOENT { return nil }
            throw FileError(description: "cannot open it: \(String(cString: strerror(errno)))")
        }
        defer { close(descriptor) }
        guard try isRegular(descriptor) else { return Data() }
        let locked = try lock(descriptor, LOCK_SH, timeout: lockTimeout)
        defer { if locked { flock(descriptor, LOCK_UN) } }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while true {
            let count = buffer.withUnsafeMutableBytes { readBytes(descriptor, $0.baseAddress, $0.count) }
            if count < 0 {
                if errno == EINTR { continue }
                throw FileError(description: "cannot read it: \(String(cString: strerror(errno)))")
            }
            if count == 0 { return data }
            data.append(contentsOf: buffer[0..<count])
        }
    }

    /// Appends one line, creating the file (and its directory) when it does not exist.
    ///
    /// Processes that append to the same file at the same time (two runs with other work directories, or a run and a
    /// merge) take turns: each opens the file for appending (`O_APPEND`, never truncated) and holds an exclusive
    /// `flock` on it while it reads the last byte and writes its whole line, so no line overwrites or splits another.
    /// A last line without its line break (a job cut short while writing) is kept as it is, and the new line starts
    /// on a line of its own. Only processes that take the lock (this tool) are coordinated, on a file system that
    /// supports `flock`; on one that does not (some network file systems), lines are appended with `O_APPEND` alone.
    /// A file that is not a regular file (`/dev/null`, a pipe) is written to without the lock and without that check.
    public static func append(_ entry: Entry, to file: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var line = try encoder.encode(entry)
        line.append(0x0A)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try appendLine(line, to: file.path)
    }

    /// - Parameters:
    ///   - afterChecking: for tests only: called with the lock held, after the last byte was read and before the
    ///     line is written.
    ///   - writeBytes: for tests only: writes in place of `write(2)` (to make it fail).
    static func appendLine(_ line: Data, to path: String, lockTimeout: TimeInterval = lockTimeout, afterChecking: (() -> Void)? = nil,
                           writeBytes: ((Int32, UnsafeRawBufferPointer) -> Int)? = nil) throws {
        // A file that can be written to and not read (mode 0222) is still appended to
        var readable = true
        var descriptor = open(path, O_RDWR | O_APPEND | O_CREAT | O_CLOEXEC | O_NONBLOCK, 0o644)
        if descriptor < 0, errno == EACCES {
            readable = false
            descriptor = open(path, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC | O_NONBLOCK, 0o644)
        }
        guard descriptor >= 0 else { throw FileError(description: "cannot open it: \(String(cString: strerror(errno)))") }
        defer { close(descriptor) }
        let regular = try isRegular(descriptor)
        var bytes = line
        var locked = false
        defer { if locked { flock(descriptor, LOCK_UN) } }
        if regular {
            locked = try lock(descriptor, LOCK_EX, timeout: lockTimeout)
            var info = stat()
            guard fstat(descriptor, &info) == 0 else { throw FileError(description: "cannot read its size: \(String(cString: strerror(errno)))") }
            if info.st_size > 0 {
                var last: UInt8 = 0
                var count = -1
                if readable {
                    repeat { count = pread(descriptor, &last, 1, info.st_size - 1) } while count < 0 && errno == EINTR
                }
                // A last line without its line break, or one that cannot be read: start this one on a line of its own
                // (an empty line is skipped when the file is read)
                if count != 1 || last != 0x0A { bytes.insert(0x0A, at: 0) }
            }
        }
        afterChecking?()
        try bytes.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let rest = UnsafeRawBufferPointer(rebasing: buffer[offset...])
                let count = writeBytes?(descriptor, rest) ?? write(descriptor, rest.baseAddress, rest.count)
                if count < 0 {
                    if errno == EINTR { continue }
                    throw FileError(description: "cannot write to it: \(String(cString: strerror(errno)))")
                }
                if count == 0 { throw FileError(description: "cannot write to it: nothing was written") }
                offset += count
            }
        }
    }

    /// Whether the descriptor is of a regular file; then it is made blocking again (`O_NONBLOCK` only kept `open`
    /// from waiting).
    private static func isRegular(_ descriptor: Int32) throws -> Bool {
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { throw FileError(description: "cannot read what it is: \(String(cString: strerror(errno)))") }
        let flags = fcntl(descriptor, F_GETFL)
        if flags >= 0 { _ = fcntl(descriptor, F_SETFL, flags & ~O_NONBLOCK) }
        return (info.st_mode & S_IFMT) == S_IFREG
    }

    /// Takes `flock` (`LOCK_SH` or `LOCK_EX`), waiting at most `timeout` seconds while another process holds it. False
    /// when `flock` fails otherwise (the file system does not support it): the caller goes on without the lock.
    static func lock(_ descriptor: Int32, _ operation: Int32, timeout: TimeInterval) throws -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            if flock(descriptor, operation | LOCK_NB) == 0 { return true }
            let error = errno
            if error == EINTR { continue }
            if error == EAGAIN {  // EWOULDBLOCK: another process holds it
                guard Date() < deadline else {
                    throw FileError(description: "another process held its lock for the whole wait of \(String(format: "%g", timeout)) seconds")
                }
                usleep(10_000)
                continue
            }
            // ENOLCK, ENOTSUP, EINVAL, ENOSYS, ...: a file system without flock (some network and FUSE mounts), where
            // the file was appended to without a lock before
            return false
        }
    }

    /// One sentence for the text, Markdown and comment reports.
    public static func sentence(_ change: Change) -> String {
        let sign = change.points > 0.05 ? "+" : change.points < -0.05 ? "−" : "±"
        let size = String(format: "%.1f", abs(change.points))
        let commit = change.previous.commit.map { " at \(String($0.prefix(7)))" } ?? ""
        let date = String(change.previous.finishedAt.prefix(10))
        var text = "Change since the last comparable run (\(date)\(commit), \(String(format: "%.1f%%", change.previous.score * 100)) of \(change.previous.mutants) mutants): \(sign)\(size) points"
        if change.withinSampleNoise == true { text += "; both are samples and their 95% intervals overlap, so the change may be the difference between the samples" }
        else if change.withinSampleNoise == false { text += "; the 95% intervals of the two samples do not overlap" }
        if let tool = change.previous.otherTool { text += "; that run used \(ToolInfo.name) \(tool), and another version can make or choose other mutants" }
        return text + "."
    }
}

/// `read(2)`, which `ScoreHistory.read(_:)` hides inside the type.
private func readBytes(_ descriptor: Int32, _ buffer: UnsafeMutableRawPointer?, _ count: Int) -> Int {
    read(descriptor, buffer, count)
}
