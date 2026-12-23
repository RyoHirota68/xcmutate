import Foundation
import Testing

/// scripts/simulator-pool.py (through scripts/temp-simulator.sh), against a fake `xcrun simctl` that keeps its devices
/// in a JSON file and logs each call.
@Suite struct SimulatorPoolTests {
    static let script = repositoryRoot.appendingPathComponent("scripts/temp-simulator.sh").path

    static let fakeXcrun = #"""
    #!/usr/bin/python3
    import json, os, sys
    args = sys.argv[1:]
    assert args[0] == "simctl", args
    args = args[1:]
    path = os.environ["FAKE_SIMCTL_STATE"]
    state = json.load(open(path))
    with open(os.environ["FAKE_SIMCTL_LOG"], "a") as log:
        log.write(" ".join(args) + "\n")
    devices = state["devices"]
    def find(udid):
        return next(d for d in devices if d["udid"] == udid.upper())
    def save():
        json.dump(state, open(path, "w"))
    command = args[0]
    if args[:2] == ["list", "devices"]:
        print(json.dumps({"devices": {"com.apple.CoreSimulator.SimRuntime.iOS-27-2": [
            {"udid": d["udid"], "name": d["name"], "state": d["state"]} for d in devices]}}))
    elif args[:2] == ["list", "runtimes"]:
        print(json.dumps({"runtimes": [{"platform": "iOS", "identifier": "com.apple.CoreSimulator.SimRuntime.iOS-27-2",
            "version": "27.2", "supportedDeviceTypes": [{"identifier": "iPhone-X", "productFamily": "iPhone"}]}]}))
    elif command == "create":
        state["created"] = state.get("created", 0) + 1
        udid = "%s-0000-0000-0000-%012d" % (state["prefix"], state["created"])
        devices.append({"udid": udid, "name": args[1], "state": "Shutdown", "apps": ["com.apple.Preferences"]})
        save()
        print(udid)
    elif command == "boot":
        find(args[1])["state"] = "Booted"; save()
    elif command == "shutdown":
        find(args[1])["state"] = "Shutdown"; save()
    elif command == "delete":
        devices.remove(find(args[1])); save()
    elif command == "erase":
        find(args[1])["apps"] = ["com.apple.Preferences"]; save()
    elif command == "install":
        find(args[1])["apps"].append(args[2]); save()
    elif command == "uninstall":
        find(args[1])["apps"].remove(args[2]); save()
    elif command == "listapps":
        print(json.dumps({app: {"CFBundleIdentifier": app} for app in find(args[1])["apps"]}))
    elif command == "keychain" and find(args[1]).get("broken"):
        sys.exit("fake simctl: the keychain cannot be reset")
    elif command in ("bootstatus", "privacy", "keychain", "pbcopy", "status_bar", "terminate"):
        sys.stdin.read() if command == "pbcopy" else None
    else:
        sys.exit("fake simctl: unexpected " + " ".join(args))
    """#

    struct Fake {
        let directory: URL
        var state: URL { directory.appendingPathComponent("state.json") }
        var log: URL { directory.appendingPathComponent("log") }
        var pool: URL { directory.appendingPathComponent("pool") }

        init(_ directory: URL) throws {
            self.directory = directory
            let bin = directory.appendingPathComponent("bin")
            try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
            try SimulatorPoolTests.fakeXcrun.write(to: bin.appendingPathComponent("xcrun"), atomically: true, encoding: .utf8)
            // The JSON that the fake listapps prints is already what plutil would make of the real one
            try "#!/bin/sh\ncat\n".write(to: bin.appendingPathComponent("plutil"), atomically: true, encoding: .utf8)
            for tool in ["xcrun", "plutil"] {
                try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bin.appendingPathComponent(tool).path)
            }
            // A simulator that is not the pool's: nothing may touch it
            let other: [String: Any] = ["udid": "OTHER-SIMULATOR", "name": "someone-elses-simulator", "state": "Booted", "apps": []]
            // UDIDs of their own, since the tests run at the same time and a process naming a UDID keeps it held
            let prefix = String(UUID().uuidString.prefix(8))
            try JSONSerialization.data(withJSONObject: ["devices": [other], "prefix": prefix]).write(to: state)
        }

        func run(_ arguments: [String], pool on: Bool = true, size: Int = 2) throws -> (status: Int32, output: String) {
            try #require(runProcess(SimulatorPoolTests.script, arguments, environment: [
                "PATH": directory.appendingPathComponent("bin").path + ":/usr/bin:/bin",
                "FAKE_SIMCTL_STATE": state.path, "FAKE_SIMCTL_LOG": log.path,
                "XCMUTATE_SIM_POOL_DIR": pool.path, "XCMUTATE_SIM_POOL_SIZE": "\(size)",
                "XCMUTATE_SIM_POOL": on ? "" : "off",
                "TEMP_SIMULATOR_RECORD": directory.appendingPathComponent("record").path,
            ]))
        }

        /// The UDID that a lend or get printed (its output also holds the messages of standard error).
        func udid(_ output: String) -> String? {
            output.split(separator: "\n").map(String.init).last { !$0.contains(" ") && $0.contains("-") }
        }

        func devices() throws -> [[String: Any]] {
            let json = try JSONSerialization.jsonObject(with: Data(contentsOf: state)) as? [String: Any]
            return json?["devices"] as? [[String: Any]] ?? []
        }

        func apps(_ udid: String) throws -> [String] {
            try devices().first { $0["udid"] as? String == udid }?["apps"] as? [String] ?? []
        }

        func calls() -> [String] {
            ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
        }

        /// Every call of simctl that named the simulator that is not the pool's, other than listing.
        var touchedOther: [String] { calls().filter { $0.contains("OTHER-SIMULATOR") } }
    }

    @Test func lendsUpToTheSizeAndLendsAReturnedSimulatorAgain() throws {
        try withTemporaryDirectory { directory in
            let fake = try Fake(directory)
            _ = try fake.run(["pool", "start"])
            let a = try HeavySlotTests.owner(), b = try HeavySlotTests.owner(), c = try HeavySlotTests.owner()
            defer { HeavySlotTests.stop(a, b, c) }
            let first = try fake.run(["lend", "--pid", "\(a.processIdentifier)", "--no-wait"])
            let second = try fake.run(["lend", "--pid", "\(b.processIdentifier)", "--no-wait"])
            let one = try #require(fake.udid(first.output)), two = try #require(fake.udid(second.output))
            #expect(first.status == 0 && second.status == 0 && one != two, "\(first.output)\n\(second.output)")
            #expect(try fake.devices().allSatisfy { ($0["name"] as? String)?.hasPrefix("xcmutate-tmp-pool-") == true || $0["name"] as? String == "someone-elses-simulator" })

            let full = try fake.run(["lend", "--pid", "\(c.processIdentifier)", "--no-wait"])
            #expect(full.status == 1 && full.output.contains("all 2 simulators of the pool are held"), "\(full.output)")

            let status = try fake.run(["pool"])
            #expect(status.output.contains("held by process \(a.processIdentifier)"), "\(status.output)")

            // Only the holder returns it
            let stranger = try fake.run(["return", one, "--pid", "\(c.processIdentifier)"])
            #expect(stranger.status == 1 && stranger.output.contains("not returned"), "\(stranger.output)")
            let returned = try fake.run(["return", one, "--pid", "\(a.processIdentifier)"])
            #expect(returned.status == 0 && returned.output.contains("returned"), "\(returned.output)")
            let again = try fake.run(["lend", "--pid", "\(c.processIdentifier)", "--no-wait"])
            #expect(fake.udid(again.output) == one, "\(again.output)")
            #expect(fake.calls().filter { $0.hasPrefix("create ") }.count == 2)
            #expect(fake.touchedOther.isEmpty, "\(fake.touchedOther)")
        }
    }

    /// lend refuses until pool start; a simulator made with another Xcode (another runtime) is replaced, not lent.
    @Test func lendsOnlyAfterStartAndOnlyTheRuntimeInUse() throws {
        try withTemporaryDirectory { directory in
            let fake = try Fake(directory)
            let refused = try fake.run(["lend", "--no-wait"])
            #expect(refused.status == 1 && refused.output.contains("pool start"), "\(refused.output)")
            #expect(!FileManager.default.fileExists(atPath: fake.pool.path))

            _ = try fake.run(["pool", "start"])
            let a = try HeavySlotTests.owner()
            defer { HeavySlotTests.stop(a) }
            let old = try #require(fake.udid(try fake.run(["lend", "--pid", "\(a.processIdentifier)"], size: 1).output))
            _ = try fake.run(["return", old, "--pid", "\(a.processIdentifier)"], size: 1)
            let file = fake.pool.appendingPathComponent("\(old).json")
            var entry = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
            #expect(entry["kind"] as? [String] == ["iPhone-X", "com.apple.CoreSimulator.SimRuntime.iOS-27-2"])
            entry["kind"] = ["iPhone-X", "com.apple.CoreSimulator.SimRuntime.iOS-26-6"]
            try JSONSerialization.data(withJSONObject: entry).write(to: file)

            let lent = try fake.run(["lend", "--pid", "\(a.processIdentifier)", "--no-wait"], size: 1)
            let new = try #require(fake.udid(lent.output), "\(lent.output)")
            #expect(new != old && lent.output.contains("to make room"), "\(lent.output)")
            #expect(try !fake.devices().contains { $0["udid"] as? String == old })
        }
    }

    /// A simulator that the pool created but never entered (its lend was killed) is deleted by the next lend.
    @Test func deletesWhatAKilledLendCreated() throws {
        try withTemporaryDirectory { directory in
            let fake = try Fake(directory)
            _ = try fake.run(["pool", "start"])
            let xcrun = directory.appendingPathComponent("bin/xcrun").path
            let environment = ["FAKE_SIMCTL_STATE": fake.state.path, "FAKE_SIMCTL_LOG": fake.log.path]
            let orphan = try #require(runProcess(xcrun, ["simctl", "create", "xcmutate-tmp-pool-0000aa", "iPhone-X", "iOS"],
                                                 environment: environment)?.output.trimmingCharacters(in: .whitespacesAndNewlines))
            try "\(orphan) xcmutate-tmp-pool-0000aa\n".write(to: fake.pool.appendingPathComponent("record"), atomically: true, encoding: .utf8)
            let a = try HeavySlotTests.owner()
            defer { HeavySlotTests.stop(a) }
            let lent = try fake.run(["lend", "--pid", "\(a.processIdentifier)"])
            #expect(lent.output.contains("never entered"), "\(lent.output)")
            #expect(fake.udid(lent.output) != orphan)
            #expect(try !fake.devices().contains { $0["udid"] as? String == orphan })
        }
    }

    /// A simulator that can be neither reset nor deleted makes lend give up (or wait), not loop.
    @Test func givesUpOnASimulatorThatCanBeNeitherResetNorDeleted() throws {
        try withTemporaryDirectory { directory in
            let fake = try Fake(directory)
            _ = try fake.run(["pool", "start"])
            let udid = try #require(fake.udid(try fake.run(["lend", "--pid", "\(try HeavySlotTests.endedPID())"], size: 1).output))
            // Renamed (delete refuses a name without the prefix) and broken (the reset fails)
            var state = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: fake.state)) as? [String: Any])
            state["devices"] = (state["devices"] as? [[String: Any]] ?? []).map { device in
                device["udid"] as? String == udid ? device.merging(["name": "renamed", "broken": true]) { $1 } : device
            }
            try JSONSerialization.data(withJSONObject: state).write(to: fake.state)
            let a = try HeavySlotTests.owner()
            defer { a.terminate() }
            let lent = try fake.run(["lend", "--pid", "\(a.processIdentifier)", "--no-wait"], size: 1)
            #expect(lent.status == 1 && lent.output.contains("could not be prepared (\(udid))"), "\(lent.output)")
            #expect(try fake.run(["pool"], size: 1).output.contains("dirty"))
        }
    }

    /// A return while a run still names the simulator (its check was killed) resets nothing until that run ends.
    @Test func aReturnWhileARunStillUsesItWaitsForTheRun() throws {
        try withTemporaryDirectory { directory in
            let fake = try Fake(directory)
            _ = try fake.run(["pool", "start"])
            let a = try HeavySlotTests.owner()
            defer { a.terminate() }
            let udid = try #require(fake.udid(try fake.run(["lend", "--pid", "\(a.processIdentifier)"], size: 1).output))
            _ = runProcess(directory.appendingPathComponent("bin/xcrun").path, ["simctl", "install", udid, "dev.example.App"],
                           environment: ["FAKE_SIMCTL_STATE": fake.state.path, "FAKE_SIMCTL_LOG": fake.log.path])
            let run = Process()
            run.executableURL = URL(fileURLWithPath: "/bin/sh")
            run.arguments = ["-c", "sleep 600; exit 0", "xcmutate", "--destination", "id=\(udid)"]
            try run.run()
            defer { run.terminate() }
            let returned = try fake.run(["return", udid, "--pid", "\(a.processIdentifier)"], size: 1)
            #expect(returned.output.contains("still used"), "\(returned.output)")
            #expect(try fake.apps(udid).contains("dev.example.App"))
            #expect(try fake.run(["lend", "--pid", "\(a.processIdentifier)", "--no-wait"], size: 1).status == 1)

            run.terminate()
            run.waitUntilExit()
            let lent = try fake.run(["lend", "--pid", "\(a.processIdentifier)", "--no-wait"], size: 1)
            #expect(lent.status == 0 && fake.udid(lent.output) == udid, "\(lent.output)")
            #expect(try fake.apps(udid) == ["com.apple.Preferences"])
        }
    }

    /// An entry file that cannot be read does not make its simulator an orphan.
    @Test func keepsASimulatorWhoseEntryCannotBeRead() throws {
        try withTemporaryDirectory { directory in
            let fake = try Fake(directory)
            _ = try fake.run(["pool", "start"])
            let a = try HeavySlotTests.owner()
            defer { a.terminate() }
            let udid = try #require(fake.udid(try fake.run(["lend", "--pid", "\(a.processIdentifier)"]).output))
            try "{ broken".write(to: fake.pool.appendingPathComponent("\(udid).json"), atomically: true, encoding: .utf8)
            let other = try fake.run(["lend", "--pid", "\(a.processIdentifier)"])
            #expect(!other.output.contains("never entered"), "\(other.output)")
            #expect(try fake.devices().contains { $0["udid"] as? String == udid })
        }
    }

    /// Returning uninstalls the apps installed since the pool created the simulator, and keeps it booted.
    @Test func returningResetsTheSimulatorWithoutAReboot() throws {
        try withTemporaryDirectory { directory in
            let fake = try Fake(directory)
            _ = try fake.run(["pool", "start"])
            let a = try HeavySlotTests.owner()
            defer { a.terminate() }
            let udid = try #require(fake.udid(try fake.run(["lend", "--pid", "\(a.processIdentifier)"]).output))
            _ = runProcess(directory.appendingPathComponent("bin/xcrun").path, ["simctl", "install", udid, "dev.example.App"],
                           environment: ["FAKE_SIMCTL_STATE": fake.state.path, "FAKE_SIMCTL_LOG": fake.log.path])
            let before = fake.calls().count
            _ = try fake.run(["return", udid, "--pid", "\(a.processIdentifier)"])
            let reset = Array(fake.calls().dropFirst(before))
            #expect(try fake.apps(udid) == ["com.apple.Preferences"])
            #expect(reset.contains("uninstall \(udid) dev.example.App"), "\(reset)")
            #expect(!reset.contains { $0.hasPrefix("uninstall") && $0.contains("Preferences") })
            #expect(reset.contains("privacy \(udid) reset all") && reset.contains("keychain \(udid) reset"), "\(reset)")
            #expect(reset.contains("privacy \(udid) grant all dev.xcmutate.SampleApp"), "\(reset)")
            #expect(!reset.contains { $0.hasPrefix("shutdown") || $0.hasPrefix("erase") }, "\(reset)")

            // --erase erases it instead
            _ = try fake.run(["lend", "--pid", "\(a.processIdentifier)"])
            let beforeErase = fake.calls().count
            _ = try fake.run(["return", "--erase", udid, "--pid", "\(a.processIdentifier)"])
            let erased = Array(fake.calls().dropFirst(beforeErase))
            #expect(erased.contains("shutdown \(udid)") && erased.contains("erase \(udid)") && erased.contains("boot \(udid)"), "\(erased)")
        }
    }

    /// A simulator whose holder ended is reset before it is lent again.
    @Test func resetsTheSimulatorOfAHolderThatEnded() throws {
        try withTemporaryDirectory { directory in
            let fake = try Fake(directory)
            _ = try fake.run(["pool", "start"])
            let udid = try #require(fake.udid(try fake.run(["lend", "--pid", "\(try HeavySlotTests.endedPID())"], size: 1).output))
            _ = runProcess(directory.appendingPathComponent("bin/xcrun").path, ["simctl", "install", udid, "dev.example.App"],
                           environment: ["FAKE_SIMCTL_STATE": fake.state.path, "FAKE_SIMCTL_LOG": fake.log.path])
            let status = try fake.run(["pool"], size: 1)
            #expect(status.output.contains("which ended"), "\(status.output)")
            let a = try HeavySlotTests.owner()
            defer { a.terminate() }
            let again = try fake.run(["lend", "--pid", "\(a.processIdentifier)", "--no-wait"], size: 1)
            #expect(again.status == 0 && fake.udid(again.output) == udid, "\(again.output)")
            #expect(again.output.contains("ended without returning it"))
            #expect(try fake.apps(udid) == ["com.apple.Preferences"])
        }
    }

    /// A simulator whose holder ended stays held while a process still names it as its destination.
    @Test func aRunThatOutlivedItsShellKeepsTheSimulator() throws {
        try withTemporaryDirectory { directory in
            let fake = try Fake(directory)
            _ = try fake.run(["pool", "start"])
            let udid = try #require(fake.udid(try fake.run(["lend", "--pid", "\(try HeavySlotTests.endedPID())"], size: 1).output))
            let run = Process()
            run.executableURL = URL(fileURLWithPath: "/bin/sh")
            run.arguments = ["-c", "sleep 600; exit 0", "verify-fixture.sh", udid]   // a UDID as a plain argument
            try run.run()
            defer { run.terminate() }
            let a = try HeavySlotTests.owner()
            defer { a.terminate() }
            let full = try fake.run(["lend", "--pid", "\(a.processIdentifier)", "--no-wait"], size: 1)
            #expect(full.status == 1, "\(full.output)")
            run.terminate()
            run.waitUntilExit()
            let lent = try fake.run(["lend", "--pid", "\(a.processIdentifier)", "--no-wait"], size: 1)
            #expect(lent.status == 0 && fake.udid(lent.output) == udid, "\(lent.output)")
        }
    }

    /// Without the pool, get creates a simulator and put deletes it, as create and delete do.
    @Test func getAndPutWithAndWithoutThePool() throws {
        try withTemporaryDirectory { directory in
            let fake = try Fake(directory)
            let off = try fake.run(["get", "--label", "x"], pool: false)
            let own = try #require(fake.udid(off.output), "\(off.output)")
            #expect(off.output.contains("created xcmutate-tmp-x-"))
            #expect(!FileManager.default.fileExists(atPath: fake.pool.path))
            _ = try fake.run(["put", own], pool: false)
            #expect(try !fake.devices().contains { $0["udid"] as? String == own })

            _ = try fake.run(["pool", "start"])
            let a = try HeavySlotTests.owner()
            defer { a.terminate() }
            let lent = try #require(fake.udid(try fake.run(["get", "--pid", "\(a.processIdentifier)"]).output))
            let put = try fake.run(["put", lent, "--pid", "\(a.processIdentifier)"])
            #expect(put.output.contains("returned"), "\(put.output)")
            #expect(try fake.devices().contains { $0["udid"] as? String == lent })
            // A simulator of no pool is refused by put (it deletes only xcmutate-tmp-*)
            let other = try fake.run(["put", "OTHER-SIMULATOR"])
            #expect(other.status != 0 && fake.touchedOther.isEmpty, "\(other.output) \(fake.touchedOther)")
        }
    }

    /// drain leaves what a running process holds, deletes the rest, and turns the pool off once it is empty.
    @Test func drainKeepsWhatIsHeld() throws {
        try withTemporaryDirectory { directory in
            let fake = try Fake(directory)
            _ = try fake.run(["pool", "start"])
            let a = try HeavySlotTests.owner(), b = try HeavySlotTests.owner()
            defer { a.terminate(); b.terminate() }
            let held = try #require(fake.udid(try fake.run(["lend", "--pid", "\(a.processIdentifier)"]).output))
            let free = try #require(fake.udid(try fake.run(["lend", "--pid", "\(b.processIdentifier)"]).output))
            _ = try fake.run(["return", free, "--pid", "\(b.processIdentifier)"])

            let first = try fake.run(["drain"])
            #expect(first.status == 1 && first.output.contains("process \(a.processIdentifier)"), "\(first.output)")
            let left = try fake.devices().compactMap { $0["udid"] as? String }
            #expect(left.contains(held) && !left.contains(free))
            #expect(FileManager.default.fileExists(atPath: fake.pool.path))

            _ = try fake.run(["return", held, "--pid", "\(a.processIdentifier)"])
            let second = try fake.run(["drain"])
            #expect(second.status == 0 && second.output.contains("the pool is off"), "\(second.output)")
            #expect(try fake.devices().compactMap { $0["udid"] as? String } == ["OTHER-SIMULATOR"])
            #expect(try fake.run(["pool"]).output.contains("the pool is off"))
            #expect(fake.touchedOther.isEmpty, "\(fake.touchedOther)")

            // Off: get creates its own simulator, lend refuses, and pool start turns it on again
            let own = try fake.run(["get", "--label", "x"])
            #expect(own.output.contains("created xcmutate-tmp-x-"), "\(own.output)")
            #expect(try fake.run(["lend", "--no-wait"]).output.contains("the pool is off"))
            _ = try fake.run(["pool", "start"])
            #expect(try fake.run(["pool"]).output.contains("0 of up to 2"))
        }
    }
}
