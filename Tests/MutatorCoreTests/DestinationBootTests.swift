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
        init(states: [String: String], failing: Set<String> = []) {
            self.states = states
            self.failing = failing
        }
        var calls: [[String]] { lock.withLock { recorded } }
        var simctl: DestinationBoot.Simctl {
            { arguments, _, _ in
                self.lock.withLock {
                    self.recorded.append(arguments)
                    if self.failing.contains(arguments[0]) { return (1, "An error was encountered processing the command\nmore") }
                    switch arguments[0] {
                    case "list":
                        let devices = self.states.sorted { $0.key < $1.key }.map { #"{"udid": "\#($0.key)", "name": "Phone", "state": "\#($0.value)", "isAvailable": true}"# }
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

    @Test func picksOnlyShutDownSimulatorsEachOnce() {
        let json = SimulatorCheckTests.json
        let found = DestinationBoot.shutDown(destinations: [
            "id=AAAAAAAA-0000-0000-0000-000000000001",               // shut down
            "platform=iOS Simulator,id=aaaaaaaa-0000-0000-0000-000000000001", // the same one again
            "id=AAAAAAAA-0000-0000-0000-000000000002",               // booted
            "platform=iOS Simulator,name=Phone A",                   // two runtimes: not one simulator
            "platform=iOS Simulator,name=Phone A,OS=17.5",           // booted
            "platform=macOS", "id=AAAAAAAA-0000-0000-0000-000000000003", // not a simulator; not available
        ], simctlJSON: json)
        #expect(found.map(\.udid) == ["AAAAAAAA-0000-0000-0000-000000000001"])
        let byName = DestinationBoot.shutDown(destinations: ["platform=iOS Simulator,name=Phone A,OS=18.0"], simctlJSON: json)
        #expect(byName.map(\.udid) == ["AAAAAAAA-0000-0000-0000-000000000001"])
        let otherState = Data(#"{"devices": {"com.apple.CoreSimulator.SimRuntime.iOS-18-0": [{"udid": "B", "name": "P", "state": "Booting", "isAvailable": true}]}}"#.utf8)
        #expect(DestinationBoot.shutDown(destinations: ["id=B"], simctlJSON: otherState).isEmpty)
    }

    @Test func bootsOnceAndShutsDownAgainAtTheEnd() {
        let fake = FakeSimctl(states: [Self.shutDown.udid: "Shutdown"])
        let lines = Lines()
        let boot = DestinationBoot(simctl: fake.simctl, say: lines.say)
        boot.start([Self.shutDown])
        #expect(boot.wait().isEmpty)
        #expect(boot.wait().isEmpty)
        #expect(fake.calls == [["boot", Self.shutDown.udid], ["bootstatus", Self.shutDown.udid, "-b"]])
        boot.restore()
        #expect(fake.calls.suffix(2) == [["list", "devices", "-j"], ["shutdown", Self.shutDown.udid]])
        #expect(fake.states[Self.shutDown.udid] == "Shutdown")
        // Once only
        boot.restore()
        #expect(fake.calls.count == 4)
        #expect(lines.all.count == 3)
        #expect(lines.all[0].contains("is shut down; booting it once for this run"))
        #expect(lines.all[1] == "the simulator Phone A (\(Self.shutDown.udid)) is booted for this run")
        #expect(lines.all[2] == "shut down the simulator Phone A (\(Self.shutDown.udid)) again, as it was before the run")
    }

    @Test func aBootThatFailsIsAWarningAndNothingIsShutDown() throws {
        let fake = FakeSimctl(states: [Self.shutDown.udid: "Shutdown"], failing: ["boot"])
        let lines = Lines()
        let boot = DestinationBoot(simctl: fake.simctl, say: lines.say)
        boot.start([Self.shutDown])
        let warnings = boot.wait(source: "--profile pr in xcmutate.yml", githubActions: true)
        let warning = try #require(warnings.first)
        #expect(warnings.count == 1)
        #expect(warning.hasPrefix("warning: the simulator Phone A (\(Self.shutDown.udid)) is not booted (state: Shutdown), and the run could not boot it (`xcrun simctl boot` ended with status 1: An error was encountered processing the command). xcodebuild boots"))
        #expect(warning.contains("The destination came from --profile pr in xcmutate.yml. On GitHub Actions"))
        boot.restore()
        #expect(fake.calls == [["boot", Self.shutDown.udid]])
        #expect(lines.all.count == 1)
    }

    @Test func aBootThatDoesNotFinishIsShutDownAgain() {
        let fake = FakeSimctl(states: [Self.shutDown.udid: "Shutdown"], failing: ["bootstatus"])
        let boot = DestinationBoot(simctl: fake.simctl, say: { _ in })
        boot.start([Self.shutDown])
        #expect(boot.wait().first?.contains("could not boot it (`xcrun simctl bootstatus -b` did not report the boot as finished)") == true)
        boot.restore()
        #expect(fake.calls.last == ["shutdown", Self.shutDown.udid])
    }

    @Test func aSimulatorThatIsShutDownAlreadyAtTheEndIsLeftAlone() {
        let fake = FakeSimctl(states: [Self.shutDown.udid: "Shutdown"])
        let lines = Lines()
        let boot = DestinationBoot(simctl: fake.simctl, say: lines.say)
        boot.start([Self.shutDown])
        _ = boot.wait()
        fake.states[Self.shutDown.udid] = "Shutdown"
        boot.restore()
        #expect(fake.calls.last == ["list", "devices", "-j"])
        #expect(!lines.all.contains { $0.hasPrefix("shut down") })
    }

    @Test func aFailedShutdownIsSaidWithTheCommand() {
        let fake = FakeSimctl(states: [Self.shutDown.udid: "Shutdown"], failing: ["shutdown"])
        let lines = Lines()
        let boot = DestinationBoot(simctl: fake.simctl, say: lines.say)
        boot.start([Self.shutDown])
        boot.restore()   // without wait: an interrupt before the baseline
        #expect(lines.all.last == "warning: the simulator Phone A (\(Self.shutDown.udid)), which this run booted, could not be shut down again (status 1: An error was encountered processing the command); `xcrun simctl shutdown \(Self.shutDown.udid)` does it")
    }

    @Test func nothingToBootDoesNothing() {
        let fake = FakeSimctl(states: [:])
        let boot = DestinationBoot(simctl: fake.simctl, say: { _ in Issue.record("nothing to say") })
        boot.start([])
        #expect(boot.wait().isEmpty)
        boot.restore()
        #expect(fake.calls.isEmpty)
    }
}
