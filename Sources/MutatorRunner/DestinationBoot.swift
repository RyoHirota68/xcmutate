import Foundation

/// Boots the simulators that the destinations name when they are shut down, once for the whole run, and shuts them
/// down again when the run ends, so that each is left in the state it was found in.
///
/// `xcodebuild test-without-building` boots a simulator that is not running and shuts it down again when it ends, so
/// without this every mutant and every run without mutants paid for a boot (65 s instead of 16.7 s per mutant on an
/// app-hosted test target). Booting once touches the same device fewer times. A simulator that is booted, booting or
/// in any state other than `Shutdown` is left alone, and only a simulator that this run booted is shut down. The
/// simulators that `--workers` creates are not destinations here: `SimulatorWorkers` boots and deletes them.
///
/// The boot runs in the background while the build runs (`start`); `wait` is called before the first test run.
final class DestinationBoot: @unchecked Sendable {
    /// Runs `xcrun simctl` with these arguments: the exit status and the output, or nil when it could not be run.
    typealias Simctl = @Sendable (_ arguments: [String], _ timeout: TimeInterval, _ ignoresInterrupt: Bool) -> (status: Int32, output: String)?

    static let liveSimctl: Simctl = { arguments, timeout, ignoresInterrupt in
        try? Subprocess.capture(["/usr/bin/xcrun", "simctl"] + arguments, timeout: timeout, ignoresInterrupt: ignoresInterrupt)
    }

    private let simctl: Simctl
    private let say: (String) -> Void
    private let lock = NSLock()
    private let group = DispatchGroup()
    private var started: [SimulatorCheck.Device] = []
    private var bootedByRun: [SimulatorCheck.Device] = []
    private var failures: [(device: SimulatorCheck.Device, reason: String)] = []
    private var waited = false

    init(simctl: @escaping Simctl = DestinationBoot.liveSimctl, say: @escaping (String) -> Void = progress) {
        self.simctl = simctl
        self.say = say
    }

    /// The simulators among `destinations` that are shut down, each once, in the order of the destinations. A
    /// destination that does not name one simulator (macOS, a device, a name that matches several) gives none.
    static func shutDown(destinations: [String], simctlJSON: Data) -> [SimulatorCheck.Device] {
        var seen: Set<String> = []
        var result: [SimulatorCheck.Device] = []
        for destination in destinations {
            guard let device = SimulatorCheck.device(forDestination: destination, simctlJSON: simctlJSON),
                  device.state == "Shutdown", seen.insert(device.udid.uppercased()).inserted else { continue }
            result.append(device)
        }
        return result
    }

    /// Starts booting `devices` in the background, one after the other.
    func start(_ devices: [SimulatorCheck.Device]) {
        guard !devices.isEmpty else { return }
        lock.withLock { started = devices }
        for device in devices {
            say("the simulator \(device.name) (\(device.udid)) is shut down; booting it once for this run, and shutting it down again at the end (otherwise xcodebuild boots it and shuts it down for every test run)...")
        }
        group.enter()
        DispatchQueue.global().async { [self] in
            defer { group.leave() }
            for device in devices {
                let outcome = boot(device)
                lock.withLock {
                    switch outcome {
                    case .success: bootedByRun.append(device)
                    case let .failure(reason): failures.append((device, reason))
                    }
                }
            }
        }
    }

    enum Outcome { case success, failure(String) }

    private func boot(_ device: SimulatorCheck.Device) -> Outcome {
        guard let result = simctl(["boot", device.udid], 300, false) else { return .failure("`xcrun simctl boot` could not be run") }
        guard result.status == 0 else { return .failure("`xcrun simctl boot` ended with status \(result.status): \(Self.firstLine(result.output))") }
        // Booted from here on: shut down at the end even when the wait for the boot to finish fails
        guard let wait = simctl(["bootstatus", device.udid, "-b"], 600, false), wait.status == 0 else {
            lock.withLock { bootedByRun.append(device) }
            return .failure("`xcrun simctl bootstatus -b` did not report the boot as finished")
        }
        return .success
    }

    /// Waits until the boots that `start` began have ended, says how they ended, and returns a warning for each
    /// simulator that could not be booted (the run goes on; xcodebuild then boots it for each test run, as before).
    func wait(source: String = "the command line", githubActions: Bool = false) -> [String] {
        let first = lock.withLock { () -> Bool in
            defer { waited = true }
            return !waited && !started.isEmpty
        }
        guard first else { return [] }
        group.wait()
        let (booted, failed) = lock.withLock { (bootedByRun, failures) }
        for device in booted where !failed.contains(where: { $0.device.udid == device.udid }) {
            say("the simulator \(device.name) (\(device.udid)) is booted for this run")
        }
        return failed.map { failure in
            var device = failure.device
            device.state = "Shutdown"
            return SimulatorCheck.warning(for: device, source: source, githubActions: githubActions, bootFailure: failure.reason) ?? ""
        }
    }

    /// Shuts down again the simulators that this run booted, unless they are shut down already. Runs also after an
    /// interrupt (Ctrl-C), like the clean-up of worker simulators.
    func restore() {
        guard lock.withLock({ !started.isEmpty }) else { return }
        group.wait()
        let devices = lock.withLock { () -> [SimulatorCheck.Device] in
            defer { bootedByRun = [] }
            return bootedByRun
        }
        guard !devices.isEmpty else { return }
        let json = simctl(["list", "devices", "-j"], 60, true).flatMap { $0.status == 0 ? Data($0.output.utf8) : nil }
        for device in devices {
            if let json, let now = SimulatorCheck.device(forDestination: "id=\(device.udid)", simctlJSON: json), now.state == "Shutdown" { continue }
            let result = simctl(["shutdown", device.udid], 120, true)
            if result?.status == 0 {
                say("shut down the simulator \(device.name) (\(device.udid)) again, as it was before the run")
            } else {
                say("warning: the simulator \(device.name) (\(device.udid)), which this run booted, could not be shut down again (\(result.map { "status \($0.status): \(Self.firstLine($0.output))" } ?? "`xcrun simctl shutdown` could not be run")); `xcrun simctl shutdown \(device.udid)` does it")
            }
        }
    }

    static func firstLine(_ text: String) -> String {
        text.split(whereSeparator: \.isNewline).first.map { String($0).trimmingCharacters(in: .whitespaces) } ?? "no output"
    }
}
