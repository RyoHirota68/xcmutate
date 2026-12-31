import Foundation

/// What the Linux kernel says about the machine, for the messages about runs that gave no result: the load, the
/// memory that is available, and the program that the kernel hands a crashing process to. The files of `/proc` that it
/// reads are the host's also inside a container (a container shares the host's kernel), so a run in the job's
/// container sees what the processes outside it do to the machine. On macOS nothing is read.
struct HostLoad: Equatable {
    /// The load average over the last minute (`/proc/loadavg`).
    var load: Double
    /// The processors of the machine (`cpu<n>` lines of `/proc/stat`): the load average counts the processes of the
    /// whole machine, also in a container whose share of the processors is smaller.
    var processors: Int
    /// `MemAvailable` and `MemTotal` of `/proc/meminfo`, in MB.
    var availableMB: Int
    var totalMB: Int
    /// The program of a `kernel.core_pattern` that starts with `|`: the kernel starts it for every process that
    /// crashes, outside any container, and the process does not end before it has read the core.
    var crashHandler: String?

    /// Reads `/proc` (Linux only; nil elsewhere or when the files cannot be read).
    static func read(proc: String = "/proc") -> HostLoad? {
        #if os(Linux)
        func text(_ path: String) -> String? { try? String(contentsOfFile: proc + "/" + path, encoding: .utf8) }
        guard let loadavg = text("loadavg"), let meminfo = text("meminfo"), let stat = text("stat") else { return nil }
        return parse(loadavg: loadavg, meminfo: meminfo, corePattern: text("sys/kernel/core_pattern"), processors: processors(stat: stat))
        #else
        return nil
        #endif
    }

    /// The program that a crashing process is handed to, read from `/proc/sys/kernel/core_pattern` (Linux only).
    static func crashHandler(proc: String = "/proc") -> String? {
        #if os(Linux)
        return (try? String(contentsOfFile: proc + "/sys/kernel/core_pattern", encoding: .utf8)).flatMap(crashHandler(corePattern:))
        #else
        return nil
        #endif
    }

    /// The `cpu0`, `cpu1`, … lines of `/proc/stat` (the first line, `cpu`, is their sum).
    static func processors(stat: String) -> Int {
        stat.split(separator: "\n").filter { line in
            line.hasPrefix("cpu") && line.dropFirst(3).first.map { $0.isNumber } == true
        }.count
    }

    static func parse(loadavg: String, meminfo: String, corePattern: String?, processors: Int) -> HostLoad? {
        guard let first = loadavg.split(separator: " ").first, let load = Double(first) else { return nil }
        func kilobytes(_ name: String) -> Int? {
            for line in meminfo.split(separator: "\n") where line.hasPrefix(name + ":") {
                return line.dropFirst(name.count + 1).split(separator: " ").first.flatMap { Int($0) }
            }
            return nil
        }
        guard processors > 0, let available = kilobytes("MemAvailable"), let total = kilobytes("MemTotal"), total > 0 else { return nil }
        return HostLoad(load: load, processors: processors, availableMB: available / 1024, totalMB: total / 1024,
                        crashHandler: corePattern.flatMap(crashHandler(corePattern:)))
    }

    /// `|/usr/lib/systemd/systemd-coredump %P %u …` → `/usr/lib/systemd/systemd-coredump`; nil for a pattern of a file
    /// (`core`), which the limit of core files (`ulimit -c`) governs.
    static func crashHandler(corePattern: String) -> String? {
        let pattern = corePattern.trimmingCharacters(in: .whitespacesAndNewlines)
        guard pattern.hasPrefix("|") else { return nil }
        return pattern.dropFirst().split(separator: " ").first.map(String.init)
    }

    /// A load of four runnable processes per processor, or less than a twentieth of the memory available. In the run
    /// of issue 638 the load went to about 250 on 4 processors and the memory available to 35 MB of 16 GB; the same
    /// shard without the crash handlers stayed below a load of 5 and used 1.2 GB.
    var overloaded: Bool {
        load >= Double(4 * processors) || availableMB * 20 < totalMB
    }

    /// One or two sentences for a message: the numbers, and what they can mean when the machine was overloaded.
    var sentence: String {
        var text = String(format: "At that moment this machine had a load average of %.1f over the last minute (%d processors) and %d of %d MB of memory available.",
                          load, processors, availableMB, totalMB)
        if overloaded {
            text += " That is an overloaded machine, on which runs can end without a result whatever the tests do."
            if let crashHandler { text += " " + Self.crashHandlerSentence(crashHandler) }
        }
        return text
    }

    /// What a crash handler of the host does to a run, and how to turn it off on a GitHub runner.
    static func crashHandlerSentence(_ program: String) -> String {
        "The kernel hands every process that crashes to \(program) (kernel.core_pattern), which runs outside any container, and the process does not end before that program has read it; when a mutant crashes many test processes at once (swift test --parallel), these programs can take the machine's memory and hold the run past its time limit. On a GitHub runner, `sudo sysctl -w kernel.core_pattern=core` turns it off (in a job container started with `--privileged`: `echo core > /proc/sys/kernel/core_pattern`), with the limit of core files at 0 (`ulimit -c 0`, or `--ulimit core=0` for a container) so that no core files are written (docs/ci.md, \"Crash handlers of the host\")."
    }

    /// The warning `hostCrashHandler`: a run with `swift test` on Linux in which a mutant crashed or ran out of time,
    /// or a run without mutants ended without a result, on a machine whose kernel hands crashing processes to a
    /// program. Nil otherwise.
    static func crashHandlerWarning(handler: String?, crashes: Int, timeouts: Int, runsWithoutResult: Int) -> RunWarning? {
        guard let handler, crashes + timeouts + runsWithoutResult > 0 else { return nil }
        var what: [String] = []
        if crashes > 0 { what.append("\(crashes) Crash") }
        if timeouts > 0 { what.append("\(timeouts) Timeout") }
        if runsWithoutResult > 0 { what.append("\(runsWithoutResult) \(runsWithoutResult == 1 ? "run" : "runs") without mutants that ended without a result") }
        var message = "This run had \(Judgement.list(what)). " + crashHandlerSentence(handler)
            + " A crashing process held by that program can make a Crash a Timeout and slow every later run, and when the memory runs out, runs without mutants end without a result until the machine is given up (workerDropped)."
        if timeouts > 0 {
            // With one worker a Timeout is not run again (with several it is, alone, at the end): on a machine that these
            // programs overload, it may come from the machine as well as from the mutant
            message += " A Timeout of this run may be a crash held past the limit, or a run that the load of these programs slowed down rather than the mutant: run the Timeouts again with --only after turning the handler off."
        }
        return RunWarning(kind: "hostCrashHandler", message: message)
    }
}
