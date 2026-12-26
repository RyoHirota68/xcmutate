import Foundation
import MutatorCore

/// Looks up the iOS simulator named by `--destination` and whether it is booted.
///
/// When the simulator is not booted, `xcodebuild test-without-building` boots it for each invocation and shuts it
/// down again afterwards, which was measured at about 26 s per mutant instead of about 5 s. This type only reads
/// `xcrun simctl list devices -j`; `DestinationBoot` boots a shut-down destination once for the run and shuts it down
/// again at its end, and the warning here is for a simulator that it could not boot.
public enum SimulatorCheck {
    public struct Device: Equatable, Sendable {
        public var udid: String
        public var name: String
        public var state: String
        public var isBooted: Bool { state == "Booted" }
    }

    /// The key-value pairs of an `xcodebuild -destination` value (`platform=iOS Simulator,name=iPhone 16,OS=18.0`).
    static func fields(ofDestination destination: String) -> [String: String] {
        var result: [String: String] = [:]
        for part in destination.split(separator: ",") {
            let kv = part.split(separator: "=", maxSplits: 1)
            guard kv.count == 2 else { continue }
            result[kv[0].trimmingCharacters(in: .whitespaces)] = kv[1].trimmingCharacters(in: .whitespaces)
        }
        return result
    }

    /// The one simulator that the destination names, or `nil` when it cannot be decided: the destination is not a
    /// simulator (macOS, a physical device, `generic/…`), the id is not a known simulator, or a name matches
    /// no device or more than one.
    public static func device(forDestination destination: String, simctlJSON: Data) -> Device? {
        guard let root = try? JSONSerialization.jsonObject(with: simctlJSON) as? [String: Any],
              let runtimes = root["devices"] as? [String: [[String: Any]]] else { return nil }
        let fields = fields(ofDestination: destination)
        var candidates: [(runtime: String, device: Device)] = []
        for (runtime, devices) in runtimes {
            for entry in devices {
                guard let udid = entry["udid"] as? String, let name = entry["name"] as? String, let state = entry["state"] as? String,
                      (entry["isAvailable"] as? Bool) != false else { continue }
                candidates.append((runtime, Device(udid: udid, name: name, state: state)))
            }
        }
        if let id = fields["id"] {
            return candidates.first { $0.device.udid.caseInsensitiveCompare(id) == .orderedSame }?.device
        }
        guard let name = fields["name"], let platform = fields["platform"], platform.hasSuffix("Simulator") else { return nil }
        var matches = candidates.filter { $0.device.name == name }
        if let os = fields["OS"], os != "latest" {
            matches = matches.filter { runtimeVersion($0.runtime) == os }
        }
        return matches.count == 1 ? matches[0].device : nil
    }

    /// The simulators that a destination by name (`platform=… Simulator,name=…[,OS=…]`) matches; nil when it is not
    /// such a destination. More than one, or none, means that the destination does not name one simulator here.
    public static func candidates(forDestination destination: String, simctlJSON: Data) -> [Device]? {
        let fields = fields(ofDestination: destination)
        guard fields["id"] == nil, let name = fields["name"], let platform = fields["platform"], platform.hasSuffix("Simulator"),
              let root = try? JSONSerialization.jsonObject(with: simctlJSON) as? [String: Any],
              let runtimes = root["devices"] as? [String: [[String: Any]]] else { return nil }
        var result: [Device] = []
        for (runtime, devices) in runtimes {
            if let os = fields["OS"], os != "latest", runtimeVersion(runtime) != os { continue }
            for entry in devices where entry["name"] as? String == name && (entry["isAvailable"] as? Bool) != false {
                if let udid = entry["udid"] as? String { result.append(Device(udid: udid, name: name, state: entry["state"] as? String ?? "")) }
            }
        }
        return result.sorted { $0.udid < $1.udid }
    }

    /// Why `--workers` cannot create simulators like the one of a destination by name, or nil when it names one.
    public static func workersRefusal(forDestination destination: String, simctlJSON: Data) -> String? {
        guard let found = candidates(forDestination: destination, simctlJSON: simctlJSON), found.count != 1 else { return nil }
        if found.isEmpty {
            return "--workers: the destination \(destination) names no simulator on this Mac (`xcrun simctl list devices` lists them); give one that exists, by its name and OS or as id=<UDID>"
        }
        return "--workers: the destination \(destination) names \(found.count) simulators on this Mac (\(found.map { "\($0.udid) \($0.state)" }.joined(separator: ", "))), so it is not known which one to create workers like; give one of them as id=<UDID>, or add OS=<version>"
    }

    /// The OS version of a runtime identifier: `com.apple.CoreSimulator.SimRuntime.iOS-18-0` → `18.0`. Some runtimes
    /// carry more after the version (`…SimRuntime.iOS-27-2-iPhone19-4`); the version is the numbers after the platform.
    static func runtimeVersion(_ runtime: String) -> String? {
        guard let last = runtime.split(separator: ".").last else { return nil }
        let numbers = last.split(separator: "-").dropFirst().prefix { $0.allSatisfy(\.isNumber) }
        return numbers.isEmpty ? nil : numbers.joined(separator: ".")
    }

    /// A destination that names the simulator `udid` by its name and OS version (`platform=iOS Simulator,name=iPhone
    /// 16,OS=18.0`), which works on another Mac with a simulator of that name, unlike its UDID; nil when that would
    /// not name this one simulator (another simulator has the same name and version, or the runtime is not known).
    public static func destinationByName(udid: String, simctlJSON: Data) -> String? {
        guard let root = try? JSONSerialization.jsonObject(with: simctlJSON) as? [String: Any],
              let runtimes = root["devices"] as? [String: [[String: Any]]] else { return nil }
        for (runtime, devices) in runtimes {
            guard let entry = devices.first(where: { ($0["udid"] as? String)?.caseInsensitiveCompare(udid) == .orderedSame }),
                  let name = entry["name"] as? String, !name.contains(","), let version = runtimeVersion(runtime),
                  let platform = runtime.split(separator: ".").last?.split(separator: "-").first else { continue }
            let os = platform == "xrOS" ? "visionOS" : String(platform)
            let destination = "platform=\(os) Simulator,name=\(name),OS=\(version)"
            return device(forDestination: destination, simctlJSON: simctlJSON)?.udid.caseInsensitiveCompare(udid) == .orderedSame ? destination : nil
        }
        return nil
    }

    /// The warning for a simulator that is not booted; `nil` when it is booted. `source`: where the destination came
    /// from (`RunSession.source(of:settings:)`); when it came from the config file, the warning says so and how to
    /// give another destination (on GitHub Actions: the action's input, which boots the simulator it names).
    /// `bootFailure`: why the run could not boot it itself (`DestinationBoot`).
    public static func warning(for device: Device, source: String = "the command line", githubActions: Bool = false,
                               bootFailure: String? = nil) -> String? {
        guard !device.isBooted else { return nil }
        var text = """
        warning: the simulator \(device.name) (\(device.udid)) is not booted (state: \(device.state))\
        \(bootFailure.map { ", and the run could not boot it (\($0))" } ?? ""). \
        xcodebuild boots a simulator that is not running for each test run and shuts it down again afterwards, \
        so every mutant pays for a boot and the run becomes several times slower. Boot it first and leave it running: \
        xcrun simctl boot \(device.udid)
        """
        if DestinationAdvice.isFromFile(source) {
            text += "\n  The destination came from \(source). " + (githubActions
                ? "On GitHub Actions, write it in the input destination of the action (destination: platform=iOS Simulator,name=\(device.name)): the action boots the simulator it names, and the input wins over the file."
                : "--destination on the command line wins over the file.")
        }
        return text
    }

    /// The platform that a destination builds for, or nil when it cannot be told: `platform=macOS`,
    /// `platform=iOS Simulator,…`, `generic/platform=iOS`, or `id=<UDID>` of a simulator (its runtime says which).
    /// The id of a Mac or of a physical device is not looked up.
    /// A destination written without `=`, which some agents' permission checks hold for approval: `macOS` for
    /// `platform=macOS`, and a simulator's UDID for `id=<UDID>`. A destination with `=` is returned as it is; nil for
    /// any other value without `=`, which `xcodebuild -destination` does not take either.
    public static func expandingShorthand(_ destination: String) -> String? {
        if destination.contains("=") { return destination }
        if destination.caseInsensitiveCompare("macOS") == .orderedSame { return "platform=macOS" }
        return UUID(uuidString: destination) != nil ? "id=\(destination)" : nil
    }

    /// Why a destination without `=` that `expandingShorthand` does not know is refused.
    public static func unknownShorthand(_ destination: String) -> String {
        "--destination \(destination): a destination is 'key=value' pairs, as for xcodebuild -destination ('platform=macOS', 'id=<UDID>'); without `=`, only macOS and a simulator's UDID are understood (xcrun simctl list devices shows the UDIDs)."
    }

    public static func platform(forDestination destination: String, simctlJSON: () -> Data?) -> TargetPlatform? {
        var fields = fields(ofDestination: destination)
        if let generic = fields["generic/platform"] { fields["platform"] = generic }
        if let platform = fields["platform"] { return TargetPlatform(destinationPlatform: platform, variant: fields["variant"]) }
        guard let id = fields["id"], let data = simctlJSON(),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let runtimes = root["devices"] as? [String: [[String: Any]]] else { return nil }
        for (runtime, devices) in runtimes where devices.contains(where: { ($0["udid"] as? String)?.caseInsensitiveCompare(id) == .orderedSame }) {
            // `com.apple.CoreSimulator.SimRuntime.iOS-18-0`
            guard let name = runtime.split(separator: ".").last?.split(separator: "-").first else { return nil }
            let os = name == "xrOS" ? "visionOS" : String(name)
            return TargetPlatform(destinationPlatform: os + " Simulator")
        }
        return nil
    }

    public static func platform(forDestination destination: String, interruptedBy stop: RunStop?) -> TargetPlatform? {
        platform(forDestination: destination) { deviceListJSON(interruptedBy: stop) }
    }

    /// The output of `xcrun simctl list devices -j` (it only reads), or nil when it cannot be had.
    public static func deviceListJSON(interruptedBy stop: RunStop?) -> Data? {
        (try? Subprocess.capture(["/usr/bin/xcrun", "simctl", "list", "devices", "-j"], timeout: 60, interruptedBy: stop)).flatMap { $0.status == 0 ? Data($0.output.utf8) : nil }
    }

    /// `deviceListJSON(interruptedBy: nil)`.
    public static func deviceListJSON() -> Data? { deviceListJSON(interruptedBy: nil) }

    /// The simulator that the destination names, read from `xcrun simctl list devices -j`; nil if it is not one simulator.
    public static func simulator(forDestination destination: String, interruptedBy stop: RunStop?) -> Device? {
        let fields = fields(ofDestination: destination)
        guard fields["id"] != nil || fields["name"] != nil else { return nil }
        guard let result = try? Subprocess.capture(["/usr/bin/xcrun", "simctl", "list", "devices", "-j"], timeout: 60, interruptedBy: stop), result.status == 0 else { return nil }
        return device(forDestination: destination, simctlJSON: Data(result.output.utf8))
    }

    /// Reads the simulator list and returns the warning, if any. Any failure (no `simctl`, a timeout) means no warning.
    public static func warning(forDestination destination: String, source: String = "the command line",
                               githubActions: Bool = DestinationAdvice.onGitHubActions, interruptedBy stop: RunStop?) -> String? {
        let fields = fields(ofDestination: destination)
        guard fields["id"] != nil || fields["name"] != nil else { return nil }
        guard let result = try? Subprocess.capture(["/usr/bin/xcrun", "simctl", "list", "devices", "-j"], timeout: 60, interruptedBy: stop), result.status == 0,
              let device = device(forDestination: destination, simctlJSON: Data(result.output.utf8)) else { return nil }
        return warning(for: device, source: source, githubActions: githubActions)
    }
}

/// What to tell someone whose destination does not work: where it came from and how to give another one.
public enum DestinationAdvice {
    /// The run was started by the GitHub Action of this tool (its step sets `XCMUTATE_GITHUB_ACTION`), whose input
    /// `destination` the messages can then name. A workflow that runs the tool itself gets the advice for the command line.
    public static var onGitHubActions: Bool { ProcessInfo.processInfo.environment[ToolNaming.environmentPrefix + "GITHUB_ACTION"] == "1" }

    /// Whether `source` (`RunSession.source(of:settings:)`) names the config file.
    static func isFromFile(_ source: String) -> Bool {
        source.hasPrefix("--profile ") || source.hasPrefix("`run` in ")
    }

    /// How to give another destination, for where the destination came from and where the run is.
    static func howToChange(source: String, githubActions: Bool) -> String {
        let device = "'platform=iOS Simulator,name=<device name>'"
        if isFromFile(source) {
            if githubActions {
                return "It came from \(source), which names a simulator of the Mac where the file was written. On GitHub Actions, write the simulator of the runner in the input destination of the action (destination: platform=iOS Simulator,name=<device name>): the action boots it, and the input wins over the file. A step with `xcrun simctl list devices available` lists the simulators of the runner."
            }
            return "It came from \(source). Pass --destination \(device) (the command line wins over the file), or change the destination in the file. `xcrun simctl list devices available` lists the simulators of this Mac."
        }
        return "Name a simulator by its device name, for example 'platform=iOS Simulator,name=iPhone 17 Pro' (add ',OS=<version>' to choose a runtime). `xcrun simctl list devices available` lists the simulators of this Mac."
    }
}
