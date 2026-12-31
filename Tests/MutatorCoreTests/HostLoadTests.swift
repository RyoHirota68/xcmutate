import Foundation
@testable import MutatorCore
@testable import MutatorRunner
import Testing

/// Linux: the load, the memory and the crash handler of the host in the messages about runs without a result, and a
/// Timeout of `swift test` whose log had a line about a test process that died. The texts of `/proc` are those of a
/// GitHub runner (`ubuntu-24.04`) seen from the `swift:6.3` container.
@Suite("Linux: the state of the machine in the messages")
struct HostLoadTests {
    static let meminfo = """
    MemTotal:       16365900 kB
    MemFree:          123456 kB
    MemAvailable:      35840 kB
    Buffers:            1024 kB
    """
    static let stat = """
    cpu  9000 0 3000 80000 100 0 50 0 0 0
    cpu0 2250 0 750 20000 25 0 12 0 0 0
    cpu1 2250 0 750 20000 25 0 12 0 0 0
    cpu2 2250 0 750 20000 25 0 13 0 0 0
    cpu3 2250 0 750 20000 25 0 13 0 0 0
    intr 123456 0 0
    ctxt 99999
    """
    static let corePattern = "|/usr/lib/systemd/systemd-coredump %P %u %g %s %t 9223372036854775808 %h %d %F\n"

    @Test func readsTheLoadTheMemoryAndTheCrashHandler() throws {
        let load = try #require(HostLoad.parse(loadavg: "249.31 180.02 90.50 12/4000 5555\n", meminfo: Self.meminfo, corePattern: Self.corePattern, processors: 4))
        #expect(load == HostLoad(load: 249.31, processors: 4, availableMB: 35, totalMB: 15982, crashHandler: "/usr/lib/systemd/systemd-coredump"))
        #expect(load.overloaded)
        #expect(load.sentence.hasPrefix("At that moment this machine had a load average of 249.3 over the last minute (4 processors) and 35 of 15982 MB of memory available. That is an overloaded machine"))
        #expect(load.sentence.contains("/usr/lib/systemd/systemd-coredump (kernel.core_pattern)"))
        #expect(load.sentence.contains("sudo sysctl -w kernel.core_pattern=core"))
    }

    @Test func aMachineThatIsNotOverloadedGetsOnlyTheNumbers() throws {
        let meminfo = "MemTotal:       16365900 kB\nMemAvailable:   14800000 kB\n"
        let load = try #require(HostLoad.parse(loadavg: "4.40 3.00 2.00 1/300 77", meminfo: meminfo, corePattern: Self.corePattern, processors: 4))
        #expect(!load.overloaded)
        #expect(load.sentence == "At that moment this machine had a load average of 4.4 over the last minute (4 processors) and 14453 of 15982 MB of memory available.")
        // The limits: four runnable processes per processor, a twentieth of the memory
        #expect(HostLoad(load: 16, processors: 4, availableMB: 8000, totalMB: 16000).overloaded)
        #expect(!HostLoad(load: 15.9, processors: 4, availableMB: 800, totalMB: 16000).overloaded)
        #expect(HostLoad(load: 1, processors: 4, availableMB: 799, totalMB: 16000).overloaded)
    }

    /// The processors of the machine, not those that a container may use: the load average is the machine's.
    @Test func countsTheProcessorsOfTheMachine() {
        #expect(HostLoad.processors(stat: Self.stat) == 4)
        #expect(HostLoad.processors(stat: "cpu  1 2 3\nintr 1\n") == 0)
        // A line with a digit after three letters is a processor's only when the letters are "cpu"
        #expect(HostLoad.processors(stat: "cpu  1 2 3\nirq0 1\ncpu0 1 2 3\n") == 1)
        #expect(HostLoad.parse(loadavg: "1.0 1.0 1.0", meminfo: Self.meminfo, corePattern: nil, processors: 0) == nil)
    }

    @Test func onlyAPipedCorePatternIsACrashHandler() {
        #expect(HostLoad.crashHandler(corePattern: Self.corePattern) == "/usr/lib/systemd/systemd-coredump")
        #expect(HostLoad.crashHandler(corePattern: "|/usr/share/apport/apport -p%p -s%s -c%c -d%d -P%P -u%u -g%g -- %E") == "/usr/share/apport/apport")
        #expect(HostLoad.crashHandler(corePattern: "core\n") == nil)
        // The file ends with a line break, which is not part of a program given without arguments
        #expect(HostLoad.crashHandler(corePattern: "|/usr/bin/handler\n") == "/usr/bin/handler")
        #expect(HostLoad.crashHandler(corePattern: "/var/crash/core.%e.%p") == nil)
        // Unreadable or incomplete files give nothing
        #expect(HostLoad.parse(loadavg: "", meminfo: Self.meminfo, corePattern: nil, processors: 4) == nil)
        #expect(HostLoad.parse(loadavg: "1.0 1.0 1.0", meminfo: "MemTotal: 100 kB\n", corePattern: nil, processors: 4) == nil)
        #expect(HostLoad.parse(loadavg: "1.0 1.0 1.0", meminfo: "MemTotal: 0 kB\nMemAvailable: 0 kB\n", corePattern: nil, processors: 4) == nil)
    }

    @Test func readsTheFilesOfProcOnLinuxOnly() throws {
        let proc = Scratch.unique("xcmutate-proc")
        try FileManager.default.createDirectory(at: proc.appendingPathComponent("sys/kernel"), withIntermediateDirectories: true)
        try "249.31 180.02 90.50 12/4000 5555\n".write(to: proc.appendingPathComponent("loadavg"), atomically: true, encoding: .utf8)
        try Self.meminfo.write(to: proc.appendingPathComponent("meminfo"), atomically: true, encoding: .utf8)
        try Self.corePattern.write(to: proc.appendingPathComponent("sys/kernel/core_pattern"), atomically: true, encoding: .utf8)
        try Self.stat.write(to: proc.appendingPathComponent("stat"), atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: proc) }
        #if os(Linux)
        #expect(HostLoad.read(proc: proc.path)?.availableMB == 35)
        #expect(HostLoad.read(proc: proc.path)?.processors == 4)
        #expect(HostLoad.read(proc: proc.path)?.crashHandler == "/usr/lib/systemd/systemd-coredump")
        #expect(HostLoad.crashHandler(proc: proc.path) == "/usr/lib/systemd/systemd-coredump")
        #expect(HostLoad.read(proc: proc.appendingPathComponent("missing").path) == nil)
        #else
        #expect(HostLoad.read(proc: proc.path) == nil)
        #expect(HostLoad.crashHandler(proc: proc.path) == nil)
        #endif
    }

    @Test func theRunWarningNeedsACrashHandlerAndACrashATimeoutOrARunWithoutAResult() throws {
        let handler = "/usr/lib/systemd/systemd-coredump"
        #expect(HostLoad.crashHandlerWarning(handler: nil, crashes: 10, timeouts: 3, runsWithoutResult: 3) == nil)
        #expect(HostLoad.crashHandlerWarning(handler: handler, crashes: 0, timeouts: 0, runsWithoutResult: 0) == nil)
        let warning = try #require(HostLoad.crashHandlerWarning(handler: handler, crashes: 10, timeouts: 3, runsWithoutResult: 3))
        #expect(warning.kind == "hostCrashHandler")
        #expect(warning.message.hasPrefix("This run had 10 Crash, 3 Timeout and 3 runs without mutants that ended without a result. The kernel hands every process that crashes to /usr/lib/systemd/systemd-coredump"))
        // A Timeout may come from the load: it is not said to stand, and the way to run it again is given
        #expect(warning.message.hasSuffix("run the Timeouts again with --only after turning the handler off."))
        #expect(!warning.message.contains("stand"))
        #expect(HostLoad.crashHandlerWarning(handler: handler, crashes: 0, timeouts: 1, runsWithoutResult: 0)?.message.hasPrefix("This run had 1 Timeout. ") == true)
        let withoutTimeout = try #require(HostLoad.crashHandlerWarning(handler: handler, crashes: 0, timeouts: 0, runsWithoutResult: 1))
        #expect(withoutTimeout.message.hasPrefix("This run had 1 run without mutants that ended without a result. "))
        #expect(!withoutTimeout.message.contains("--only"))
    }

    @Test func theMessageOfADroppedMachineSaysItsState() {
        let machine = HostLoad(load: 249, processors: 4, availableMB: 35, totalMB: 15982, crashHandler: "/usr/share/apport/apport").sentence
        let message = MutantExecutor.droppedMessage(who: "This machine", destination: "swift test", attempts: 3, notPassed: ["run 1: no result after 39 s"],
                                                    logs: ["/w/logs/between-w0-33.log"], screenshot: nil, isSimulator: false, machine: machine)
        #expect(message.contains("Logs: /w/logs/between-w0-33.log. At that moment this machine had a load average of 249.0"))
        #expect(message.contains("/usr/share/apport/apport (kernel.core_pattern)"))
        #expect(message.hasSuffix("What to check: whether the tests pass there when run by hand, and what the logs say about the tests named above."))
        #expect(!MutantExecutor.droppedMessage(who: "This machine", destination: "swift test", attempts: 3, notPassed: [], logs: [], screenshot: nil, isSimulator: false)
            .contains("At that moment"))
    }

    // MARK: A Timeout whose log had a line about a test process that died

    static let crashLine = "error: Process '/w/DerivedData/SwiftPM/x86_64-unknown-linux-gnu/debug/swift-markdownPackageTests.xctest MarkdownTests.BlockDirectiveArgumentParserTests/testSingleLineRange' exited with unexpected signal code 4"

    @Test func theFirstCrashLineIsTakenFromTheLog() {
        let log = "[64/312] Testing MarkdownTests.A/testB\n" + Self.crashLine + "\n[65/312] Testing MarkdownTests.BlockDirectiveArgumentParserTests/testSingleLineRange\n"
            + "error: Process '/w/x.xctest MarkdownTests.C/testD' exited with unexpected signal code 4\n"
        #expect(SwiftPMResults.firstCrashLine(inLog: log) == Self.crashLine)
        #expect(SwiftPMResults.firstCrashLine(inLog: "printed: " + Self.crashLine) == Self.crashLine)
        #expect(SwiftPMResults.firstCrashLine(inLog: "[1/2] Testing A/b\n[2/2] Testing A/c\n") == nil)
        // A test process that ended with an exit code, not from a signal, did not crash
        #expect(SwiftPMResults.firstCrashLine(inLog: "error: Process '/w/x.xctest MarkdownTests.C/testD' exited with code 1\n") == nil)
    }

    static func timedOut(activated: Bool = true, line: String? = crashLine, handler: String? = nil) -> MutantObservation {
        var observation = MutantObservation(key: "k", id: 126, attempt: 1, exitStatus: -1, timedOut: true, summary: nil, activated: activated,
                                            runnerErrorPattern: nil, durationSeconds: 38, timeoutSeconds: 38)
        observation.driver = "swift test"
        observation.crashLineBeforeLimit = line
        observation.crashHandler = handler
        return observation
    }

    @Test func aTimeoutStaysATimeoutAndItsDetailQuotesTheLine() {
        let baseline = BaselineEvidence(testCount: 312, passedTests: 312, skippedTests: 0)
        let result = Judgement.classify(Self.timedOut(handler: "/usr/lib/systemd/systemd-coredump"), baseline: baseline)
        #expect(result.status == .timeout)
        #expect(result.killedBy.isEmpty)
        #expect(result.detail == "exceeded 38s; before the run was stopped, its log had a line like SwiftPM's about a test process that died: \"\(Self.crashLine)\". "
            + "That is not taken as a Crash: the run wrote no result file, and without one such a line cannot be told from one that a test printed. "
            + "The kernel hands a crashing process to /usr/lib/systemd/systemd-coredump (kernel.core_pattern), and the process does not end before that program has read it")
        // Without a crash handler (macOS, or a pattern of a file), the line alone
        #expect(Judgement.classify(Self.timedOut(), baseline: baseline).detail?.hasSuffix("cannot be told from one that a test printed") == true)
        // Without the line, the detail of every Timeout
        #expect(Judgement.classify(Self.timedOut(line: nil), baseline: baseline).detail == "exceeded 38s")
        // Not activated: no verdict, whatever the log had
        let notActivated = Judgement.classify(Self.timedOut(activated: false), baseline: baseline)
        #expect(notActivated.status == .runnerError)
        #expect(notActivated.detail == "timed out before the switch was evaluated as active (exceeded 38s)")
    }
}
