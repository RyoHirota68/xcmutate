#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
import Foundation
import Testing
@testable import MutatorCore
@testable import MutatorRunner

/// `--history`: one line per run, and the change since the last comparable run.
struct ScoreHistoryTests {
    static func report(killed: Int, survived: Int, scope: String = "all", operators: [String] = ["--operators", "boundary"]) -> RunReport {
        var report = ConfigJournalAndReportTests.report(Array(repeating: (MutantStatus.killed, "App/Cart.swift"), count: killed)
                                                        + Array(repeating: (MutantStatus.survived, "App/Cart.swift"), count: survived))
        report.scope = scope
        report.reproduction = RunReport.Reproduction(mutantArguments: operators, projectArguments: [], directory: "")
        return report
    }

    @Test func aRunIsComparedWithTheLastComparableOne() throws {
        let first = ScoreHistory.entry(for: Self.report(killed: 6, survived: 4), targets: [])
        var other = ScoreHistory.entry(for: Self.report(killed: 1, survived: 9, operators: ["--operators", "negation"]), targets: [])
        other.finishedAt = "2026-11-21T10:05:00Z"
        let now = ScoreHistory.entry(for: Self.report(killed: 8, survived: 2), targets: [])
        // The run with other operators is skipped: 80 % against the 60 % of the first
        let change = try #require(ScoreHistory.change(of: now, after: [first, other]))
        #expect(abs(change.points - 20) < 1e-9)
        #expect(change.previous.score == 0.6 && change.previous.mutants == 10 && change.previous.commit == "0123456789abcdef")
        #expect(change.withinSampleNoise == nil)
        #expect(ScoreHistory.sentence(change) == "Change since the last comparable run (2026-11-20 at 0123456, 60.0% of 10 mutants): +20.0 points.")
        // Other named paths, a diff, an incomplete earlier run, or no earlier run: nothing to compare
        #expect(ScoreHistory.change(of: ScoreHistory.entry(for: Self.report(killed: 8, survived: 2), targets: ["Sources/App"]), after: [first]) == nil)
        #expect(ScoreHistory.change(of: ScoreHistory.entry(for: Self.report(killed: 8, survived: 2, scope: "diff"), targets: []), after: [first]) == nil)
        var cut = first
        cut.complete = false
        #expect(ScoreHistory.change(of: now, after: [cut]) == nil)
        #expect(ScoreHistory.change(of: now, after: []) == nil)
        // A run that was cut short is not compared either
        var interrupted = Self.report(killed: 8, survived: 2)
        interrupted.interrupted = true
        #expect(ScoreHistory.change(of: ScoreHistory.entry(for: interrupted, targets: []), after: [first]) == nil)
        // Mutants without a verdict: the score is that of the rest, so the run is not compared, nor compared with
        var lost = Self.report(killed: 8, survived: 2)
        lost.results[0].status = .runnerError
        let lostEntry = ScoreHistory.entry(for: lost, targets: [])
        #expect(!lostEntry.complete)
        #expect(ScoreHistory.change(of: lostEntry, after: [first]) == nil)
        #expect(ScoreHistory.change(of: now, after: [first, lostEntry])?.previous.score == 0.6)
        // A file that could not be mutated: its mutants are missing from the score
        var skipped = Self.report(killed: 8, survived: 2)
        skipped.skippedFiles = ["App/Broken.swift": "parse error"]
        #expect(!ScoreHistory.entry(for: skipped, targets: []).complete)
        // Without the arguments that make mutants (a merge of shards started differently), nothing is compared
        var unknown = Self.report(killed: 8, survived: 2)
        unknown.reproduction = nil
        #expect(ScoreHistory.change(of: ScoreHistory.entry(for: unknown, targets: []), after: [first]) == nil)
    }

    /// A resumed run whose check for state left by earlier runs cannot be repeated (#491) has a verdict for every
    /// mutant and is not interrupted, but is not a whole run: it is not compared, nor compared with (#652).
    @Test func aRunWhoseLastCheckCannotBeRepeatedIsNotCompared() throws {
        let a = ScoreHistory.entry(for: Self.report(killed: 6, survived: 4), targets: [])
        var resumed = Self.report(killed: 9, survived: 1)
        resumed.checksNotRepeated = ["worker 1"]
        let b = ScoreHistory.entry(for: resumed, targets: [])
        let c = ScoreHistory.entry(for: Self.report(killed: 8, survived: 2), targets: [])
        #expect(!b.complete)
        #expect(ScoreHistory.change(of: b, after: [a]) == nil)
        let change = try #require(ScoreHistory.change(of: c, after: [a, b]))
        #expect(abs(change.points - 20) < 1e-9)
        #expect(change.previous.score == 0.6)
        // Its score and counts stay in its entry
        #expect(b.score == 0.9 && b.counts["Killed"] == 9 && b.counts["Survived"] == 1 && b.mutants == 10)

        // Written to the file and read back
        let directory = Scratch.unique("xcmutate-history-652")
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("history.jsonl")
        for entry in [a, b] { try ScoreHistory.append(entry, to: file) }
        let read = ScoreHistory.read(try String(contentsOf: file, encoding: .utf8))
        #expect(read.entries == [a, b] && read.unreadable == 0)
        #expect(try #require(ScoreHistory.change(of: c, after: read.entries)).previous.score == 0.6)

        // A merge of shards, one of which was resumed after such a check: the worker's name carries the shard
        var shards = (1...2).map { ShardTests.shard($0, of: 2, survived: Set(ShardTests.keys.prefix(4))) }
        shards[1].checksNotRepeated = ["worker 1"]
        var merged = try ShardMerge.merge(ShardTests.named(shards))
        merged.scope = "all"
        merged.reproduction = RunReport.Reproduction(mutantArguments: ["--operators", "boundary"], projectArguments: [], directory: "")
        #expect(merged.checksNotRepeated == ["worker 1 (shard 2/2)"])
        let mergedEntry = ScoreHistory.entry(for: merged, targets: [])
        #expect(!mergedEntry.complete)
        #expect(mergedEntry.score == 0.9 && mergedEntry.mutants == 40)
        #expect(try #require(ScoreHistory.change(of: c, after: [a, mergedEntry])).previous.score == 0.6)
    }

    @Test func samplesSayWhetherTheirIntervalsOverlap() throws {
        var before = Self.report(killed: 30, survived: 20)
        before.sampling = RunReport.Sampling(limit: 50, candidates: 500)
        var after = Self.report(killed: 33, survived: 17)
        after.sampling = RunReport.Sampling(limit: 50, candidates: 500)
        let fifty = ["--max-mutants 50"]
        let change = try #require(ScoreHistory.change(of: ScoreHistory.entry(for: after, targets: fifty), after: [ScoreHistory.entry(for: before, targets: fifty)]))
        #expect(change.withinSampleNoise == true)
        #expect(ScoreHistory.sentence(change).hasSuffix("+6.0 points; both are samples and their 95% intervals overlap, so the change may be the difference between the samples."))
        // Another --max-mutants is another series
        #expect(ScoreHistory.change(of: ScoreHistory.entry(for: after, targets: ["--max-mutants 100"]), after: [ScoreHistory.entry(for: before, targets: fifty)]) == nil)
        // The same --max-mutants, once below the limit (no sample) and once above: compared
        let small = Self.report(killed: 30, survived: 15)
        #expect(ScoreHistory.change(of: ScoreHistory.entry(for: after, targets: fifty), after: [ScoreHistory.entry(for: small, targets: fifty)]) != nil)
        // Other exclusions are another series
        #expect(ScoreHistory.change(of: ScoreHistory.entry(for: after, targets: fifty + ["--exclude Sources/Legacy/**"]), after: [ScoreHistory.entry(for: before, targets: fifty)]) == nil)
    }

    @Test func anotherVersionOfTheToolIsNamed() throws {
        var then = ScoreHistory.entry(for: Self.report(killed: 6, survived: 4), targets: [])
        then.tool = "0.1.0"
        let change = try #require(ScoreHistory.change(of: ScoreHistory.entry(for: Self.report(killed: 8, survived: 2), targets: []), after: [then]))
        #expect(change.previous.otherTool == "0.1.0")
        #expect(ScoreHistory.sentence(change).hasSuffix("+20.0 points; that run used xcmutate 0.1.0, and another version can make or choose other mutants."))
    }

    /// The series does not depend on where the checkout is, and does depend on the operators of the config file.
    @Test func theSeriesIgnoresPlacesAndFollowsTheOperators() throws {
        #expect(ScoreHistory.withoutPaths(["--root", "/builds/0/app", "--config=/builds/0/app/x.yml", "--arid", "log", "--config", "c.yml"]) == ["--arid", "log"])
        var here = Self.report(killed: 6, survived: 4, operators: ["--root", "/builds/0/app", "--disable-operator", "negation"])
        var there = Self.report(killed: 8, survived: 2, operators: ["--root", "/builds/1/app", "--disable-operator", "negation"])
        let generator = ScoreHistory.generatorDescription(operators: ["boundary", "negation"], aridCalls: [], excludedDeclarations: [], maxSwitches: 4)
        #expect(ScoreHistory.change(of: ScoreHistory.entry(for: there, targets: generator), after: [ScoreHistory.entry(for: here, targets: generator)]) != nil)
        // collection-method enabled in the config file: another series
        let more = ScoreHistory.generatorDescription(operators: ["boundary", "negation", "collection-method"], aridCalls: [], excludedDeclarations: [], maxSwitches: 4)
        #expect(ScoreHistory.change(of: ScoreHistory.entry(for: there, targets: more), after: [ScoreHistory.entry(for: here, targets: generator)]) == nil)
        here.scope = "files"
        there.scope = "files"
        #expect(ScoreHistory.change(of: ScoreHistory.entry(for: there, targets: generator), after: [ScoreHistory.entry(for: here, targets: generator)]) != nil)
    }

    @Test func theFileIsAppendedToAndReadBack() throws {
        let directory = Scratch.unique("xcmutate-history")
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("sub/history.jsonl")
        let entry = ScoreHistory.entry(for: Self.report(killed: 6, survived: 4), targets: [])
        try ScoreHistory.append(entry, to: file)
        // A last line without its line break (a job cut short while writing), then a line of a later version
        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("{\"version\":2}\n{\"broken".utf8))
        try handle.close()
        try ScoreHistory.append(entry, to: file)
        let text = try String(contentsOf: file, encoding: .utf8)
        #expect(text.split(separator: "\n").count == 4)
        let read = ScoreHistory.read(text)
        #expect(read.entries == [entry, entry])
        #expect(read.unreadable == 2)
    }

    /// Two lines of different lengths, as JSON Lines.
    static func twoLines() throws -> (Data, Data) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var short = ScoreHistory.entry(for: Self.report(killed: 6, survived: 4), targets: [])
        short.commit = "a"
        var long = ScoreHistory.entry(for: Self.report(killed: 120, survived: 30), targets: ["App", "Sources/Very/Long/Path"])
        long.commit = String(repeating: "b", count: 40)
        return (try encoder.encode(short) + Data([0x0A]), try encoder.encode(long) + Data([0x0A]))
    }

    /// Two writers with their own descriptors (#654): the second waits for the lock that the first holds between
    /// reading the last byte and writing its line, so neither line is lost, split or joined to an earlier one, and
    /// the bytes that were there stay as they were. Without the lock both would add a line break after a cut line.
    @Test(arguments: ["none", "complete", "cut"]) func twoWritersTakeTurns(start: String) throws {
        let directory = Scratch.unique("xcmutate-history")
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let path = directory.appendingPathComponent("history.jsonl").path
        let (first, second) = try Self.twoLines()
        let prefix: Data = start == "none" ? Data() : start == "complete" ? first : Data("{\"broken".utf8)
        if start != "none" { try prefix.write(to: URL(fileURLWithPath: path)) }
        let done = DispatchSemaphore(value: 0)
        let secondError = LockedBox<Error?>(nil)
        var bytesWhileHeld: Data?
        try ScoreHistory.appendLine(first, to: path, afterChecking: {
            // A thread of its own: the queues of the test run can all be busy when every test runs at once
            Thread {
                do { try ScoreHistory.appendLine(second, to: path) } catch { secondError.value = error }
                done.signal()
            }.start()
            // The second writer is blocked on the lock: nothing of it is in the file yet
            #expect(done.wait(timeout: .now() + 0.5) == .timedOut)
            bytesWhileHeld = FileManager.default.contents(atPath: path)
        })
        #expect(done.wait(timeout: .now() + 60) == .success)
        #expect(secondError.value == nil)
        #expect(bytesWhileHeld == prefix)
        let bytes = try #require(FileManager.default.contents(atPath: path))
        let separator = start == "cut" ? Data([0x0A]) : Data()
        #expect(bytes == prefix + separator + first + second)
        let read = ScoreHistory.read(String(decoding: bytes, as: UTF8.self))
        #expect(read.entries.count == (start == "complete" ? 3 : 2))
        #expect(read.unreadable == (start == "cut" ? 1 : 0))
    }

    /// A write that fails part of the way leaves a cut line and releases the lock: the next writer appends its line
    /// on a line of its own, and the bytes before stay as they were.
    @Test func aFailedWriteDoesNotStopTheNextWriter() throws {
        let directory = Scratch.unique("xcmutate-history")
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let path = directory.appendingPathComponent("history.jsonl").path
        let (first, second) = try Self.twoLines()
        try first.write(to: URL(fileURLWithPath: path))
        var calls = 0
        let failed = ScoreHistory.FileError(description: "cannot write to it: \(String(cString: strerror(EIO)))")
        #expect(throws: failed) {
            try ScoreHistory.appendLine(second, to: path, writeBytes: { descriptor, buffer in
                calls += 1
                if calls == 1 { return write(descriptor, buffer.baseAddress, buffer.count / 2) }
                // A writer that kept asking after the failure gets another error, not an endless loop
                if calls > 10 { return 0 }
                errno = EIO
                return -1
            })
        }
        #expect(calls == 2)
        // A second writer would wait for a lock left behind: it must not
        try ScoreHistory.appendLine(second, to: path, lockTimeout: 1)
        let bytes = try #require(FileManager.default.contents(atPath: path))
        #expect(bytes == first + second.prefix(second.count / 2) + Data([0x0A]) + second)
        let read = ScoreHistory.read(String(decoding: bytes, as: UTF8.self))
        #expect(read.entries.count == 2 && read.unreadable == 1)
    }

    /// Writes that are cut short or interrupted are continued until the whole line is written; a write that writes
    /// nothing is an error, not an endless loop.
    @Test func shortAndInterruptedWritesAreContinued() throws {
        let directory = Scratch.unique("xcmutate-history")
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let path = directory.appendingPathComponent("history.jsonl").path
        let (first, second) = try Self.twoLines()
        var calls = 0
        // One byte at a time, every other call interrupted
        try ScoreHistory.appendLine(first, to: path, writeBytes: { descriptor, buffer in
            calls += 1
            if calls % 2 == 1 {
                errno = EINTR
                return -1
            }
            return write(descriptor, buffer.baseAddress, 1)
        })
        #expect(calls == 2 * first.count)
        #expect(FileManager.default.contents(atPath: path) == first)
        #expect(throws: ScoreHistory.FileError(description: "cannot write to it: nothing was written")) {
            var empty = 0
            try ScoreHistory.appendLine(second, to: path, writeBytes: { _, _ in
                empty += 1
                // A writer that kept asking gets another error, not an endless loop
                if empty > 10 { errno = EIO; return -1 }
                errno = 0
                return 0
            })
        }
        #expect(FileManager.default.contents(atPath: path) == first)
    }

    /// `O_NONBLOCK` is only for `open`: the descriptor blocks again for the lock and the writes, of a regular file and
    /// of a pipe alike.
    @Test func descriptorsBlockAgainAfterOpening() throws {
        let directory = Scratch.unique("xcmutate-history")
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent("history.jsonl").path
        let fifo = directory.appendingPathComponent("fifo").path
        #expect(FileManager.default.createFile(atPath: file, contents: Data()))
        #expect(mkfifo(fifo, 0o644) == 0)
        for (path, regular) in [(file, true), (fifo, false)] {
            let descriptor = open(path, O_RDWR | O_CLOEXEC | O_NONBLOCK)
            #expect(descriptor >= 0)
            defer { close(descriptor) }
            #expect(fcntl(descriptor, F_GETFL) & O_NONBLOCK != 0)
            #expect(try ScoreHistory.isRegular(descriptor) == regular)
            #expect(fcntl(descriptor, F_GETFL) & O_NONBLOCK == 0, "\(path)")
        }
    }

    /// A process that holds the lock longer than the wait makes the writer and the reader give up with an error
    /// (the run warns and keeps its exit code), the file unchanged; once it is released both go on.
    @Test func aLockHeldTooLongIsAnError() throws {
        let directory = Scratch.unique("xcmutate-history")
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let path = directory.appendingPathComponent("history.jsonl").path
        let (first, second) = try Self.twoLines()
        try first.write(to: URL(fileURLWithPath: path))
        let holder = open(path, O_RDONLY | O_CLOEXEC)
        #expect(holder >= 0)
        #expect(flock(holder, LOCK_EX) == 0)
        #expect(throws: ScoreHistory.FileError(description: "another process held its lock for the whole wait of 0.2 seconds")) {
            try ScoreHistory.appendLine(second, to: path, lockTimeout: 0.2)
        }
        #expect(throws: ScoreHistory.FileError.self) { try ScoreHistory.snapshot(of: path, lockTimeout: 0.2) }
        #expect(FileManager.default.contents(atPath: path) == first)
        close(holder)
        try ScoreHistory.appendLine(second, to: path, lockTimeout: 1)
        #expect(try ScoreHistory.snapshot(of: path, lockTimeout: 1) == first + second)
        // A read leaves no lock behind: the next writer takes it without waiting
        try ScoreHistory.appendLine(first, to: path, lockTimeout: 0)
        #expect(FileManager.default.contents(atPath: path) == first + second + first)
        // A descriptor that flock refuses for another reason (EBADF here, ENOTSUP on a file system without flock) is
        // used without the lock, with no wait
        try ScoreHistory.lock(-1, LOCK_EX, timeout: 0)
    }

    /// A lock request that a signal interrupts is made again at once, not taken as a file system without flock.
    @Test func anInterruptedLockIsAskedAgain() throws {
        var calls = 0
        try ScoreHistory.lock(-1, LOCK_EX, timeout: 0) { _, operation in
            calls += 1
            #expect(operation == LOCK_EX | LOCK_NB)
            if calls == 1 { errno = EINTR; return -1 }
            return 0
        }
        #expect(calls == 2)
    }

    /// No file reads as none; a file that is not a regular file is not read and is written to without the lock; a file
    /// that can be written to and not read gets the line on a line of its own (an empty line is skipped when read).
    @Test func specialAndWriteOnlyFiles() throws {
        let directory = Scratch.unique("xcmutate-history")
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let (first, second) = try Self.twoLines()
        #expect(try ScoreHistory.snapshot(of: directory.appendingPathComponent("missing.jsonl")) == nil)
        #expect(try ScoreHistory.snapshot(of: URL(fileURLWithPath: "/dev/null")) == Data())
        try ScoreHistory.appendLine(first, to: "/dev/null")
        // A directory cannot be opened for writing
        #expect(throws: ScoreHistory.FileError(description: "cannot open it: \(String(cString: strerror(EISDIR)))")) {
            try ScoreHistory.appendLine(first, to: directory.path)
        }
        // A pipe without a reader: opened for reading and writing, so neither opening nor writing waits
        let fifo = directory.appendingPathComponent("fifo").path
        #expect(mkfifo(fifo, 0o644) == 0)
        try ScoreHistory.appendLine(first, to: fifo, lockTimeout: 0)
        #expect(try ScoreHistory.snapshot(of: URL(fileURLWithPath: fifo)) == Data())
        guard getuid() != 0 else { return }  // root reads any file
        let path = directory.appendingPathComponent("write-only.jsonl").path
        try first.write(to: URL(fileURLWithPath: path))
        #expect(chmod(path, 0o222) == 0)
        try ScoreHistory.appendLine(second, to: path)
        #expect(chmod(path, 0o644) == 0)
        let bytes = try #require(FileManager.default.contents(atPath: path))
        #expect(bytes == first + Data([0x0A]) + second)
        let read = ScoreHistory.read(String(decoding: bytes, as: UTF8.self))
        #expect(read.entries.count == 2 && read.unreadable == 0)
    }

    @Test func theReportsSayTheChange() throws {
        var report = Self.report(killed: 8, survived: 2)
        report.scoreChange = ScoreHistory.Change(previous: .init(finishedAt: "2026-11-19T10:00:00Z", commit: "abcdef0123", score: 0.75, mutants: 12),
                                                 points: 5, mutants: 10, withinSampleNoise: nil)
        let sentence = "Change since the last comparable run (2026-11-19 at abcdef0, 75.0% of 12 mutants): +5.0 points."
        #expect(TextReport.render(report).contains(sentence))
        #expect(MarkdownReport.render(report).contains(sentence))
        #expect(CommentReport.render(report).contains(sentence))
        let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(JSONReport(report: report))) as? [String: Any]
        #expect((json?["scoreChange"] as? [String: Any])?["points"] as? Double == 5)
        let plain = try JSONSerialization.jsonObject(with: JSONEncoder().encode(JSONReport(report: Self.report(killed: 1, survived: 1)))) as? [String: Any]
        #expect(plain?["scoreChange"] == nil)
        // Down, and no change
        report.scoreChange?.points = -2.5
        #expect(TextReport.render(report).contains("−2.5 points."))
        report.scoreChange?.points = 0
        #expect(TextReport.render(report).contains("±0.0 points."))
    }
}

/// A value that two threads of a test share.
final class LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); stored = newValue; lock.unlock() }
    }
}
