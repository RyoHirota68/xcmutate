import Foundation
@testable import MutatorRunner
import Testing

/// Every run has a stop of its own (#383): a time limit, a decided gate or a signal cuts short the run it belongs to,
/// and a run that starts later in the same process starts without a reason.
@Suite struct RunStopTests {
    private static func configuration() -> RunConfiguration {
        let xcode = XcodeOptions(container: [], scheme: "S", destination: "platform=macOS", testPlan: nil, extraBuildArguments: [],
                                 extraTestArguments: [], onlyTesting: [], skipTesting: [], buildSettings: [])
        return RunConfiguration(root: URL(fileURLWithPath: "/nonexistent/root"), files: [], changedLines: nil, onlyKeys: [], xcode: xcode,
                                prepareCommand: nil, workDirectory: URL(fileURLWithPath: "/nonexistent/work"))
    }

    /// The first reason stays; the later ones say that the run was being cut short already.
    @Test func theFirstReasonWins() {
        let gate = RunStop()
        #expect(gate.reason == nil && !gate.isStopped)
        #expect(gate.decideGate("passes: --fail-under"))
        #expect(!gate.reachTimeLimit())
        #expect(!gate.decideGate("fails: --fail-under"))
        // A signal after it: the command line exits at once, and the report still says why the run was cut short
        #expect(gate.interrupt())
        #expect(gate.reason == .gateDecided("passes: --fail-under"))
        #expect(gate.gateDecision == "passes: --fail-under" && !gate.timeLimitReached)

        let limit = RunStop()
        #expect(limit.reachTimeLimit())
        #expect(!limit.decideGate("passes: --fail-under"))
        #expect(limit.reason == .timeLimit && limit.timeLimitReached && limit.gateDecision == nil)

        let signal = RunStop()
        #expect(!signal.interrupt())
        #expect(signal.interrupt())
        #expect(!signal.reachTimeLimit())
        #expect(signal.reason == .interrupted && !signal.timeLimitReached && signal.gateDecision == nil)
    }

    /// Reasons that come at the same moment from many threads (the deadline, the workers' gate, a signal): exactly one
    /// of them is taken, and every thread sees the reason that was taken.
    @Test func reasonsAtTheSameMomentLeaveOne() {
        for _ in 0..<50 {
            final class Record: @unchecked Sendable {
                let lock = NSLock()
                var won: [StopReason] = []
                var seen: [StopReason?] = []
            }
            let stop = RunStop()
            let record = Record()
            DispatchQueue.concurrentPerform(iterations: 24) { index in
                let reason: StopReason = [.interrupted, .timeLimit, .gateDecided("passes: \(index)")][index % 3]
                let took: Bool
                switch reason {
                case .interrupted: took = !stop.interrupt()
                case .timeLimit: took = stop.reachTimeLimit()
                case .gateDecided(let text): took = stop.decideGate(text)
                }
                let now = stop.reason
                record.lock.withLock {
                    if took { record.won.append(reason) }
                    record.seen.append(now)
                }
            }
            #expect(record.won.count == 1)
            #expect(record.seen.allSatisfy { $0 == record.won.first })
            #expect(stop.reason == record.won.first)
        }
    }

    /// Run A is cut short by a decided gate, then another run A by its time limit; a run B made after them starts
    /// without a reason, and so do its builds and test runs.
    @Test func aRunStartsWithoutTheReasonOfAnEarlierRun() {
        let gated = RunSession(config: Self.configuration())
        #expect(gated.stop.decideGate("fails: --fail-under"))
        let limited = RunSession(config: Self.configuration())
        #expect(limited.stop.reason == nil)
        #expect(limited.stop.reachTimeLimit())
        let fresh = RunSession(config: Self.configuration())
        #expect(fresh.stop.reason == nil && !fresh.stop.isStopped)
        #expect(fresh.xcode.stop === fresh.stop && !fresh.xcode.isStopped)
        #expect(gated.stop.reason == .gateDecided("fails: --fail-under"))
        #expect(limited.stop.reason == .timeLimit)
    }

    /// A deadline that comes after its run ended (`cancel`) changes nothing, not even for a run that started since; one
    /// that comes before reaches only its own run.
    @Test func aLateDeadlineCancelsNothing() {
        final class Deadlines: @unchecked Sendable {
            var fires: [@Sendable () -> Void] = []
        }
        let deadlines = Deadlines()
        let schedule: (Double, @escaping @Sendable () -> Void) -> Void = { _, fire in deadlines.fires.append(fire) }
        let first = RunStop()
        let limitA = TimeLimit(seconds: 60, describedAs: "1m", stopping: first, deadline: schedule)
        limitA.cancel()
        let second = RunStop()
        let limitB = TimeLimit(seconds: 60, describedAs: "1m", stopping: second, deadline: schedule)
        #expect(deadlines.fires.count == 2)
        // A's deadline, late: A has ended, B is running
        deadlines.fires[0]()
        #expect(first.reason == nil)
        #expect(second.reason == nil)
        // B's deadline, in time: B alone
        deadlines.fires[1]()
        #expect(second.reason == .timeLimit)
        #expect(first.reason == nil)
        // Once B has ended, a second firing of its deadline changes nothing either
        limitB.cancel()
        deadlines.fires[1]()
        #expect(second.reason == .timeLimit)
    }

    /// The line about the limit is said when the limit stops the run, once, and not when the run had already stopped
    /// for another reason (an interrupt): the reason stays the interrupt.
    @Test func theLimitSaysSoOnlyWhenItStopsTheRun() {
        final class Record: @unchecked Sendable {
            let lock = NSLock()
            var fires: [@Sendable () -> Void] = []
            var said: [String] = []
        }
        let record = Record()
        let schedule: (Double, @escaping @Sendable () -> Void) -> Void = { _, fire in record.fires.append(fire) }
        let announce: @Sendable (String) -> Void = { line in record.lock.withLock { record.said.append(line) } }
        let reached = RunStop()
        _ = TimeLimit(seconds: 90, describedAs: "90s", stopping: reached, announce: announce, deadline: schedule)
        record.fires[0]()
        record.fires[0]()
        #expect(reached.reason == .timeLimit)
        #expect(record.said.count == 1)
        #expect(record.said.first?.contains("the time limit (--time-limit 90s) is reached") == true)
        let interrupted = RunStop()
        _ = TimeLimit(seconds: 90, describedAs: "90s", stopping: interrupted, announce: announce, deadline: schedule)
        #expect(!interrupted.interrupt())
        record.fires[1]()
        #expect(interrupted.reason == .interrupted)
        #expect(record.said.count == 1)
    }

    /// A child process stops when its own run is cut short, not when another run is.
    @Test func aChildStopsWithItsOwnRunOnly() throws {
        let log = FileManager.default.temporaryDirectory.appendingPathComponent("xcmutate-run-stop-\(UUID().uuidString).log").path
        defer { try? FileManager.default.removeItem(atPath: log) }
        let mine = RunStop()
        let other = RunStop()
        #expect(other.reachTimeLimit())
        let finished = try Subprocess.run(["/bin/sh", "-c", "echo done"], logPath: log, timeout: 60, interruptedBy: mine)
        #expect(finished.status == 0 && !finished.timedOut)
        #expect((try? String(contentsOfFile: log, encoding: .utf8)) == "done\n")
        #expect(mine.decideGate("passes: --fail-under"))
        let stopped = try Subprocess.run(["/bin/sh", "-c", "sleep 30"], logPath: log, timeout: 60, interruptedBy: mine)
        #expect(stopped.status != 0 && !stopped.timedOut)
        #expect(stopped.duration < 20, "the child ran on after its run was cut short: \(stopped.duration)s")
        // Clean-up after a stop runs to its end
        let cleanup = try Subprocess.capture(["/bin/sh", "-c", "echo cleaned"], timeout: 60, interruptedBy: nil)
        #expect(cleanup.status == 0 && cleanup.output == "cleaned\n")
    }
}
