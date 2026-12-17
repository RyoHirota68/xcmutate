#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
import Foundation

/// Boots the simulators that the destinations name when they are shut down, once for the whole run, and shuts them
/// down again when the run ends, so that each is left in the state it was found in.
///
/// `xcodebuild test-without-building` boots a simulator that is not running and shuts it down again when it ends, so
/// without this every mutant and every run without mutants paid for a boot (65 s instead of 16.7 s per mutant on an
/// app-hosted test target). Booting once touches the same device fewer times. A simulator that is booted, booting or
/// in any state other than `Shutdown` is left alone. The simulators that `--workers` creates are not destinations
/// here: `SimulatorWorkers` boots and deletes them.
///
/// Several runs of this tool may use one simulator at the same time. Each run that uses a simulator destination is
/// recorded as one of its users (`SimulatorUsers`), and a simulator that a run booted is shut down by the last of its
/// users to end, so that no run shuts down a simulator that another run is still testing on.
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
    private let users: SimulatorUsers
    private let lock = NSLock()
    private let group = DispatchGroup()
    /// The simulators of which this run is a user.
    private var joined: [SimulatorCheck.Device] = []
    private var booting: [SimulatorCheck.Device] = []
    private var booted: [SimulatorCheck.Device] = []
    private var failures: [(device: SimulatorCheck.Device, reason: String)] = []
    private var waited = false
    private var restored = false

    init(simctl: @escaping Simctl = DestinationBoot.liveSimctl, say: @escaping (String) -> Void = progress, users: SimulatorUsers = .live) {
        self.simctl = simctl
        self.say = say
        self.users = users
    }

    /// The simulators that `destinations` name, each once, in the order of the destinations. A destination that does
    /// not name one simulator (macOS, a device, a name that matches several) gives none.
    static func simulators(destinations: [String], simctlJSON: Data) -> [SimulatorCheck.Device] {
        var seen: Set<String> = []
        var result: [SimulatorCheck.Device] = []
        for destination in destinations {
            guard let device = SimulatorCheck.device(forDestination: destination, simctlJSON: simctlJSON),
                  seen.insert(device.udid.uppercased()).inserted else { continue }
            result.append(device)
        }
        return result
    }

    private func listJSON() -> Data? {
        simctl(["list", "devices", "-j"], 60, true).flatMap { $0.status == 0 ? Data($0.output.utf8) : nil }
    }

    private func state(of udid: String) -> String? {
        listJSON().flatMap { SimulatorCheck.device(forDestination: "id=\(udid)", simctlJSON: $0)?.state }
    }

    /// Records this run as a user of the simulators that `destinations` name, and starts booting, in the background
    /// and one after the other, those that are shut down.
    func start(destinations: [String]) {
        guard let json = listJSON() else { return }
        var toBoot: [SimulatorCheck.Device] = []
        for found in Self.simulators(destinations: destinations, simctlJSON: json) {
            // The state is read again under the lock: another run may be booting or shutting down the simulator
            let boot = users.withLock(found.udid) { () -> SimulatorCheck.Device? in
                users.join(found.udid)
                // Shut down but marked by another run that uses it: that run is about to boot it
                guard state(of: found.udid) == "Shutdown", users.markedBy(found.udid).map({ $0 == users.processID || $0 <= 0 || !users.isAlive($0) }) ?? true else { return nil }
                users.mark(found.udid)
                return SimulatorCheck.Device(udid: found.udid, name: found.name, state: "Shutdown")
            }
            lock.withLock { joined.append(found) }
            if let boot { toBoot.append(boot) }
        }
        guard !toBoot.isEmpty else { return }
        lock.withLock { booting = toBoot }
        for device in toBoot {
            say("the simulator \(device.name) (\(device.udid)) is shut down; booting it once for this run, and shutting it down again at the end (otherwise xcodebuild boots it and shuts it down for every test run)...")
        }
        group.enter()
        DispatchQueue.global().async { [self] in
            defer { group.leave() }
            for device in toBoot {
                let failure = boot(device)
                lock.withLock {
                    if let failure { failures.append((device, failure)) }
                }
            }
        }
    }

    /// Boots `device`; nil when it is booted, else why not. A device that this run started to boot stays marked as
    /// booted by a run (and is shut down at the end) even when the wait for the boot to finish fails.
    private func boot(_ device: SimulatorCheck.Device) -> String? {
        // Not cut short by an interrupt: a boot that was asked for goes on in CoreSimulator even when the client is
        // stopped, and the run must know whether it booted the simulator in order to shut it down again
        let result = simctl(["boot", device.udid], 300, true)
        if result?.status != 0 {
            let reason = result.map { "`xcrun simctl boot` ended with status \($0.status): \(Self.firstLine($0.output))" } ?? "`xcrun simctl boot` could not be run"
            // Booted by someone else in the meantime: not this run's to shut down
            let bootedElsewhere = result?.output.contains("current state: Booted") == true
            let now = state(of: device.udid)
            if bootedElsewhere || now == nil || now == "Shutdown" {
                // Only this run's mark: another run that booted it in the meantime keeps its own
                users.withLock(device.udid) { if users.markedBy(device.udid) == users.processID { users.unmark(device.udid) } }
                return reason
            }
            lock.withLock { booted.append(device) }
            return reason
        }
        lock.withLock { booted.append(device) }
        guard let wait = simctl(["bootstatus", device.udid, "-b"], 600, false), wait.status == 0 else {
            return "`xcrun simctl bootstatus -b` did not report the boot as finished"
        }
        return nil
    }

    /// Waits until the boots that `start` began have ended, says how they ended, and returns a warning for each
    /// simulator that could not be booted (the run goes on; xcodebuild then boots it for each test run, as before).
    func wait(source: String = "the command line", githubActions: Bool = false) -> [String] {
        let first = lock.withLock { () -> Bool in
            defer { waited = true }
            return !waited && !booting.isEmpty
        }
        guard first else { return [] }
        group.wait()
        let (done, failed) = lock.withLock { (booted, failures) }
        for device in done where !failed.contains(where: { $0.device.udid == device.udid }) {
            say("the simulator \(device.name) (\(device.udid)) is booted for this run")
        }
        return failed.map { failure in
            var device = failure.device
            device.state = "Shutdown"
            return SimulatorCheck.warning(for: device, source: source, githubActions: githubActions, bootFailure: failure.reason) ?? ""
        }
    }

    /// Ends this run's use of its simulator destinations. A simulator that a run of this tool booted is shut down
    /// when no other run uses it any more, unless it is shut down already; while another run uses it, that run shuts
    /// it down at its end. Runs also after an interrupt (Ctrl-C), like the clean-up of worker simulators.
    func restore() {
        let devices = lock.withLock { () -> [SimulatorCheck.Device] in
            defer { restored = true }
            return restored ? [] : joined
        }
        guard !devices.isEmpty else { return }
        group.wait()
        let ownBoots = Set(lock.withLock { booted.map(\.udid) })
        for device in devices {
            users.withLock(device.udid) {
                let leaving = users.leave(device.udid)
                let own = ownBoots.contains(device.udid)
                guard leaving.marked else { return }
                guard leaving.others.isEmpty else {
                    if own {
                        say("the simulator \(device.name) (\(device.udid)) stays booted: another run of \(ToolInfo.name) uses it (process \(leaving.others.map(String.init).joined(separator: ", "))), and shuts it down at its end")
                    }
                    return
                }
                users.unmark(device.udid)
                if state(of: device.udid) == "Shutdown" { return }
                let result = simctl(["shutdown", device.udid], 120, true)
                if result?.status == 0 {
                    say(own ? "shut down the simulator \(device.name) (\(device.udid)) again, as it was before the run"
                        : "shut down the simulator \(device.name) (\(device.udid)), which another run of \(ToolInfo.name) booted for itself, as it was before that run")
                } else {
                    say("warning: the simulator \(device.name) (\(device.udid)), which \(own ? "this run" : "another run of \(ToolInfo.name)") booted, could not be shut down again (\(result.map { "status \($0.status): \(Self.firstLine($0.output))" } ?? "`xcrun simctl shutdown` could not be run")); `xcrun simctl shutdown \(device.udid)` does it")
                }
            }
        }
    }

    static func firstLine(_ text: String) -> String {
        text.split(whereSeparator: \.isNewline).first.map { String($0).trimmingCharacters(in: .whitespaces) } ?? "no output"
    }
}

/// The runs of this tool that use a simulator, and whether one of them booted it, so that the last of them shuts it
/// down: a directory per simulator under `~/Library/Caches/xcmutate/simulator-users` (not under the temporary
/// directory, which differs between sessions and between tools that start runs), with a file per run (`users/<process id>`) and the
/// file `booted` while a run's boot stands. A file of a process that no longer exists does not count.
struct SimulatorUsers: Sendable {
    var directory: URL
    var processID: Int32
    var isAlive: @Sendable (Int32) -> Bool

    static var live: SimulatorUsers {
        SimulatorUsers(directory: FileManager.default.homeDirectoryForCurrentUser
                        .appendingPathComponent("Library/Caches/\(ToolInfo.name)/simulator-users"),
                       processID: getpid(), isAlive: { kill($0, 0) == 0 || errno == EPERM })
    }

    private func folder(_ udid: String) -> URL { directory.appendingPathComponent(udid.uppercased()) }
    private func usersFolder(_ udid: String) -> URL { folder(udid).appendingPathComponent("users") }
    private func marker(_ udid: String) -> URL { folder(udid).appendingPathComponent("booted") }

    /// Runs `body` while holding the lock of this simulator's directory (without one when it cannot be made).
    func withLock<T>(_ udid: String, _ body: () -> T) -> T {
        try? FileManager.default.createDirectory(at: usersFolder(udid), withIntermediateDirectories: true)
        let fd = open(folder(udid).appendingPathComponent("lock").path, O_CREAT | O_RDWR, 0o600)
        if fd >= 0 { flock(fd, LOCK_EX) }
        defer { if fd >= 0 { flock(fd, LOCK_UN); close(fd) } }
        return body()
    }

    /// The other runs that use the simulator; files of processes that no longer exist are removed.
    func others(_ udid: String) -> [Int32] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: usersFolder(udid).path)) ?? []
        var result: [Int32] = []
        for name in names {
            guard let pid = Int32(name), pid != processID else { continue }
            if isAlive(pid) {
                result.append(pid)
            } else {
                try? FileManager.default.removeItem(at: usersFolder(udid).appendingPathComponent(name))
            }
        }
        return result.sorted()
    }

    /// Records this run as a user. When no other run uses the simulator, a mark of a boot left by a run that no
    /// longer exists is dropped: what state the simulator is in now is not known to be that run's doing.
    func join(_ udid: String) {
        if others(udid).isEmpty { unmark(udid) }
        FileManager.default.createFile(atPath: usersFolder(udid).appendingPathComponent(String(processID)).path, contents: nil)
    }

    /// Removes this run as a user: whether a run booted the simulator, and the other runs that use it.
    func leave(_ udid: String) -> (marked: Bool, others: [Int32]) {
        try? FileManager.default.removeItem(at: usersFolder(udid).appendingPathComponent(String(processID)))
        return (isMarked(udid), others(udid))
    }

    func mark(_ udid: String) { FileManager.default.createFile(atPath: marker(udid).path, contents: Data(String(processID).utf8)) }
    func unmark(_ udid: String) { try? FileManager.default.removeItem(at: marker(udid)) }
    func isMarked(_ udid: String) -> Bool { FileManager.default.fileExists(atPath: marker(udid).path) }
    /// The process of the run that marked the simulator as booted by it; nil when it is not marked.
    func markedBy(_ udid: String) -> Int32? {
        guard isMarked(udid) else { return nil }
        return (try? String(contentsOf: marker(udid), encoding: .utf8)).flatMap { Int32($0.trimmingCharacters(in: .whitespacesAndNewlines)) } ?? -1
    }
}
