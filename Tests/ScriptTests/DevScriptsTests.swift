import Foundation
import Testing

/// scripts/heavy-slot.py: the slots for heavy local checks that the sessions on one Mac share.
@Suite struct HeavySlotTests {
    static let script = repositoryRoot.appendingPathComponent("scripts/heavy-slot.py").path

    static func run(_ prefix: URL, _ arguments: [String], slots: Int = 2, maxLoad: String = "1000000",
                    environment: [String: String] = [:]) throws -> (status: Int32, output: String) {
        try #require(runProcess("/usr/bin/python3", [script] + arguments, environment: Self.environment(prefix, slots: slots, maxLoad: maxLoad).merging(environment) { $1 }))
    }

    /// The environment of the script: its slots below `prefix` and a load limit that the Mac's load does not reach.
    /// The config file beside them, not one that the person who runs the tests may have exported.
    static func environment(_ prefix: URL, slots: Int, maxLoad: String = "1000000") -> [String: String] {
        ["XCMUTATE_HEAVY_LOCK": prefix.path, "XCMUTATE_HEAVY_SLOTS": "\(slots)", "XCMUTATE_HEAVY_MAX_LOAD": maxLoad,
         "XCMUTATE_HEAVY_RESERVE": "1", "XCMUTATE_HEAVY_LOG": prefix.path + ".log",
         "XCMUTATE_HEAVY_CONF": prefix.path + ".conf", "XCMUTATE_HEAVY_TEST_LOAD_FILE": ""]
    }

    /// Starts the script without waiting for it; its output goes nowhere.
    static func start(_ prefix: URL, _ arguments: [String], slots: Int, environment extra: [String: String] = [:]) throws
        -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = [script] + arguments
        process.environment = ProcessInfo.processInfo.environment.merging(environment(prefix, slots: slots)) { $1 }
            .merging(extra) { $1 }
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        return process
    }

    /// Waits up to `seconds` for `process` to end; stops it and returns false when it does not.
    static func ends(_ process: Process, within seconds: Double) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while process.isRunning && Date() < deadline {
            usleep(50_000)
        }
        if process.isRunning {
            stop(process)
            return false
        }
        return true
    }

    /// The slots below `prefix` that exist (taken).
    static func taken(_ prefix: URL, slots: Int) -> [String] {
        (1...slots).map { $0 == 1 ? prefix.path : prefix.path + "\($0)" }.filter { FileManager.default.fileExists(atPath: $0) }
    }

    /// A process that runs until it is stopped (`stop`): the owner of a slot. Its output goes nowhere: a process that
    /// kept the test process's output open would keep `swift test` waiting until it ended.
    static func owner() throws -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["600"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        return process
    }

    /// Stops owners and waits for them to end. With SIGKILL: in the Linux jobs of CI, SIGTERM (`terminate()`) did not
    /// stop them, and each test waited until its `sleep` ended (`Process` does not reset the signal actions and mask
    /// that a child takes over from the test process, as `Subprocess` does).
    static func stop(_ processes: Process...) {
        for process in processes {
            kill(process.processIdentifier, SIGKILL)
            process.waitUntilExit()
        }
    }

    /// The PID of a process that has ended.
    static func endedPID() throws -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try process.run()
        process.waitUntilExit()
        return process.processIdentifier
    }

    static func owner(of slot: String) -> String {
        (try? String(contentsOfFile: slot + "/owner", encoding: .utf8)) ?? ""
    }

    @Test func takesTheFirstFreeSlotAndRecordsItsOwner() throws {
        try withTemporaryDirectory { directory in
            let prefix = directory.appendingPathComponent("lock")
            let a = try Self.owner(), b = try Self.owner()
            defer { Self.stop(a, b) }
            let first = try Self.run(prefix, ["acquire", "PR 1 fixture", "--no-wait", "--pid", "\(a.processIdentifier)"])
            #expect(first.status == 0 && first.output == prefix.path + "\n", "\(first.output)")
            let lines = Self.owner(of: prefix.path).split(separator: "\n")
            #expect(lines.first?.hasPrefix("PR 1 fixture ") == true)
            #expect(lines.contains("pid \(a.processIdentifier)"))
            #expect(lines.contains { $0.hasPrefix("since ") })

            let second = try Self.run(prefix, ["acquire", "PR 2", "--no-wait", "--pid", "\(b.processIdentifier)"])
            #expect(second.output == prefix.path + "2\n", "\(second.output)")

            // One slot per caller
            let again = try Self.run(prefix, ["acquire", "PR 1 again", "--no-wait", "--pid", "\(a.processIdentifier)"],
                                     slots: 3)
            #expect(again.status == 1 && again.output.contains("already holds"), "\(again.output)")
            #expect(!FileManager.default.fileExists(atPath: prefix.path + "3"))
        }
    }

    @Test func waitsWhenEverySlotIsTakenOrTheLoadIsHigh() throws {
        try withTemporaryDirectory { directory in
            let prefix = directory.appendingPathComponent("lock")
            let a = try Self.owner(), b = try Self.owner()
            defer { Self.stop(a, b) }
            let high = try Self.run(prefix, ["acquire", "x", "--no-wait", "--pid", "\(a.processIdentifier)"], maxLoad: "-1")
            #expect(high.status == 1 && high.output.contains("load average"), "\(high.output)")
            #expect(!FileManager.default.fileExists(atPath: prefix.path))

            _ = try Self.run(prefix, ["acquire", "a", "--no-wait", "--pid", "\(a.processIdentifier)"], slots: 1)
            let full = try Self.run(prefix, ["acquire", "b", "--no-wait", "--pid", "\(b.processIdentifier)"], slots: 1)
            #expect(full.status == 1 && full.output.contains("all 1 slots are taken"), "\(full.output)")
        }
    }

    /// A slot whose owner ended is free; one taken by a shell loop (no PID) stays taken until its owner removes it.
    @Test func reclaimsTheSlotOfAnOwnerThatEndedButNotOneTakenByHand() throws {
        try withTemporaryDirectory { directory in
            let prefix = directory.appendingPathComponent("lock")
            let byHand = prefix.path
            try FileManager.default.createDirectory(atPath: byHand, withIntermediateDirectories: false)
            try "PR 7 checks Wed Dec 23 10:00:00 JST 2026\n".write(toFile: byHand + "/owner", atomically: true, encoding: .utf8)
            _ = try Self.run(prefix, ["acquire", "crashed", "--no-wait", "--pid", "\(try Self.endedPID())"])
            #expect(Self.owner(of: prefix.path + "2").hasPrefix("crashed "))

            let status = try Self.run(prefix, ["status"])
            #expect(status.output.contains("\(byHand): taken: PR 7 checks"), "\(status.output)")
            #expect(status.output.contains("\(prefix.path)2: free (owner ended): crashed"), "\(status.output)")

            let a = try Self.owner()
            defer { Self.stop(a) }
            let taken = try Self.run(prefix, ["acquire", "next", "--no-wait", "--pid", "\(a.processIdentifier)"])
            #expect(taken.status == 0 && taken.output == prefix.path + "2\n", "\(taken.output)")
            #expect(Self.owner(of: prefix.path + "2").hasPrefix("next "))
            #expect(Self.owner(of: byHand).hasPrefix("PR 7 checks"))
        }
    }

    /// An owner that has ended but was not reaped (a zombie) no longer holds its slot: in a container whose PID 1
    /// reaps nothing, as in the Linux jobs of CI, an owner whose parent ended first stays a zombie for good.
    @Test func aSlotOfAZombieOwnerIsFree() throws {
        try withTemporaryDirectory { directory in
            let prefix = directory.appendingPathComponent("lock")
            let file = directory.appendingPathComponent("zombie")
            // A parent that does not reap its child, which ends at once
            let parent = Process()
            parent.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            parent.arguments = ["-c", "import os, sys, time\npid = os.fork()\nif pid == 0:\n    os._exit(0)\n"
                                + "open(sys.argv[1] + '.tmp', 'w').write(str(pid))\nos.rename(sys.argv[1] + '.tmp', sys.argv[1])\n"
                                + "time.sleep(600)", file.path]
            parent.standardOutput = FileHandle.nullDevice
            parent.standardError = FileHandle.nullDevice
            try parent.run()
            defer { Self.stop(parent) }
            let deadline = Date().addingTimeInterval(30)
            while !FileManager.default.fileExists(atPath: file.path) && Date() < deadline {
                usleep(50_000)
            }
            let zombie = try String(contentsOf: file, encoding: .utf8)
            #expect(kill(try #require(Int32(zombie)), 0) == 0)    // kill(pid, 0) finds it
            _ = try Self.run(prefix, ["acquire", "ended part", "--no-wait", "--pid", zombie], slots: 1)
            #expect(Self.owner(of: prefix.path).hasPrefix("ended part "))
            let status = try Self.run(prefix, ["status"], slots: 1)
            #expect(status.output.contains("\(prefix.path): free (owner ended): ended part"), "\(status.output)")
            let a = try Self.owner()
            defer { Self.stop(a) }
            let taken = try Self.run(prefix, ["acquire", "next", "--no-wait", "--pid", "\(a.processIdentifier)"], slots: 1)
            #expect(taken.status == 0 && taken.output == prefix.path + "\n", "\(taken.output)")
            #expect(Self.owner(of: prefix.path).hasPrefix("next "))
        }
    }

    @Test func releasesOnlyTheCallersSlot() throws {
        try withTemporaryDirectory { directory in
            let prefix = directory.appendingPathComponent("lock")
            let a = try Self.owner(), b = try Self.owner()
            defer { Self.stop(a, b) }
            _ = try Self.run(prefix, ["acquire", "a", "--no-wait", "--pid", "\(a.processIdentifier)"])
            _ = try Self.run(prefix, ["acquire", "b", "--no-wait", "--pid", "\(b.processIdentifier)"])
            let released = try Self.run(prefix, ["release", "--pid", "\(b.processIdentifier)"])
            #expect(released.status == 0 && released.output.contains("released \(prefix.path)2"), "\(released.output)")
            #expect(FileManager.default.fileExists(atPath: prefix.path))
            #expect(!FileManager.default.fileExists(atPath: prefix.path + "2"))
            let none = try Self.run(prefix, ["release", "--pid", "\(b.processIdentifier)"])
            #expect(none.status == 0 && none.output.contains("holds no slot"), "\(none.output)")
            #expect(FileManager.default.fileExists(atPath: prefix.path))
        }
    }

    /// By default the owner is the process that called the script: here a shell that takes, checks and releases.
    @Test func theCallingShellOwnsTheSlot() throws {
        try withTemporaryDirectory { directory in
            let prefix = directory.appendingPathComponent("lock")
            // zsh replaces itself with the last command of -c, even inside braces: release then runs as the shell
            let shell = """
            "$1" acquire "PR 3" --no-wait >/dev/null && sed -n 2p "$2/owner" && echo "shell $$" && { "$1" release }
            """
            guard FileManager.default.isExecutableFile(atPath: "/bin/zsh") else { return }
            let result = try #require(runProcess("/bin/zsh", ["-c", shell, "sh", Self.script, prefix.path], environment: [
                "XCMUTATE_HEAVY_LOCK": prefix.path, "XCMUTATE_HEAVY_MAX_LOAD": "1000000",
                "XCMUTATE_HEAVY_CONF": prefix.path + ".conf",
            ]))
            let lines = result.output.split(separator: "\n")
            #expect(result.status == 0 && lines.count == 3, "\(result.output)")
            #expect(lines.count == 3 && lines[0] == "pid " + lines[1].dropFirst("shell ".count), "\(result.output)")
            #expect(lines.last?.hasPrefix("released ") == true)
            #expect(!FileManager.default.fileExists(atPath: prefix.path))
        }
    }

    /// Slots beyond the number in use (from a time when more were allowed) are listed until their owners remove them.
    @Test func statusListsSlotsBeyondTheNumberInUse() throws {
        try withTemporaryDirectory { directory in
            let prefix = directory.appendingPathComponent("lock")
            try FileManager.default.createDirectory(atPath: prefix.path + "6", withIntermediateDirectories: false)
            let status = try Self.run(prefix, ["status"])
            #expect(status.output.contains("2 slots"))
            #expect(status.output.contains("\(prefix.path): free"))
            #expect(status.output.contains("\(prefix.path)2: free"))
            #expect(status.output.contains("\(prefix.path)6: taken"), "\(status.output)")
            #expect(!status.output.contains("\(prefix.path)3"))
        }
    }

    /// With four slots, background owners take three; the fourth is left to a foreground check, and a background job
    /// that waits goes on when a background owner releases its slot.
    @Test func keepsTheLastSlotFromBackgroundOwners() throws {
        try withTemporaryDirectory { directory in
            let prefix = directory.appendingPathComponent("lock")
            let a = try Self.owner(), b = try Self.owner(), c = try Self.owner(), d = try Self.owner(), e = try Self.owner()
            defer { Self.stop(a, b, c, d, e) }
            for process in [a, b, c] {
                let taken = try Self.run(prefix, ["acquire", "part", "--class", "background", "--no-wait",
                                                  "--pid", "\(process.processIdentifier)"], slots: 4)
                #expect(taken.status == 0, "\(taken.output)")
            }
            let fourth = try Self.run(prefix, ["acquire", "part 4", "--class", "background", "--no-wait",
                                               "--pid", "\(d.processIdentifier)"], slots: 4)
            #expect(fourth.status == 1 && fourth.output.contains("background checks hold 3 of the 4 slots"), "\(fourth.output)")
            let pullRequest = try Self.run(prefix, ["acquire", "PR 5", "--no-wait", "--pid", "\(e.processIdentifier)"], slots: 4)
            #expect(pullRequest.status == 0 && pullRequest.output == prefix.path + "4\n", "\(pullRequest.output)")
            let status = try Self.run(prefix, ["status"], slots: 4)
            #expect(status.output.contains("at most 3 for background checks"), "\(status.output)")
            // Minutes since each slot was taken: 0 on an idle Mac, more when a loaded one ran the calls above slowly; a
            // single digit, as an age not taken from `since` (from 1970, say) would have many
            #expect(status.output.contains(/background, \d min/) && status.output.contains(/foreground, \d min/), "\(status.output)")

            // A foreground slot opening does not let a background job in; a background one does
            let waiter = try Self.start(prefix, ["acquire", "part 4", "--class", "background", "--interval", "0.1",
                                                 "--pid", "\(d.processIdentifier)"], slots: 4)
            _ = try Self.run(prefix, ["release", "--pid", "\(e.processIdentifier)"], slots: 4)
            usleep(600_000)
            #expect(waiter.isRunning)
            _ = try Self.run(prefix, ["release", "--pid", "\(b.processIdentifier)"], slots: 4)
            #expect(Self.ends(waiter, within: 30) && waiter.terminationStatus == 0)
            #expect(Self.owner(of: prefix.path + "2").contains("pid \(d.processIdentifier)\n"))
            #expect(Self.taken(prefix, slots: 4) == [prefix.path, prefix.path + "2", prefix.path + "3"])

            // XCMUTATE_HEAVY_RESERVE=0 turns the reservation off
            let off = try Self.run(prefix, ["acquire", "part 5", "--class", "background", "--no-wait",
                                            "--pid", "\(e.processIdentifier)"], slots: 4, environment: ["XCMUTATE_HEAVY_RESERVE": "0"])
            #expect(off.status == 0 && off.output == prefix.path + "4\n", "\(off.output)")
        }
    }

    /// A short waiter is served before the others that asked earlier, which keep their order among themselves, and a
    /// caller that is not short does not pass a short waiter.
    @Test func shortRerunsAreServedFirst() throws {
        try withTemporaryDirectory { directory in
            let prefix = directory.appendingPathComponent("lock")
            let owners = try (0..<6).map { _ in try Self.owner() }
            defer { owners.forEach { Self.stop($0) } }
            for index in 0..<2 {
                let taken = try Self.run(prefix, ["acquire", "PR \(index)", "--no-wait", "--pid", "\(owners[index].processIdentifier)"])
                #expect(taken.status == 0, "\(taken.output)")
            }
            func wait(_ index: Int, _ kind: String) throws -> Process {
                try Self.start(prefix, ["acquire", "\(kind) \(index)", "--class", kind, "--interval", "0.1",
                                        "--pid", "\(owners[index].processIdentifier)"], slots: 2)
            }
            let first = try wait(2, "foreground")
            defer { Self.stop(first) }
            #expect(Self.eventually(within: 30) { Self.tickets(prefix).count == 1 })
            let second = try wait(3, "foreground")
            defer { Self.stop(second) }
            #expect(Self.eventually(within: 30) { Self.tickets(prefix).count == 2 })
            let short = try wait(4, "short")
            defer { Self.stop(short) }
            #expect(Self.eventually(within: 30) { Self.tickets(prefix).count == 3 })
            let status = try Self.run(prefix, ["status"])
            #expect(status.output.contains("queue: 3 waiting, short reruns first"), "\(status.output)")
            // A free slot goes to the short waiter, and one caller with --no-wait does not pass it
            _ = try Self.run(prefix, ["release", "--pid", "\(owners[0].processIdentifier)"])
            #expect(Self.ends(short, within: 30) && short.terminationStatus == 0)
            #expect(first.isRunning && second.isRunning)
            _ = try Self.run(prefix, ["release", "--pid", "\(owners[1].processIdentifier)"])
            #expect(Self.ends(first, within: 30) && first.terminationStatus == 0)
            #expect(second.isRunning)
            // A foreground caller does not pass a short waiter that came after it
            let late = try wait(5, "short")
            defer { Self.stop(late) }
            #expect(Self.eventually(within: 30) { Self.tickets(prefix).count == 2 })
            _ = try Self.run(prefix, ["release", "--pid", "\(owners[4].processIdentifier)"])
            #expect(Self.ends(late, within: 30) && late.terminationStatus == 0, "\((try? String(contentsOfFile: prefix.path + ".log", encoding: .utf8)) ?? "")")
            #expect(second.isRunning)
        }
    }

    /// With the short lane, the owners that are not short leave its slot free, the background limit is counted from what
    /// they may hold, a short rerun takes the lane even behind a waiter that the lane keeps out, and a short owner that
    /// holds its slot too long is logged.
    @Test func theShortLaneKeepsASlotForShortReruns() throws {
        try withTemporaryDirectory { directory in
            let prefix = directory.appendingPathComponent("lock")
            let lane = ["XCMUTATE_HEAVY_SHORT_LANE": "1"]
            let owners = try (0..<7).map { _ in try Self.owner() }
            defer { owners.forEach { Self.stop($0) } }
            func take(_ index: Int, _ kind: String) throws -> (status: Int32, output: String) {
                try Self.run(prefix, ["acquire", "\(kind) \(index)", "--class", kind, "--no-wait",
                                      "--pid", "\(owners[index].processIdentifier)"], slots: 4, environment: lane)
            }
            // Of 4 slots, 3 for checks that are not short, and of those 2 for background ones (the reservation)
            #expect(try take(0, "background").status == 0)
            #expect(try take(1, "background").status == 0)
            let third = try take(2, "background")
            #expect(third.status == 1 && third.output.contains("background checks hold 2 of the 3 slots"), "\(third.output)")
            #expect(try take(2, "foreground").output == prefix.path + "3\n")
            let kept = try take(3, "foreground")
            #expect(kept.status == 1 && kept.output.contains("the other 1 is kept for short reruns"), "\(kept.output)")
            let status = try Self.run(prefix, ["status"], slots: 4, environment: lane)
            #expect(status.output.contains("4 slots, 1 kept for short reruns, at most 2 for background checks"), "\(status.output)")

            // A foreground waiter that the lane keeps out holds nothing: a short rerun after it takes the lane
            let waiter = try Self.start(prefix, ["acquire", "foreground 3", "--interval", "0.1",
                                                 "--pid", "\(owners[3].processIdentifier)"], slots: 4, environment: lane)
            defer { if waiter.isRunning { waiter.terminate() } }
            usleep(500_000)
            #expect(try take(4, "short").output == prefix.path + "4\n")
            let full = try take(5, "short")
            #expect(full.status == 1 && full.output.contains("all 4 slots are taken"), "\(full.output)")
            // The waiter goes on when a slot that is not the lane's opens, and a short rerun may take any free slot
            _ = try Self.run(prefix, ["release", "--pid", "\(owners[2].processIdentifier)"], slots: 4, environment: lane)
            #expect(Self.ends(waiter, within: 30) && waiter.terminationStatus == 0)
            _ = try Self.run(prefix, ["release", "--pid", "\(owners[0].processIdentifier)"], slots: 4, environment: lane)
            #expect(try take(5, "short").output == prefix.path + "\n")

            // A short owner that holds its slot longer than XCMUTATE_HEAVY_SHORT_MINUTES (here 0.6 seconds) is marked
            // and logged
            let brief = lane.merging(["XCMUTATE_HEAVY_SHORT_MINUTES": "0.01"]) { $1 }
            usleep(1_200_000)
            let late = try Self.run(prefix, ["status"], slots: 4, environment: brief)
            #expect(late.output.contains("short, over the 0.01 minutes of a short rerun"), "\(late.output)")
            let released = try Self.run(prefix, ["release", "--pid", "\(owners[4].processIdentifier)"], slots: 4, environment: brief)
            // In whole minutes: 0 on an idle Mac, more on a loaded one that runs the steps above slowly
            let heldFor = released.output.components(separatedBy: "held \(prefix.path)4 for ").dropFirst().first ?? ""
            #expect(heldFor.contains(/^\d+ minutes, longer than the 0.01/), "\(released.output)")
            let summary = try Self.run(prefix, ["summary"], slots: 4, environment: lane)
            #expect(summary.output.contains("short: 3 requests, 2 acquired"), "\(summary.output)")
            #expect(summary.output.contains("1 held the slot longer than a short rerun may"), "\(summary.output)")
            // The refused caller, and the waiter, which on a loaded Mac may look first only once every slot is taken, or
            // once a slot is free again
            #expect(summary.output.contains(/waited or refused because of: (slots 1, )?lane [12]\n/), "\(summary.output)")

            // A short owner that ended is not marked, and its reclaimed slot is not logged as an overrun: when it ended
            // is not known
            let ended = try Self.owner()
            try FileManager.default.createDirectory(atPath: prefix.path + "4", withIntermediateDirectories: false)
            try "short 9 2026-12-25 01:00:00 JST\npid \(ended.processIdentifier)\nsince \(Int(Date().timeIntervalSince1970) - 3600)\nclass short\nrequest r9\n"
                .write(toFile: prefix.path + "4/owner", atomically: true, encoding: .utf8)
            Self.stop(ended)
            let gone = try Self.run(prefix, ["status"], slots: 4, environment: lane)
            #expect(gone.output.contains("free (owner ended)") && !gone.output.contains("over the"), "\(gone.output)")
            #expect(try take(6, "short").output == prefix.path + "4\n")
            #expect(try String(contentsOfFile: prefix.path + ".log", encoding: .utf8).components(separatedBy: "\"overrun\"").count == 2)
        }
    }

    /// A short owner of a slot beyond the caller's number (taken by a caller with more slots) does not count against
    /// the slots up to that number: the lane stays free for short reruns.
    @Test func aShortOwnerBeyondTheSlotsDoesNotOpenTheLane() throws {
        try withTemporaryDirectory { directory in
            let prefix = directory.appendingPathComponent("lock")
            let lane = ["XCMUTATE_HEAVY_SHORT_LANE": "1"]
            let owners = try (0..<5).map { _ in try Self.owner() }
            defer { owners.forEach { Self.stop($0) } }
            for index in 0..<3 {
                #expect(try Self.run(prefix, ["acquire", "PR \(index)", "--no-wait", "--pid", "\(owners[index].processIdentifier)"],
                                     slots: 4, environment: lane).status == 0)
            }
            try FileManager.default.createDirectory(atPath: prefix.path + "5", withIntermediateDirectories: false)
            try "short beyond 2026-12-25 01:00:00 JST\npid \(owners[3].processIdentifier)\nsince \(Int(Date().timeIntervalSince1970))\nclass short\nrequest r5\n"
                .write(toFile: prefix.path + "5/owner", atomically: true, encoding: .utf8)
            let kept = try Self.run(prefix, ["acquire", "PR 4", "--no-wait", "--pid", "\(owners[4].processIdentifier)"], slots: 4, environment: lane)
            #expect(kept.status == 1 && kept.output.contains("kept for short reruns"), "\(kept.output)")
        }
    }

    /// Short owners and short waiters ahead count only over the slots of each one judged (the rule of `queued_refusal`,
    /// as `acquire` applies it).
    @Test func shortSlotsAreCountedOverTheSlotsOfEachWaiter() throws {
        let code = """
        import importlib.machinery, importlib.util, sys
        loader = importlib.machinery.SourceFileLoader("heavy", sys.argv[1])
        spec = importlib.util.spec_from_loader("heavy", loader)
        heavy = importlib.util.module_from_spec(spec)
        loader.exec_module(heavy)
        inf = float("inf")
        # Foreground owners of slots 1 and 2, a short owner of slot 4. A foreground waiter ahead with 3 slots: of
        # those, 2 hold owners that are not short, all its lane leaves it, so it takes nothing and the caller (4
        # slots) may take slot 3
        print(heavy.queued_refusal(heavy.FOREGROUND, {1, 2, 4}, 0, [(heavy.FOREGROUND, 3, 1, inf)], 4, 1, 0, low=3,
                                   short={4}, lane=1)[0])
        # A short waiter ahead with 5 slots takes slot 5, beyond the caller's: the caller's slot 3 stays free for it
        print(heavy.queued_refusal(heavy.FOREGROUND, {1, 2}, 0, [(heavy.SHORT, 5, 1, inf)], 4, 1, 0, low=4,
                                   short=set(), lane=1))
        # Each waiter with its own lane: one with a lane of 1 leaves slot 4, which a caller without a lane takes, and
        # one without a lane takes it before a caller with a lane
        print(heavy.queued_refusal(heavy.FOREGROUND, {1, 2, 3}, 0, [(heavy.FOREGROUND, 4, 1, inf, False, 1)], 4, 1, 0,
                                   short=set(), lane=0)[0],
              heavy.queued_refusal(heavy.FOREGROUND, {1, 2}, 0, [(heavy.FOREGROUND, 4, 1, inf, False, 0)], 4, 1, 0,
                                   short=set(), lane=1)[0])
        # The lane takes no slot that the reservation keeps: of 2 slots with a background owner, a pull request still
        # gets the second, which a second background job does not
        print(heavy.refusal(heavy.FOREGROUND, 1, 1, 2, 1, 0, 1), heavy.refusal(heavy.BACKGROUND, 1, 1, 2, 1, 0, 1))
        """
        let result = try #require(runProcess("/usr/bin/python3", ["-I", "-c", code, Self.script]))
        #expect(result.output == "None\n(None, {1, 2, 5})\nNone queue\nNone reserved\n", "\(result.output)")
    }

    /// Callers that try at the same moment never hold more than the slots, nor background owners more than their share.
    @Test func simultaneousAttemptsKeepTheLimits() throws {
        try withTemporaryDirectory { directory in
            let prefix = directory.appendingPathComponent("lock")
            let owners = try (0..<10).map { _ in try Self.owner() }
            defer { owners.forEach { Self.stop($0) } }
            let background = try owners[0..<6].map {
                try Self.start(prefix, ["acquire", "part", "--class", "background", "--no-wait", "--pid", "\($0.processIdentifier)"], slots: 4)
            }
            #expect(background.allSatisfy { Self.ends($0, within: 60) })
            #expect(background.filter { $0.terminationStatus == 0 }.count == 3)
            let foreground = try owners[6...].map {
                try Self.start(prefix, ["acquire", "PR", "--no-wait", "--pid", "\($0.processIdentifier)"], slots: 4)
            }
            #expect(foreground.allSatisfy { Self.ends($0, within: 60) })
            #expect(foreground.filter { $0.terminationStatus == 0 }.count == 1)
            #expect(Self.taken(prefix, slots: 4).count == 4)
        }
    }

    /// A background owner that ended holds nothing; slots taken by hand or by an earlier version (no class) are taken
    /// and count as foreground, so they do not use up the background owners' share.
    @Test func countsDeadAndLegacyOwnersAsTheyAre() throws {
        try withTemporaryDirectory { directory in
            let prefix = directory.appendingPathComponent("lock")
            let a = try Self.owner(), x = try Self.owner(), y = try Self.owner(), z = try Self.owner()
            defer { Self.stop(a, x, y, z) }
            let reserveTwo = ["XCMUTATE_HEAVY_RESERVE": "2"]    // of 4 slots, at most 2 for background owners
            _ = try Self.run(prefix, ["acquire", "crashed part", "--class", "background", "--no-wait",
                                      "--pid", "\(try Self.endedPID())"], slots: 4, environment: reserveTwo)
            try FileManager.default.createDirectory(atPath: prefix.path + "2", withIntermediateDirectories: false)
            try "PR 7 by hand Wed Dec 23 10:00:00 JST 2026\n".write(toFile: prefix.path + "2/owner", atomically: true, encoding: .utf8)
            try FileManager.default.createDirectory(atPath: prefix.path + "3", withIntermediateDirectories: false)
            let since = Int(Date().timeIntervalSince1970)
            try "PR 8 2026-12-23 10:00:00 JST\npid \(a.processIdentifier)\nsince \(since)\n"
                .write(toFile: prefix.path + "3/owner", atomically: true, encoding: .utf8)

            let status = try Self.run(prefix, ["status"], slots: 4, environment: reserveTwo)
            #expect(status.output.contains("no class: counts as foreground"), "\(status.output)")
            let first = try Self.run(prefix, ["acquire", "part 1", "--class", "background", "--no-wait",
                                              "--pid", "\(x.processIdentifier)"], slots: 4, environment: reserveTwo)
            #expect(first.status == 0 && first.output == prefix.path + "\n", "\(first.output)")
            let second = try Self.run(prefix, ["acquire", "part 2", "--class", "background", "--no-wait",
                                               "--pid", "\(y.processIdentifier)"], slots: 4, environment: reserveTwo)
            #expect(second.status == 0 && second.output == prefix.path + "4\n", "\(second.output)")
            let full = try Self.run(prefix, ["acquire", "PR 9", "--no-wait", "--pid", "\(z.processIdentifier)"],
                                    slots: 4, environment: reserveTwo)
            #expect(full.status == 1 && full.output.contains("all 4 slots are taken"), "\(full.output)")
            #expect(Self.owner(of: prefix.path + "2").hasPrefix("PR 7 by hand"))
            #expect(Self.owner(of: prefix.path + "3").hasPrefix("PR 8"))

            let summary = try Self.run(prefix, ["summary"], slots: 4)
            #expect(summary.output.contains("background: 3 requests, 3 acquired"), "\(summary.output)")
            #expect(summary.output.contains("unknown for 3"), "\(summary.output)")
        }
    }

    @Test func aHighLoadOrOneSlotTreatsBothClassesAlike() throws {
        try withTemporaryDirectory { directory in
            let prefix = directory.appendingPathComponent("lock")
            let a = try Self.owner(), b = try Self.owner()
            defer { Self.stop(a, b) }
            for kind in ["foreground", "background"] {
                let high = try Self.run(prefix, ["acquire", "x", "--class", kind, "--no-wait", "--pid", "\(a.processIdentifier)"],
                                        maxLoad: "60", environment: ["XCMUTATE_HEAVY_TEST_LOAD": "100"])
                #expect(high.status == 1 && high.output.contains("the load average is 100, above 60"), "\(high.output)")
            }
            let low = try Self.run(prefix, ["acquire", "x", "--class", "background", "--no-wait", "--pid", "\(a.processIdentifier)"],
                                   slots: 1, maxLoad: "60", environment: ["XCMUTATE_HEAVY_TEST_LOAD": "59"])
            #expect(low.status == 0 && low.output == prefix.path + "\n", "\(low.output)")
            let second = try Self.run(prefix, ["acquire", "y", "--no-wait", "--pid", "\(b.processIdentifier)"], slots: 1)
            #expect(second.status == 1 && second.output.contains("all 1 slots are taken"), "\(second.output)")

            // Only the owner releases: another PID frees nothing
            let wrong = try Self.run(prefix, ["release", "--pid", "\(b.processIdentifier)"], slots: 1)
            #expect(wrong.output.contains("holds no slot") && FileManager.default.fileExists(atPath: prefix.path), "\(wrong.output)")
            _ = try Self.run(prefix, ["release", "--pid", "\(a.processIdentifier)"], slots: 1)
            let foreground = try Self.run(prefix, ["acquire", "y", "--no-wait", "--pid", "\(b.processIdentifier)"], slots: 1)
            #expect(foreground.status == 0, "\(foreground.output)")
        }
    }

    /// Writes a ticket of a waiter into the queue, as `acquire` does: `number` orders it, `pid` is the waiting process.
    static func ticket(_ prefix: URL, number: Int, pid: Int32, kind: String = "foreground", label: String,
                       limits: String? = nil) throws {
        let queue = prefix.path + ".queue"
        try FileManager.default.createDirectory(atPath: queue, withIntermediateDirectories: true)
        let name = String(repeating: "0", count: 20 - String(number).count) + "\(number)-t\(number)"
        try ("\(label) 2026-12-25 01:00:00 JST\npid \(pid)\nsince \(Int(Date().timeIntervalSince1970))\nclass \(kind)\nrequest t\(number)\n"
            + (limits.map { "limits \($0)\n" } ?? "")).write(toFile: queue + "/" + name, atomically: true, encoding: .utf8)
    }

    static func tickets(_ prefix: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: prefix.path + ".queue")) ?? []).filter { $0.first?.isNumber == true && !$0.hasSuffix(".new") }.sorted()
    }

    /// Waits up to `seconds` for `condition`.
    static func eventually(within seconds: Double, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition() && Date() < deadline {
            usleep(20_000)
        }
        return condition()
    }

    /// Waiters that arrive one after another get the slot in that order, even when a later one looks more often.
    @Test func servesWaitersInTheOrderTheyArrived() throws {
        try withTemporaryDirectory { directory in
            let prefix = directory.appendingPathComponent("lock")
            let holder = try Self.owner()
            let owners = try (0..<3).map { _ in try Self.owner() }
            defer { Self.stop(holder); owners.forEach { Self.stop($0) } }
            _ = try Self.run(prefix, ["acquire", "holder", "--no-wait", "--pid", "\(holder.processIdentifier)"], slots: 1)
            var waiters: [Process] = []
            defer { waiters.filter(\.isRunning).forEach { Self.stop($0) } }
            // The first looks least often: polling alone would serve it last
            for (index, interval) in ["1", "0.05", "0.05"].enumerated() {
                waiters.append(try Self.start(prefix, ["acquire", "waiter \(index)", "--interval", interval,
                                                       "--pid", "\(owners[index].processIdentifier)"], slots: 1))
                #expect(Self.eventually(within: 30) { Self.tickets(prefix).count == index + 1 })
            }
            let status = try Self.run(prefix, ["status"], slots: 1)
            #expect(status.output.contains("queue: 3 waiting"), "\(status.output)")
            #expect(status.output.contains("1. waiter 0 ") && status.output.contains("3. waiter 2 "), "\(status.output)")
            #expect(status.output.contains(/foreground, \d min\)/), "\(status.output)")

            var releasing = holder
            for (index, waiter) in waiters.enumerated() {
                _ = try Self.run(prefix, ["release", "--pid", "\(releasing.processIdentifier)"], slots: 1)
                #expect(Self.ends(waiter, within: 30) && waiter.terminationStatus == 0, "waiter \(index)")
                #expect(Self.owner(of: prefix.path).contains("pid \(owners[index].processIdentifier)\n"), "waiter \(index)")
                let later = waiters[(index + 1)...].filter { $0.isRunning }.count
                #expect(later == waiters.count - index - 1, "after waiter \(index)")
                #expect(Self.tickets(prefix).count == waiters.count - index - 1)
                releasing = owners[index]
            }
            // The log records the slot going to them in the same order. Whether a later waiter was refused for the
            // queue in between depends on when each one looked, so the refusal is checked where a ticket stands still
            // (olderLiveTicketsGoFirstAndDeadOnesAreDropped)
            let events = try Self.events(prefix)
            let labels = Dictionary(events.filter { $0["event"] as? String == "request" }.compactMap { event in
                (event["id"] as? String).map { ($0, event["label"] as? String ?? "") }
            }) { first, _ in first }
            let acquired = events.filter { $0["event"] as? String == "acquire" }.map { labels[$0["id"] as? String ?? ""] }
            #expect(acquired == ["holder", "waiter 0", "waiter 1", "waiter 2"], "\(events)")
        }
    }

    /// The events of the log, in the order they were written.
    static func events(_ prefix: URL) throws -> [[String: Any]] {
        try String(contentsOfFile: prefix.path + ".log", encoding: .utf8).split(separator: "\n").map {
            try #require(JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any])
        }
    }

    /// A free slot goes to a waiter that asked earlier, also when a caller with --no-wait comes; a ticket whose waiter
    /// ended is dropped, and a background ticket that the reservation holds back does not hold up a foreground check.
    @Test func olderLiveTicketsGoFirstAndDeadOnesAreDropped() throws {
        try withTemporaryDirectory { directory in
            let prefix = directory.appendingPathComponent("lock")
            let waiter = try Self.owner(), a = try Self.owner(), b = try Self.owner()
            defer { Self.stop(waiter, a, b) }
            try Self.ticket(prefix, number: 1, pid: waiter.processIdentifier, label: "PR 344 checks")
            let refused = try Self.run(prefix, ["acquire", "PR 350", "--no-wait", "--pid", "\(a.processIdentifier)"], slots: 1)
            #expect(refused.status == 1 && refused.output.contains("asked earlier"), "\(refused.output)")
            #expect(!FileManager.default.fileExists(atPath: prefix.path))
            let busy = try Self.events(prefix).filter { $0["event"] as? String == "busy" }
            #expect(busy.map { $0["reason"] as? String } == ["queue"], "\(busy)")
            let status = try Self.run(prefix, ["status"], slots: 1)
            let first = status.output.split(separator: "\n").first { $0.contains("1. PR 344 checks") } ?? ""
            #expect(first.contains("1. PR 344 checks 2026-12-25 01:00:00 JST (pid \(waiter.processIdentifier), foreground, ")
                    && first.contains(/, \d min\)$/), "\(status.output)")

            // The waiter ended: its ticket is dropped and the slot is taken
            Self.stop(waiter)
            let ended = try Self.run(prefix, ["status"], slots: 1)
            #expect(ended.output.contains("ended: dropped by the next caller"), "\(ended.output)")
            let taken = try Self.run(prefix, ["acquire", "PR 350", "--no-wait", "--pid", "\(a.processIdentifier)"], slots: 1)
            #expect(taken.status == 0 && taken.output == prefix.path + "\n", "\(taken.output)")
            #expect(Self.tickets(prefix).isEmpty)
            _ = try Self.run(prefix, ["release", "--pid", "\(a.processIdentifier)"], slots: 1)

            #if os(macOS)    // ps tells a stopped process; the containers of the Linux jobs may have no ps
            // A stopped waiter (Ctrl-Z) is passed over but keeps its place; when it goes on, it goes first again
            let stopped = try Self.owner()
            defer { kill(stopped.processIdentifier, SIGCONT); Self.stop(stopped) }
            try Self.ticket(prefix, number: 2, pid: stopped.processIdentifier, label: "stopped")
            kill(stopped.processIdentifier, SIGSTOP)
            let paused = try Self.run(prefix, ["status"], slots: 1)
            #expect(paused.output.contains("stopped or unreadable: passed over"), "\(paused.output)")
            let passed = try Self.run(prefix, ["acquire", "PR 350", "--no-wait", "--pid", "\(a.processIdentifier)"], slots: 1)
            #expect(passed.status == 0 && Self.tickets(prefix).count == 1, "\(passed.output)")
            _ = try Self.run(prefix, ["release", "--pid", "\(a.processIdentifier)"], slots: 1)
            kill(stopped.processIdentifier, SIGCONT)
            let behind = try Self.run(prefix, ["acquire", "PR 350", "--no-wait", "--pid", "\(a.processIdentifier)"], slots: 1)
            #expect(behind.status == 1 && behind.output.contains("asked earlier"), "\(behind.output)")
            try FileManager.default.removeItem(atPath: prefix.path + ".queue/" + Self.tickets(prefix)[0])
            #endif

            // A ticket whose PID now belongs to another process (its start time differs) is dropped
            #if os(macOS)
            let reused = try Self.owner()
            defer { Self.stop(reused) }
            try Self.ticket(prefix, number: 3, pid: reused.processIdentifier, label: "killed", limits: "1 1 1000000\nstarted Mon Jan 1 00:00:00 2001")
            let afterReuse = try Self.run(prefix, ["acquire", "PR 350", "--no-wait", "--pid", "\(a.processIdentifier)"], slots: 1)
            #expect(afterReuse.status == 0 && Self.tickets(prefix).isEmpty, "\(afterReuse.output)")
            _ = try Self.run(prefix, ["release", "--pid", "\(a.processIdentifier)"], slots: 1)
            #endif

            // A ticket whose PID now runs another command than the one in the ticket is dropped
            let other = try Self.owner()    // sleep
            defer { Self.stop(other) }
            try Self.ticket(prefix, number: 4, pid: other.processIdentifier, label: "not a waiter",
                            limits: "1 1 1000000\ncommand /usr/bin/python3 scripts/heavy-slot.py acquire x")
            let afterOther = try Self.run(prefix, ["acquire", "PR 350", "--no-wait", "--pid", "\(a.processIdentifier)"], slots: 1)
            #expect(afterOther.status == 0 && Self.tickets(prefix).isEmpty, "\(afterOther.output)")
            _ = try Self.run(prefix, ["release", "--pid", "\(a.processIdentifier)"], slots: 1)

            // Of two slots, a background owner holds one; a background ticket ahead may not take the other
            let part = try Self.owner()
            defer { Self.stop(part) }
            _ = try Self.run(prefix, ["acquire", "part 1", "--class", "background", "--no-wait",
                                      "--pid", "\(a.processIdentifier)"], slots: 2)
            try Self.ticket(prefix, number: 5, pid: part.processIdentifier, kind: "background", label: "part 2")
            let pullRequest = try Self.run(prefix, ["acquire", "PR 351", "--no-wait", "--pid", "\(b.processIdentifier)"], slots: 2)
            #expect(pullRequest.status == 0 && pullRequest.output == prefix.path + "2\n", "\(pullRequest.output)")
        }
    }

    /// A waiter ahead takes nothing while its own load limit keeps it out, and goes first when the load allows it.
    @Test func aWaiterAheadThatItsOwnLoadLimitKeepsOutTakesNothing() throws {
        try withTemporaryDirectory { directory in
            let prefix = directory.appendingPathComponent("lock")
            let waiter = try Self.owner(), a = try Self.owner()
            defer { Self.stop(waiter, a) }
            try Self.ticket(prefix, number: 1, pid: waiter.processIdentifier, label: "low limit", limits: "1 1 10")
            let busy = try Self.run(prefix, ["acquire", "PR 1", "--no-wait", "--pid", "\(a.processIdentifier)"], slots: 1,
                                    maxLoad: "60", environment: ["XCMUTATE_HEAVY_TEST_LOAD": "5"])
            #expect(busy.status == 1 && busy.output.contains("asked earlier"), "\(busy.output)")
            let taken = try Self.run(prefix, ["acquire", "PR 1", "--no-wait", "--pid", "\(a.processIdentifier)"], slots: 1,
                                     maxLoad: "60", environment: ["XCMUTATE_HEAVY_TEST_LOAD": "30"])
            #expect(taken.status == 0 && taken.output == prefix.path + "\n", "\(taken.output)")
            #expect(Self.tickets(prefix).count == 1)
        }
    }

    /// A waiter ahead with fewer slots of its own keeps the first slot; a caller with more takes another one.
    @Test func leavesTheSlotsOfAWaiterAheadWithFewerSlots() throws {
        try withTemporaryDirectory { directory in
            let prefix = directory.appendingPathComponent("lock")
            let waiter = try Self.owner(), a = try Self.owner(), c = try Self.owner(), d = try Self.owner()
            defer { Self.stop(waiter, a, c, d) }
            for process in [c, d] {
                _ = try Self.run(prefix, ["acquire", "x", "--no-wait", "--pid", "\(process.processIdentifier)"], slots: 2)
            }
            _ = try Self.run(prefix, ["release", "--pid", "\(c.processIdentifier)"], slots: 2)    // slot 2 taken, the rest free
            try Self.ticket(prefix, number: 1, pid: waiter.processIdentifier, label: "one slot", limits: "1 1 1000000")
            let taken = try Self.run(prefix, ["acquire", "PR 2", "--no-wait", "--pid", "\(a.processIdentifier)"], slots: 4)
            #expect(taken.status == 0 && taken.output == prefix.path + "3\n", "\(taken.output)")
            #expect(!FileManager.default.fileExists(atPath: prefix.path))
        }
    }

    /// A waiter ahead with more slots leaves the first ones to a caller that may use only those.
    @Test func aWaiterAheadWithMoreSlotsLeavesTheFirstOnes() throws {
        try withTemporaryDirectory { directory in
            let prefix = directory.appendingPathComponent("lock")
            let waiter = try Self.owner(), a = try Self.owner(), b = try Self.owner()
            defer { Self.stop(waiter, a, b) }
            _ = try Self.run(prefix, ["acquire", "x", "--no-wait", "--pid", "\(a.processIdentifier)"], slots: 2)
            try Self.ticket(prefix, number: 1, pid: waiter.processIdentifier, label: "four slots", limits: "4 1 1000000")
            let taken = try Self.run(prefix, ["acquire", "PR 3", "--no-wait", "--pid", "\(b.processIdentifier)"], slots: 2)
            #expect(taken.status == 0 && taken.output == prefix.path + "2\n", "\(taken.output)")
        }
    }

    /// Writes the config file of the limits that follow the load (min, max, low, high), whole, as the docs ask.
    static func configure(_ prefix: URL, _ text: String) throws {
        try text.write(toFile: prefix.path + ".conf", atomically: true, encoding: .utf8)
    }

    /// With the config file, the number of slots follows the 5-minute load: max below `low`, min at or above it. A
    /// lower limit takes no slot away; slots beyond it still count until they are released.
    @Test func theConfigFileSetsTheLimitFromTheLoad() throws {
        try withTemporaryDirectory { directory in
            let prefix = directory.appendingPathComponent("lock")
            try Self.configure(prefix, "# limits\nmin 1\nmax 3\nlow 20   # 5-minute load\nhigh=60\n")
            let owners = try (0..<4).map { _ in try Self.owner() }
            defer { owners.forEach { Self.stop($0) } }
            func acquire(_ index: Int, load: String) throws -> (status: Int32, output: String) {
                try Self.run(prefix, ["acquire", "PR \(index)", "--no-wait", "--pid", "\(owners[index].processIdentifier)"],
                             slots: 1, environment: ["XCMUTATE_HEAVY_TEST_LOAD": load])
            }
            for index in 0..<3 {
                let taken = try acquire(index, load: "5 5")
                #expect(taken.status == 0 && taken.output == (index == 0 ? prefix.path : prefix.path + "\(index + 1)") + "\n",
                        "\(taken.output)")
            }
            let full = try acquire(3, load: "5 5")
            #expect(full.status == 1 && full.output.contains("the limit is 3 slots now"), "\(full.output)")
            let status = try Self.run(prefix, ["status"], slots: 1, environment: ["XCMUTATE_HEAVY_TEST_LOAD": "5 5"])
            #expect(status.output.contains("load 5.0 (limit 60), 3 slots"), "\(status.output)")
            #expect(status.output.contains("below low 20: max 3"), "\(status.output)")

            // The load rises: the limit drops to 1, and nobody loses a slot
            let busy = try Self.run(prefix, ["status"], slots: 1, environment: ["XCMUTATE_HEAVY_TEST_LOAD": "5 30"])
            #expect(busy.output.contains("1 slots") && busy.output.contains("not below low 20: min 1"), "\(busy.output)")
            #expect(Self.taken(prefix, slots: 3).count == 3)
            for index in 0..<2 {
                _ = try Self.run(prefix, ["release", "--pid", "\(owners[index].processIdentifier)"], slots: 1)
            }
            // Slot 3, beyond the limit of 1, still counts
            let beyond = try acquire(3, load: "5 30")
            #expect(beyond.status == 1 && beyond.output.contains("the limit is 1 slots now"), "\(beyond.output)")
            _ = try Self.run(prefix, ["release", "--pid", "\(owners[2].processIdentifier)"], slots: 1)
            let taken = try acquire(3, load: "5 30")
            #expect(taken.status == 0 && taken.output == prefix.path + "\n", "\(taken.output)")

            // Above `high` (the 1-minute load), no new slot, whatever the number of slots
            let high = try acquire(0, load: "61 5")
            #expect(high.status == 1 && high.output.contains("the load average is 61, above 60"), "\(high.output)")
        }
    }

    /// A config file that cannot be read whole is reported and ignored: the environment applies.
    @Test(arguments: ["min 1\nmax 3\nlow 20\n", "min 1\nmax three\nlow 20\nhigh 60\n", "min 3\nmax 2\nlow 20\nhigh 60\n",
                      "min 1\nmax 3\nlow 20\nhigh 60\nslots 4\n", "min 1\nmax 3\nlow 20\nhigh nan\n",
                      "min 1\nmax 3\nlow inf\nhigh 60\n", "min 1\nmax 3\nmax 4\nlow 20\nhigh 60\n"])
    func aConfigFileThatCannotBeReadIsIgnored(text: String) throws {
        try withTemporaryDirectory { directory in
            let prefix = directory.appendingPathComponent("lock")
            try Self.configure(prefix, text)
            let status = try Self.run(prefix, ["status"], slots: 2, environment: ["XCMUTATE_HEAVY_TEST_LOAD": "5 5"])
            #expect(status.output.contains("ignoring the config file, the environment applies"), "\(status.output)")
            #expect(status.output.contains("2 slots") && status.output.contains("ignored, see above"), "\(status.output)")
        }
    }

    /// Callers that already wait read the config file and the load at every look: a lower load, or a larger max,
    /// lets them in without being started again.
    @Test func waitersFollowTheConfigFileAndTheLoad() throws {
        try withTemporaryDirectory { directory in
            let prefix = directory.appendingPathComponent("lock")
            let load = directory.appendingPathComponent("load").path
            try "5 30".write(toFile: load, atomically: true, encoding: .utf8)
            try Self.configure(prefix, "min 1\nmax 2\nlow 20\nhigh 60\n")
            let holder = try Self.owner(), a = try Self.owner(), b = try Self.owner()
            defer { Self.stop(holder, a, b) }
            let fake = ["XCMUTATE_HEAVY_TEST_LOAD_FILE": load]
            _ = try Self.run(prefix, ["acquire", "holder", "--no-wait", "--pid", "\(holder.processIdentifier)"], slots: 1,
                             environment: fake)
            let first = try Self.start(prefix, ["acquire", "a", "--interval", "0.05", "--pid", "\(a.processIdentifier)"],
                                       slots: 1, environment: fake)
            defer { if first.isRunning { Self.stop(first) } }
            #expect(Self.eventually(within: 30) { Self.tickets(prefix).count == 1 })
            usleep(300_000)
            #expect(first.isRunning, "the limit of 1 is taken")
            // The ticket names the limits of the environment, for when there is no config file
            let ticket = (try? String(contentsOfFile: prefix.path + ".queue/" + (Self.tickets(prefix).first ?? ""),
                                      encoding: .utf8)) ?? ""
            #expect(ticket.contains("limits 1 1 1e+06\nadaptive \(prefix.path).conf\n"), "\(ticket)")

            try "5 5".write(toFile: load, atomically: true, encoding: .utf8)    // below low: max 2
            #expect(Self.ends(first, within: 30) && first.terminationStatus == 0)
            #expect(Self.owner(of: prefix.path + "2").contains("pid \(a.processIdentifier)\n"))

            let second = try Self.start(prefix, ["acquire", "b", "--interval", "0.05", "--pid", "\(b.processIdentifier)"],
                                        slots: 1, environment: fake)
            defer { if second.isRunning { Self.stop(second) } }
            #expect(Self.eventually(within: 30) { Self.tickets(prefix).count == 1 })
            usleep(300_000)
            #expect(second.isRunning, "the limit of 2 is taken")
            try Self.configure(prefix, "min 1\nmax 3\nlow 20\nhigh 60\n")
            #expect(Self.ends(second, within: 30) && second.terminationStatus == 0)
            #expect(Self.owner(of: prefix.path + "3").contains("pid \(b.processIdentifier)\n"))
        }
    }

    /// While the config file exists, a waiter ahead that follows it is judged by its limit of the moment, not by the
    /// number of slots it was started with; one of an earlier version keeps its own.
    @Test func aWaiterAheadThatFollowsTheConfigFileUsesItsLimitNow() throws {
        try withTemporaryDirectory { directory in
            let prefix = directory.appendingPathComponent("lock")
            try Self.configure(prefix, "min 1\nmax 2\nlow 20\nhigh 60\n")
            let holder = try Self.owner(), waiter = try Self.owner(), a = try Self.owner()
            defer { Self.stop(holder, waiter, a) }
            let fake = ["XCMUTATE_HEAVY_TEST_LOAD": "5 5"]
            _ = try Self.run(prefix, ["acquire", "holder", "--no-wait", "--pid", "\(holder.processIdentifier)"], slots: 1,
                             environment: fake)
            // Started with 4 slots in its environment, it follows the file: a limit of 2, which it takes
            try Self.ticket(prefix, number: 1, pid: waiter.processIdentifier, label: "adaptive", limits: "4 1 1000000\nadaptive \(prefix.path).conf")
            let busy = try Self.run(prefix, ["acquire", "PR 1", "--no-wait", "--pid", "\(a.processIdentifier)"], slots: 1,
                                    environment: fake)
            #expect(busy.status == 1 && busy.output.contains("asked earlier"), "\(busy.output)")
            // An earlier version's ticket with 1 slot finds the first one taken and takes nothing
            try FileManager.default.removeItem(atPath: prefix.path + ".queue")
            try Self.ticket(prefix, number: 1, pid: waiter.processIdentifier, label: "earlier", limits: "1 1 1000000")
            let taken = try Self.run(prefix, ["acquire", "PR 1", "--no-wait", "--pid", "\(a.processIdentifier)"], slots: 1,
                                     environment: fake)
            #expect(taken.status == 0 && taken.output == prefix.path + "2\n", "\(taken.output)")
            _ = try Self.run(prefix, ["release", "--pid", "\(a.processIdentifier)"], slots: 1)
            // So does one that follows another config file
            try FileManager.default.removeItem(atPath: prefix.path + ".queue")
            try Self.ticket(prefix, number: 1, pid: waiter.processIdentifier, label: "elsewhere",
                            limits: "1 1 1000000\nadaptive \(directory.path)/elsewhere.conf")
            let again = try Self.run(prefix, ["acquire", "PR 1", "--no-wait", "--pid", "\(a.processIdentifier)"], slots: 1,
                                     environment: fake)
            #expect(again.status == 0 && again.output == prefix.path + "2\n", "\(again.output)")
        }
    }

    /// A waiter's ticket says whether it follows the config file at its last look, so that others judge it as it
    /// judges itself; bytes that are not UTF-8 make the file unreadable, not the script fail.
    @Test func aWaitersTicketSaysWhetherItFollowsTheConfigFile() throws {
        try withTemporaryDirectory { directory in
            let prefix = directory.appendingPathComponent("lock")
            try Data([0x6D, 0x69, 0x6E, 0x20, 0xFF, 0x0A]).write(to: URL(fileURLWithPath: prefix.path + ".conf"))
            let holder = try Self.owner(), a = try Self.owner()
            defer { Self.stop(holder, a) }
            let fake = ["XCMUTATE_HEAVY_TEST_LOAD": "5 5"]
            let status = try Self.run(prefix, ["status"], slots: 1, environment: fake)
            #expect(status.status == 0 && status.output.contains("ignoring the config file"), "\(status.output)")
            _ = try Self.run(prefix, ["acquire", "holder", "--no-wait", "--pid", "\(holder.processIdentifier)"], slots: 1,
                             environment: fake)
            // A label that starts like the line stays the label
            let waiter = try Self.start(prefix, ["acquire", "adaptive a", "--interval", "0.05",
                                                 "--pid", "\(a.processIdentifier)"], slots: 1, environment: fake)
            defer { if waiter.isRunning { Self.stop(waiter) } }
            func ticket() -> String {
                (try? String(contentsOfFile: prefix.path + ".queue/" + (Self.tickets(prefix).first ?? "-"), encoding: .utf8)) ?? ""
            }
            #expect(Self.eventually(within: 30) { ticket().contains("limits 1 1 ") })
            #expect(!ticket().contains("\nadaptive "), "\(ticket())")
            try Self.configure(prefix, "min 1\nmax 1\nlow 20\nhigh 60\n")
            #expect(Self.eventually(within: 30) { ticket().contains("adaptive \(prefix.path).conf\n") }, "\(ticket())")
            #expect(waiter.isRunning, "the limit of 1 is taken")
            #expect(ticket().hasPrefix("adaptive a ") && ticket().contains("\npid "), "\(ticket())")
            try FileManager.default.removeItem(atPath: prefix.path + ".conf")
            #expect(Self.eventually(within: 30) { !ticket().contains("\nadaptive ") && ticket().contains("limits ") },
                    "\(ticket())")
        }
    }

    /// A waiter that is stopped (SIGTERM), or a --no-wait caller, leaves no ticket behind.
    @Test func aWaiterThatStopsRemovesItsTicket() throws {
        try withTemporaryDirectory { directory in
            let prefix = directory.appendingPathComponent("lock")
            let a = try Self.owner(), b = try Self.owner()
            defer { Self.stop(a, b) }
            _ = try Self.run(prefix, ["acquire", "a", "--no-wait", "--pid", "\(a.processIdentifier)"], slots: 1)
            _ = try Self.run(prefix, ["acquire", "b", "--no-wait", "--pid", "\(b.processIdentifier)"], slots: 1)
            #expect(Self.tickets(prefix).isEmpty)
            let waiter = try Self.start(prefix, ["acquire", "b", "--interval", "0.05", "--pid", "\(b.processIdentifier)"], slots: 1)
            #expect(Self.eventually(within: 30) { Self.tickets(prefix).count == 1 })
            #if os(macOS)    // in the Linux jobs of CI, children of the tests do not take SIGTERM (see `stop`)
            waiter.terminate()
            #expect(Self.ends(waiter, within: 30))
            #expect(Self.tickets(prefix).isEmpty)
            let log = try String(contentsOfFile: prefix.path + ".log", encoding: .utf8)
            #expect(log.contains(#""event": "cancel""#), "\(log)")
            #else
            Self.stop(waiter)
            for name in Self.tickets(prefix) {    // SIGKILL leaves the ticket for the next caller to drop
                try FileManager.default.removeItem(atPath: prefix.path + ".queue/" + name)
            }
            #endif

            // A waiter whose owner ended stops waiting, and its ticket goes with it
            let shortLived = try Self.owner()
            let orphan = try Self.start(prefix, ["acquire", "c", "--interval", "0.05", "--pid", "\(shortLived.processIdentifier)"], slots: 1)
            #expect(Self.eventually(within: 30) { Self.tickets(prefix).count == 1 })
            Self.stop(shortLived)
            #expect(Self.ends(orphan, within: 30) && orphan.terminationStatus == 1)
            #expect(Self.tickets(prefix).isEmpty)
        }
    }

    /// The log records each step with the time; the summary gives waits and holding times per class without labels,
    /// paths or PIDs, and says which holding times are unknown.
    @Test func logsRequestsAndSummarizesThemWithoutLabels() throws {
        try withTemporaryDirectory { directory in
            let prefix = directory.appendingPathComponent("lock")
            let a = try Self.owner()
            defer { Self.stop(a) }
            let clock = ["XCMUTATE_HEAVY_TEST_NOW": "1000"]
            _ = try Self.run(prefix, ["acquire", "PR 4 checks", "--no-wait", "--pid", "\(a.processIdentifier)"], environment: clock)
            _ = try Self.run(prefix, ["release", "--pid", "\(a.processIdentifier)"], environment: clock)
            let events = try Self.events(prefix)
            #expect(events.map { $0["event"] as? String } == ["request", "acquire", "release"])
            #expect(events.allSatisfy { $0["time"] as? Double == 1000 && $0["class"] as? String == "foreground" })
            #expect(events[0]["label"] as? String == "PR 4 checks" && Set(events.compactMap { $0["id"] as? String }).count == 1)

            // A log written by hand: waits of ten minutes, a refusal, a slot reclaimed and a request cancelled
            let log = directory.appendingPathComponent("hand.log")
            let lines = [
                #"{"time": 0, "event": "request", "id": "f1", "class": "foreground", "label": "PR 9 private-name", "pid": 4242}"#,
                #"{"time": 0, "event": "wait", "id": "f1", "class": "foreground", "reason": "slots"}"#,
                #"{"time": 600, "event": "acquire", "id": "f1", "class": "foreground", "waited": ["slots"]}"#,
                #"{"time": 1800, "event": "release", "id": "f1", "class": "foreground"}"#,
                #"{"time": 0, "event": "request", "id": "b1", "class": "background", "label": "work-dir/part-label", "pid": 4343}"#,
                #"{"time": 60, "event": "acquire", "id": "b1", "class": "background", "waited": ["reserved"]}"#,
                #"{"time": 9000, "event": "reclaim", "id": "b1", "class": "background"}"#,
                #"{"time": 0, "event": "request", "id": "b2", "class": "background", "label": "x", "pid": 4444}"#,
                #"{"time": 0, "event": "busy", "id": "b2", "class": "background", "reason": "load"}"#,
                #"{"time": 0, "event": "request", "id": "b3", "class": "background", "label": "y", "pid": 4545}"#,
                #"{"time": 30, "event": "cancel", "id": "b3", "class": "background"}"#,
                "not json",
            ]
            try lines.joined(separator: "\n").write(to: log, atomically: true, encoding: .utf8)
            let summary = try Self.run(prefix, ["summary", "--log", log.path])
            #expect(summary.status == 0, "\(summary.output)")
            #expect(summary.output.contains("foreground: 1 requests, 1 acquired (1 after waiting)"), "\(summary.output)")
            #expect(summary.output.contains("longest 10.0 min"), "\(summary.output)")
            #expect(summary.output.contains("held: median 20.0 min"), "\(summary.output)")
            #expect(summary.output.contains("background: 3 requests, 1 acquired (1 after waiting), 1 refused (--no-wait), 1 cancelled"), "\(summary.output)")
            #expect(summary.output.contains("reserved 1, load 1"), "\(summary.output)")
            #expect(summary.output.contains("unknown for 1"), "\(summary.output)")
            for hidden in ["private-name", "part-label", "4242", "4343", "f1", "b1"] {
                #expect(!summary.output.contains(hidden), "\(hidden) in \(summary.output)")
            }
        }
    }
}

/// scripts/heavy-slot-replay.py: the same arrivals with the reservation and without it.
@Suite struct HeavySlotReplayTests {
    static let script = repositoryRoot.appendingPathComponent("scripts/heavy-slot-replay.py").path

    @Test func comparesWaitsWithAndWithoutTheReservation() throws {
        try withTemporaryDirectory { directory in
            let arrivals = directory.appendingPathComponent("arrivals.txt")
            try "# two long parts and a pull request\n0 background 60\n0 background 60\n10 foreground 10\n"
                .write(to: arrivals, atomically: true, encoding: .utf8)
            let result = try #require(runProcess("/usr/bin/python3", [Self.script, arrivals.path, "--slots", "2", "--json"]))
            #expect(result.status == 0, "\(result.output)")
            let json = try #require(JSONSerialization.jsonObject(with: Data(result.output.utf8)) as? [String: Any])
            let results = try #require(json["results"] as? [String: [String: Any]])
            let reserved = try #require(results["reserve 1"]), open = try #require(results["reserve 0"])
            // Reserved: the second part waits for the first; the pull request starts at once
            #expect((reserved["foreground"] as? [String: Any])?["longest"] as? Double == 0)
            #expect(reserved["background_done"] as? Double == 120)
            #expect(reserved["idle_slot_minutes_while_waiting"] as? Double == 50)
            // Not reserved: both parts start; the pull request waits until one ends
            #expect((open["foreground"] as? [String: Any])?["longest"] as? Double == 50)
            #expect(open["background_done"] as? Double == 60)
            #expect(open["all_done"] as? Double == 70)
            #expect(open["idle_slot_minutes_while_waiting"] as? Double == 0)

            let bad = directory.appendingPathComponent("bad.txt")
            try "0 sideways 10\n".write(to: bad, atomically: true, encoding: .utf8)
            let refused = try #require(runProcess("/usr/bin/python3", [Self.script, bad.path]))
            #expect(refused.status != 0 && refused.output.contains("bad.txt:1"), "\(refused.output)")
        }
    }

    /// Short jobs go before the others that wait; with --short-lane, a slot kept for them is compared with none.
    @Test func comparesTheShortLaneWithNone() throws {
        try withTemporaryDirectory { directory in
            let arrivals = directory.appendingPathComponent("arrivals.txt")
            // Two whole checks arrive at once, a third at minute 5, a short rerun at minute 10; 3 slots, the
            // reservation of 1
            try "0 foreground 60\n0 foreground 120\n5 foreground 60\n10 short 5\n"
                .write(to: arrivals, atomically: true, encoding: .utf8)
            let result = try #require(runProcess("/usr/bin/python3", [Self.script, arrivals.path, "--slots", "3", "--short-lane", "1", "--json"]))
            #expect(result.status == 0, "\(result.output)")
            let json = try #require(JSONSerialization.jsonObject(with: Data(result.output.utf8)) as? [String: Any])
            let results = try #require(json["results"] as? [String: [String: Any]])
            let lane = try #require(results["lane 1"]), none = try #require(results["lane 0"])
            // No lane: the third check takes the third slot; the short rerun waits for the first to end
            #expect((none["foreground"] as? [String: Any])?["longest"] as? Double == 0)
            #expect((none["short"] as? [String: Any])?["longest"] as? Double == 50)
            // A lane: the third slot stays for the short rerun, which starts at once; the third check waits
            #expect((lane["short"] as? [String: Any])?["longest"] as? Double == 0)
            #expect((lane["foreground"] as? [String: Any])?["longest"] as? Double == 55)
            // Of 2 slots, the lane would take the one that the reservation keeps: none is kept
            let two = try #require(runProcess("/usr/bin/python3", [Self.script, arrivals.path, "--slots", "2", "--short-lane", "1", "--json"]))
            let twoResults = try #require((try JSONSerialization.jsonObject(with: Data(two.output.utf8)) as? [String: Any])?["results"] as? [String: [String: Any]])
            #expect(NSDictionary(dictionary: twoResults["lane 1"] ?? [:]) == NSDictionary(dictionary: twoResults["lane 0"] ?? [:]))
            let text = try #require(runProcess("/usr/bin/python3", [Self.script, arrivals.path, "--slots", "3", "--short-lane", "1"]))
            #expect(text.output.contains("short wait, longest"), "\(text.output)")
        }
    }

    /// The arrivals of a log: each request at its time, held as long as it held its slot.
    @Test func replaysTheRequestsOfALog() throws {
        try withTemporaryDirectory { directory in
            let log = directory.appendingPathComponent("log")
            let lines = [
                #"{"time": 0, "event": "request", "id": "a", "class": "background", "label": "x", "pid": 1}"#,
                #"{"time": 0, "event": "acquire", "id": "a", "class": "background", "waited": []}"#,
                #"{"time": 3600, "event": "release", "id": "a", "class": "background"}"#,
                #"{"time": 600, "event": "request", "id": "b", "class": "foreground", "label": "y", "pid": 2}"#,
                #"{"time": 600, "event": "acquire", "id": "b", "class": "foreground", "waited": []}"#,
                #"{"time": 1200, "event": "release", "id": "b", "class": "foreground"}"#,
                #"{"time": 700, "event": "request", "id": "c", "class": "foreground", "label": "z", "pid": 3}"#,
            ]
            try lines.joined(separator: "\n").write(to: log, atomically: true, encoding: .utf8)
            let result = try #require(runProcess("/usr/bin/python3", [Self.script, "--from-log", log.path, "--slots", "1"]))
            #expect(result.status == 0, "\(result.output)")
            #expect(result.output.contains("2 jobs (1 background), 1 slots, simulated"), "\(result.output)")
            #expect(result.output.contains("1 requests of the log left out"), "\(result.output)")
            #expect(result.output.contains("foreground wait, longest") && result.output.contains("50.0"), "\(result.output)")
        }
    }
}

/// scripts/merge-when-ready.py, against a fake `gh` that answers from a JSON file and logs each call.
@Suite struct MergeWhenReadyTests {
    static let script = repositoryRoot.appendingPathComponent("scripts/merge-when-ready.py").path
    static let sha = "0123456789abcdef0123456789abcdef01234567"
    static let pushed = "fedcba9876543210fedcba9876543210fedcba98"
    static let previous = "1111111111111111111111111111111111111111"

    static let fakeGH = #"""
    #!/usr/bin/python3
    import json, os, re, sys
    args = sys.argv[1:]
    state = json.load(open(os.environ["FAKE_GH_STATE"]))
    with open(os.environ["FAKE_GH_LOG"], "a") as log:
        log.write(json.dumps(args) + "\n")
    calls = [json.loads(line) for line in open(os.environ["FAKE_GH_LOG"])]
    polls = sum(1 for call in calls if call[:2] == ["pr", "view"])
    def out(value):
        print(json.dumps(value))
        sys.exit(0)
    if args[:2] == ["repo", "view"]:
        print("owner/repo"); sys.exit(0)
    if args[:2] == ["pr", "view"]:
        if "head_after_merge" in state and any(call[:2] == ["pr", "merge"] for call in calls):
            out(dict(state["pr"], headRefOid=state["head_after_merge"]))
        if "heads" in state:    # one head per poll, the last one repeated
            out(dict(state["pr"], headRefOid=state["heads"][min(polls, len(state["heads"])) - 1]))
        out(state["pr"])
    if args[:2] == ["pr", "merge"]:
        if "merge_results" in state:    # one [status, stderr] per call, the last one repeated
            merges = sum(1 for call in calls if call[:2] == ["pr", "merge"])
            status, stderr = state["merge_results"][min(merges, len(state["merge_results"])) - 1]
            print(stderr, file=sys.stderr)
            sys.exit(status)
        print(state.get("merge_stderr", ""), file=sys.stderr)
        sys.exit(state.get("merge_status", 0))
    match = re.search(r"/actions/runs/(\d+)$", args[-1]) if args[0] == "api" else None
    if match:    # the workflow run, with the event that started it
        events = sum(1 for call in calls if call[0] == "api" and re.search(r"/actions/runs/\d+$", call[-1]))
        if events <= state.get("event_errors", 0):    # the first ones fail, as a 502 does
            print("HTTP 502: Bad Gateway", file=sys.stderr); sys.exit(1)
        if match.group(1) in state.get("deleted_runs", []):
            print("HTTP 404: Not Found", file=sys.stderr); sys.exit(1)
        out({"id": int(match.group(1)), "event": state.get("run_events", {}).get(match.group(1), "pull_request")})
    if args[0] == "api" and "/actions/jobs/" in args[-1]:    # a job that ran has a runner and steps
        job = args[-1].rsplit("/", 1)[1]
        ran = job in state.get("jobs_that_ran", [])
        out({"id": int(job), "runner_name": "runner 1" if ran else "", "steps": [{"name": "Set up job"}] if ran else []})
    if args[:2] == ["pr", "comment"]:
        sys.exit(state.get("comment_status", 0))
    if args[:2] == ["run", "view"]:
        status = state.get("run_status", "completed")
        if isinstance(status, list):    # one status per call
            views = sum(1 for call in calls if call[:2] == ["run", "view"])
            status = status[min(views, len(status)) - 1]
        out({"status": status})
    if args[:2] == ["run", "rerun"]:
        sys.exit(0)
    if args[0] == "api":
        path = args[-1]
        if path.endswith("/protection/required_status_checks"):
            if "required" not in state:
                print("HTTP 404", file=sys.stderr); sys.exit(1)
            out({"contexts": state["required"], "checks": [{"context": name} for name in state["required"]]})
        match = re.search(r"/compare/([0-9a-f]+)\.\.\.([0-9a-f]+)", path)
        if match:    # the status of the second commit against the first, by the first; unknown ones are not found
            status = state.get("compare", {}).get(match.group(1))
            if status is None:
                print("HTTP 404: Not Found", file=sys.stderr); sys.exit(1)
            if status == "error":
                print("HTTP 502: Bad Gateway", file=sys.stderr); sys.exit(1)
            out({"status": status})
        if "/git/ref/heads/" in path:    # the branch on GitHub, when the state names its commit
            if path != "repos/owner/repo/git/ref/heads/fix" or "branch_head" not in state:
                print("HTTP 404: Not Found", file=sys.stderr); sys.exit(1)
            out({"ref": "refs/heads/fix", "object": {"sha": state["branch_head"], "type": "commit"}})
        match = re.search(r"/check-runs/(\d+)/annotations$", path)
        if match:
            out(state.get("annotations", {}).get(match.group(1), []))
        if "/check-runs" in path:
            runs = state["check_runs"]
            if runs and isinstance(runs[0], list):    # one list per poll
                runs = runs[min(polls, len(runs)) - 1]
            out({"total_count": len(runs), "check_runs": runs})
    print("fake gh: unexpected " + " ".join(args), file=sys.stderr)
    sys.exit(1)
    """#

    static func checkRun(_ id: Int, _ name: String, _ status: String, _ conclusion: String? = nil, annotations: Int = 0,
                         run: Int = 900) -> [String: Any] {
        ["id": id, "name": name, "status": status, "conclusion": conclusion ?? NSNull(), "check_suite": ["id": run],
         "details_url": "https://github.com/owner/repo/actions/runs/\(run)/job/\(id)",
         "html_url": "https://github.com/owner/repo/actions/runs/\(run)/job/\(id)",
         "output": ["title": NSNull(), "summary": NSNull(), "annotations_count": annotations]]
    }

    static let required = ["linux (swift 6.3)", "linux (swift 6.4)"]
    static var linuxPassed: [[String: Any]] {
        [checkRun(1, "linux (swift 6.3)", "completed", "success"), checkRun(2, "linux (swift 6.4)", "completed", "success")]
    }
    static var notAcquired: [[String: Any]] {
        [["message": "The job was not acquired by Runner of type hosted even after multiple attempts"]]
    }

    static func pullRequest(_ changes: [String: Any] = [:]) -> [String: Any] {
        ["state": "OPEN", "isDraft": false, "mergeable": "MERGEABLE", "headRefOid": sha, "baseRefName": "main",
         "url": "https://github.com/owner/repo/pull/5", "headRefName": "fix", "headRepository": ["name": "repo"],
         "headRepositoryOwner": ["login": "owner"]].merging(changes) { $1 }
    }

    /// Runs the script once (or polling with no pause) against `state`, for the commit `head`; returns its result and
    /// the calls to gh.
    static func run(_ state: [String: Any], _ options: [String] = ["--once"], head: String? = sha) throws -> (status: Int32, output: String, calls: [[String]]) {
        try withTemporaryDirectory { directory in
            let gh = directory.appendingPathComponent("gh")
            try writeExecutable(fakeGH, to: gh)
            let statePath = directory.appendingPathComponent("state.json")
            try JSONSerialization.data(withJSONObject: state).write(to: statePath)
            let log = directory.appendingPathComponent("calls.log")
            let result = try #require(runProcess("/usr/bin/python3", [script, "5"] + (head.map { ["--head", $0] } ?? []) + options, environment: [
                "MERGE_WHEN_READY_GH": gh.path, "FAKE_GH_STATE": statePath.path, "FAKE_GH_LOG": log.path,
            ]))
            let calls = ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n").compactMap {
                try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String]
            }
            return (result.status, result.output, calls)
        }
    }

    static func merges(_ calls: [[String]]) -> [[String]] { calls.filter { $0.starts(with: ["pr", "merge"]) } }

    /// The macOS unit-tests are not required: waiting for them does not hold the merge.
    @Test func mergesWhenTheRequiredChecksPassed() throws {
        let result = try Self.run(["pr": Self.pullRequest(), "required": Self.required,
                                   "check_runs": Self.linuxPassed + [Self.checkRun(3, "unit-tests", "queued")]])
        #expect(result.status == 0, "\(result.output)")
        let merge = try #require(Self.merges(result.calls).only)
        #expect(merge == ["pr", "merge", "5", "--repo", "owner/repo", "--squash", "--delete-branch",
                          "--match-head-commit", Self.sha])
        #expect(!result.calls.joined().contains("--admin"))
        #expect(result.output.contains("merged"))
    }

    @Test func waitsForARequiredCheck() throws {
        let result = try Self.run(["pr": Self.pullRequest(), "required": Self.required,
                                   "check_runs": [Self.checkRun(1, "linux (swift 6.3)", "in_progress")]])
        #expect(result.status == 3, "\(result.output)")
        #expect(result.output.contains("linux (swift 6.3) in progress, linux (swift 6.4) not started"), "\(result.output)")
        #expect(Self.merges(result.calls).isEmpty)
    }

    /// Polls until the checks pass, following each poll's state.
    @Test func pollsUntilTheChecksPass() throws {
        let running = [Self.checkRun(1, "linux (swift 6.3)", "in_progress"), Self.checkRun(2, "linux (swift 6.4)", "queued")]
        let result = try Self.run(["pr": Self.pullRequest(), "required": Self.required,
                                   "check_runs": [running, running, Self.linuxPassed]], ["--interval", "0"])
        #expect(result.status == 0, "\(result.output)")
        #expect(result.calls.filter { $0.starts(with: ["pr", "view"]) }.count == 3)
        #expect(Self.merges(result.calls).count == 1)
    }

    /// A required job that got no runner never ran: it is run again. One that is not required is left as it is, since
    /// a new attempt of its workflow run hides the run's jobs, required ones among them, until it ends (#236).
    @Test func runsAgainAJobThatGotNoRunner() throws {
        let unitTests = Self.checkRun(3, "unit-tests", "completed", "cancelled", annotations: 2)
        let result = try Self.run(["pr": Self.pullRequest(), "required": Self.required,
                                   "check_runs": Self.linuxPassed + [unitTests], "annotations": ["3": Self.notAcquired]])
        #expect(result.status == 0, "\(result.output)")
        #expect(!result.calls.contains { $0.starts(with: ["run", "rerun"]) })
        #expect(result.output.contains("unit-tests got no runner; it is not required"), "\(result.output)")
        #expect(Self.merges(result.calls).count == 1)

        let linux = Self.checkRun(2, "linux (swift 6.4)", "completed", "failure", annotations: 1)
        let required = try Self.run(["pr": Self.pullRequest(), "required": Self.required,
                                     "check_runs": [Self.linuxPassed[0], linux], "annotations": ["2": Self.notAcquired]])
        #expect(required.status == 3, "\(required.output)")
        #expect(required.calls.contains(["run", "rerun", "--job", "2", "--repo", "owner/repo"]))
        #expect(required.output.contains("linux (swift 6.4) waiting for a runner"), "\(required.output)")
        #expect(Self.merges(required.calls).isEmpty)
    }

    /// While other jobs of its workflow run still run, a job cannot be run again yet: it waits.
    @Test func runsAJobAgainOnlyAfterItsWorkflowRunEnded() throws {
        let linux = Self.checkRun(2, "linux (swift 6.4)", "completed", "cancelled", annotations: 1)
        let result = try Self.run(["pr": Self.pullRequest(), "required": Self.required, "run_status": "in_progress",
                                   "check_runs": [Self.linuxPassed[0], linux], "annotations": ["2": Self.notAcquired]])
        #expect(result.status == 3, "\(result.output)")
        #expect(!result.calls.contains { $0.starts(with: ["run", "rerun"]) })
    }

    /// After a job was run again, the merge waits until its workflow run has ended, even when the check runs that
    /// GitHub lists meanwhile all look passed.
    @Test func mergesOnlyAfterTheRunWithARerunJobEnded() throws {
        let linux = Self.checkRun(2, "linux (swift 6.4)", "completed", "cancelled", annotations: 1)
        let result = try Self.run(["pr": Self.pullRequest(), "required": Self.required,
                                   "run_status": ["completed", "queued", "in_progress", "completed"],
                                   "check_runs": [[Self.linuxPassed[0], linux], Self.linuxPassed],
                                   "annotations": ["2": Self.notAcquired]], ["--interval", "0"])
        #expect(result.status == 0, "\(result.output)")
        #expect(result.calls.filter { $0.starts(with: ["run", "rerun"]) }.count == 1)
        #expect(result.output.contains("waiting for run 900, in which a job was run again"), "\(result.output)")
        #expect(result.calls.filter { $0.starts(with: ["pr", "view"]) }.count == 4)
        let merge = try #require(result.calls.firstIndex { $0.starts(with: ["pr", "merge"]) })
        #expect(result.calls[..<merge].filter { $0.starts(with: ["run", "view"]) }.count == 4)
    }

    /// "The base branch policy prohibits the merge" while the required checks look passed: it looks again a few times
    /// (the check runs can lag behind the policy), then stops, since another unmet rule such as a review does not clear.
    /// With --once it stops at once: a caller that loops on --once would otherwise never stop.
    @Test func looksAgainWhenTheBranchPolicyRefusesTheMerge() throws {
        let refused = "GraphQL: the base branch policy prohibits the merge (mergePullRequest)"
        let once = try Self.run(["pr": Self.pullRequest(), "required": Self.required, "check_runs": Self.linuxPassed,
                                 "merge_status": 1, "merge_stderr": refused])
        #expect(once.status == 1 && once.output.contains("gh pr merge refused"), "\(once.output)")

        let polling = try Self.run(["pr": Self.pullRequest(), "required": Self.required, "check_runs": Self.linuxPassed,
                                    "merge_status": 1, "merge_stderr": refused], ["--interval", "0"])
        #expect(polling.status == 1 && polling.output.contains("stopped: #5: gh pr merge refused"), "\(polling.output)")
        #expect(polling.output.contains("refused by the base branch policy (3 of 3)"), "\(polling.output)")
        #expect(Self.merges(polling.calls).count == 4)
    }

    /// "Base branch was modified": another pull request was merged a moment before. It looks again at the next poll and
    /// merges then; a refusal that keeps coming stops it after a few polls. With --once it stops at once, as for the
    /// branch policy, and says to run it again.
    @Test func looksAgainWhenTheBaseBranchWasModified() throws {
        let modified = "GraphQL: Base branch was modified. Review and try the merge again. (mergePullRequest)"
        let state: [String: Any] = ["pr": Self.pullRequest(), "required": Self.required, "check_runs": Self.linuxPassed]

        let once = try Self.run(state.merging(["merge_status": 1, "merge_stderr": modified]) { $1 })
        #expect(once.status == 1, "\(once.output)")
        #expect(once.output.contains("main was modified while merging; run the script again in a minute"), "\(once.output)")
        #expect(Self.merges(once.calls).count == 1)

        let merged = try Self.run(state.merging(["merge_results": [[1, modified], [0, ""]]]) { $1 }, ["--interval", "0"])
        #expect(merged.status == 0, "\(merged.output)")
        #expect(merged.output.contains("main was modified while merging (1 of 3); looking again"), "\(merged.output)")
        #expect(Self.merges(merged.calls).count == 2)
        #expect(merged.calls.filter { $0.starts(with: ["pr", "view"]) }.count >= 2)

        let stuck = try Self.run(state.merging(["merge_status": 1, "merge_stderr": modified]) { $1 }, ["--interval", "0"])
        #expect(stuck.status == 1 && stuck.output.contains("stopped: #5: gh pr merge refused: \(modified)"), "\(stuck.output)")
        #expect(stuck.output.contains("(3 of 3)"), "\(stuck.output)")
        #expect(Self.merges(stuck.calls).count == 4)
    }

    @Test(arguments: [("unit-tests", "failure"), ("linux (swift 6.3)", "failure"), ("linux (swift 6.4)", "cancelled"),
                      ("unit-tests", "timed_out")])
    func stopsWhenACheckFailed(name: String, conclusion: String) throws {
        let failed = Self.checkRun(7, name, "completed", conclusion, annotations: 1)
        let others = Self.linuxPassed.filter { $0["name"] as? String != name }
        let result = try Self.run(["pr": Self.pullRequest(), "required": Self.required, "check_runs": others + [failed],
                                   "annotations": ["7": [["message": "Process completed with exit code 1."]]]],
                                  ["--interval", "0", "--max-hours", "0.001"])
        #expect(result.status == 1, "\(result.output)")
        #expect(result.output.contains("stopped: #5: \(name) ended with \(conclusion)"), "\(result.output)")
        #expect(Self.merges(result.calls).isEmpty)
        #expect(!result.calls.contains { $0.starts(with: ["run", "rerun"]) })
    }

    /// A run of the regressions started by hand on the head, cancelled while it waited for a macOS runner (#343): its
    /// cancelled jobs are not required and do not stop the merge, but the failure of its last job does, unless that
    /// check is named with --ignore-check (the regressions passed locally); the merge then says so on the pull request.
    static var manualRegressions: [[String: Any]] {
        [checkRun(11, "build", "completed", "cancelled", run: 901),
         checkRun(12, "fixtures", "completed", "success", run: 901),
         checkRun(13, "regressions", "completed", "failure", run: 901),
         checkRun(14, "regression (${{ matrix.fixture }})", "completed", "cancelled", run: 901)]
    }

    @Test func doesNotStopOnACancelledJobOfARunStartedByHand() throws {
        let state: [String: Any] = ["pr": Self.pullRequest(), "required": Self.required, "run_events": ["901": "workflow_dispatch"],
                                    "check_runs": Self.linuxPassed + Self.manualRegressions]
        let stopped = try Self.run(state)
        #expect(stopped.status == 1, "\(stopped.output)")
        #expect(stopped.output.contains("build ended with cancelled (not required, cancelled before it started, in a workflow run started by hand)"), "\(stopped.output)")
        #expect(stopped.output.contains("stopped: #5: regressions ended with failure"), "\(stopped.output)")
        #expect(Self.merges(stopped.calls).isEmpty)
        #expect(!stopped.calls.contains { $0.starts(with: ["pr", "comment"]) })

        // Every job of the run cancelled before it started, its last one too: the merge goes on, and the comment names
        // each job that did not stop it
        let cancelled = Self.manualRegressions.map { $0.merging(["conclusion": "cancelled"]) { $1 } }
        let unrun = try Self.run(state.merging(["check_runs": Self.linuxPassed + cancelled]) { $1 })
        #expect(unrun.status == 0, "\(unrun.output)")
        let unrunComment = try #require(unrun.calls.filter { $0.starts(with: ["pr", "comment"]) }.only?.last)
        #expect(unrunComment.contains("- regressions ended with cancelled (not required, cancelled before it started"), "\(unrunComment)")
        #expect(unrunComment.contains("- build ended with cancelled"), "\(unrunComment)")

        let merged = try Self.run(state, ["--once", "--ignore-check", "regressions@13"])
        #expect(merged.status == 0, "\(merged.output)")
        #expect(merged.output.contains("regressions ended with failure (given with --ignore-check)"), "\(merged.output)")
        #expect(Self.merges(merged.calls).count == 1)
        let comment = try #require(merged.calls.filter { $0.starts(with: ["pr", "comment"]) }.only)
        let body = try #require(comment.last)
        #expect(body.contains("is merging this pull request at \(Self.sha)") && body.contains("- regressions ended with failure"), "\(body)")
        // The comment, their record, comes before the merge
        let commented = try #require(merged.calls.firstIndex { $0.starts(with: ["pr", "comment"]) })
        let merging = try #require(merged.calls.firstIndex { $0.starts(with: ["pr", "merge"]) })
        #expect(commented < merging)
        #expect(body.contains("actions/runs/901/job/13"), "\(body)")
        #expect(body.contains("- build ended with cancelled (not required, cancelled before it started"), "\(body)")
        // The event of the run is read once, however many of its jobs were cancelled
        #expect(merged.calls.filter { $0.last == "repos/owner/repo/actions/runs/901" }.count == 1)

        // Another dispatch on the same head, or a new attempt of the same run, whose regressions really ran and failed
        // is another job: the job named does not cover it
        for (job, run) in [(21, 902), (22, 901)] {
            let again = [Self.checkRun(job, "regressions", "completed", "failure", run: run)]
            let rerun = try Self.run(state.merging(["run_events": ["901": "workflow_dispatch", "902": "workflow_dispatch"],
                                                    "check_runs": Self.linuxPassed + Self.manualRegressions + again]) { $1 },
                                     ["--once", "--ignore-check", "regressions@13"])
            #expect(rerun.status == 1 && rerun.output.contains("stopped: #5: regressions ended with failure on 01234567 (--ignore-check covers only the job it names"), "\(rerun.output)")
            #expect(rerun.output.contains("actions/runs/\(run)/job/\(job)"), "\(rerun.output)")
            #expect(Self.merges(rerun.calls).isEmpty)
        }

        // A job that ran and was cancelled at its timeout is not hidden by a newer dispatch of it cancelled before it
        // started: only a newer run that was not cancelled replaces a cancelled one
        let ranThenCancelled = [Self.checkRun(31, "regression (a)", "completed", "cancelled", run: 901),
                                Self.checkRun(32, "regression (a)", "completed", "cancelled", run: 902)]
        let hidden = try Self.run(["pr": Self.pullRequest(), "required": Self.required, "jobs_that_ran": ["31"],
                                   "run_events": ["901": "workflow_dispatch", "902": "workflow_dispatch"],
                                   "check_runs": Self.linuxPassed + ranThenCancelled])
        #expect(hidden.status == 1 && hidden.output.contains("stopped: #5: regression (a) ended with cancelled"), "\(hidden.output)")
        #expect(hidden.output.contains("actions/runs/901/job/31"), "\(hidden.output)")

        // Polling, each ended job is read once, not at every poll
        let polled = try Self.run(state.merging(["check_runs": [[Self.linuxPassed[0], Self.checkRun(2, "linux (swift 6.4)", "in_progress")]
                                                                + Self.manualRegressions.filter { $0["name"] as? String != "regressions" },
                                                                Self.linuxPassed + Self.manualRegressions.filter { $0["name"] as? String != "regressions" }]]) { $1 },
                                  ["--interval", "0"])
        #expect(polled.status == 0, "\(polled.output)")
        #expect(polled.calls.filter { $0.starts(with: ["pr", "view"]) }.count == 2, "\(polled.output)")
        #expect(polled.calls.filter { $0.last == "repos/owner/repo/actions/jobs/11" }.count == 1, "\(polled.calls)")

        // When what started the run cannot be read (a GitHub error), the check waits for the next poll, which reads it
        let unread = try Self.run(state.merging(["event_errors": 1]) { $1 }, ["--once", "--ignore-check", "regressions@13"])
        #expect(unread.status == 3, "\(unread.output)")
        #expect(unread.output.contains("could not read what started run 901"), "\(unread.output)")
        #expect(unread.output.contains("read again at the next poll"), "\(unread.output)")
        let recovered = try Self.run(state.merging(["event_errors": 1]) { $1 }, ["--interval", "0", "--ignore-check", "regressions@13"])
        #expect(recovered.status == 0 && Self.merges(recovered.calls).count == 1, "\(recovered.output)")
        // An outage of three polls counts once per poll, however many jobs of the run need it: the fourth poll merges
        let outage = try Self.run(state.merging(["event_errors": 3]) { $1 }, ["--interval", "0", "--ignore-check", "regressions@13"])
        #expect(outage.status == 0 && Self.merges(outage.calls).count == 1, "\(outage.output)")
        #expect(outage.calls.filter { $0.last == "repos/owner/repo/actions/runs/901" }.count == 4, "\(outage.calls)")

        // Errors that keep coming, or a run GitHub does not know, stop the script on the check as before
        let failing = try Self.run(state.merging(["event_errors": 99]) { $1 }, ["--interval", "0", "--ignore-check", "regressions@13"])
        #expect(failing.status == 1 && failing.output.contains("could not read what started run 901 in 4 polls in a row"), "\(failing.output)")
        #expect(failing.calls.filter { $0.starts(with: ["pr", "view"]) }.count == 4, "\(failing.output)")
        #expect(failing.output.contains("stopped: #5: build ended with cancelled"), "\(failing.output)")
        let deleted = try Self.run(state.merging(["deleted_runs": ["901"]]) { $1 }, ["--once", "--ignore-check", "regressions@13"])
        #expect(deleted.status == 1 && deleted.output.contains("stopped: #5: build ended with cancelled"), "\(deleted.output)")
        #expect(deleted.calls.filter { $0.last == "repos/owner/repo/actions/runs/901" }.count == 1, "\(deleted.calls)")

        // A named job whose run is not known to be started by hand says why --ignore-check did not cover it
        let unknownRun = try Self.run(state.merging(["deleted_runs": ["901"], "check_runs": Self.linuxPassed
                                                     + [Self.manualRegressions[2]]]) { $1 }, ["--once", "--ignore-check", "regressions@13"])
        #expect(unknownRun.status == 1 && unknownRun.output.contains("regressions ended with failure on 01234567 (named with --ignore-check, but not in a run that is known to be started by hand"), "\(unknownRun.output)")

        // A plain failure of a check that is not required, not named, is not read from GitHub: it stops at once
        let plain = try Self.run(state.merging(["event_errors": 99, "check_runs": Self.linuxPassed
                                                + [Self.checkRun(3, "unit-tests", "completed", "failure")]]) { $1 })
        #expect(plain.status == 1 && plain.output.contains("stopped: #5: unit-tests ended with failure"), "\(plain.output)")
        #expect(!plain.calls.contains { $0.last?.contains("/actions/runs/") == true }, "\(plain.calls)")

        // A job passed over at a later poll, after the comment and a refused merge, gets a comment of its own
        let refused = "GraphQL: the base branch policy prohibits the merge (mergePullRequest)"
        let first = Self.linuxPassed + [Self.manualRegressions[0]]
        let later = first + [Self.checkRun(41, "lint", "completed", "cancelled", run: 902)]
        let twice = try Self.run(state.merging(["run_events": ["901": "workflow_dispatch", "902": "workflow_dispatch"],
                                                "check_runs": [first, later], "merge_results": [[1, refused], [0, ""]]]) { $1 },
                                 ["--interval", "0"])
        #expect(twice.status == 0, "\(twice.output)")
        let comments = twice.calls.filter { $0.starts(with: ["pr", "comment"]) }.compactMap(\.last)
        #expect(comments.count == 2, "\(comments)")
        #expect(comments.first?.contains("- build ended with cancelled") == true && comments.first?.contains("lint") == false)
        #expect(comments.last?.contains("- lint ended with cancelled") == true && comments.last?.contains("build") == false)

        // A name without its job is refused before anything is read
        let bare = try Self.run(state, ["--once", "--ignore-check", "regressions"])
        #expect(bare.status == 2 && bare.output.contains("give NAME@JOB"), "\(bare.output)")
        #expect(bare.calls.isEmpty)

        let noComment = try Self.run(state.merging(["comment_status": 1]) { $1 }, ["--once", "--ignore-check", "regressions@13"])
        #expect(noComment.status == 1 && noComment.output.contains("could not comment on the checks that did not stop the merge"), "\(noComment.output)")
        #expect(Self.merges(noComment.calls).isEmpty)
    }

    /// A cancelled job of a run that a push or a pull request started is one of the pull request's checks and still
    /// stops the merge; so does a cancelled required job of a run started by hand, and naming a required check with
    /// --ignore-check.
    @Test func stillStopsOnACancelledCheckOfThePullRequestOrARequiredOne() throws {
        let unitTests = Self.checkRun(3, "unit-tests", "completed", "cancelled")
        let pushed = try Self.run(["pr": Self.pullRequest(), "required": Self.required,
                                   "check_runs": Self.linuxPassed + [unitTests]])
        #expect(pushed.status == 1 && pushed.output.contains("stopped: #5: unit-tests ended with cancelled"), "\(pushed.output)")

        let linux = Self.checkRun(2, "linux (swift 6.4)", "completed", "cancelled", run: 901)
        let required = try Self.run(["pr": Self.pullRequest(), "required": Self.required, "run_events": ["901": "workflow_dispatch"],
                                     "check_runs": [Self.linuxPassed[0], linux]])
        #expect(required.status == 1 && required.output.contains("stopped: #5: linux (swift 6.4) ended with cancelled"), "\(required.output)")

        // A job of a run started by hand that ran until its timeout-minutes is reported as cancelled too: it tested
        // something and stops the merge
        let timedOut = Self.checkRun(3, "unit-tests", "completed", "cancelled", run: 901)
        let ran = try Self.run(["pr": Self.pullRequest(), "required": Self.required, "run_events": ["901": "workflow_dispatch"],
                                "jobs_that_ran": ["3"], "check_runs": Self.linuxPassed + [timedOut]])
        #expect(ran.status == 1 && ran.output.contains("stopped: #5: unit-tests ended with cancelled"), "\(ran.output)")
        #expect(Self.merges(ran.calls).isEmpty)

        // --ignore-check covers only a job of a run started by hand: a failed unit-tests of the pull request's CI stops
        let ciFailed = Self.checkRun(3, "unit-tests", "completed", "failure")
        let ci = try Self.run(["pr": Self.pullRequest(), "required": Self.required, "check_runs": Self.linuxPassed + [ciFailed]],
                              ["--once", "--ignore-check", "unit-tests@3"])
        #expect(ci.status == 1 && ci.output.contains("stopped: #5: unit-tests ended with failure on 01234567 (named with --ignore-check, but not in a run that is known"), "\(ci.output)")
        #expect(Self.merges(ci.calls).isEmpty)

        let named = try Self.run(["pr": Self.pullRequest(), "required": Self.required, "check_runs": Self.linuxPassed],
                                 ["--once", "--ignore-check", "linux (swift 6.3)@1"])
        #expect(named.status == 1 && named.output.contains("--ignore-check names a required check (linux (swift 6.3))"), "\(named.output)")
        #expect(Self.merges(named.calls).isEmpty)
    }

    @Test(arguments: [
        (["mergeable": "CONFLICTING"], "conflicts with main"),
        (["isDraft": true], "is a draft"),
        (["state": "CLOSED"], "is closed"),
    ] as [([String: any Sendable], String)])
    func stopsForAPullRequestThatCannotBeMerged(changes: [String: any Sendable], message: String) throws {
        let result = try Self.run(["pr": Self.pullRequest(changes.mapValues { $0 as Any }), "required": Self.required,
                                   "check_runs": Self.linuxPassed], ["--interval", "0", "--max-hours", "0.001"])
        #expect(result.status == 1 && result.output.contains(message), "\(result.output)")
        #expect(Self.merges(result.calls).isEmpty)
    }

    @Test func stopsWhenTheMergeIsRefused() throws {
        let result = try Self.run(["pr": Self.pullRequest(), "required": Self.required, "check_runs": Self.linuxPassed,
                                   "merge_status": 1], ["--interval", "0", "--max-hours", "0.001"])
        #expect(result.status == 1 && result.output.contains("gh pr merge refused"), "\(result.output)")
        #expect(Self.merges(result.calls).count == 1)
    }

    /// A push between the last poll and the merge: the merge names the checked commit and is refused, and the script
    /// stops with both commits instead of following the new head (#254).
    @Test func stopsWhenACommitWasPushedDuringTheMerge() throws {
        for options in [["--once"], ["--interval", "0"]] {
            let result = try Self.run(["pr": Self.pullRequest(), "required": Self.required, "check_runs": Self.linuxPassed,
                                       "merge_results": [[1, "GraphQL: Head branch was modified."], [0, ""]],
                                       "head_after_merge": Self.pushed], options)
            #expect(result.status == 1, "\(result.output)")
            #expect(result.output.contains("stopped: #5: its head is \(Self.pushed), not \(Self.sha)"), "\(result.output)")
            #expect(Self.merges(result.calls).count == 1)
            #expect(Self.merges(result.calls).allSatisfy { $0.last == Self.sha })
        }
    }

    /// The merge is bound to the commit given with --head (#254): a different head when the script starts, or a push
    /// while it waits, stops it with both SHAs even when every required check passed on the new head; a later poll never
    /// merges the new head with the decision made for the old one.
    @Test func mergesOnlyTheGivenHead() throws {
        let state: [String: Any] = ["pr": Self.pullRequest(), "required": Self.required, "check_runs": Self.linuxPassed]
        for options in [["--once"], ["--interval", "0"]] {
            let start = try Self.run(state, options, head: Self.pushed)
            #expect(start.status == 1, "\(start.output)")
            #expect(start.output.contains("its head is \(Self.sha), not \(Self.pushed), the commit given with --head"),
                    "\(start.output)")
            #expect(start.output.contains("If 0123456789ab was pushed after the decision to merge"), "\(start.output)")
            #expect(start.output.contains("If fedcba987654 is not pushed yet, push it"), "\(start.output)")
            #expect(start.output.contains("start the script again with --head \(Self.sha)"), "\(start.output)")
            #expect(Self.merges(start.calls).isEmpty)
            #expect(!start.calls.contains { call in
                call.first == "api" && !["/compare/", "/git/ref/"].contains { call.last?.contains($0) == true }
            })

            let same = try Self.run(state, options)
            #expect(same.status == 0, "\(same.output)")
            #expect(Self.merges(same.calls).only?.last == Self.sha)
        }

        let running = [Self.checkRun(1, "linux (swift 6.3)", "in_progress"), Self.checkRun(2, "linux (swift 6.4)", "queued")]
        let pushed = try Self.run(state.merging(["heads": [Self.sha, Self.pushed],
                                                 "check_runs": [running, Self.linuxPassed]]) { $1 }, ["--interval", "0"])
        #expect(pushed.status == 1, "\(pushed.output)")
        #expect(pushed.output.contains("waiting for linux (swift 6.3) in progress"), "\(pushed.output)")
        #expect(pushed.output.contains("stopped: #5: its head is \(Self.pushed), not \(Self.sha)"), "\(pushed.output)")
        #expect(Self.merges(pushed.calls).isEmpty)
    }

    /// Started right after a push, GitHub can still report the previous head (#280): while that head is an ancestor of
    /// --head, the script reads the pull request again and merges --head once it is the head.
    @Test func waitsForAPushToReachThePullRequest() throws {
        let state: [String: Any] = ["pr": Self.pullRequest(), "required": Self.required, "check_runs": Self.linuxPassed,
                                    "heads": [Self.previous, Self.previous, Self.sha], "compare": [Self.previous: "ahead"]]
        for options in [["--once"], ["--interval", "0"]] {
            let result = try Self.run(state, options + ["--head-poll", "0"])
            #expect(result.status == 0, "\(result.output)")
            #expect(result.output.contains("its head is still 111111111111, not 0123456789ab; waiting for the push"),
                    "\(result.output)")
            #expect(result.calls.filter { $0.starts(with: ["pr", "view"]) }.count == 3)
            #expect(result.calls.filter { $0.last?.contains("/compare/\(Self.previous)...\(Self.sha)") == true }.count == 1)
            #expect(Self.merges(result.calls).only?.last == Self.sha)
        }
    }

    /// The wait is bounded: when the head stays an ancestor of --head for --head-wait seconds, the script stops and
    /// merges nothing.
    @Test func stopsWhenThePushDoesNotArrive() throws {
        let result = try Self.run(["pr": Self.pullRequest(["headRefOid": Self.previous]), "required": Self.required,
                                   "check_runs": Self.linuxPassed, "compare": [Self.previous: "ahead"]],
                                  ["--once", "--head-poll", "0.05", "--head-wait", "0.3"])
        #expect(result.status == 1, "\(result.output)")
        #expect(result.output.contains("its head is still \(Self.previous), not \(Self.sha)"), "\(result.output)")
        #expect(result.output.contains("after waiting 0.3 seconds"), "\(result.output)")
        #expect(result.calls.filter { $0.starts(with: ["pr", "view"]) }.count > 1)
        #expect(Self.merges(result.calls).isEmpty)
    }

    /// After a rebase and a force-push, the previous head is not an ancestor of --head, but the branch on GitHub
    /// already points at --head: the script waits for the pull request to catch up, and merges only --head.
    @Test func waitsForAForcePushToReachThePullRequest() throws {
        let result = try Self.run(["pr": Self.pullRequest(), "required": Self.required, "check_runs": Self.linuxPassed,
                                   "heads": [Self.previous, Self.sha], "compare": [Self.previous: "diverged"],
                                   "branch_head": Self.sha], ["--once", "--head-poll", "0"])
        #expect(result.status == 0, "\(result.output)")
        #expect(result.output.contains("waiting for the push"), "\(result.output)")
        #expect(result.calls.contains { $0.last == "repos/owner/repo/git/ref/heads/fix" })
        #expect(Self.merges(result.calls).only?.last == Self.sha)
    }

    /// A compare that fails for a passing reason (a 5xx, the rate limit) is not taken as "not an ancestor": the poll
    /// fails, is tried again, and nothing is merged or stopped on a guess.
    @Test func triesAFailedCompareAgain() throws {
        let state: [String: Any] = ["pr": Self.pullRequest(["headRefOid": Self.previous]), "required": Self.required,
                                    "check_runs": Self.linuxPassed, "compare": [Self.previous: "error"]]
        let once = try Self.run(state, ["--head-poll", "0"] + ["--once"])
        #expect(once.status == 1, "\(once.output)")
        #expect(once.output.contains("could not read #5") && once.output.contains("HTTP 502"), "\(once.output)")
        #expect(!once.output.contains("its head is"), "\(once.output)")
        let polling = try Self.run(state, ["--head-poll", "0", "--interval", "0"])
        #expect(polling.output.contains("five polls in a row failed"), "\(polling.output)")
        #expect(polling.calls.filter { $0.last?.contains("/compare/") == true }.count == 5)
        #expect(Self.merges(polling.calls).isEmpty)
    }

    /// A head that is not an ancestor of --head, while the branch on GitHub does not point at --head (another push, or
    /// --head not pushed), stops the script at once, without waiting, as before (#254); so does one that replaces the
    /// old head while it waits.
    @Test(arguments: [("diverged", nil), ("behind", nil), (nil, nil), ("diverged", pushed)] as [(String?, String?)])
    func stopsAtOnceWhenTheHeadIsNotAnAncestor(status: String?, branch: String?) throws {
        var state: [String: Any] = ["pr": Self.pullRequest(["headRefOid": Self.previous]), "required": Self.required,
                                    "check_runs": Self.linuxPassed, "compare": status.map { [Self.previous: $0] } ?? [:]]
        state["branch_head"] = branch
        let result = try Self.run(state, ["--interval", "0", "--head-poll", "0", "--head-wait", "60"])
        #expect(result.status == 1, "\(result.output)")
        #expect(result.output.contains("stopped: #5: its head is \(Self.previous), not \(Self.sha)"), "\(result.output)")
        #expect(!result.output.contains("waiting for the push"), "\(result.output)")
        #expect(result.calls.filter { $0.starts(with: ["pr", "view"]) }.count == 1)
        #expect(Self.merges(result.calls).isEmpty)
    }

    @Test func stopsWhenAnotherCommitReplacesTheAncestorWhileWaiting() throws {
        let result = try Self.run(["pr": Self.pullRequest(), "required": Self.required, "check_runs": Self.linuxPassed,
                                   "heads": [Self.previous, Self.pushed, Self.sha], "compare": [Self.previous: "ahead"]],
                                  ["--interval", "0", "--head-poll", "0", "--head-wait", "60"])
        #expect(result.status == 1, "\(result.output)")
        #expect(result.output.contains("stopped: #5: its head is \(Self.pushed), not \(Self.sha)"), "\(result.output)")
        #expect(result.calls.filter { $0.starts(with: ["pr", "view"]) }.count == 2)
        #expect(Self.merges(result.calls).isEmpty)
    }

    /// --head is required and must be a full SHA: an abbreviated one could name another commit later. Upper case
    /// letters are taken as the same SHA.
    @Test func takesAHeadInUpperCase() throws {
        let result = try Self.run(["pr": Self.pullRequest(), "required": Self.required, "check_runs": Self.linuxPassed],
                                  head: Self.sha.uppercased())
        #expect(result.status == 0, "\(result.output)")
        #expect(Self.merges(result.calls).only?.last == Self.sha)
    }

    /// --head is required and must be a full SHA: an abbreviated one could name another commit later.
    @Test(arguments: [nil, "01234567", "main", "0123456789ABCDEF0123456789ABCDEF0123456Z", sha + "0"] as [String?])
    func refusesAMissingOrShortHead(head: String?) throws {
        let result = try Self.run(["pr": Self.pullRequest(), "required": Self.required, "check_runs": Self.linuxPassed],
                                  head: head)
        #expect(result.status == 2, "\(result.output)")
        #expect(result.output.contains("--head"), "\(result.output)")
        #expect(result.calls.isEmpty)
    }

    /// Jobs of two workflows can have the same name: a failure of one is not hidden by the other's success.
    @Test func keepsChecksOfTheSameNameInTwoSuitesApart() throws {
        var failed = Self.checkRun(10, "simulator", "completed", "failure")
        failed["check_suite"] = ["id": 1]
        var passed = Self.checkRun(11, "simulator", "completed", "success")
        passed["check_suite"] = ["id": 2]
        let result = try Self.run(["pr": Self.pullRequest(), "required": Self.required,
                                   "check_runs": Self.linuxPassed + [failed, passed]])
        #expect(result.status == 1 && result.output.contains("simulator ended with failure"), "\(result.output)")
        #expect(Self.merges(result.calls).isEmpty)
    }

    /// A run cancelled because a newer event on the same commit started the checks again does not stop the merge.
    @Test func ignoresARunThatANewerRunReplaced() throws {
        var cancelled = Self.checkRun(1, "linux (swift 6.3)", "completed", "cancelled")
        cancelled["check_suite"] = ["id": 1]
        var newer = Self.checkRun(5, "linux (swift 6.3)", "completed", "success")
        newer["check_suite"] = ["id": 2]
        let result = try Self.run(["pr": Self.pullRequest(), "required": Self.required,
                                   "check_runs": [cancelled, newer, Self.linuxPassed[1]]])
        #expect(result.status == 0, "\(result.output)")
        #expect(Self.merges(result.calls).count == 1)
    }

    /// The caller's parent may hold a slot of its own: a release by a shell that zsh replaced frees only the shell's.
    @Test func releaseByAReplacedShellLeavesTheParentsSlot() throws {
        guard FileManager.default.isExecutableFile(atPath: "/bin/zsh") else { return }
        try withTemporaryDirectory { directory in
            let prefix = directory.appendingPathComponent("lock")
            let shell = """
            "$1" acquire outer --no-wait >/dev/null; /bin/zsh -c '"$1" acquire inner --no-wait >/dev/null && { true; "$1" release }' sh "$1"; cat "$2/owner"; "$1" release
            """
            let result = try #require(runProcess("/bin/sh", ["-c", shell, "sh", HeavySlotTests.script, prefix.path],
                                                 environment: ["XCMUTATE_HEAVY_LOCK": prefix.path, "XCMUTATE_HEAVY_MAX_LOAD": "1000000",
                                                               "XCMUTATE_HEAVY_CONF": prefix.path + ".conf"]))
            let lines = result.output.split(separator: "\n")
            #expect(lines.first == "released \(prefix.path)2", "\(result.output)")
            #expect(lines.dropFirst().first?.hasPrefix("outer ") == true, "\(result.output)")
            #expect(lines.last == "released \(prefix.path)", "\(result.output)")
        }
    }

    /// Merged already: done when it was the commit given with --head; another commit merged by someone else is not
    /// reported as the merge that was asked for.
    @Test func aMergedPullRequestIsDone() throws {
        let result = try Self.run(["pr": Self.pullRequest(["state": "MERGED"]), "check_runs": []])
        #expect(result.status == 0 && result.output.contains("#5 is merged"), "\(result.output)")

        let other = try Self.run(["pr": Self.pullRequest(["state": "MERGED"]), "check_runs": []], head: Self.pushed)
        #expect(other.status == 1, "\(other.output)")
        #expect(other.output.contains("#5 was merged by someone else at \(Self.sha), not at \(Self.pushed)"), "\(other.output)")
        #expect(Self.merges(other.calls).isEmpty)
    }
}
