import Foundation
@testable import MutatorRunner
import Testing

@Suite("Simulator state check")
struct SimulatorCheckTests {
    static let json = Data("""
    {"devices": {
      "com.apple.CoreSimulator.SimRuntime.iOS-18-0": [
        {"udid": "AAAAAAAA-0000-0000-0000-000000000001", "name": "Phone A", "state": "Shutdown", "isAvailable": true},
        {"udid": "AAAAAAAA-0000-0000-0000-000000000002", "name": "Phone B", "state": "Booted", "isAvailable": true},
        {"udid": "AAAAAAAA-0000-0000-0000-000000000003", "name": "Gone", "state": "Shutdown", "isAvailable": false}
      ],
      "com.apple.CoreSimulator.SimRuntime.iOS-17-5": [
        {"udid": "AAAAAAAA-0000-0000-0000-000000000004", "name": "Phone A", "state": "Booted", "isAvailable": true}
      ]
    }}
    """.utf8)

    @Test func aDestinationWithoutEqualsSignsIsExpanded() {
        #expect(SimulatorCheck.expandingShorthand("macOS") == "platform=macOS")
        #expect(SimulatorCheck.expandingShorthand("macos") == "platform=macOS")
        #expect(SimulatorCheck.expandingShorthand("AAAAAAAA-0000-0000-0000-000000000002") == "id=AAAAAAAA-0000-0000-0000-000000000002")
        #expect(SimulatorCheck.expandingShorthand("aaaaaaaa-0000-0000-0000-000000000002") == "id=aaaaaaaa-0000-0000-0000-000000000002")
        // With `=` the destination is xcodebuild's own, and stays as it is
        #expect(SimulatorCheck.expandingShorthand("platform=iOS Simulator,name=Phone A") == "platform=iOS Simulator,name=Phone A")
        #expect(SimulatorCheck.expandingShorthand("id=macOS") == "id=macOS")
        // Anything else without `=` is not guessed: not a simulator's name, not a platform other than macOS
        for unknown in ["Phone A", "iOS", "macOS Simulator", "AAAAAAAA-0000-0000-0000-00000000000", "", "id"] {
            #expect(SimulatorCheck.expandingShorthand(unknown) == nil, "\(unknown)")
        }
        let message = SimulatorCheck.unknownShorthand("Phone A")
        #expect(message.hasPrefix("--destination Phone A: "))
        #expect(message.contains("only macOS and a simulator's UDID"))
        // The expanded forms mean what xcodebuild's own do
        #expect(SimulatorCheck.platform(forDestination: SimulatorCheck.expandingShorthand("macOS")!) { nil }?.os == "macOS")
        let udid = SimulatorCheck.expandingShorthand("AAAAAAAA-0000-0000-0000-000000000002")!
        #expect(SimulatorCheck.device(forDestination: udid, simctlJSON: Self.json)?.name == "Phone B")
    }

    @Test func findsTheDeviceById() {
        let device = SimulatorCheck.device(forDestination: "id=aaaaaaaa-0000-0000-0000-000000000001", simctlJSON: Self.json)
        #expect(device == SimulatorCheck.Device(udid: "AAAAAAAA-0000-0000-0000-000000000001", name: "Phone A", state: "Shutdown"))
        #expect(SimulatorCheck.device(forDestination: "platform=iOS Simulator, id=AAAAAAAA-0000-0000-0000-000000000002", simctlJSON: Self.json)?.isBooted == true)
    }

    @Test func findsTheDeviceByNameOnlyWhenItIsUnambiguous() {
        #expect(SimulatorCheck.device(forDestination: "platform=iOS Simulator,name=Phone B", simctlJSON: Self.json)?.udid.hasSuffix("2") == true)
        // Two runtimes have a "Phone A": undecided without OS, decided with it.
        #expect(SimulatorCheck.device(forDestination: "platform=iOS Simulator,name=Phone A", simctlJSON: Self.json) == nil)
        #expect(SimulatorCheck.device(forDestination: "platform=iOS Simulator,name=Phone A,OS=18.0", simctlJSON: Self.json)?.udid.hasSuffix("1") == true)
        #expect(SimulatorCheck.device(forDestination: "platform=iOS Simulator,name=Phone A,OS=17.5", simctlJSON: Self.json)?.udid.hasSuffix("4") == true)
    }

    @Test func undecidedDestinationsGiveNothing() {
        for destination in ["platform=macOS", "generic/platform=iOS Simulator", "id=00008030-000000000000002E", "platform=iOS,name=Phone B",
                            "platform=iOS Simulator,name=Nobody", "platform=iOS Simulator,name=Gone", "id=AAAAAAAA-0000-0000-0000-000000000003"] {
            #expect(SimulatorCheck.device(forDestination: destination, simctlJSON: Self.json) == nil, "\(destination)")
        }
        #expect(SimulatorCheck.device(forDestination: "id=AAAAAAAA-0000-0000-0000-000000000001", simctlJSON: Data("not json".utf8)) == nil)
    }

    @Test func warnsOnlyWhenNotBooted() throws {
        let shutdown = try #require(SimulatorCheck.device(forDestination: "id=AAAAAAAA-0000-0000-0000-000000000001", simctlJSON: Self.json))
        let message = try #require(SimulatorCheck.warning(for: shutdown))
        #expect(message.contains("is not booted (state: Shutdown)"))
        #expect(message.contains("shuts it down again"))
        #expect(message.hasSuffix("xcrun simctl boot AAAAAAAA-0000-0000-0000-000000000001"))
        let booted = try #require(SimulatorCheck.device(forDestination: "id=AAAAAAAA-0000-0000-0000-000000000002", simctlJSON: Self.json))
        #expect(SimulatorCheck.warning(for: booted) == nil)
        // A destination from the config file: where it came from, and on GitHub Actions the input that boots it
        let fromFile = try #require(SimulatorCheck.warning(for: shutdown, source: "--profile pr in xcmutate.yml", githubActions: true))
        #expect(fromFile.contains("The destination came from --profile pr in xcmutate.yml. On GitHub Actions, write it in the input destination of the action (destination: platform=iOS Simulator,name=\(shutdown.name)): the action boots the simulator it names"))
        let local = try #require(SimulatorCheck.warning(for: shutdown, source: "`run` in xcmutate.yml", githubActions: false))
        #expect(local.contains("--destination on the command line wins over the file") && !local.contains("GitHub"))
    }
}
