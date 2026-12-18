import Foundation
@testable import MutatorRunner
import Testing

@Suite("Booting a shut-down destination for the run")
struct DestinationBootTests {
    static let shutDown = SimulatorCheck.Device(udid: "AAAAAAAA-0000-0000-0000-000000000001", name: "Phone A", state: "Shutdown")

    /// A fake `simctl`: records the calls, answers `list` with the given state of each device, and fails the commands
    /// named in `failing`.
    final class FakeSimctl: @unchecked Sendable {
        private let lock = NSLock()
        private var recorded: [[String]] = []
        var states: [String: String]
        var failing: Set<String>
        var failureOutput = "An error was encountered processing the command\nmore"
        init(states: [String: String], failing: Set<String> = []) {
            self.states = states
            self.failing = failing
        }
        var calls: [[String]] { lock.withLock { recorded } }
        var simctl: DestinationBoot.Simctl {
            { arguments, _, _ in
                self.lock.withLock {
                    self.recorded.append(arguments)
                    if self.failing.contains(arguments[0]) { return (1, self.failureOutput) }
                    switch arguments[0] {
                    case "list":
                        let devices = self.states.sorted { $0.key < $1.key }.map { #"{"udid": "\#($0.key)", "name": "Phone A", "state": "\#($0.value)", "isAvailable": true}"# }
                        return (0, #"{"devices": {"com.apple.CoreSimulator.SimRuntime.iOS-18-0": [\#(devices.joined(separator: ","))]}}"#)
                    case "boot": self.states[arguments[1]] = "Booted"
                    case "shutdown": self.states[arguments[1]] = "Shutdown"
                    default: break
                    }
                    return (0, "")
                }
            }
        }
    }

    final class Lines: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [String] = []
        func say(_ line: String) { lock.withLock { stored.append(line) } }
        var all: [String] { lock.withLock { stored } }
    }

    static let destination = "id=\(shutDown.udid)"

    /// Users of simulators in a directory of its own, as the run with process `pid`; `alive`: the processes that exist.
    static func users(_ directory: URL, pid: Int32, alive: Set<Int32> = [1, 2, 3]) -> SimulatorUsers {
        SimulatorUsers(directory: directory, processID: pid, identity: { alive.contains($0) ? "start-\($0)" : nil })
    }

    static func temporaryDirectory() -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("destination-boot-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test func namesEachSimulatorOnce() {
        let json = SimulatorCheckTests.json
        let found = DestinationBoot.simulators(destinations: [
            "id=AAAAAAAA-0000-0000-0000-000000000001",
            "platform=iOS Simulator,id=aaaaaaaa-0000-0000-0000-000000000001", // the same one again
            "platform=iOS Simulator,name=Phone A",                   // two runtimes: not one simulator
            "platform=iOS Simulator,name=Phone A,OS=17.5",
            "platform=macOS", "id=AAAAAAAA-0000-0000-0000-000000000003", // not a simulator; not available
        ], simctlJSON: json)
        #expect(found.map(\.udid) == ["AAAAAAAA-0000-0000-0000-000000000001", "AAAAAAAA-0000-0000-0000-000000000004"])
    }

    @Test func bootsOnceAndShutsDownAgainAtTheEnd() {
        let fake = FakeSimctl(states: [Self.shutDown.udid: "Shutdown"])
        let lines = Lines()
        let directory = Self.temporaryDirectory()
        let boot = DestinationBoot(simctl: fake.simctl, say: lines.say, users: Self.users(directory, pid: 1))
        boot.start(destinations: [Self.destination, Self.destination])
        #expect(boot.wait().isEmpty)
        #expect(boot.wait().isEmpty)
        #expect(fake.calls.filter { $0[0] != "list" } == [["boot", Self.shutDown.udid], ["bootstatus", Self.shutDown.udid, "-b"]])
        #expect(Self.users(directory, pid: 2).isMarked(Self.shutDown.udid))
        boot.restore()
        #expect(fake.calls.last == ["shutdown", Self.shutDown.udid])
        #expect(fake.states[Self.shutDown.udid] == "Shutdown")
        #expect(!Self.users(directory, pid: 2).isMarked(Self.shutDown.udid))
        // Once only
        let count = fake.calls.count
        boot.restore()
        #expect(fake.calls.count == count)
        #expect(lines.all.count == 3)
        #expect(lines.all[0].contains("is shut down; booting it once for this run"))
        #expect(lines.all[1] == "the simulator Phone A (\(Self.shutDown.udid)) is booted for this run")
        #expect(lines.all[2] == "shut down the simulator Phone A (\(Self.shutDown.udid)) again, as it was before the run")
    }

    @Test func aBootedSimulatorIsLeftAsItIs() {
        let fake = FakeSimctl(states: [Self.shutDown.udid: "Booted"])
        let boot = DestinationBoot(simctl: fake.simctl, say: { _ in Issue.record("nothing to say") }, users: Self.users(Self.temporaryDirectory(), pid: 1))
        boot.start(destinations: [Self.destination])
        #expect(boot.wait().isEmpty)
        boot.restore()
        #expect(fake.calls.allSatisfy { $0[0] == "list" })
    }

    @Test func aBootThatFailsIsAWarningAndNothingIsShutDown() throws {
        let fake = FakeSimctl(states: [Self.shutDown.udid: "Shutdown"], failing: ["boot"])
        let lines = Lines()
        let boot = DestinationBoot(simctl: fake.simctl, say: lines.say, users: Self.users(Self.temporaryDirectory(), pid: 1))
        boot.start(destinations: [Self.destination])
        let warnings = boot.wait(source: "--profile pr in xcmutate.yml", githubActions: true)
        let warning = try #require(warnings.first)
        #expect(warnings.count == 1)
        #expect(warning.hasPrefix("warning: the simulator Phone A (\(Self.shutDown.udid)) is not booted (state: Shutdown), and the run could not boot it (`xcrun simctl boot` ended with status 1: An error was encountered processing the command). xcodebuild boots"))
        #expect(warning.contains("The destination came from --profile pr in xcmutate.yml. On GitHub Actions"))
        boot.restore()
        #expect(!fake.calls.contains { $0[0] == "shutdown" })
        #expect(lines.all.count == 1)
    }

    @Test func aBootThatFailsButLeavesTheSimulatorBootingIsShutDownAgain() {
        // The client of the boot ended badly, but CoreSimulator went on booting the simulator
        let fake = FakeSimctl(states: [Self.shutDown.udid: "Shutdown"], failing: ["boot"])
        let boot = DestinationBoot(simctl: { arguments, timeout, interrupt in
            if arguments[0] == "boot" { fake.states[Self.shutDown.udid] = "Booting" }
            return fake.simctl(arguments, timeout, interrupt)
        }, say: { _ in }, users: Self.users(Self.temporaryDirectory(), pid: 1))
        boot.start(destinations: [Self.destination])
        #expect(boot.wait().count == 1)
        boot.restore()
        #expect(fake.calls.last == ["shutdown", Self.shutDown.udid])
    }

    @Test func aSimulatorBootedByOthersMeanwhileIsNotShutDown() {
        let fake = FakeSimctl(states: [Self.shutDown.udid: "Shutdown"], failing: ["boot"])
        fake.failureOutput = "An error was encountered processing the command (domain=com.apple.CoreSimulator.SimError, code=405):\nUnable to boot device in current state: Booted"
        let boot = DestinationBoot(simctl: { arguments, timeout, interrupt in
            if arguments[0] == "boot" { fake.states[Self.shutDown.udid] = "Booted" }
            return fake.simctl(arguments, timeout, interrupt)
        }, say: { _ in }, users: Self.users(Self.temporaryDirectory(), pid: 1))
        boot.start(destinations: [Self.destination])
        _ = boot.wait()
        boot.restore()
        #expect(!fake.calls.contains { $0[0] == "shutdown" })
    }

    @Test func aSimulatorThatSomethingElseIsBootingIsNotShutDown() {
        let fake = FakeSimctl(states: [Self.shutDown.udid: "Shutdown"], failing: ["boot"])
        fake.failureOutput = "Unable to boot device in current state: Booting"
        let boot = DestinationBoot(simctl: { arguments, timeout, interrupt in
            if arguments[0] == "boot" { fake.states[Self.shutDown.udid] = "Booting" }
            return fake.simctl(arguments, timeout, interrupt)
        }, say: { _ in }, users: Self.users(Self.temporaryDirectory(), pid: 1))
        boot.start(destinations: [Self.destination])
        _ = boot.wait()
        boot.restore()
        #expect(!fake.calls.contains { $0[0] == "shutdown" })
    }

    @Test func aBootThatDoesNotFinishIsShutDownAgain() {
        let fake = FakeSimctl(states: [Self.shutDown.udid: "Shutdown"], failing: ["bootstatus"])
        let boot = DestinationBoot(simctl: fake.simctl, say: { _ in }, users: Self.users(Self.temporaryDirectory(), pid: 1))
        boot.start(destinations: [Self.destination])
        #expect(boot.wait().first?.contains("could not boot it (`xcrun simctl bootstatus -b` did not report the boot as finished)") == true)
        boot.restore()
        #expect(fake.calls.last == ["shutdown", Self.shutDown.udid])
    }

    @Test func aSimulatorThatIsShutDownAlreadyAtTheEndIsLeftAlone() {
        let fake = FakeSimctl(states: [Self.shutDown.udid: "Shutdown"])
        let lines = Lines()
        let boot = DestinationBoot(simctl: fake.simctl, say: lines.say, users: Self.users(Self.temporaryDirectory(), pid: 1))
        boot.start(destinations: [Self.destination])
        _ = boot.wait()
        fake.states[Self.shutDown.udid] = "Shutdown"
        boot.restore()
        #expect(!fake.calls.contains { $0[0] == "shutdown" })
        #expect(!lines.all.contains { $0.hasPrefix("shut down") })
    }

    @Test func aFailedShutdownIsSaidWithTheCommand() {
        let fake = FakeSimctl(states: [Self.shutDown.udid: "Shutdown"], failing: ["shutdown"])
        let lines = Lines()
        let boot = DestinationBoot(simctl: fake.simctl, say: lines.say, users: Self.users(Self.temporaryDirectory(), pid: 1))
        boot.start(destinations: [Self.destination])
        boot.restore()   // without wait: an interrupt before the baseline
        #expect(lines.all.last == "warning: the simulator Phone A (\(Self.shutDown.udid)), which this run booted, could not be shut down again (status 1: An error was encountered processing the command); `xcrun simctl shutdown \(Self.shutDown.udid)` does it")
    }

    @Test func theLastRunThatUsesTheSimulatorShutsItDown() {
        let fake = FakeSimctl(states: [Self.shutDown.udid: "Shutdown"])
        let directory = Self.temporaryDirectory()
        let linesA = Lines(), linesB = Lines()
        // Run 1 boots it; run 2 starts while it is booted, and so boots nothing
        let first = DestinationBoot(simctl: fake.simctl, say: linesA.say, users: Self.users(directory, pid: 1))
        first.start(destinations: [Self.destination])
        _ = first.wait()
        let second = DestinationBoot(simctl: fake.simctl, say: linesB.say, users: Self.users(directory, pid: 2))
        second.start(destinations: [Self.destination])
        #expect(fake.calls.filter { $0[0] == "boot" }.count == 1)
        // Run 1 ends first: the simulator stays booted for run 2
        first.restore()
        #expect(!fake.calls.contains { $0[0] == "shutdown" })
        #expect(linesA.all.last == "the simulator Phone A (\(Self.shutDown.udid)) stays booted: another run of xcmutate uses it (process 2), and shuts it down at its end")
        // Run 2 ends: it shuts the simulator down, as it was before run 1
        second.restore()
        #expect(fake.calls.last == ["shutdown", Self.shutDown.udid])
        #expect(linesB.all == ["shut down the simulator Phone A (\(Self.shutDown.udid)), which another run of xcmutate booted for itself, as it was before that run"])
    }

    @Test func aRunThatEndsFirstWithoutBootingLeavesTheSimulatorToTheOneThatBootedIt() {
        let fake = FakeSimctl(states: [Self.shutDown.udid: "Shutdown"])
        let directory = Self.temporaryDirectory()
        let first = DestinationBoot(simctl: fake.simctl, say: { _ in }, users: Self.users(directory, pid: 1))
        first.start(destinations: [Self.destination])
        _ = first.wait()
        let second = DestinationBoot(simctl: fake.simctl, say: { _ in Issue.record("nothing to say") }, users: Self.users(directory, pid: 2))
        second.start(destinations: [Self.destination])
        second.restore()
        #expect(!fake.calls.contains { $0[0] == "shutdown" })
        first.restore()
        #expect(fake.calls.last == ["shutdown", Self.shutDown.udid])
    }

    @Test func aMarkLeftByARunThatNoLongerExistsIsDropped() {
        let fake = FakeSimctl(states: [Self.shutDown.udid: "Booted"])
        let directory = Self.temporaryDirectory()
        // Process 9 booted it and ended without shutting it down (a second interrupt exits at once)
        let gone = Self.users(directory, pid: 9, alive: [1, 9])
        gone.withLock(Self.shutDown.udid) { gone.join(Self.shutDown.udid); gone.mark(Self.shutDown.udid) }
        let boot = DestinationBoot(simctl: fake.simctl, say: { _ in }, users: Self.users(directory, pid: 1))
        boot.start(destinations: [Self.destination])
        boot.restore()
        #expect(!fake.calls.contains { $0[0] == "shutdown" })
    }

    @Test func aSimulatorThatAnotherRunIsAboutToBootIsNotBootedAgain() {
        let fake = FakeSimctl(states: [Self.shutDown.udid: "Shutdown"])
        let directory = Self.temporaryDirectory()
        // Run 1 has marked it and not yet booted it
        let other = Self.users(directory, pid: 1)
        other.withLock(Self.shutDown.udid) { other.join(Self.shutDown.udid); other.mark(Self.shutDown.udid) }
        let boot = DestinationBoot(simctl: fake.simctl, say: { _ in Issue.record("nothing to say") }, users: Self.users(directory, pid: 2))
        boot.start(destinations: [Self.destination])
        // Still shut down when this run's tests start: the warning of before
        #expect(boot.wait().first?.hasPrefix("warning: the simulator Phone A (\(Self.shutDown.udid)) is not booted (state: Shutdown). xcodebuild boots") == true)
        #expect(!fake.calls.contains { $0[0] == "boot" })
        boot.restore()
        #expect(other.markedBy(Self.shutDown.udid) == 1)
    }

    @Test func aBootThatLosesToAnotherRunKeepsThatRunsMark() {
        let fake = FakeSimctl(states: [Self.shutDown.udid: "Shutdown"], failing: ["boot"])
        fake.failureOutput = "Unable to boot device in current state: Booted"
        let directory = Self.temporaryDirectory()
        let other = Self.users(directory, pid: 2)
        // Between this run's mark and its boot, run 2 marked the simulator and booted it
        let boot = DestinationBoot(simctl: { arguments, timeout, interrupt in
            if arguments[0] == "boot" {
                fake.states[Self.shutDown.udid] = "Booted"
                other.withLock(Self.shutDown.udid) { other.join(Self.shutDown.udid); other.mark(Self.shutDown.udid) }
            }
            return fake.simctl(arguments, timeout, interrupt)
        }, say: { _ in }, users: Self.users(directory, pid: 1))
        boot.start(destinations: [Self.destination])
        _ = boot.wait()
        boot.restore()
        #expect(other.markedBy(Self.shutDown.udid) == 2)
        #expect(!fake.calls.contains { $0[0] == "shutdown" })
    }

    @Test func aRecordOfAProcessWhoseNumberIsReusedDoesNotCount() {
        let fake = FakeSimctl(states: [Self.shutDown.udid: "Shutdown"])
        let directory = Self.temporaryDirectory()
        // Process 2 marked the simulator and ended; another process with the number 2 runs now
        let before = SimulatorUsers(directory: directory, processID: 2, identity: { _ in "an earlier start" })
        before.withLock(Self.shutDown.udid) { before.join(Self.shutDown.udid); before.mark(Self.shutDown.udid) }
        let boot = DestinationBoot(simctl: fake.simctl, say: { _ in }, users: Self.users(directory, pid: 1))
        boot.start(destinations: [Self.destination])
        #expect(boot.wait().isEmpty)
        boot.restore()
        #expect(fake.calls.filter { ["boot", "shutdown"].contains($0[0]) } == [["boot", Self.shutDown.udid], ["shutdown", Self.shutDown.udid]])
    }

    @Test func withoutARecordNothingIsBooted() throws {
        // The folder of the records cannot be made (a file is in its place): booting would leave nothing to shut it down
        let file = Self.temporaryDirectory().appendingPathComponent("a-file")
        FileManager.default.createFile(atPath: file.path, contents: nil)
        let fake = FakeSimctl(states: [Self.shutDown.udid: "Shutdown"])
        let boot = DestinationBoot(simctl: fake.simctl, say: { _ in }, users: Self.users(file, pid: 1))
        boot.start(destinations: [Self.destination])
        #expect(boot.wait().first?.contains("is not booted (state: Shutdown). xcodebuild boots") == true)
        boot.restore()
        #expect(!fake.calls.contains { ["boot", "shutdown"].contains($0[0]) })
    }

    @Test func aSimulatorShutDownDuringTheBuildIsWarnedAbout() {
        let fake = FakeSimctl(states: [Self.shutDown.udid: "Booted"])
        let boot = DestinationBoot(simctl: fake.simctl, say: { _ in }, users: Self.users(Self.temporaryDirectory(), pid: 1))
        boot.start(destinations: [Self.destination])
        fake.states[Self.shutDown.udid] = "Shutdown"
        #expect(boot.wait().count == 1)
        boot.restore()
        #expect(!fake.calls.contains { ["boot", "shutdown"].contains($0[0]) })
    }

    @Test func theStartTimeOfAProcess() {
        #if canImport(Darwin)
        #expect(SimulatorUsers.startTime(getpid())?.isEmpty == false)
        #endif
        #expect(SimulatorUsers.startTime(getpid()) == SimulatorUsers.startTime(getpid()))
        #expect(SimulatorUsers.startTime(99_999_999) == nil)
    }

    @Test func nothingToBootDoesNothing() {
        let fake = FakeSimctl(states: [:])
        let boot = DestinationBoot(simctl: fake.simctl, say: { _ in Issue.record("nothing to say") }, users: Self.users(Self.temporaryDirectory(), pid: 1))
        boot.start(destinations: ["platform=macOS"])
        #expect(boot.wait().isEmpty)
        boot.restore()
        #expect(fake.calls == [["list", "devices", "-j"]])
    }
}
