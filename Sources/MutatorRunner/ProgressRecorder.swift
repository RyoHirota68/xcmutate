import Foundation
import MutatorCore

/// The progress of one invocation (`RunProgress` describes what it writes): its progress file, the phase that is open,
/// when a line was last printed, the heartbeat, and why the invocation ends with the code it is about to give.
///
/// The command line makes one per command, opens its file and finishes it, so that a run that stops before the
/// session starts or while the reports are written still ends the file with `runEnd`. A `RunSession` writes its phases,
/// lines and mutants into the recorder that it was given, and ends the phase that it began when it returns or throws:
/// the phase's hint, and what the hint holds (the executor), are let go then.
///
/// Phase changes, the end and every line written are made under one lock, in that order. A heartbeat takes the phase
/// that is open, works out its hint without the lock (a hint may wait for the executor's lock, which may be held by a
/// thread that is printing), and is written only if that phase is still the open one: a hint that took long cannot be
/// written after its phase ended, or into the phase of the same name that began after it.
public final class ProgressRecorder: @unchecked Sendable {
    /// How the heartbeat is driven: by a timer of the recorder's own while a phase is open, or by the caller through
    /// `beatIfQuiet()` (the tests).
    public enum Heartbeat: Sendable { case timer, manual }

    /// The recorder of the calls of `RunProgress` (`open`, `exitReason`, `finish`) and of sessions made without one.
    public static let process = ProgressRecorder()

    private struct Phase {
        let id: UInt64
        let name: String
        let start: Date
        let hint: (() -> String?)?
    }

    private let fixedInterval: TimeInterval?
    private let clock: @Sendable () -> Date
    private let standardError: @Sendable (String) -> Void
    private let heartbeat: Heartbeat

    private let lock = NSLock()
    private var file: FileHandle?
    private var phase: Phase?
    private var lastPhaseID: UInt64 = 0
    private var lastOutput: Date
    private var timer: DispatchSourceTimer?
    private var reason: String?

    /// - Parameters:
    ///   - interval: Seconds without a printed line before a heartbeat; nil reads `RunProgress.interval` each time.
    ///   - clock: The time of the phases, the lines and the heartbeats.
    ///   - standardError: Where the printed lines and the heartbeats go, without the tool's name; nil prints them on
    ///     standard error after it (and nothing inside the tool's unit tests, `ProgressOutput.silent`).
    ///   - heartbeat: `.manual` starts no timer: the caller calls `beatIfQuiet()`.
    public init(interval: TimeInterval? = nil, clock: @escaping @Sendable () -> Date = { Date() },
                standardError: (@Sendable (String) -> Void)? = nil, heartbeat: Heartbeat = .timer) {
        fixedInterval = interval
        self.clock = clock
        self.standardError = standardError ?? Self.printer(to: .standardError, silent: ProgressOutput.silent)
        self.heartbeat = heartbeat
        lastOutput = clock()
    }

    deinit { timer?.cancel() }

    /// Prints each line on `handle` after the tool's name; nothing when `silent` (inside the tool's unit tests).
    static func printer(to handle: FileHandle, silent: Bool) -> @Sendable (String) -> Void {
        { line in
            guard !silent else { return }
            handle.write(Data("\(ToolInfo.name): \(line)\n".utf8))
        }
    }

    /// Whether the heartbeat's timer is running (a phase is open and the heartbeat is `.timer`).
    var heartbeatRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return timer != nil
    }

    private var interval: TimeInterval { fixedInterval ?? RunProgress.interval }

    /// Starts writing the progress file at `url` (a new file; with `append`, after what is there). A reason left from
    /// an earlier invocation is forgotten.
    public func open(_ url: URL, append: Bool) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !append || !fm.fileExists(atPath: url.path) { fm.createFile(atPath: url.path, contents: nil) }
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        lock.lock()
        defer { lock.unlock() }
        try? file?.close()
        file = handle
        reason = nil
    }

    /// Why the invocation ends with the exit code it is about to throw (a gate that failed, a report that is
    /// incomplete, a run that stopped), for `runEnd`'s `message`: set where the reason is printed.
    public var exitReason: String? {
        get { lock.lock(); defer { lock.unlock() }; return reason }
        set { lock.lock(); defer { lock.unlock() }; reason = newValue }
    }

    /// The end of the invocation: the open phase ends, `runEnd` gives the exit code, then the file is closed and the
    /// reason forgotten. Nothing is written after it until the next `open`.
    public func finish(exitCode: Int32, message: String? = nil) {
        lock.lock()
        defer { lock.unlock() }
        endPhaseLocked()
        var fields: [String: Any] = ["exitCode": Int(exitCode)]
        if let message = message ?? (exitCode == 0 ? nil : reason) { fields["message"] = message }
        writeLocked("runEnd", fields)
        try? file?.close()
        file = nil
        reason = nil
    }

    /// One invocation: runs `body`, then `finish`es with 0 when it returned, or with the code and message that `exit`
    /// gives for what it threw, which is thrown again. Exactly one `runEnd` either way.
    public func recording(exit: (Error) -> (code: Int32, message: String?), _ body: () throws -> Void) throws {
        do {
            try body()
        } catch {
            let end = exit(error)
            finish(exitCode: end.code, message: end.message)
            throw error
        }
        finish(exitCode: 0)
    }

    /// A phase begins (the one before ends). `hint` says, for the heartbeat, what can be seen of its progress.
    /// Returns the phase's identity, for `end(_:)`.
    @discardableResult
    func begin(_ name: String, hint: (() -> String?)? = nil) -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        endPhaseLocked()
        lastPhaseID += 1
        phase = Phase(id: lastPhaseID, name: name, start: clock(), hint: hint)
        writeLocked("phaseStart", ["phase": name])
        startTimerLocked()
        return lastPhaseID
    }

    /// The open phase ends.
    func end() {
        lock.lock()
        defer { lock.unlock() }
        endPhaseLocked()
    }

    /// The phase `id` ends if it is still open; a phase that another caller began after it is left open.
    func end(_ id: UInt64) {
        lock.lock()
        defer { lock.unlock() }
        if phase?.id == id { endPhaseLocked() }
    }

    /// Whether a phase is open, and its name.
    var openPhase: String? {
        lock.lock()
        defer { lock.unlock() }
        return phase?.name
    }

    /// A progress line: printed, and written into the file.
    func print(_ message: String) {
        lock.lock()
        defer { lock.unlock() }
        lastOutput = clock()
        writeLocked("message", ["text": message])
        standardError(message)
    }

    /// The result of one mutant.
    func mutant(index: Int, total: Int, mutant: Mutant, status: MutantStatus, seconds: Double, how: String, remaining: RemainingTime.Estimate) {
        write("mutant", ["index": index, "total": total, "id": mutant.id, "key": mutant.key, "file": mutant.file, "line": mutant.start.line,
                         "operator": mutant.operator.rawValue, "status": status.rawValue, "seconds": Self.round1(seconds), "how": how,
                         "remainingSeconds": Int(remaining.seconds.rounded()), "remainingReliable": remaining.reliable])
    }

    func write(_ event: String, _ fields: [String: Any]) {
        lock.lock()
        defer { lock.unlock() }
        writeLocked(event, fields)
    }

    /// One heartbeat, when a phase is open and nothing was printed for `interval` seconds. The hint is worked out
    /// without the lock; the heartbeat is written only if the phase it was worked out for is still open.
    func beatIfQuiet() {
        lock.lock()
        guard let current = phase, clock().timeIntervalSince(lastOutput) >= interval else {
            lock.unlock()
            return
        }
        // Another tick that comes while the hint is worked out does not start a second heartbeat
        lastOutput = clock()
        lock.unlock()
        let hint = current.hint?()
        lock.lock()
        defer { lock.unlock() }
        guard phase?.id == current.id else { return }
        let elapsed = clock().timeIntervalSince(current.start)
        standardError(RunProgress.heartbeatLine(phase: current.name, elapsed: elapsed, hint: hint))
        var fields: [String: Any] = ["phase": current.name, "seconds": Self.round1(elapsed)]
        if let hint { fields["hint"] = hint }
        writeLocked("heartbeat", fields)
    }

    private func endPhaseLocked() {
        if let ended = phase { writeLocked("phaseEnd", ["phase": ended.name, "seconds": Self.round1(clock().timeIntervalSince(ended.start))]) }
        phase = nil
        timer?.cancel()
        timer = nil
    }

    private func startTimerLocked() {
        guard heartbeat == .timer, timer == nil else { return }
        let period = min(5, interval / 4)
        let source = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "xcmutate heartbeat"))
        source.schedule(deadline: .now() + period, repeating: period)
        source.setEventHandler { [weak self] in self?.beatIfQuiet() }
        timer = source
        source.resume()
    }

    private func writeLocked(_ event: String, _ fields: [String: Any]) {
        guard let file else { return }
        var object = fields
        object["version"] = RunProgress.formatVersion
        object["event"] = event
        object["time"] = Self.timestamp(clock())
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes]) else { return }
        file.write(data + Data("\n".utf8))
    }

    /// Tenths of a second, written as such (a `Double` would be written by JSONSerialization as 0.20000000000000001).
    private static func round1(_ value: Double) -> NSDecimalNumber { NSDecimalNumber(string: String(format: "%.1f", value)) }

    private static func timestamp(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }
}
