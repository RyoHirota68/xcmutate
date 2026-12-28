import Foundation
@testable import MutatorCore
@testable import MutatorRunner
import Testing

/// The progress of one invocation belongs to its own `ProgressRecorder` (#479): two recorders in one process do not
/// mix, a heartbeat is written only into the phase it was worked out for, and a session lets its phase go when it
/// returns or throws.
@Suite struct ProgressRecorderTests {
    /// A clock that moves only when the test moves it.
    final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var now = Date(timeIntervalSince1970: 1_000_000)
        func advance(_ seconds: TimeInterval) { lock.lock(); now += seconds; lock.unlock() }
        var read: @Sendable () -> Date { { [self] in lock.lock(); defer { lock.unlock() }; return now } }
    }

    /// The lines that a recorder printed.
    final class Printed: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [String] = []
        var sink: @Sendable (String) -> Void { { [self] line in lock.lock(); stored.append(line); lock.unlock() } }
        var lines: [String] { lock.lock(); defer { lock.unlock() }; return stored }
    }

    static func events(_ url: URL) throws -> [[String: Any]] {
        let lines = String(decoding: try Data(contentsOf: url), as: UTF8.self).split(separator: "\n")
        return try lines.map { try #require(JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]) }
    }

    static func recorder(_ clock: Clock, _ printed: Printed = Printed()) -> ProgressRecorder {
        ProgressRecorder(interval: 60, clock: clock.read, standardError: printed.sink, heartbeat: .manual)
    }

    /// Two recorders write in turn into two files: each file has its own phases, lines, mutants and end, and ending
    /// one leaves the other's phase open. A reason given to one does not explain the other's end.
    @Test func twoRecordersDoNotMix() throws {
        try withTemporaryDirectory { directory in
            let clock = Clock()
            let (printedA, printedB) = (Printed(), Printed())
            let a = Self.recorder(clock, printedA)
            let b = Self.recorder(clock, printedB)
            let fileA = directory.appendingPathComponent("a/progress.jsonl")
            let fileB = directory.appendingPathComponent("b/progress.jsonl")
            try a.open(fileA, append: false)
            try b.open(fileB, append: false)
            a.begin("build")
            b.begin("baseline")
            a.print("line of a")
            b.print("line of b")
            let estimate = RemainingTime.Estimate(seconds: 10, reliable: false)
            a.mutant(index: 1, total: 2, mutant: ConfigJournalAndReportTests.mutant(0), status: .killed, seconds: 1, how: "", remaining: estimate)
            b.mutant(index: 1, total: 2, mutant: ConfigJournalAndReportTests.mutant(1), status: .survived, seconds: 1, how: "", remaining: estimate)
            a.exitReason = "--fail-on-survived: 1 mutants were not detected"
            a.finish(exitCode: ExitCodes.survived)
            #expect(a.openPhase == nil)
            #expect(b.openPhase == "baseline")
            // The phase of b is still open: its heartbeat is written into its own file only
            clock.advance(61)
            b.beatIfQuiet()
            a.beatIfQuiet()
            b.finish(exitCode: 0)

            let eventsA = try Self.events(fileA)
            let eventsB = try Self.events(fileB)
            #expect(eventsA.map { $0["event"] as? String } == ["phaseStart", "message", "mutant", "phaseEnd", "runEnd"])
            #expect(eventsB.map { $0["event"] as? String } == ["phaseStart", "message", "mutant", "heartbeat", "phaseEnd", "runEnd"])
            #expect(eventsA.compactMap { $0["phase"] as? String } == ["build", "build"])
            #expect(eventsB.compactMap { $0["phase"] as? String } == ["baseline", "baseline", "baseline"])
            #expect(eventsA.compactMap { $0["text"] as? String } == ["line of a"])
            #expect(eventsB.compactMap { $0["text"] as? String } == ["line of b"])
            #expect(eventsA.compactMap { $0["key"] as? String } == [ConfigJournalAndReportTests.mutant(0).key])
            #expect(eventsB.compactMap { $0["key"] as? String } == [ConfigJournalAndReportTests.mutant(1).key])
            #expect(eventsA.last?["message"] as? String == "--fail-on-survived: 1 mutants were not detected")
            #expect(eventsB.last?["exitCode"] as? Int == 0)
            #expect(eventsB.last?["message"] == nil)
            #expect(printedA.lines == ["line of a"])
            #expect(printedB.lines == ["line of b", "baseline: still running after 1m01s"])
        }
    }

    /// A hint is held while its phase ends and a phase of the same name begins (and, the second time, while the
    /// invocation ends and the file is opened again): when the hint returns, nothing is printed or written for the
    /// phase it was worked out for. The heartbeat of the new phase is written as usual.
    @Test func aLateHintIsNotWrittenIntoAnotherPhase() throws {
        try withTemporaryDirectory { directory in
            let clock = Clock()
            let printed = Printed()
            let recorder = Self.recorder(clock, printed)
            let url = directory.appendingPathComponent("progress.jsonl")
            try recorder.open(url, append: false)

            for reopen in [false, true] {
                let entered = DispatchSemaphore(value: 0)
                let release = DispatchSemaphore(value: 0)
                final class Held: @unchecked Sendable { var released = false }
                let held = Held()
                weak var weakHint: AnyObject?
                do {
                    final class Hint { let text = "late" }
                    let hint = Hint()
                    weakHint = hint
                    recorder.begin("baseline", hint: { [hint] in
                        entered.signal()
                        release.wait()
                        held.released = true
                        return hint.text
                    })
                }
                clock.advance(61)
                let beat = DispatchGroup()
                DispatchQueue.global().async(group: beat) { recorder.beatIfQuiet() }
                entered.wait()
                if reopen {
                    recorder.finish(exitCode: 0)
                    try recorder.open(url, append: true)
                } else {
                    recorder.end()
                }
                recorder.begin("baseline", hint: { "fresh" })
                release.signal()
                beat.wait()
                #expect(held.released)
                // The phase that the late hint was for, and what its hint held, are let go
                #expect(weakHint == nil)
                clock.advance(61)
                recorder.beatIfQuiet()
                recorder.end()
            }
            recorder.finish(exitCode: 0)

            let heartbeats = try Self.events(url).filter { $0["event"] as? String == "heartbeat" }
            #expect(heartbeats.map { $0["hint"] as? String } == ["fresh", "fresh"])
            #expect(!printed.lines.contains { $0.contains("late") })
            #expect(printed.lines == ["baseline: still running after 1m01s (fresh)", "baseline: still running after 1m01s (fresh)"])
        }
    }

    /// A heartbeat only when a phase is open and nothing was printed for the interval.
    @Test func aHeartbeatOnlyAfterTheIntervalWithoutALine() {
        let clock = Clock()
        let printed = Printed()
        let recorder = Self.recorder(clock, printed)
        clock.advance(60)
        recorder.beatIfQuiet()
        recorder.print("a line")
        recorder.begin("build", hint: { nil })
        clock.advance(59)
        recorder.beatIfQuiet()
        clock.advance(1)
        recorder.beatIfQuiet()
        recorder.beatIfQuiet()
        #expect(printed.lines == ["a line", "build: still running after 1m00s"])
    }

    /// A phase that begins ends the one before; `end` ends the open one; each line has the time of the clock.
    @Test func phasesEndWhenTheNextBeginsOrOnEnd() throws {
        try withTemporaryDirectory { directory in
            let recorder = Self.recorder(Clock())
            let url = directory.appendingPathComponent("progress.jsonl")
            try recorder.open(url, append: false)
            recorder.begin("build")
            recorder.begin("baseline")
            recorder.end()
            #expect(recorder.openPhase == nil)
            recorder.write("afterTheEnd", [:])
            let events = try Self.events(url)
            #expect(events.map { $0["event"] as? String } == ["phaseStart", "phaseEnd", "phaseStart", "phaseEnd", "afterTheEnd"])
            #expect(events.compactMap { $0["phase"] as? String } == ["build", "build", "baseline", "baseline"])
            #expect(events.allSatisfy { $0["time"] as? String == "1970-01-12T13:46:40.000Z" && $0["version"] as? Int == RunProgress.formatVersion })
        }
    }

    /// With `append` a file that is not there yet is created (`--resume` with a new progress file).
    @Test func appendingToAFileThatIsNotThereCreatesIt() throws {
        try withTemporaryDirectory { directory in
            let recorder = Self.recorder(Clock())
            let url = directory.appendingPathComponent("new/progress.jsonl")
            try recorder.open(url, append: true)
            recorder.finish(exitCode: 0)
            #expect(try Self.events(url).map { $0["event"] as? String } == ["runEnd"])
        }
    }

    /// The printed lines go to standard error after the tool's name, and nowhere inside the tool's unit tests.
    @Test func linesArePrintedAfterTheToolsNameUnlessSilent() throws {
        for silent in [false, true] {
            let pipe = Pipe()
            let print = ProgressRecorder.printer(to: pipe.fileHandleForWriting, silent: silent)
            print("build: still running after 1m00s")
            try pipe.fileHandleForWriting.close()
            let text = String(decoding: try pipe.fileHandleForReading.readToEnd() ?? Data(), as: UTF8.self)
            #expect(text == (silent ? "" : "\(ToolInfo.name): build: still running after 1m00s\n"))
        }
    }

    /// With `.timer` the heartbeat runs by itself while a phase is open, and stops when it ends; with `.manual` it
    /// never starts.
    @Test func theTimerRunsOnlyWhileAPhaseIsOpen() {
        let beat = DispatchSemaphore(value: 0)
        let timed = ProgressRecorder(interval: 0.04, standardError: { line in if line.contains("still running") { beat.signal() } }, heartbeat: .timer)
        #expect(!timed.heartbeatRunning)
        timed.begin("build")
        #expect(timed.heartbeatRunning)
        #expect(beat.wait(timeout: .now() + 30) == .success)
        timed.end()
        #expect(!timed.heartbeatRunning)
        let manual = Self.recorder(Clock())
        manual.begin("build")
        #expect(!manual.heartbeatRunning)
    }

    /// The timer ticks at most every 5 s, and more often for a short interval (a quarter of it): with an interval of
    /// 0.04 s, the first heartbeat comes well before 5 s.
    @Test func theTimerTicksOftenEnoughForAShortInterval() {
        let beat = DispatchSemaphore(value: 0)
        let timed = ProgressRecorder(interval: 0.04, standardError: { line in if line.contains("still running") { beat.signal() } }, heartbeat: .timer)
        let start = Date()
        timed.begin("build")
        #expect(beat.wait(timeout: .now() + 30) == .success)
        timed.end()
        #expect(Date().timeIntervalSince(start) < 4)
    }

    /// Ending a phase by its identity leaves a phase that began after it open.
    @Test func endingAnEarlierPhaseLeavesTheLaterOneOpen() {
        let recorder = Self.recorder(Clock())
        let first = recorder.begin("build")
        let second = recorder.begin("baseline")
        recorder.end(first)
        #expect(recorder.openPhase == "baseline")
        recorder.end(second)
        #expect(recorder.openPhase == nil)
    }

    /// A session that throws after it began a phase ends that phase before it returns: its recorder has no phase open,
    /// and the file says where it ended.
    @Test func aSessionThatThrowsEndsItsPhase() throws {
        try withTemporaryDirectory { directory in
            let root = directory.appendingPathComponent("root")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try Data("func f(_ a: Int) -> Bool { a > 1 }\n".utf8).write(to: root.appendingPathComponent("A.swift"))
            let git = Process()
            git.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            git.arguments = ["git", "-C", root.path, "init", "-q"]
            try git.run()
            git.waitUntilExit()
            let add = Process()
            add.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            add.arguments = ["git", "-C", root.path, "add", "A.swift"]
            try add.run()
            add.waitUntilExit()
            let xcode = XcodeOptions(container: [], scheme: "S", destination: "platform=macOS", testPlan: nil, extraBuildArguments: [],
                                     extraTestArguments: [], onlyTesting: [], skipTesting: [], buildSettings: [])
            let config = RunConfiguration(root: root, files: ["A.swift"], changedLines: nil, onlyKeys: [], xcode: xcode, prepareCommand: "exit 3",
                                          workDirectory: directory.appendingPathComponent("work"))
            let recorder = Self.recorder(Clock())
            let url = directory.appendingPathComponent("progress.jsonl")
            try recorder.open(url, append: false)
            #expect(throws: RunError.self) { try RunSession(config: config, progress: recorder).run() }
            #expect(recorder.openPhase == nil)
            recorder.finish(exitCode: 1)
            let events = try Self.events(url).map { $0["event"] as? String }
            #expect(events.contains("phaseStart"))
            #expect(events.suffix(2) == ["phaseEnd", "runEnd"])
        }
    }
}
